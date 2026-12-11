Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'HwpFormulaAudit.psm1') -ErrorAction Stop

function Assert-HwpHyperlinkAttributes {
    param([Xml.XmlElement]$Element,[string[]]$Names)
    if($Element.Attributes.Count -ne $Names.Count){throw 'Unexpected HWPX hyperlink attributes.'}
    foreach($name in $Names){if(-not $Element.HasAttribute($name)){throw 'Missing HWPX hyperlink attribute.'}}
    foreach($attribute in $Element.Attributes){if($attribute.NamespaceURI -cne '' -or $attribute.Name -cnotin $Names){throw 'Unknown HWPX hyperlink attribute.'}}
}

function Read-HwpHyperlinkHeaderForAudit {
    param([Parameter(Mandatory)][byte[]]$Bytes)
    if($Bytes.Length -lt 19 -or [Text.Encoding]::ASCII.GetString($Bytes,0,4) -cne 'klh%' -or
       [BitConverter]::ToUInt32($Bytes,4) -ne 0x8000 -or $Bytes[8] -ne 0){throw 'Unsupported HWP hyperlink header.'}
    $units=[int][BitConverter]::ToUInt16($Bytes,9);$tail=11+2*$units
    if($units -eq 0 -or $units -gt 4096 -or $tail+8 -ne $Bytes.Length){throw 'Invalid HWP hyperlink header length.'}
    $id=[BitConverter]::ToUInt32($Bytes,$tail)
    if($id -eq 0 -or $id -gt [int]::MaxValue -or [BitConverter]::ToUInt32($Bytes,$tail+4) -ne 0){throw 'Invalid HWP hyperlink identifier.'}
    try{$command=([Text.UnicodeEncoding]::new($false,$false,$true)).GetString($Bytes,11,2*$units)}catch{throw 'Invalid HWP hyperlink encoding.'}
    if($command -cnotmatch '^(https?)\\://([A-Za-z0-9.-]+)(/[A-Za-z0-9._~/%-]*)?;1;0;0;$'){throw 'Unsupported HWP hyperlink command.'}
    $scheme=$Matches[1];$hostName=$Matches[2];$path=if($Matches.ContainsKey(3)){$Matches[3]}else{''}
    foreach($label in $hostName.Split('.')){if(-not $label -or $label.StartsWith('-') -or $label.EndsWith('-')){throw 'Invalid HWP hyperlink host.'}}
    if($path -match '%(?![0-9A-Fa-f]{2})'){throw 'Invalid HWP hyperlink escape.'}
    [pscustomobject]@{Id=$id;Command=$command;Url=($scheme+'://'+$hostName+$path)}
}

function Read-HwpxHyperlinksForAudit {
    param([Parameter(Mandatory)][Xml.XmlElement]$Paragraph)
    # Field markers can use a different style from displayed text; the main font audit checks text styles.
    $fields=[Collections.Generic.List[object]]::new();$offset=0;$active=$null
    foreach($run in @($Paragraph.SelectNodes('./*[local-name()="run"]'))){
        foreach($item in @($run.ChildNodes|Where-Object {$_.NodeType -eq [Xml.XmlNodeType]::Element})){
            if($item.LocalName -ceq 't'){
                foreach($part in @($item.ChildNodes)){
                    if($part.NodeType -in @([Xml.XmlNodeType]::Text,[Xml.XmlNodeType]::Whitespace,[Xml.XmlNodeType]::SignificantWhitespace,[Xml.XmlNodeType]::CDATA)){$text=[string]$part.Value}
                    elseif($part.NodeType -eq [Xml.XmlNodeType]::Element -and $part.Attributes.Count -eq 0 -and $part.LocalName -cin @('lineBreak','tab')){$text=if($part.LocalName -ceq 'tab'){"`t"}else{"`n"}}
                    else{throw 'Unsupported HWPX hyperlink text.'}
                    $offset+=$text.Length;if($null -ne $active){$null=$active.Display.Append($text)}
                }
            }elseif($item.LocalName -ceq 'ctrl'){
                $children=@($item.ChildNodes|Where-Object {$_.NodeType -eq [Xml.XmlNodeType]::Element})
                $begins=@($children|Where-Object {$_.LocalName -ceq 'fieldBegin' -and $_.GetAttribute('type') -ceq 'HYPERLINK'})
                if($begins.Count){
                    if($begins.Count -ne 1 -or $children.Count -ne 1 -or $null -ne $active){throw 'Ambiguous HWPX hyperlink start.'}
                    $f=$begins[0];$id=[uint32]0
                    Assert-HwpHyperlinkAttributes $f @('id','type','name','editable','dirty','zorder','fieldid','metaTag')
                    if(-not [uint32]::TryParse($f.GetAttribute('id'),[ref]$id) -or $id -eq 0 -or $id -gt [int]::MaxValue -or
                       $f.GetAttribute('fieldid') -cne '627600491' -or $f.GetAttribute('editable') -cne '0' -or $f.GetAttribute('dirty') -cne '1' -or
                       $f.GetAttribute('name') -cne '' -or $f.GetAttribute('zorder') -cne '-1' -or $f.GetAttribute('metaTag') -cne ''){throw 'Unsupported HWPX hyperlink attributes.'}
                    $containers=@($f.SelectNodes('./*[local-name()="parameters"]'))
                    if($containers.Count -ne 1 -or @($f.ChildNodes|Where-Object {$_.NodeType -eq [Xml.XmlNodeType]::Element}).Count -ne 1){throw 'Invalid HWPX hyperlink parameters.'}
                    Assert-HwpHyperlinkAttributes $containers[0] @('cnt','name')
                    if($containers[0].GetAttribute('cnt') -cne '6' -or $containers[0].GetAttribute('name') -cne ''){throw 'Invalid HWPX hyperlink parameters.'}
                    $params=@($containers[0].ChildNodes|Where-Object {$_.NodeType -eq [Xml.XmlNodeType]::Element})
                    if($params.Count -ne 6){throw 'Invalid HWPX hyperlink parameter count.'}
                    $map=[Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
                    foreach($p in $params){
                        $name=$p.GetAttribute('name')
                        Assert-HwpHyperlinkAttributes $p @('name')
                        if($name -cnotin @('Prop','Command','Path','Category','TargetType','DocOpenType') -or $map.ContainsKey($name) -or @($p.ChildNodes|Where-Object {$_.NodeType -eq [Xml.XmlNodeType]::Element}).Count){throw 'Ambiguous HWPX hyperlink parameters.'}
                        if(($name -ceq 'Prop' -and $p.LocalName -cne 'integerParam') -or ($name -cne 'Prop' -and $p.LocalName -cne 'stringParam')){throw 'Invalid HWPX hyperlink parameter type.'}
                        $map[$name]=[string]$p.InnerText
                    }
                    foreach($name in @('Prop','Command','Path','Category','TargetType','DocOpenType')){if(-not $map.ContainsKey($name)){throw 'Missing HWPX hyperlink parameter.'}}
                    if($map['Prop'] -cne '0' -or $map['Category'] -cne 'HWPHYPERLINK_TYPE_URL' -or $map['TargetType'] -cne 'HWPHYPERLINK_TARGET_BOOKMARK' -or $map['DocOpenType'] -cne 'HWPHYPERLINK_JUMP_CURRENTTAB'){throw 'HWPX hyperlink options differ.'}
                    $active=[pscustomobject]@{Id=$id;Start=$offset;Command=$map['Command'];Url=$map['Path'];Display=[Text.StringBuilder]::new()}
                }elseif($null -ne $active){
                    if($children.Count -ne 1 -or $children[0].LocalName -cne 'fieldEnd'){throw 'Mismatched HWPX hyperlink end.'}
                    Assert-HwpHyperlinkAttributes $children[0] @('beginIDRef','fieldid')
                    if($children[0].HasChildNodes -or $children[0].GetAttribute('beginIDRef') -cne [string]$active.Id -or $children[0].GetAttribute('fieldid') -cne '627600491'){throw 'Mismatched HWPX hyperlink end.'}
                    $fields.Add([pscustomobject]@{Id=$active.Id;Start=$active.Start;End=$offset;Command=$active.Command;Url=$active.Url;Display=$active.Display.ToString()});$active=$null
                }
            }elseif($null -ne $active){throw 'Unsupported object inside hyperlink.'}
        }
    }
    if($null -ne $active){throw 'Unclosed HWPX hyperlink.'}
    return @($fields)
}

function Assert-HwpHyperlinkSectionForAudit {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Records,[Parameter(Mandatory)][Xml.XmlDocument]$Target)
    $paragraphs=[Collections.Generic.List[object]]::new();$stack=[Collections.Generic.List[object]]::new()
    foreach($record in $Records){
        if($record.tagId -eq 0x42){
            while($stack.Count -and $stack[$stack.Count-1].Level -ge $record.level){$stack.RemoveAt($stack.Count-1)}
            $p=[pscustomobject]@{Level=[int]$record.level;HasText=$false;Headers=[Collections.Generic.List[object]]::new();Anchors=[Collections.Generic.List[object]]::new()};$paragraphs.Add($p);$stack.Add($p)
        }elseif($record.tagId -eq 0x43){
            while($stack.Count -and $stack[$stack.Count-1].Level -ge $record.level){$stack.RemoveAt($stack.Count-1)}
            if(-not $stack.Count -or $stack[$stack.Count-1].HasText){throw 'Ambiguous HWP hyperlink paragraph.'}
            $p=$stack[$stack.Count-1];$p.HasText=$true;foreach($a in @(Read-HwpFormulaTextAnchorsForAudit -Bytes $record.payload -ControlId 'klh%')){$p.Anchors.Add($a)}
        }elseif($record.tagId -eq 0x47 -and $record.payload.Length -ge 4 -and [Text.Encoding]::ASCII.GetString($record.payload,0,4) -ceq 'klh%'){
            while($stack.Count -and $stack[$stack.Count-1].Level -ge $record.level){$stack.RemoveAt($stack.Count-1)}
            if($stack.Count -ne 1 -or $stack[0].Level -ne 0 -or $record.level -ne 1){throw 'Unsupported nested HWP hyperlink.'}
            $stack[0].Headers.Add((Read-HwpHyperlinkHeaderForAudit $record.payload))
        }
    }
    $targets=@($Target.SelectNodes('//*[local-name()="p"]'))
    if($paragraphs.Count -ne $targets.Count){throw 'Hyperlink audit paragraph count differs.'}
    $seen=[Collections.Generic.HashSet[uint32]]::new();$count=0
    for($i=0;$i -lt $paragraphs.Count;$i++){
        $p=$paragraphs[$i];$fields=@(Read-HwpxHyperlinksForAudit $targets[$i])
        if($p.Headers.Count -ne $p.Anchors.Count -or $p.Headers.Count -ne $fields.Count){throw 'Hyperlink field count differs.'}
        for($j=0;$j -lt $fields.Count;$j++){
            $h=$p.Headers[$j];$a=$p.Anchors[$j];$b=$fields[$j]
            if(-not $seen.Add([uint32]$h.Id) -or $h.Id -ne $b.Id -or $a.Start -ne $b.Start -or $a.End -ne $b.End -or $a.Display.Length -eq 0){throw 'Hyperlink identifier or position differs.'}
            foreach($pair in @(@($h.Command,$b.Command),@($h.Url,$b.Url),@($a.Display,$b.Display))){if(-not [string]::Equals([string]$pair[0],[string]$pair[1],[StringComparison]::Ordinal)){throw 'Hyperlink content differs.'}}
            $count++
        }
    }
    if($count -gt 1024){throw 'Too many hyperlinks to independently verify.'}
    if(@($Target.SelectNodes('//*[local-name()="fieldBegin"]')).Count -ne $count){throw 'Other HWPX fields are not independently verified with hyperlinks.'}
    foreach($id in $seen){
        $matches=@($Target.SelectNodes('//*[@id]')|Where-Object {$_.GetAttribute('id') -ceq [string]$id})
        if($matches.Count -ne 1 -or $matches[0].LocalName -cne 'fieldBegin'){throw 'Hyperlink ID collides with another HWPX object.'}
    }
    return $count
}

function Assert-HwpHyperlinkConversionForAudit {
    param([Parameter(Mandatory)][string]$SourcePath,[Parameter(Mandatory)]$Source,[Parameter(Mandatory)][string]$CandidatePath)
    Import-Module (Join-Path $PSScriptRoot 'HwpPortable.psm1') -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot 'HwpDocumentModel.psm1') -ErrorAction Stop
    Add-Type -AssemblyName System.IO.Compression
    $sections=@($Source.Sections)
    if($sections.Count -ne 1 -or $sections[0].name -cne 'Section0'){throw 'Multiple hyperlink sections are not independently verified.'}
    $file=[IO.File]::Open($CandidatePath,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    try{
        if($file.Length -gt 100MB){throw 'HWPX package exceeds the audit limit.'}
        $zip=[IO.Compression.ZipArchive]::new($file,[IO.Compression.ZipArchiveMode]::Read,$true)
        try{
            if($zip.Entries.Count -gt 100000){throw 'HWPX package has too many entries.'}
            $entries=@($zip.Entries|Where-Object {$_.FullName -ceq 'Contents/section0.xml'})
            if($entries.Count -ne 1 -or $entries[0].Length -gt 128MB){throw 'Missing, duplicated or oversized HWPX section.'}
            $stream=$entries[0].Open()
            try{
                $settings=[Xml.XmlReaderSettings]::new();$settings.DtdProcessing=[Xml.DtdProcessing]::Prohibit;$settings.XmlResolver=$null;$settings.MaxCharactersInDocument=128MB
                $reader=[Xml.XmlReader]::Create($stream,$settings)
                try{$target=[Xml.XmlDocument]::new();$target.XmlResolver=$null;$target.Load($reader)}finally{$reader.Dispose()}
            }finally{$stream.Dispose()}
            $compound=[Contentrium.HwpSkill.CompoundFileReader]::Open($SourcePath)
            try{
                $bytes=$compound.ReadStream('BodyText','Section0',134217728)
                if($Source.Compressed){$bytes=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($bytes,536870912)}
                $count=Assert-HwpHyperlinkSectionForAudit @(Get-HwpPortableRecords $bytes) $target
                if($count -lt 1 -or $count -gt 1024){throw 'Expected independently verified hyperlinks.'}
                return $count
            }finally{$compound.Dispose()}
        }finally{$zip.Dispose()}
    }finally{$file.Dispose()}
}
Export-ModuleMember -Function Read-HwpHyperlinkHeaderForAudit,Read-HwpxHyperlinksForAudit,Assert-HwpHyperlinkSectionForAudit,Assert-HwpHyperlinkConversionForAudit
