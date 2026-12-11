Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpImageAudit.psm1') -Force

function New-ImageTestMarker([string]$Id){
    $bytes=[byte[]]::new(16);$bytes[0]=11
    [Array]::Copy([Text.Encoding]::ASCII.GetBytes($Id),0,$bytes,2,4)
    ,$bytes
}
function Join-ImageTestBytes([object[]]$Parts){
    $stream=[IO.MemoryStream]::new();try{foreach($p in $Parts){$stream.Write($p,0,$p.Length)};,$stream.ToArray()}finally{$stream.Dispose()}
}
function New-ImageTestGeometry {
    $header=[byte[]]::new(46);[Array]::Copy([Text.Encoding]::ASCII.GetBytes(' osg'),$header,4)
    [Array]::Copy([BitConverter]::GetBytes([uint32]0x040A2310),0,$header,4,4)
    foreach($pair in @(@(16,100),@(20,50),@(24,3),@(36,456))){[Array]::Copy([BitConverter]::GetBytes([int]$pair[1]),0,$header,$pair[0],4)}
    $component=[byte[]]::new(196);[Array]::Copy([Text.Encoding]::ASCII.GetBytes('cip$cip$'),$component,8)
    $component[18]=1;$component[50]=1;[Array]::Copy([BitConverter]::GetBytes([uint32]0x24080000),0,$component,36,4)
    foreach($pair in @(@(20,200),@(24,100),@(28,100),@(32,50),@(42,50),@(46,25))){[Array]::Copy([BitConverter]::GetBytes([int]$pair[1]),0,$component,$pair[0],4)}
    foreach($row in 0..2){foreach($column in @(0,4)){[Array]::Copy([BitConverter]::GetBytes([double]1),0,$component,(52+48*$row+8*$column),8)}}
    $picture=[byte[]]::new(91);$picture[71]=1
    foreach($pair in @(@(20,200),@(28,200),@(32,100),@(40,100),@(44,10),@(52,180),@(56,100),@(74,123),@(82,200),@(86,100))){[Array]::Copy([BitConverter]::GetBytes([int]$pair[1]),0,$picture,$pair[0],4)}
    [xml]$xml=@'
<hp:pic xmlns:hp="urn:p" xmlns:hc="urn:c" id="456" zOrder="3" instid="123" numberingType="PICTURE" textWrap="SQUARE" textFlow="BOTH_SIDES" lock="0" groupLevel="0" reverse="0" href=""><hp:offset x="0" y="0"/><hp:orgSz width="200" height="100"/><hp:curSz width="100" height="50"/><hp:flip horizontal="0" vertical="0"/><hp:rotationInfo angle="0" centerX="50" centerY="25" rotateimage="1"/><hp:renderingInfo><hc:transMatrix e1="1" e2="0" e3="0" e4="0" e5="1" e6="0"/><hc:scaMatrix e1="1" e2="0" e3="0" e4="0" e5="1" e6="0"/><hc:rotMatrix e1="1" e2="0" e3="0" e4="0" e5="1" e6="0"/></hp:renderingInfo><hp:imgRect><hc:pt0 x="0" y="0"/><hc:pt1 x="200" y="0"/><hc:pt2 x="200" y="100"/><hc:pt3 x="0" y="100"/></hp:imgRect><hp:imgClip left="10" top="0" right="180" bottom="100"/><hp:inMargin left="0" right="0" top="0" bottom="0"/><hp:imgDim dimwidth="200" dimheight="100"/><hc:img binaryItemIDRef="image1" bright="0" contrast="0" effect="REAL_PIC" alpha="0"/><hp:sz width="100" height="50" widthRelTo="ABSOLUTE" heightRelTo="ABSOLUTE" protect="0"/><hp:pos treatAsChar="0" affectLSpacing="0" flowWithText="1" allowOverlap="0" holdAnchorAndSO="0" vertRelTo="PARA" horzRelTo="PARA" vertAlign="TOP" horzAlign="LEFT" vertOffset="0" horzOffset="0"/><hp:outMargin left="0" right="0" top="0" bottom="0"/></hp:pic>
'@
    [pscustomobject]@{Header=$header;Component=$component;Picture=$picture;Xml=$xml}
}

function New-ImageTestPackage([string]$Path,[string]$Manifest,[byte[]]$First,[byte[]]$Second){
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip=[IO.Compression.ZipFile]::Open($Path,[IO.Compression.ZipArchiveMode]::Create)
    try{
        foreach($item in @(@('Contents/content.hpf',[Text.Encoding]::UTF8.GetBytes($Manifest)),@('BinData/a.png',$First),@('BinData/b.png',$Second))){
            $entry=$zip.CreateEntry([string]$item[0]);$stream=$entry.Open()
            try{$bytes=[byte[]]$item[1];$stream.Write($bytes,0,$bytes.Length)}finally{$stream.Dispose()}
        }
    }finally{$zip.Dispose()}
}

function Get-ImageTestHash([byte[]]$Bytes){
    $sha=[Security.Cryptography.SHA256]::Create()
    try{[BitConverter]::ToString($sha.ComputeHash($Bytes)).Replace('-','').ToLowerInvariant()}finally{$sha.Dispose()}
}

Describe 'Independent HWP picture anchor inspection' {
    It 'counts UTF-16 positions and ignores unrelated object IDs' {
        $astral=[char]::ConvertFromUtf32(0x1f680)
        $wire=Join-ImageTestBytes @([Text.Encoding]::Unicode.GetBytes("A$astral"),(New-ImageTestMarker ' osg'),[Text.Encoding]::Unicode.GetBytes('B'),(New-ImageTestMarker ' lbt'),(New-ImageTestMarker ' osg'))
        $anchors=@(Read-HwpImageAnchorsForAudit $wire)
        $anchors.Count | Should Be 2
        $anchors[0].Start | Should Be 3
        $anchors[1].Start | Should Be 4
    }
    It 'rejects truncated and odd paragraph controls' {
        {Read-HwpImageAnchorsForAudit ([byte[]](11,0))} | Should Throw
        {Read-HwpImageAnchorsForAudit ([byte[]](65))} | Should Throw
    }
    It 'finds picture positions in their own paragraph while ignoring nested tables' {
        [xml]$doc='<hs:sec xmlns:hs="urn:s" xmlns:hp="urn:p"><hp:p><hp:run><hp:t>AB</hp:t><hp:pic id="17"/><hp:tbl><hp:tr><hp:tc><hp:p><hp:run><hp:pic id="99"/></hp:run></hp:p></hp:tc></hp:tr></hp:tbl><hp:t>C</hp:t><hp:pic id="18"/></hp:run></hp:p></hs:sec>'
        $p=$doc.SelectSingleNode('//*[local-name()="p"]')
        $anchors=@(Read-HwpxImageAnchorsForAudit $p)
        $anchors.Count | Should Be 2
        $anchors[0].Id | Should Be 17
        $anchors[0].Start | Should Be 2
        $anchors[1].Id | Should Be 18
        $anchors[1].Start | Should Be 3
    }
    It 'rejects missing IDs and unsupported formatted inline controls' {
        [xml]$doc='<hp:p xmlns:hp="urn:p"><hp:run><hp:pic id="0"/></hp:run></hp:p>'
        {Read-HwpxImageAnchorsForAudit $doc.DocumentElement} | Should Throw
        [xml]$doc='<hp:p xmlns:hp="urn:p"><hp:run><hp:t><hp:tab width="400"/></hp:t><hp:pic id="1"/></hp:run></hp:p>'
        {Read-HwpxImageAnchorsForAudit $doc.DocumentElement} | Should Throw
    }
    It 'binds each source object ID to its paragraph and position' {
        $wire=Join-ImageTestBytes @([Text.Encoding]::Unicode.GetBytes('AB'),(New-ImageTestMarker ' osg'))
        $header=[byte[]]::new(40);[Array]::Copy([Text.Encoding]::ASCII.GetBytes(' osg'),$header,4);[Array]::Copy([BitConverter]::GetBytes([uint32]17),0,$header,36,4)
        $records=@([pscustomobject]@{tagId=0x42;level=0;payload=[byte[]]@()},[pscustomobject]@{tagId=0x43;level=1;payload=$wire},[pscustomobject]@{tagId=0x47;level=1;payload=$header})
        [xml]$doc='<hp:p xmlns:hp="urn:p"><hp:run><hp:t>AB</hp:t><hp:pic id="17"/></hp:run></hp:p>'
        $seen=[Collections.Generic.HashSet[uint32]]::new()
        Assert-HwpImageSectionAnchorsForAudit $records $doc $seen | Should Be 1
        $seen.Clear();$doc.DocumentElement.FirstChild.FirstChild.InnerText='ABC'
        {Assert-HwpImageSectionAnchorsForAudit $records $doc $seen} | Should Throw 'position'
        $seen.Clear();$doc.DocumentElement.FirstChild.FirstChild.InnerText='AB';$doc.SelectSingleNode('//*[local-name()="pic"]').SetAttribute('id','18')
        {Assert-HwpImageSectionAnchorsForAudit $records $doc $seen} | Should Throw 'ID'
    }
    It 'compares native crop, matrices, object identity and placement' {
        $f=New-ImageTestGeometry
        $result=Assert-HwpImageGeometryForAudit $f.Header $f.Component $f.Picture $f.Xml.DocumentElement
        $result.SourceAssetId | Should Be 1
        $result.TargetAssetId | Should Be 'image1'
    }
    It 'accepts one optional null terminator after a picture description only' {
        $f=New-ImageTestGeometry;$description=[Text.Encoding]::Unicode.GetBytes('caption')
        $header=[byte[]]::new(46+$description.Length+2);[Array]::Copy($f.Header,$header,46)
        [Array]::Copy([BitConverter]::GetBytes([uint16]7),0,$header,44,2);[Array]::Copy($description,0,$header,46,$description.Length)
        $comment=$f.Xml.CreateElement('hp','shapeComment','urn:p');$comment.InnerText='caption';$null=$f.Xml.DocumentElement.AppendChild($comment)
        $result=Assert-HwpImageGeometryForAudit $header $f.Component $f.Picture $f.Xml.DocumentElement
        $result.SourceAssetId | Should Be 1
        $header[$header.Length-2]=1
        {Assert-HwpImageGeometryForAudit $header $f.Component $f.Picture $f.Xml.DocumentElement} | Should Throw
    }
    It 'rejects changed crop, transform, placement and unrecognized effects' {
        $f=New-ImageTestGeometry;$f.Xml.SelectSingleNode('//*[local-name()="imgClip"]').SetAttribute('left','11')
        {Assert-HwpImageGeometryForAudit $f.Header $f.Component $f.Picture $f.Xml.DocumentElement} | Should Throw
        $f=New-ImageTestGeometry;$f.Xml.SelectSingleNode('//*[local-name()="scaMatrix"]').SetAttribute('e1','0.5')
        {Assert-HwpImageGeometryForAudit $f.Header $f.Component $f.Picture $f.Xml.DocumentElement} | Should Throw
        $f=New-ImageTestGeometry;$f.Xml.DocumentElement.SetAttribute('textWrap','TIGHT')
        {Assert-HwpImageGeometryForAudit $f.Header $f.Component $f.Picture $f.Xml.DocumentElement} | Should Throw
        $f=New-ImageTestGeometry;$f.Picture[70]=1
        {Assert-HwpImageGeometryForAudit $f.Header $f.Component $f.Picture $f.Xml.DocumentElement} | Should Throw
        $f=New-ImageTestGeometry;[Array]::Copy([BitConverter]::GetBytes([int]201),0,$f.Picture,52,4);$f.Xml.SelectSingleNode('//*[local-name()="imgClip"]').SetAttribute('right','201')
        {Assert-HwpImageGeometryForAudit $f.Header $f.Component $f.Picture $f.Xml.DocumentElement} | Should Throw
    }
    It 'joins picture records, geometry and paragraph anchors before exposing asset references' {
        $f=New-ImageTestGeometry;$wire=New-ImageTestMarker ' osg'
        $records=@([pscustomobject]@{tagId=0x42;level=0;payload=[byte[]]@()},[pscustomobject]@{tagId=0x43;level=1;payload=$wire},[pscustomobject]@{tagId=0x47;level=1;payload=$f.Header},[pscustomobject]@{tagId=0x4c;level=2;payload=$f.Component},[pscustomobject]@{tagId=0x55;level=3;payload=$f.Picture})
        [xml]$doc='<hp:p xmlns:hp="urn:p" xmlns:hc="urn:c"><hp:run/></hp:p>'
        $null=$doc.DocumentElement.FirstChild.AppendChild($doc.ImportNode($f.Xml.DocumentElement,$true))
        $refs=[Collections.Generic.List[object]]::new();$seen=[Collections.Generic.HashSet[uint32]]::new()
        Assert-HwpImageSectionAnchorsForAudit $records $doc $seen -VerifyGeometry -AssetReferences $refs | Should Be 1
        $refs.Count | Should Be 1
        $refs[0].SourceAssetId | Should Be 1
        $seen.Clear();$refs.Clear();$doc.SelectSingleNode('//*[local-name()="imgClip"]').SetAttribute('left','11')
        {Assert-HwpImageSectionAnchorsForAudit $records $doc $seen -VerifyGeometry -AssetReferences $refs} | Should Throw
        $refs.Count | Should Be 0
    }
    It 'checks image bytes against their original object association' {
        $first=[byte[]](1,2,3);$second=[byte[]](4,5,6)
        $assets=@([pscustomobject]@{Id=1;VerificationStatus='HASHED';Sha256=(Get-ImageTestHash $first)},[pscustomobject]@{Id=2;VerificationStatus='HASHED';Sha256=(Get-ImageTestHash $second)})
        $refs=@([pscustomobject]@{SourceAssetId=1;TargetAssetId='a'},[pscustomobject]@{SourceAssetId=2;TargetAssetId='b'})
        $path=Join-Path $TestDrive 'images.hwpx'
        New-ImageTestPackage $path '<manifest><item id="a" href="BinData/a.png"/><item id="b" href="BinData/b.png"/></manifest>' $first $second
        Assert-HwpImageAssetsForAudit $refs $assets $path | Should Be $true
        $refs[0].TargetAssetId='b';$refs[1].TargetAssetId='a'
        {Assert-HwpImageAssetsForAudit $refs $assets $path} | Should Throw
        $refs[0].TargetAssetId='A'
        {Assert-HwpImageAssetsForAudit $refs $assets $path} | Should Throw
    }
    It 'rejects duplicate, missing and unreferenced manifest assets' {
        $first=[byte[]](1,2,3);$second=[byte[]](4,5,6)
        $assets=@([pscustomobject]@{Id=1;VerificationStatus='HASHED';Sha256=(Get-ImageTestHash $first)})
        $refs=@([pscustomobject]@{SourceAssetId=1;TargetAssetId='a'})
        $path=Join-Path $TestDrive 'duplicate.hwpx'
        New-ImageTestPackage $path '<manifest><item id="a" href="BinData/a.png"/><item id="a" href="BinData/b.png"/></manifest>' $first $second
        {Assert-HwpImageAssetsForAudit $refs $assets $path} | Should Throw
        $path=Join-Path $TestDrive 'unused.hwpx'
        New-ImageTestPackage $path '<manifest><item id="a" href="BinData/a.png"/><item id="b" href="BinData/b.png"/></manifest>' $first $second
        {Assert-HwpImageAssetsForAudit $refs $assets $path} | Should Throw
        $path=Join-Path $TestDrive 'unmanifested.hwpx'
        New-ImageTestPackage $path '<manifest><item id="a" href="BinData/a.png"/></manifest>' $first $second
        {Assert-HwpImageAssetsForAudit $refs $assets $path} | Should Throw
    }
    It 'refuses package-level audits when an expected section is missing' {
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpPortable.psm1') -ErrorAction Stop
        $source=Join-Path $PSScriptRoot 'fixtures/source/native-fixture.hwp'
        $inspection=Get-HwpPortableInspection -LiteralPath $source
        $path=Join-Path $TestDrive 'missing-section.hwpx'
        New-ImageTestPackage $path '<manifest/>' ([byte[]](1)) ([byte[]](2))
        {Assert-HwpImageConversionForAudit -SourcePath $source -Source $inspection.Data -CandidatePath $path} | Should Throw
    }
}
