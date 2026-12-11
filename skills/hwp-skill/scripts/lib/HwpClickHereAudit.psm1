Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'HwpFormulaAudit.psm1') -ErrorAction Stop

function Read-HwpClickHeaderForAudit {
    param([Parameter(Mandatory)][byte[]]$Bytes)
    if($Bytes.Length -lt 19 -or [Text.Encoding]::ASCII.GetString($Bytes,0,4) -cne 'klc%' -or
       [BitConverter]::ToUInt32($Bytes,4) -ne 0x8001 -or $Bytes[8] -ne 9){throw 'Unsupported HWP click field header.'}
    $units=[BitConverter]::ToUInt16($Bytes,9);$tail=11+2*[int]$units
    if($units -gt 32768 -or $tail+8 -ne $Bytes.Length -or [BitConverter]::ToUInt32($Bytes,$tail+4) -ne 0){throw 'Unsupported HWP click field length or trailer.'}
    $encoding=[Text.UnicodeEncoding]::new($false,$false,$true)
    try{$command=$encoding.GetString($Bytes,11,2*$units)}catch{throw 'Invalid HWP click field text.'}
    $match=[regex]::Match($command,'\AClickhere:set:([0-9]+):Direction:wstring:([0-9]+):',[Text.RegularExpressions.RegexOptions]::CultureInvariant)
    if(-not $match.Success){throw 'Unsupported HWP click field command.'}
    $declared=[int]0;$hintLength=[int]0
    if(-not [int]::TryParse($match.Groups[1].Value,[ref]$declared) -or -not [int]::TryParse($match.Groups[2].Value,[ref]$hintLength)){throw 'Invalid HWP click field lengths.'}
    $restStart=$match.Groups[2].Index-'Direction:wstring:'.Length
    if($command.Length-$restStart-1 -ne $declared -or $hintLength -gt $command.Length-$match.Length){throw 'Invalid HWP click field command length.'}
    $hint=$command.Substring($match.Length,$hintLength);$at=$match.Length+$hintLength
    $suffix=[regex]::Match($command.Substring($at),'\A HelpState:wstring:([0-9]+):',[Text.RegularExpressions.RegexOptions]::CultureInvariant)
    $helpLength=[int]0
    if(-not $suffix.Success -or -not [int]::TryParse($suffix.Groups[1].Value,[ref]$helpLength)){throw 'Invalid HWP click field help.'}
    $at+=$suffix.Length
    if($helpLength -gt $command.Length-$at -or $command.Substring($at+$helpLength) -cne '  '){throw 'Invalid HWP click field help length.'}
    $help=$command.Substring($at,$helpLength)
    try{$null=$encoding.GetByteCount($hint);$null=$encoding.GetByteCount($help)}catch{throw 'Invalid UTF-16 in HWP click field.'}
    $id=[BitConverter]::ToUInt32($Bytes,$tail);if($id -eq 0){throw 'Missing HWP click field ID.'}
    [pscustomobject]@{Id=$id;Command=$command;Hint=$hint;Help=$help;Name=$null;NameSeen=$false}
}

function Read-HwpClickNameForAudit {
    param([Parameter(Mandatory)][byte[]]$Bytes)
    if($Bytes.Length -lt 12 -or [BitConverter]::ToString($Bytes,0,10) -cne '1B-02-01-00-00-00-00-40-01-00'){throw 'Unsupported HWP click field name record.'}
    $units=[BitConverter]::ToUInt16($Bytes,10)
    if($units -gt 2048 -or $Bytes.Length -ne 12+2*[int]$units){throw 'Invalid HWP click field name length.'}
    try{return ([Text.UnicodeEncoding]::new($false,$false,$true)).GetString($Bytes,12,2*$units)}catch{throw 'Invalid HWP click field name.'}
}

function Read-HwpxClickFieldsForAudit {
    param([Parameter(Mandatory)][Xml.XmlElement]$Paragraph)
    $fields=[Collections.Generic.List[object]]::new();$offset=0;$active=$null
    foreach($run in @($Paragraph.SelectNodes('./*[local-name()="run"]'))){
        $shape=$run.GetAttribute('charPrIDRef')
        foreach($item in @($run.ChildNodes|Where-Object {$_.NodeType -eq [Xml.XmlNodeType]::Element})){
            if($item.LocalName -ceq 't'){
                if($null -ne $active -and $shape -cne $active.Shape){throw 'Click field has mixed text styles.'}
                foreach($part in @($item.ChildNodes)){
                    if($part.NodeType -in @([Xml.XmlNodeType]::Text,[Xml.XmlNodeType]::Whitespace,[Xml.XmlNodeType]::SignificantWhitespace,[Xml.XmlNodeType]::CDATA)){$text=[string]$part.Value}
                    elseif($part.NodeType -eq [Xml.XmlNodeType]::Element -and $part.Attributes.Count -eq 0 -and $part.LocalName -cin @('lineBreak','tab')){$text=if($part.LocalName -ceq 'tab'){"`t"}else{"`n"}}
                    else{throw 'Unsupported click field text control.'}
                    $offset+=$text.Length;if($null -ne $active){$null=$active.Display.Append($text)}
                }
            }elseif($item.LocalName -ceq 'ctrl'){
                $children=@($item.ChildNodes|Where-Object {$_.NodeType -eq [Xml.XmlNodeType]::Element})
                $begins=@($children|Where-Object {$_.LocalName -ceq 'fieldBegin' -and $_.GetAttribute('type') -ceq 'CLICK_HERE'})
                if($begins.Count){
                    if($begins.Count -ne 1 -or $children.Count -ne 1 -or $null -ne $active){throw 'Ambiguous click field start.'}
                    $f=$begins[0];$id=[uint32]0
                    if(-not [uint32]::TryParse($f.GetAttribute('id'),[ref]$id) -or $id -eq 0 -or $f.GetAttribute('fieldid') -cne '627272811' -or $f.GetAttribute('editable') -cne '1' -or $f.GetAttribute('dirty') -cne '0'){throw 'Unsupported HWPX click field attributes.'}
                    $containers=@($f.SelectNodes('./*[local-name()="parameters"]'));if($containers.Count -ne 1 -or $containers[0].GetAttribute('cnt') -cne '3'){throw 'Invalid click field parameters.'}
                    $params=@($containers[0].ChildNodes|Where-Object {$_.NodeType -eq [Xml.XmlNodeType]::Element});if($params.Count -ne 3){throw 'Invalid click field parameter count.'}
                    $map=[Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
                    foreach($p in $params){$name=$p.GetAttribute('name');if($name -cnotin @('Prop','Command','Direction') -or $map.ContainsKey($name) -or @($p.ChildNodes|Where-Object {$_.NodeType -eq [Xml.XmlNodeType]::Element}).Count){throw 'Ambiguous click field parameters.'};if(($name -ceq 'Prop' -and $p.LocalName -cne 'integerParam') -or ($name -cne 'Prop' -and $p.LocalName -cne 'stringParam')){throw 'Invalid click field parameter type.'};$map[$name]=[string]$p.InnerText}
                    foreach($name in @('Prop','Command','Direction')){if(-not $map.ContainsKey($name)){throw 'Missing click field parameter.'}}
                    if($map['Prop'] -cne '9'){throw 'Invalid click field property.'}
                    $active=[pscustomobject]@{Id=$id;Start=$offset;Shape=$shape;Name=$f.GetAttribute('name');Command=$map['Command'];Hint=$map['Direction'];Display=[Text.StringBuilder]::new()}
                }elseif($null -ne $active){
                    if($children.Count -ne 1 -or $children[0].LocalName -cne 'fieldEnd' -or $children[0].GetAttribute('beginIDRef') -cne [string]$active.Id -or $children[0].GetAttribute('fieldid') -cne '627272811' -or $shape -cne $active.Shape){throw 'Mismatched click field end.'}
                    $fields.Add([pscustomobject]@{Id=$active.Id;Start=$active.Start;End=$offset;Name=$active.Name;Command=$active.Command;Hint=$active.Hint;Display=$active.Display.ToString()});$active=$null
                }
            }elseif($null -ne $active){throw 'Unsupported object inside click field.'}
        }
    }
    if($null -ne $active){throw 'Unclosed HWPX click field.'}
    @($fields)
}

function Assert-HwpClickSectionForAudit {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Records,[Parameter(Mandatory)][Xml.XmlDocument]$Target,[Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.HashSet[uint32]]$SourceIds,[Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.HashSet[uint32]]$TargetIds)
    $paragraphs=[Collections.Generic.List[object]]::new();$stack=[Collections.Generic.List[object]]::new();$active=$null
    foreach($record in $Records){
        if($null -ne $active -and $record.level -le $active.Level){$active=$null}
        if($record.tagId -eq 0x42){
            while($stack.Count -and $stack[$stack.Count-1].Level -ge $record.level){$stack.RemoveAt($stack.Count-1)}
            $p=[pscustomobject]@{Level=[int]$record.level;HasText=$false;Headers=[Collections.Generic.List[object]]::new();Anchors=[Collections.Generic.List[object]]::new()};$paragraphs.Add($p);$stack.Add($p)
        }elseif($record.tagId -eq 0x43){
            while($stack.Count -and $stack[$stack.Count-1].Level -ge $record.level){$stack.RemoveAt($stack.Count-1)}
            if(-not $stack.Count -or $stack[$stack.Count-1].HasText){throw 'Ambiguous HWP click field paragraph.'}
            $p=$stack[$stack.Count-1];$p.HasText=$true;foreach($a in @(Read-HwpFormulaTextAnchorsForAudit -Bytes $record.payload -ControlId 'klc%')){$p.Anchors.Add($a)}
        }elseif($record.tagId -eq 0x47 -and $record.payload.Length -ge 4 -and [Text.Encoding]::ASCII.GetString($record.payload,0,4) -ceq 'klc%'){
            while($stack.Count -and $stack[$stack.Count-1].Level -ge $record.level){$stack.RemoveAt($stack.Count-1)}
            if(-not $stack.Count){throw 'Orphan HWP click field header.'};$h=Read-HwpClickHeaderForAudit $record.payload
            $active=[pscustomobject]@{Level=[int]$record.level;Header=$h};$stack[$stack.Count-1].Headers.Add($h)
        }elseif($record.tagId -eq 0x57){
            if($null -eq $active -or $active.Header.NameSeen){throw 'Orphan or duplicate click field name.'}
            $active.Header.Name=Read-HwpClickNameForAudit $record.payload;$active.Header.NameSeen=$true
        }
    }
    $targetParagraphs=@($Target.SelectNodes('//*[local-name()="p"]'));if($paragraphs.Count -ne $targetParagraphs.Count){throw 'Click field paragraph count differs.'}
    $count=0
    for($i=0;$i -lt $paragraphs.Count;$i++){
        $p=$paragraphs[$i];$fields=@(Read-HwpxClickFieldsForAudit $targetParagraphs[$i]);if($p.Headers.Count -ne $p.Anchors.Count -or $p.Headers.Count -ne $fields.Count){throw 'Click field count differs.'}
        for($j=0;$j -lt $fields.Count;$j++){
            $h=$p.Headers[$j];$a=$p.Anchors[$j];$b=$fields[$j]
            if(-not $h.NameSeen -or -not $SourceIds.Add([uint32]$h.Id) -or -not $TargetIds.Add([uint32]$b.Id)){throw 'Missing name or duplicate click field ID.'}
            if($a.Display.Length -eq 0 -or $a.Start -ne $b.Start -or $a.End -ne $b.End){throw 'Unsupported or moved click field.'}
            foreach($pair in @(@($h.Name,$b.Name),@($h.Command,$b.Command),@($h.Hint,$b.Hint),@($a.Display,$b.Display))){if(-not [string]::Equals([string]$pair[0],[string]$pair[1],[StringComparison]::Ordinal)){throw 'Click field content differs.'}}
            $count++
        }
    }
    return $count
}

function Assert-HwpClickConversionForAudit {
    param([Parameter(Mandatory)][string]$SourcePath,[Parameter(Mandatory)]$Source,[Parameter(Mandatory)][string]$CandidatePath)
    Import-Module (Join-Path $PSScriptRoot 'HwpPortable.psm1') -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot 'HwpDocumentModel.psm1') -ErrorAction Stop
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $file=[IO.File]::Open($CandidatePath,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    try{
        if($file.Length -gt 100MB){throw 'HWPX package exceeds the audit limit.'}
        $zip=[IO.Compression.ZipArchive]::new($file,[IO.Compression.ZipArchiveMode]::Read,$true)
        try{
            if($zip.Entries.Count -gt 100000){throw 'HWPX package has too many entries.'}
            $compound=[Contentrium.HwpSkill.CompoundFileReader]::Open($SourcePath)
            try{
                $sourceIds=[Collections.Generic.HashSet[uint32]]::new();$targetIds=[Collections.Generic.HashSet[uint32]]::new();$pictureIds=[Collections.Generic.HashSet[uint32]]::new();$count=0
                foreach($section in @($Source.Sections)){
                    if($section.name -cnotmatch '^Section(0|[1-9][0-9]*)$'){throw 'Unsupported HWP section name.'}
                    $name='Contents/section'+$Matches[1]+'.xml';$entries=@($zip.Entries|Where-Object {$_.FullName -ceq $name})
                    if($entries.Count -ne 1 -or $entries[0].Length -gt 128MB){throw 'Missing, duplicate or oversized HWPX section.'}
                    $stream=$entries[0].Open()
                    try{$settings=[Xml.XmlReaderSettings]::new();$settings.DtdProcessing=[Xml.DtdProcessing]::Prohibit;$settings.XmlResolver=$null;$settings.MaxCharactersInDocument=128MB;$reader=[Xml.XmlReader]::Create($stream,$settings);try{$target=[Xml.XmlDocument]::new();$target.XmlResolver=$null;$target.Load($reader)}finally{$reader.Dispose()}}finally{$stream.Dispose()}
                    foreach($pic in @($target.SelectNodes('//*[local-name()="pic"]'))){$pictureId=[uint32]0;if(-not [uint32]::TryParse($pic.GetAttribute('id'),[ref]$pictureId) -or $pictureId -eq 0){throw 'Invalid HWPX picture ID.'};$null=$pictureIds.Add($pictureId)}
                    $bytes=$compound.ReadStream('BodyText',$section.name,134217728);if($Source.Compressed){$bytes=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($bytes,536870912)}
                    $count+=Assert-HwpClickSectionForAudit @(Get-HwpPortableRecords $bytes) $target $sourceIds $targetIds
                }
                if($count -eq 0){throw 'No independently verified click fields.'}
                foreach($id in $targetIds){if($pictureIds.Contains($id)){throw 'Field and picture IDs collide.'}}
                return $count
            }finally{$compound.Dispose()}
        }finally{$zip.Dispose()}
    }finally{$file.Dispose()}
}

Export-ModuleMember -Function Read-HwpClickHeaderForAudit,Read-HwpClickNameForAudit,Read-HwpxClickFieldsForAudit,Assert-HwpClickSectionForAudit,Assert-HwpClickConversionForAudit
