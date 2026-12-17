# Read the three length-delimited property sets. Values can contain spaces,
# colons or text resembling keys. Never interpret the command as instructions.
function Read-HwpFormSet {
    param([string]$Text,[ref]$Cursor,[string]$Expected)
    $match=[regex]::Match($Text.Substring($Cursor.Value),'\A([A-Za-z]+):set:([0-9]{1,5}):')
    if (!$match.Success -or $match.Groups[1].Value -cne $Expected) { throw 'Unexpected form property set.' }
    $offset=$Cursor.Value+$match.Length
    $end=$offset+[int]$match.Groups[2].Value
    if ($end -ge $Text.Length -or $Text[$end] -cne ' ') { throw 'Truncated form property set.' }
    $values=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    $parser=[regex]'\G([A-Za-z][A-Za-z0-9]{0,47}):(int|uint|bool|wstring):(-?[0-9]{1,11})'
    while ($offset -lt $end) {
        $field=$parser.Match($Text,$offset)
        if (!$field.Success -or $values.Count -ge 64) { throw 'Invalid form property.' }
        $key=$field.Groups[1].Value
        if ($values.ContainsKey($key)) { throw 'Duplicate form property.' }
        $offset+=$field.Length
        $n=[long]$field.Groups[3].Value
        switch -CaseSensitive ($field.Groups[2].Value) {
            'wstring' {
                if ($n -lt 0 -or $offset+1+$n -ge $end -or $Text[$offset] -cne ':') { throw 'Invalid form string length.' }
                $offset++
                $value=$Text.Substring($offset,[int]$n)
                $null=[Xml.XmlConvert]::VerifyXmlChars($value)
                $offset+=[int]$n
            }
            'bool' {
                if ($field.Groups[3].Value -cnotin @('0','1')) { throw 'Invalid form flag.' }
                $value=[bool]$n
            }
            'int' { $value=[int]$n }
            'uint' { $value=[uint32]$n }
        }
        if ($offset -ge $end -or $Text[$offset] -cne ' ') { throw 'Invalid form delimiter.' }
        $offset++
        $values.Add($key,$value)
    }
    $Cursor.Value=$end+1
    return ,$values
}

function Read-HwpFormObject {
    param([byte[]]$Payload,[byte[]]$Header)
    if ($Payload.Length -lt 14 -or $Header.Length -ne 46 -or
        [BitConverter]::ToUInt32($Payload,0) -ne [BitConverter]::ToUInt32($Payload,4) -or
        [BitConverter]::ToUInt32($Payload,8) -ne [BitConverter]::ToUInt16($Payload,12) -or
        14+2*[int][BitConverter]::ToUInt16($Payload,12) -ne $Payload.Length) {
        throw 'Unsupported form record.'
    }
    $kind=switch -CaseSensitive ([Text.Encoding]::ASCII.GetString($Payload,0,4)) {
        'tde+' {'edit'}
        'tbp+' {'btn'}
        'tbr+' {'radioBtn'}
        'boc+' {'comboBox'}
        default { throw 'Unsupported form kind.' }
    }
    $set=if ($kind -ceq 'edit') {'EditSet'} elseif ($kind -ceq 'comboBox') {'ComboBoxSet'} else {'ButtonSet'}
    $s=[Text.UnicodeEncoding]::new($false,$false,$true).GetString($Payload,14,$Payload.Length-14)
    $pos=0
    $common=Read-HwpFormSet $s ([ref]$pos) 'CommonSet'
    $font=Read-HwpFormSet $s ([ref]$pos) 'CharShapeSet'
    $item=Read-HwpFormSet $s ([ref]$pos) $set
    if ($pos -ne $s.Length -or $common['Name'] -isnot [string] -or $common['Command'] -isnot [string] -or
        $common['TabOrder'] -isnot [int] -or $font['CharShapeID'] -isnot [int]) { throw 'Invalid form properties.' }
    $masked=$false
    if ($kind -ceq 'edit') {
        if ($item['PasswordChar'] -isnot [string] -or $item['Text'] -isnot [string]) { throw 'Missing form mask or text.' }
        $masked=$item['PasswordChar'].Length -gt 0
    }
    $display=if ($masked) { $null } elseif ($kind -cin @('edit','comboBox')) { $item['Text'] } else { $item['Caption'] }
    if (!$masked -and $display -isnot [string]) { throw 'Invalid form display text.' }
    $properties=[ordered]@{
        element=$kind; name=$common['Name']; tabOrder=$common['TabOrder']; enabled=$common['Enabled']
        editable=$common['Editable']; printable=$common['Printable']; masked=$masked
        hasCommand=($common['Command'].Length -gt 0); charPrIDRef=$font['CharShapeID']
        width=[BitConverter]::ToUInt32($Header,16); height=[BitConverter]::ToUInt32($Header,20)
    }
    if ($kind -ceq 'edit') {
        $properties['readOnly']=$item['ReadOnly']
        $properties['maxLength']=$item['MaxLength']
        $properties['multiLine']=$item['MultiLine']
        $properties['numOnly']=$item['Number']
    } elseif ($kind -ceq 'radioBtn') {
        $properties['value']=$item['Value']
        $properties['radioGroupName']=$item['RadioGroupName']
    }
    [pscustomobject]@{properties=[pscustomobject]$properties;displayText=$display}
}
