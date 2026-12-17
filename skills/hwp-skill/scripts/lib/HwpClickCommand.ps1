# Parse data only. Commands with mappings, bindings or other trailing actions are rejected.
function Read-HwpPlainClickCommand {
    param([Parameter(Mandatory)][string]$Command)
    if($Command.Length -gt 32768){throw 'Click field command exceeds the limit.'}
    $encoding=[Text.UnicodeEncoding]::new($false,$false,$true)
    $match=[regex]::Match($command,'\AClickhere:set:([0-9]+):Direction:wstring:([0-9]+):',[Text.RegularExpressions.RegexOptions]::CultureInvariant)
    if(-not $match.Success){throw 'Unsupported HWP click field command.'}
    $declared=[int]0;$hintLength=[int]0
    if(-not [int]::TryParse($match.Groups[1].Value,[ref]$declared) -or -not [int]::TryParse($match.Groups[2].Value,[ref]$hintLength)){throw 'Invalid HWP click field lengths.'}
    $restStart=$match.Groups[2].Index-'Direction:wstring:'.Length
    if($command.Length-$restStart-1 -ne $declared -or $hintLength -gt $command.Length-$match.Length){throw 'Invalid HWP click field command length.'}
    $hint=$command.Substring($match.Length,$hintLength);$at=$match.Length+$hintLength
    $suffix=[regex]::Match($command.Substring($at),'\A HelpState:wstring:([0-9]+):',[Text.RegularExpressions.RegexOptions]::CultureInvariant)
    $helpLength=[int]0
    if(-not $suffix.Success -or -not [int]::TryParse($suffix.Groups[1].Value,[ref]$helpLength)){throw 'Invalid HWP click field help.'}
    $at+=$suffix.Length
    if($helpLength -gt $command.Length-$at -or $command.Substring($at+$helpLength) -cne '  '){throw 'Invalid HWP click field help length.'}
    $help=$command.Substring($at,$helpLength)
    try{$null=$encoding.GetByteCount($hint);$null=$encoding.GetByteCount($help)}catch{throw 'Invalid UTF-16 in HWP click field.'}
    return [pscustomobject]@{Hint=$hint;Help=$help}
}
