Set-StrictMode -Version Latest

$executionModulePath = Join-Path $PSScriptRoot 'HwpExecution.psm1'
Import-Module $executionModulePath -Force -Global

function Get-HwpBackendCapability {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Id,

        [Parameter(Mandatory)]
        [bool]$Available,

        [Parameter(Mandatory)]
        [string[]]$Formats,

        [Parameter(Mandatory)]
        [string[]]$Operations,

        [Parameter(Mandatory)]
        [bool]$RequiresGui,

        [Parameter(Mandatory)]
        [ValidateSet('none', 'separate-session', 'current-session')]
        [string]$Isolation,

        [Parameter(Mandatory)]
        [string]$Reason
    )

    [pscustomobject][ordered]@{
        id = $Id
        available = $Available
        formats = @($Formats)
        operations = @($Operations)
        requiresGui = $RequiresGui
        isolation = $Isolation
        reason = $Reason
    }
}

function Get-HwpCapabilitySnapshot {
    [CmdletBinding()]
    param(
        [object]$ExecutionContext = (New-HwpExecutionContext),
        [scriptblock]$NativeRegistrationProbe,
        [scriptblock]$PortableBackendProbe,
        [scriptblock]$IsolatedWorkerProbe
    )

    if (-not (Test-HwpExecutionContext $ExecutionContext)) {
        throw '유효한 HWP 실행 컨텍스트가 필요합니다.'
    }

    if (-not $NativeRegistrationProbe) {
        $NativeRegistrationProbe = {
            if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { return $false }

            $null -ne [type]::GetTypeFromProgID('HWPFrame.HwpObject.2', $false) -or
                $null -ne [type]::GetTypeFromProgID('HWPFrame.HwpObject', $false)
        }
    }

    if (-not $PortableBackendProbe) {
        $portableBackendPath = Join-Path $PSScriptRoot 'HwpPortable.psm1'
        $compoundReaderPath = Join-Path $PSScriptRoot 'HwpCompoundFile.cs'
        $PortableBackendProbe = {
            (Test-Path -LiteralPath $portableBackendPath -PathType Leaf) -and
                (Test-Path -LiteralPath $compoundReaderPath -PathType Leaf)
        }.GetNewClosure()
    }

    if (-not $IsolatedWorkerProbe) {
        $IsolatedWorkerProbe = { $false }
    }

    $backends = @(
        (Get-HwpBackendCapability -Id 'hwpx-direct' -Available $true -Formats @('HWPX-ZIP') -Operations @('inspect', 'generate', 'edit-hwpx', 'preview') -RequiresGui $false -Isolation 'none' -Reason 'HWPX ZIP/XML direct inspection and generation are built in; Hancom is not used for content writing.')
        (Get-HwpBackendCapability -Id 'hwp-portable' -Available ([bool](& $PortableBackendProbe)) -Formats @('HWP-BINARY') -Operations @('inspect') -RequiresGui $false -Isolation 'none' -Reason 'Built-in read-only HWP 5.x inspection uses a managed compound-file reader and does not require Hancom.')
        (Get-HwpBackendCapability -Id 'hancom-isolated' -Available ([bool](& $IsolatedWorkerProbe)) -Formats @('HWP-BINARY') -Operations @('inspect', 'generate', 'apply', 'batch', 'verify', 'export') -RequiresGui $true -Isolation 'separate-session' -Reason 'Isolated native worker support will be wired in without using local COM fallback.')
        (Get-HwpBackendCapability -Id 'hancom-interactive' -Available ([bool](& $NativeRegistrationProbe)) -Formats @('HWP-BINARY') -Operations @('inspect', 'generate', 'apply', 'batch', 'verify', 'export') -RequiresGui $true -Isolation 'current-session' -Reason 'Interactive Hancom automation depends on local COM registration only.')
    )

    [pscustomobject][ordered]@{
        schemaVersion = '1.0'
        skillVersion = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../version.json') -Raw -Encoding UTF8 | ConvertFrom-Json).version
        inputConversion = [pscustomobject]@{
            command = 'convert-hwpx'
            engine = 'HwpForge 0.16.11'
            bundled = (Test-Path -LiteralPath (Join-Path $PSScriptRoot '../../vendor/hwpforge/manifest.json') -PathType Leaf)
            # Kept for clients of schema 1.0; this applies to the Python fallback.
            requiresCPython = '3.9+'
            requiresCPythonForFallback = '3.9+'
            nativePlatforms = @('windows-x64','macos-x64','macos-arm64')
            runtimeCheckedOnConversion = $true
            requiresHancom = $false
            reference = 'references/hwp-input-conversion.md'
        }
        pdfConversion = [pscustomobject]@{
            command='convert-pdf';modes=@('auto','stored-layout','reflow')
            directEngine='HwpForge 0.16.11';storedLayoutRequiresCPython='3.9+'
            reflowRuntime='Windows Edge/Chrome/Chromium';requiresHancom=$false
            nativeLayoutVerified=$false;reference='references/pdf-conversion.md'
        }
        finalConversion = [pscustomobject]@{
            available = $false
            reason = 'No isolated HWP converter is bundled; HWPX is preserved and local Hancom is never started.'
        }
        executionMode = [string]$ExecutionContext.Mode
        backends = @($backends)
        authoring = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../references/authoring-capabilities.json') -Raw -Encoding UTF8 | ConvertFrom-Json)
    }
}

Export-ModuleMember -Function @(
    'Get-HwpBackendCapability',
    'Get-HwpCapabilitySnapshot'
)
