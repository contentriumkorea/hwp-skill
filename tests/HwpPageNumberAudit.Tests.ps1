Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpPageNumberAudit.psm1') -Force

Describe 'Independent HWP page-number preservation audit' {
    BeforeEach {
        $record=[pscustomobject]@{tagId=0x47;level=1;payload=[byte[]]@(112,110,103,112,0,5,0,0,0,0,0,0,0,0,45,0)}
        [xml]$target='<sec><p><run><ctrl><pageNum pos="BOTTOM_CENTER" formatType="DIGIT" sideChar="-"/></ctrl></run></p></sec>'
    }
    It 'accepts the independently matched source and output' {
        Assert-HwpPageNumberSectionForAudit @($record) $target | Should Be 1
    }
    It 'rejects a modified page position, numbering format, or decoration' {
        foreach($name in @('pos','formatType','sideChar')){
            $copy=[xml]$target.OuterXml
            $copy.SelectSingleNode('//*[local-name()="pageNum"]').SetAttribute($name,'changed')
            {Assert-HwpPageNumberSectionForAudit @($record) $copy} | Should Throw
        }
    }
    It 'rejects missing, duplicated and unsupported source controls' {
        {Assert-HwpPageNumberSectionForAudit @() $target} | Should Throw
        {Assert-HwpPageNumberSectionForAudit @($record,$record) $target} | Should Throw
        $record.payload[6]=1
        {Assert-HwpPageNumberSectionForAudit @($record) $target} | Should Throw
    }
    It 'rejects a page number in an unexpected nested location' {
        [xml]$nested='<sec><p><run><ctrl><tbl><p><run><ctrl><pageNum pos="BOTTOM_CENTER" formatType="DIGIT" sideChar="-"/></ctrl></run></p></tbl></ctrl></run></p></sec>'
        {Assert-HwpPageNumberSectionForAudit @($record) $nested} | Should Throw
    }
    It 'accepts the confirmed Roman-number variant and rejects altered output' {
        $record.payload[4]=2;$record.payload[5]=9
        $page=$target.SelectSingleNode('//*[local-name()="pageNum"]')
        $page.SetAttribute('formatType','ROMAN_CAPITAL');$page.SetAttribute('pos','INSIDE_TOP')
        Assert-HwpPageNumberSectionForAudit @($record) $target | Should Be 1
        $page.SetAttribute('formatType','DIGIT')
        {Assert-HwpPageNumberSectionForAudit @($record) $target} | Should Throw
    }
}
