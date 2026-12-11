$modulePath=Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpInputConvert.psm1'
Import-Module $modulePath -Force
$conversionModule=Get-Module HwpInputConvert

Describe 'Bundled native worker staging' {
    BeforeEach {
        $case=Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null=New-Item -ItemType Directory -Path $case
        $source=Join-Path $case 'original-worker'
        [IO.File]::WriteAllText($source,"#!/bin/sh`nprintf ready`n",[Text.UTF8Encoding]::new($false))
        $hash=(Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash.ToLowerInvariant()
        $workspace=Join-Path $case 'workspace';$null=New-Item -ItemType Directory -Path $workspace
    }
    It 'copies and checks a worker without modifying the original' {
        $staged=& $conversionModule {param($s,$w,$h) Copy-HwpNativeWorkerForExecution -Source $s -Workspace $w -ExpectedSha256 $h} $source $workspace $hash
        (Get-FileHash -LiteralPath $staged -Algorithm SHA256).Hash.ToLowerInvariant() | Should Be $hash
        (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash.ToLowerInvariant() | Should Be $hash
    }
    It 'rejects a mismatched checksum before execution' {
        {& $conversionModule {param($s,$w) Copy-HwpNativeWorkerForExecution -Source $s -Workspace $w -ExpectedSha256 ('0'*64)} $source $workspace} | Should Throw
        (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash.ToLowerInvariant() | Should Be $hash
    }
    It 'never overwrites a pre-existing staged file' {
        $existing=Join-Path $workspace '.hwp-native-worker';[IO.File]::WriteAllText($existing,'preserve')
        {& $conversionModule {param($s,$w,$h) Copy-HwpNativeWorkerForExecution -Source $s -Workspace $w -ExpectedSha256 $h} $source $workspace $hash} | Should Throw
        [IO.File]::ReadAllText($existing) | Should BeExactly 'preserve'
    }
    It 'restores execution on a private copy on macOS without changing the source mode' -Skip:(-not [Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([Runtime.InteropServices.OSPlatform]::OSX)) {
        & /bin/chmod 'a-x' $source
        $LASTEXITCODE | Should Be 0
        $staged=& $conversionModule {param($s,$w,$h) Copy-HwpNativeWorkerForExecution -Source $s -Workspace $w -ExpectedSha256 $h -MakeExecutable} $source $workspace $hash
        (& $staged) | Should BeExactly 'ready'
        $LASTEXITCODE | Should Be 0
        & /bin/test -x $source
        $LASTEXITCODE | Should Be 1
        $global:LASTEXITCODE=0
    }
}
