function Assert-HwpHorizontalLines {
    param([object[]]$Records,[Xml.XmlDocument]$Target)
    $ns=[Xml.XmlNamespaceManager]::new($Target.NameTable)
    $ns.AddNamespace('hp','http://www.hancom.co.kr/hwpml/2011/paragraph')
    $ns.AddNamespace('hc','http://www.hancom.co.kr/hwpml/2011/core')
    $nodes=$Target.SelectNodes('//hp:line',$ns)
    $controls=@($Records|Where-Object {$_.tagId -eq 0x4e})
    if($controls.Count -ne $nodes.Count -or $nodes.Count -gt 1024){throw 'Horizontal line count differs.'}
    if($nodes.Count -eq 0){return 0}
    $paragraphs=$Target.SelectNodes('//hp:p',$ns)
    $p=-1;$index=0
    $ids=[Collections.Generic.HashSet[uint32]]::new()
    for($i=0;$i -lt $Records.Count;$i++){
        $record=$Records[$i]
        if($record.tagId -eq 0x42){$p++}
        if($record.tagId -ne 0x47 -or $record.payload.Length -lt 4 -or [Text.Encoding]::ASCII.GetString($record.payload,0,4) -cne ' osg'){continue}
        if($i+2 -ge $Records.Count -or $Records[$i+1].tagId -ne 0x4c -or $Records[$i+2].tagId -ne 0x4e -or
           $record.level -ne 1 -or $Records[$i+1].level -ne 2 -or $Records[$i+2].level -ne 3 -or $p -lt 0 -or $p -ge $paragraphs.Count){throw 'Unexpected or mixed HWP line components.'}
        $h=$record.payload;$c=$Records[$i+1].payload;$l=$Records[$i+2].payload
        if($c.Length -ne 239 -or [Text.Encoding]::ASCII.GetString($c,0,8) -cne 'nil$nil$' -or $l.Length -ne 20 -or $h.Length -lt 46){throw 'Invalid horizontal line definition.'}
        $node=$nodes[$index];$index++
        if(-not [object]::ReferenceEquals($node.ParentNode.ParentNode,$paragraphs[$p]) -or
           $node.SelectNodes('parent::hp:run/preceding-sibling::hp:run[hp:tbl or hp:t] | preceding-sibling::hp:tbl | preceding-sibling::hp:t',$ns).Count -ne 0){throw 'Moved horizontal line anchor.'}
        $id=[BitConverter]::ToUInt32($h,36)
        if($id -eq 0 -or -not $ids.Add($id)){throw 'Invalid horizontal line identity.'}
        $width=[BitConverter]::ToUInt32($h,16)
        if([BitConverter]::ToUInt32($h,20) -gt 1 -or [BitConverter]::ToUInt32($c,28) -ne $width -or [BitConverter]::ToUInt32($c,32) -ne 0){throw 'HWP line is not horizontal.'}
        $flags=[BitConverter]::ToUInt32($h,4)
        if($flags -notin @(0x046a4000,0x046a6210,0x046a6610,0x146a6210)){throw 'Unverified horizontal line anchor.'}
        $lineType=[BitConverter]::ToUInt32($c,204) -band 0x3f
        if($lineType -notin @(1,8)){throw 'Unverified horizontal line style.'}
        $expected=@{
            id=[string]$id;zOrder=[string][BitConverter]::ToInt32($h,24);instid=[string][BitConverter]::ToUInt32($c,233)
            numberingType='PICTURE';textWrap='IN_FRONT_OF_TEXT';textFlow='BOTH_SIDES';lock='0';dropcapstyle='None';href='';groupLevel='0';isReverseHV='0'
        }
        Assert-HwpPresentationAttributes $node $expected
        $checks=@{
            'hp:offset'=@{x='0';y='0'}
            'hp:orgSz'=@{width=[string][BitConverter]::ToUInt32($c,20);height=[string][BitConverter]::ToUInt32($c,24)}
            'hp:curSz'=@{width=[string]$width;height='0'}
            'hp:flip'=@{horizontal='0';vertical='0'}
            'hp:rotationInfo'=@{angle='0';centerX=[string][BitConverter]::ToInt32($c,42);centerY='0';rotateimage=[string](([BitConverter]::ToUInt32($c,36) -shr 19) -band 1)}
            'hp:lineShape'=@{color='#000000';width=[string][BitConverter]::ToUInt32($c,200);style=$(if($lineType -eq 1){'SOLID'}else{'DOUBLE_SLIM'});endCap='FLAT';headStyle='NORMAL';tailStyle='NORMAL';headfill='1';tailfill='1';headSz='MEDIUM_MEDIUM';tailSz='MEDIUM_MEDIUM';outlineStyle='NORMAL';alpha='0'}
            'hp:shadow'=@{type='NONE';color=$(if([BitConverter]::ToUInt32($c,221) -eq 0){'#000000'}else{'#B2B2B2'});offsetX='0';offsetY='0';alpha='0'}
            'hc:startPt'=@{x=[string][BitConverter]::ToInt32($l,0);y=[string][BitConverter]::ToInt32($l,4)}
            'hc:endPt'=@{x=[string][BitConverter]::ToInt32($l,8);y=[string][BitConverter]::ToInt32($l,12)}
            'hp:sz'=@{width=[string]$width;height=[string][BitConverter]::ToUInt32($h,20);widthRelTo='ABSOLUTE';heightRelTo='ABSOLUTE';protect='0'}
            'hp:pos'=@{
                treatAsChar='0';affectLSpacing='0';flowWithText=[string](($flags -shr 13) -band 1);allowOverlap='1';holdAnchorAndSO='0'
                vertRelTo=$(if($flags -eq 0x046a4000){'PAPER'}else{'PARA'});horzRelTo=$(if($flags -eq 0x046a4000){'PAPER'}else{'COLUMN'})
                vertAlign='TOP';horzAlign=$(if($flags -eq 0x046a6610){'CENTER'}else{'LEFT'})
                vertOffset=[string][BitConverter]::ToInt32($h,8);horzOffset=[string][BitConverter]::ToInt32($h,12)
            }
            'hp:outMargin'=@{left='0';right='0';top='0';bottom='0'}
        }
        foreach($key in $checks.Keys){
            $child=$node.SelectNodes($key,$ns)
            if($child.Count -ne 1 -or $child[0].HasChildNodes){throw 'Invalid horizontal line child.'}
            Assert-HwpPresentationAttributes $child[0] $checks[$key]
        }
        $transforms=$node.SelectNodes('hp:renderingInfo/*',$ns)
        if($transforms.Count -ne 3 -or $node.SelectNodes('hp:renderingInfo',$ns).Count -ne 1){throw 'Horizontal line matrices missing.'}
        for($m=0;$m -lt 3;$m++){
            if($transforms[$m].LocalName -cne @('transMatrix','scaMatrix','rotMatrix')[$m] -or $transforms[$m].NamespaceURI -cne $ns.LookupNamespace('hc')){throw 'Unexpected line transform.'}
            $matrix=@{}
            for($j=0;$j -lt 6;$j++){
                $v=[BitConverter]::ToDouble($c,52+48*$m+8*$j)
                if($m -eq 1 -and $j -eq 0){$value=([double][single]$v).ToString('F6',[Globalization.CultureInfo]::InvariantCulture)}
                else{$value=[string][int]$v}
                $matrix['e'+($j+1)]=$value
            }
            Assert-HwpPresentationAttributes $transforms[$m] $matrix
        }
        $chars=[BitConverter]::ToUInt16($h,44)
        $comment=$node.SelectNodes('hp:shapeComment',$ns)
        if($comment.Count -ne [int]($chars -gt 0) -or $node.SelectNodes('*',$ns).Count -ne ($checks.Count+1+$comment.Count) -or
           ($chars -gt 0 -and $comment[0].InnerText -cne [Text.Encoding]::Unicode.GetString($h,46,$chars*2))){throw 'Horizontal line comment or structure differs.'}
    }
    if($index -ne $nodes.Count){throw 'Line component count differs.'}
    return $index
}
