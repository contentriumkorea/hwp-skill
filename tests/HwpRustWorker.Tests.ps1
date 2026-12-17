$cli=Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/Invoke-HwpSkill.ps1'
$source=Join-Path $PSScriptRoot 'fixtures/source/native-fixture.hwp'
$vendor=Join-Path $PSScriptRoot '../skills/hwp-skill/vendor/native-hwp-convert'
$arch=[string][Runtime.InteropServices.RuntimeInformation]::OSArchitecture
$platform=''
if([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and $arch -ceq 'X64'){$platform='windows-x64';$workerName='contentrium-hwp-convert.exe'}
elseif([Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([Runtime.InteropServices.OSPlatform]::OSX) -and $arch -in @('X64','Arm64')){
    $platform=if($arch -ceq 'Arm64'){'macos-arm64'}else{'macos-x64'};$workerName='contentrium-hwp-convert'
}
$binary=if($platform){Join-Path $vendor ($platform+'/'+$workerName)}else{''}
$nativeAvailable=$platform -ceq 'windows-x64' -or ($platform -and (Test-Path -LiteralPath $binary -PathType Leaf))
$workerManifest=Join-Path $vendor 'manifest.json'
$workerVersion=if(Test-Path -LiteralPath $workerManifest){[version](Get-Content -LiteralPath $workerManifest -Raw | ConvertFrom-Json).version}else{[version]'0.0.0'}
$cellStateSupported=$workerVersion -ge [version]'0.2.0'
$autoSpacingSupported=$workerVersion -ge [version]'0.3.0'
$headerFooterSupported=$workerVersion -ge [version]'0.4.0'
$shapeRepairSupported=$workerVersion -ge [version]'0.5.0'
$imageFixture=Join-Path $PSScriptRoot '../tmp/hwpforge-rust-engine-0.16.11/tests/fixtures/images/real_crop_vs_original_two_objects.hwp'
$imageFixtureDirectory=Split-Path -Parent $imageFixture
$underlineFixture=Join-Path $PSScriptRoot '../tmp/hwpforge-rust-engine-0.16.11/tests/fixtures/user_samples/sample-char-underline-variants.hwp'
$hyperlinkFixture=Join-Path $PSScriptRoot 'fixtures/source/native-hyperlink-fixture.hwp'
$pageNumberFixtures=Join-Path $PSScriptRoot '../tmp/hwpforge-rust-engine-0.16.11/tests/fixtures/user_samples'
$shell=(Get-Process -Id $PID).Path
Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpPortable.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpDocumentModel.psm1') -Force
. (Join-Path $PSScriptRoot 'fixtures/New-ConversionFixture.ps1')

function New-RustTestCleanHwp([string]$Path) {
    $inputReader=[Contentrium.HwpSkill.CompoundFileReader]::Open($source)
    try {
        $header=$inputReader.ReadStream('','FileHeader',1MB)
        $doc=$inputReader.ReadStream('','DocInfo',1MB)
        $body=$inputReader.ReadStream('BodyText','Section0',1MB)
        if(([BitConverter]::ToUInt32($header,36) -band 1) -ne 0){$doc=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($doc,1MB);$body=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($body,1MB)}
        $paragraphs=@(Get-HwpPortableRecords $body | Where-Object {$_.tagId -eq 0x42 -and $_.level -eq 0})
        $memory=[IO.MemoryStream]::new()
        try {$memory.Write($body,0,$paragraphs[4].offset);$memory.Write($body,$paragraphs[5].offset,$body.Length-$paragraphs[5].offset);$clean=$memory.ToArray()} finally {$memory.Dispose()}
        [Array]::Copy([BitConverter]::GetBytes([uint32]0),0,$header,36,4)
        Write-ConversionCompoundFile -Path $Path -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$clean}
    } finally {$inputReader.Dispose()}
}

function Write-RustFixtureRecord([IO.Stream]$Stream,[int]$Tag,[int]$Level,[byte[]]$Payload){
    $n=$Payload.Length;$word=[uint32]($Tag -bor ($Level -shl 10) -bor ([Math]::Min($n,4095) -shl 20));$bytes=[BitConverter]::GetBytes($word);$Stream.Write($bytes,0,4)
    if($n -ge 4095){$bytes=[BitConverter]::GetBytes([uint32]$n);$Stream.Write($bytes,0,4)}
    $Stream.Write($Payload,0,$n)
}
function New-RustHeaderFooterHwp([string]$Path){
    $clean=Join-Path $TestDrive ('header-clean-'+[guid]::NewGuid().ToString('N')+'.hwp');New-RustTestCleanHwp $clean
    $reader=[Contentrium.HwpSkill.CompoundFileReader]::Open($clean)
    try{$header=$reader.ReadStream('','FileHeader',1MB);$doc=$reader.ReadStream('','DocInfo',1MB);$body=$reader.ReadStream('BodyText','Section0',1MB)}finally{$reader.Dispose()}
    $out=[IO.MemoryStream]::new();$root=0;$inserted=$false
    try{
        foreach($r in (Get-HwpPortableRecords $body)){
            $payload=[byte[]]$r.payload.Clone()
            if($r.tagId -eq 0x42 -and $r.level -eq 0){$root++}
            if($root -eq 1 -and $r.tagId -eq 0x42 -and $r.level -eq 0){
                [Array]::Copy([BitConverter]::GetBytes([uint32]([BitConverter]::ToUInt32($payload,0)+8)),0,$payload,0,4)
                [Array]::Copy([BitConverter]::GetBytes([uint32]([BitConverter]::ToUInt32($payload,4) -bor 0x10000)),0,$payload,4,4)
            }
            if($root -eq 1 -and $r.tagId -eq 0x43 -and $r.level -eq 1){
                if([Text.Encoding]::ASCII.GetString($payload,2,4) -cne 'dces' -or [Text.Encoding]::ASCII.GetString($payload,18,4) -cne 'dloc'){throw 'Unexpected fixture controls'}
                $marker=[byte[]]::new(16);$marker[0]=16;$marker[14]=16;[Array]::Copy([Text.Encoding]::ASCII.GetBytes('daeh'),0,$marker,2,4)
                $m=[IO.MemoryStream]::new();try{$m.Write($payload,0,32);$m.Write($marker,0,16);$m.Write($payload,32,$payload.Length-32);$payload=$m.ToArray()}finally{$m.Dispose()}
            }
            Write-RustFixtureRecord $out $r.tagId $r.level $payload
            if($root -eq 1 -and $r.tagId -eq 0x47 -and $r.level -eq 1 -and $payload.Length -ge 4 -and [Text.Encoding]::ASCII.GetString($payload,0,4) -ceq 'dloc'){
                $control=[byte[]]::new(12);[Array]::Copy([Text.Encoding]::ASCII.GetBytes('daeh'),0,$control,0,4);$control[8]=3;Write-RustFixtureRecord $out 0x47 1 $control
                $list=[byte[]]::new(34);$list[0]=1;[Array]::Copy([BitConverter]::GetBytes([uint32]42520),0,$list,8,4);[Array]::Copy([BitConverter]::GetBytes([uint32]4252),0,$list,12,4);Write-RustFixtureRecord $out 0x48 2 $list
                $para=[byte[]]::new(24);[Array]::Copy([BitConverter]::GetBytes([uint32]2147483655),0,$para,0,4);$para[12]=1;Write-RustFixtureRecord $out 0x42 2 $para
                Write-RustFixtureRecord $out 0x43 3 ([Text.Encoding]::Unicode.GetBytes("Header`r"));Write-RustFixtureRecord $out 0x44 3 ([byte[]]::new(8));$inserted=$true
            }
        }
        if(-not $inserted){throw 'Missing fixture header anchor'}
        Write-ConversionCompoundFile -Path $Path -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$out.ToArray()}
    }finally{$out.Dispose()}
}

Describe 'Header footer conversion' {
    It 'preserves an audited header and geometry without changing the source' -Skip:(-not $nativeAvailable -or -not $headerFooterSupported) {
        $input=Join-Path $TestDrive 'header.hwp';$output=Join-Path $TestDrive 'header.hwpx';New-RustHeaderFooterHwp $input
        $before=(Get-FileHash -LiteralPath $input).Hash
        $raw=(& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n"
        if($LASTEXITCODE -ne 0){throw ('Header conversion failed: '+$raw)}
        ($raw|ConvertFrom-Json).status | Should Be 'PASS_WITH_WARNINGS'
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip=[IO.Compression.ZipFile]::OpenRead($output)
        try{$stream=$zip.GetEntry('Contents/section0.xml').Open();try{$rd=[IO.StreamReader]::new($stream);[xml]$xml=$rd.ReadToEnd()}finally{$stream.Dispose()}}finally{$zip.Dispose()}
        $header=$xml.SelectSingleNode('//*[local-name()="header"]');$header.GetAttribute('applyPageType') | Should Be 'BOTH'
        $list=$header.SelectSingleNode('./*[local-name()="subList"]');$list.GetAttribute('textWidth') | Should Be '42520';$list.GetAttribute('textHeight') | Should Be '4252'
        $outputBefore=(Get-FileHash -LiteralPath $output).Hash
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpInspect.psm1') -Force
        $inspection=Get-HwpInspection -LiteralPath $output
        $paragraph=@($inspection.Paragraphs|Select-Object -Skip 2|Where-Object {$_.text.Length -gt 0 -and @($_.charShapeRuns).Count -eq 1 -and $null -ne $_.charShapeRuns[0].address}|Select-Object -First 1)
        $paragraph.Count | Should Be 1
        $run=$paragraph[0].charShapeRuns[0];$replacement=[string]$run.text+' [edit check]'
        $plan=@{version='2.0';operations=@(@{type='replace-run-text';address=$run.address;expectedText=$run.text;text=$replacement})}
        $planPath=Join-Path $TestDrive 'header-edit.json';[IO.File]::WriteAllText($planPath,($plan|ConvertTo-Json -Depth 50),[Text.UTF8Encoding]::new($false))
        $edited=Join-Path $TestDrive 'header-edited.hwpx';$editRaw=(& $shell -NoProfile -NonInteractive -File $cli edit-hwpx -LiteralPath $output -PlanPath $planPath -OutputPath $edited) -join "`n"
        if($LASTEXITCODE -ne 0){throw ('Converted document edit failed: '+$editRaw)}
        $editInspection=Get-HwpInspection -LiteralPath $edited
        @($editInspection.Paragraphs|Where-Object {[string]::Equals([string]$_.text,$replacement,[StringComparison]::Ordinal)}).Count | Should Be 1
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpHeaderFooterAudit.psm1') -Force
        $sourceInspection=(Get-HwpPortableInspection -LiteralPath $input).Data
        Assert-HwpHeaderFooterConversionForAudit -SourcePath $input -Source $sourceInspection -CandidatePath $edited | Should Be 1
        (Get-FileHash -LiteralPath $output).Hash | Should Be $outputBefore
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
}

Describe 'Paragraph word-wrap conversion' {
    It 'preserves Latin wrapping mode <Code> as <Name>' -TestCases @(@{Code=1;Name='HYPHENATION'},@{Code=2;Name='BREAK_WORD'},@{Code=3;Name='UNSUPPORTED'}) -Skip:(-not $nativeAvailable) {
        param($Code,$Name)
        $clean=Join-Path $TestDrive ('wrap-clean-'+$Code+'.hwp');New-RustTestCleanHwp $clean
        $reader=[Contentrium.HwpSkill.CompoundFileReader]::Open($clean)
        try{$header=$reader.ReadStream('','FileHeader',1MB);$doc=$reader.ReadStream('','DocInfo',1MB);$body=$reader.ReadStream('BodyText','Section0',1MB)}finally{$reader.Dispose()}
        $shapes=@(Get-HwpPortableRecords $doc|Where-Object tagId -eq 0x19)
        if($shapes.Count -eq 0){throw 'Missing HWP paragraph style'}
        foreach($shape in $shapes){
            $offset=[int]$shape.offset+4;if((([BitConverter]::ToUInt32($doc,[int]$shape.offset) -shr 20) -band 0xfff) -eq 0xfff){$offset+=4}
            $flags=[BitConverter]::ToUInt32($doc,$offset);$flags=($flags -band [uint32]4294967199) -bor ([uint32]$Code -shl 5)
            [Array]::Copy([BitConverter]::GetBytes([uint32]$flags),0,$doc,$offset,4)
        }
        $input=Join-Path $TestDrive ('wrap-'+$Code+'.hwp');$output=Join-Path $TestDrive ('wrap-'+$Code+'.hwpx')
        Write-ConversionCompoundFile -Path $input -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$body}
        $before=(Get-FileHash -LiteralPath $input).Hash
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n")|ConvertFrom-Json
        if($Code -eq 3){$result.status | Should Be 'BLOCKED';Test-Path -LiteralPath $output | Should Be $false}
        else{
            if($LASTEXITCODE -ne 0){throw ('Word-wrap conversion failed: '+($result|ConvertTo-Json -Depth 8 -Compress))}
            $result.status | Should Be 'PASS_WITH_WARNINGS'
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $zip=[IO.Compression.ZipFile]::OpenRead($output)
            try{$stream=$zip.GetEntry('Contents/header.xml').Open();try{$rd=[IO.StreamReader]::new($stream);[xml]$xml=$rd.ReadToEnd()}finally{$stream.Dispose()}}finally{$zip.Dispose()}
            $modes=@($xml.SelectNodes('//*[local-name()="breakSetting"]')|ForEach-Object {$_.GetAttribute('breakLatinWord')}|Select-Object -Unique)
            $modes.Count | Should Be 1
            $modes[0] | Should Be $Name
        }
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
}
Describe 'Paragraph automatic spacing conversion' {
    It 'preserves both automatic spacing flags through the full skill <Flags>' -TestCases @(@{Flags=0},@{Flags=16},@{Flags=32},@{Flags=48}) -Skip:(-not $nativeAvailable -or -not $autoSpacingSupported) {
        param($Flags)
        $clean=Join-Path $TestDrive ('autospacing-clean-'+$Flags+'.hwp'); New-RustTestCleanHwp $clean
        $reader=[Contentrium.HwpSkill.CompoundFileReader]::Open($clean)
        try{$header=$reader.ReadStream('','FileHeader',1MB);$doc=$reader.ReadStream('','DocInfo',1MB);$body=$reader.ReadStream('BodyText','Section0',1MB)}finally{$reader.Dispose()}
        $shapes=@(Get-HwpPortableRecords $doc|Where-Object tagId -eq 0x19)
        if($shapes.Count -eq 0){throw 'Missing HWP paragraph styles'}
        foreach($shape in $shapes){
            if($shape.size -lt 46){throw 'Fixture paragraph style is too short'}
            $offset=[int]$shape.offset+4;if((([BitConverter]::ToUInt32($doc,[int]$shape.offset) -shr 20) -band 0xfff) -eq 0xfff){$offset+=4}
            $old=[BitConverter]::ToUInt32($doc,$offset+42);$new=($old -band [uint32]4294967247) -bor [uint32]$Flags
            [Array]::Copy([BitConverter]::GetBytes([uint32]$new),0,$doc,$offset+42,4)
        }
        $input=Join-Path $TestDrive ('autospacing-'+$Flags+'.hwp');$output=Join-Path $TestDrive ('autospacing-'+$Flags+'.hwpx')
        Write-ConversionCompoundFile -Path $input -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$body}
        $before=(Get-FileHash -LiteralPath $input).Hash
        $raw=(& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n"
        if($LASTEXITCODE -ne 0){throw ('Automatic spacing conversion failed: '+$raw)}
        ($raw|ConvertFrom-Json).status | Should Be 'PASS_WITH_WARNINGS'
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip=[IO.Compression.ZipFile]::OpenRead($output)
        try{$stream=$zip.GetEntry('Contents/header.xml').Open();try{$rd=[IO.StreamReader]::new($stream);[xml]$xml=$rd.ReadToEnd()}finally{$stream.Dispose()}}finally{$zip.Dispose()}
        $nodes=@($xml.SelectNodes('//*[local-name()="paraPr"]/*[local-name()="autoSpacing"]'))
        $nodes.Count | Should Be $shapes.Count
        foreach($node in $nodes){$node.GetAttribute('eAsianEng') | Should Be ([string][int](($Flags -band 16) -ne 0));$node.GetAttribute('eAsianNum') | Should Be ([string][int](($Flags -band 32) -ne 0))}
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
}
Describe 'Section presentation conversion' {
    It 'preserves and independently audits verified section presentation <Variant>' -TestCases @(@{Variant='a'},@{Variant='b'}) -Skip:(-not $nativeAvailable) {
        param($Variant)
        $clean=Join-Path $TestDrive ('presentation-clean-'+$Variant+'.hwp');New-RustTestCleanHwp $clean
        $reader=[Contentrium.HwpSkill.CompoundFileReader]::Open($clean)
        try{$header=$reader.ReadStream('','FileHeader',1MB);$doc=$reader.ReadStream('','DocInfo',1MB);$body=$reader.ReadStream('BodyText','Section0',1MB)}finally{$reader.Dispose()}
        $section=@(Get-HwpPortableRecords $body|Where-Object {$_.tagId -eq 0x47 -and $_.payload.Length -ge 4 -and [Text.Encoding]::ASCII.GetString($_.payload,0,4) -ceq 'dces'})
        if($section.Count -ne 1){throw 'Missing section definition fixture'}
        $r=$section[0];$offset=[int]$r.offset;$word=[BitConverter]::ToUInt32($body,$offset);$start=$offset+4;if((($word -shr 20) -band 0xfff) -eq 0xfff){$start+=4};$end=$start+$r.payload.Length
        $payload=[IO.File]::ReadAllBytes((Join-Path $PSScriptRoot ('fixtures/source/section-presentation-'+$Variant+'.bin')))
        $recordWord=[uint32](0x57 -bor (([int]$r.level+1) -shl 10) -bor ($payload.Length -shl 20))
        $memory=[IO.MemoryStream]::new()
        try{$memory.Write($body,0,$end);$w=[BitConverter]::GetBytes($recordWord);$memory.Write($w,0,4);$memory.Write($payload,0,$payload.Length);$memory.Write($body,$end,$body.Length-$end);$newBody=$memory.ToArray()}finally{$memory.Dispose()}
        $input=Join-Path $TestDrive ('presentation-'+$Variant+'.hwp');$output=Join-Path $TestDrive ('presentation-'+$Variant+'.hwpx')
        Write-ConversionCompoundFile -Path $input -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$newBody}
        $before=(Get-FileHash -LiteralPath $input).Hash
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n")|ConvertFrom-Json
        if($LASTEXITCODE -ne 0){throw ('Presentation conversion failed: '+($result|ConvertTo-Json -Depth 8 -Compress))}
        $LASTEXITCODE | Should Be 0
        $result.status | Should Be 'PASS_WITH_WARNINGS'
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpSectionPresentationAudit.psm1') -Force
        $inspection=Get-HwpPortableInspection -LiteralPath $input
        $audit=Assert-HwpSectionPresentationConversionForAudit -SourcePath $input -Source $inspection.Data -CandidatePath $output
        $audit.Section0 | Should Be $true
        $tampered=Join-Path $TestDrive ('presentation-tampered-'+$Variant+'.hwpx');Copy-Item -LiteralPath $output -Destination $tampered
        Add-Type -AssemblyName System.IO.Compression
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip=[IO.Compression.ZipFile]::Open($tampered,[IO.Compression.ZipArchiveMode]::Update)
        try{$entry=$zip.GetEntry('Contents/section0.xml');$s=$entry.Open();try{$rd=[IO.StreamReader]::new($s);$xml=$rd.ReadToEnd()}finally{$s.Dispose()};$entry.Delete();$entry=$zip.CreateEntry('Contents/section0.xml');$s=$entry.Open();try{$wr=[IO.StreamWriter]::new($s,[Text.UTF8Encoding]::new($false));try{$wr.Write($xml.Replace('#0000FF','#FF0000'))}finally{$wr.Dispose()}}finally{$s.Dispose()}}finally{$zip.Dispose()}
        {Assert-HwpSectionPresentationConversionForAudit -SourcePath $input -Source $inspection.Data -CandidatePath $tampered} | Should Throw
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
}
Describe 'Offline Rust HWP converter' {
    It 'preserves <Shape> strikeout and refuses altered color' -TestCases @(
        @{Code=0;Shape='SOLID'}, @{Code=1;Shape='DOT'}, @{Code=2;Shape='DASH'}, @{Code=10;Shape='SLIM_THICK_SLIM'}
    ) -Skip:(-not $nativeAvailable) {
        param($Code,$Shape)
        $clean=Join-Path $TestDrive ("strike-clean-$Code.hwp");New-RustTestCleanHwp $clean
        $reader=[Contentrium.HwpSkill.CompoundFileReader]::Open($clean)
        try{$header=$reader.ReadStream('','FileHeader',1MB);$doc=$reader.ReadStream('','DocInfo',1MB);$body=$reader.ReadStream('BodyText','Section0',1MB)}finally{$reader.Dispose()}
        foreach($record in @(Get-HwpPortableRecords $doc|Where-Object tagId -eq 0x15)){
            if($record.payload.Length -lt 74){throw 'Test fixture requires a strikeout color'}
            $offset=[int]$record.offset+4;if((([BitConverter]::ToUInt32($doc,[int]$record.offset) -shr 20) -band 0xfff) -eq 0xfff){$offset+=4}
            $flags=[BitConverter]::ToUInt32($doc,$offset+46)
            $flags=($flags -band ([uint32]::MaxValue -bxor [uint32]0x3C1C00FC)) -bor [uint32](8 -bor (1 -shl 18) -bor ($Code -shl 26))
            [Array]::Copy([BitConverter]::GetBytes([uint32]$flags),0,$doc,$offset+46,4)
            [Array]::Copy([byte[]]@(0,255,0,0),0,$doc,$offset+70,4)
        }
        $input=Join-Path $TestDrive ("strike-$Code.hwp");$output=Join-Path $TestDrive ("strike-$Code.hwpx")
        Write-ConversionCompoundFile -Path $input -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$body}
        $before=(Get-FileHash -LiteralPath $input).Hash
        $raw=(& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n"
        $result=$raw|ConvertFrom-Json
        if($Code -eq 10 -and !$shapeRepairSupported){$LASTEXITCODE | Should Be 2;$result.status | Should Be 'BLOCKED';Test-Path -LiteralPath $output | Should Be $false;(Get-FileHash -LiteralPath $input).Hash | Should Be $before;return}
        $LASTEXITCODE | Should Be 0;$result.status | Should Be 'PASS_WITH_WARNINGS'
        $tampered=Join-Path $TestDrive ("strike-tampered-$Code.hwpx");Copy-Item -LiteralPath $output -Destination $tampered
        Add-Type -AssemblyName System.IO.Compression
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip=[IO.Compression.ZipFile]::Open($tampered,[IO.Compression.ZipArchiveMode]::Update)
        try{$entry=$zip.GetEntry('Contents/header.xml');$stream=$entry.Open();try{$rd=[IO.StreamReader]::new($stream);[xml]$xml=$rd.ReadToEnd()}finally{$stream.Dispose()}
            $nodes=@($xml.SelectNodes('//*[local-name()="strikeout" and @shape!="NONE"]'));$nodes.Count | Should BeGreaterThan 0
            foreach($node in $nodes){$node.GetAttribute('shape') | Should Be $Shape;$node.GetAttribute('color') | Should Be '#00FF00';$node.SetAttribute('color','#FF0000')}
            $entry.Delete();$entry=$zip.CreateEntry('Contents/header.xml');$stream=$entry.Open();try{$writer=[IO.StreamWriter]::new($stream,[Text.UTF8Encoding]::new($false));try{$writer.Write($xml.OuterXml)}finally{$writer.Dispose()}}finally{$stream.Dispose()}
        }finally{$zip.Dispose()}
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpInputConvert.psm1') -Force
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpInspect.psm1') -Force
        $sourceInspection=Get-HwpPortableInspection -LiteralPath $input;$changed=Get-HwpInspection -LiteralPath $tampered
        $caught=$false;$reason=''
        try{Assert-HwpInputConversionContent -Source $sourceInspection.Data -Actual $changed}catch{$caught=$true;$reason=$_.Exception.Message}
        $caught | Should Be $true
        $reason | Should Match 'font properties differ'
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
    It 'retains a native centered line through the full conversion path' -Skip:(-not $nativeAvailable) {
        $clean=Join-Path $TestDrive 'center-line-clean.hwp';New-RustTestCleanHwp $clean
        $reader=[Contentrium.HwpSkill.CompoundFileReader]::Open($clean)
        try{$header=$reader.ReadStream('','FileHeader',1MB);$doc=$reader.ReadStream('','DocInfo',1MB);$body=$reader.ReadStream('BodyText','Section0',1MB)}finally{$reader.Dispose()}
        $shapes=@(Get-HwpPortableRecords $doc|Where-Object tagId -eq 0x15)
        if($shapes.Count -eq 0){throw 'Missing character styles'}
        foreach($shape in $shapes){
            $offset=[int]$shape.offset+4;if((([BitConverter]::ToUInt32($doc,[int]$shape.offset) -shr 20) -band 0xfff) -eq 0xfff){$offset+=4}
            $flags=[BitConverter]::ToUInt32($doc,$offset+46);$flags=($flags -band [uint32]4294967283) -bor 8
            [Array]::Copy([BitConverter]::GetBytes([uint32]$flags),0,$doc,$offset+46,4)
            [Array]::Copy([BitConverter]::GetBytes([uint32]0),0,$doc,$offset+56,4)
        }
        $input=Join-Path $TestDrive 'center-line.hwp';$output=Join-Path $TestDrive 'center-line.hwpx'
        Write-ConversionCompoundFile -Path $input -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$body}
        $before=(Get-FileHash -LiteralPath $input).Hash
        $raw=(& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n"
        $LASTEXITCODE | Should Be 0
        ($raw|ConvertFrom-Json).status | Should Be 'PASS_WITH_WARNINGS'
        $zip=[IO.Compression.ZipFile]::OpenRead($output)
        try{$stream=$zip.GetEntry('Contents/header.xml').Open();try{$rd=[IO.StreamReader]::new($stream);[xml]$xml=$rd.ReadToEnd()}finally{$stream.Dispose()}}finally{$zip.Dispose()}
        @($xml.SelectNodes('//*[local-name()="underline" and @type="CENTER"]')).Count | Should BeGreaterThan 0
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
    It 'preserves native border code <Code> as <Name>' -TestCases @(
        @{Code=3;Name='DASH'}, @{Code=4;Name='DASH_DOT'}, @{Code=8;Name='DOUBLE_SLIM'},
        @{Code=13;Name='DOUBLEWAVE'}, @{Code=14;Name='THICK3D'}, @{Code=15;Name='THICKREV3D'},
        @{Code=16;Name='3D'}, @{Code=17;Name='REV3D'}
    ) -Skip:(-not $nativeAvailable) {
        param($Code,$Name)
        $clean=Join-Path $TestDrive ('border-clean-'+$Code+'.hwp');New-RustTestCleanHwp $clean
        $reader=[Contentrium.HwpSkill.CompoundFileReader]::Open($clean)
        try{$header=$reader.ReadStream('','FileHeader',1MB);$doc=$reader.ReadStream('','DocInfo',1MB);$body=$reader.ReadStream('BodyText','Section0',1MB)}finally{$reader.Dispose()}
        $borders=@(Get-HwpPortableRecords $doc|Where-Object tagId -eq 0x14)
        if($borders.Count -lt 3 -or $borders[2].payload.Length -lt 8){throw 'Missing test border resource'}
        $offset=[int]$borders[2].offset+4;if((([BitConverter]::ToUInt32($doc,[int]$borders[2].offset) -shr 20) -band 0xfff) -eq 0xfff){$offset+=4}
        $doc[$offset+2]=[byte]$Code
        $input=Join-Path $TestDrive ('border-'+$Code+'.hwp');$output=Join-Path $TestDrive ('border-'+$Code+'.hwpx')
        Write-ConversionCompoundFile -Path $input -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$body}
        $before=(Get-FileHash -LiteralPath $input).Hash
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 0
        $result.status | Should Be 'PASS_WITH_WARNINGS'
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpInspect.psm1') -Force
        $actual=Get-HwpInspection -LiteralPath $output
        @($actual.Resources.borderFills | Where-Object {$_.borders.Left.type -ceq $Name}).Count | Should BeGreaterThan 0
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
    It 'preserves a supported floating table offset and z order' -Skip:(-not $nativeAvailable) {
        $clean=Join-Path $TestDrive 'position-clean.hwp';New-RustTestCleanHwp $clean
        $reader=[Contentrium.HwpSkill.CompoundFileReader]::Open($clean)
        try{$header=$reader.ReadStream('','FileHeader',1MB);$doc=$reader.ReadStream('','DocInfo',1MB);$body=$reader.ReadStream('BodyText','Section0',1MB)}finally{$reader.Dispose()}
        $tables=@(Get-HwpPortableRecords $body|Where-Object {$_.tagId -eq 0x47 -and $_.payload.Length -ge 40 -and [Text.Encoding]::ASCII.GetString($_.payload,0,4) -ceq ' lbt'})
        $tables.Count | Should Be 1
        $offset=[int]$tables[0].offset+4;if((([BitConverter]::ToUInt32($body,[int]$tables[0].offset) -shr 20) -band 0xfff) -eq 0xfff){$offset+=4}
        foreach($pair in @(@(4,[uint32]0x082A2314),@(8,[int32]1451),@(12,[int32]0),@(24,[int32]2))){[Array]::Copy([BitConverter]::GetBytes($pair[1]),0,$body,$offset+$pair[0],4)}
        $input=Join-Path $TestDrive 'position.hwp';$output=Join-Path $TestDrive 'position.hwpx'
        Write-ConversionCompoundFile -Path $input -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$body}
        $before=(Get-FileHash -LiteralPath $input).Hash
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 0
        $result.status | Should Be 'PASS_WITH_WARNINGS'
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip=[IO.Compression.ZipFile]::OpenRead($output)
        try{$stream=$zip.GetEntry('Contents/section0.xml').Open();try{$rd=[IO.StreamReader]::new($stream);[xml]$xml=$rd.ReadToEnd()}finally{$stream.Dispose()}}finally{$zip.Dispose()}
        $table=$xml.SelectSingleNode('//*[local-name()="tbl"]');$pos=$table.SelectSingleNode('./*[local-name()="pos"]')
        $table.GetAttribute('zOrder') | Should Be '2'
        $pos.GetAttribute('vertOffset') | Should Be '1451'
        $pos.GetAttribute('horzRelTo') | Should Be 'PARA'
        $pos.GetAttribute('affectLSpacing') | Should Be '1'
        $pos.GetAttribute('treatAsChar') | Should Be '0'
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
    It 'preserves table outer margins through the skill conversion' -Skip:(-not $nativeAvailable) {
        $clean=Join-Path $TestDrive 'outer-margin-clean.hwp';New-RustTestCleanHwp $clean
        $reader=[Contentrium.HwpSkill.CompoundFileReader]::Open($clean)
        try{$header=$reader.ReadStream('','FileHeader',1MB);$doc=$reader.ReadStream('','DocInfo',1MB);$body=$reader.ReadStream('BodyText','Section0',1MB)}finally{$reader.Dispose()}
        $tables=@(Get-HwpPortableRecords $body|Where-Object {$_.tagId -eq 0x47 -and $_.payload.Length -ge 36 -and [Text.Encoding]::ASCII.GetString($_.payload,0,4) -ceq ' lbt'})
        $tables.Count | Should Be 1
        $offset=[int]$tables[0].offset+4
        if((([BitConverter]::ToUInt32($body,[int]$tables[0].offset) -shr 20) -band 0xfff) -eq 0xfff){$offset+=4}
        $values=@(120,130,140,150)
        for($i=0;$i -lt 4;$i++){[Array]::Copy([BitConverter]::GetBytes([uint16]$values[$i]),0,$body,$offset+28+2*$i,2)}
        $input=Join-Path $TestDrive 'outer-margin.hwp';$output=Join-Path $TestDrive 'outer-margin.hwpx'
        Write-ConversionCompoundFile -Path $input -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$body}
        $before=(Get-FileHash -LiteralPath $input).Hash
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 0
        $result.status | Should Be 'PASS_WITH_WARNINGS'
        ($result.warnings -join ' ') | Should Match '한컴 조판'
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip=[IO.Compression.ZipFile]::OpenRead($output)
        try{$stream=$zip.GetEntry('Contents/section0.xml').Open();try{$rd=[IO.StreamReader]::new($stream);[xml]$xml=$rd.ReadToEnd()}finally{$stream.Dispose()}}finally{$zip.Dispose()}
        $margin=$xml.SelectSingleNode('//*[local-name()="tbl"]/*[local-name()="outMargin"]')
        $margin.GetAttribute('left') | Should Be '120'
        $margin.GetAttribute('right') | Should Be '130'
        $margin.GetAttribute('top') | Should Be '140'
        $margin.GetAttribute('bottom') | Should Be '150'
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
    It 'reports an unverified table cell flag without producing output' -Skip:(-not $nativeAvailable) {
        $clean=Join-Path $TestDrive 'cell-diagnostic-clean.hwp';New-RustTestCleanHwp $clean
        $reader=[Contentrium.HwpSkill.CompoundFileReader]::Open($clean)
        try{$header=$reader.ReadStream('','FileHeader',1MB);$doc=$reader.ReadStream('','DocInfo',1MB);$body=$reader.ReadStream('BodyText','Section0',1MB)}finally{$reader.Dispose()}
        $sawTable=$false;$cell=$null
        foreach($record in @(Get-HwpPortableRecords $body)){
            if($record.tagId -eq 0x4D){$sawTable=$true}
            elseif($sawTable -and $record.tagId -eq 0x48){$cell=$record;break}
        }
        if($null -eq $cell -or $cell.payload.Length -lt 34){throw 'Missing test cell'}
        $offset=[int]$cell.offset+4
        if((([BitConverter]::ToUInt32($body,[int]$cell.offset) -shr 20) -band 0xfff) -eq 0xfff){$offset+=4}
        $body[$offset+7]=$body[$offset+7] -bor 2
        $input=Join-Path $TestDrive 'cell-diagnostic.hwp';$output=Join-Path $TestDrive 'cell-diagnostic.hwpx'
        Write-ConversionCompoundFile -Path $input -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$body}
        $before=(Get-FileHash -LiteralPath $input).Hash
        $raw=(& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n"
        $LASTEXITCODE | Should Be 2
        ($raw|ConvertFrom-Json).status | Should Be 'BLOCKED'
        $raw | Should Match 'UNVERIFIED_CELL_FLAGS'
        Test-Path -LiteralPath $output | Should Be $false
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
    It 'audits and discloses HWP-only cell state while preserving the original' -Skip:((-not $nativeAvailable) -or (-not $cellStateSupported)) {
        foreach($flags in @(1,4,5)){
            $clean=Join-Path $TestDrive ("state-clean-$flags.hwp");New-RustTestCleanHwp $clean
            $reader=[Contentrium.HwpSkill.CompoundFileReader]::Open($clean)
            try{$header=$reader.ReadStream('','FileHeader',1MB);$doc=$reader.ReadStream('','DocInfo',1MB);$body=$reader.ReadStream('BodyText','Section0',1MB)}finally{$reader.Dispose()}
            $tableSeen=$false;$cell=$null
            foreach($record in @(Get-HwpPortableRecords $body)){
                if($record.tagId -eq 0x4D){$tableSeen=$true}
                elseif($tableSeen -and $record.tagId -eq 0x48){$cell=$record;break}
            }
            if($null -eq $cell -or $cell.payload.Length -lt 34){throw 'Missing test cell'}
            $offset=[int]$cell.offset+4
            if((([BitConverter]::ToUInt32($body,[int]$cell.offset) -shr 20) -band 0xfff) -eq 0xfff){$offset+=4}
            $body[$offset+7]=$body[$offset+7] -bor $flags
            $input=Join-Path $TestDrive ("state-$flags.hwp");$output=Join-Path $TestDrive ("state-$flags.hwpx")
            Write-ConversionCompoundFile -Path $input -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$body}
            $before=(Get-FileHash -LiteralPath $input).Hash
            $raw=(& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n"
            $LASTEXITCODE | Should Be 0
            $result=$raw|ConvertFrom-Json
            $result.status | Should Be 'PASS_WITH_WARNINGS'
            ($result.warnings -join ' ') | Should Match '작업 상태값'
            Test-Path -LiteralPath $output | Should Be $true
            (Get-FileHash -LiteralPath $input).Hash | Should Be $before
        }
    }
    It 'converts a supported hyperlink only after independent source-to-output auditing' -Skip:(-not $nativeAvailable) {
        $before=(Get-FileHash -LiteralPath $hyperlinkFixture).Hash
        $output=Join-Path $TestDrive 'audited-hyperlink.hwpx'
        $raw=(& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $hyperlinkFixture -OutputPath $output) -join "`n"
        $LASTEXITCODE | Should Be 0
        $result=$raw|ConvertFrom-Json
        $result.status | Should Be 'PASS_WITH_WARNINGS'
        $raw | Should Not Match 'openai\.com'
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpHyperlinkAudit.psm1') -Force
        $inspection=Get-HwpPortableInspection -LiteralPath $hyperlinkFixture
        Assert-HwpHyperlinkConversionForAudit -SourcePath $hyperlinkFixture -Source $inspection.Data -CandidatePath $output | Should Be 1
        $tampered=Join-Path $TestDrive 'tampered-hyperlink.hwpx';Copy-Item -LiteralPath $output -Destination $tampered
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip=[IO.Compression.ZipFile]::Open($tampered,[IO.Compression.ZipArchiveMode]::Update)
        try{
            $entry=$zip.GetEntry('Contents/section0.xml');$stream=$entry.Open()
            try{$reader=[IO.StreamReader]::new($stream);[xml]$xml=$reader.ReadToEnd()}finally{$stream.Dispose()}
            $xml.SelectSingleNode('//*[@name="DocOpenType"]').InnerText='HWPHYPERLINK_JUMP_NEWTAB'
            $entry.Delete();$entry=$zip.CreateEntry('Contents/section0.xml');$stream=$entry.Open()
            try{$writer=[IO.StreamWriter]::new($stream,[Text.UTF8Encoding]::new($false));$writer.Write($xml.OuterXml);$writer.Flush()}finally{$stream.Dispose()}
        }finally{$zip.Dispose()}
        {Assert-HwpHyperlinkConversionForAudit -SourcePath $hyperlinkFixture -Source $inspection.Data -CandidatePath $tampered} | Should Throw
        (Get-FileHash -LiteralPath $hyperlinkFixture).Hash | Should Be $before
    }
    It 'blocks an unverified hyperlink flag without producing a document' -Skip:(-not $nativeAvailable) {
        $reader=[Contentrium.HwpSkill.CompoundFileReader]::Open($hyperlinkFixture)
        try{
            $header=$reader.ReadStream('','FileHeader',1MB);$doc=$reader.ReadStream('','DocInfo',1MB);$body=$reader.ReadStream('BodyText','Section0',1MB)
            if(([BitConverter]::ToUInt32($header,36) -band 1) -ne 0){$doc=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($doc,10MB);$body=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($body,10MB)}
        }finally{$reader.Dispose()}
        $links=@(Get-HwpPortableRecords $body|Where-Object {$_.tagId -eq 0x47 -and $_.payload.Length -ge 9 -and [Text.Encoding]::ASCII.GetString($_.payload,0,4) -ceq 'klh%'})
        $links.Count | Should Be 1
        $offset=[int]$links[0].offset+4
        if((([BitConverter]::ToUInt32($body,[int]$links[0].offset) -shr 20) -band 0xfff) -eq 0xfff){$offset+=4}
        $body[$offset+8]=1
        [Array]::Copy([BitConverter]::GetBytes([uint32]0),0,$header,36,4)
        $input=Join-Path $TestDrive 'unknown-hyperlink.hwp';$output=Join-Path $TestDrive 'unknown-hyperlink.hwpx'
        Write-ConversionCompoundFile -Path $input -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$body}
        $before=(Get-FileHash -LiteralPath $input).Hash
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 2
        $result.status | Should Be 'BLOCKED'
        ($result.errors -join ' ') | Should Match 'HYPERLINK_UNSUPPORTED'
        Test-Path -LiteralPath $output | Should Be $false
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
    It 'converts a verified page number in <Name> after independent auditing' -TestCases @(
        @{Name='sample-field-page-number-basic';Subdir='';Position='BOTTOM_CENTER';Format='DIGIT'},
        @{Name='sample-pagenu-roman';Subdir='pages';Position='INSIDE_TOP';Format='ROMAN_CAPITAL'}
    ) -Skip:((-not $nativeAvailable) -or -not (Test-Path -LiteralPath (Join-Path $pageNumberFixtures 'sample-field-page-number-basic.hwp')) -or -not (Test-Path -LiteralPath (Join-Path $pageNumberFixtures 'pages/sample-pagenu-roman.hwp'))) {
        param($Name,$Subdir,$Position,$Format)
        $sourceDir=if($Subdir){Join-Path $pageNumberFixtures $Subdir}else{$pageNumberFixtures}
        $input=Join-Path $sourceDir ($Name+'.hwp');$output=Join-Path $TestDrive ($Name+'.hwpx')
        $before=(Get-FileHash -LiteralPath $input).Hash
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 0
        $result.status | Should Be 'PASS_WITH_WARNINGS'
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpPageNumberAudit.psm1') -Force
        $inspection=Get-HwpPortableInspection -LiteralPath $input
        Assert-HwpPageNumberConversionForAudit -SourcePath $input -Source $inspection.Data -CandidatePath $output | Should Be 1
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip=[IO.Compression.ZipFile]::OpenRead($output)
        try{
            $stream=$zip.GetEntry('Contents/section0.xml').Open()
            try{$reader=[IO.StreamReader]::new($stream);[xml]$xml=$reader.ReadToEnd()}finally{$stream.Dispose()}
            $page=$xml.SelectSingleNode('//*[local-name()="pageNum"]')
            $page.GetAttribute('pos') | Should Be $Position
            $page.GetAttribute('formatType') | Should Be $Format
            $page.GetAttribute('sideChar') | Should Be '-'
        }finally{$zip.Dispose()}
        $tampered=Join-Path $TestDrive ($Name+'-tampered.hwpx');Copy-Item -LiteralPath $output -Destination $tampered
        $zip=[IO.Compression.ZipFile]::Open($tampered,[IO.Compression.ZipArchiveMode]::Update)
        try{
            $entry=$zip.GetEntry('Contents/section0.xml');$stream=$entry.Open()
            try{$reader=[IO.StreamReader]::new($stream);[xml]$xml=$reader.ReadToEnd()}finally{$stream.Dispose()}
            $xml.SelectSingleNode('//*[local-name()="pageNum"]').SetAttribute('sideChar','+')
            $entry.Delete();$entry=$zip.CreateEntry('Contents/section0.xml');$stream=$entry.Open()
            try{$writer=[IO.StreamWriter]::new($stream,[Text.UTF8Encoding]::new($false));$writer.Write($xml.OuterXml);$writer.Flush()}finally{$stream.Dispose()}
        }finally{$zip.Dispose()}
        {Assert-HwpPageNumberConversionForAudit -SourcePath $input -Source $inspection.Data -CandidatePath $tampered} | Should Throw
        $private=Join-Path $TestDrive ($Name+'-direct');$null=New-Item -ItemType Directory -Path $private
        $workerInput=Join-Path $private 'source.hwp';$workerOutput=Join-Path $private 'output.hwpx';$workerReport=Join-Path $private 'report.json'
        Copy-Item -LiteralPath $input -Destination $workerInput
        Push-Location $private
        try{$null=& $binary --input $workerInput --output $workerOutput --report $workerReport;$code=$LASTEXITCODE}finally{Pop-Location}
        $code | Should Be 2
        (Get-Content -LiteralPath $workerReport -Raw|ConvertFrom-Json).status | Should Be 'BLOCKED'
        Test-Path -LiteralPath $workerOutput | Should Be $false
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
    It 'converts native underline <Shape> without changing the source' -TestCases @(
        @{Code=1;Shape='DOT'}, @{Code=2;Shape='DASH'},
        @{Code=7;Shape='DOUBLE_SLIM'}, @{Code=8;Shape='SLIM_THICK'},
        @{Code=9;Shape='THICK_SLIM'}, @{Code=10;Shape='SLIM_THICK_SLIM'}
    ) -Skip:(-not $nativeAvailable) {
        param($Code,$Shape)
        $baseline=Join-Path $TestDrive ("underline-base-$Code.hwp")
        New-RustTestCleanHwp $baseline
        $reader=[Contentrium.HwpSkill.CompoundFileReader]::Open($baseline)
        try{$header=$reader.ReadStream('','FileHeader',1MB);$doc=$reader.ReadStream('','DocInfo',1MB);$body=$reader.ReadStream('BodyText','Section0',1MB)}finally{$reader.Dispose()}
        foreach($item in @(Get-HwpPortableRecords $doc | Where-Object {$_.tagId -eq 0x15})){
            $offset=[int]$item.offset+4
            if((([BitConverter]::ToUInt32($doc,[int]$item.offset) -shr 20) -band 0xfff) -eq 0xfff){$offset+=4}
            $flags=[BitConverter]::ToUInt32($doc,$offset+46)
            $flags=($flags -band ([uint32]::MaxValue -bxor [uint32]0xFC)) -bor [uint32](4 -bor ($Code -shl 4))
            [Array]::Copy([BitConverter]::GetBytes([uint32]$flags),0,$doc,$offset+46,4)
        }
        $input=Join-Path $TestDrive ("underline-$Code.hwp");$output=Join-Path $TestDrive ("underline-$Code.hwpx")
        Write-ConversionCompoundFile -Path $input -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$body}
        $before=(Get-FileHash -LiteralPath $input).Hash
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n")|ConvertFrom-Json
        if($Code -eq 10 -and !$shapeRepairSupported){
            $LASTEXITCODE | Should Be 2
            $result.status | Should Be 'BLOCKED'
            Test-Path -LiteralPath $output | Should Be $false
            (Get-FileHash -LiteralPath $input).Hash | Should Be $before
            return
        }
        $LASTEXITCODE | Should Be 0
        $result.status | Should Be 'PASS_WITH_WARNINGS'
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip=[IO.Compression.ZipFile]::OpenRead($output)
        try{
            $stream=$zip.GetEntry('Contents/header.xml').Open()
            try{$reader=[IO.StreamReader]::new($stream);[xml]$xml=$reader.ReadToEnd()}finally{$stream.Dispose()}
            $shapes=@($xml.SelectNodes('//*[local-name()="underline" and @type="BOTTOM"]') | ForEach-Object {$_.GetAttribute('shape')})
            $shapes | Should Contain $Shape
        }finally{$zip.Dispose()}
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
    It 'preserves compound underline shapes in a real HWP' -Skip:((-not $nativeAvailable) -or -not (Test-Path -LiteralPath $underlineFixture)) {
        $before=(Get-FileHash -LiteralPath $underlineFixture).Hash
        $output=Join-Path $TestDrive 'underline-shapes.hwpx'
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $underlineFixture -OutputPath $output) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 0
        $result.status | Should Be 'PASS_WITH_WARNINGS'
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip=[IO.Compression.ZipFile]::OpenRead($output)
        try{
            $stream=$zip.GetEntry('Contents/header.xml').Open()
            try{$reader=[IO.StreamReader]::new($stream);[xml]$xml=$reader.ReadToEnd()}finally{$stream.Dispose()}
            $shapes=@($xml.SelectNodes('//*[local-name()="underline" and @type="BOTTOM"]') | ForEach-Object {$_.GetAttribute('shape')})
            $shapes | Should Contain 'DOUBLE_SLIM'
            $shapes | Should Contain 'SLIM_THICK'
        }finally{$zip.Dispose()}
        (Get-FileHash -LiteralPath $underlineFixture).Hash | Should Be $before
    }
    It 'converts an audited formula and reports that recalculation is unverified' -Skip:(-not $nativeAvailable) {
        $input=Join-Path $TestDrive 'formula.hwp';$output=Join-Path $TestDrive 'formula.hwpx'
        & (Join-Path $PSScriptRoot 'fixtures/New-FormulaFixture.ps1') -Output $input
        $before=(Get-FileHash -LiteralPath $input).Hash
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 0
        $result.status | Should Be 'PASS_WITH_WARNINGS'
        @($result.warnings).Count | Should Be 2
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpFormulaAudit.psm1') -Force
        $inspection=Get-HwpPortableInspection -LiteralPath $input
        Assert-HwpFormulaConversionForAudit -SourcePath $input -Source $inspection.Data -CandidatePath $output | Should Be 1
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
    It 'rejects an ambiguous formula before creating an output' -Skip:(-not $nativeAvailable) {
        $input=Join-Path $TestDrive 'bad-formula.hwp';$output=Join-Path $TestDrive 'bad-formula.hwpx'
        & (Join-Path $PSScriptRoot 'fixtures/New-FormulaFixture.ps1') -Output $input -InvalidFormula
        $before=(Get-FileHash -LiteralPath $input).Hash
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 2
        $result.status | Should Be 'BLOCKED'
        Test-Path -LiteralPath $output | Should Be $false
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
    It 'audits a formula and a filled click field in the same HWP' -Skip:(-not $nativeAvailable) {
        $formula=Join-Path $TestDrive 'formula-field.hwp';$input=Join-Path $TestDrive 'two-fields.hwp';$output=Join-Path $TestDrive 'two-fields.hwpx'
        & (Join-Path $PSScriptRoot 'fixtures/New-FormulaFixture.ps1') -Output $formula
        & (Join-Path $PSScriptRoot 'fixtures/New-MixedClickImageFixture.ps1') -Output $input -ImageSource $source -FieldSource $formula
        $before=(Get-FileHash -LiteralPath $input).Hash
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 0
        $result.status | Should Be 'PASS_WITH_WARNINGS'
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpFormulaAudit.psm1') -Force
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpClickHereAudit.psm1') -Force
        $inspection=Get-HwpPortableInspection -LiteralPath $input
        Assert-HwpFormulaConversionForAudit -SourcePath $input -Source $inspection.Data -CandidatePath $output | Should Be 1
        Assert-HwpClickConversionForAudit -SourcePath $input -Source $inspection.Data -CandidatePath $output | Should Be 1
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
        $tampered=Join-Path $TestDrive 'duplicate-field-id.hwpx';Copy-Item -LiteralPath $output -Destination $tampered
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip=[IO.Compression.ZipFile]::Open($tampered,[IO.Compression.ZipArchiveMode]::Update)
        try{
            $entry=$zip.GetEntry('Contents/section0.xml');$stream=$entry.Open()
            try{$reader=[IO.StreamReader]::new($stream);[xml]$xml=$reader.ReadToEnd()}finally{$stream.Dispose()}
            $click=$xml.SelectSingleNode('//*[local-name()="fieldBegin" and @type="CLICK_HERE"]')
            $formulaNode=$xml.SelectSingleNode('//*[local-name()="fieldBegin" and @type="FORMULA"]')
            $old=$click.GetAttribute('id');$new=$formulaNode.GetAttribute('id');$click.SetAttribute('id',$new)
            $end=$xml.SelectSingleNode('//*[local-name()="fieldEnd" and @beginIDRef="'+$old+'"]');$end.SetAttribute('beginIDRef',$new)
            $entry.Delete();$entry=$zip.CreateEntry('Contents/section0.xml');$stream=$entry.Open()
            try{$writer=[IO.StreamWriter]::new($stream,[Text.UTF8Encoding]::new($false));$writer.Write($xml.OuterXml);$writer.Flush()}finally{$stream.Dispose()}
        }finally{$zip.Dispose()}
        {Assert-HwpFormulaConversionForAudit -SourcePath $input -Source $inspection.Data -CandidatePath $tampered} | Should Throw
    }
    It 'promotes two embedded pictures only after matching their source positions and asset hashes' -Skip:(-not $nativeAvailable -or -not (Test-Path -LiteralPath $imageFixture)) {
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpImageAudit.psm1') -Force
        $before=(Get-FileHash -LiteralPath $imageFixture).Hash
        $output=Join-Path $TestDrive 'images.hwpx'
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $imageFixture -OutputPath $output) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 0
        ($result.status -in @('PASS','PASS_WITH_WARNINGS')) | Should Be $true
        $sourceInspection=Get-HwpPortableInspection -LiteralPath $imageFixture
        Assert-HwpImageConversionForAudit -SourcePath $imageFixture -Source $sourceInspection.Data -CandidatePath $output | Should Be 2
        (Get-FileHash -LiteralPath $imageFixture).Hash | Should Be $before
    }
    It 'converts inline picture in <Name> with independent picture checks' -TestCases @(
        @{Name='inline_treat_as_char_png_body'; Count=1}, @{Name='cell_inline_treat_as_char'; Count=3}
    ) -Skip:(-not $nativeAvailable -or -not (Test-Path -LiteralPath (Join-Path $imageFixtureDirectory 'inline_treat_as_char_png_body.hwp')) -or -not (Test-Path -LiteralPath (Join-Path $imageFixtureDirectory 'cell_inline_treat_as_char.hwp'))) {
        param($Name,$Count)
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpImageAudit.psm1') -Force
        $input=Join-Path $imageFixtureDirectory ($Name+'.hwp');$output=Join-Path $TestDrive ($Name+'.hwpx')
        $before=(Get-FileHash -LiteralPath $input).Hash
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 0
        ($result.status -in @('PASS','PASS_WITH_WARNINGS')) | Should Be $true
        $inspection=Get-HwpPortableInspection -LiteralPath $input
        Assert-HwpImageConversionForAudit -SourcePath $input -Source $inspection.Data -CandidatePath $output | Should Be $Count
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
    It 'does not treat image-audit candidates as finished worker results by default' -Skip:(-not $nativeAvailable -or -not (Test-Path -LiteralPath $imageFixture)) {
        $private=Join-Path $TestDrive 'worker-image';$null=New-Item -ItemType Directory -Path $private
        $input=Join-Path $private 'input.hwp';Copy-Item -LiteralPath $imageFixture -Destination $input
        $output=Join-Path $private 'output.hwpx';$report=Join-Path $private 'report.json'
        Push-Location $private
        try{$null=& $binary --input $input --output $output --report $report;$exit=$LASTEXITCODE}finally{Pop-Location}
        $exit | Should Be 2
        (Get-Content -LiteralPath $report -Raw|ConvertFrom-Json).status | Should Be 'BLOCKED'
        Test-Path -LiteralPath $output | Should Be $false
    }
    It 'audits a filled field and embedded pictures in the same HWP' -Skip:(-not $nativeAvailable -or -not (Test-Path -LiteralPath $imageFixture)) {
        $input=Join-Path $TestDrive 'mixed.hwp';$output=Join-Path $TestDrive 'mixed.hwpx'
        & (Join-Path $PSScriptRoot 'fixtures/New-MixedClickImageFixture.ps1') -Output $input -ImageSource $imageFixture
        $before=(Get-FileHash -LiteralPath $input).Hash
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 0
        $result.status | Should Be 'PASS_WITH_WARNINGS'
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpClickHereAudit.psm1') -Force
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpImageAudit.psm1') -Force
        $inspection=Get-HwpPortableInspection -LiteralPath $input
        Assert-HwpClickConversionForAudit -SourcePath $input -Source $inspection.Data -CandidatePath $output | Should Be 1
        Assert-HwpImageConversionForAudit -SourcePath $input -Source $inspection.Data -CandidatePath $output | Should Be 2
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
    It 'audits a formula and embedded pictures in the same HWP' -Skip:(-not $nativeAvailable -or -not (Test-Path -LiteralPath $imageFixture)) {
        $formula=Join-Path $TestDrive 'source-formula.hwp';$input=Join-Path $TestDrive 'mixed-formula.hwp';$output=Join-Path $TestDrive 'mixed-formula.hwpx'
        & (Join-Path $PSScriptRoot 'fixtures/New-FormulaFixture.ps1') -Output $formula
        & (Join-Path $PSScriptRoot 'fixtures/New-MixedClickImageFixture.ps1') -Output $input -ImageSource $imageFixture -FieldSource $formula
        $before=(Get-FileHash -LiteralPath $input).Hash
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 0
        $result.status | Should Be 'PASS_WITH_WARNINGS'
        @($result.warnings).Count | Should Be 2
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpFormulaAudit.psm1') -Force
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpImageAudit.psm1') -Force
        $inspection=Get-HwpPortableInspection -LiteralPath $input
        Assert-HwpFormulaConversionForAudit -SourcePath $input -Source $inspection.Data -CandidatePath $output | Should Be 1
        Assert-HwpImageConversionForAudit -SourcePath $input -Source $inspection.Data -CandidatePath $output | Should Be 2
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
    It 'audits formula, click field, and images together' -Skip:(-not $nativeAvailable -or -not (Test-Path -LiteralPath $imageFixture)) {
        $formula=Join-Path $TestDrive 'all-formula.hwp';$mixed=Join-Path $TestDrive 'all-mixed.hwp';$input=Join-Path $TestDrive 'all-input.hwp';$output=Join-Path $TestDrive 'all-output.hwpx'
        & (Join-Path $PSScriptRoot 'fixtures/New-FormulaFixture.ps1') -Output $formula
        & (Join-Path $PSScriptRoot 'fixtures/New-MixedClickImageFixture.ps1') -Output $mixed -ImageSource $imageFixture
        & (Join-Path $PSScriptRoot 'fixtures/New-MixedClickImageFixture.ps1') -Output $input -ImageSource $mixed -FieldSource $formula
        $before=(Get-FileHash -LiteralPath $input).Hash
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 0
        $result.status | Should Be 'PASS_WITH_WARNINGS'
        @($result.warnings).Count | Should Be 2
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
    It 'preserves a cell margin override while other cells inherit the table margin' -Skip:(-not $nativeAvailable) {
        $baseline=Join-Path $TestDrive 'cell-base.hwp'
        New-RustTestCleanHwp $baseline
        $reader=[Contentrium.HwpSkill.CompoundFileReader]::Open($baseline)
        try {
            $header=$reader.ReadStream('','FileHeader',1MB)
            $doc=$reader.ReadStream('','DocInfo',1MB)
            $body=$reader.ReadStream('BodyText','Section0',1MB)
        } finally {$reader.Dispose()}
        $cells=@(Get-HwpPortableRecords $body | Where-Object {$_.tagId -eq 0x48 -and $_.level -eq 2})
        $cells.Count | Should Be 4
        $offset=[int]$cells[0].offset+4
        if((([BitConverter]::ToUInt32($body,[int]$cells[0].offset) -shr 20) -band 0xfff) -eq 0xfff){$offset+=4}
        $body[$offset+6]=$body[$offset+6] -bor 1
        $values=@(111,222,333,444)
        for($i=0;$i -lt 4;$i++){[Array]::Copy([BitConverter]::GetBytes([uint16]$values[$i]),0,$body,$offset+24+2*$i,2)}
        $input=Join-Path $TestDrive 'cell.hwp'
        Write-ConversionCompoundFile -Path $input -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$body}
        $output=Join-Path $TestDrive 'cell.hwpx'; $before=(Get-FileHash $input).Hash
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 0
        (Get-FileHash $input).Hash | Should Be $before
        $read=((& $shell -NoProfile -NonInteractive -File $cli inspect -LiteralPath $output -ResultDetail compact) -join "`n")|ConvertFrom-Json
        $read.tables[0].cells[0].hasMargin | Should Be $true
        $read.tables[0].cells[1].hasMargin | Should Be $false
        $read.tables[0].cells[0].margins.left | Should Be 111
        $read.tables[0].cells[0].margins.right | Should Be 222
        $read.tables[0].cells[0].margins.top | Should Be 333
        $read.tables[0].cells[0].margins.bottom | Should Be 444
        # Cell protection is not yet representable; it must not be dropped silently.
        $body[$offset+6]=$body[$offset+6] -bor 2
        $protected=Join-Path $TestDrive 'protected-cell.hwp'
        Write-ConversionCompoundFile -Path $protected -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$body}
        $protectedOutput=Join-Path $TestDrive 'protected-cell.hwpx'
        $blocked=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $protected -OutputPath $protectedOutput) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 2
        $blocked.status | Should Be 'BLOCKED'
        Test-Path -LiteralPath $protectedOutput | Should Be $false
    }
    It 'preserves each table inner margin from the native table record' -Skip:(-not $nativeAvailable) {
        $baseline=Join-Path $TestDrive 'margin-base.hwp'
        New-RustTestCleanHwp $baseline
        $reader=[Contentrium.HwpSkill.CompoundFileReader]::Open($baseline)
        try {
            $header=$reader.ReadStream('','FileHeader',1MB)
            $doc=$reader.ReadStream('','DocInfo',1MB)
            $body=$reader.ReadStream('BodyText','Section0',1MB)
        } finally {$reader.Dispose()}
        $tables=@(Get-HwpPortableRecords $body | Where-Object {$_.tagId -eq 0x4d})
        $tables.Count | Should BeGreaterThan 0
        foreach($table in $tables){
            $offset=[int]$table.offset+4
            if((([BitConverter]::ToUInt32($body,[int]$table.offset) -shr 20) -band 0xfff) -eq 0xfff){$offset+=4}
            $values=@(140,280,420,560)
            for($i=0;$i -lt 4;$i++){[Array]::Copy([BitConverter]::GetBytes([uint16]$values[$i]),0,$body,$offset+10+2*$i,2)}
        }
        $input=Join-Path $TestDrive 'margin.hwp'
        Write-ConversionCompoundFile -Path $input -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$body}
        $output=Join-Path $TestDrive 'margin.hwpx';$before=(Get-FileHash $input).Hash
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 0
        (Get-FileHash $input).Hash | Should Be $before
        $read=((& $shell -NoProfile -NonInteractive -File $cli inspect -LiteralPath $output -ResultDetail compact) -join "`n")|ConvertFrom-Json
        $read.tables[0].innerMargins.left | Should Be 140
        $read.tables[0].innerMargins.right | Should Be 280
        $read.tables[0].innerMargins.top | Should Be 420
        $read.tables[0].innerMargins.bottom | Should Be 560
    }
    It 'retains separate language character geometry during HWP conversion' -Skip:(-not $nativeAvailable) {
        $baseline=Join-Path $TestDrive 'geometry-base.hwp'
        New-RustTestCleanHwp $baseline
        $reader=[Contentrium.HwpSkill.CompoundFileReader]::Open($baseline)
        try {
            $header=$reader.ReadStream('','FileHeader',1MB)
            $doc=$reader.ReadStream('','DocInfo',1MB)
            $body=$reader.ReadStream('BodyText','Section0',1MB)
        } finally {$reader.Dispose()}
        $shapes=@(Get-HwpPortableRecords $doc | Where-Object {$_.tagId -eq 0x15})
        $shapes.Count | Should BeGreaterThan 0
        foreach($shape in $shapes){
            $offset=[int]$shape.offset+4
            if((([BitConverter]::ToUInt32($doc,[int]$shape.offset) -shr 20) -band 0xfff) -eq 0xfff){$offset+=4}
            $doc[$offset+15]=87  # latin width ratio
            $doc[$offset+22]=253 # latin spacing -3, stored as signed byte
            $doc[$offset+29]=91  # latin relative size
            $doc[$offset+36]=2   # latin vertical offset
        }
        $input=Join-Path $TestDrive 'geometry.hwp'
        Write-ConversionCompoundFile -Path $input -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$body}
        $output=Join-Path $TestDrive 'geometry.hwpx'
        $before=(Get-FileHash $input).Hash
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 0
        ($result.status -in @('PASS','PASS_WITH_WARNINGS')) | Should Be $true
        (Get-FileHash $input).Hash | Should Be $before
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip=[IO.Compression.ZipFile]::OpenRead($output)
        try {
            $stream=$zip.GetEntry('Contents/header.xml').Open()
            try {$reader=[IO.StreamReader]::new($stream);[xml]$xml=$reader.ReadToEnd()} finally {$stream.Dispose()}
            $ratio=$xml.SelectSingleNode('//*[local-name()="charPr"]/*[local-name()="ratio"]')
            $spacing=$xml.SelectSingleNode('//*[local-name()="charPr"]/*[local-name()="spacing"]')
            $relative=$xml.SelectSingleNode('//*[local-name()="charPr"]/*[local-name()="relSz"]')
            $offset=$xml.SelectSingleNode('//*[local-name()="charPr"]/*[local-name()="offset"]')
            $ratio.GetAttribute('latin') | Should Be '87'
            $spacing.GetAttribute('latin') | Should Be '-3'
            $relative.GetAttribute('latin') | Should Be '91'
            $offset.GetAttribute('latin') | Should Be '2'
        } finally {$zip.Dispose()}
    }
    It 'bundles a native worker and converts the supported HWP fixture without Python' -Skip:(-not $nativeAvailable) {
        Test-Path -LiteralPath $binary | Should Be $true
        $input=Join-Path $TestDrive 'clean.hwp'
        New-RustTestCleanHwp $input
        $before=(Get-FileHash -LiteralPath $input).Hash
        $output=Join-Path $TestDrive 'converted.hwpx'
        $originalPath=$env:PATH
        try {
            $env:PATH=''
            $raw=(& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n"
            $code=$LASTEXITCODE
        } finally {$env:PATH=$originalPath}
        $code | Should Be 0
        $result=$raw|ConvertFrom-Json
        $result.data.Engine | Should Be 'HwpForge Rust 0.16.11'
        $result.data.OutputSha256 | Should Be ((Get-FileHash -LiteralPath $output).Hash.ToLowerInvariant())
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
        $read=((& $shell -NoProfile -NonInteractive -File $cli inspect -LiteralPath $output -ResultDetail compact) -join "`n")|ConvertFrom-Json
        $read.tables[0].rowCount | Should Be 2
        $read.tables[0].columnCount | Should Be 2
    }
    It 'preserves a filled field after source-to-output field and content audits' -Skip:(-not $nativeAvailable) {
        $input=Join-Path $PSScriptRoot 'fixtures/source/native-fixture.hwp'
        $output=Join-Path $TestDrive 'blocked.hwpx'
        $before=(Get-FileHash -LiteralPath $input).Hash
        $raw=(& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n"
        $LASTEXITCODE | Should Be 0
        $result=$raw|ConvertFrom-Json
        $result.status | Should Be 'PASS_WITH_WARNINGS'
        Test-Path -LiteralPath $output | Should Be $true
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpClickHereAudit.psm1') -Force
        $inspection=Get-HwpPortableInspection -LiteralPath $input
        Assert-HwpClickConversionForAudit -SourcePath $input -Source $inspection.Data -CandidatePath $output | Should Be 1
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
    It 'converts a filled-field HWT template without changing its source' -Skip:(-not $nativeAvailable) {
        $input=Join-Path $PSScriptRoot 'fixtures/source/native-template.hwt';$output=Join-Path $TestDrive 'template.hwpx'
        $before=(Get-FileHash -LiteralPath $input).Hash
        $result=((& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n")|ConvertFrom-Json
        $LASTEXITCODE | Should Be 0
        $result.status | Should Be 'PASS_WITH_WARNINGS'
        Test-Path -LiteralPath $output | Should Be $true
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
    It 'refuses an unfamiliar click field property without creating a result' -Skip:(-not $nativeAvailable) {
        $reader=[Contentrium.HwpSkill.CompoundFileReader]::Open($source)
        try{
            $header=$reader.ReadStream('','FileHeader',1MB);$doc=$reader.ReadStream('','DocInfo',1MB);$body=$reader.ReadStream('BodyText','Section0',1MB)
            if(([BitConverter]::ToUInt32($header,36) -band 1) -ne 0){$doc=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($doc,1MB);$body=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($body,1MB)}
        }finally{$reader.Dispose()}
        $field=@(Get-HwpPortableRecords $body|Where-Object {$_.tagId -eq 0x47 -and $_.payload.Length -ge 8 -and [Text.Encoding]::ASCII.GetString($_.payload,0,4) -ceq 'klc%'})
        $field.Count | Should Be 1
        $offset=[int]$field[0].offset+4;if((([BitConverter]::ToUInt32($body,[int]$field[0].offset) -shr 20) -band 0xfff) -eq 0xfff){$offset+=4}
        $body[$offset+4]=$body[$offset+4] -bor 2
        [Array]::Copy([BitConverter]::GetBytes([uint32]0),0,$header,36,4)
        $input=Join-Path $TestDrive 'unknown-click.hwp';Write-ConversionCompoundFile -Path $input -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$body}
        $before=(Get-FileHash -LiteralPath $input).Hash;$output=Join-Path $TestDrive 'unknown-click.hwpx'
        $raw=(& $shell -NoProfile -NonInteractive -File $cli convert-hwpx -LiteralPath $input -OutputPath $output) -join "`n"
        $LASTEXITCODE | Should Be 2
        ($raw|ConvertFrom-Json).status | Should Be 'BLOCKED'
        Test-Path -LiteralPath $output | Should Be $false
        (Get-FileHash -LiteralPath $input).Hash | Should Be $before
    }
}
