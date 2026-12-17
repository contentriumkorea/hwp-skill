[CmdletBinding()]
param(
    [ValidateSet('Static','Portable','Native','All')]
    [string]$Suite = 'Static',
    [switch]$AllowInteractiveNative
)

$allTests = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.Tests.ps1' -File)
$nativeTests = @($allTests | Where-Object Name -Like '*.Integration.Tests.ps1')
$staticTests = @($allTests | Where-Object Name -NotLike '*.Integration.Tests.ps1')
$portableNames = @(
    'CliPerformance.Tests.ps1',
    'PortableCompoundFile.Tests.ps1', 'TableStructure.Tests.ps1', 'HwpInputConversion.Tests.ps1', 'HwpInputConversionSafety.Tests.ps1', 'HwpInputFixture.Tests.ps1',
    'HwpFormulaAudit.Tests.ps1', 'HwpImageAudit.Tests.ps1', 'HwpClickHereAudit.Tests.ps1', 'HwpHyperlinkAudit.Tests.ps1', 'HwpMultiHyperlink.Tests.ps1', 'HwpPageNumberAudit.Tests.ps1', 'HwpHeaderFooterAudit.Tests.ps1', 'HwpColumnAudit.Tests.ps1', 'HwpFormPreservation.Tests.ps1', 'HwpHyphenAudit.Tests.ps1', 'HwpNativeWorkerStaging.Tests.ps1', 'HwpInputParaUnits.Tests.ps1',
    'Inspect.Tests.ps1', 'AuthoringPlan.Tests.ps1', 'AuthoringPlanSafety.Tests.ps1',
    'HwpxGenerate.Tests.ps1', 'HwpxPortraitSpacingRegression.Tests.ps1',
    'HwpxEditableSpacing.Tests.ps1', 'HwpxAddressing.Tests.ps1',
    'HwpxScopedEdit.Tests.ps1', 'HwpxPreview.Tests.ps1', 'HwpxSpine.Tests.ps1',
    'HwpxPdfConvert.Tests.ps1',
    'HwpxPromotionGate.Tests.ps1', 'HwpxAuthoringVerify.Tests.ps1',
    'FinalConversionSafety.Tests.ps1', 'FinalImageCorrespondence.Tests.ps1', 'UpgradeCli.Tests.ps1', 'Distribution.Tests.ps1'
)

if ($Suite -in @('Native', 'All') -and -not $AllowInteractiveNative) {
    Write-Error '네이티브 시험은 -AllowInteractiveNative의 명시적 승인이 필요합니다.'
    exit 2
}

$selected = switch ($Suite) {
    'Static' { $staticTests }
    'Portable' { @($allTests | Where-Object { $_.Name -in $portableNames -or $_.Name -like 'Hwpx*.Tests.ps1' }) }
    'Native' { $nativeTests }
    default { $allTests }
}

if ($selected.Count -eq 0) {
    Write-Error "실행할 $Suite 시험을 찾지 못했습니다."
    exit 1
}

$result = Invoke-Pester -Script @($selected.FullName) -PassThru
if ($result.FailedCount -gt 0) {
    exit 1
}

exit 0
