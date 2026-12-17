# Exercise real package reading and address resolution for master pages.
Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpGenerate.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpInspect.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpHwpxScopedEdit.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpPdfConvert.psm1') -Force
Add-Type -AssemblyName System.IO.Compression.FileSystem

function Set-TestMasterPage($Path,$Mode) {
    $zip=[IO.Compression.ZipFile]::Open($Path,'Update')
    try {
        $hp='http://www.hancom.co.kr/hwpml/2011/paragraph'
        $opf='http://www.idpf.org/2007/opf/'
        $utf8=[Text.UTF8Encoding]::new($false)
        foreach ($part in 'Contents/content.hpf','Contents/section0.xml','Contents/section1.xml') {
            $entry=$zip.GetEntry($part)
            $reader=[IO.StreamReader]::new($entry.Open())
            try { $xml=[xml]$reader.ReadToEnd() } finally { $reader.Dispose() }
            if ($part.EndsWith('.hpf')) {
                $manifest=$xml.SelectSingleNode('//*[local-name()="manifest"]')
                $ids=@('paper')
                if ($Mode -eq 'alias') { $ids+='other' }
                foreach ($id in $ids) {
                    $item=$xml.CreateElement('opf','item',$opf)
                    $item.SetAttribute('id',$id)
                    $item.SetAttribute('href','Contents/sheet.xml')
                    $item.SetAttribute('media-type','application/xml')
                    $null=$manifest.AppendChild($item)
                }
            } elseif ($Mode -ne 'orphan' -and ($part.EndsWith('0.xml') -or $Mode -eq 'shared')) {
                $sec=$xml.SelectSingleNode('//*[local-name()="secPr"]')
                $ref=$xml.CreateElement('hp','masterPage',$hp)
                $ref.SetAttribute('idRef',$(if ($Mode -eq 'missing') {'bad'}else{'paper'}))
                $sec.SetAttribute('masterPageCnt',$(if ($Mode -eq 'count') {'0'}else{'1'}))
                $null=$sec.AppendChild($ref)
                if ($Mode -eq 'grid') {
                    $grid=$sec.SelectSingleNode("*[local-name()='grid']")
                    $grid.SetAttribute('wonggojiFormat','1')
                    $grid.SetAttribute('lineGrid','3000')
                    $grid.SetAttribute('charGrid','2400')
                }
            }
            $entry.Delete()
            $writer=[IO.StreamWriter]::new($zip.CreateEntry($part).Open(),$utf8)
            try { $writer.Write($xml.OuterXml) } finally { $writer.Dispose() }
        }
        $master='<masterPage xmlns:hp="'+$hp+'" id="paper" type="OPTIONAL_PAGE" pageNumber="2" pageDuplicate="0" pageFront="0"><hp:subList textWidth="44000" textHeight="66000"><hp:p paraPrIDRef="0" styleIDRef="0"><hp:run charPrIDRef="0"><hp:t>COVER</hp:t></hp:run></hp:p></hp:subList></masterPage>'
        if ($Mode -eq 'root') { $master=$master.Replace('id="paper"','id="decoy"') }
        if ($Mode -eq 'foreign') { $master=$master.Replace('<masterPage ','<masterPage xmlns="urn:other" ') }
        $writer=[IO.StreamWriter]::new($zip.CreateEntry('Contents/sheet.xml').Open(),$utf8)
        try { $writer.Write($master) } finally { $writer.Dispose() }
    } finally { $zip.Dispose() }
}

Describe 'Referenced HWPX masters stay separate from body sections' {
    BeforeEach {
        $script:paperSource=Join-Path $TestDrive ([guid]::NewGuid().ToString('N')+'.hwpx')
        $script:paperOutput=Join-Path $TestDrive ([guid]::NewGuid().ToString('N')+'.hwpx')
        $spec='{"version":"2.0","sections":[{"content":[{"type":"paragraph","text":"COVER"}]},{"content":[{"type":"paragraph","text":"B"}]}]}'|ConvertFrom-Json
        (Invoke-HwpGenerate -NewDocument -Plan $spec -OutputPath $paperSource).Status | Should Be 'PASS_WITH_WARNINGS'
    }
    It 'changes the chosen master run without touching identical body text' {
        Set-TestMasterPage $paperSource 'normal'
        $doc=Get-HwpInspection $paperSource
        $doc.Status | Should Be 'PASS_WITH_WARNINGS'
        $doc.Sections.Count | Should Be 2
        $doc.Sections[0].grid[0].wonggojiFormat | Should Be $false
        $doc.Sections[0].masterPageIds[0] | Should Be 'paper'
        $doc.MasterPages.Count | Should Be 1
        $m=$doc.MasterPages[0]
        $m.pageNumber | Should Be 2
        $m.type | Should Be 'OPTIONAL_PAGE'
        $m.text | Should Be 'COVER'
        $doc.text | Should Match 'COVER'
        $addr=$m.paragraphs[0].charShapeRuns[0].address
        $addr.part | Should Be 'Contents/sheet.xml'
        $plan=@{version='2.0';operations=@(@{type='replace-run-text';address=$addr;expectedText='COVER';text='PAGE'})}
        (Invoke-HwpxScopedEdit -LiteralPath $paperSource -OutputPath $paperOutput -Plan $plan).Status | Should Be 'PASS_WITH_WARNINGS'
        $out=Get-HwpInspection $paperOutput
        $out.MasterPages[0].text | Should Be 'PAGE'
        $out.Text | Should Be $doc.Text
        $out.Sections.Count | Should Be 2
        (Get-FileHash $paperSource).Hash | Should Be $doc.sha256
    }
    It 'protects paper geometry only in the section that owns a manuscript grid' {
        Set-TestMasterPage $paperSource 'grid'
        $page=@{type='set-page';sectionIndex=0;orientation='LANDSCAPE'}
        $plan=@{version='2.0';operations=@($page)}
        $blocked=Invoke-HwpxScopedEdit -LiteralPath $paperSource -OutputPath $paperOutput -Plan $plan
        $blocked.Status | Should Be 'BLOCKED'
        ($blocked.Errors -join ' ') | Should Match 'manuscript master grid'
        (Test-Path $paperOutput) | Should Be $false
        $page.sectionIndex=1
        (Invoke-HwpxScopedEdit -LiteralPath $paperSource -OutputPath $paperOutput -Plan $plan).Status | Should Be 'PASS_WITH_WARNINGS'
        (Get-HwpInspection $paperOutput).MasterPages[0].text | Should Be 'COVER'
    }
    It 'does not silently drop the master in a <mode> PDF' -TestCases @('stored-layout','reflow','auto' | ForEach-Object { @{mode=$_} }) {
        param($mode)
        Set-TestMasterPage $paperSource 'normal'
        $pdf=Export-HwpxPdf -LiteralPath $paperSource -OutputPath "$paperOutput.pdf" -PdfMode $mode
        $pdf.Status | Should Be 'BLOCKED'
        ($pdf.Errors -join ' ') | Should Match '바탕쪽'
        $pdf.Data.SourcePreserved | Should Be $true
        (Test-Path -LiteralPath "$paperOutput.pdf") | Should Be $false
    }
    It 'rejects a forged run address for a <mode> master' -TestCases @(@{mode='orphan'},@{mode='shared'}) {
        param($mode)
        Set-TestMasterPage $paperSource $mode
        $doc=Get-HwpInspection $paperSource
        $doc.Status | Should Be 'PASS_WITH_WARNINGS'
        if ($mode -eq 'shared') {
            $doc.MasterPages[0].sectionIndexes.Count | Should Be 2
            $doc.MasterPages[0].paragraphs[0].charShapeRuns[0].address | Should BeNullOrEmpty
        } else { $doc.MasterPages.Count | Should Be 0 }
        $addr=@{version='1.0';sourceSha256=$doc.sha256;part='Contents/sheet.xml';kind='run';path=@(0,0,0)}
        $plan=@{version='2.0';operations=@(@{type='replace-run-text';address=$addr;expectedText='COVER';text='DECOY'})}
        (Invoke-HwpxScopedEdit -LiteralPath $paperSource -OutputPath $paperOutput -Plan $plan).Status | Should Be 'BLOCKED'
        (Test-Path $paperOutput) | Should Be $false
    }
    It 'rejects a broken master <mode> before any edit' -TestCases @('count','missing','root','foreign','alias' | ForEach-Object { @{mode=$_} }) {
        param($mode)
        Set-TestMasterPage $paperSource $mode
        (Get-HwpInspection $paperSource).Status | Should Be 'BLOCKED'
        (Test-Path $paperOutput) | Should Be $false
    }
}
