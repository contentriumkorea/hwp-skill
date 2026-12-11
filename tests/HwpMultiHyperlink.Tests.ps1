$cli=Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/Invoke-HwpSkill.ps1'
$generator=Join-Path $PSScriptRoot 'fixtures/New-MultiHyperlinkFixture.ps1'
$vendor=Join-Path $PSScriptRoot '../skills/hwp-skill/vendor/native-hwp-convert'
$arch=[string][Runtime.InteropServices.RuntimeInformation]::OSArchitecture
$platform=''
if([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and $arch -ceq 'X64'){$platform='windows-x64';$worker='contentrium-hwp-convert.exe'}
elseif([Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([Runtime.InteropServices.OSPlatform]::OSX) -and $arch -in @('X64','Arm64')){$platform=if($arch -ceq 'Arm64'){'macos-arm64'}else{'macos-x64'};$worker='contentrium-hwp-convert'}
$nativeAvailable=($platform -and (Test-Path -LiteralPath (Join-Path $vendor ($platform+'/'+$worker)) -PathType Leaf))
$shell=(Get-Process -Id $PID).Path
Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpPortable.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpHyperlinkAudit.psm1') -Force

Describe 'Multiple hyperlink conversion' {
    It 'preserves both links and rejects swapped destinations' -Skip:(-not $nativeAvailable) {
        $input=Join-Path $TestDrive 'two-links.hwp';$output=Join-Path $TestDrive 'two-links.hwpx'
        & $generator -Output $input
        $before=(Get-FileHash -LiteralPath $input).Hash
        $raw=(& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n"
        $LASTEXITCODE | Should Be 0
        ($raw|ConvertFrom-Json).status | Should Be 'PASS_WITH_WARNINGS'
        $raw | Should Not Match 'openai\.com|example\.io'
        $inspection=Get-HwpPortableInspection -LiteralPath $input
        Assert-HwpHyperlinkConversionForAudit -SourcePath $input -Source $inspection.Data -CandidatePath $output | Should Be 2
        $tampered=Join-Path $TestDrive 'swapped.hwpx';Copy-Item -LiteralPath $output -Destination $tampered
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip=[IO.Compression.ZipFile]::Open($tampered,[IO.Compression.ZipArchiveMode]::Update)
        try{
            $entry=$zip.GetEntry('Contents/section0.xml');$stream=$entry.Open()
            try{$reader=[IO.StreamReader]::new($stream);[xml]$xml=$reader.ReadToEnd()}finally{$stream.Dispose()}
            $paths=@($xml.SelectNodes('//*[local-name()="stringParam" and @name="Path"]'))
            $paths.Count | Should Be 2
            $paths[0].InnerText | Should Not Be $paths[1].InnerText
            $temp=$paths[0].InnerText;$paths[0].InnerText=$paths[1].InnerText;$paths[1].InnerText=$temp
            $entry.Delete();$entry=$zip.CreateEntry('Contents/section0.xml');$stream=$entry.Open()
            try{$writer=[IO.StreamWriter]::new($stream,[Text.UTF8Encoding]::new($false));$writer.Write($xml.OuterXml);$writer.Flush()}finally{$stream.Dispose()}
        }finally{$zip.Dispose()}
        {Assert-HwpHyperlinkConversionForAudit -SourcePath $input -Source $inspection.Data -CandidatePath $tampered} | Should Throw
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
    It 'blocks duplicate link IDs without producing output' -Skip:(-not $nativeAvailable) {
        $input=Join-Path $TestDrive 'duplicate.hwp';$output=Join-Path $TestDrive 'duplicate.hwpx'
        & $generator -Output $input -DuplicateId
        $before=(Get-FileHash -LiteralPath $input).Hash
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 2
        $result.status | Should Be 'BLOCKED'
        Test-Path -LiteralPath $output | Should Be $false
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
    It 'blocks mixed link text styles without producing output' -Skip:(-not $nativeAvailable) {
        $input=Join-Path $TestDrive 'mixed.hwp';$output=Join-Path $TestDrive 'mixed.hwpx'
        & $generator -Output $input -MixedStyle
        $before=(Get-FileHash -LiteralPath $input).Hash
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 2
        $result.status | Should Be 'BLOCKED'
        Test-Path -LiteralPath $output | Should Be $false
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
}
