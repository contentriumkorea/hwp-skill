param([Parameter(Mandatory)][string]$Output,[switch]$InvalidFormula)
$ErrorActionPreference='Stop'
Import-Module (Join-Path $PSScriptRoot '../../skills/hwp-skill/scripts/lib/HwpPortable.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../../skills/hwp-skill/scripts/lib/HwpDocumentModel.psm1') -Force
. (Join-Path $PSScriptRoot 'New-ConversionFixture.ps1')

function New-FormulaRecord([int]$Tag,[int]$Level,[byte[]]$Payload){
    if($Payload.Length -ge 4095){throw 'Synthetic record too large.'}
    $word=[uint32]($Tag -bor ($Level -shl 10) -bor ($Payload.Length -shl 20));$bytes=[byte[]]::new(4+$Payload.Length)
    [Array]::Copy([BitConverter]::GetBytes($word),$bytes,4);[Array]::Copy($Payload,0,$bytes,4,$Payload.Length);,$bytes
}
function New-FormulaMarker([int]$Code){
    $bytes=[byte[]]::new(16);$bytes[0]=[byte]$Code;[Array]::Copy([Text.Encoding]::ASCII.GetBytes('umf'),0,$bytes,2,3)
    $bytes[5]=if($Code -eq 3){[byte]37}else{[byte]8};$bytes[14]=[byte]$Code;,$bytes
}
function Join-FormulaBytes([object[]]$Parts){$s=[IO.MemoryStream]::new();try{foreach($p in $Parts){$s.Write($p,0,$p.Length)};,$s.ToArray()}finally{$s.Dispose()}}
$fixture=Join-Path $PSScriptRoot 'source/native-fixture.hwp'
$reader=[Contentrium.HwpSkill.CompoundFileReader]::Open((Resolve-Path $fixture))
try{
    $header=$reader.ReadStream('','FileHeader',1MB);$doc=$reader.ReadStream('','DocInfo',1MB);$body=$reader.ReadStream('BodyText','Section0',1MB)
    if(([BitConverter]::ToUInt32($header,36)-band 1)-ne 0){$doc=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($doc,1MB);$body=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($body,1MB)}
    $records=@(Get-HwpPortableRecords $body);$paras=@($records|Where-Object {$_.tagId -eq 0x42 -and $_.level -eq 0})
    if($paras.Count -lt 6){throw 'Expected source paragraph is missing.'}
    $group=@($records|Where-Object {$_.offset -ge $paras[4].offset -and $_.offset -lt $paras[5].offset})
    $phead=[byte[]]$group[0].payload.Clone();$phead[0]=19;$phead[1]=0;$phead[2]=0;$phead[3]=0
    $text=Join-FormulaBytes @([Text.Encoding]::Unicode.GetBytes('A'),(New-FormulaMarker 3),[Text.Encoding]::Unicode.GetBytes('1'),(New-FormulaMarker 4),[byte[]](13,0))
    $command=if($InvalidFormula){'=1??bad??x;;1'}else{'=1??%g;;1'};$bytes=[Text.Encoding]::Unicode.GetBytes($command)
    $field=[byte[]]::new(19+$bytes.Length);[Array]::Copy([Text.Encoding]::ASCII.GetBytes('umf%'),$field,4);$field[8]=8;[Array]::Copy([BitConverter]::GetBytes([uint16]$command.Length),0,$field,9,2);[Array]::Copy($bytes,0,$field,11,$bytes.Length);[Array]::Copy([BitConverter]::GetBytes([uint32]123456),0,$field,11+$bytes.Length,4)
    $new=@((New-FormulaRecord 0x42 0 $phead),(New-FormulaRecord 0x43 1 $text),(New-FormulaRecord 0x44 1 $group[2].payload),(New-FormulaRecord 0x45 1 $group[3].payload),(New-FormulaRecord 0x47 1 $field))
    $stream=[IO.MemoryStream]::new()
    try{$stream.Write($body,0,$paras[4].offset);foreach($part in $new){$stream.Write($part,0,$part.Length)};$stream.Write($body,$paras[5].offset,$body.Length-$paras[5].offset);$body=$stream.ToArray()}finally{$stream.Dispose()}
    [Array]::Copy([BitConverter]::GetBytes([uint32]0),0,$header,36,4)
    Write-ConversionCompoundFile -Path $Output -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$body}
}finally{$reader.Dispose()}
