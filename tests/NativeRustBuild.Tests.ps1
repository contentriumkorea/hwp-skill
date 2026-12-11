Describe 'Native Rust converter build path safety' {
    BeforeEach {
        $root=Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $tools=Join-Path $root 'tools/hwp-convert-rust'
        $dist=Join-Path $root 'dist'
        $null=New-Item -ItemType Directory -Path $tools -Force
        $null=New-Item -ItemType Directory -Path $dist
        $build=Join-Path $tools 'build-native.ps1'
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../tools/hwp-convert-rust/build-native.ps1') -Destination $build
        $saved=@{};foreach($key in @('TEMP','TMP','TMPDIR','CARGO_HOME','CARGO_TARGET_DIR','CARGO_ENCODED_RUSTFLAGS','RUSTFLAGS')){$saved[$key]=[Environment]::GetEnvironmentVariable($key,'Process')}
        $env:CARGO_ENCODED_RUSTFLAGS=$null;$env:RUSTFLAGS=$null
    }
    AfterEach {
        foreach($key in $saved.Keys){[Environment]::SetEnvironmentVariable($key,$saved[$key],'Process')}
    }
    It 'creates a missing project tmp before calling cargo' -Skip:([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT -or [string][Runtime.InteropServices.RuntimeInformation]::OSArchitecture -cne 'X64') {
        Mock cargo {
            $release=Join-Path $env:CARGO_TARGET_DIR 'release'
            $null=New-Item -ItemType Directory -Path $release -Force
            [IO.File]::WriteAllText((Join-Path $release 'contentrium-hwp-convert.exe'),'mock worker')
            $global:LASTEXITCODE=0
        }
        $result=(& $build -OutputDirectory (Join-Path $dist 'native-build') | Out-String | ConvertFrom-Json)
        $result.Platform | Should Be 'windows-x64'
        Test-Path -LiteralPath (Join-Path $root 'tmp') -PathType Container | Should Be $true
        Test-Path -LiteralPath $result.File -PathType Leaf | Should Be $true
        $result.Sha256 | Should Be ((Get-FileHash -LiteralPath $result.File -Algorithm SHA256).Hash.ToLowerInvariant())
        @($env:CARGO_ENCODED_RUSTFLAGS.Split([char]31)) -ccontains "--remap-path-prefix=$root=/workspace" | Should Be $true
        Assert-MockCalled cargo -Exactly 1 -Scope It
    }
    It 'refuses a binary containing a local project path' -Skip:([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT -or [string][Runtime.InteropServices.RuntimeInformation]::OSArchitecture -cne 'X64') {
        Mock cargo {
            $release=Join-Path $env:CARGO_TARGET_DIR 'release';$null=New-Item -ItemType Directory -Path $release -Force
            [IO.File]::WriteAllText((Join-Path $release 'contentrium-hwp-convert.exe'),$root)
            $global:LASTEXITCODE=0
        }
        $output=Join-Path $dist 'private-path-refused'
        {& $build -OutputDirectory $output} | Should Throw
        Test-Path -LiteralPath $output | Should Be $false
    }
    It 'refuses a file in the project tmp location' -Skip:([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT -or [string][Runtime.InteropServices.RuntimeInformation]::OSArchitecture -cne 'X64') {
        [IO.File]::WriteAllText((Join-Path $root 'tmp'),'not a directory')
        Mock cargo {throw 'Cargo must not run'}
        {& $build -OutputDirectory (Join-Path $dist 'native-build')} | Should Throw
        Assert-MockCalled cargo -Exactly 0 -Scope It
    }
    It 'refuses a file in a Cargo cache location' -Skip:([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT -or [string][Runtime.InteropServices.RuntimeInformation]::OSArchitecture -cne 'X64') {
        $tmp=Join-Path $root 'tmp';$null=New-Item -ItemType Directory -Path $tmp
        [IO.File]::WriteAllText((Join-Path $tmp 'cargo-hwp-engine'),'not a directory')
        Mock cargo {throw 'Cargo must not run'}
        {& $build -OutputDirectory (Join-Path $dist 'native-build')} | Should Throw
        Assert-MockCalled cargo -Exactly 0 -Scope It
    }
}
