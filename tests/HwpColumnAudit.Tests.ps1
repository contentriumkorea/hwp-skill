Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpColumnAudit.psm1') -Force

function New-ColumnAuditRecords {
    $rows=[Collections.Generic.List[object]]::new()
    foreach($entry in @(@(1,0,0),@(2,2268,1),@(1,2268,0))){
        $rows.Add([pscustomobject]@{tagId=0x42;level=0;payload=[byte[]]@()})
        $rows.Add([pscustomobject]@{tagId=0x43;level=1;payload=[byte[]]@(2,0,100,108,111,99,0,0,0,0,0,0,0,0,2,0)})
        $bytes=[byte[]]::new(16);[Array]::Copy([Text.Encoding]::ASCII.GetBytes('dloc'),0,$bytes,0,4)
        [Array]::Copy([BitConverter]::GetBytes([uint16](0x1000 -bor ($entry[0] -shl 2))),0,$bytes,4,2)
        [Array]::Copy([BitConverter]::GetBytes([uint16]$entry[1]),0,$bytes,6,2)
        if($entry[2]){$bytes[10]=4;$bytes[11]=6;$bytes[13]=255}
        $rows.Add([pscustomobject]@{tagId=0x47;level=1;payload=$bytes})
    }
    return ,$rows.ToArray()
}

function New-ColumnAuditXml {
    [xml]@'
<s xmlns:hp="http://www.hancom.co.kr/hwpml/2011/paragraph"><hp:p><hp:run><hp:ctrl><hp:colPr type="NEWSPAPER" layout="LEFT" colCount="1" sameSz="1" sameGap="0"/></hp:ctrl></hp:run></hp:p><hp:p><hp:run><hp:ctrl><hp:colPr type="NEWSPAPER" layout="LEFT" colCount="2" sameSz="1" sameGap="2268"><hp:colLine type="DASH_DOT" width="0.4 mm" color="#00FF00"/></hp:colPr></hp:ctrl></hp:run></hp:p><hp:p><hp:run><hp:ctrl><hp:colPr type="NEWSPAPER" layout="LEFT" colCount="1" sameSz="1" sameGap="2268"/></hp:ctrl></hp:run></hp:p></s>
'@
}

Describe 'Independent HWP column transition audit' {
    It 'matches exact native separator widths and rejects an unverified combination' {
        foreach($pair in @(@(8,9,'DOUBLE_SLIM','0.7 mm'),@(4,1,'DASH_DOT','0.12 mm'))){
            $records=New-ColumnAuditRecords
            $records[5].payload[10]=$pair[0];$records[5].payload[11]=$pair[1]
            $expected=Get-HwpColumnDefinitionsForAudit $records
            $xml=New-ColumnAuditXml
            $line=$xml.SelectSingleNode('//*[local-name()="colLine"]')
            $line.SetAttribute('type',$pair[2]);$line.SetAttribute('width',$pair[3])
            {Assert-HwpColumnNodesForAudit $xml $expected}|Should Not Throw
            $line.SetAttribute('width','0.4 mm')
            {Assert-HwpColumnNodesForAudit $xml $expected}|Should Throw
            $records[5].payload[11]=15
            {Get-HwpColumnDefinitionsForAudit $records}|Should Throw
        }
    }
    It 'accepts only the canonical first-paragraph single-column cell reset' {
        $records=New-ColumnAuditRecords
        $inner=New-ColumnAuditRecords
        $inner[0].level=2;$inner[1].level=3;$inner[2].level=3
        $header=[pscustomobject]@{tagId=0x48;level=2;payload=[byte[]]::new(47)}
        $rows=@($records[0..2]) + @($header) + @($inner[0..2])
        $expected=Get-HwpColumnDefinitionsForAudit $rows
        $expected[1].inCell | Should Be $true
        $col='<hp:ctrl><hp:colPr type="NEWSPAPER" layout="LEFT" colCount="1" sameSz="1" sameGap="0"/></hp:ctrl>'
        [xml]$xml='<s xmlns:hp="http://www.hancom.co.kr/hwpml/2011/paragraph"><hp:p><hp:run>'+$col+'<hp:tbl><hp:tr><hp:tc><hp:subList><hp:p><hp:run>'+$col+'</hp:run></hp:p></hp:subList></hp:tc></hp:tr></hp:tbl></hp:run></hp:p></s>'
        {Assert-HwpColumnNodesForAudit $xml $expected}|Should Not Throw
        [xml]$bad=$xml.OuterXml.Replace('<hp:subList>','<hp:subList><hp:p/>')
        {Assert-HwpColumnNodesForAudit $bad $expected}|Should Throw
        $inner[2].payload[6]=1
        {Get-HwpColumnDefinitionsForAudit $rows}|Should Throw
    }
    It 'matches every transition including separator and anchor' {
        $expected=Get-HwpColumnDefinitionsForAudit (New-ColumnAuditRecords)
        $expected.Count | Should Be 3
        {Assert-HwpColumnNodesForAudit (New-ColumnAuditXml) $expected} | Should Not Throw
    }
    It 'rejects a lost transition, changed gap, moved anchor or altered separator' {
        $expected=Get-HwpColumnDefinitionsForAudit (New-ColumnAuditRecords)
        foreach($change in @('missing','gap','anchor','color','after-text')){
            $xml=New-ColumnAuditXml;$all=@($xml.SelectNodes('//*[local-name()="colPr"]'))
            switch($change){
                'missing' {$null=$all[1].ParentNode.RemoveChild($all[1])}
                'gap' {$all[1].SetAttribute('sameGap','0')}
                'anchor' {$paras=@($xml.SelectNodes('//*[local-name()="p"]'));$null=$paras[2].FirstChild.AppendChild($all[1])}
                'color' {$all[1].FirstChild.SetAttribute('color','#FF0000')}
                'after-text' {$run=$all[1].ParentNode.ParentNode;$text=$xml.CreateElement('hp','t','http://www.hancom.co.kr/hwpml/2011/paragraph');$text.InnerText='moved';$null=$run.InsertBefore($text,$run.FirstChild)}
            }
            {Assert-HwpColumnNodesForAudit $xml $expected} | Should Throw
        }
    }
    It 'rejects a transition without a verified leading HWP marker' {
        $records=New-ColumnAuditRecords;$records[4].payload[2]=0
        {Get-HwpColumnDefinitionsForAudit $records} | Should Throw
    }
    It 'rejects unequal-width HWP columns until their mapping is verified' {
        $records=New-ColumnAuditRecords;$records[5].payload[5]=0
        {Get-HwpColumnDefinitionsForAudit $records} | Should Throw
    }
    It 'checks independently the two verified unequal column widths and gap' {
        $records=New-ColumnAuditRecords;$records[5].payload=[byte[]]@(100,108,111,99,8,0,0,0,99,40,211,6,202,80,0,0,0,0,0,0,0,0)
        $expected=Get-HwpColumnDefinitionsForAudit $records;$expected[1].widths.Count | Should Be 2
        $xml=New-ColumnAuditXml;$column=$xml.SelectNodes('//*[local-name()="colPr"]')[1];$column.SetAttribute('sameSz','0');$column.SetAttribute('sameGap','0');$null=$column.RemoveChild($column.FirstChild)
        foreach($pair in @(@('10339','1747'),@('20682','0'))){$node=$xml.CreateElement('hp','colSz','http://www.hancom.co.kr/hwpml/2011/paragraph');$node.SetAttribute('width',$pair[0]);$node.SetAttribute('gap',$pair[1]);$null=$column.AppendChild($node)}
        {Assert-HwpColumnNodesForAudit $xml $expected} | Should Not Throw
        $column.FirstChild.SetAttribute('gap','1748');{Assert-HwpColumnNodesForAudit $xml $expected} | Should Throw
        $records[5].payload[14]=1;{Get-HwpColumnDefinitionsForAudit $records} | Should Throw
    }
}
