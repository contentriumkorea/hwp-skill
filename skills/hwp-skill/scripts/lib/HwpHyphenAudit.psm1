Set-StrictMode -Version Latest

function Get-HwpHyphensForAudit {
    param([object[]]$Records)
    $out=[Collections.Generic.List[string]]::new();$paragraph=-1
    foreach($record in $Records){
        if($record.tagId -eq 0x42){$paragraph++;continue}
        if($record.tagId -ne 0x43){continue};if($paragraph -lt 0){throw 'HWP text has no paragraph.'}
        $bytes=[byte[]]$record.payload;if($bytes.Length % 2 -ne 0){throw 'Invalid HWP paragraph text.'};$pos=0
        for($i=0;$i -lt $bytes.Length;){
            $code=[BitConverter]::ToUInt16($bytes,$i)
            if($code -eq 24){$out.Add(('{0}:{1}' -f $paragraph,$pos))}
            if($code -ge 32 -or $code -in @(9,10,24,30,31)){$pos++}
            $step=if($code -in @(1,2,3,4,5,6,7,8,9,11,12,14,15,16,17,18,19,20,21,22,23)){16}else{2}
            if($i+$step -gt $bytes.Length){throw 'Truncated HWP paragraph control.'};$i+=$step
        }
    }
    return ,$out.ToArray()
}

function Assert-HwpxHyphenNodesForAudit {
    param([Xml.XmlDocument]$Target,[string[]]$Expected)
    $ns=[Xml.XmlNamespaceManager]::new($Target.NameTable);$ns.AddNamespace('hp','http://www.hancom.co.kr/hwpml/2011/paragraph')
    $seen=[Collections.Generic.List[string]]::new();$paragraphs=@($Target.SelectNodes('//hp:p',$ns))
    for($index=0;$index -lt $paragraphs.Count;$index++){
        $paragraph=$paragraphs[$index];$position=0
        foreach($t in $paragraph.SelectNodes('.//hp:t',$ns)){
            if(-not [object]::ReferenceEquals($t.SelectSingleNode('ancestor::hp:p[1]',$ns),$paragraph)){continue}
            foreach($node in $t.ChildNodes){
                if($node.NodeType -in @('Text','CDATA','Whitespace','SignificantWhitespace')){$position+=$node.Value.Length;continue}
                if($node.NodeType -ne 'Element' -or $node.NamespaceURI -cne $ns.LookupNamespace('hp') -or $node.HasChildNodes -or $node.LocalName -cnotin @('tab','lineBreak','nbSpace','fwSpace','hypen')){throw 'Unverified HWPX text control.'}
                if($node.LocalName -ceq 'hypen' -and $node.Attributes.Count -ne 0){throw 'Unsupported HWPX hyphen attributes.'}
                if($node.LocalName -ceq 'hypen'){$seen.Add(('{0}:{1}' -f $index,$position))};$position++
            }
        }
    }
    if($seen.Count -ne $Expected.Count){throw 'Converted HWP hyphen count differs.'}
    for($i=0;$i -lt $seen.Count;$i++){if($seen[$i] -cne $Expected[$i]){throw 'Converted HWP hyphen position differs.'}}
}

function Assert-HwpHyphenConversionForAudit {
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
            try{$count=0;foreach($section in @($Source.Sections)){
                if($section.name -cnotmatch '^Section(0|[1-9][0-9]*)$'){throw 'Unsupported HWP section name.'}
                $name='Contents/section'+$Matches[1]+'.xml';$entries=@($zip.Entries|Where-Object {$_.FullName -ceq $name})
                if($entries.Count -ne 1 -or $entries[0].Length -gt 128MB){throw 'Missing, duplicated or oversized HWPX section.'}
                $stream=$entries[0].Open();try{$settings=[Xml.XmlReaderSettings]::new();$settings.DtdProcessing=[Xml.DtdProcessing]::Prohibit;$settings.XmlResolver=$null;$settings.MaxCharactersInDocument=128MB;$reader=[Xml.XmlReader]::Create($stream,$settings);try{$xml=[Xml.XmlDocument]::new();$xml.XmlResolver=$null;$xml.Load($reader)}finally{$reader.Dispose()}}finally{$stream.Dispose()}
                $bytes=$compound.ReadStream('BodyText',$section.name,134217728);if($Source.Compressed){$bytes=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($bytes,536870912)}
                $expected=Get-HwpHyphensForAudit @(Get-HwpPortableRecords $bytes);Assert-HwpxHyphenNodesForAudit $xml $expected;$count+=$expected.Count
            };if($count -eq 0){throw 'HWP hyphen audit expected at least one source control.'};return $count}finally{$compound.Dispose()}
        }finally{$zip.Dispose()}
    }finally{$file.Dispose()}
}
Export-ModuleMember -Function Get-HwpHyphensForAudit,Assert-HwpxHyphenNodesForAudit,Assert-HwpHyphenConversionForAudit
