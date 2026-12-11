Set-StrictMode -Version Latest

# This audit reads native records and HWPX independently of the Rust worker.
function Assert-HwpHeaderFooterSectionForAudit {
    param([object[]]$Records,[Xml.XmlDocument]$Target)
    $native=[Collections.Generic.List[object]]::new();$markers=[Collections.Generic.List[object]]::new()
    $root=-1;$insideHeader=$false
    foreach($record in $Records){
        if($record.level -le 1){$insideHeader=$false}
        if($record.tagId -eq 0x42 -and $record.level -eq 0){$root++}
        if($record.tagId -eq 0x43 -and $record.level -eq 1){
            if($root -lt 0 -or ($record.payload.Length % 2) -ne 0){throw 'Invalid HWP root paragraph text.'}
            $bytes=$record.payload;$at=0;$visible=$false;$other=$false;$seenHeaderFooter=$false
            while($at -lt $bytes.Length){
                $ch=[BitConverter]::ToUInt16($bytes,$at);$extended=($ch -ge 1 -and $ch -le 9) -or $ch -eq 11 -or $ch -eq 12 -or ($ch -ge 14 -and $ch -le 23)
                $size=if($extended){16}else{2};if($at+$size -gt $bytes.Length){throw 'Truncated HWP inline control.'}
                $id=if($extended){[Text.Encoding]::ASCII.GetString($bytes,$at+2,4)}else{''}
                if($ch -eq 16 -and $id -cin @('daeh','toof')){
                    if($visible -or $other -or [BitConverter]::ToUInt16($bytes,$at+14) -ne 16){throw 'Unsupported HWP header/footer position.'}
                    $markers.Add([pscustomobject]@{paragraph=$root;kind=$id})
                    $seenHeaderFooter=$true
                }elseif($extended){
                    if($seenHeaderFooter -and $id -cin @('dces','dloc')){throw 'Unsupported HWP section or column control after header/footer.'}
                    if($root -ne 0 -or $seenHeaderFooter -or $id -cnotin @('dces','dloc')){$other=$true}
                }
                elseif($ch -ge 32 -or $ch -in @(9,10,24,30,31)){$visible=$true}
                $at+=$size
            }
        }
        if($record.tagId -eq 0x47 -and $record.payload.Length -ge 4){
            $id=[Text.Encoding]::ASCII.GetString($record.payload,0,4)
            if($id -cin @('daeh','toof')){
                if($record.level -ne 1 -or $root -lt 0 -or $record.payload.Length -ne 12){throw 'Unsupported HWP header/footer control.'}
                $flags=[BitConverter]::ToUInt32($record.payload,4)
                if($flags -gt 2){throw 'Unsupported HWP header/footer properties.'}
                $native.Add([pscustomobject]@{paragraph=$root;kind=$id;scope=[int]$flags;count=0;width=0;height=0;vertical=0})
                if($native.Count -gt 1024){throw 'Too many HWP header/footer controls.'}
                $insideHeader=$true
            }elseif($insideHeader -and $record.level -gt 1){throw 'Nested header/footer objects are not verified.'}
        }
        if($record.tagId -eq 0x48 -and $record.level -eq 2 -and $insideHeader){
            $b=$record.payload;$item=$native[$native.Count-1]
            if($item.count -ne 0 -or $b.Length -ne 34 -or [BitConverter]::ToUInt16($b,2) -ne 0){throw 'Unsupported HWP header/footer sublist.'}
            for($j=16;$j -lt $b.Length;$j++){if($b[$j] -ne 0){throw 'Unsupported HWP header/footer sublist data.'}}
            $props=[BitConverter]::ToUInt32($b,4);$count=[BitConverter]::ToUInt16($b,0)
            if($count -eq 0 -or $count -gt 1024 -or ($props -band [uint32]4294967199) -ne 0 -or ($props -shr 5) -gt 2){throw 'Unsupported HWP header/footer sublist properties.'}
            $item.count=[int]$count;$item.width=[BitConverter]::ToUInt32($b,8);$item.height=[BitConverter]::ToUInt32($b,12);$item.vertical=[int]($props -shr 5)
        }
    }
    if($native.Count -ne $markers.Count){throw 'HWP header/footer markers differ from controls.'}
    for($i=0;$i -lt $native.Count;$i++){if($native[$i].paragraph -ne $markers[$i].paragraph -or $native[$i].kind -cne $markers[$i].kind -or $native[$i].count -eq 0){throw 'HWP header/footer marker position or sublist differs.'}}
    $found=[Collections.Generic.List[object]]::new();$paragraphs=@($Target.SelectNodes('/*[local-name()="sec"]/*[local-name()="p"]'))
    for($i=0;$i -lt $paragraphs.Count;$i++){
        foreach($node in @($paragraphs[$i].SelectNodes('./*[local-name()="run"]/*[local-name()="ctrl"]/*[local-name()="header" or local-name()="footer"]'))){
            $wrapper=$node.ParentNode
            if(@($wrapper.ChildNodes|Where-Object {$_.NodeType -eq [Xml.XmlNodeType]::Element}).Count -ne 1 -or $node.Attributes.Count -ne 2 -or -not $node.HasAttribute('id') -or -not $node.HasAttribute('applyPageType')){throw 'Unsupported HWPX header/footer wrapper.'}
            $scope=switch -CaseSensitive ($node.GetAttribute('applyPageType')){'BOTH'{0};'EVEN'{1};'ODD'{2};default{throw 'Unsupported HWPX header/footer scope.'}}
            $kind=if($node.LocalName -ceq 'header'){'daeh'}else{'toof'}
            $lists=@($node.SelectNodes('./*[local-name()="subList"]'))
            if($lists.Count -ne 1 -or @($node.ChildNodes|Where-Object {$_.NodeType -eq [Xml.XmlNodeType]::Element}).Count -ne 1){throw 'Unsupported HWPX header/footer contents.'}
            $list=$lists[0]
            if($list.Attributes.Count -ne 10 -or $list.GetAttribute('textDirection') -cne 'HORIZONTAL' -or $list.GetAttribute('lineWrap') -cne 'BREAK' -or $list.GetAttribute('linkListIDRef') -cne '0' -or $list.GetAttribute('linkListNextIDRef') -cne '0' -or $list.GetAttribute('hasTextRef') -cne '0' -or $list.GetAttribute('hasNumRef') -cne '0'){throw 'Unsupported HWPX header/footer sublist.'}
            $vertical=switch -CaseSensitive ($list.GetAttribute('vertAlign')){'TOP'{0};'CENTER'{1};'BOTTOM'{2};default{throw 'Unsupported HWPX header/footer alignment.'}}
            $width=[uint32]0;$height=[uint32]0
            if(-not [uint32]::TryParse($list.GetAttribute('textWidth'),[ref]$width) -or -not [uint32]::TryParse($list.GetAttribute('textHeight'),[ref]$height)){throw 'Invalid HWPX header/footer size.'}
            $paras=@($list.SelectNodes('./*[local-name()="p"]'))
            if($paras.Count -eq 0 -or $paras.Count -ne @($list.ChildNodes|Where-Object {$_.NodeType -eq [Xml.XmlNodeType]::Element}).Count){throw 'Unsupported HWPX header/footer paragraph content.'}
            $found.Add([pscustomobject]@{paragraph=$i;kind=$kind;scope=$scope;count=$paras.Count;width=$width;height=$height;vertical=$vertical})
        }
    }
    if(@($Target.SelectNodes('//*[local-name()="header" or local-name()="footer"]')).Count -ne $found.Count -or $native.Count -ne $found.Count){throw 'HWP and HWPX header/footer count differs.'}
    for($i=0;$i -lt $native.Count;$i++){
        foreach($property in @('paragraph','kind','scope','count','width','height','vertical')){if($native[$i].$property -cne $found[$i].$property){throw "HWP and HWPX header/footer $property differs."}}
    }
    return $native.Count
}

function Assert-HwpHeaderFooterConversionForAudit {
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
                    $name='Contents/section'+$Matches[1]+'.xml';$entries=@($zip.Entries|Where-Object {$_.FullName -ceq $name})
                    if($entries.Count -ne 1 -or $entries[0].Length -gt 128MB){throw 'Missing, duplicated or oversized HWPX section.'}
                    $stream=$entries[0].Open()
                    try{$settings=[Xml.XmlReaderSettings]::new();$settings.DtdProcessing=[Xml.DtdProcessing]::Prohibit;$settings.XmlResolver=$null;$settings.MaxCharactersInDocument=128MB;$reader=[Xml.XmlReader]::Create($stream,$settings);try{$target=[Xml.XmlDocument]::new();$target.XmlResolver=$null;$target.Load($reader)}finally{$reader.Dispose()}}finally{$stream.Dispose()}
                    $bytes=$compound.ReadStream('BodyText',$section.name,134217728)
                    if($Source.Compressed){$bytes=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($bytes,536870912)}
                    $count+=Assert-HwpHeaderFooterSectionForAudit @(Get-HwpPortableRecords $bytes) $target
                }
                if($count -eq 0){throw 'No independently verified header/footer controls.'}
                return $count
            }finally{$compound.Dispose()}
        }finally{$zip.Dispose()}
    }finally{$file.Dispose()}
}
Export-ModuleMember -Function Assert-HwpHeaderFooterSectionForAudit,Assert-HwpHeaderFooterConversionForAudit
