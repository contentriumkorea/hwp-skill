# Compare inline controls to the native bytes, including all child font IDs.
function Read-HwpInlineString {
    param([byte[]]$Bytes,[ref]$Offset)
    $at=[int]$Offset.Value
    if($at+2 -gt $Bytes.Length){throw 'Missing inline string length.'}
    $size=2*[BitConverter]::ToUInt16($Bytes,$at)
    if($size -gt 2048 -or $at+2+$size -gt $Bytes.Length){throw 'Invalid inline string size.'}
    $value=[Text.UnicodeEncoding]::new($false,$false,$true).GetString($Bytes,$at+2,$size)
    if($value -match '[\p{Cc}\uFFFE\uFFFF]'){throw 'Invalid inline character.'}
    $Offset.Value=$at+2+$size
    return $value
}

function Get-HwpInlineMarkDefinition {
    param([byte[]]$Bytes,[byte[]]$Metadata)
    $tag=[Text.Encoding]::ASCII.GetString($Bytes,0,4)
    if($tag -cne 'mkob' -and $null -ne $Metadata){throw 'Unexpected inline metadata.'}
    $mark=@{kind=[string][BitConverter]::ToUInt32($Bytes,0);marker=22;attrs=@{};children=@();name=''}
    $at=4
    switch -CaseSensitive ($tag){
        'spct' {
            $shapes=@('CHAR','SHAPE_CIRCLE','SHAPE_REVERSAL_CIRCLE','SHAPE_RECTANGLE','SHAPE_REVERSAL_RECTANGLE',
                'SHAPE_TRIANGLE','SHAPE_REVERSAL_TIRANGLE','SHAPE_LIGHT','SHAPE_RHOMBUS','SHAPE_REVERSAL_RHOMBUS',
                'SHAPE_ROUNDED_RECTANGLE','SHAPE_EMPTY_CIRCULATE_TRIANGLE','SHAPE_THIN_CIRCULATE_TRIANGLE','SHAPE_THICK_CIRCULATE_TRIANGLE')
            $glyphs=@(0x3000,0x25ef,0x25cf,0x25a1,0x25a0,0x25b3,0x25b2,0x263c,0x25c7,0x25c6,0x25a2,0x2672,0x267a,0x267b)
            $value=Read-HwpInlineString $Bytes ([ref]$at)
            if($Bytes.Length -ne $at+44 -or !$value.Length -or $value.Length -gt 10 -or
               $Bytes[$at] -ge $shapes.Length -or $Bytes[$at+2] -gt 1 -or $Bytes[$at+3] -ne 10){throw 'Invalid compose control.'}
            $shape=$Bytes[$at]
            $mode=$Bytes[$at+2]
            $size=[int]$Bytes[$at+1]
            if($size -gt 127){$size-=256}
            if([Math]::Abs($size) -gt 100){throw 'Invalid compose size.'}
            if([int]$value[0] -eq $glyphs[$shape]){$value=$value.Substring(1)}
            elseif(!($value.Length -eq 2 -and !$shape -and $mode) -and
                   !($value.Length -in @(4,5) -and [int]$value[0] -eq 0xdb80 -and [int]$value[2] -eq 0xdb80 -and
                      ($value.Length -eq 4 -or [int]$value[4] -eq 32))){throw 'Ambiguous compose decoration.'}
            if(!$value.Length){throw 'Empty composed text.'}
            $mark.marker=23
            $mark.name='compose'
            $mark.attrs=@{circleType=$shapes[$shape];charSz=[string]$size;composeType=@('SPREAD','OVERLAP')[$mode];charPrCnt='10';composeText=$value}
            for($i=0;$i -lt 10;$i++){
                $font=[BitConverter]::ToUInt32($Bytes,$at+4+$i*4)
                if($font -gt 65535 -and $font -ne [uint32]::MaxValue){throw 'Invalid compose font.'}
                $mark.children+=@{name='charPr';attrs=@{prIDRef=[string]$font};text=''}
            }
        }
        {$_ -cin @('tudt','mxdi')} {
            $a=Read-HwpInlineString $Bytes ([ref]$at)
            $b=Read-HwpInlineString $Bytes ([ref]$at)
            if(!$a.Length){throw 'Missing inline text.'}
            if($tag -ceq 'mxdi'){
                if($Bytes.Length -ne $at+4 -or [BitConverter]::ToUInt32($Bytes,$at) -notin @(0,[uint32]::MaxValue)){throw 'Unsupported index attributes.'}
                $mark.name='indexmark'
                $mark.children+=@{name='firstKey';attrs=@{};text=$a}
                if($b.Length){$mark.children+=@{name='secondKey';attrs=@{};text=$b}}
            }else{
                if($Bytes.Length -ne $at+20 -or !$b.Length){throw 'Invalid annotation length.'}
                $v=@(for($i=0;$i -lt 5;$i++){[BitConverter]::ToUInt32($Bytes,$at+4*$i)})
                if($v[0] -gt 1 -or $v[1] -gt 100 -or $v[2] -notin @(0,4) -or $v[3] -or $v[4] -notin @(1,2,3)){throw 'Invalid annotation settings.'}
                $mark.name='dutmal'
                $mark.marker=23
                $mark.attrs=@{posType=@('TOP','BOTTOM')[$v[0]];szRatio=[string]$v[1];option=[string]$v[2];styleIDRef='0';align=@('','LEFT','RIGHT','CENTER')[$v[4]]}
                $mark.children+=@{name='mainText';attrs=@{};text=$a}
                $mark.children+=@{name='subText';attrs=@{};text=$b}
            }
        }
        'mkob' {
            if($Bytes.Length -ne 4 -or $Metadata.Length -lt 14 -or
                [BitConverter]::ToString($Metadata,0,10) -cne '1B-02-01-00-00-00-00-40-01-00'){throw 'Invalid bookmark parameters.'}
            $at=10
            $name=Read-HwpInlineString $Metadata ([ref]$at)
            if($at -ne $Metadata.Length -or !$name.Trim().Length -or [Text.Encoding]::UTF8.GetByteCount($name) -gt 1024){throw 'Invalid bookmark extent.'}
            $mark.name='bookmark'
            $mark.attrs=@{name=$name}
        }
        'onta' {
            if([BitConverter]::ToString($Bytes,4) -cne '00-00-00-00-01-00-00-00-00-00-00-00'){throw 'Unsupported automatic numbering.'}
            $mark.name='autoNum'
            $mark.marker=18
            $mark.attrs=@{num='1';numType='PAGE'}
            $mark.children+=@{name='autoNumFormat';attrs=@{type='DIGIT';userChar='';prefixChar='';suffixChar='';supscript='0'};text=''}
        }
        default {throw 'Unknown inline control.'}
    }
    return $mark
}

function Assert-HwpInlineMarkNode {
    param([Xml.XmlElement]$Node,$Mark,[Xml.XmlNamespaceManager]$Ns)
    $uri=$Ns.LookupNamespace('hp')
    if($Mark.marker -ne 23){
        if($Node.LocalName -cne 'ctrl' -or $Node.ChildNodes.Count -ne 1){throw 'Invalid inline control wrapper.'}
        Assert-HwpPresentationAttributes $Node @{}
        $Node=$Node.FirstChild
    }
    if($Node.LocalName -cne $Mark.name -or $Node.NamespaceURI -cne $uri -or $Node.ChildNodes.Count -ne $Mark.children.Count){
        throw 'Inline control structure differs.'
    }
    Assert-HwpPresentationAttributes $Node $Mark.attrs
    for($i=0;$i -lt $Mark.children.Count;$i++){
        $item=$Node.ChildNodes[$i]
        $child=$Mark.children[$i]
        if($item.LocalName -cne $child.name -or $item.NamespaceURI -cne $uri -or $item.SelectNodes('*').Count -or
           ![string]::Equals($item.InnerText,$child.text,[StringComparison]::Ordinal)){throw 'Inline control content differs.'}
        Assert-HwpPresentationAttributes $item $child.attrs
    }
}
