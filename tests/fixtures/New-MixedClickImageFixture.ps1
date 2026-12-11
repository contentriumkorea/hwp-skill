param([Parameter(Mandatory)][string]$Output,[Parameter(Mandatory)][string]$ImageSource,[string]$FieldSource='')
$ErrorActionPreference='Stop'
Import-Module (Join-Path $PSScriptRoot '../../skills/hwp-skill/scripts/lib/HwpPortable.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../../skills/hwp-skill/scripts/lib/HwpDocumentModel.psm1') -Force
. (Join-Path $PSScriptRoot 'New-ConversionFixture.ps1')
$image=$ImageSource
$field=if($FieldSource){$FieldSource}else{Join-Path $PSScriptRoot 'source/native-fixture.hwp'}
$c=[Contentrium.HwpSkill.CompoundFileReader]::Open((Resolve-Path $field))
try{
    $h=$c.ReadStream('','FileHeader',1MB);$b=$c.ReadStream('BodyText','Section0',1MB)
    if(([BitConverter]::ToUInt32($h,36)-band 1)-ne 0){$b=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($b,1MB)}
    $p=@(Get-HwpPortableRecords $b|Where-Object {$_.tagId -eq 0x42 -and $_.level -eq 0})
    if($p.Count -lt 6){throw 'Missing test field paragraph.'};$fieldBytes=[byte[]]::new($p[5].offset-$p[4].offset);[Array]::Copy($b,$p[4].offset,$fieldBytes,0,$fieldBytes.Length)
}finally{$c.Dispose()}
$c=[Contentrium.HwpSkill.CompoundFileReader]::Open((Resolve-Path $image))
try{
    $h=$c.ReadStream('','FileHeader',1MB);$doc=$c.ReadStream('','DocInfo',1MB);$b=$c.ReadStream('BodyText','Section0',10MB)
    if(([BitConverter]::ToUInt32($h,36)-band 1)-eq 0){throw 'Expected compressed image fixture.'}
    $b=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($b,20MB);$body=[byte[]]::new($b.Length+$fieldBytes.Length);[Array]::Copy($b,$body,$b.Length);[Array]::Copy($fieldBytes,0,$body,$b.Length,$fieldBytes.Length)
    $memory=[IO.MemoryStream]::new();$deflate=[IO.Compression.DeflateStream]::new($memory,[IO.Compression.CompressionLevel]::Optimal,$true)
    try{$deflate.Write($body,0,$body.Length)}finally{$deflate.Dispose()};try{$compressed=$memory.ToArray()}finally{$memory.Dispose()}
    $assets=@{};$storage=@($c.ListElements('')|Where-Object {$_.Name -ceq 'BinData' -and $_.Type -eq 1})
    if($storage.Count){foreach($e in $c.ListElements('BinData')){if($e.Type -ne 2){throw 'Unexpected nested asset.'};$assets[$e.Name]=$c.ReadStream('BinData',$e.Name,20MB)}}
    Write-ConversionCompoundFile -Path $Output -RootStreams @{FileHeader=$h;DocInfo=$doc} -BodyStreams @{Section0=$compressed} -BinStreams $assets
}finally{$c.Dispose()}
