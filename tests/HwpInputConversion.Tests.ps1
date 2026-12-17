$script:convertModule=Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpInputConvert.psm1'
if(Test-Path -LiteralPath $script:convertModule){Import-Module $script:convertModule -Force}
Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpPortable.psm1')
Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpInspect.psm1')
Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpDocumentModel.psm1')
. (Join-Path $PSScriptRoot 'fixtures/New-ConversionFixture.ps1')

function New-InputConversionFixture([string]$Path,[switch]$Protected) {
    $source=Join-Path $PSScriptRoot 'fixtures/source/native-fixture.hwp'
    $session=[Contentrium.HwpSkill.CompoundFileReader]::Open($source)
    try {
        $header=$session.ReadStream('','FileHeader',1048576)
        $compressed=([BitConverter]::ToUInt32($header,36) -band 1) -ne 0
        $doc=$session.ReadStream('','DocInfo',1048576)
        $body=$session.ReadStream('BodyText','Section0',1048576)
        if($compressed){$doc=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($doc,1048576);$body=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($body,1048576)}
        # Remove the complete field-bearing paragraph subtree, not its visible text alone.
        $records=@(Get-HwpPortableRecords $body)
        $paragraphs=@($records|Where-Object {$_.tagId -eq 0x42 -and $_.level -eq 0})
        $first=$paragraphs[4].offset;$last=$paragraphs[5].offset
        $stream=[IO.MemoryStream]::new()
        try{$stream.Write($body,0,$first);$stream.Write($body,$last,$body.Length-$last);$cleanBody=$stream.ToArray()}finally{$stream.Dispose()}
        [Array]::Copy([BitConverter]::GetBytes([uint32]$(if($Protected){2}else{0})),0,$header,36,4)
        Write-ConversionCompoundFile -Path $Path -RootStreams @{FileHeader=$header;DocInfo=$doc} -BodyStreams @{Section0=$cleanBody}
    }finally{$session.Dispose()}
}

Describe 'Bundled offline HWP input conversion' {
    BeforeEach {
        $source=Join-Path $PSScriptRoot 'fixtures/source/native-fixture.hwp'
        $case=Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null=New-Item -ItemType Directory -Path $case
        $output=Join-Path $case 'converted.hwpx'
        $before=(Get-FileHash -LiteralPath $source).Hash
    }
    It 'preserves a filled field with the native worker or blocks an unaudited fallback' {
        $r=Invoke-HwpToHwpx -LiteralPath $source -OutputPath $output
        $arch=[string][Runtime.InteropServices.RuntimeInformation]::OSArchitecture
        $nativePlatform=if([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and $arch -ceq 'X64'){'windows-x64/contentrium-hwp-convert.exe'}
            elseif([Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([Runtime.InteropServices.OSPlatform]::OSX) -and $arch -ceq 'Arm64'){'macos-arm64/contentrium-hwp-convert'}
            elseif([Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([Runtime.InteropServices.OSPlatform]::OSX) -and $arch -ceq 'X64'){'macos-x64/contentrium-hwp-convert'}else{''}
        $native=if($nativePlatform){Join-Path $PSScriptRoot ('../skills/hwp-skill/vendor/native-hwp-convert/'+$nativePlatform)}else{''}
        if($native -and (Test-Path -LiteralPath $native)){
            $r.Status | Should Be PASS_WITH_WARNINGS
            Test-Path -LiteralPath $output | Should Be $true
            Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpClickHereAudit.psm1') -Force
            $inspection=Get-HwpPortableInspection -LiteralPath $source
            Assert-HwpClickConversionForAudit -SourcePath $source -Source $inspection.Data -CandidatePath $output | Should Be 1
        }else{
            $r.Status | Should Be BLOCKED
            Test-Path -LiteralPath $output | Should Be $false
        }
        (Get-FileHash -LiteralPath $source).Hash | Should Be $before
        @(Get-ChildItem -LiteralPath $case -Force | Where-Object Name -Like '.hwp-convert-*').Count | Should Be 0
    }
    It 'describes the bundled input converter separately from unavailable HWP final output' {
        Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpCapabilities.psm1')
        $snapshot=Get-HwpCapabilitySnapshot
        $snapshot.inputConversion.bundled | Should Be $true
        $snapshot.inputConversion.requiresCPython | Should Be '3.9+'
        $snapshot.finalConversion.available | Should Be $false
    }
    It 'does not overwrite an existing result' {
        [IO.File]::WriteAllText($output,'preserved')
        $r=Invoke-HwpToHwpx -LiteralPath $source -OutputPath $output
        $r.Status | Should Be BLOCKED
        [IO.File]::ReadAllText($output) | Should BeExactly 'preserved'
        (Get-FileHash -LiteralPath $source).Hash | Should Be $before
    }
    It 'converts a real HWP5 body and table without Hancom and produces editable HWPX' {
        $clean=Join-Path $case 'clean.hwp';New-InputConversionFixture $clean
        $before=(Get-FileHash -LiteralPath $clean).Hash
        $r=Invoke-HwpToHwpx -LiteralPath $clean -OutputPath $output
        ($r.Errors -join ';') | Should Be ''
        $r.Status | Should Be PASS_WITH_WARNINGS
        $actual=Get-HwpInspection -LiteralPath $output
        $actual.DetectedKind | Should Be 'HWPX-ZIP'
        $actual.tables[0].rowCount | Should Be 2
        $actual.tables[0].columnCount | Should Be 2
        $actual.paragraphs[0].text | Should BeExactly 'HWP 네이티브 통합 시험'
        $actual.paragraphs.Count | Should Be 13
        (Get-FileHash -LiteralPath $clean).Hash | Should Be $before
        $r.Data.NativeLayoutVerified | Should Be $false
    }
    It 'rejects protected HWP input before conversion' {
        $clean=Join-Path $case 'protected.hwp';New-InputConversionFixture $clean -Protected
        $r=Invoke-HwpToHwpx -LiteralPath $clean -OutputPath $output
        $r.Status | Should Be BLOCKED
        ($r.Errors -join ' ') | Should Match '보호|암호'
        Test-Path -LiteralPath $output | Should Be $false
    }
    It 'converts then edits through the public CLI using a fresh HWPX address' {
        $clean=Join-Path $case 'cli.hwp';New-InputConversionFixture $clean
        $cli=Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/Invoke-HwpSkill.ps1'
        $shell=(Get-Process -Id $PID).Path
        $raw=& $shell -NoProfile -File $cli convert-hwpx -LiteralPath $clean -OutputPath $output
        $LASTEXITCODE | Should Be 0
        (($raw -join "`n")|ConvertFrom-Json).data.OutputPath | Should Be $output
        $inspection=Get-HwpInspection $output
        $p=@($inspection.paragraphs|Where-Object text -CEQ '기존 문구를 안전하게 변경합니다.')[0]
        $plan=@{version='2.0';operations=@(@{type='replace-run-text';address=$p.charShapeRuns[0].address;expectedText=$p.text;text='변환 후 변경한 문구입니다.'})}
        $planPath=Join-Path $case 'edit.json'
        [IO.File]::WriteAllText($planPath,($plan|ConvertTo-Json -Depth 20),[Text.UTF8Encoding]::new($false))
        $edited=Join-Path $case 'edited.hwpx'
        $null=& $shell -NoProfile -File $cli edit-hwpx -LiteralPath $output -PlanPath $planPath -OutputPath $edited
        $LASTEXITCODE | Should Be 0
        (Get-HwpInspection $edited).text | Should Match '변환 후 변경한 문구입니다.'
        (Get-HwpInspection $clean).text | Should Match '기존 문구를 안전하게 변경합니다.'
    }
    It 'rejects extension and actual signature mismatch' {
        $mismatch=Join-Path $TestDrive 'not-hwp.hwp'
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../skills/hwp-skill/templates/default.hwpx') -Destination $mismatch
        $r=Invoke-HwpToHwpx -LiteralPath $mismatch -OutputPath $output
        $r.Status | Should Be BLOCKED
        Test-Path -LiteralPath $output | Should Be $false
    }
    It 'refuses output inside a linked directory' {
        $target=Join-Path $TestDrive 'target';$link=Join-Path $TestDrive 'linked'
        $null=New-Item -ItemType Directory -Path $target
        $kind=if([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT){'Junction'}else{'SymbolicLink'}
        $null=New-Item -ItemType $kind -Path $link -Target $target
        $r=Invoke-HwpToHwpx -LiteralPath $source -OutputPath (Join-Path $link 'linked.hwpx')
        $r.Status | Should Be BLOCKED
        @(Get-ChildItem -LiteralPath $target -Force).Count | Should Be 0
    }
}

Describe 'HWP-only table cell state verification' {
    It 'requires a matching native audit and count before disclosing state loss' {
        $source=[pscustomobject]@{Tables=@([pscustomobject]@{cells=@([pscustomobject]@{cellFlagsRaw=0x0100},[pscustomobject]@{cellFlagsRaw=0x0500},[pscustomobject]@{cellFlagsRaw=0})})}
        $worker=[pscustomobject]@{status='PENDING_AUDIT';engine='HwpForge Rust';audits=@('cell_state');transientCellCount=2}
        (& (Get-Module HwpInputConvert) {param($s,$w) Assert-HwpTransientCellState $s $w} $source $worker) | Should Be 2
        $worker.transientCellCount=1
        {& (Get-Module HwpInputConvert) {param($s,$w) Assert-HwpTransientCellState $s $w} $source $worker} | Should Throw 'not independently verified'
        $worker.transientCellCount=2;$worker.audits=@('image')
        {& (Get-Module HwpInputConvert) {param($s,$w) Assert-HwpTransientCellState $s $w} $source $worker} | Should Throw 'not independently verified'
        $worker.audits=@('cell_state');$worker.engine='HwpForge'
        {& (Get-Module HwpInputConvert) {param($s,$w) Assert-HwpTransientCellState $s $w} $source $worker} | Should Throw 'not independently verified'
        $worker.engine='HwpForge Rust';$source.Tables[0].cells=@([pscustomobject]@{cellFlagsRaw=0})
        {& (Get-Module HwpInputConvert) {param($s,$w) Assert-HwpTransientCellState $s $w} $source $worker} | Should Throw 'absent from the source'
    }
}

Describe 'Independent HWP input style verification' {
    BeforeAll {
        $script:styleRoot=Join-Path $TestDrive 'unpromoted-style-candidate'
        $null=New-Item -ItemType Directory -Path $script:styleRoot
        $input=Join-Path $script:styleRoot 'source.hwp'
        Copy-Item (Join-Path $PSScriptRoot 'fixtures/source/native-fixture.hwp') $input
        $script:styleCandidate=Join-Path $script:styleRoot 'candidate.hwpx'
        & python -I -S -B (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/convert_hwp.py') --input $input --output $script:styleCandidate --scratch $script:styleRoot --report (Join-Path $script:styleRoot 'report.json') | Out-Null
        if($LASTEXITCODE){throw 'Real engine style test setup failed.'}
    }
    BeforeEach {
        $s=(Get-HwpPortableInspection -LiteralPath (Join-Path $PSScriptRoot 'fixtures/source/native-fixture.hwp')).Data
        $a=Get-HwpInspection -LiteralPath $script:styleCandidate
        # Isolate style comparison from the independently tested field-display defect.
        $s.Paragraphs[4].text=$a.Paragraphs[4].text
        # The Python research projection does not preserve inherited cell margins;
        # normalize only these settings so the independent checks below are isolated.
        for($i=0;$i -lt $s.Tables.Count;$i++){
            foreach($cell in $s.Tables[$i].cells){
                $other=@($a.Tables[$i].cells | Where-Object {$_.rowAddress -eq $cell.rowAddress -and $_.columnAddress -eq $cell.columnAddress})[0]
                foreach($flag in @('hasMargin','protect','header','editable','dirty')){$other.$flag=$cell.$flag}
                foreach($side in @('left','right','top','bottom')){$other.margins.$side=if($cell.hasMargin){$cell.margins.$side}else{$s.Tables[$i].innerMargins.$side}}
            }
        }
    }
    It 'rejects a changed font size in a used run' {
        $a.Resources.charShapes[0].fontSizeRaw=999
        {Assert-HwpInputConversionContent $s $a} | Should Throw 'font'
    }
    It 'rejects changed language font names in a used run' {
        $a.Resources.charShapes[0].resolvedFontNames.Hangul='Different font'
        {Assert-HwpInputConversionContent $s $a} | Should Throw 'font'
    }
    It 'rejects changed paragraph line spacing' {
        $a.Resources.paraShapes[0].lineSpacing.value=200
        {Assert-HwpInputConversionContent $s $a} | Should Throw 'spacing'
    }
    It 'rejects changed Korean word wrapping' {
        $s.Resources.paraShapes[0].breakNonLatinWordCode=0
        {Assert-HwpInputConversionContent $s $a} | Should Throw 'word'
    }
    It 'rejects changed page binding' {
        $s.Sections[0].pageDefinitions[0].bindingMethodCode=2
        {Assert-HwpInputConversionContent $s $a} | Should Throw 'binding'
    }
    It 'rejects a changed font on an empty paragraph used for spacing' {
        $empty=@($a.Paragraphs|Where-Object {$_.text.Length -eq 0})[0]
        $different=$a.Resources.charShapes[0].PSObject.Copy();$different.id=9000;$different.fontSizeRaw=999
        $a.Resources.charShapes+=@($different)
        $empty.charShapeRuns[-1].charShapeId=9000
        {Assert-HwpInputConversionContent $s $a} | Should Throw 'font'
    }
    It 'uses the paragraph mark font after hidden control-only runs' {
        $source=@($s.Paragraphs|Where-Object {$_.text.Length -eq 0})[0]
        $target=$a.Paragraphs[$source.index]
        $different=$a.Resources.charShapes[0].PSObject.Copy();$different.id=9000;$different.fontSizeRaw=999
        $a.Resources.charShapes+=@($different)
        $control=[pscustomobject]@{start=0;charShapeId=9000}
        $target.charShapeRuns=@($control)+@($target.charShapeRuns)
        Assert-HwpInputConversionContent $s $a | Should Be $true
        $target.charShapeRuns[-1].charShapeId=9000
        {Assert-HwpInputConversionContent $s $a} | Should Throw 'font'
    }
    It 'also checks the object font when the paragraph mark has another font' {
        $source=@($s.Paragraphs|Where-Object {$_.text.Length -eq 0})[0]
        $target=$a.Paragraphs[$source.index]
        $nativeShape=$s.Resources.charShapes[0].PSObject.Copy();$nativeShape.id=9000;$nativeShape.fontSizeRaw=999
        $targetShape=$a.Resources.charShapes[0].PSObject.Copy();$targetShape.id=9000;$targetShape.fontSizeRaw=999
        $s.Resources.charShapes+=@($nativeShape);$a.Resources.charShapes+=@($targetShape)
        $source.controlMask=0x800
        $source.charShapeRuns=@([pscustomobject]@{textStart=0;charShapeId=9000})+@($source.charShapeRuns)
        $target.charShapeRuns=@([pscustomobject]@{start=0;charShapeId=0})+@($target.charShapeRuns)
        {Assert-HwpInputConversionContent $s $a} | Should Throw 'object run font'
        $target.charShapeRuns[0].charShapeId=9000
        Assert-HwpInputConversionContent $s $a | Should Be $true
        $target.charShapeRuns=@($target.charShapeRuns[-1])
        {Assert-HwpInputConversionContent $s $a} | Should Throw 'independently represented'
    }
    It 'accepts the unchanged independently comparable style projection' {
        Assert-HwpInputConversionContent $s $a | Should Be $true
    }
    It 'rejects a changed table cell margin inheritance flag' {
        $a.Tables[0].cells[0].hasMargin = -not $s.Tables[0].cells[0].hasMargin
        {Assert-HwpInputConversionContent $s $a} | Should Throw 'hasMargin'
    }
    It 'restores Python cell margin inheritance from the native source' {
        $copy=Join-Path $TestDrive 'repaired-cell-margin.hwpx'
        Copy-Item -LiteralPath $script:styleCandidate -Destination $copy
        $native=(Get-HwpPortableInspection -LiteralPath (Join-Path $PSScriptRoot 'fixtures/source/native-fixture.hwp')).Data
        $before=Get-HwpInspection -LiteralPath $copy
        $changed=& (Get-Module HwpInputConvert) {param($p,$s,$a) Repair-HwpPythonCellMarginInheritance $p $s $a} $copy $native $before
        $changed | Should Be $true
        $after=Get-HwpInspection -LiteralPath $copy
        for($i=0;$i -lt $native.Tables.Count;$i++){
            foreach($cell in $native.Tables[$i].cells){
                $found=@($after.Tables[$i].cells|Where-Object {$_.rowAddress -eq $cell.rowAddress -and $_.columnAddress -eq $cell.columnAddress})
                $found.Count | Should Be 1
                $found[0].hasMargin | Should Be $cell.hasMargin
                $found[0].text | Should BeExactly $cell.text
            }
        }
    }
    It 'refuses to repair margin inheritance when cell content differs' {
        $copy=Join-Path $TestDrive 'unsafe-cell-margin.hwpx'
        Copy-Item -LiteralPath $script:styleCandidate -Destination $copy
        $native=(Get-HwpPortableInspection -LiteralPath (Join-Path $PSScriptRoot 'fixtures/source/native-fixture.hwp')).Data
        $candidate=Get-HwpInspection -LiteralPath $copy
        $candidate.Tables[0].cells[0].text='different content'
        $before=(Get-FileHash -LiteralPath $copy).Hash
        {& (Get-Module HwpInputConvert) {param($p,$s,$a) Repair-HwpPythonCellMarginInheritance $p $s $a} $copy $native $candidate} | Should Throw 'text'
        (Get-FileHash -LiteralPath $copy).Hash | Should Be $before
    }
    It 'compares paragraph Unicode code units rather than culture-equivalent text' {
        $s.Paragraphs[0].text='A'+[char]0xAD+'B';$a.Paragraphs[0].text='AB'
        {Assert-HwpInputConversionContent $s $a} | Should Throw 'text'
    }
    It 'compares cell Unicode code units rather than culture-equivalent text' {
        $s.Tables[0].cells[0].text='A'+[char]0xAD+'B';$a.Tables[0].cells[0].text='AB'
        {Assert-HwpInputConversionContent $s $a} | Should Throw 'text'
    }
    It 'compares font name signatures ordinally' {
        $s.Resources.charShapes[0].resolvedFontNames.Hangul='A'+[char]0xAD+'B'
        $a.Resources.charShapes[0].resolvedFontNames.Hangul='AB'
        {Assert-HwpInputConversionContent $s $a} | Should Throw 'font'
    }
    It 'rejects changed table cell padding' {
        $a.tables[0].cells[0].margins.left++
        {Assert-HwpInputConversionContent $s $a} | Should Throw 'margin'
    }
    It 'rejects changed cell vertical alignment' {
        $a.tables[0].cells[0].verticalAlignment='BOTTOM'
        {Assert-HwpInputConversionContent $s $a} | Should Throw 'alignment'
    }
    It 'rejects changed table page splitting' {
        $a.tables[0].properties.pageBreak='NONE'
        {Assert-HwpInputConversionContent $s $a} | Should Throw 'splitting'
    }
    It 'rejects changed borders referenced by table cells' {
        $a.Resources.borderFills[2].borders.Left.color='#FF0000'
        {Assert-HwpInputConversionContent $s $a} | Should Throw 'border'
    }
    It 'accepts HWP dashed border code 3 only when the target preserves DASH' {
        $s.Resources.borderFills[2].borders.Left.typeCode=3
        $s.Resources.borderFills[2].borders.Left.type='DASH'
        $a.Resources.borderFills[2].borders.Left.type='DASH'
        Assert-HwpInputConversionContent $s $a | Should Be $true
        $a.Resources.borderFills[2].borders.Left.type='DOT'
        {Assert-HwpInputConversionContent $s $a} | Should Throw 'border'
    }
    It 'compares all Hancom-saved border line names and rejects changed types' {
        $names=@('NONE','SOLID','DOT','DASH','DASH_DOT','DASH_DOT_DOT','LONG_DASH','CIRCLE','DOUBLE_SLIM','SLIM_THICK','THICK_SLIM','SLIM_THICK_SLIM','WAVE','DOUBLEWAVE','THICK3D','THICKREV3D','3D','REV3D')
        for($code=0;$code -lt $names.Count;$code++){
            $s.Resources.borderFills[2].borders.Left.typeCode=$code
            $a.Resources.borderFills[2].borders.Left.type=$names[$code]
            Assert-HwpInputConversionContent $s $a | Should Be $true
            $a.Resources.borderFills[2].borders.Left.type=if($code -eq 1){'DOT'}else{'SOLID'}
            {Assert-HwpInputConversionContent $s $a} | Should Throw 'border'
        }
        $s.Resources.borderFills[2].borders.Left.typeCode=18
        {Assert-HwpInputConversionContent $s $a} | Should Throw 'border'
    }
    It 'does not promote a converted table outside the page writing area' {
        $copy=Join-Path $TestDrive 'too-wide.hwpx'
        Copy-Item -LiteralPath $script:styleCandidate -Destination $copy
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip=[IO.Compression.ZipFile]::Open($copy,[IO.Compression.ZipArchiveMode]::Update)
        try {
            $entry=$zip.GetEntry('Contents/section0.xml');$reader=[IO.StreamReader]::new($entry.Open())
            try{[xml]$xml=$reader.ReadToEnd()}finally{$reader.Dispose()}
            $xml.SelectSingleNode('//*[local-name()="tbl"]/*[local-name()="sz"]').SetAttribute('width','100000')
            $entry.Delete();$entry=$zip.CreateEntry('Contents/section0.xml');$writer=[IO.StreamWriter]::new($entry.Open(),[Text.UTF8Encoding]::new($false))
            try{$writer.Write($xml.OuterXml)}finally{$writer.Dispose()}
        }finally{$zip.Dispose()}
        {& (Get-Module HwpInputConvert) {param($p) Assert-HwpConvertedTableBounds $p} $copy} | Should Throw 'writing area'
    }
    It 'fits an independently checked inline grid by outside space only, and rejects unsafe repairs' {
        foreach($case in 'valid','mixed','too-wide','too-much','disagree','bad-zone','wrong-hash','locked','offset'){
            $copy=Join-Path $TestDrive ("fit-"+$case+".hwpx")
            Copy-Item -LiteralPath $script:styleCandidate -Destination $copy
            $zip=[IO.Compression.ZipFile]::Open($copy,[IO.Compression.ZipArchiveMode]::Update)
            try{
                $entry=$zip.GetEntry('Contents/section0.xml')
                $reader=[IO.StreamReader]::new($entry.Open())
                try{[xml]$xml=$reader.ReadToEnd()}finally{$reader.Dispose()}
                $table=$xml.SelectSingleNode('//*[local-name()="tbl"]')
                $pos=$table.SelectSingleNode('*[local-name()="pos"]')
                $pos.SetAttribute('treatAsChar','1')
                $space=$table.SelectSingleNode('*[local-name()="outMargin"]')
                $space.SetAttribute('left','360');$space.SetAttribute('right','360')
                $zone=$xml.CreateElement('hp','cellzoneList',$table.NamespaceURI)
                $range=$xml.CreateElement('hp','cellzone',$table.NamespaceURI)
                $range.SetAttribute('startRowAddr','0');$range.SetAttribute('endRowAddr','1')
                $range.SetAttribute('startColAddr','0');$range.SetAttribute('endColAddr','1')
                $range.SetAttribute('borderFillIDRef','3')
                $null=$zone.AppendChild($range)
                $null=$table.InsertBefore($zone,$table.SelectSingleNode('*[local-name()="tr"]'))
                switch($case){
                    'mixed' {$t=$xml.CreateElement('hp','t',$table.NamespaceURI);$t.InnerText='A';$null=$table.ParentNode.AppendChild($t)}
                    'too-wide' {$xml.SelectSingleNode('//*[local-name()="pagePr"]').SetAttribute('width','58961');$space.SetAttribute('left','10');$space.SetAttribute('right','10')}
                    'too-much' {$space.SetAttribute('left','900')}
                    'disagree' {$table.SelectSingleNode('*[local-name()="sz"]').SetAttribute('width','50459')}
                    'bad-zone' {$range.SetAttribute('endRowAddr','2')}
                    'locked' {$table.SetAttribute('lock','1')}
                    'offset' {$pos.SetAttribute('horzOffset','10')}
                }
                $entry.Delete();$entry=$zip.CreateEntry('Contents/section0.xml')
                $writer=[IO.StreamWriter]::new($entry.Open(),[Text.UTF8Encoding]::new($false))
                try{$writer.Write($xml.OuterXml)}finally{$writer.Dispose()}
            }finally{$zip.Dispose()}
            $before=(Get-FileHash $copy).Hash.ToLowerInvariant()
            $expected=if($case -eq 'wrong-hash'){'a'*64}else{$before}
            $invoke={
                & (Get-Module HwpInputConvert) {
                    param($path,$hash)
                    $fit=$null
                    $null=Assert-HwpConvertedTableBounds $path -FitCandidateSha256 $hash -FitResult ([ref]$fit)
                    $fit
                } $copy $expected
            }
            if($case -ne 'valid'){
                $invoke | Should Throw
                (Get-FileHash $copy).Hash.ToLowerInvariant() | Should Be $before
                continue
            }
            $fit=& $invoke
            $fit.Count | Should Be 1
            $fit.Sha256 | Should Be (Get-FileHash $copy).Hash.ToLowerInvariant()
            (& (Get-Module HwpInputConvert) {param($path) Assert-HwpConvertedTableBounds $path} $copy) | Should Be 0
            $space.SetAttribute('left','283');$space.SetAttribute('right','283')
            $zip=[IO.Compression.ZipFile]::OpenRead($copy)
            try{
                $reader=[IO.StreamReader]::new($zip.GetEntry('Contents/section0.xml').Open())
                try{[xml]$outXml=$reader.ReadToEnd()}finally{$reader.Dispose()}
                $outXml.DocumentElement.OuterXml | Should BeExactly $xml.DocumentElement.OuterXml
            }finally{$zip.Dispose()}
        }
    }

    It 'requires separate opt-ins for geometry changes, including when both are needed' {
        foreach($case in 'split','width','both','missing-width','missing-split','missing-both','protected','extra','oversize','too-narrow','repeat','bad-direction'){
            $copy=Join-Path $TestDrive ("geometry-"+$case+".hwpx")
            Copy-Item -LiteralPath $script:styleCandidate -Destination $copy
            $wide=$case -in @('width','both','missing-width','missing-both','too-narrow','bad-direction')
            $tall=$case -notin @('width','missing-width','too-narrow','bad-direction')
            $zip=[IO.Compression.ZipFile]::Open($copy,[IO.Compression.ZipArchiveMode]::Update)
            try{
                $entry=$zip.GetEntry('Contents/section0.xml')
                $reader=[IO.StreamReader]::new($entry.Open())
                try{[xml]$xml=$reader.ReadToEnd()}finally{$reader.Dispose()}
                $table=$xml.SelectSingleNode('//*[local-name()="tbl"]')
                $cell=$table.SelectSingleNode('.//*[local-name()="tc"]')
                $table.SetAttribute('pageBreak','NONE')
                $pos=$table.SelectSingleNode('*[local-name()="pos"]')
                $pos.SetAttribute('treatAsChar','1')
                $pos.SetAttribute('flowWithText','0')
                $pos.SetAttribute('affectLSpacing','1')
                if($wide){$xml.SelectSingleNode('//*[local-name()="pagePr"]').SetAttribute('width','57527')}
                if($tall){
                    $table.SelectSingleNode('*[local-name()="sz"]').SetAttribute('height','80000')
                    foreach($size in $table.SelectNodes('.//*[local-name()="cellSz"]')){$size.SetAttribute('height','40000')}
                }
                switch($case){
                    'extra' {
                        $shape=$xml.CreateElement('hp','rect',$table.NamespaceURI)
                        $null=$cell.SelectSingleNode('.//*[local-name()="run"]').AppendChild($shape)
                    }
                    'protected' {$cell.SetAttribute('protect','1')}
                    'repeat' {$cell.SetAttribute('header','1')}
                    'oversize' {$cell.SelectSingleNode('.//*[local-name()="cellSz"]').SetAttribute('height','85000')}
                    'bad-direction' {$cell.SelectSingleNode('*[local-name()="subList"]').SetAttribute('textDirection','VERTICAL')}
                    'too-narrow' {$xml.SelectSingleNode('//*[local-name()="pagePr"]').SetAttribute('width','53000')}
                }
                $entry.Delete()
                $writer=[IO.StreamWriter]::new($zip.CreateEntry('Contents/section0.xml').Open(),[Text.UTF8Encoding]::new($false))
                try{$writer.Write($xml.OuterXml)}finally{$writer.Dispose()}
            }finally{$zip.Dispose()}
            $before=(Get-FileHash -LiteralPath $copy).Hash.ToLowerInvariant()
            $invoke={
                & (Get-Module HwpInputConvert) {
                    param($path,$hash,$split,$width)
                    $fit=$null
                    $null=Assert-HwpConvertedTableBounds $path -FitCandidateSha256 $hash -FitResult ([ref]$fit) -SplitTallTables:$split -FitWideTables:$width
                    $fit
                } $copy $before ($case -notin @('missing-split','missing-both','width')) ($case -notin @('missing-width','missing-both','split'))
            }
            if($case -notin @('split','width','both')){
                $invoke | Should Throw
                (Get-FileHash -LiteralPath $copy).Hash.ToLowerInvariant() | Should Be $before
                continue
            }
            $result=& $invoke
            $result.Sha256 | Should Be (Get-FileHash -LiteralPath $copy).Hash.ToLowerInvariant()
            $result.Splits.Count | Should Be ([int]$tall)
            $result.Resized.Count | Should Be ([int]$wide)
            if($tall){
                $result.Splits[0] | Should Be 0
                $table.SetAttribute('pageBreak','CELL')
                $pos.SetAttribute('treatAsChar','0')
                $pos.SetAttribute('flowWithText','1')
                $pos.SetAttribute('affectLSpacing','0')
            }
            if($wide){
                $result.Resized[0].Width | Should Be 48459
                $table.SelectSingleNode('*[local-name()="sz"]').SetAttribute('width','48459')
                foreach($tc in $table.SelectNodes('.//*[local-name()="tc"]')){
                    $width=if($tc.SelectSingleNode('*[local-name()="cellAddr"]').GetAttribute('colAddr') -eq '0'){'24230'}else{'24229'}
                    $tc.SelectSingleNode('*[local-name()="cellSz"]').SetAttribute('width',$width)
                }
            }
            $zip=[IO.Compression.ZipFile]::OpenRead($copy)
            try{
                $reader=[IO.StreamReader]::new($zip.GetEntry('Contents/section0.xml').Open())
                try{[xml]$reopened=$reader.ReadToEnd()}finally{$reader.Dispose()}
                $reopened.DocumentElement.OuterXml | Should BeExactly $xml.DocumentElement.OuterXml
            }finally{$zip.Dispose()}
        }
    }

    It 'warns only for at most eight units of imported outside whitespace, not the drawn table' {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        foreach($case in @(
            @{name='eight';overflow=8;drawnOverflow=$false;accepted=$true},
            @{name='right-eight';overflow=8;drawnOverflow=$false;alignment='RIGHT';accepted=$true},
            @{name='nine';overflow=9;drawnOverflow=$false;accepted=$false},
            @{name='drawn';overflow=1;drawnOverflow=$true;accepted=$false},
            @{name='near-margin';overflow=8;drawnOverflow=$false;nearMargin=$true;accepted=$false},
            @{name='right-near-margin';overflow=8;drawnOverflow=$false;nearMargin=$true;alignment='RIGHT';accepted=$false},
            @{name='inline';overflow=8;drawnOverflow=$false;inline=$true;accepted=$false},
            @{name='center';overflow=8;drawnOverflow=$false;alignment='CENTER';accepted=$false}
        )){
            $copy=Join-Path $TestDrive ('margin-'+$case.name+'.hwpx')
            Copy-Item -LiteralPath $script:styleCandidate -Destination $copy
            $zip=[IO.Compression.ZipFile]::Open($copy,[IO.Compression.ZipArchiveMode]::Update)
            try{
                $entry=$zip.GetEntry('Contents/section0.xml');$reader=[IO.StreamReader]::new($entry.Open())
                try{[xml]$xml=$reader.ReadToEnd()}finally{$reader.Dispose()}
                $page=$xml.SelectSingleNode('//*[local-name()="pagePr"]');$m=$page.SelectSingleNode('*[local-name()="margin"]')
                $dimension=if($page.GetAttribute('landscape') -ceq 'NARROWLY'){'height'}else{'width'}
                [long]$body=[long]$page.GetAttribute($dimension)-[long]$m.GetAttribute('left')-[long]$m.GetAttribute('right')
                if($page.GetAttribute('gutterType') -cin @('LEFT_ONLY','LEFT_RIGHT')){$body-=[long]$m.GetAttribute('gutter')}
                $table=$xml.SelectSingleNode('//*[local-name()="tbl"]');$size=$table.SelectSingleNode('*[local-name()="sz"]');$pos=$table.SelectSingleNode('*[local-name()="pos"]');$outside=$table.SelectSingleNode('*[local-name()="outMargin"]')
                $alignment=if($case.ContainsKey('alignment')){$case.alignment}else{'LEFT'}
                $pos.SetAttribute('treatAsChar',$(if($case.ContainsKey('inline')){'1'}else{'0'}));$pos.SetAttribute('horzRelTo','COLUMN');$pos.SetAttribute('horzAlign',$alignment);$pos.SetAttribute('horzOffset','0')
                $outside.SetAttribute('left',$(if($case.ContainsKey('nearMargin')){if($alignment -eq 'RIGHT'){'5'}else{'15'}}else{'10'}));$outside.SetAttribute('right',$(if($case.ContainsKey('nearMargin')){if($alignment -eq 'RIGHT'){'15'}else{'5'}}else{'10'}))
                $width=if($case.drawnOverflow){$body+1}else{$body-20+$case.overflow}
                $size.SetAttribute('width',[string]$width)
                $entry.Delete();$entry=$zip.CreateEntry('Contents/section0.xml');$writer=[IO.StreamWriter]::new($entry.Open(),[Text.UTF8Encoding]::new($false))
                try{$writer.Write($xml.OuterXml)}finally{$writer.Dispose()}
            }finally{$zip.Dispose()}
            if($case.accepted){
                (& (Get-Module HwpInputConvert) {param($p) Assert-HwpConvertedTableBounds $p} $copy) | Should Be 1
                $scoped=Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpHwpxScopedEdit.psm1') -PassThru
                {& $scoped {param($p) $stream=[IO.File]::OpenRead($p);try{$pkg=Read-ScopedPackage $stream;$ns=New-ScopedNamespaces $pkg.Xml['Contents/section0.xml'];Assert-ScopedTableBounds ($pkg.Xml['Contents/section0.xml'].SelectSingleNode('//hp:tbl',$ns)) $pkg}finally{$stream.Dispose()}} $copy} | Should Throw 'writing area'
            }else{
                {& (Get-Module HwpInputConvert) {param($p) Assert-HwpConvertedTableBounds $p} $copy} | Should Throw 'writing area'
            }
        }
    }
}

Describe 'HWP raw run offsets for conversion' {
    It 'refuses source controls not covered by independent correspondence' {
        $record=[pscustomobject]@{tagId=0x47;payload=[Text.Encoding]::ASCII.GetBytes('daeh0000')}
        {& (Get-Module HwpInputConvert) {param($r) Assert-HwpInputRecordSubset @($r)} $record} | Should Throw 'correspondence'
    }
    It 'refuses multi-column source layouts rather than assuming a single column' {
        $payload=[byte[]]::new(16);[Array]::Copy([Text.Encoding]::ASCII.GetBytes('dloc'),0,$payload,0,4);$payload[4]=8
        $record=[pscustomobject]@{tagId=0x47;payload=$payload}
        {& (Get-Module HwpInputConvert) {param($r) Assert-HwpInputRecordSubset @($r)} $record} | Should Throw 'column'
    }
    It 'reads actual native cell alignment and within-cell page splitting' {
        $s=(Get-HwpPortableInspection -LiteralPath (Join-Path $PSScriptRoot 'fixtures/source/native-fixture.hwp')).Data
        $s.Tables[0].properties.pageBreak | Should Be CELL
        $s.Tables[0].cells[0].verticalAlignment | Should Be CENTER
        $s.Tables[0].cells[0].listPropertiesRaw | Should Be 32
    }
    It 'reads interleaved native border records rather than grouped type and color arrays' {
        $s=(Get-HwpPortableInspection -LiteralPath (Join-Path $PSScriptRoot 'fixtures/source/native-fixture.hwp')).Data
        foreach($side in @('Left','Right','Top','Bottom')){
            $s.Resources.borderFills[2].borders.$side.type | Should Be SOLID
            $s.Resources.borderFills[2].borders.$side.widthMm | Should Be 0.12
            $s.Resources.borderFills[2].borders.$side.color | Should Be '#000000'
        }
        $s.Resources.borderFills[1].borders.Left.type | Should Be NONE
    }
    It 'maps a run after an extended control to its visible UTF-16 offset' {
        $text=[Text.Encoding]::Unicode.GetBytes(([string][char]2)+([string][char]0)*7+'AB'+[char]13)
        $context=[pscustomobject]@{Index=0;Section='Section0';RecordLevel=0;Header=(ConvertFrom-HwpPortableParagraphHeaderPayload ([byte[]]::new(24)));TextDetail=(ConvertFrom-HwpPortableParagraphTextDetail $text);CharShapeRuns=@([pscustomobject]@{start=0;charShapeId=0},[pscustomobject]@{start=9;charShapeId=1});LineSegments=@()}
        $paragraph=Complete-HwpPortableParagraphModel $context
        $paragraph.charShapeRuns[1].textStart | Should Be 1
        $paragraph.charShapeRuns[1].start | Should Be 9
    }
}
