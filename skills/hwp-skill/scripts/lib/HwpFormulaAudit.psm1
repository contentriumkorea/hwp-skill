Set-StrictMode -Version Latest

# Independent source-to-output checks for narrowly supported formula fields.
# Comparison does not establish native Hancom recalculation behavior.
function Read-HwpFormulaHeaderForAudit {
    [CmdletBinding()]
    param([Parameter(Mandatory)][byte[]]$Bytes)
    if($Bytes.Length -lt 19 -or [Text.Encoding]::ASCII.GetString($Bytes,0,4) -cne 'umf%'){
        throw [IO.InvalidDataException]::new('Not a complete HWP formula header.')
    }
    $count=[int][BitConverter]::ToUInt16($Bytes,9)
    if($count -gt 32768){throw [IO.InvalidDataException]::new('HWP formula command exceeds the audit limit.')}
    $tail=11+2*$count
    if($tail+8 -ne $Bytes.Length){throw [IO.InvalidDataException]::new('Unexpected HWP formula header length.')}
    $encoding=[Text.UnicodeEncoding]::new($false,$false,$true)
    try {$command=$encoding.GetString($Bytes,11,2*$count)}
    catch {throw [IO.InvalidDataException]::new('Invalid UTF-16 in HWP formula command.')}
    $a=$command.IndexOf('??',[StringComparison]::Ordinal)
    $b=$command.IndexOf(';;',[StringComparison]::Ordinal)
    if(-not $command.StartsWith('=',[StringComparison]::Ordinal) -or $a -le 1 -or $b -lt $a+2 -or
       $command.IndexOf('??',$a+1,[StringComparison]::Ordinal) -ge 0 -or
       $command.IndexOf(';;',$b+1,[StringComparison]::Ordinal) -ge 0){
        throw [IO.InvalidDataException]::new('Unsupported or ambiguous HWP formula command.')
    }
    $properties=[BitConverter]::ToUInt32($Bytes,4);$id=[BitConverter]::ToUInt32($Bytes,$tail)
    if($properties -ne 0 -or $Bytes[8] -ne 8 -or $id -eq 0 -or $id -gt [int]::MaxValue -or [BitConverter]::ToUInt32($Bytes,$tail+4) -ne 0){
        throw [IO.InvalidDataException]::new('Unverified HWP formula properties or identifier.')
    }
    [pscustomobject]@{
        Id=[uint32]$id;Command=$command;Formula=$command.Substring(0,$a)
        ResultFormat=$command.Substring($a+2,$b-$a-2);LastResult=$command.Substring($b+2)
    }
}

function Read-HwpFormulaTextAnchorsForAudit {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes,[ValidateSet('umf%','klc%','klh%')][string]$ControlId='umf%')
    if(($Bytes.Length % 2) -ne 0){throw [IO.InvalidDataException]::new('Odd HWP paragraph byte length.')}
    $fields=[Collections.Generic.List[object]]::new();$total=[int]($Bytes.Length/2)
    $unit=0;$visible=0;$active=$null;$fieldDepth=0
    while($unit -lt $total){
        $code=[BitConverter]::ToUInt16($Bytes,2*$unit)
        if($code -ge 32){
            if($null -ne $active){$null=$active.Display.Append([char]$code)}
            $visible++;$unit++;continue
        }
        $isExtended=$code -in @(1,2,3,4,5,6,7,8,9,11,12,14,15,16,17,18,19,20,21,22,23)
        $skip=if($isExtended){8}else{1}
        if($unit+$skip -gt $total){throw [IO.InvalidDataException]::new('Truncated HWP paragraph control.')}
        if($code -eq 3){
            $fieldDepth++
            if($null -ne $active){throw [IO.InvalidDataException]::new('Nested control inside HWP formula.')}
            if([Text.Encoding]::ASCII.GetString($Bytes,2*$unit+2,4) -ceq $ControlId){
                if($fieldDepth -ne 1){throw [IO.InvalidDataException]::new('HWP formula is nested in another field.')}
                $active=[pscustomobject]@{Start=$visible;End=$null;Display=[Text.StringBuilder]::new()}
                $fields.Add($active)
            }
        }elseif($code -eq 4){
            if($fieldDepth -le 0){throw [IO.InvalidDataException]::new('Unmatched HWP field end.')}
            if($null -ne $active){$active.End=$visible;$active=$null}
            $fieldDepth--
        }elseif($null -ne $active -and $code -notin @(9,10)){
            throw [IO.InvalidDataException]::new('Unverified control inside HWP formula body.')
        }
        if($code -in @(9,10,24,30,31)){
            if($null -ne $active){$null=$active.Display.Append($(if($code -eq 9){"`t"}else{"`n"}))}
            $visible++
        }
        $unit+=$skip
    }
    if($fieldDepth -ne 0 -or $null -ne $active){throw [IO.InvalidDataException]::new('Unclosed HWP field.')}
    foreach($field in $fields){
        $display=$field.Display.ToString()
        try{$null=([Text.UnicodeEncoding]::new($false,$false,$true)).GetByteCount($display)}
        catch{throw [IO.InvalidDataException]::new('Invalid UTF-16 in HWP formula display.')}
        [pscustomobject]@{Start=$field.Start;End=$field.End;Display=$display}
    }
}

function Read-HwpxFormulaAnchorsForAudit {
    [CmdletBinding()]
    param([Parameter(Mandatory)][Xml.XmlElement]$Paragraph)
    if($Paragraph.LocalName -cne 'p'){throw [IO.InvalidDataException]::new('Expected an HWPX paragraph.')}
    $fields=[Collections.Generic.List[object]]::new();$offset=0;$active=$null
    foreach($run in @($Paragraph.SelectNodes('./*[local-name()="run"]'))){
        $shape=$run.GetAttribute('charPrIDRef')
        foreach($item in @($run.ChildNodes|Where-Object {$_.NodeType -eq [Xml.XmlNodeType]::Element})){
            if($item.LocalName -ceq 't'){
                if($null -ne $active -and $shape -cne $active.CharShape){throw [IO.InvalidDataException]::new('HWPX formula contains mixed character styles.')}
                foreach($part in @($item.ChildNodes)){
                    $text=switch($part.NodeType){
                        {$_ -in @([Xml.XmlNodeType]::Text,[Xml.XmlNodeType]::Whitespace,[Xml.XmlNodeType]::SignificantWhitespace,[Xml.XmlNodeType]::CDATA)} {[string]$part.Value;break}
                        ([Xml.XmlNodeType]::Element) {
                            if($part.LocalName -ceq 'lineBreak' -and $part.Attributes.Count -eq 0){"`n"}
                            elseif($part.LocalName -ceq 'tab' -and $part.Attributes.Count -eq 0){"`t"}
                            else{throw [IO.InvalidDataException]::new('Unverified HWPX inline text control.')}
                            break
                        }
                        default {throw [IO.InvalidDataException]::new('Unverified HWPX text node.')}
                    }
                    if($null -ne $active){$null=$active.Builder.Append($text)}
                    $offset+=([string]$text).Length
                }
            }elseif($item.LocalName -ceq 'ctrl'){
                $children=@($item.ChildNodes|Where-Object {$_.NodeType -eq [Xml.XmlNodeType]::Element})
                $begin=@($children|Where-Object {$_.LocalName -ceq 'fieldBegin' -and $_.GetAttribute('type') -ceq 'FORMULA'})
                if($begin.Count -gt 0){
                    if($begin.Count -ne 1 -or $children.Count -ne 1 -or $null -ne $active){throw [IO.InvalidDataException]::new('Ambiguous HWPX formula begin.')}
                    $f=$begin[0];$id=[uint32]0
                    if(-not [uint32]::TryParse($f.GetAttribute('id'),[ref]$id) -or $id -eq 0 -or $id -gt [int]::MaxValue -or
                       $f.GetAttribute('fieldid') -cne '627469685' -or $f.GetAttribute('editable') -cne '0' -or $f.GetAttribute('dirty') -cne '0'){
                        throw [IO.InvalidDataException]::new('Unverified HWPX formula attributes.')
                    }
                    $container=@($f.SelectNodes('./*[local-name()="parameters"]'))
                    if($container.Count -ne 1 -or $container[0].GetAttribute('cnt') -cne '5'){throw [IO.InvalidDataException]::new('Unverified HWPX formula parameters.')}
                    $params=@($container[0].ChildNodes|Where-Object {$_.NodeType -eq [Xml.XmlNodeType]::Element})
                    if($params.Count -ne 5){throw [IO.InvalidDataException]::new('Wrong HWPX formula parameter count.')}
                    $map=[Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
                    foreach($param in $params){
                        $name=$param.GetAttribute('name')
                        if($map.ContainsKey($name) -or @($param.ChildNodes|Where-Object {$_.NodeType -eq [Xml.XmlNodeType]::Element}).Count -gt 0){throw [IO.InvalidDataException]::new('Ambiguous HWPX formula parameter.')}
                        if(($name -ceq 'Prop' -and $param.LocalName -cne 'integerParam') -or ($name -cne 'Prop' -and $param.LocalName -cne 'stringParam')){throw [IO.InvalidDataException]::new('Unexpected HWPX formula parameter type.')}
                        $map[$name]=[string]$param.InnerText
                    }
                    foreach($name in @('Prop','Command','Formula','ResultFormat','LastResult')){if(-not $map.ContainsKey($name)){throw [IO.InvalidDataException]::new('Missing HWPX formula parameter.')}}
                    if($map['Prop'] -cne '8' -or -not [string]::Equals($map['Command'],($map['Formula']+'??'+$map['ResultFormat']+';;'+$map['LastResult']),[StringComparison]::Ordinal)){throw [IO.InvalidDataException]::new('Inconsistent HWPX formula command.')}
                    $active=[pscustomobject]@{Id=$id;Command=$map['Command'];Formula=$map['Formula'];ResultFormat=$map['ResultFormat'];LastResult=$map['LastResult'];Start=$offset;CharShape=$shape;Builder=[Text.StringBuilder]::new()}
                }elseif($null -ne $active){
                    if($children.Count -ne 1 -or $children[0].LocalName -cne 'fieldEnd' -or $children[0].GetAttribute('beginIDRef') -cne [string]$active.Id -or $children[0].GetAttribute('fieldid') -cne '627469685' -or $shape -cne $active.CharShape){throw [IO.InvalidDataException]::new('Mismatched HWPX formula end.')}
                    $fields.Add([pscustomobject]@{Id=$active.Id;Command=$active.Command;Formula=$active.Formula;ResultFormat=$active.ResultFormat;LastResult=$active.LastResult;Start=$active.Start;End=$offset;Display=$active.Builder.ToString();CharShape=$active.CharShape})
                    $active=$null
                }
            }elseif($null -ne $active){throw [IO.InvalidDataException]::new('Unverified object inside HWPX formula.')}
        }
    }
    if($null -ne $active){throw [IO.InvalidDataException]::new('Unclosed HWPX formula field.')}
    @($fields)
}

function Assert-HwpFormulaParagraphForAudit {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$SourceHeaders,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$SourceAnchors,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$TargetAnchors,
        [Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.HashSet[uint32]]$SeenIds
    )
    if($SourceHeaders.Count -ne $SourceAnchors.Count -or $SourceHeaders.Count -ne $TargetAnchors.Count){throw [IO.InvalidDataException]::new('Formula count differs in a paragraph.')}
    for($i=0;$i -lt $SourceHeaders.Count;$i++){
        $header=$SourceHeaders[$i];$source=$SourceAnchors[$i];$target=$TargetAnchors[$i]
        if(-not $SeenIds.Add([uint32]$header.Id)){throw [IO.InvalidDataException]::new('Duplicate source formula ID.')}
        if($header.Id -ne $target.Id -or $source.Start -ne $target.Start -or $source.End -ne $target.End){throw [IO.InvalidDataException]::new('Formula ID or position differs.')}
        foreach($name in @('Command','Formula','ResultFormat','LastResult')){
            if(-not [string]::Equals([string]$header.$name,[string]$target.$name,[StringComparison]::Ordinal)){throw [IO.InvalidDataException]::new("Formula $name differs.")}
        }
        if(-not [string]::Equals([string]$source.Display,[string]$target.Display,[StringComparison]::Ordinal)){throw [IO.InvalidDataException]::new('Formula displayed text differs.')}
    }
    return $true
}

function Assert-HwpFormulaSectionForAudit {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Records,
        [Parameter(Mandatory)][Xml.XmlDocument]$Target,
        [Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.HashSet[uint32]]$SeenIds
    )
    $paragraphs=[Collections.Generic.List[object]]::new();$stack=[Collections.Generic.List[object]]::new()
    foreach($record in $Records){
        if($record.tagId -eq 0x42){
            while($stack.Count -gt 0 -and $stack[$stack.Count-1].Level -ge $record.level){$stack.RemoveAt($stack.Count-1)}
            $current=[pscustomobject]@{Level=[int]$record.level;HasText=$false;Headers=[Collections.Generic.List[object]]::new();Anchors=[Collections.Generic.List[object]]::new()}
            $paragraphs.Add($current);$stack.Add($current)
        }elseif($record.tagId -eq 0x43){
            while($stack.Count -gt 0 -and $stack[$stack.Count-1].Level -ge $record.level){$stack.RemoveAt($stack.Count-1)}
            if($stack.Count -eq 0 -or $stack[$stack.Count-1].HasText){throw [IO.InvalidDataException]::new('Ambiguous HWP paragraph text record.')}
            $current=$stack[$stack.Count-1]
            $current.HasText=$true
            foreach($anchor in @(Read-HwpFormulaTextAnchorsForAudit $record.payload)){$current.Anchors.Add($anchor)}
        }elseif($record.tagId -eq 0x47 -and $record.payload.Length -ge 4 -and [Text.Encoding]::ASCII.GetString($record.payload,0,4) -ceq 'umf%'){
            while($stack.Count -gt 0 -and $stack[$stack.Count-1].Level -ge $record.level){$stack.RemoveAt($stack.Count-1)}
            if($stack.Count -eq 0){throw [IO.InvalidDataException]::new('HWP formula header lacks a paragraph.')}
            $stack[$stack.Count-1].Headers.Add((Read-HwpFormulaHeaderForAudit $record.payload))
        }
    }
    $targetParagraphs=@($Target.SelectNodes('//*[local-name()="p"]'))
    if($paragraphs.Count -ne $targetParagraphs.Count){throw [IO.InvalidDataException]::new('Formula audit paragraph count differs.')}
    $count=0
    for($i=0;$i -lt $paragraphs.Count;$i++){
        $p=$paragraphs[$i];$targetFields=@(Read-HwpxFormulaAnchorsForAudit $targetParagraphs[$i])
        $null=Assert-HwpFormulaParagraphForAudit @($p.Headers) @($p.Anchors) $targetFields $SeenIds
        $count+=$targetFields.Count
    }
    return $count
}

function Assert-HwpFormulaConversionForAudit {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$SourcePath,[Parameter(Mandatory)]$Source,[Parameter(Mandatory)][string]$CandidatePath)
    Import-Module (Join-Path $PSScriptRoot 'HwpPortable.psm1') -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot 'HwpDocumentModel.psm1') -ErrorAction Stop
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $file=[IO.File]::Open($CandidatePath,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    try{
        if($file.Length -gt 100MB){throw [IO.InvalidDataException]::new('HWPX package exceeds the audit limit.')}
        $zip=[IO.Compression.ZipArchive]::new($file,[IO.Compression.ZipArchiveMode]::Read,$true)
        try{
            if($zip.Entries.Count -gt 100000){throw [IO.InvalidDataException]::new('HWPX package has too many entries.')}
            $compound=[Contentrium.HwpSkill.CompoundFileReader]::Open($SourcePath)
            try{
                $seen=[Collections.Generic.HashSet[uint32]]::new();$otherIds=[Collections.Generic.HashSet[uint32]]::new();$count=0
                foreach($section in @($Source.Sections)){
                    if($section.name -cnotmatch '^Section(0|[1-9][0-9]*)$'){throw [IO.InvalidDataException]::new('Unsupported HWP section name.')}
                    $name='Contents/section'+$Matches[1]+'.xml'
                    $entries=@($zip.Entries|Where-Object {$_.FullName -ceq $name})
                    if($entries.Count -ne 1 -or $entries[0].Length -gt 128MB){throw [IO.InvalidDataException]::new('Missing, duplicated or oversized HWPX section.')}
                    $stream=$entries[0].Open()
                    try{
                        $settings=[Xml.XmlReaderSettings]::new();$settings.DtdProcessing=[Xml.DtdProcessing]::Prohibit;$settings.XmlResolver=$null;$settings.MaxCharactersInDocument=128MB
                        $reader=[Xml.XmlReader]::Create($stream,$settings)
                        try{$target=[Xml.XmlDocument]::new();$target.XmlResolver=$null;$target.Load($reader)}finally{$reader.Dispose()}
                    }finally{$stream.Dispose()}
                    foreach($node in @($target.SelectNodes('//*[local-name()="pic" or (local-name()="fieldBegin" and @type!="FORMULA")]'))){
                        $other=[uint32]0
                        if(-not [uint32]::TryParse($node.GetAttribute('id'),[ref]$other) -or $other -eq 0){throw [IO.InvalidDataException]::new('Invalid non-formula object ID.')}
                        $null=$otherIds.Add($other)
                    }
                    $bytes=$compound.ReadStream('BodyText',$section.name,134217728)
                    if($Source.Compressed){$bytes=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($bytes,536870912)}
                    $count+=Assert-HwpFormulaSectionForAudit @(Get-HwpPortableRecords $bytes) $target $seen
                }
                if($count -eq 0){throw [IO.InvalidDataException]::new('No independently verified HWP formula fields.')}
                foreach($id in $seen){if($otherIds.Contains($id)){throw [IO.InvalidDataException]::new('Formula and other object IDs collide.')}}
                return $count
            }finally{$compound.Dispose()}
        }finally{$zip.Dispose()}
    }finally{$file.Dispose()}
}

Export-ModuleMember -Function Read-HwpFormulaHeaderForAudit,Read-HwpFormulaTextAnchorsForAudit,Read-HwpxFormulaAnchorsForAudit,Assert-HwpFormulaParagraphForAudit,Assert-HwpFormulaSectionForAudit,Assert-HwpFormulaConversionForAudit
