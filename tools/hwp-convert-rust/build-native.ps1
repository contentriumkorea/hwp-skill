[CmdletBinding()]
param([Parameter(Mandatory)][string]$OutputDirectory)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$repo=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
$output=[IO.Path]::GetFullPath($OutputDirectory)
$comparison=if([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT){[StringComparison]::OrdinalIgnoreCase}else{[StringComparison]::Ordinal}
if(-not $output.StartsWith($repo+[IO.Path]::DirectorySeparatorChar,$comparison)){throw 'Output must be inside the project.'}
if(Test-Path -LiteralPath $output){throw 'Output directory already exists.'}
$parent=Split-Path -Parent $output
if(-not (Test-Path -LiteralPath $parent -PathType Container)){throw 'Output parent does not exist.'}
foreach($path in @($parent,$repo)){$node=Get-Item -LiteralPath $path -Force;while($null -ne $node){if($node.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Linked output ancestry refused.'};$node=$node.Parent}}
$arch=[string][Runtime.InteropServices.RuntimeInformation]::OSArchitecture
if([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and $arch -ceq 'X64'){$platform='windows-x64';$exe='contentrium-hwp-convert.exe'}
elseif([Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([Runtime.InteropServices.OSPlatform]::OSX) -and $arch -in @('Arm64','X64')){$platform=if($arch -ceq 'Arm64'){'macos-arm64'}else{'macos-x64'};$exe='contentrium-hwp-convert'}
else{throw 'Build is supported on native Windows x64 or macOS x64/arm64.'}
$tempRoot=Join-Path $repo 'tmp'
if(-not (Test-Path -LiteralPath $tempRoot)){ $null=New-Item -ItemType Directory -Path $tempRoot -ErrorAction Stop }
$env:CARGO_TARGET_DIR=Join-Path $tempRoot 'cargo-hwp-build'
$env:CARGO_HOME=Join-Path $tempRoot 'cargo-hwp-engine'
foreach($path in @($tempRoot,$env:CARGO_HOME,$env:CARGO_TARGET_DIR)){
    $node=Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    if($null -ne $node -and (($node.Attributes -band [IO.FileAttributes]::ReparsePoint) -or -not $node.PSIsContainer)){throw 'Project tmp or Cargo cache is linked or is not a directory.'}
}
$env:TEMP=$tempRoot;$env:TMP=$tempRoot;$env:TMPDIR=$tempRoot
if($env:RUSTFLAGS -and -not $env:CARGO_ENCODED_RUSTFLAGS){throw 'Use CARGO_ENCODED_RUSTFLAGS instead of RUSTFLAGS for a privacy-safe build.'}
$flags=[Collections.Generic.List[string]]::new()
if($env:CARGO_ENCODED_RUSTFLAGS){foreach($item in $env:CARGO_ENCODED_RUSTFLAGS.Split([char]31)){if($item){$flags.Add($item)}}}
$profile=[Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)
if(-not [string]::IsNullOrWhiteSpace($profile) -and $profile.Length -gt 3){$flags.Add("--remap-path-prefix=$profile=/build-user")}
$flags.Add("--remap-path-prefix=$repo=/workspace")
$env:CARGO_ENCODED_RUSTFLAGS=$flags -join [char]31
& cargo build --release --locked --manifest-path (Join-Path $PSScriptRoot 'Cargo.toml') --bin contentrium-hwp-convert
if($LASTEXITCODE -ne 0){throw 'Rust build failed.'}
$built=Join-Path $env:CARGO_TARGET_DIR ('release/'+$exe)
if(-not (Test-Path -LiteralPath $built -PathType Leaf)){throw 'Build output missing.'}
$bytes=[IO.File]::ReadAllBytes($built)
$byteText=[Text.Encoding]::GetEncoding(28591).GetString($bytes)
foreach($privatePath in @($repo,$profile)){
    if([string]::IsNullOrWhiteSpace($privatePath) -or $privatePath.Length -le 3){continue}
    foreach($encoding in @([Text.Encoding]::UTF8,[Text.Encoding]::Unicode)){
        $needle=[Text.Encoding]::GetEncoding(28591).GetString($encoding.GetBytes($privatePath))
        if($byteText.IndexOf($needle,[StringComparison]::OrdinalIgnoreCase) -ge 0){throw 'Build contains a private local path; output was not published.'}
    }
}
$null=New-Item -ItemType Directory -Path $output -ErrorAction Stop
$outFile=Join-Path $output $exe
Copy-Item -LiteralPath $built -Destination $outFile -ErrorAction Stop
if([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT){& chmod u+x -- $outFile;if($LASTEXITCODE -ne 0){throw 'Executable permission failed.'}}
$hash=(Get-FileHash -LiteralPath $outFile -Algorithm SHA256).Hash.ToLowerInvariant()
[pscustomobject]@{Platform=$platform;File=$outFile;Sha256=$hash;RustEngine='HwpForge 0.16.11';SourceCommit='65889e8d835d229b38e2922a7fc35081fdcee49c';NativeSmokeTested=$false}|ConvertTo-Json
