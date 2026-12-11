Set-StrictMode -Version Latest

function Assert-HwpPageNumberSectionForAudit {
    param([object[]]$Records,[Xml.XmlDocument]$Target)
    $native=@($Records|Where-Object {$_.tagId -eq 0x47 -and $_.payload.Length -ge 4 -and [Text.Encoding]::ASCII.GetString($_.payload,0,4) -ceq 'pngp'})
    $nodes=@($Target.SelectNodes('//*[local-name()="pageNum"]'))
    if($native.Count -ne $nodes.Count -or $native.Count -gt 1){throw 'Ambiguous page-number count.'}
    if($native.Count -eq 0){return 0}
    $r=$native[0];$b=$r.payload
    if($r.level -ne 1 -or $b.Length -ne 16 -or [BitConverter]::ToUInt64($b,6) -ne 0 -or [BitConverter]::ToUInt16($b,14) -ne 45){throw 'Unsupported HWP page-number control.'}
    $expected=switch ("$($b[4]),$($b[5])"){
        '0,5' {@('DIGIT','BOTTOM_CENTER');break}
        '2,9' {@('ROMAN_CAPITAL','INSIDE_TOP');break}
        default {throw 'Unverified HWP page-number format or position.'}
    }
    $n=$nodes[0]
    if($n.Attributes.Count -ne 3 -or $n.HasChildNodes -or $n.ParentNode.LocalName -cne 'ctrl' -or
       $n.ParentNode.ParentNode.LocalName -cne 'run' -or $n.ParentNode.ParentNode.ParentNode.LocalName -cne 'p' -or
       $n.ParentNode.ParentNode.ParentNode.ParentNode.LocalName -cne 'sec' -or
       $n.GetAttribute('formatType') -cne $expected[0] -or $n.GetAttribute('pos') -cne $expected[1] -or $n.GetAttribute('sideChar') -cne '-'){
        throw 'HWP and HWPX page-number settings differ.'
    }
    return 1
}

function Assert-HwpPageNumberConversionForAudit {
    param([Parameter(Mandatory)][string]$SourcePath,[Parameter(Mandatory)]$Source,[Parameter(Mandatory)][string]$CandidatePath)
    Import-Module (Join-Path $PSScriptRoot 'HwpPortable.psm1') -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot 'HwpDocumentModel.psm1') -ErrorAction Stop
    Add-Type -AssemblyName System.IO.Compression
    $file=[IO.File]::Open($CandidatePath,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    try{
        if($file.Length -gt 100MB){throw 'HWPX package exceeds the audit limit.'}
        $zip=[IO.Compression.ZipArchive]::new($file,[IO.Compression.ZipArchiveMode]::Read,$true)
        try{
            if($zip.Entries.Count -gt 100000){throw 'HWPX package has too many entries.'}
            $compound=[Contentrium.HwpSkill.CompoundFileReader]::Open($SourcePath)
            try{
                $count=0
                foreach($section in @($Source.Sections)){
                    if($section.name -cnotmatch '^Section(0|[1-9][0-9]*)$'){throw 'Unsupported HWP section name.'}
                    $name='Contents/section'+$Matches[1]+'.xml'
                    $entries=@($zip.Entries|Where-Object {$_.FullName -ceq $name})
                    if($entries.Count -ne 1 -or $entries[0].Length -gt 128MB){throw 'Missing, duplicated or oversized HWPX section.'}
                    $stream=$entries[0].Open()
                    try{
                        $settings=[Xml.XmlReaderSettings]::new();$settings.DtdProcessing=[Xml.DtdProcessing]::Prohibit;$settings.XmlResolver=$null;$settings.MaxCharactersInDocument=128MB
                        $reader=[Xml.XmlReader]::Create($stream,$settings)
                        try{$target=[Xml.XmlDocument]::new();$target.XmlResolver=$null;$target.Load($reader)}finally{$reader.Dispose()}
                    }finally{$stream.Dispose()}
                    $bytes=$compound.ReadStream('BodyText',$section.name,134217728)
                    if($Source.Compressed){$bytes=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($bytes,536870912)}
                    $count+=Assert-HwpPageNumberSectionForAudit @(Get-HwpPortableRecords $bytes) $target
                }
                if($count -eq 0){throw 'No independently verified page number.'}
                return $count
            }finally{$compound.Dispose()}
        }finally{$zip.Dispose()}
    }finally{$file.Dispose()}
}
Export-ModuleMember -Function Assert-HwpPageNumberSectionForAudit,Assert-HwpPageNumberConversionForAudit
