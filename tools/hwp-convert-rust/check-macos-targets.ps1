[CmdletBinding()]
param(
    [string]$Toolchain = '1.99.1',
    [string]$RustupHome
)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
if([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT){throw 'This check is for Windows hosts.'}
if($Toolchain -cnotmatch '^\d+\.\d+\.\d+$'){throw 'Toolchain must be a numeric Rust version.'}
$repo=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
$tempRoot=Join-Path $repo 'tmp'
if(-not $RustupHome){$RustupHome=Join-Path $tempRoot 'rustup-hwp-macos-probe'}
$RustupHome=[IO.Path]::GetFullPath($RustupHome)
if(-not $RustupHome.StartsWith($tempRoot+[IO.Path]::DirectorySeparatorChar,[StringComparison]::OrdinalIgnoreCase)){throw 'RustupHome must be inside the project tmp directory.'}
foreach($p in @($repo,$tempRoot,$RustupHome,(Join-Path $tempRoot 'cargo-hwp-engine'),(Join-Path $tempRoot 'cargo-hwp-build'))){
    $item=Get-Item -LiteralPath $p -Force -ErrorAction Stop
    while($null -ne $item){if($item.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Cross-check paths cannot traverse links.'};$item=$item.Parent}
}
$names=@('RUSTUP_HOME','CARGO_HOME','CARGO_TARGET_DIR','TEMP','TMP','TMPDIR')
$previous=@{};foreach($name in $names){$previous[$name]=[Environment]::GetEnvironmentVariable($name,'Process')}
try{
    $env:RUSTUP_HOME=$RustupHome;$env:CARGO_HOME=Join-Path $tempRoot 'cargo-hwp-engine';$env:CARGO_TARGET_DIR=Join-Path $tempRoot 'cargo-hwp-build'
    $env:TEMP=$tempRoot;$env:TMP=$tempRoot;$env:TMPDIR=$tempRoot
    $installed=@(& rustup target list --installed --toolchain $Toolchain)
    if($LASTEXITCODE -ne 0){throw 'Isolated Rust toolchain is not installed.'}
    $targets=@('aarch64-apple-darwin','x86_64-apple-darwin')
    foreach($target in $targets){if($target -cnotin $installed){throw ('Missing Rust target: '+$target)}}
    foreach($target in $targets){
        & cargo "+$Toolchain" check --locked --offline --manifest-path (Join-Path $PSScriptRoot 'Cargo.toml') --bin contentrium-hwp-convert --target $target
        if($LASTEXITCODE -ne 0){throw ('Binary type-check failed for '+$target)}
        & cargo "+$Toolchain" check --locked --offline --manifest-path (Join-Path $PSScriptRoot 'Cargo.toml') --tests --target $target
        if($LASTEXITCODE -ne 0){throw ('Test type-check failed for '+$target)}
    }
    [pscustomobject]@{Status='PASS';RustVersion=$Toolchain;Targets=$targets;Scope='type-check only';LinkedExecutable=$false;MacTestsExecuted=$false;NativeMacVerified=$false}|ConvertTo-Json -Compress
}finally{
    foreach($name in $names){[Environment]::SetEnvironmentVariable($name,$previous[$name],'Process')}
}
