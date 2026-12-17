# Verify saved dynamic fields only. Never read user profile values or evaluate commands.
function Get-HwpDynamicFieldDefinition {
    param([byte[]]$Bytes)
    if($Bytes.Length -lt 19 -or $Bytes.Length -gt 275 -or [BitConverter]::ToUInt32($Bytes,4) -ne 0 -or $Bytes[8] -ne 8){
        throw 'Invalid automatic field state.'
    }
    $len=2*[BitConverter]::ToUInt16($Bytes,9)
    if($Bytes.Length -ne 19+$len -or [BitConverter]::ToUInt32($Bytes,15+$len) -ne 0){throw 'Invalid automatic field data.'}
    $id=[BitConverter]::ToUInt32($Bytes,11+$len)
    if(!$id){throw 'Missing automatic field identity.'}
    $tag=[Text.Encoding]::ASCII.GetString($Bytes,0,4)
    $command=[Text.UnicodeEncoding]::new($false,$false,$true).GetString($Bytes,11,$len)
    $params=[ordered]@{Prop='8';Command=$command}
    if($tag -ceq 'rsu%'){
        if($command -cnotin @('$UserName','$OfficeAddress','$HomeAddress','$Company','$Position','$Department','$HomeTelephone','$OfficeTelephone')){
            throw 'Unverified user information category.'
        }
        $type='USER_INFO'
        $params.Category=$command
    }elseif($tag -cin @('tdd%','etd%')){
        $type=if($tag -ceq 'etd%'){'DATE'}else{'DOC_DATE'}
        $params.DateNation='KOR'
        $params.DateFormat=switch -CaseSensitive ($command){
            ':1년 2월 3일;만든 날짜' {'YYYY년 M월 D일'}
            ':1년 2월 3일' {'YYYY년 M월 D일'}
            '\:1년 2월 3일;0;' {'YYYY년 M월 D일'}
            ':1년 2월 3일 (6);만든 날짜' {'YYYY년 M월 D일 (E)'}
            '\:1년 2월 3일 (6);0;' {'YYYY년 M월 D일 (E)'}
            ':!년 2월 3일;만든 날짜' {'YY년 M월 D일'}
            '\:1年 2月 3日;0;' {'YYYY年 M月 D日'}
            default {throw 'Unverified date format.'}
        }
    }else{throw 'Unsupported automatic field.'}
    return [pscustomobject]@{marker=3;name='';id=[string]$id;kind=[string][BitConverter]::ToUInt32($Bytes,0);type=$type;params=$params}
}

function Assert-HwpDynamicFieldNode {
    param([Xml.XmlElement]$Node,$Field,[Xml.XmlNamespaceManager]$Ns)
    Assert-HwpPresentationAttributes $Node @{
        id=$Field.id;type=$Field.type;name=$Field.name;editable='1';dirty='0';zorder='-1';fieldid=$Field.kind;metaTag=''
    }
    $params=$Node.SelectNodes('hp:parameters',$Ns)
    if($params.Count -ne 1 -or $Node.SelectNodes('*').Count -ne 1){throw 'Invalid automatic field parameter list.'}
    $count=$Field.params.Count
    Assert-HwpPresentationAttributes $params[0] @{cnt=[string]$count;name=''}
    $items=$params[0].SelectNodes('*')
    if($items.Count -ne $count){throw 'Automatic field parameter count differs.'}
    $index=0
    foreach($key in $Field.params.Keys){
        $item=$items[$index]
        $name=if($index -eq 0){'integerParam'}else{'stringParam'}
        $index++
        Assert-HwpPresentationAttributes $item @{name=$key}
        if($item.NamespaceURI -cne $Ns.LookupNamespace('hp') -or $item.LocalName -cne $name -or
           $item.SelectNodes('*').Count -ne 0 -or -not [string]::Equals($item.InnerText,$Field.params[$key],[StringComparison]::Ordinal)){
            throw 'Automatic field parameter changed.'
        }
    }
}

function Assert-HwpDynamicFieldParagraph {
    param([Xml.XmlElement]$Paragraph,$Entry,[Xml.XmlNamespaceManager]$Ns)
    $text=$Entry.text
    $styles=$Entry.styles
    $runs=$Paragraph.SelectNodes('hp:run',$Ns)
    if(!$text -or $text.Length -gt 524288 -or $text.Length % 2 -or !$styles -or $styles.Length -ne 8*$runs.Count -or
       $runs.Count -ne $Paragraph.SelectNodes('*').Count -or $Entry.header.Length -ne 24 -or
       ([BitConverter]::ToUInt32($Entry.header,0) -band 0x7FFFFFFF) -ne $text.Length/2 -or
       [BitConverter]::ToUInt16($Entry.header,12) -ne $runs.Count -or [BitConverter]::ToUInt16($text,$text.Length-2) -ne 13){
        throw 'Invalid field paragraph lengths.'
    }
    $offset=0
    $next=0
    $open=$false
    $prefix=0
    $unicode=[Text.UnicodeEncoding]::new($false,$false,$true)
    for($i=0;$i -lt $runs.Count;$i++){
        $run=$runs[$i]
        if([BitConverter]::ToUInt32($styles,8*$i) -ne $offset/2){throw 'Automatic field style offset differs.'}
        Assert-HwpPresentationAttributes $run @{charPrIDRef=[string][BitConverter]::ToUInt32($styles,8*$i+4)}
        foreach($item in $run.SelectNodes('*')){
            if($item.NamespaceURI -cne $Ns.LookupNamespace('hp')){throw 'Unexpected automatic field namespace.'}
            if($item.LocalName -ceq 'secPr' -or $item.SelectSingleNode('self::hp:ctrl/hp:colPr',$Ns)){
                $kind=if(!$prefix){'dces'}else{'dloc'}
                if($prefix -gt 1 -or $i -ne 0 -or $offset -ne 16*$prefix -or $offset+16 -gt $text.Length-2 -or
                   ($item.LocalName -ceq 'secPr') -ne ($prefix -eq 0) -or ($prefix -and $item.ChildNodes.Count -ne 1) -or
                   [BitConverter]::ToUInt16($text,$offset) -ne 2 -or [BitConverter]::ToUInt16($text,$offset+14) -ne 2 -or
                   [BitConverter]::ToUInt64($text,$offset+6) -ne 0 -or [Text.Encoding]::ASCII.GetString($text,$offset+2,4) -cne $kind){
                    throw 'Unexpected section marker in inline paragraph.'
                }
                $offset+=16
                $prefix++
                continue
            }
            if($item.LocalName -ceq 't'){
                $tab=$item.SelectSingleNode('hp:tab',$Ns)
                if($tab){
                    if($item.ChildNodes.Count -ne 1 -or $tab.HasChildNodes -or $offset+16 -gt $text.Length-2 -or
                       [BitConverter]::ToUInt16($text,$offset) -ne 9 -or
                       [BitConverter]::ToString($text,$offset+6,10) -cne '00-01-00-00-00-00-00-00-09-00'){throw 'Invalid tab in field paragraph.'}
                    $width=[BitConverter]::ToUInt32($text,$offset+2)
                    if($width -gt 1000000){throw 'Excessive tab width.'}
                    Assert-HwpPresentationAttributes $tab @{width=[string]$width;leader='0';type='1'}
                    $offset+=16
                    continue
                }
                $size=$item.InnerText.Length*2
                if($item.SelectNodes('*').Count -or $offset+$size -gt $text.Length-2 -or
                   -not [string]::Equals($item.InnerText,$unicode.GetString($text,$offset,$size),[StringComparison]::Ordinal)){
                    throw 'Saved automatic field text differs.'
                }
                $offset+=$size
                continue
            }
            if($next -ge $Entry.fields.Count -or $offset+16 -gt $text.Length-2){throw 'Unmatched automatic field.'}
            $field=$Entry.fields[$next]
            $code=if($open){4}else{$field.marker}
            if($open -and $field.type -ceq 'CLICK_HERE'){
                $endMarker=if($field.params.Contains('HelpState')){'04-00-6B-6C-63-25-01-00-00-00-00-00-00-00-04-00'}else{'04-00-6B-6C-63-09-01-00-00-00-00-00-00-00-04-00'}
                if([BitConverter]::ToString($text,$offset,16) -cne $endMarker -or
                   ![string]::Equals($unicode.GetString($text,$displayStart,$offset-$displayStart),$field.params.Direction,[StringComparison]::Ordinal)){
                    throw 'Click prompt display or end marker differs.'
                }
            }elseif($open -and $field.type -cin @('DATE','DOC_DATE','USER_INFO') -and
                [BitConverter]::ToUInt16($text,$offset) -eq 4 -and [BitConverter]::ToUInt16($text,$offset+14) -eq 4 -and
                [BitConverter]::ToUInt64($text,$offset+6) -eq 0 -and
                [BitConverter]::ToUInt32($text,$offset+2) -eq (([uint32]$field.kind -band 0x00ffffff) -bor 0x08000000)){
                # Legacy automatic field end, retaining the matching three ID bytes.
            }elseif([BitConverter]::ToUInt16($text,$offset) -ne $code -or
               [BitConverter]::ToUInt16($text,$offset+14) -ne $code -or
               [BitConverter]::ToUInt64($text,$offset+6) -ne 0 -or
               [string][BitConverter]::ToUInt32($text,$offset+2) -cne $field.kind){throw 'Automatic field marker differs.'}
            $offset+=16
            if($field.marker -ne 3){
                Assert-HwpInlineMarkNode $item $field $Ns
                $next++
                continue
            }
            if($item.LocalName -cne 'ctrl' -or $item.ChildNodes.Count -ne 1){throw 'Invalid field control wrapper.'}
            Assert-HwpPresentationAttributes $item @{}
            if(!$open){
                $begin=$item.SelectSingleNode('hp:fieldBegin',$Ns)
                if(!$begin){throw 'Missing automatic field start.'}
                $displayStart=$offset
                Assert-HwpDynamicFieldNode $begin $field $Ns
            }else{
                $end=$item.SelectSingleNode('hp:fieldEnd',$Ns)
                if(!$end -or $end.HasChildNodes){throw 'Invalid automatic field end.'}
                Assert-HwpPresentationAttributes $end @{beginIDRef=$field.id;fieldid=$field.kind}
                $next++
            }
            $open=!$open
        }
    }
    if($prefix -eq 1 -or $open -or $next -ne $Entry.fields.Count -or $offset -ne $text.Length-2){throw 'Automatic field extent differs.'}
}

function Assert-HwpDynamicFields {
    param([object[]]$Records,[Xml.XmlDocument]$Target,[Collections.Generic.HashSet[string]]$Identities,[ref]$MarkCount,[ref]$PromptCount)
    $ns=[Xml.XmlNamespaceManager]::new($Target.NameTable)
    $ns.AddNamespace('hp','http://www.hancom.co.kr/hwpml/2011/paragraph')
    $nodes=$Target.SelectNodes('//hp:fieldBegin[@type="USER_INFO" or @type="DATE" or @type="DOC_DATE"]',$ns)
    $headers=@($Records|Where-Object {$_.tagId -eq 0x47 -and $_.payload.Length -ge 4 -and
        [Text.Encoding]::ASCII.GetString($_.payload,0,4) -cin @('rsu%','tdd%','etd%')})
    if($headers.Count -ne $nodes.Count -or $headers.Count+$Identities.Count -gt 4096){throw 'Automatic field count differs.'}
    $prompts=@($Records|Where-Object {$_.tagId -eq 0x47 -and $_.payload.Length -ge 8 -and
        [Text.Encoding]::ASCII.GetString($_.payload,0,4) -ceq 'klc%' -and [BitConverter]::ToUInt32($_.payload,4) -eq 1})
    $fieldTags=@('rsu%','tdd%','etd%')
    $numFields=$headers.Count+$prompts.Count
    if($numFields+$Identities.Count -gt 4096){throw 'Field count limit exceeded.'}
    if($prompts.Count){
        if($Target.SelectNodes('//hp:fieldBegin[@type="CLICK_HERE"]',$ns).Count -ne $prompts.Count){throw 'Click prompt count differs.'}
        $fieldTags+='klc%'
        Import-Module (Join-Path $PSScriptRoot 'HwpClickHereAudit.psm1') -ErrorAction Stop
    }
    if($null -ne $PromptCount){$PromptCount.Value=$prompts.Count}
    $tags=@('spct','tudt','mxdi','mkob','onta')
    $marks=@($Records|Where-Object {$_.tagId -eq 0x47 -and $_.payload.Length -ge 4 -and
        [Text.Encoding]::ASCII.GetString($_.payload,0,4) -cin $tags})
    $count=$Target.SelectNodes('//hp:compose|//hp:dutmal|//hp:indexmark|//hp:bookmark|//hp:autoNum',$ns).Count
    if($marks.Count -ne $count -or $count -gt 4096){throw 'Inline control count differs.'}
    if($null -ne $MarkCount){$MarkCount.Value=$count}
    if(!$numFields -and !$count){return 0}
    if($numFields -and ($Target.SelectNodes('//hp:fieldBegin',$ns).Count -ne $numFields -or $Target.SelectNodes('//hp:fieldEnd',$ns).Count -ne $numFields)){
        throw 'Mixed field types are not supported.'
    }
    $paragraphs=$Target.SelectNodes('//hp:p',$ns)
    $paragraphNumber=-1
    $current=$null
    $entries=[Collections.Generic.List[object]]::new()
    for($r=0;$r -lt $Records.Count;$r++){
        $rec=$Records[$r]
        if($rec.tagId -eq 0x42){
            $paragraphNumber++
            $current=@{index=$paragraphNumber;header=$rec.payload;level=$rec.level+1;text=$null;styles=$null;fields=$null;invalid=$false}
        }elseif($rec.tagId -eq 0x43 -and $current){
            if($current.text -or $current.level -ne $rec.level){$current.invalid=$true}
            $current.text=$rec.payload
        }elseif($rec.tagId -eq 0x44 -and $current){
            if($current.styles -or $current.level -ne $rec.level){$current.invalid=$true}
            $current.styles=$rec.payload
        }elseif($rec.tagId -eq 0x47 -and $rec.payload.Length -ge 4 -and
                 [Text.Encoding]::ASCII.GetString($rec.payload,0,4) -cin ($tags+$fieldTags)){
            if(!$current -or $rec.level -ne $current.level){throw 'Unexpected automatic field depth.'}
            if($null -eq $current.fields){
                $current.fields=[Collections.Generic.List[object]]::new()
                $entries.Add($current)
            }
            if([Text.Encoding]::ASCII.GetString($rec.payload,0,4) -cin $tags){
                $metadata=$null
                if($r+1 -lt $Records.Count -and $Records[$r+1].tagId -eq 0x57){
                    if($Records[$r+1].level -ne $rec.level+1){throw 'Invalid inline metadata depth.'}
                    $metadata=$Records[$r+1].payload
                }
                $field=Get-HwpInlineMarkDefinition $rec.payload $metadata
            }else{
                if([Text.Encoding]::ASCII.GetString($rec.payload,0,4) -ceq 'klc%'){
                    $definition=Read-HwpClickHeaderForAudit -Bytes $rec.payload -Prompt
                    if($r+1 -lt $Records.Count -and $Records[$r+1].tagId -eq 0x57 -and $Records[$r+1].level -eq $rec.level+1){
                        $name=Read-HwpClickNameForAudit $Records[$r+1].payload
                    }elseif($definition.LegacyHelp -and $rec.level -eq 1 -and $r+1 -lt $Records.Count -and $Records[$r+1].tagId -eq 0x42 -and $Records[$r+1].level -eq 0){
                        $name=''
                    }else{throw 'Missing click prompt name record.'}
                    if(($definition.Help.Length -and !$definition.LegacyHelp) -or !$definition.Hint.Length -or $definition.Hint.Contains(' XML:set:')){
                        throw 'Unverified click prompt metadata.'
                    }
                    $field=[pscustomobject]@{id=[string]$definition.Id;type='CLICK_HERE';marker=3;kind='627272811';name=$name
                        params=[ordered]@{Prop='9';Command=$definition.Command;Direction=$definition.Hint}}
                    if($definition.LegacyHelp){$field.params.HelpState=$definition.Help}
                }else{
                    $field=Get-HwpDynamicFieldDefinition $rec.payload
                }
                if(!$Identities.Add($field.id)){throw 'Duplicate automatic field id.'}
            }
            $current.fields.Add($field)
        }
    }
    if($paragraphNumber+1 -ne $paragraphs.Count){throw 'Automatic field paragraph count differs.'}
    foreach($entry in $entries){
        if($entry.invalid){throw 'Invalid automatic field run list.'}
        Assert-HwpDynamicFieldParagraph $paragraphs[$entry.index] $entry $ns
    }
    return $headers.Count
}
