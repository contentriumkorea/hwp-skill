# Independent pre-promotion check. A rectangle is an editable object, not
# a picture asset. One rectangle in the body or a manuscript master.
function Assert-HwpRectangles {
    param([object[]]$Records,[Xml.XmlDocument]$Target,[switch]$Manuscript)
    $ns=[Xml.XmlNamespaceManager]::new($Target.NameTable)
    $ns.AddNamespace('hp','http://www.hancom.co.kr/hwpml/2011/paragraph')
    $ns.AddNamespace('hc','http://www.hancom.co.kr/hwpml/2011/core')
    $nodes=$Target.SelectNodes('//hp:rect',$ns)
    $ends=@($Records|Where-Object tagId -eq 0x4f)
    if($ends.Count -ne $nodes.Count -or $nodes.Count -gt 1){throw 'Rectangle count differs.'}
    if(!$nodes.Count){return 0}
    $r=$nodes[0]
    $level=if($Manuscript){3}else{1}
    if($Target.SelectNodes('//hp:pic|//hp:line|//hp:ellipse|//hp:container|//hp:polygon|//hp:arc|//hp:curve|//hp:equation|//hp:textart',$ns).Count -or
       $Target.SelectNodes('//hp:tbl',$ns).Count -ne [int]$Manuscript.IsPresent){
        throw 'Unexpected object in rectangle section.'
    }
    $paragraphs=$Target.SelectNodes('//hp:p',$ns)
    $p=-1;$start=-1;$last=-1;$owner=-1;$anchorText=$null;$font=$null
    for($i=0;$i -lt $Records.Count;$i++){
        $record=$Records[$i]
        if($record.tagId -eq 0x42){$p++}
        if($record.tagId -eq 0x4f){$last=$i}
        if($record.tagId -eq 0x43 -and $record.level -eq $level -and $start -lt 0){$anchorText=$record.payload}
        if($record.tagId -eq 0x44 -and $record.level -eq $level -and $start -lt 0){$font=$record.payload}
        if($record.tagId -ne 0x47 -or $record.payload.Length -lt 4 -or [Text.Encoding]::ASCII.GetString($record.payload,0,4) -cne ' osg'){continue}
        if($start -ge 0 -or $record.level -ne $level){throw 'Rectangle anchor is nested or duplicated.'}
        $owner=if($Manuscript){1}else{$p};$start=$i
    }
    if($owner -lt 0 -or $last -lt $start+2 -or $p+1 -ne $paragraphs.Count -or
       $Records[$start+1].tagId -ne 0x4c -or $Records[$start+1].level -ne ($level+1) -or $ends[0].level -ne ($level+2) -or
       ![object]::ReferenceEquals($r.SelectSingleNode('parent::hp:run/parent::hp:p',$ns),$paragraphs[$owner]) -or
       !$font -or $font.Length -ne 8 -or [BitConverter]::ToUInt32($font,0) -ne 0 -or
       $r.ParentNode.GetAttribute('charPrIDRef') -cne [string][BitConverter]::ToUInt32($font,4)){
        throw 'Invalid rectangle paragraph or style.'
    }
    $at=0
    if($Manuscript){
        if ($anchorText.Length -ne 34 -or [BitConverter]::ToString($anchorText,0,16) -cne '0B-00-20-6C-62-74-00-00-00-00-00-00-00-00-0B-00' -or
            $null -eq $r.SelectSingleNode('parent::hp:run/preceding-sibling::hp:run[1]/hp:tbl',$ns)) {
            throw 'The manuscript frame must immediately follow the master table.'
        }
        $at=16
    }
    while($at+16 -le $anchorText.Length -and [BitConverter]::ToUInt16($anchorText,$at) -eq 2){$at+=16}
    $cursor=$at
    while($cursor+2 -le $anchorText.Length -and [BitConverter]::ToUInt16($anchorText,$cursor) -ge 32){$cursor+=2}
    if($cursor+16 -gt $anchorText.Length -or [BitConverter]::ToString($anchorText,$cursor,16) -cne '0B-00-20-6F-73-67-00-00-00-00-00-00-00-00-0B-00'){
        throw 'Missing literal rectangle anchor.'
    }
    $prior=0
    foreach($item in $paragraphs[$owner].SelectNodes('hp:run/*',$ns)){
        if([object]::ReferenceEquals($item,$r)){break}
        if($item.LocalName -ceq 't'){$prior+=$item.InnerText.Length}
        elseif($Manuscript -and $item.LocalName -ceq 'tbl'){continue}
        elseif($item.LocalName -cnotin @('secPr','ctrl')){throw 'Unexpected item before rectangle.'}
    }
    if($prior*2 -ne $cursor-$at){throw 'Moved rectangle.'}
    $h=$Records[$start].payload;$c=$Records[$start+1].payload;$v=$ends[0].payload
    if($h.Length -notin @(48,60) -or $c.Length -notin @(239,252) -or $v.Length -ne 33 -or
       [Text.Encoding]::ASCII.GetString($c,0,8) -cne 'cer$cer$' -or $v[0] -gt 50 -or (!$Manuscript -and $v[0] -ne 0)){throw 'Invalid rectangle records.'}
    $id=[BitConverter]::ToUInt32($h,36);$z=[BitConverter]::ToInt32($h,24)
    $prop=[BitConverter]::ToUInt32($h,4);$flags=[BitConverter]::ToUInt32($c,36)
    $stroke=[BitConverter]::ToUInt32($c,204)
    $w=[BitConverter]::ToUInt32($h,16);$ht=[BitConverter]::ToUInt32($h,20)
    $ow=[BitConverter]::ToUInt32($c,20);$oh=[BitConverter]::ToUInt32($c,24)
    if ($Manuscript -and ($prop -ne 0x146a4210 -or $c.Length -ne 239 -or $flags -ne 65536 -or $stroke -ne 3506438209)) { throw 'Unknown manuscript frame.' }
    $dw=[int]$Manuscript.IsPresent
    $lineColor=('#{0:X2}{1:X2}{2:X2}' -f $c[196],$c[197],$c[198])
    if(!$w -or !$ht -or !$ow -or !$oh -or !$id -or $z -lt 0 -or
       ($w-$dw) -ne [BitConverter]::ToUInt32($c,28) -or ($ht-$dw) -ne [BitConverter]::ToUInt32($c,32) -or
       (!$Manuscript -and [BitConverter]::ToUInt32($c,196) -ne 0) -or $c[199] -ne 0 -or [BitConverter]::ToUInt32($c,200) -ne 33 -or
       $stroke -notin @([uint32]3506438209,[uint32]3506569281)){throw 'Unsupported rectangle dimensions or stroke.'}
    $filled=$c.Length -eq 252
    $inst=[BitConverter]::ToUInt32($c,$(if($filled){246}else{233}))
    $wrap=if((($prop -shr 21) -band 7) -eq 3){'IN_FRONT_OF_TEXT'}elseif($prop -eq 0x040a4110){'SQUARE'}else{throw 'Unknown rectangle wrap.'}
    Assert-HwpPresentationAttributes $r @{id=[string]$id;zOrder=[string]$z;numberingType='PICTURE';textWrap=$wrap;textFlow='BOTH_SIDES';lock='0';dropcapstyle='None';href='';groupLevel='0';instid=[string]$inst;ratio=[string]$v[0]}
    $checks=@{
        'hp:offset'=@{x=[string][BitConverter]::ToInt32($c,8);y=[string][BitConverter]::ToInt32($c,12)}
        'hp:orgSz'=@{width=[string]$ow;height=[string]$oh}
        'hp:curSz'=@{width=$(if(($w-$dw) -eq $ow){'0'}else{[string]($w-$dw)});height=$(if(($ht-$dw) -eq $oh){'0'}else{[string]($ht-$dw)})}
        'hp:flip'=@{horizontal='0';vertical='0'}
        'hp:rotationInfo'=@{angle='0';centerX=[string][BitConverter]::ToUInt32($c,42);centerY=[string][BitConverter]::ToUInt32($c,46);rotateimage=[string](($flags -shr 19) -band 1)}
        'hp:lineShape'=@{color=$lineColor;width='33';style='SOLID';endCap='FLAT';headStyle='NORMAL';tailStyle=$(if((($stroke -shr 16) -band 63) -eq 2){'SPEAR'}else{'NORMAL'});headfill='1';tailfill='1';headSz='MEDIUM_MEDIUM';tailSz='MEDIUM_MEDIUM';outlineStyle='NORMAL';alpha='0'}
        'hp:shadow'=@{type='NONE';color=$(if($filled){'#B2B2B2'}else{'#000000'});offsetX='0';offsetY='0';alpha=[string]$c[-1]}
        'hp:sz'=@{width=[string]$w;widthRelTo='ABSOLUTE';height=[string]$ht;heightRelTo='ABSOLUTE';protect='0'}
        'hp:pos'=@{treatAsChar=[string]($prop -band 1);affectLSpacing='0';flowWithText=[string](($prop -shr 13) -band 1);allowOverlap=[string](($prop -shr 14) -band 1);holdAnchorAndSO='0'
            vertRelTo=@('PAPER','PAGE','PARA')[(($prop -shr 3) -band 3)];horzRelTo=@('PAPER','PAGE','COLUMN','PARA')[(($prop -shr 8) -band 3)]
            vertAlign='TOP';horzAlign='LEFT';vertOffset=[string][BitConverter]::ToInt32($h,8);horzOffset=[string][BitConverter]::ToInt32($h,12)}
        'hp:outMargin'=@{left='0';right='0';top='0';bottom='0'}
    }
    for($i=0;$i -lt 4;$i++){
        $checks['hc:pt'+$i]=@{x=[string][BitConverter]::ToInt32($v,1+8*$i);y=[string][BitConverter]::ToInt32($v,5+8*$i)}
    }
    foreach($key in $checks.Keys){
        $child=$r.SelectNodes($key,$ns)
        if($child.Count -ne 1 -or $child[0].HasChildNodes){throw "Missing or duplicate rectangle element $key."}
        Assert-HwpPresentationAttributes $child[0] $checks[$key]
    }

    $mats=$r.SelectNodes('hp:renderingInfo/*',$ns)
    if($mats.Count -ne 3 -or $r.SelectNodes('hp:renderingInfo',$ns).Count -ne 1){throw 'Missing rectangle transform.'}
    for($i=0;$i -lt 3;$i++){
        if($mats[$i].NamespaceURI -cne $ns.LookupNamespace('hc') -or $mats[$i].LocalName -cne @('transMatrix','scaMatrix','rotMatrix')[$i] -or
           $mats[$i].HasChildNodes -or $mats[$i].Attributes.Count -ne 6){throw 'Invalid rectangle matrix.'}
        for($j=0;$j -lt 6;$j++){
            $value=[BitConverter]::ToDouble($c,52+48*$i+8*$j)
            $raw=$mats[$i].GetAttribute('e'+($j+1))
            if($raw -cnotmatch '^-?[0-9]+(\.[0-9]{1,6})?$' -or [double]::IsNaN($value) -or [double]::IsInfinity($value) -or
               [Math]::Abs([double]$raw-[double][single]$value) -gt 0.00000051){throw 'Rectangle transform changed.'}
        }
    }
    $brush=$r.SelectNodes('hc:fillBrush',$ns)
    if($brush.Count -ne [int]$filled){throw 'Rectangle fill changed.'}
    if($filled){
        $solid=$brush[0].SelectSingleNode('hc:winBrush',$ns)
        if(!$solid -or $brush[0].ChildNodes.Count -ne 1 -or $solid.HasChildNodes -or [BitConverter]::ToUInt32($c,209) -ne 1 -or
           [BitConverter]::ToUInt32($c,213) -ne 16777215 -or [BitConverter]::ToUInt32($c,217) -ne 0){throw 'Unexpected rectangle brush.'}
        Assert-HwpPresentationAttributes $solid @{faceColor='#FFFFFF';hatchColor='#000000';alpha='0'}
    }
    $draw=$r.SelectNodes('hp:drawText',$ns)
    if($draw.Count -ne (($flags -shr 24) -band 1)){throw 'Rectangle text container differs.'}
    if($draw.Count){
        $metadata=$Records[$start+2]
        if($metadata.tagId -ne 0x48 -or $metadata.level -ne 3 -or $metadata.payload.Length -notin @(33,45)){throw 'Missing text box metadata.'}
        $list=$metadata.payload
        $sub=$draw[0].SelectSingleNode('hp:subList',$ns)
        $margin=$draw[0].SelectSingleNode('hp:textMargin',$ns)
        if(!$sub -or !$margin -or $draw[0].ChildNodes.Count -ne 2 -or $margin.HasChildNodes -or
           $sub.ChildNodes.Count -ne [BitConverter]::ToUInt32($list,0) -or [BitConverter]::ToUInt32($list,4) -ne 32){throw 'Invalid text box structure.'}
        Assert-HwpPresentationAttributes $draw[0] @{lastWidth=[string][BitConverter]::ToUInt32($list,16);name='';editable='0'}
        Assert-HwpPresentationAttributes $sub @{id='';textDirection='HORIZONTAL';lineWrap='BREAK';vertAlign='CENTER';linkListIDRef='0';linkListNextIDRef='0';textWidth='0';textHeight='0';hasTextRef='0';hasNumRef='0'}
        $inset=@{}
        for($j=0;$j -lt 4;$j++){$inset[@('left','right','top','bottom')[$j]]=[string][BitConverter]::ToUInt16($list,8+2*$j)}
        Assert-HwpPresentationAttributes $margin $inset
        $idx=$start+3
        foreach($para in $sub.ChildNodes){
            if($idx+3 -ge $last -or $Records[$idx].tagId -ne 0x42 -or $Records[$idx+1].tagId -ne 0x43 -or
               $Records[$idx+2].tagId -ne 0x44 -or $Records[$idx+3].tagId -ne 0x45 -or
               $para.LocalName -cne 'p' -or $para.NamespaceURI -cne $ns.LookupNamespace('hp') -or $para.ChildNodes.Count -ne 1){throw 'Invalid text box paragraph records.'}
            $header=$Records[$idx].payload;$body=$Records[$idx+1].payload;$runs=$Records[$idx+2].payload
            Assert-HwpPresentationAttributes $para @{id=[string][BitConverter]::ToUInt32($header,18);paraPrIDRef=[string][BitConverter]::ToUInt16($header,8);styleIDRef=[string]$header[10];pageBreak='0';columnBreak='0';merged='0'}
            $literal=$para.SelectSingleNode('hp:run/hp:t',$ns)
            if(!$literal -or $literal.SelectNodes('*').Count -or $literal.ParentNode.ChildNodes.Count -ne 1 -or
               ![string]::Equals($literal.InnerText,[Text.Encoding]::Unicode.GetString($body,0,$body.Length-2),[StringComparison]::Ordinal)){throw 'Text box content differs.'}
            Assert-HwpPresentationAttributes $literal.ParentNode @{charPrIDRef=[string][BitConverter]::ToUInt32($runs,4)}
            $idx+=4
        }
        if($idx -ne $last){throw 'Extra text box content.'}
    }elseif($last -ne $start+2){throw 'Unexpected rectangle content.'}
    $len=[BitConverter]::ToUInt16($h,44)
    $desc=$r.SelectNodes('hp:shapeComment',$ns)
    if($desc.Count -ne [int]($len -gt 0) -or ($len -and $desc[0].InnerText -cne [Text.Encoding]::Unicode.GetString($h,46,$len*2)) -or
       $r.ChildNodes.Count -ne $checks.Count+1+$brush.Count+$draw.Count+$desc.Count){throw 'Rectangle structure or description differs.'}
    return 1
}
