Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpClickHereAudit.psm1') -Force

function New-ClickMarker([int]$Code,[string]$Id=''){
    $b=[byte[]]::new(16);[Array]::Copy([BitConverter]::GetBytes([uint16]$Code),$b,2)
    if($Id){[Array]::Copy([Text.Encoding]::ASCII.GetBytes($Id),0,$b,2,4)};,$b
}
function Join-ClickBytes([object[]]$Parts){$s=[IO.MemoryStream]::new();try{foreach($p in $Parts){$s.Write($p,0,$p.Length)};,$s.ToArray()}finally{$s.Dispose()}}
function New-ClickFixture {
    $hint='Fill:here';$help='Help:here';$rest="Direction:wstring:$($hint.Length):$hint HelpState:wstring:$($help.Length):$help  "
    $command="Clickhere:set:$($rest.Length-1):$rest";$cmd=[Text.Encoding]::Unicode.GetBytes($command)
    $header=[byte[]]::new(19+$cmd.Length);[Array]::Copy([Text.Encoding]::ASCII.GetBytes('klc%'),$header,4);[Array]::Copy([BitConverter]::GetBytes([uint32]0x8001),0,$header,4,4);$header[8]=9;[Array]::Copy([BitConverter]::GetBytes([uint16]$command.Length),0,$header,9,2);[Array]::Copy($cmd,0,$header,11,$cmd.Length);[Array]::Copy([BitConverter]::GetBytes([uint32]123),0,$header,11+$cmd.Length,4)
    $name='who';$nameBytes=[Text.Encoding]::Unicode.GetBytes($name);$nameRecord=[byte[]]::new(12+$nameBytes.Length);[Array]::Copy([byte[]](0x1b,2,1,0,0,0,0,0x40,1,0),$nameRecord,10);[Array]::Copy([BitConverter]::GetBytes([uint16]$name.Length),0,$nameRecord,10,2);[Array]::Copy($nameBytes,0,$nameRecord,12,$nameBytes.Length)
    $wire=Join-ClickBytes @([Text.Encoding]::Unicode.GetBytes('A'),(New-ClickMarker 3 'klc%'),[Text.Encoding]::Unicode.GetBytes('value'),(New-ClickMarker 4))
    $records=@([pscustomobject]@{tagId=0x42;level=0;payload=[byte[]]@()},[pscustomobject]@{tagId=0x43;level=1;payload=$wire},[pscustomobject]@{tagId=0x47;level=1;payload=$header},[pscustomobject]@{tagId=0x57;level=2;payload=$nameRecord})
    [xml]$xml='<hp:p xmlns:hp="urn:test"><hp:run charPrIDRef="0"><hp:t>A</hp:t><hp:ctrl><hp:fieldBegin id="999" type="CLICK_HERE" name="who" editable="1" dirty="0" fieldid="627272811"><hp:parameters cnt="3"><hp:integerParam name="Prop">9</hp:integerParam><hp:stringParam name="Command"/><hp:stringParam name="Direction"/></hp:parameters></hp:fieldBegin></hp:ctrl><hp:t>value</hp:t><hp:ctrl><hp:fieldEnd beginIDRef="999" fieldid="627272811"/></hp:ctrl></hp:run></hp:p>'
    $xml.SelectSingleNode('//*[local-name()="stringParam" and @name="Command"]').InnerText=$command
    $xml.SelectSingleNode('//*[local-name()="stringParam" and @name="Direction"]').InnerText=$hint
    [pscustomobject]@{Header=$header;NameRecord=$nameRecord;Records=$records;Xml=$xml}
}

Describe 'Independent HWP click field audit' {
    It 'preserves a filled field with separate prompt, help, and name' {
        $f=New-ClickFixture;$h=Read-HwpClickHeaderForAudit $f.Header
        $h.Hint | Should Be 'Fill:here';$h.Help | Should Be 'Help:here';(Read-HwpClickNameForAudit $f.NameRecord) | Should Be 'who'
        $a=[Collections.Generic.HashSet[uint32]]::new();$b=[Collections.Generic.HashSet[uint32]]::new()
        Assert-HwpClickSectionForAudit $f.Records $f.Xml $a $b | Should Be 1
    }
    It 'rejects changed source field flags and trailing bytes' {
        $f=New-ClickFixture;$f.Header[4]=0
        {Read-HwpClickHeaderForAudit $f.Header} | Should Throw
        $f=New-ClickFixture;$f.Header[$f.Header.Length-1]=1
        {Read-HwpClickHeaderForAudit $f.Header} | Should Throw
    }
    It 'rejects changed display value, field command, name, or end reference' {
        foreach($change in @('display','command','name','end')){
            $f=New-ClickFixture
            switch($change){
                'display' {$f.Xml.SelectNodes('//*[local-name()="t"]')[1].InnerText='wrong'}
                'command' {$f.Xml.SelectSingleNode('//*[local-name()="stringParam" and @name="Command"]').InnerText='changed'}
                'name' {$f.Xml.SelectSingleNode('//*[local-name()="fieldBegin"]').SetAttribute('name','wrong')}
                'end' {$f.Xml.SelectSingleNode('//*[local-name()="fieldEnd"]').SetAttribute('beginIDRef','998')}
            }
            $a=[Collections.Generic.HashSet[uint32]]::new();$b=[Collections.Generic.HashSet[uint32]]::new()
            {Assert-HwpClickSectionForAudit $f.Records $f.Xml $a $b} | Should Throw
        }
    }
    It 'rejects missing or duplicate source names and IDs' {
        $f=New-ClickFixture;$a=[Collections.Generic.HashSet[uint32]]::new();$b=[Collections.Generic.HashSet[uint32]]::new()
        {Assert-HwpClickSectionForAudit $f.Records[0..2] $f.Xml $a $b} | Should Throw
        $a.Clear();$b.Clear();$null=$a.Add([uint32]123)
        {Assert-HwpClickSectionForAudit $f.Records $f.Xml $a $b} | Should Throw
    }
    It 'does not assume an unfilled placeholder is a filled field' {
        $f=New-ClickFixture
        $f.Records[1].payload=Join-ClickBytes @([Text.Encoding]::Unicode.GetBytes('A'),(New-ClickMarker 3 'klc%'),(New-ClickMarker 4))
        $f.Xml.SelectNodes('//*[local-name()="t"]')[1].InnerText=''
        $a=[Collections.Generic.HashSet[uint32]]::new();$b=[Collections.Generic.HashSet[uint32]]::new()
        {Assert-HwpClickSectionForAudit $f.Records $f.Xml $a $b} | Should Throw
    }
}
