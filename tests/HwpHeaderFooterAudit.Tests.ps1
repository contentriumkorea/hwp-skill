Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpHeaderFooterAudit.psm1') -Force

function New-HfNativeRecord([int]$Tag,[int]$Level,[byte[]]$Payload){[pscustomobject]@{tagId=$Tag;level=$Level;payload=$Payload}}
function New-HfMarker([string]$Id){$b=[byte[]]::new(16);$b[0]=16;$b[14]=16;[Array]::Copy([Text.Encoding]::ASCII.GetBytes($Id),0,$b,2,4);return ,$b}
function New-HfControl([string]$Id,[int]$Scope){$b=[byte[]]::new(12);[Array]::Copy([Text.Encoding]::ASCII.GetBytes($Id),0,$b,0,4);$b[4]=$Scope;return ,$b}
function New-HfList([int]$Vertical){$b=[byte[]]::new(34);$b[0]=1;$b[4]=$Vertical -shl 5;[Array]::Copy([BitConverter]::GetBytes([uint32]42520),0,$b,8,4);[Array]::Copy([BitConverter]::GetBytes([uint32]4252),0,$b,12,4);return ,$b}
function New-HfRecords {
    @(
        (New-HfNativeRecord 0x42 0 ([byte[]]::new(22)))
        (New-HfNativeRecord 0x43 1 (New-HfMarker 'daeh'))
        (New-HfNativeRecord 0x47 1 (New-HfControl 'daeh' 2))
        (New-HfNativeRecord 0x48 2 (New-HfList 0))
        (New-HfNativeRecord 0x42 2 ([byte[]]::new(22)))
        (New-HfNativeRecord 0x42 0 ([byte[]]::new(22)))
        (New-HfNativeRecord 0x43 1 (New-HfMarker 'toof'))
        (New-HfNativeRecord 0x47 1 (New-HfControl 'toof' 1))
        (New-HfNativeRecord 0x48 2 (New-HfList 2))
        (New-HfNativeRecord 0x42 2 ([byte[]]::new(22)))
    )
}
function New-HfTarget {
    [xml]@'
<sec><p><run><ctrl><header id="1" applyPageType="ODD"><subList id="" textDirection="HORIZONTAL" lineWrap="BREAK" vertAlign="TOP" linkListIDRef="0" linkListNextIDRef="0" textWidth="42520" textHeight="4252" hasTextRef="0" hasNumRef="0"><p><run><t>header</t></run></p></subList></header></ctrl><t>body</t></run></p><p><run><ctrl><footer id="2" applyPageType="EVEN"><subList id="" textDirection="HORIZONTAL" lineWrap="BREAK" vertAlign="BOTTOM" linkListIDRef="0" linkListNextIDRef="0" textWidth="42520" textHeight="4252" hasTextRef="0" hasNumRef="0"><p><run><t>footer</t></run></p></subList></footer></ctrl><t>more</t></run></p></sec>
'@
}

Describe 'Independent HWP header and footer audit' {
    It 'accepts matching anchors scopes and sublist geometry' {
        Assert-HwpHeaderFooterSectionForAudit (New-HfRecords) (New-HfTarget) | Should Be 2
    }
    It 'rejects a control moved to another paragraph' {
        $xml=New-HfTarget;$footer=$xml.SelectSingleNode('//footer').ParentNode;$first=$xml.SelectSingleNode('/sec/p/run');$null=$first.AppendChild($footer)
        {Assert-HwpHeaderFooterSectionForAudit (New-HfRecords) $xml} | Should Throw
    }
    It 'rejects changed <Property>' -TestCases @(@{Property='applyPageType';Value='ODD'},@{Property='textWidth';Value='0'},@{Property='textHeight';Value='0'},@{Property='vertAlign';Value='TOP'},@{Property='textDirection';Value='VERTICAL'}) {
        param($Property,$Value)
        $xml=New-HfTarget;$node=if($Property -eq 'applyPageType'){$xml.SelectSingleNode('//footer')}else{$xml.SelectSingleNode('//footer/subList')};$node.SetAttribute($Property,$Value)
        {Assert-HwpHeaderFooterSectionForAudit (New-HfRecords) $xml} | Should Throw
    }
    It 'rejects an unverified native list flag or nested control' {
        $records=New-HfRecords;$records[8].payload[4]=0x80
        {Assert-HwpHeaderFooterSectionForAudit $records (New-HfTarget)} | Should Throw
        $records=@(New-HfRecords);$records+=New-HfNativeRecord 0x47 3 ([Text.Encoding]::ASCII.GetBytes(' osg'))
        {Assert-HwpHeaderFooterSectionForAudit $records (New-HfTarget)} | Should Throw
    }
    It 'rejects a later-paragraph control that precedes the footer marker' {
        $records=New-HfRecords;$column=[byte[]](New-HfMarker 'dloc');$column[0]=2;$column[14]=2
        $records[6].payload=[byte[]]($column+([byte[]](New-HfMarker 'toof')))
        {Assert-HwpHeaderFooterSectionForAudit $records (New-HfTarget)} | Should Throw
    }
    It 'rejects a column definition after a header marker' {
        $records=New-HfRecords;$column=[byte[]](New-HfMarker 'dloc');$column[0]=2;$column[14]=2
        $records[1].payload=[byte[]](([byte[]](New-HfMarker 'daeh'))+$column)
        {Assert-HwpHeaderFooterSectionForAudit $records (New-HfTarget)} | Should Throw
    }
}
