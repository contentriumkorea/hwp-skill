Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpHyperlinkAudit.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpPortable.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpDocumentModel.psm1') -Force
$fixtureBase=Join-Path $PSScriptRoot 'fixtures/source/native-hyperlink-fixture'

function New-TestHyperlinkHeader([string]$Command,[uint32]$Id=123){
    $stream=[IO.MemoryStream]::new();$writer=[IO.BinaryWriter]::new($stream,[Text.Encoding]::Unicode,$true)
    try{
        $writer.Write([Text.Encoding]::ASCII.GetBytes('klh%'));$writer.Write([uint32]0x8000);$writer.Write([byte]0)
        $writer.Write([uint16]$Command.Length);$writer.Write([Text.Encoding]::Unicode.GetBytes($Command));$writer.Write($Id);$writer.Write([uint32]0)
        return ,$stream.ToArray()
    }finally{$writer.Dispose();$stream.Dispose()}
}

Describe 'Hyperlink conversion font preservation' {
    It 'rejects a changed hyperlink text style after conversion' -Skip:([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT -or -not (Test-Path -LiteralPath ($fixtureBase+'.hwp')) -or -not (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../skills/hwp-skill/vendor/native-hwp-convert/windows-x64/contentrium-hwp-convert.exe'))) {
        $source=(Resolve-Path -LiteralPath ($fixtureBase+'.hwp')).Path
        $output=Join-Path $TestDrive 'converted-hyperlink.hwpx'
        $shell=(Get-Process -Id $PID).Path;$cli=Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/Invoke-HwpSkill.ps1'
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $source -OutputPath $output) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 0
        $result.status | Should Be 'PASS_WITH_WARNINGS'
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip=[IO.Compression.ZipFile]::Open($output,[IO.Compression.ZipArchiveMode]::Update)
        try{
            $entry=$zip.GetEntry('Contents/section0.xml');$stream=$entry.Open()
            try{$reader=[IO.StreamReader]::new($stream);[xml]$xml=$reader.ReadToEnd()}finally{$stream.Dispose()}
            $begin=$xml.SelectSingleNode('//*[local-name()="fieldBegin" and @type="HYPERLINK"]')
            $run=$begin.ParentNode.ParentNode
            $run.GetAttribute('charPrIDRef') | Should Not Be '0'
            $run.SetAttribute('charPrIDRef','0')
            $entry.Delete();$entry=$zip.CreateEntry('Contents/section0.xml');$stream=$entry.Open()
            try{$writer=[IO.StreamWriter]::new($stream,[Text.UTF8Encoding]::new($false));$writer.Write($xml.OuterXml);$writer.Flush()}finally{$stream.Dispose()}
        }finally{$zip.Dispose()}
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpInspect.psm1') -Force
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpInputConvert.psm1') -Force
        $native=Get-HwpPortableInspection -LiteralPath $source;$actual=Get-HwpInspection -LiteralPath $output
        {Assert-HwpInputConversionContent -Source $native.Data -Actual $actual} | Should Throw
    }
}

function New-TestHyperlinkText {
    $stream=[IO.MemoryStream]::new()
    try{
        foreach($chunk in @([Text.Encoding]::Unicode.GetBytes('Before '),[byte[]]@(3,0,107,108,104,37,0,0,0,0,0,0,0,0,0,0),[Text.Encoding]::Unicode.GetBytes('OpenAI'),[byte[]]@(4,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),[Text.Encoding]::Unicode.GetBytes(' after'),[byte[]]@(13,0))){$stream.Write($chunk,0,$chunk.Length)}
        return ,$stream.ToArray()
    }finally{$stream.Dispose()}
}

Describe 'Independent HWP hyperlink audit' {
    It 'checks the Hancom HWP and HWPX link pair without changing either source' {
        $source=$fixtureBase+'.hwp';$targetFile=$fixtureBase+'.hwpx'
        $sourceHash=(Get-FileHash -LiteralPath $source).Hash;$targetHash=(Get-FileHash -LiteralPath $targetFile).Hash
        $compound=[Contentrium.HwpSkill.CompoundFileReader]::Open($source)
        try{
            $head=$compound.ReadStream('','FileHeader',1MB);$body=$compound.ReadStream('BodyText','Section0',1MB)
            if(([BitConverter]::ToUInt32($head,36) -band 1) -ne 0){$body=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($body,10MB)}
            $sourceRecords=@(Get-HwpPortableRecords $body)
        }finally{$compound.Dispose()}
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip=[IO.Compression.ZipFile]::OpenRead((Resolve-Path -LiteralPath $targetFile).Path)
        try{$stream=$zip.GetEntry('Contents/section0.xml').Open();try{$reader=[IO.StreamReader]::new($stream);[xml]$native=$reader.ReadToEnd()}finally{$stream.Dispose()}}finally{$zip.Dispose()}
        Assert-HwpHyperlinkSectionForAudit $sourceRecords $native | Should Be 1
        $native.SelectSingleNode('//*[@name="DocOpenType"]').InnerText='HWPHYPERLINK_JUMP_NEWTAB'
        {Assert-HwpHyperlinkSectionForAudit $sourceRecords $native} | Should Throw
        (Get-FileHash -LiteralPath $source).Hash | Should Be $sourceHash
        (Get-FileHash -LiteralPath $targetFile).Hash | Should Be $targetHash
    }
    BeforeEach {
        $header=New-TestHyperlinkHeader 'https\://example.com;1;0;0;'
        $records=@([pscustomobject]@{tagId=0x42;level=0;payload=[byte[]]@()},[pscustomobject]@{tagId=0x43;level=1;payload=(New-TestHyperlinkText)},[pscustomobject]@{tagId=0x47;level=1;payload=$header})
        [xml]$target=@'
<sec><p><run charPrIDRef="0"><t>Before </t><ctrl><fieldBegin id="123" type="HYPERLINK" name="" editable="0" dirty="1" zorder="-1" fieldid="627600491" metaTag=""><parameters cnt="6" name=""><integerParam name="Prop">0</integerParam><stringParam name="Command">https\://example.com;1;0;0;</stringParam><stringParam name="Path">https://example.com</stringParam><stringParam name="Category">HWPHYPERLINK_TYPE_URL</stringParam><stringParam name="TargetType">HWPHYPERLINK_TARGET_BOOKMARK</stringParam><stringParam name="DocOpenType">HWPHYPERLINK_JUMP_CURRENTTAB</stringParam></parameters></fieldBegin></ctrl><t>OpenAI</t><ctrl><fieldEnd beginIDRef="123" fieldid="627600491"/></ctrl><t> after</t></run></p></sec>
'@
    }
    It 'matches address, command, displayed text, position and field ID' {
        Assert-HwpHyperlinkSectionForAudit $records $target | Should Be 1
    }
    It 'rejects changed link destination and open behavior' {
        foreach($name in @('Path','Command','TargetType','DocOpenType')){
            $copy=[xml]$target.OuterXml
            $copy.SelectSingleNode('//*[@name="'+$name+'"]' ).InnerText='changed'
            {Assert-HwpHyperlinkSectionForAudit $records $copy} | Should Throw
        }
    }
    It 'rejects moved or changed displayed text and a mismatched field end' {
        $copy=[xml]$target.OuterXml;$copy.SelectSingleNode('//t[1]').InnerText='Moved '
        {Assert-HwpHyperlinkSectionForAudit $records $copy} | Should Throw
        $copy=[xml]$target.OuterXml;$copy.SelectSingleNode('//t[2]').InnerText='Other'
        {Assert-HwpHyperlinkSectionForAudit $records $copy} | Should Throw
        $copy=[xml]$target.OuterXml;$copy.SelectSingleNode('//fieldEnd').SetAttribute('beginIDRef','124')
        {Assert-HwpHyperlinkSectionForAudit $records $copy} | Should Throw
    }
    It 'rejects unknown source flags, link options and XML metadata' {
        $header[5]=0
        {Read-HwpHyperlinkHeaderForAudit $header} | Should Throw
        {Read-HwpHyperlinkHeaderForAudit (New-TestHyperlinkHeader 'https\://example.com;1;1;0;')} | Should Throw
        $copy=[xml]$target.OuterXml;$copy.SelectSingleNode('//fieldBegin').SetAttribute('unknown','1')
        {Assert-HwpHyperlinkSectionForAudit $records $copy} | Should Throw
        $copy=[xml]$target.OuterXml;$field=$copy.SelectSingleNode('//fieldBegin');$field.RemoveAttribute('name');$field.SetAttribute('unknown','1')
        {Assert-HwpHyperlinkSectionForAudit $records $copy} | Should Throw
    }
    It 'rejects a hyperlink identifier shared with another object' {
        $other=$target.CreateElement('object');$other.SetAttribute('id','123')
        $null=$target.DocumentElement.AppendChild($other)
        {Assert-HwpHyperlinkSectionForAudit $records $target} | Should Throw
    }
}
