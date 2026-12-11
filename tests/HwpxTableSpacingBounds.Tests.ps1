Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpHwpxScopedEdit.psm1') -Force

InModuleScope HwpHwpxScopedEdit {
    function New-SpacingBoundsTable {
        [xml]$xml=@'
<hp:tbl xmlns:hp="http://www.hancom.co.kr/hwpml/2011/paragraph" rowCnt="1" colCnt="2" cellSpacing="100">
  <hp:sz width="3300" height="700" widthRelTo="ABSOLUTE" heightRelTo="ABSOLUTE"/>
  <hp:inMargin left="0" right="0" top="0" bottom="0"/>
  <hp:tr>
    <hp:tc hasMargin="1"><hp:subList textDirection="HORIZONTAL"/><hp:cellAddr rowAddr="0" colAddr="0"/><hp:cellSpan rowSpan="1" colSpan="1"/><hp:cellSz width="1000" height="500"/><hp:cellMargin left="0" right="0" top="0" bottom="0"/></hp:tc>
    <hp:tc hasMargin="1"><hp:subList textDirection="HORIZONTAL"/><hp:cellAddr rowAddr="0" colAddr="1"/><hp:cellSpan rowSpan="1" colSpan="1"/><hp:cellSz width="2000" height="500"/><hp:cellMargin left="0" right="0" top="0" bottom="0"/></hp:tc>
  </hp:tr>
</hp:tbl>
'@
        return ,$xml.DocumentElement
    }
    Describe 'Table spacing in conversion bounds' {
        It 'includes both edge gaps while preserving the restriction on table editing' {
            $table=New-SpacingBoundsTable
            (Get-ScopedTableMinimumHeight $table) | Should Be 700
            {Get-ScopedTableGrid $table} | Should Throw 'Table edits require zero cellSpacing.'
        }
        It 'refuses stored extents that omit or misstate spacing' {
            $table=New-SpacingBoundsTable
            $table.SelectSingleNode('*[local-name()="sz"]').SetAttribute('width','3000')
            {Get-ScopedTableMinimumHeight $table} | Should Throw 'Table spacing and stored dimensions disagree.'
        }
        It 'refuses merged cells with unverified spacing' {
            $table=New-SpacingBoundsTable
            $row=$table.SelectSingleNode('*[local-name()="tr"]')
            $first=$row.SelectSingleNode('*[local-name()="tc"]')
            $null=$row.RemoveChild($row.LastChild)
            $first.SelectSingleNode('*[local-name()="cellSpan"]').SetAttribute('colSpan','2')
            $first.SelectSingleNode('*[local-name()="cellSz"]').SetAttribute('width','3000')
            {Get-ScopedTableMinimumHeight $table} | Should Throw 'Table bounds cannot resolve spacing with merged cells.'
        }
    }
}
