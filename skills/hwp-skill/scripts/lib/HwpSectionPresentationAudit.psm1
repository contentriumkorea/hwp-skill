Set-StrictMode -Version Latest

function Get-HwpSectionPresentationIndexes {
    param([object[]]$Records)
    $parent=$null;$found=[Collections.Generic.List[int]]::new()
    for($i=0;$i -lt $Records.Count;$i++){
        $r=$Records[$i]
        if($null -ne $parent -and $r.level -le $parent){$parent=$null}
        if($r.tagId -eq 0x57 -and $null -ne $parent -and $r.level -eq ($parent+1)){
            if($found.Count -ne 0 -or $r.payload.Length -ne 280){throw 'Unsupported section presentation record.'}
            $sha=[Security.Cryptography.SHA256]::Create()
            try{$hash=([BitConverter]::ToString($sha.ComputeHash([byte[]]$r.payload))).Replace('-','').ToLowerInvariant()}finally{$sha.Dispose()}
            if($hash -cnotin @('7b7d797f78e5a30707da88a1cfa369ffcbbbb0f63dc04c2524a84e674732f12c','6e323a37209ca780bdb2478ab7095b7187f0f790b2445e97b003739f65d9856c')){throw 'Unverified section presentation data.'}
            $found.Add($i)
        }
        if($r.tagId -eq 0x47 -and $r.payload.Length -ge 4 -and [Text.Encoding]::ASCII.GetString($r.payload,0,4) -ceq 'dces'){$parent=[int]$r.level}
    }
    return ,$found.ToArray()
}

function Assert-HwpPresentationAttributes {
    param([Xml.XmlElement]$Node,[hashtable]$Expected)
    foreach($attr in @($Node.Attributes)){
        if($attr.NamespaceURI -ceq 'http://www.w3.org/2000/xmlns/'){continue}
        if($attr.NamespaceURI -cne '' -or -not $Expected.ContainsKey($attr.LocalName) -or $attr.Value -cne $Expected[$attr.LocalName]){throw 'Unexpected section presentation attribute.'}
    }
    foreach($key in $Expected.Keys){if(-not $Node.HasAttribute($key) -or $Node.GetAttribute($key) -cne $Expected[$key]){throw 'HWP and HWPX section presentation attributes differ.'}}
}

function Assert-HwpSectionPresentationNode {
    param([Xml.XmlDocument]$Target,[bool]$Expected)
    $ns=[Xml.XmlNamespaceManager]::new($Target.NameTable)
    $ns.AddNamespace('hp','http://www.hancom.co.kr/hwpml/2011/paragraph')
    $ns.AddNamespace('hc','http://www.hancom.co.kr/hwpml/2011/core')
    $sec=@($Target.SelectNodes('//hp:secPr',$ns))
    if($sec.Count -ne 1){throw 'Missing or duplicate section definition.'}
    $nodes=@($sec[0].SelectNodes('./hp:presentation',$ns))
    if(-not $Expected){if($nodes.Count -ne 0){throw 'Unexpected HWPX section presentation.'};return}
    if($nodes.Count -ne 1){throw 'Missing or duplicate HWPX section presentation.'}
    $presentation=$nodes[0]
    Assert-HwpPresentationAttributes $presentation @{effect='none';soundIDRef='';invertText='1';autoshow='0';showtime='0';applyto='WholeDoc'}
    $children=@($presentation.SelectNodes('./*'));if($children.Count -ne 1 -or $children[0].LocalName -cne 'fillBrush' -or $children[0].NamespaceURI -cne $ns.LookupNamespace('hc')){throw 'Unexpected section fill brush.'}
    Assert-HwpPresentationAttributes $children[0] @{}
    $gradient=@($children[0].SelectNodes('./*'));if($gradient.Count -ne 1 -or $gradient[0].LocalName -cne 'gradation' -or $gradient[0].NamespaceURI -cne $ns.LookupNamespace('hc')){throw 'Unexpected section gradient.'}
    Assert-HwpPresentationAttributes $gradient[0] @{type='LINEAR';angle='0';centerX='50';centerY='0';step='100';colorNum='2';stepCenter='50';alpha='0'}
    $colors=@($gradient[0].SelectNodes('./*'));if($colors.Count -ne 2){throw 'Unexpected section gradient colors.'}
    for($i=0;$i -lt 2;$i++){
        if($colors[$i].LocalName -cne 'color' -or $colors[$i].NamespaceURI -cne $ns.LookupNamespace('hc') -or $colors[$i].HasChildNodes){throw 'Unexpected section gradient color.'}
        Assert-HwpPresentationAttributes $colors[$i] @{value=@('#0000FF','#000000')[$i]}
    }
}

function Assert-HwpSectionPresentationConversionForAudit {
    param([string]$SourcePath,$Source,[string]$CandidatePath)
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
                $verified=@{}
                foreach($section in @($Source.Sections)){
                    if($section.name -cnotmatch '^Section(0|[1-9][0-9]*)$'){throw 'Unsupported HWP section name.'}
                    $name='Contents/section'+$Matches[1]+'.xml';$entries=@($zip.Entries|Where-Object {$_.FullName -ceq $name})
                    if($entries.Count -ne 1 -or $entries[0].Length -gt 128MB){throw 'Missing, duplicated or oversized HWPX section.'}
                    $stream=$entries[0].Open()
                    try{$settings=[Xml.XmlReaderSettings]::new();$settings.DtdProcessing=[Xml.DtdProcessing]::Prohibit;$settings.XmlResolver=$null;$settings.MaxCharactersInDocument=128MB
                        $reader=[Xml.XmlReader]::Create($stream,$settings)
                        try{$target=[Xml.XmlDocument]::new();$target.XmlResolver=$null;$target.Load($reader)}finally{$reader.Dispose()}
                    }finally{$stream.Dispose()}
                    $bytes=$compound.ReadStream('BodyText',$section.name,134217728)
                    if($Source.Compressed){$bytes=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($bytes,536870912)}
                    $indexes=Get-HwpSectionPresentationIndexes @(Get-HwpPortableRecords $bytes)
                    Assert-HwpSectionPresentationNode $target ($indexes.Count -eq 1)
                    $verified[[string]$section.name]=$indexes.Count -eq 1
                }
                return $verified
            }finally{$compound.Dispose()}
        }finally{$zip.Dispose()}
    }finally{$file.Dispose()}
}
Export-ModuleMember -Function Get-HwpSectionPresentationIndexes,Assert-HwpSectionPresentationNode,Assert-HwpSectionPresentationConversionForAudit
