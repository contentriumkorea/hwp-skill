Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpHyphenAudit.psm1') -Force

Describe 'Independent HWP special hyphen audit' {
    It 'checks hyphen positions and distinguishes special and literal characters' {
        $records=@(
            [pscustomobject]@{tagId=0x42;payload=[byte[]]@()},
            [pscustomobject]@{tagId=0x43;payload=[byte[]]@(65,0,24,0,66,0,30,0,67,0,31,0,68,0,13,0)}
        )
        $expected=Get-HwpHyphensForAudit $records;@($expected).Count | Should Be 1;$expected[0] | Should Be '0:1'
        [xml]$xml='<s xmlns:hp="http://www.hancom.co.kr/hwpml/2011/paragraph"><hp:p><hp:run><hp:t>A<hp:hypen/>B<hp:nbSpace/>C<hp:fwSpace/>D</hp:t></hp:run></hp:p></s>'
        {Assert-HwpxHyphenNodesForAudit $xml $expected} | Should Not Throw
        $lost=[xml]$xml.OuterXml;$hypen=$lost.SelectSingleNode('//*[local-name()="hypen"]');$null=$hypen.ParentNode.ReplaceChild($lost.CreateTextNode('-'),$hypen)
        {Assert-HwpxHyphenNodesForAudit $lost $expected} | Should Throw
        $moved=[xml]$xml.OuterXml;$hypen=$moved.SelectSingleNode('//*[local-name()="hypen"]');$null=$hypen.ParentNode.AppendChild($hypen)
        {Assert-HwpxHyphenNodesForAudit $moved $expected} | Should Throw
    }
    It 'rejects truncated extended HWP controls' {
        $records=@([pscustomobject]@{tagId=0x42;payload=[byte[]]@()},[pscustomobject]@{tagId=0x43;payload=[byte[]]@(2,0)})
        {Get-HwpHyphensForAudit $records} | Should Throw
    }
}
