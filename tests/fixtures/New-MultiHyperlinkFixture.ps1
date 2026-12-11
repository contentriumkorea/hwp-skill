[CmdletBinding()]
param([Parameter(Mandatory)][string]$Output,[switch]$DuplicateId,[switch]$MixedStyle)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
Import-Module (Join-Path $PSScriptRoot '../../skills/hwp-skill/scripts/lib/HwpPortable.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot '../../skills/hwp-skill/scripts/lib/HwpDocumentModel.psm1') -ErrorAction Stop
. (Join-Path $PSScriptRoot 'New-ConversionFixture.ps1')
$source=Join-Path $PSScriptRoot 'source/native-hyperlink-fixture.hwp'
$reader=[Contentrium.HwpSkill.CompoundFileReader]::Open($source)
try{
    $header=$reader.ReadStream('','FileHeader',1MB);$doc=$reader.ReadStream('','DocInfo',1MB);$body=$reader.ReadStream('BodyText','Section0',1MB)
    if(([BitConverter]::ToUInt32($header,36) -band 1) -ne 0){$doc=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($doc,10MB);$body=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($body,10MB)}
}finally{$reader.Dispose()}
$records=@(Get-HwpPortableRecords $body)
$textRecord=@($records|Where-Object tagId -eq 0x43);$shapeRecord=@($records|Where-Object tagId -eq 0x44)
$linkRecord=@($records|Where-Object {$_.tagId -eq 0x47 -and $_.payload.Length -ge 4 -and [Text.Encoding]::ASCII.GetString($_.payload,0,4) -ceq 'klh%'})
if($textRecord.Count -ne 1 -or $shapeRecord.Count -ne 1 -or $linkRecord.Count -ne 1 -or $textRecord[0].payload.Length -ne 78 -or $shapeRecord[0].payload.Length -ne 24){throw 'Unexpected upstream hyperlink fixture.'}
$originalText=$textRecord[0].payload
$fragment=[byte[]]::new(44);[Array]::Copy($originalText,32,$fragment,0,44)
$separator=[Text.Encoding]::Unicode.GetBytes(' / ')
$newText=[byte[]]::new($originalText.Length+$separator.Length+$fragment.Length)
[Array]::Copy($originalText,0,$newText,0,$originalText.Length-2)
[Array]::Copy($separator,0,$newText,$originalText.Length-2,$separator.Length)
[Array]::Copy($fragment,0,$newText,$originalText.Length-2+$separator.Length,$fragment.Length)
[Array]::Copy($originalText,$originalText.Length-2,$newText,$newText.Length-2,2)
$newRuns=[byte[]]::new(40);[Array]::Copy($shapeRecord[0].payload,$newRuns,24)
[Array]::Copy([BitConverter]::GetBytes([uint32]49),0,$newRuns,24,4);[Array]::Copy([BitConverter]::GetBytes([uint32]7),0,$newRuns,28,4)
[Array]::Copy([BitConverter]::GetBytes([uint32]55),0,$newRuns,32,4);[Array]::Copy([BitConverter]::GetBytes([uint32]0),0,$newRuns,36,4)
if($MixedStyle){[Array]::Copy([BitConverter]::GetBytes([uint32]27),0,$newRuns,16,4)}
$second=[byte[]]$linkRecord[0].payload.Clone()
$command=[Text.Encoding]::Unicode.GetString($second,11,52)
if($command -cne 'https\://openai.com;1;0;0;'){throw 'Unexpected upstream link command.'}
$replacement=[Text.Encoding]::Unicode.GetBytes('https\://example.io;1;0;0;')
if($replacement.Length -ne 52){throw 'Unexpected test command length.'}
[Array]::Copy($replacement,0,$second,11,$replacement.Length)
$idOffset=63;$oldId=[BitConverter]::ToUInt32($second,$idOffset)
if(-not $DuplicateId){[Array]::Copy([BitConverter]::GetBytes([uint32]($oldId+1)),0,$second,$idOffset,4)}
$result=[IO.MemoryStream]::new();$writer=[IO.BinaryWriter]::new($result)
try{
    foreach($record in $records){
        $payload=[byte[]]$record.payload.Clone()
        if($record.tagId -eq 0x42){
            $count=[BitConverter]::ToUInt32($payload,0);[Array]::Copy([BitConverter]::GetBytes([uint32]($count+25)),0,$payload,0,4)
            [Array]::Copy([BitConverter]::GetBytes([uint16]5),0,$payload,12,2)
        }elseif($record.tagId -eq 0x43){$payload=$newText}
        elseif($record.tagId -eq 0x44){$payload=$newRuns}
        $parts=[Collections.Generic.List[byte[]]]::new();$parts.Add($payload)
        if($record.tagId -eq 0x47 -and $payload.Length -ge 4 -and [Text.Encoding]::ASCII.GetString($payload,0,4) -ceq 'klh%'){$parts.Add($second)}
        foreach($part in $parts){
            $len=$part.Length;$inline=if($len -ge 0xfff){0xfff}else{$len}
            $writer.Write([uint32]([uint32]$record.tagId -bor ([uint32]$record.level -shl 10) -bor ([uint32]$inline -shl 20)))
            if($len -ge 0xfff){$writer.Write([uint32]$len)}
            $writer.Write([byte[]]$part)
        }
    }
    $writer.Flush();$newBody=$result.ToArray()
}finally{$writer.Dispose();$result.Dispose()}
[Array]::Copy([BitConverter]::GetBytes([uint32]0),0,$header,36,4)
Write-ConversionCompoundFile -Path $Output -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$newBody}
