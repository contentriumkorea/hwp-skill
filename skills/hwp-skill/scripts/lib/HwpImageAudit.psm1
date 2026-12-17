Set-StrictMode -Version Latest

# Read-only source-to-candidate image audit. Conversion may promote a picture
# only after this audit and all independent document checks have passed.
function Read-HwpImageAnchorsForAudit {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes)
    if(($Bytes.Length % 2) -ne 0){throw [IO.InvalidDataException]::new('Odd HWP paragraph byte length.')}
    $total=[int]($Bytes.Length/2);$unit=0;$visible=0
    while($unit -lt $total){
        $code=[BitConverter]::ToUInt16($Bytes,2*$unit)
        if($code -ge 32){$visible++;$unit++;continue}
        $extended=$code -in @(1,2,3,4,5,6,7,8,9,11,12,14,15,16,17,18,19,20,21,22,23)
        $skip=if($extended){8}else{1}
        if($unit+$skip -gt $total){throw [IO.InvalidDataException]::new('Truncated HWP paragraph control.')}
        if($code -eq 11 -and [Text.Encoding]::ASCII.GetString($Bytes,2*$unit+2,4) -ceq ' osg'){
            [pscustomobject]@{Start=$visible;WireOffset=$unit}
        }
        if($code -in @(9,10,24,30,31)){$visible++}
        $unit+=$skip
    }
}

function Read-HwpxImageAnchorsForAudit {
    [CmdletBinding()]
    param([Parameter(Mandatory)][Xml.XmlElement]$Paragraph)
    if($Paragraph.LocalName -cne 'p'){throw [IO.InvalidDataException]::new('Expected an HWPX paragraph.')}
    $offset=0
    foreach($run in @($Paragraph.SelectNodes('./*[local-name()="run"]'))){
        foreach($item in @($run.ChildNodes|Where-Object {$_.NodeType -eq [Xml.XmlNodeType]::Element})){
            if($item.LocalName -ceq 't'){
                foreach($part in @($item.ChildNodes)){
                    switch($part.NodeType){
                        {$_ -in @([Xml.XmlNodeType]::Text,[Xml.XmlNodeType]::Whitespace,[Xml.XmlNodeType]::SignificantWhitespace,[Xml.XmlNodeType]::CDATA)} {$offset+=([string]$part.Value).Length;break}
                        ([Xml.XmlNodeType]::Element) {
                            if($part.LocalName -cin @('lineBreak','tab') -and $part.Attributes.Count -eq 0){$offset++}
                            else{throw [IO.InvalidDataException]::new('Unverified HWPX inline text control.')}
                            break
                        }
                        default {throw [IO.InvalidDataException]::new('Unverified HWPX text node.')}
                    }
                }
            }elseif($item.LocalName -ceq 'pic'){
                $id=[uint32]0
                if(-not [uint32]::TryParse($item.GetAttribute('id'),[ref]$id) -or $id -eq 0){throw [IO.InvalidDataException]::new('Picture lacks a supported object ID.')}
                [pscustomobject]@{Start=$offset;Id=$id;Node=$item}
            }
        }
    }
}

function Get-HwpImageAuditChild {
    param([Xml.XmlElement]$Node,[string]$Name)
    $matches=@($Node.ChildNodes|Where-Object {$_.NodeType -eq [Xml.XmlNodeType]::Element -and $_.LocalName -ceq $Name})
    if($matches.Count -ne 1){throw [IO.InvalidDataException]::new("Missing or ambiguous HWPX picture $Name.")}
    return $matches[0]
}

function Assert-HwpImageAuditInteger {
    param([Xml.XmlElement]$Node,[string]$Name,[long]$Expected)
    $value=[long]0
    if(-not [long]::TryParse($Node.GetAttribute($Name),[Globalization.NumberStyles]::Integer,[Globalization.CultureInfo]::InvariantCulture,[ref]$value) -or $value -ne $Expected){
        throw [IO.InvalidDataException]::new("HWPX picture $Name differs from source.")
    }
}

function Assert-HwpImageGeometryForAudit {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][byte[]]$Header,
        [Parameter(Mandatory)][byte[]]$Component,
        [Parameter(Mandatory)][byte[]]$Picture,
        [Parameter(Mandatory)][Xml.XmlElement]$Target
    )
    # The short picture variant has no counted description or final alpha byte.
    # Validate the complete corresponding tuple before supplying those defaults.
    $legacyPicture=$Header.Length -eq 44 -and $Component.Length -eq 196 -and $Picture.Length -eq 90 -and
        [BitConverter]::ToUInt32($Component,36) -eq 0x00080000 -and
        [BitConverter]::ToString($Picture,0,12) -ceq 'FF-FF-FF-FF-1B-01-00-00-40-00-00-00'
    if($legacyPicture){
        $Header=[byte[]]($Header+@(0,0))
        $Picture=[byte[]]($Picture+@(0))
    }
    if($Header.Length -lt 46 -or [Text.Encoding]::ASCII.GetString($Header,0,4) -cne ' osg' -or
       $Component.Length -ne 196 -or [Text.Encoding]::ASCII.GetString($Component,0,8) -cne 'cip$cip$' -or $Picture.Length -ne 91){
        throw [IO.InvalidDataException]::new('Unsupported HWP picture record layout.')
    }
    $units=[int][BitConverter]::ToUInt16($Header,44)
    $end=46+2*$units
    if(($Header.Length -ne $end -and -not ($Header.Length -eq $end+2 -and $Header[$end] -eq 0 -and $Header[$end+1] -eq 0)) -or [BitConverter]::ToInt32($Header,24) -lt 0 -or [BitConverter]::ToInt32($Header,40) -ne 0){throw [IO.InvalidDataException]::new('Unsupported HWP picture common attributes.')}
    $encoding=[Text.UnicodeEncoding]::new($false,$false,$true)
    try{$description=$encoding.GetString($Header,46,2*$units).Replace("`r`n","`n").Replace("`r","`n")}catch{throw [IO.InvalidDataException]::new('Invalid HWP picture description.')}
    if((-not $legacyPicture -and [BitConverter]::ToUInt32($Component,36) -ne 0x24080000) -or [BitConverter]::ToUInt32($Component,16) -ne 65536 -or
       [BitConverter]::ToInt16($Component,40) -ne 0 -or [BitConverter]::ToUInt16($Component,50) -ne 1){throw [IO.InvalidDataException]::new('Unsupported HWP picture transform variant.')}
    $border=[BitConverter]::ToString($Picture,0,12)
    if((-not $legacyPicture -and $border -cnotin @('00-00-00-00-00-00-00-00-00-00-00-00','00-00-00-00-21-00-00-00-40-00-00-D1')) -or
       $Picture[68] -ne 0 -or $Picture[69] -ne 0 -or $Picture[70] -ne 0 -or $Picture[73] -ne 0 -or
       [BitConverter]::ToUInt32($Picture,78) -ne 0 -or $Picture[90] -ne 0){throw [IO.InvalidDataException]::new('Unsupported HWP picture border or effects.')}
    $id=[BitConverter]::ToUInt32($Header,36);$sourceDataId=[BitConverter]::ToUInt16($Picture,71)
    if($id -eq 0 -or $sourceDataId -eq 0 -or [BitConverter]::ToUInt32($Picture,74) -eq 0){throw [IO.InvalidDataException]::new('Unsupported HWP picture identifier.')}
    foreach($offset in @(20,24,28,32)){if([BitConverter]::ToInt32($Component,$offset) -le 0){throw [IO.InvalidDataException]::new('Invalid HWP picture dimensions.')}}
    $width=[BitConverter]::ToInt32($Picture,82);$height=[BitConverter]::ToInt32($Picture,86)
    $left=[BitConverter]::ToInt32($Picture,44);$top=[BitConverter]::ToInt32($Picture,48);$right=[BitConverter]::ToInt32($Picture,52);$bottom=[BitConverter]::ToInt32($Picture,56)
    if($width -le 0 -or $height -le 0 -or $left -lt 0 -or $top -lt 0 -or $right -le $left -or $bottom -le $top -or $right -gt $width -or $bottom -gt $height){throw [IO.InvalidDataException]::new('Invalid HWP picture crop bounds.')}
    if($Target.LocalName -cne 'pic'){throw [IO.InvalidDataException]::new('Expected an HWPX picture.')}
    foreach($child in @($Target.ChildNodes|Where-Object {$_.NodeType -eq [Xml.XmlNodeType]::Element})){
        if($child.LocalName -cnotin @('offset','orgSz','curSz','flip','rotationInfo','renderingInfo','imgRect','imgClip','inMargin','imgDim','img','sz','pos','outMargin','shapeComment')){throw [IO.InvalidDataException]::new('Unverified HWPX picture child.')}
    }
    Assert-HwpImageAuditInteger $Target 'id' $id
    Assert-HwpImageAuditInteger $Target 'instid' ([BitConverter]::ToUInt32($Picture,74))
    Assert-HwpImageAuditInteger $Target 'zOrder' ([BitConverter]::ToInt32($Header,24))
    foreach($attr in @('lock','groupLevel','reverse')){Assert-HwpImageAuditInteger $Target $attr 0}
    if($Target.GetAttribute('href') -cne '' -or $Target.GetAttribute('numberingType') -cne 'PICTURE'){throw [IO.InvalidDataException]::new('Unsupported HWPX picture attributes.')}
    $prop=[BitConverter]::ToUInt32($Header,4)
    if((($prop -shr 2)-band 1) -ne 0 -or (($prop -shr 5)-band 7) -ne 0 -or (($prop -shr 10)-band 7) -ne 0 -or
       (($prop -shr 15)-band 7) -ne 4 -or (($prop -shr 18)-band 3) -ne 2 -or (($prop -shr 20)-band 1) -ne 0 -or
       (($prop -shr 26)-band 7) -ne 1 -or (($prop -shr 29)-band 7) -ne 0){throw [IO.InvalidDataException]::new('Unsupported HWP picture placement flags.')}
    $pos=Get-HwpImageAuditChild $Target 'pos';$treat=($prop -band 1) -ne 0
    if($treat){
        if($prop -notin @(0x042A0311,0x042A2311,0x042A2211,0x042A6311,0x040A2311,0x040A6311) -or [BitConverter]::ToInt32($Header,8) -ne 0 -or [BitConverter]::ToInt32($Header,12) -ne 0){throw [IO.InvalidDataException]::new('Unsupported inline HWP picture placement.')}
        $wrap='TOP_AND_BOTTOM';$flow='BOTH_SIDES';$vert='PARA';$horz=if($prop -band 0x100){'PARA'}else{'COLUMN'}
        $flowText=($prop -shr 13) -band 1;$overlap=($prop -shr 14) -band 1;$y=0;$x=0
    }else{
        $vr=(($prop -shr 3)-band 3);$hr=(($prop -shr 8)-band 3);$wr=(($prop -shr 21)-band 7)
        if($vr -gt 2 -or $wr -gt 3){throw [IO.InvalidDataException]::new('Unknown HWP picture placement.')}
        $vert=@('PAPER','PAGE','PARA')[$vr];$horz=@('PAPER','PAGE','COLUMN','PARA')[$hr]
        $wrap=@('SQUARE','TOP_AND_BOTTOM','BEHIND_TEXT','IN_FRONT_OF_TEXT')[$wr]
        $flow=if($wr -eq 0){@('BOTH_SIDES','LEFT_ONLY','RIGHT_ONLY','LARGEST_ONLY')[(($prop -shr 24)-band 3)]}else{'BOTH_SIDES'}
        $flowText=if($vr -eq 2 -and (($prop -shr 13)-band 1) -ne 0){1}else{0}
        $overlap=($prop -shr 14) -band 1
        $y=[BitConverter]::ToInt32($Header,8);$x=[BitConverter]::ToInt32($Header,12)
    }
    if($Target.GetAttribute('textWrap') -cne $wrap -or $Target.GetAttribute('textFlow') -cne $flow -or
       $pos.GetAttribute('vertRelTo') -cne $vert -or $pos.GetAttribute('horzRelTo') -cne $horz -or
       $pos.GetAttribute('vertAlign') -cne 'TOP' -or $pos.GetAttribute('horzAlign') -cne 'LEFT'){throw [IO.InvalidDataException]::new('HWPX picture placement differs.')}
    foreach($check in @(@('treatAsChar',[int]$treat),@('affectLSpacing',0),@('flowWithText',$flowText),@('allowOverlap',$overlap),@('holdAnchorAndSO',0),@('vertOffset',$y),@('horzOffset',$x))){Assert-HwpImageAuditInteger $pos $check[0] $check[1]}
    foreach($spec in @(@('offset','x',8),@('offset','y',12),@('orgSz','width',20),@('orgSz','height',24),@('curSz','width',28),@('curSz','height',32),@('rotationInfo','centerX',42),@('rotationInfo','centerY',46))){
        Assert-HwpImageAuditInteger (Get-HwpImageAuditChild $Target $spec[0]) $spec[1] ([BitConverter]::ToInt32($Component,[int]$spec[2]))
    }
    $flip=Get-HwpImageAuditChild $Target 'flip';Assert-HwpImageAuditInteger $flip 'horizontal' 0;Assert-HwpImageAuditInteger $flip 'vertical' 0
    $rotation=Get-HwpImageAuditChild $Target 'rotationInfo';Assert-HwpImageAuditInteger $rotation 'angle' 0;Assert-HwpImageAuditInteger $rotation 'rotateimage' 1
    $size=Get-HwpImageAuditChild $Target 'sz';Assert-HwpImageAuditInteger $size 'width' ([BitConverter]::ToUInt32($Header,16));Assert-HwpImageAuditInteger $size 'height' ([BitConverter]::ToUInt32($Header,20));Assert-HwpImageAuditInteger $size 'protect' 0
    if($size.GetAttribute('widthRelTo') -cne 'ABSOLUTE' -or $size.GetAttribute('heightRelTo') -cne 'ABSOLUTE'){throw [IO.InvalidDataException]::new('HWPX picture size mode differs.')}
    $clip=Get-HwpImageAuditChild $Target 'imgClip'
    foreach($pair in @(@('left',44),@('top',48),@('right',52),@('bottom',56))){Assert-HwpImageAuditInteger $clip $pair[0] ([BitConverter]::ToInt32($Picture,[int]$pair[1]))}
    $rect=Get-HwpImageAuditChild $Target 'imgRect'
    for($i=0;$i -lt 4;$i++){$point=Get-HwpImageAuditChild $rect "pt$i";Assert-HwpImageAuditInteger $point 'x' ([BitConverter]::ToInt32($Picture,12+8*$i));Assert-HwpImageAuditInteger $point 'y' ([BitConverter]::ToInt32($Picture,16+8*$i))}
    foreach($group in @(@('inMargin',$Picture,60),@('outMargin',$Header,28))){$node=Get-HwpImageAuditChild $Target $group[0];$bytes=[byte[]]$group[1];$start=[int]$group[2];$i=0;foreach($name in @('left','right','top','bottom')){Assert-HwpImageAuditInteger $node $name ([BitConverter]::ToUInt16($bytes,$start+2*$i));$i++}}
    $dim=Get-HwpImageAuditChild $Target 'imgDim';Assert-HwpImageAuditInteger $dim 'dimwidth' ([BitConverter]::ToInt32($Picture,82));Assert-HwpImageAuditInteger $dim 'dimheight' ([BitConverter]::ToInt32($Picture,86))
    $render=Get-HwpImageAuditChild $Target 'renderingInfo';$row=0
    foreach($name in @('transMatrix','scaMatrix','rotMatrix')){$matrix=Get-HwpImageAuditChild $render $name;for($i=0;$i -lt 6;$i++){$expected=[BitConverter]::ToDouble($Component,52+48*$row+8*$i);$actual=[double]0;if([double]::IsNaN($expected) -or [double]::IsInfinity($expected) -or -not [double]::TryParse($matrix.GetAttribute("e$($i+1)"),[Globalization.NumberStyles]::Float,[Globalization.CultureInfo]::InvariantCulture,[ref]$actual) -or $actual -ne $expected){throw [IO.InvalidDataException]::new('HWPX picture transform differs.') }};$row++}
    $comments=@($Target.ChildNodes|Where-Object {$_.NodeType -eq [Xml.XmlNodeType]::Element -and $_.LocalName -ceq 'shapeComment'})
    if(($description.Length -eq 0 -and $comments.Count -gt 0) -or ($description.Length -gt 0 -and ($comments.Count -ne 1 -or -not [string]::Equals($comments[0].InnerText,$description,[StringComparison]::Ordinal)))){throw [IO.InvalidDataException]::new('HWPX picture description differs.')}
    $img=Get-HwpImageAuditChild $Target 'img'
    foreach($name in @('bright','contrast','alpha')){Assert-HwpImageAuditInteger $img $name 0}
    if($img.GetAttribute('effect') -cne 'REAL_PIC' -or [string]::IsNullOrWhiteSpace($img.GetAttribute('binaryItemIDRef'))){throw [IO.InvalidDataException]::new('Unsupported HWPX picture effect or asset reference.')}
    [pscustomobject]@{SourceAssetId=$sourceDataId;TargetAssetId=$img.GetAttribute('binaryItemIDRef')}
}

function Assert-HwpImageAssetsForAudit {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$References,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$SourceAssets,
        [Parameter(Mandatory)][string]$CandidatePath
    )
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $source=@{};$usedSource=[Collections.Generic.HashSet[uint32]]::new()
    foreach($asset in $SourceAssets){
        $id=[uint32]$asset.Id
        if($id -eq 0 -or $source.ContainsKey($id) -or $asset.VerificationStatus -cne 'HASHED' -or [string]$asset.Sha256 -cnotmatch '^[0-9a-f]{64}$'){throw [IO.InvalidDataException]::new('Unverified or ambiguous HWP binary asset.')}
        $source[$id]=$asset
    }
    $file=[IO.File]::Open($CandidatePath,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    try{
        if($file.Length -gt 100MB){throw [IO.InvalidDataException]::new('HWPX package exceeds the audit limit.')}
        $zip=[IO.Compression.ZipArchive]::new($file,[IO.Compression.ZipArchiveMode]::Read,$true)
        try{
            if($zip.Entries.Count -gt 100000){throw [IO.InvalidDataException]::new('HWPX package has too many entries.')}
            $manifests=@($zip.Entries|Where-Object {$_.FullName -ceq 'Contents/content.hpf'})
            if($manifests.Count -ne 1 -or $manifests[0].Length -gt 16MB){throw [IO.InvalidDataException]::new('Missing, duplicated or oversized HWPX manifest.')}
            $stream=$manifests[0].Open()
            try{
                $settings=[Xml.XmlReaderSettings]::new();$settings.DtdProcessing=[Xml.DtdProcessing]::Prohibit;$settings.XmlResolver=$null;$settings.MaxCharactersInDocument=16MB
                $reader=[Xml.XmlReader]::Create($stream,$settings)
                try{$manifest=[Xml.XmlDocument]::new();$manifest.XmlResolver=$null;$manifest.Load($reader)}finally{$reader.Dispose()}
            }finally{$stream.Dispose()}
            $items=[Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal);$paths=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            foreach($item in @($manifest.SelectNodes('//*[local-name()="item"]'))){
                $id=$item.GetAttribute('id');$href=$item.GetAttribute('href')
                if($href -cnotmatch '^BinData/[A-Za-z0-9._-]+$'){if($href -clike 'BinData/*'){throw [IO.InvalidDataException]::new('Unsafe HWPX binary asset path.')};continue}
                if($id -cnotmatch '^[A-Za-z0-9._-]+$' -or $items.ContainsKey($id) -or -not $paths.Add($href)){throw [IO.InvalidDataException]::new('Ambiguous HWPX binary asset manifest.')}
                $items[$id]=$href
            }
            $usedTarget=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            $hashes=[Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
            foreach($binding in $References){
                $id=[uint32]$binding.SourceAssetId;$targetId=[string]$binding.TargetAssetId
                if(-not $source.ContainsKey($id) -or -not $items.ContainsKey($targetId)){throw [IO.InvalidDataException]::new('Picture asset reference is missing.')}
                $null=$usedSource.Add($id);$null=$usedTarget.Add($targetId);$href=$items[$targetId]
                if(-not $hashes.ContainsKey($href)){
                    $entries=@($zip.Entries|Where-Object {$_.FullName -ceq $href})
                    if($entries.Count -ne 1 -or $entries[0].Length -gt 100MB){throw [IO.InvalidDataException]::new('Missing, duplicated or oversized HWPX image.')}
                    $stream=$entries[0].Open();$sha=[Security.Cryptography.SHA256]::Create()
                    try{
                        $buffer=[byte[]]::new(65536);[long]$total=0
                        while(($n=$stream.Read($buffer,0,$buffer.Length)) -gt 0){$total+=$n;if($total -gt 100MB -or $total -gt $entries[0].Length){throw [IO.InvalidDataException]::new('HWPX image exceeds its declared bound.')};$null=$sha.TransformBlock($buffer,0,$n,$buffer,0)}
                        if($total -ne $entries[0].Length){throw [IO.InvalidDataException]::new('Truncated HWPX image.')}
                        $null=$sha.TransformFinalBlock([byte[]]::new(0),0,0)
                        $hashes[$href]=[BitConverter]::ToString($sha.Hash).Replace('-','').ToLowerInvariant()
                    }finally{$stream.Dispose();$sha.Dispose()}
                }
                if(-not [string]::Equals([string]$source[$id].Sha256,[string]$hashes[$href],[StringComparison]::Ordinal)){throw [IO.InvalidDataException]::new('HWPX image bytes differ from source.')}
            }
            if($usedSource.Count -ne $source.Count -or $usedTarget.Count -ne $items.Count){throw [IO.InvalidDataException]::new('Unreferenced image assets are not independently verified.')}
            foreach($entry in $zip.Entries){if($entry.FullName -clike 'BinData/*' -and -not $paths.Contains($entry.FullName)){throw [IO.InvalidDataException]::new('Unmanifested HWPX binary asset.')}}
        }finally{$zip.Dispose()}
    }finally{$file.Dispose()}
    return $true
}

function Assert-HwpImageSectionAnchorsForAudit {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Records,
        [Parameter(Mandatory)][Xml.XmlDocument]$Target,
        [Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.HashSet[uint32]]$SeenIds,
        [switch]$VerifyGeometry,
        [AllowEmptyCollection()][Collections.Generic.List[object]]$AssetReferences
    )
    $paragraphs=[Collections.Generic.List[object]]::new()
    $stack=[Collections.Generic.List[object]]::new()
    $active=$null
    foreach($record in $Records){
        if($null -ne $active -and $record.level -le $active.Level){$active=$null}
        if($record.tagId -eq 0x42){
            while($stack.Count -gt 0 -and $stack[$stack.Count-1].Level -ge $record.level){$stack.RemoveAt($stack.Count-1)}
            $p=[pscustomobject]@{Level=[int]$record.level;HasText=$false;Anchors=[Collections.Generic.List[object]]::new();Objects=[Collections.Generic.List[object]]::new()}
            $paragraphs.Add($p);$stack.Add($p)
        }elseif($record.tagId -eq 0x43 -or $record.tagId -eq 0x47){
            while($stack.Count -gt 0 -and $stack[$stack.Count-1].Level -ge $record.level){$stack.RemoveAt($stack.Count-1)}
            if($record.tagId -eq 0x43){
                if($stack.Count -eq 0 -or $stack[$stack.Count-1].HasText){throw [IO.InvalidDataException]::new('Ambiguous HWP paragraph text.')}
                $p=$stack[$stack.Count-1];$p.HasText=$true
                foreach($anchor in @(Read-HwpImageAnchorsForAudit $record.payload)){$p.Anchors.Add($anchor)}
            }elseif($record.payload.Length -ge 4 -and [Text.Encoding]::ASCII.GetString($record.payload,0,4) -ceq ' osg'){
                if($stack.Count -eq 0 -or $record.payload.Length -lt 40){throw [IO.InvalidDataException]::new('Incomplete HWP image control header.')}
                $id=[BitConverter]::ToUInt32($record.payload,36)
                if($id -eq 0){throw [IO.InvalidDataException]::new('HWP picture lacks an object ID.')}
                $active=[pscustomobject]@{Id=$id;Level=[int]$record.level;Header=$record.payload;Component=$null;Picture=$null}
                $stack[$stack.Count-1].Objects.Add($active)
            }
        }elseif($VerifyGeometry -and $record.tagId -in @(0x4c,0x55)){
            if($null -eq $active){throw [IO.InvalidDataException]::new('Orphaned HWP picture record.')}
            $field=if($record.tagId -eq 0x4c){'Component'}else{'Picture'}
            if($null -ne $active.$field){throw [IO.InvalidDataException]::new('Duplicate HWP picture record.')}
            $active.$field=$record.payload
        }
    }
    $targetParagraphs=@($Target.SelectNodes('//*[local-name()="p"]'))
    if($paragraphs.Count -ne $targetParagraphs.Count){throw [IO.InvalidDataException]::new('Picture audit paragraph count differs.')}
    $count=0
    for($i=0;$i -lt $paragraphs.Count;$i++){
        $p=$paragraphs[$i];$found=@(Read-HwpxImageAnchorsForAudit $targetParagraphs[$i])
        if($p.Anchors.Count -ne $p.Objects.Count -or $p.Anchors.Count -ne $found.Count){throw [IO.InvalidDataException]::new('Picture count differs in a paragraph.')}
        for($j=0;$j -lt $found.Count;$j++){
            $object=$p.Objects[$j];$id=$object.Id
            if(-not $SeenIds.Add($id)){throw [IO.InvalidDataException]::new('Duplicate HWP picture object ID.')}
            if($id -ne $found[$j].Id -or $p.Anchors[$j].Start -ne $found[$j].Start){throw [IO.InvalidDataException]::new('Picture ID or paragraph position differs.')}
            if($VerifyGeometry){
                if($null -eq $object.Component -or $null -eq $object.Picture){throw [IO.InvalidDataException]::new('Incomplete HWP picture geometry.')}
                $binding=Assert-HwpImageGeometryForAudit $object.Header $object.Component $object.Picture $found[$j].Node
                if($null -ne $AssetReferences){$AssetReferences.Add($binding)}
            }
            $count++
        }
    }
    return $count
}

function Assert-HwpImageConversionForAudit {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$SourcePath,[Parameter(Mandatory)]$Source,[Parameter(Mandatory)][string]$CandidatePath,
        $FillResources,[switch]$IncludeFills,[switch]$OnlyFills)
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
                $seen=[Collections.Generic.HashSet[uint32]]::new();$refs=[Collections.Generic.List[object]]::new();$count=0
                foreach($section in @($Source.Sections)){
                    if($section.name -cnotmatch '^Section(0|[1-9][0-9]*)$'){throw [IO.InvalidDataException]::new('Unsupported HWP section name.')}
                    $name='Contents/section'+$Matches[1]+'.xml'
                    $entries=@($zip.Entries|Where-Object {$_.FullName -ceq $name})
                    if($entries.Count -ne 1 -or $entries[0].Length -gt 128MB){throw [IO.InvalidDataException]::new('Missing, duplicated or oversized HWPX section.')}
                    $stream=$entries[0].Open()
                    try{
                        $settings=[Xml.XmlReaderSettings]::new();$settings.DtdProcessing=[Xml.DtdProcessing]::Prohibit;$settings.XmlResolver=$null;$settings.MaxCharactersInDocument=128MB
                        $reader=[Xml.XmlReader]::Create($stream,$settings)
                        try{$target=[Xml.XmlDocument]::new();$target.PreserveWhitespace=$true;$target.XmlResolver=$null;$target.Load($reader)}finally{$reader.Dispose()}
                    }finally{$stream.Dispose()}
                    $bytes=$compound.ReadStream('BodyText',$section.name,134217728)
                    if($Source.Compressed){$bytes=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($bytes,536870912)}
                    $count+=Assert-HwpImageSectionAnchorsForAudit @(Get-HwpPortableRecords $bytes) $target $seen -VerifyGeometry -AssetReferences $refs
                }
                if($OnlyFills -and $count -gt 0){throw 'Unexpected picture in a fill-only audit.'}
                if(-not $OnlyFills -and $count -eq 0){throw 'No independently verified HWP picture references.'}
                if($IncludeFills){
                    $sources=@($Source.Resources.borderFills|Where-Object {$null -ne $_.fill.image})
                    $targets=@($FillResources.borderFills|Where-Object {$null -ne $_.fill.image})
                    if($sources.Count -eq 0 -or $sources.Count -gt 4096 -or $sources.Count -ne $targets.Count){throw 'Image fill counts differ.'}
                    $targetMap=@{}
                    foreach($targetFill in $targets){
                        if($targetMap.ContainsKey([int]$targetFill.id)){throw 'Ambiguous image fill resource.'}
                        $targetMap[[int]$targetFill.id]=$targetFill
                    }
                    foreach($sourceFill in $sources){
                        $targetFill=$targetMap[[int]$sourceFill.id]
                        if($null -eq $targetFill){throw 'Missing image fill resource.'}
                        $targetMap.Remove([int]$sourceFill.id)
                        $native=$sourceFill.fill.image
                        $actual=$targetFill.fill.image
                        $modes=@{0='TILE';5='TOTAL';6='CENTER';15='ZOOM'}
                        if(-not $modes.ContainsKey([int]$native.modeCode) -or $actual.mode -cne $modes[[int]$native.modeCode] -or
                           $native.effectCode -ne 0 -or $native.brightness -ne 0 -or $native.contrast -ne 0 -or
                           $sourceFill.fill.typeRaw -ne 2 -or $sourceFill.fill.alpha -ne 0 -or $sourceFill.fill.extraBytes -ne 0 -or
                           $targetFill.fill.brushCount -ne 1){throw 'Image fill rendering options differ.'}
                        $a=$actual.source.attributes
                        if($a.bright -cne '0' -or $a.contrast -cne '0' -or $a.effect -cne 'REAL_PIC' -or $a.alpha -cne '0' -or
                            $a.binaryItemIDRef -cne ('BIN{0:X4}' -f [int]$native.binDataId)){throw 'Image fill reference or effects differ.'}
                        $refs.Add([pscustomobject]@{SourceAssetId=$native.binDataId;TargetAssetId=$a.binaryItemIDRef})
                        $count++
                    }
                }
                if($count -eq 0 -or $refs.Count -ne $count){throw [IO.InvalidDataException]::new('No independently verified HWP picture references.')}
                $null=Assert-HwpImageAssetsForAudit @($refs) @($Source.BinaryAssets) $CandidatePath
                return $count
            }finally{$compound.Dispose()}
        }finally{$zip.Dispose()}
    }finally{$file.Dispose()}
}

Export-ModuleMember -Function Read-HwpImageAnchorsForAudit,Read-HwpxImageAnchorsForAudit,Assert-HwpImageSectionAnchorsForAudit,Assert-HwpImageGeometryForAudit,Assert-HwpImageAssetsForAudit,Assert-HwpImageConversionForAudit
