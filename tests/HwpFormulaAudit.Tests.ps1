Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpFormulaAudit.psm1') -Force

function New-TestFormulaHeader([string]$Command,[uint32]$Id=123){
    $stream=[IO.MemoryStream]::new()
    try {
        $writer=[IO.BinaryWriter]::new($stream,[Text.Encoding]::Unicode,$true)
        $writer.Write([Text.Encoding]::ASCII.GetBytes('umf%'));$writer.Write([uint32]0);$writer.Write([byte]8)
        $writer.Write([uint16]$Command.Length);$writer.Write([Text.Encoding]::Unicode.GetBytes($Command))
        $writer.Write($Id);$writer.Write([uint32]0);$writer.Flush();,$stream.ToArray()
    }finally{$stream.Dispose()}
}
function New-TestControlMarker([uint16]$Code,[string]$Id=''){
    $data=[byte[]]::new(16);[Array]::Copy([BitConverter]::GetBytes($Code),$data,2)
    if($Id){[Array]::Copy([Text.Encoding]::ASCII.GetBytes($Id),0,$data,2,4)}
    ,$data
}
function Join-TestBytes([object[]]$Parts){
    $stream=[IO.MemoryStream]::new();try{foreach($part in $Parts){$stream.Write($part,0,$part.Length)};,$stream.ToArray()}finally{$stream.Dispose()}
}
function New-TestFormulaParagraphXml {
    [xml]@'
<hp:p xmlns:hp="urn:test"><hp:run charPrIDRef="7"><hp:t>앞</hp:t><hp:ctrl><hp:fieldBegin id="123" type="FORMULA" editable="0" dirty="0" fieldid="627469685"><hp:parameters cnt="5"><hp:integerParam name="Prop">8</hp:integerParam><hp:stringParam name="Command">=1??%g;;1</hp:stringParam><hp:stringParam name="Formula">=1</hp:stringParam><hp:stringParam name="ResultFormat">%g</hp:stringParam><hp:stringParam name="LastResult">1</hp:stringParam></hp:parameters></hp:fieldBegin></hp:ctrl><hp:t>1</hp:t><hp:ctrl><hp:fieldEnd beginIDRef="123" fieldid="627469685"/></hp:ctrl><hp:t>뒤</hp:t></hp:run></hp:p>
'@
}

Describe 'Independent HWP formula source audit' {
    It 'extracts the exact command, ID and expression parts without evaluating it' {
        $h=Read-HwpFormulaHeaderForAudit (New-TestFormulaHeader '=SUM(A1:B2)??%g,;;5,710' 321)
        $h.Id | Should Be 321
        $h.Formula | Should Be '=SUM(A1:B2)'
        $h.ResultFormat | Should Be '%g,'
        $h.LastResult | Should Be '5,710'
        $h.Command | Should Be '=SUM(A1:B2)??%g,;;5,710'
    }
    It 'rejects a duplicate or overlapping command delimiter' {
        {Read-HwpFormulaHeaderForAudit (New-TestFormulaHeader '=1???%g;;1')} | Should Throw
        {Read-HwpFormulaHeaderForAudit (New-TestFormulaHeader '=1??%g;;1;;2')} | Should Throw
    }
    It 'rejects unsupported properties, reserved bytes, and missing or oversized IDs' {
        $h=New-TestFormulaHeader '=1??%g;;1';$h[4]=1
        {Read-HwpFormulaHeaderForAudit $h} | Should Throw
        $h=New-TestFormulaHeader '=1??%g;;1';$h[$h.Length-1]=1
        {Read-HwpFormulaHeaderForAudit $h} | Should Throw
        {Read-HwpFormulaHeaderForAudit (New-TestFormulaHeader '=1??%g;;1' 0)} | Should Throw
        {Read-HwpFormulaHeaderForAudit (New-TestFormulaHeader '=1??%g;;1' ([uint32]::MaxValue))} | Should Throw
    }
    It 'records paragraph-local UTF-16 offsets including supplementary characters' {
        $s=[char]::ConvertFromUtf32(0x1F680)
        $raw=Join-TestBytes @([Text.Encoding]::Unicode.GetBytes("A$s"),(New-TestControlMarker 3 'umf%'),[Text.Encoding]::Unicode.GetBytes('123'),(New-TestControlMarker 4))
        $anchors=@(Read-HwpFormulaTextAnchorsForAudit $raw)
        $anchors.Count | Should Be 1
        $anchors[0].Start | Should Be 3
        $anchors[0].End | Should Be 6
        $anchors[0].Display | Should Be '123'
    }
    It 'rejects truncated, nested and unpaired markers instead of guessing' {
        $begin=New-TestControlMarker 3 'umf%';$end=New-TestControlMarker 4
        {Read-HwpFormulaTextAnchorsForAudit $begin} | Should Throw
        {Read-HwpFormulaTextAnchorsForAudit $end} | Should Throw
        {Read-HwpFormulaTextAnchorsForAudit (Join-TestBytes @($begin,$begin,$end,$end))} | Should Throw
        {Read-HwpFormulaTextAnchorsForAudit ([byte[]](3,0))} | Should Throw
    }
    It 'reads HWPX formula offsets, text and command without consuming adjacent text' {
        $doc=New-TestFormulaParagraphXml
        $found=@(Read-HwpxFormulaAnchorsForAudit $doc.DocumentElement)
        $found.Count | Should Be 1
        $found[0].Start | Should Be 1
        $found[0].End | Should Be 2
        $found[0].Display | Should Be '1'
        $found[0].Command | Should Be '=1??%g;;1'
        $found[0].CharShape | Should Be '7'
    }
    It 'rejects changed formula links, duplicated parameters and hidden inline formatting' {
        $doc=New-TestFormulaParagraphXml
        $end=$doc.SelectSingleNode('//*[local-name()="fieldEnd"]');$end.SetAttribute('beginIDRef','124')
        {Read-HwpxFormulaAnchorsForAudit $doc.DocumentElement} | Should Throw
        $doc=New-TestFormulaParagraphXml
        $doc.SelectSingleNode('//*[local-name()="stringParam" and @name="ResultFormat"]').SetAttribute('name','Formula')
        {Read-HwpxFormulaAnchorsForAudit $doc.DocumentElement} | Should Throw
        $doc=New-TestFormulaParagraphXml
        $t=$doc.SelectSingleNode('//*[local-name()="fieldBegin"]/../following-sibling::*[local-name()="t"][1]')
        $tab=$doc.CreateElement('hp','tab','urn:test');$tab.SetAttribute('width','500');$null=$t.AppendChild($tab)
        {Read-HwpxFormulaAnchorsForAudit $doc.DocumentElement} | Should Throw
    }
    It 'compares formula locations and ordinal text while rejecting duplicate IDs' {
        $header=Read-HwpFormulaHeaderForAudit (New-TestFormulaHeader '=1??%g;;1')
        $raw=Join-TestBytes @([Text.Encoding]::Unicode.GetBytes('앞'),(New-TestControlMarker 3 'umf%'),[Text.Encoding]::Unicode.GetBytes('1'),(New-TestControlMarker 4))
        $source=@(Read-HwpFormulaTextAnchorsForAudit $raw)
        $doc=New-TestFormulaParagraphXml;$target=@(Read-HwpxFormulaAnchorsForAudit $doc.DocumentElement)
        $seen=[Collections.Generic.HashSet[uint32]]::new()
        Assert-HwpFormulaParagraphForAudit @($header) $source $target $seen | Should Be $true
        {Assert-HwpFormulaParagraphForAudit @($header) $source $target $seen} | Should Throw 'Duplicate'
        $seen.Clear();$target[0].Start=2
        {Assert-HwpFormulaParagraphForAudit @($header) $source $target $seen} | Should Throw 'position'
        $seen.Clear();$target[0].Start=1;$target[0].Display='1'+[char]0xAD
        {Assert-HwpFormulaParagraphForAudit @($header) $source $target $seen} | Should Throw 'text'
    }
    It 'matches source records and HWPX fields by paragraph, rejecting moved fields' {
        $raw=Join-TestBytes @([Text.Encoding]::Unicode.GetBytes('앞'),(New-TestControlMarker 3 'umf%'),[Text.Encoding]::Unicode.GetBytes('1'),(New-TestControlMarker 4))
        $records=@([pscustomobject]@{tagId=0x42;level=0;payload=[byte[]]@()},[pscustomobject]@{tagId=0x43;level=1;payload=$raw},[pscustomobject]@{tagId=0x47;level=1;payload=(New-TestFormulaHeader '=1??%g;;1')})
        $doc=New-TestFormulaParagraphXml;$seen=[Collections.Generic.HashSet[uint32]]::new()
        Assert-HwpFormulaSectionForAudit $records $doc $seen | Should Be 1
        $seen.Clear();$doc.DocumentElement.FirstChild.FirstChild.InnerText='앞앞'
        {Assert-HwpFormulaSectionForAudit $records $doc $seen} | Should Throw 'position'
        $seen.Clear();$extra=[pscustomobject]@{tagId=0x43;level=1;payload=[byte[]]@()}
        {Assert-HwpFormulaSectionForAudit @($records+$extra) $doc $seen} | Should Throw 'Ambiguous'
    }
    It 'returns to the containing paragraph after a nested table paragraph' {
        $raw=Join-TestBytes @([Text.Encoding]::Unicode.GetBytes('앞'),(New-TestControlMarker 3 'umf%'),[Text.Encoding]::Unicode.GetBytes('1'),(New-TestControlMarker 4))
        $records=@([pscustomobject]@{tagId=0x42;level=0;payload=[byte[]]@()},[pscustomobject]@{tagId=0x43;level=1;payload=$raw},[pscustomobject]@{tagId=0x42;level=3;payload=[byte[]]@()},[pscustomobject]@{tagId=0x43;level=4;payload=[byte[]]@()},[pscustomobject]@{tagId=0x47;level=1;payload=(New-TestFormulaHeader '=1??%g;;1')})
        $doc=New-TestFormulaParagraphXml
        $nested=$doc.CreateElement('hp','tbl','urn:test');$child=$doc.CreateElement('hp','p','urn:test');$null=$nested.AppendChild($child);$null=$doc.DocumentElement.FirstChild.AppendChild($nested)
        $seen=[Collections.Generic.HashSet[uint32]]::new()
        Assert-HwpFormulaSectionForAudit $records $doc $seen | Should Be 1
        $seen.Clear();$records[4].level=4
        {Assert-HwpFormulaSectionForAudit $records $doc $seen} | Should Throw
    }
    It 'rejects a candidate package missing its expected section' {
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpPortable.psm1') -ErrorAction Stop
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $source=Join-Path $PSScriptRoot 'fixtures/source/native-fixture.hwp'
        $inspection=Get-HwpPortableInspection -LiteralPath $source
        $candidate=Join-Path $TestDrive 'no-section.hwpx'
        $zip=[IO.Compression.ZipFile]::Open($candidate,[IO.Compression.ZipArchiveMode]::Create)
        try{$null=$zip.CreateEntry('Contents/content.hpf')}finally{$zip.Dispose()}
        {Assert-HwpFormulaConversionForAudit -SourcePath $source -Source $inspection.Data -CandidatePath $candidate} | Should Throw
    }
}
