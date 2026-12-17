# Do not reuse generic element projection for interactive controls. It could
# expose event commands and text protected by a password character.
function Get-HwpxFormObjectData {
    param([Xml.XmlElement]$Node)
    $hp='http://www.hancom.co.kr/hwpml/2011/paragraph'
    $kind=$Node.LocalName
    $masked=$Node.GetAttribute('passwordChar').Length -gt 0
    $linked=$Node.GetAttribute('command').Length -gt 0 -or
        $null -ne $Node.SelectSingleNode(".//*[local-name()='parameterset' or local-name()='metaTag']")
    $p=[ordered]@{
        element=$kind; name=$Node.GetAttribute('name'); masked=$masked; hasCommand=$linked
        tabOrder=Get-HwpxNodeIntegerAttribute $Node 'tabOrder'
        editable=Get-HwpxNodeBooleanAttribute $Node 'editable'
        enabled=Get-HwpxNodeBooleanAttribute $Node 'enabled'
        printable=Get-HwpxNodeBooleanAttribute $Node 'printable'
    }
    $size=$Node.SelectSingleNode("*[local-name()='sz' and namespace-uri()='$hp']")
    if ($null -ne $size) {
        $p.width=Get-HwpxNodeIntegerAttribute $size 'width'
        $p.height=Get-HwpxNodeIntegerAttribute $size 'height'
    }
    $display=$null
    if (!$masked -and $kind -ceq 'edit') {
        $values=$Node.SelectNodes("*[local-name()='text' and namespace-uri()='$hp']")
        if ($values.Count -eq 1 -and !$values[0].SelectSingleNode('*')) { $display=$values[0].InnerText }
        $p.readOnly=Get-HwpxNodeBooleanAttribute $Node 'readOnly'
        $p.multiLine=Get-HwpxNodeBooleanAttribute $Node 'multiLine'
        $p.numOnly=Get-HwpxNodeBooleanAttribute $Node 'numOnly'
        $p.maxLength=Get-HwpxNodeIntegerAttribute $Node 'maxLength'
    } elseif (!$masked -and $kind -cin @('listBox','comboBox')) {
        $p.value=$Node.GetAttribute('selectedValue')
        $items=$Node.SelectNodes("*[local-name()='listItem' and namespace-uri()='$hp']")
        if ($items.Count -gt 4096) { throw 'Too many form options.' }
        $p.items=@(foreach ($item in $items) {
            [pscustomobject]@{displayText=$item.GetAttribute('displayText');value=$item.GetAttribute('value')}
        })
        $selected=@($p.items | Where-Object { [string]::Equals($_.value,$p.value,[StringComparison]::Ordinal) })
        if ($selected.Count -eq 1) { $display=$selected[0].displayText }
    } elseif (!$masked) {
        $p.value=$Node.GetAttribute('value')
        if ($kind -ceq 'radioBtn') { $p.radioGroupName=$Node.GetAttribute('radioGroupName') }
        $display=$Node.GetAttribute('caption')
    }
    return [pscustomobject]@{properties=[pscustomobject]$p;displayText=$display}
}
