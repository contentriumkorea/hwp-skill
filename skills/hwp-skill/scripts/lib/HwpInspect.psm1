Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'HwpCommon.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'HwpExecution.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'HwpCapabilities.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'HwpBackendRouter.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'HwpSession.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'HwpPortable.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'HwpTables.psm1') -ErrorAction Stop

. (Join-Path $PSScriptRoot 'HwpMasterPages.ps1')
. (Join-Path $PSScriptRoot 'HwpHwpxFormObject.ps1')

function New-HwpInspectionRecord {
    [CmdletBinding()]
    param(
        [ValidateSet('PASS','PASS_WITH_WARNINGS','BLOCKED','FAILED')]
        [string]$Status,
        [string]$Path,
        [string]$Sha256 = '',
        [string]$DetectedKind = 'UNKNOWN',
        [string]$Text = '',
        [object]$Fields = ([pscustomobject]@{}),
        [object[]]$Controls = @(),
        [object[]]$Tables = @(),
        [object]$Resources = ([pscustomobject]@{ fonts = @(); borderFills = @(); charShapes = @(); paraShapes = @() }),
        [object[]]$Paragraphs = @(),
        [object[]]$Sections = @(),
        [object[]]$MasterPages = @(),
        [object]$Layout = ([pscustomobject]@{
            source = 'UNAVAILABLE'
            storedLineLayoutAvailable = $false
            lineSegmentCount = 0
            pageCountSource = 'UNAVAILABLE'
            exactRenderingVerified = $false
        }),
        [int]$PageCount = 0,
        [string[]]$Warnings = @(),
        [string[]]$Errors = @(),
        [string]$HancomVersion = ''
    )

    [pscustomobject][ordered]@{
        status = $Status
        path = $Path
        sha256 = $Sha256
        detectedKind = $DetectedKind
        text = $Text
        fields = $Fields
        controls = @($Controls)
        tables = @($Tables)
        resources = $Resources
        paragraphs = @($Paragraphs)
        sections = @($Sections)
        masterPages = @($MasterPages)
        layout = $Layout
        pageCount = $PageCount
        warnings = @($Warnings)
        errors = @($Errors)
        hancomVersion = $HancomVersion
    }
}

function Open-HwpDocumentReadOnly {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [object]$Session,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$LiteralPath,

        [AllowNull()]
        [scriptblock]$SecurityModuleReader = $null
    )

    $format = Get-HwpFileKind -LiteralPath $LiteralPath
    if (-not $format.ExtensionMatches) {
        return New-HwpResult -Status BLOCKED -Command open-read-only -Data $format -Errors @(
            '확장자와 실제 파일 형식이 다릅니다.'
        )
    }

    $security = if ($null -ne $SecurityModuleReader) {
        Register-HwpSecurityModules -Session $Session -SecurityModuleReader $SecurityModuleReader
    }
    else {
        Register-HwpSecurityModules -Session $Session
    }
    if ($security.Status -eq 'BLOCKED' -or $security.Status -eq 'FAILED') {
        return New-HwpResult -Status BLOCKED -Command open-read-only -Data ([pscustomobject]@{
            Path = $format.Path
            FileKind = $format
            Security = $security.Data
        }) -Warnings @($security.Warnings) -Errors @($security.Errors)
    }

    $openArgument = 'lock:false;suspendpassword:true;forceopen:true;versionwarning:false'
    try {
        $opened = [bool]$Session.Hwp.Open($format.Path, '', $openArgument)
    }
    catch {
        return New-HwpResult -Status FAILED -Command open-read-only -Data $format -Errors @(
            "한컴오피스 문서 열기 중 오류가 발생했습니다: $($_.Exception.Message)"
        )
    }

    if (-not $opened) {
        return New-HwpResult -Status BLOCKED -Command open-read-only -Data $format -Errors @(
            '한컴오피스가 문서를 열지 못했습니다. 암호, 손상 또는 보호 제한을 확인하십시오.'
        )
    }

    New-HwpResult -Status $security.Status -Command open-read-only -Data ([pscustomobject]@{
        Path = $format.Path
        FileKind = $format
        OpenArgument = $openArgument
        Security = $security.Data
    }) -Warnings @($security.Warnings)
}

function Open-HwpDocumentFromMemory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [object]$Session,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$LiteralPath,

        [ValidateRange(8, 2147483647)]
        [long]$MaximumFileBytes = 134217728
    )

    $format = Get-HwpFileKind -LiteralPath $LiteralPath
    if (-not $format.ExtensionMatches -or $format.DetectedKind -ne 'HWP-BINARY') {
        return New-HwpResult -Status BLOCKED -Command open-memory -Data $format -Errors @(
            '메모리 열기는 실제 형식이 HWP 바이너리인 HWP 또는 HWT에만 사용할 수 있습니다.'
        )
    }
    $fileLength = (Get-Item -LiteralPath $format.Path -ErrorAction Stop).Length
    if ($fileLength -gt $MaximumFileBytes) {
        return New-HwpResult -Status BLOCKED -Command open-memory -Data ([pscustomobject]@{
            Path = $format.Path
            FileKind = $format
            ByteLength = [long]$fileLength
            MaximumFileBytes = [long]$MaximumFileBytes
        }) -Errors @("HWP/HWT 파일 크기가 메모리 처리 안전 한도 $MaximumFileBytes 바이트를 초과했습니다.")
    }

    try {
        $bytes = [IO.File]::ReadAllBytes($format.Path)
        $base64 = [Convert]::ToBase64String($bytes)
        $loaded = [int]$Session.Hwp.SetTextFile($base64, 'HWP', '')
    }
    catch {
        return New-HwpResult -Status FAILED -Command open-memory -Data $format -Errors @(
            "한컴 메모리 문서 로드 중 오류가 발생했습니다: $($_.Exception.Message)"
        )
    }

    if ($loaded -le 0) {
        return New-HwpResult -Status BLOCKED -Command open-memory -Data $format -Errors @(
            '한컴오피스가 HWP 메모리 문서를 불러오지 못했습니다. 암호, DRM, 서명 또는 손상 여부를 확인하십시오.'
        )
    }

    New-HwpResult -Status PASS -Command open-memory -Data ([pscustomobject]@{
        Path = $format.Path
        FileKind = $format
        ByteLength = $bytes.Length
        DiskAccessByHancom = $false
    })
}

function Get-HwpPlainText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [object]$Session
    )

    [string]$Session.Hwp.GetTextFile('UNICODE', '')
}

function Get-HwpFieldMap {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [object]$Session
    )

    $map = [ordered]@{}
    $rawList = [string]$Session.Hwp.GetFieldList(0, 0)
    if ([string]::IsNullOrEmpty($rawList)) {
        return [pscustomobject]$map
    }

    $names = $rawList -split [char]2
    foreach ($name in $names) {
        if ([string]::IsNullOrWhiteSpace($name) -or $map.Contains($name)) {
            continue
        }
        $map[$name] = [string]$Session.Hwp.GetFieldText($name)
    }

    [pscustomobject]$map
}

function Get-HwpControlInventory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [object]$Session,

        [ValidateRange(1, 100000)]
        [int]$MaximumControls = 10000
    )

    $visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $control = $Session.Hwp.HeadCtrl
    $index = 0
    while ($null -ne $control) {
        if ($index -ge $MaximumControls) {
            throw "컨트롤 수가 안전 한도 $MaximumControls 개를 초과했습니다."
        }

        $instanceId = try {
            [string]$control.GetCtrlInstID()
        }
        catch {
            ''
        }
        $identity = if ([string]::IsNullOrWhiteSpace($instanceId)) {
            'runtime:{0}' -f [Runtime.CompilerServices.RuntimeHelpers]::GetHashCode($control)
        }
        else {
            'instance:{0}' -f $instanceId
        }
        if (-not $visited.Add($identity)) {
            break
        }

        $ctrlId = try { [string]$control.CtrlID } catch { '' }
        $userDesc = try { [string]$control.UserDesc } catch { '' }
        [pscustomobject]@{
            index = $index
            ctrlId = $ctrlId
            userDesc = $userDesc
            instanceId = $instanceId
        }

        $control = try { $control.Next } catch { $null }
        $index++
    }
}

function Test-HwpxEntryPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$EntryName
    )

    if ($EntryName.Contains('\')) {
        return $false
    }
    if ([IO.Path]::IsPathRooted($EntryName) -or $EntryName.Contains(':')) {
        return $false
    }

    foreach ($part in $EntryName.Split('/')) {
        if ($part -eq '..' -or $part -eq '.') {
            return $false
        }
    }

    $true
}

function Read-HwpxXmlEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [object]$Entry,

        [ValidateRange(1, 268435456)]
        [long]$MaximumCharacters = 67108864
    )

    if ([long]$Entry.Length -gt $MaximumCharacters) {
        throw "HWPX XML 항목이 안전 한도를 초과했습니다: $($Entry.FullName)"
    }

    $settings = [Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $settings.MaxCharactersInDocument = $MaximumCharacters
    $settings.IgnoreComments = $true

    $stream = $Entry.Open()
    try {
        $reader = [Xml.XmlReader]::Create($stream, $settings)
        try {
            $document = [Xml.XmlDocument]::new()
            $document.XmlResolver = $null
            # Whitespace-only hp:t nodes are document content, not XML layout.
            # The text walker excludes indentation outside paragraph text nodes.
            $document.PreserveWhitespace = $true
            $document.Load($reader)
            $document
        }
        finally {
            $reader.Dispose()
        }
    }
    finally {
        $stream.Dispose()
    }
}

function Get-HwpxNodeAttribute {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [Xml.XmlNode]$Node,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$LocalName
    )

    foreach ($attribute in @($Node.Attributes)) {
        if ($attribute.NamespaceURI -ceq '' -and [string]::Equals($attribute.LocalName, $LocalName, [StringComparison]::OrdinalIgnoreCase)) {
            return [string]$attribute.Value
        }
    }
    ''
}

function Get-HwpxNodeIntegerAttribute {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][Xml.XmlNode]$Node,
        [Parameter(Mandatory)][string]$LocalName,
        [int]$Default = 0
    )

    $raw = Get-HwpxNodeAttribute -Node $Node -LocalName $LocalName
    if ([string]::IsNullOrWhiteSpace($raw)) { return $Default }
    $value = 0
    if (-not [int]::TryParse($raw, [Globalization.NumberStyles]::Integer,
            [Globalization.CultureInfo]::InvariantCulture, [ref]$value)) {
        throw [Xml.XmlException]::new("HWPX $LocalName 속성이 정수가 아닙니다: $raw")
    }
    $value
}

function Get-HwpxNodeBooleanAttribute {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][Xml.XmlNode]$Node,
        [Parameter(Mandatory)][string]$LocalName,
        [bool]$Default = $false
    )

    $raw = Get-HwpxNodeAttribute -Node $Node -LocalName $LocalName
    if ([string]::IsNullOrWhiteSpace($raw)) { return $Default }
    switch ($raw.Trim().ToLowerInvariant()) {
        { $_ -in @('1', 'true', 'yes') } { return $true }
        { $_ -in @('0', 'false', 'no') } { return $false }
        default { throw [Xml.XmlException]::new("HWPX $LocalName 속성이 참/거짓 값이 아닙니다: $raw") }
    }
}

function Get-HwpxTextToken {
    param([Parameter(Mandatory)][Xml.XmlNode]$Node, [AllowNull()][Xml.XmlNode]$Paragraph=$null)

    $insideText=$false
    if ($Node.NodeType -eq [Xml.XmlNodeType]::Element) {
        switch ($Node.LocalName) {
            'lineBreak' {$value="`n"}
            'tab' {$value="`t"}
            'nbSpace' {$value=' '}
            'fwSpace' {$value=' '}
            'hypen' {$value='-'}
            default {return $null}
        }
        # Also read older generated files where separators were siblings of t.
        $insideText=$true
    } elseif ($Node.NodeType -in @([Xml.XmlNodeType]::Text, [Xml.XmlNodeType]::CDATA,
            [Xml.XmlNodeType]::SignificantWhitespace, [Xml.XmlNodeType]::Whitespace)) {
        $value=[string]$Node.Value
    } else {return $null}

    $ancestor=$Node.ParentNode
    while ($null -ne $ancestor) {
        if ($ancestor.LocalName -eq 'p') {
            if ($null -ne $Paragraph -and -not [object]::ReferenceEquals($ancestor,$Paragraph)) {return $null}
            if ($insideText) {return $value}
            return $null
        }
        # Text in a nested paragraph is inspected as its own paragraph; control
        # metadata or object text must not become text of the enclosing run.
        if ($ancestor.LocalName -in @('ctrl','fieldBegin','fieldEnd','secPr','subList','drawText',
                'tbl','pic','equation','footNote','endNote','header','footer','rect','ellipse','line',
                'edit','btn','radioBtn','checkBtn','comboBox','listBox','scrollBar')) {return $null}
        if ($ancestor.LocalName -eq 't') {$insideText=$true}
        $ancestor=$ancestor.ParentNode
    }
    return $null
}

function Get-HwpxInlineText {
    param([Parameter(Mandatory)][Xml.XmlNode]$Root, [Parameter(Mandatory)][Xml.XmlNode]$Paragraph)
    $text=[Text.StringBuilder]::new()
    # XPath unions are in DOM order. Consume leaf text/CDATA once, never a t's
    # InnerText followed by its descendants (which duplicates/reorders content).
    foreach ($node in $Root.SelectNodes(".//text() | .//*[local-name()='lineBreak' or local-name()='tab' or local-name()='nbSpace' or local-name()='fwSpace' or local-name()='hypen']")) {
        $token=Get-HwpxTextToken -Node $node -Paragraph $Paragraph
        if ($null -ne $token) {$null=$text.Append($token)}
    }
    $text.ToString()
}

function Get-HwpxParagraphText {
    [CmdletBinding()]
    param([Parameter(Mandatory)][Xml.XmlNode]$Paragraph)
    Get-HwpxInlineText -Root $Paragraph -Paragraph $Paragraph
}

function New-HwpxMeasurement {
    param([Parameter(Mandatory)][long]$Raw, [ValidateSet(1,2)][int]$StorageScale=1)
    [pscustomobject][ordered]@{
        raw = $Raw
        point = [Math]::Round($Raw / (100.0*$StorageScale), 4)
        millimeter = [Math]::Round($Raw / (283.4645669*$StorageScale), 4)
    }
}

function Get-HwpxParagraphSpacingNode {
    param([Xml.XmlNode]$Paragraph, [ValidateSet('margin','lineSpacing')][string]$Name)
    $hp='http://www.hancom.co.kr/hwpml/2011/paragraph'
    $hh='http://www.hancom.co.kr/hwpml/2011/head'
    $modern='http://www.hancom.co.kr/hwpml/2016/HwpUnitChar'
    $switch="./*[local-name()='switch' and namespace-uri()='$hp']"
    $child="*[local-name()='$Name' and namespace-uri()='$hh']"
    $node=$Paragraph.SelectSingleNode("$switch/*[local-name()='case' and namespace-uri()='$hp' and @*[local-name()='required-namespace' and .='$modern']]/$child")
    if ($null -ne $node) {return [pscustomobject]@{Node=$node;StorageScale=1}}
    $node=$Paragraph.SelectSingleNode("$switch/*[local-name()='default' and namespace-uri()='$hp']/$child")
    if ($null -eq $node) {$node=$Paragraph.SelectSingleNode("./$child")}
    # Before HwpUnitChar, paragraph lengths used twice the modern HWPUNIT value.
    # Raw remains unchanged; only the physical point/mm interpretation is scaled.
    return [pscustomobject]@{Node=$node;StorageScale=2}
}

function Get-HwpxBorderWidthMillimeter {
    param([Parameter(Mandatory)][string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    $match = [regex]::Match($Value, '^\s*(?<number>[0-9]+(?:\.[0-9]+)?)\s*mm\s*$', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if (-not $match.Success) { return $null }
    [double]::Parse($match.Groups['number'].Value, [Globalization.CultureInfo]::InvariantCulture)
}

function Get-HwpxHeaderResources {
    [CmdletBinding()]
    param([Parameter(Mandatory)][Xml.XmlDocument]$Document)

    $fonts = [Collections.Generic.List[object]]::new()
    $fontNameMap = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($fontFace in @($Document.SelectNodes("//*[local-name()='fontface']"))) {
        $language = Get-HwpxNodeAttribute -Node $fontFace -LocalName 'lang'
        foreach ($fontNode in @($fontFace.SelectNodes("./*[local-name()='font']"))) {
            $fontId = Get-HwpxNodeIntegerAttribute -Node $fontNode -LocalName 'id'
            $fontName = Get-HwpxNodeAttribute -Node $fontNode -LocalName 'face'
            $typeInfoNode = $fontNode.SelectSingleNode("./*[local-name()='typeInfo']")
            $font = [pscustomobject][ordered]@{
                index = $fonts.Count
                id = $fontId
                language = $language
                name = $fontName
                type = Get-HwpxNodeAttribute -Node $fontNode -LocalName 'type'
                isEmbedded = Get-HwpxNodeBooleanAttribute -Node $fontNode -LocalName 'isEmbedded'
                alternateFont = $null
                defaultFont = ''
                typeInfo = if ($null -eq $typeInfoNode) { $null } else {
                    [pscustomobject][ordered]@{
                        family = Get-HwpxNodeAttribute -Node $typeInfoNode -LocalName 'familyType'
                        weight = Get-HwpxNodeIntegerAttribute -Node $typeInfoNode -LocalName 'weight'
                        proportion = Get-HwpxNodeIntegerAttribute -Node $typeInfoNode -LocalName 'proportion'
                        contrast = Get-HwpxNodeIntegerAttribute -Node $typeInfoNode -LocalName 'contrast'
                        strokeVariation = Get-HwpxNodeIntegerAttribute -Node $typeInfoNode -LocalName 'strokeVariation'
                        armStyle = Get-HwpxNodeIntegerAttribute -Node $typeInfoNode -LocalName 'armStyle'
                        letterform = Get-HwpxNodeIntegerAttribute -Node $typeInfoNode -LocalName 'letterform'
                        midline = Get-HwpxNodeIntegerAttribute -Node $typeInfoNode -LocalName 'midline'
                        xHeight = Get-HwpxNodeIntegerAttribute -Node $typeInfoNode -LocalName 'xHeight'
                    }
                }
            }
            $fonts.Add($font)
            $fontNameMap['{0}:{1}' -f $language, $fontId] = $fontName
        }
    }

    $borderFills = [Collections.Generic.List[object]]::new()
    foreach ($fillNode in @($Document.SelectNodes("//*[local-name()='borderFill']"))) {
        $borders = [ordered]@{}
        foreach ($side in @('Left', 'Right', 'Top', 'Bottom')) {
            $sideNode = $fillNode.SelectSingleNode("./*[local-name()='$($side.ToLowerInvariant())Border']")
            $borders[$side] = if ($null -eq $sideNode) { $null } else {
                $widthText = Get-HwpxNodeAttribute -Node $sideNode -LocalName 'width'
                [pscustomobject][ordered]@{
                    typeCode = $null
                    type = Get-HwpxNodeAttribute -Node $sideNode -LocalName 'type'
                    widthCode = $null
                    widthMm = Get-HwpxBorderWidthMillimeter -Value $widthText
                    widthRaw = $widthText
                    colorRaw = $null
                    color = Get-HwpxNodeAttribute -Node $sideNode -LocalName 'color'
                }
            }
        }
        $brushes=$fillNode.SelectNodes("./*[local-name()='fillBrush']/*")
        $brushNode = $fillNode.SelectSingleNode("./*[local-name()='fillBrush']/*[local-name()='winBrush']")
        $grad=$fillNode.SelectSingleNode("./*[local-name()='fillBrush']/*[local-name()='gradation']")
        $imageBrush=$fillNode.SelectSingleNode("./*[local-name()='fillBrush']/*[local-name()='imgBrush']")
        $img=$fillNode.SelectSingleNode("./*[local-name()='fillBrush']/*[local-name()='imgBrush']/*[local-name()='img']")
        $diagonal=$fillNode.SelectSingleNode("./*[local-name()='diagonal']")
        $slash=$fillNode.SelectSingleNode("./*[local-name()='slash']")
        $backSlash=$fillNode.SelectSingleNode("./*[local-name()='backSlash']")
        $alphaNode=if($null -ne $brushNode){$brushNode}elseif($null -ne $grad){$grad}else{$img}
        $hatch=if($null -ne $brushNode){$brushNode.GetAttribute('hatchStyle')}else{''}
        $pattern=[Array]::IndexOf([string[]]@('HORIZONTAL','VERTICAL','SLASH','BACK_SLASH','CROSS','CROSS_DIAGONAL'),$hatch)
        if($hatch -and $pattern -lt 0){$pattern=-2}
        $faceColor = if ($null -eq $brushNode) { '' } else { Get-HwpxNodeAttribute -Node $brushNode -LocalName 'faceColor' }
        $borderFills.Add([pscustomobject][ordered]@{
            index = $borderFills.Count
            id = Get-HwpxNodeIntegerAttribute -Node $fillNode -LocalName 'id'
            attributesRaw = $null
            threeD = Get-HwpxNodeBooleanAttribute -Node $fillNode -LocalName 'threeD'
            shadow = Get-HwpxNodeBooleanAttribute -Node $fillNode -LocalName 'shadow'
            centerLine = (Get-HwpxNodeAttribute -Node $fillNode -LocalName 'centerLine') -ne 'NONE'
            slash = if($null -ne $slash){Get-HwpxElementProperties $slash}else{$null}
            backSlash = if($null -ne $backSlash){Get-HwpxElementProperties $backSlash}else{$null}
            diagonal = if($null -ne $diagonal){[pscustomobject]@{
                type = $diagonal.GetAttribute('type')
                widthMm = Get-HwpxBorderWidthMillimeter -Value $diagonal.GetAttribute('width')
                color = $diagonal.GetAttribute('color')
            }}else{$null}
            borders = [pscustomobject]$borders
            fill = [pscustomobject][ordered]@{
                typeRaw = $null
                alpha = if($null -ne $alphaNode){Get-HwpxNodeIntegerAttribute $alphaNode 'alpha'}else{0}
                brushCount = $brushes.Count
                types = @(if ($null -ne $brushNode -and ($hatch -or ($faceColor -and $faceColor -ine 'none'))) {'SOLID'}
                          if ($null -ne $grad){'GRADIENT'}
                          if ($null -ne $imageBrush){'IMAGE'})
                solid = if (-not $hatch -and ([string]::IsNullOrWhiteSpace($faceColor) -or $faceColor -eq 'none')) { $null } else {
                    [pscustomobject][ordered]@{
                        backgroundColorRaw = $null
                        backgroundColor = $faceColor
                        patternColorRaw = $null
                        patternColor = if ($null -eq $brushNode) { '' } else { Get-HwpxNodeAttribute -Node $brushNode -LocalName 'hatchColor' }
                        patternType = $pattern
                        hatchStyle = $hatch
                    }
                }
                gradient = if($null -eq $grad){$null}else{[pscustomobject][ordered]@{
                    type = $grad.GetAttribute('type')
                    angle = Get-HwpxNodeIntegerAttribute $grad 'angle'
                    centerX = Get-HwpxNodeIntegerAttribute $grad 'centerX'
                    centerY = Get-HwpxNodeIntegerAttribute $grad 'centerY'
                    blur = Get-HwpxNodeIntegerAttribute $grad 'step'
                    stepCenter = Get-HwpxNodeIntegerAttribute $grad 'stepCenter'
                    colorCount = Get-HwpxNodeIntegerAttribute $grad 'colorNum'
                    colors = @($grad.SelectNodes("./*[local-name()='color']")|ForEach-Object {$_.GetAttribute('value')})
                    positions = @($grad.SelectNodes("./*[local-name()='color'][@pos or @position]")|ForEach-Object {Get-HwpxElementProperties $_})
                    childCount = $grad.SelectNodes('*').Count
                }}
                image = if($null -eq $imageBrush){$null}else{[pscustomobject][ordered]@{
                    mode = $imageBrush.GetAttribute('mode')
                    source = if($null -ne $img){Get-HwpxElementProperties $img}else{$null}
                }}
            }
        })
    }

    $charShapes = [Collections.Generic.List[object]]::new()
    foreach ($shapeNode in @($Document.SelectNodes("//*[local-name()='charPr']"))) {
        $fontRefNode = $shapeNode.SelectSingleNode("./*[local-name()='fontRef']")
        $fontIds = [ordered]@{}
        $resolvedNames = [ordered]@{}
        $languageMap = [ordered]@{ Hangul='HANGUL'; Latin='LATIN'; Hanja='HANJA'; Japanese='JAPANESE'; Other='OTHER'; Symbol='SYMBOL'; User='USER' }
        foreach ($property in $languageMap.Keys) {
            $fontId = if ($null -eq $fontRefNode) { 0 } else { Get-HwpxNodeIntegerAttribute -Node $fontRefNode -LocalName $property }
            $fontIds[$property] = $fontId
            $key = '{0}:{1}' -f $languageMap[$property], $fontId
            $resolvedNames[$property] = if ($fontNameMap.ContainsKey($key)) { $fontNameMap[$key] } else { '' }
        }
        $fontSizeRaw = Get-HwpxNodeIntegerAttribute -Node $shapeNode -LocalName 'height'
        $charShapes.Add([pscustomobject][ordered]@{
            index = $charShapes.Count
            id = Get-HwpxNodeIntegerAttribute -Node $shapeNode -LocalName 'id'
            fontIds = [pscustomobject]$fontIds
            resolvedFontNames = [pscustomobject]$resolvedNames
            fontSizeRaw = $fontSizeRaw
            fontSizePt = [Math]::Round($fontSizeRaw / 100.0, 4)
            attributesRaw = $null
            attributes = [pscustomobject][ordered]@{
                italic = $null -ne $shapeNode.SelectSingleNode("./*[local-name()='italic']")
                bold = $null -ne $shapeNode.SelectSingleNode("./*[local-name()='bold']")
                underlineTypeCode = $null
                underlineShapeCode = $null
                outlineCode = $null
                shadowCode = $null
                emboss = $null -ne $shapeNode.SelectSingleNode("./*[local-name()='emboss']")
                engrave = $null -ne $shapeNode.SelectSingleNode("./*[local-name()='engrave']")
                superscript = $null -ne $shapeNode.SelectSingleNode("./*[local-name()='supscript']")
                subscript = $null -ne $shapeNode.SelectSingleNode("./*[local-name()='subscript']")
                useFontSpace = Get-HwpxNodeBooleanAttribute -Node $shapeNode -LocalName 'useFontSpace'
                kerning = Get-HwpxNodeBooleanAttribute -Node $shapeNode -LocalName 'useKerning'
            }
            textColorRaw = $null
            textColor = Get-HwpxNodeAttribute -Node $shapeNode -LocalName 'textColor'
            shadeColorRaw = $null
            shadeColor = Get-HwpxNodeAttribute -Node $shapeNode -LocalName 'shadeColor'
            borderFillId = Get-HwpxNodeIntegerAttribute -Node $shapeNode -LocalName 'borderFillIDRef'
            # Keep HWPX enums and per-language values without inventing binary codes.
            properties = Get-HwpxElementProperties -Node $shapeNode -PreserveXml
        })
    }

    $paraShapes = [Collections.Generic.List[object]]::new()
    foreach ($shapeNode in @($Document.SelectNodes("//*[local-name()='paraPr']"))) {
        $alignNode = $shapeNode.SelectSingleNode("./*[local-name()='align']")
        $marginInfo = Get-HwpxParagraphSpacingNode $shapeNode 'margin'
        $spacingInfo = Get-HwpxParagraphSpacingNode $shapeNode 'lineSpacing'
        $marginNode = $marginInfo.Node
        $lineSpacingNode = $spacingInfo.Node
        $borderNode = $shapeNode.SelectSingleNode("./*[local-name()='border']")
        $marginValues = [ordered]@{ left=0; right=0; before=0; after=0; indent=0 }
        if ($null -ne $marginNode) {
            foreach ($pair in @(@('left','left'), @('right','right'), @('prev','before'), @('next','after'), @('intent','indent'))) {
                $valueNode = $marginNode.SelectSingleNode("./*[local-name()='$($pair[0])']")
                if ($null -ne $valueNode) { $marginValues[$pair[1]] = Get-HwpxNodeIntegerAttribute -Node $valueNode -LocalName 'value' }
            }
        }
        $lineValue = if ($null -eq $lineSpacingNode) { 0 } else { Get-HwpxNodeIntegerAttribute -Node $lineSpacingNode -LocalName 'value' }
        $lineType = if ($null -eq $lineSpacingNode) { '' } else { Get-HwpxNodeAttribute -Node $lineSpacingNode -LocalName 'type' }
        $lineUnit = if ($null -eq $lineSpacingNode) { '' } else { Get-HwpxNodeAttribute -Node $lineSpacingNode -LocalName 'unit' }
        $paraShapes.Add([pscustomobject][ordered]@{
            index = $paraShapes.Count
            id = Get-HwpxNodeIntegerAttribute -Node $shapeNode -LocalName 'id'
            attributes1Raw = $null
            attributes2Raw = $null
            attributes3Raw = $null
            alignmentCode = $null
            alignment = if ($null -eq $alignNode) { '' } else { Get-HwpxNodeAttribute -Node $alignNode -LocalName 'horizontal' }
            margins = [pscustomobject][ordered]@{
                left = New-HwpxMeasurement -Raw $marginValues.left -StorageScale $marginInfo.StorageScale
                right = New-HwpxMeasurement -Raw $marginValues.right -StorageScale $marginInfo.StorageScale
                before = New-HwpxMeasurement -Raw $marginValues.before -StorageScale $marginInfo.StorageScale
                after = New-HwpxMeasurement -Raw $marginValues.after -StorageScale $marginInfo.StorageScale
            }
            indent = New-HwpxMeasurement -Raw $marginValues.indent -StorageScale $marginInfo.StorageScale
            tabDefinitionId = Get-HwpxNodeIntegerAttribute -Node $shapeNode -LocalName 'tabPrIDRef'
            borderFillId = if ($null -eq $borderNode) { 0 } else { Get-HwpxNodeIntegerAttribute -Node $borderNode -LocalName 'borderFillIDRef' }
            borderConnect = $null -ne $borderNode -and (Get-HwpxNodeBooleanAttribute -Node $borderNode -LocalName 'connect')
            borderIgnoreMargin = $null -ne $borderNode -and (Get-HwpxNodeBooleanAttribute -Node $borderNode -LocalName 'ignoreMargin')
            borderOffsets = [pscustomobject]@{
                left = New-HwpxMeasurement -Raw $(if ($borderNode) { Get-HwpxNodeIntegerAttribute $borderNode 'offsetLeft' } else { 0 })
                right = New-HwpxMeasurement -Raw $(if ($borderNode) { Get-HwpxNodeIntegerAttribute $borderNode 'offsetRight' } else { 0 })
                top = New-HwpxMeasurement -Raw $(if ($borderNode) { Get-HwpxNodeIntegerAttribute $borderNode 'offsetTop' } else { 0 })
                bottom = New-HwpxMeasurement -Raw $(if ($borderNode) { Get-HwpxNodeIntegerAttribute $borderNode 'offsetBottom' } else { 0 })
            }
            lineSpacing = [pscustomobject][ordered]@{
                typeCode = $null; type = $lineType; value = $lineValue; unit = $lineUnit
                measurement = if ($lineUnit -ceq 'HWPUNIT' -and $lineType -cin @('FIXED','AT_LEAST','BETWEEN_LINES')) {
                    New-HwpxMeasurement -Raw $lineValue -StorageScale $spacingInfo.StorageScale
                } else { $null }
            }
            properties = Get-HwpxElementProperties -Node $shapeNode -PreserveXml
        })
    }

    # Additive HWPX-only resources. IDs link to styleId/tabDefinitionId and the
    # heading idRef retained in paraShapes[].properties. Raw attributes stay
    # strings, including UINT32 inheritance sentinels in numbering paraHead.
    $authoringResources = [ordered]@{}
    foreach ($pair in @(@('styles','style'), @('tabProperties','tabPr'), @('numberings','numbering'), @('bullets','bullet'))) {
        $items = [Collections.Generic.List[object]]::new()
        foreach ($node in @($Document.SelectNodes("/*[local-name()='head']/*[local-name()='refList']/*[local-name()='$($pair[0])']/*[local-name()='$($pair[1])']"))) {
            $item = [pscustomobject][ordered]@{
                index = $items.Count
                id = Get-HwpxNodeIntegerAttribute -Node $node -LocalName 'id'
                properties = Get-HwpxElementProperties -Node $node -PreserveXml
            }
            if ($pair[0] -eq 'styles') {
                $item | Add-Member NoteProperty name (Get-HwpxNodeAttribute -Node $node -LocalName 'name')
                $item | Add-Member NoteProperty type (Get-HwpxNodeAttribute -Node $node -LocalName 'type')
            }
            if ($pair[0] -ceq 'tabProperties') {
                $item | Add-Member NoteProperty autoTabLeft (Get-HwpxNodeBooleanAttribute $node 'autoTabLeft')
                $item | Add-Member NoteProperty autoTabRight (Get-HwpxNodeBooleanAttribute $node 'autoTabRight')
                $stops=@(foreach($stop in $node.SelectNodes('./*[local-name()="tabItem" and namespace-uri()="http://www.hancom.co.kr/hwpml/2011/head"]')) {
                    $unit=Get-HwpxNodeAttribute $stop 'unit';$rawPosition=Get-HwpxNodeAttribute $stop 'pos';[long]$position=0
                    $valid=[long]::TryParse($rawPosition,[Globalization.NumberStyles]::Integer,[Globalization.CultureInfo]::InvariantCulture,[ref]$position)
                    [pscustomobject]@{
                        positionRaw=$rawPosition;unit=$unit
                        positionMm=if($valid -and $unit -ceq 'HWPUNIT'){(New-HwpxMeasurement $position).millimeter}else{$null}
                        alignment=Get-HwpxNodeAttribute $stop 'type';leader=Get-HwpxNodeAttribute $stop 'leader'
                    }
                })
                $item | Add-Member NoteProperty stops $stops
            }
            $items.Add($item)
        }
        $authoringResources[$pair[0]] = @($items)
    }

    [pscustomobject][ordered]@{
        fonts = @($fonts)
        borderFills = @($borderFills)
        charShapes = @($charShapes)
        paraShapes = @($paraShapes)
        styles = $authoringResources.styles
        tabProperties = $authoringResources.tabProperties
        numberings = $authoringResources.numberings
        bullets = $authoringResources.bullets
    }
}

function Get-HwpxRunText {
    param(
        [Parameter(Mandatory)][Xml.XmlNode]$Run,
        [Parameter(Mandatory)][Xml.XmlNode]$Paragraph
    )
    Get-HwpxInlineText -Root $Run -Paragraph $Paragraph
}

function New-HwpxNodeOrdinalIndex {
    param([Parameter(Mandatory)][Xml.XmlDocument]$Document,
        [ValidateRange(1, 100000)][int]$MaximumEntries = 100000)
    # XmlNode uses reference equality. Keep this DOM-only index local to inspection.
    $ordinals = [Collections.Generic.Dictionary[Xml.XmlNode, int]]::new()
    # Stream parents so overflow does not first materialize a document-wide node list.
    $parents = $Document.CreateNavigator().SelectDescendants([Xml.XPath.XPathNodeType]::Element, $false)
    while ($parents.MoveNext()) {
        $parent = $parents.Current.UnderlyingObject
        $ordinal = 0
        foreach ($child in $parent.ChildNodes) {
            if ($child.NodeType -eq [Xml.XmlNodeType]::Element) {
                if ($ordinals.Count -ge $MaximumEntries) {
                    $ordinals.Clear()
                    return $null
                }
                $ordinals.Add($child, $ordinal)
                $ordinal++
            }
        }
    }
    return ,$ordinals
}

function New-HwpxNodeAddress {
    param([Xml.XmlNode]$Node, [string]$Part, [string]$SourceSha256,
        [Collections.Generic.Dictionary[Xml.XmlNode, int]]$NodeOrdinals = $null)
    if ([string]::IsNullOrEmpty($SourceSha256)) { return $null }
    # Zero-based element-child positions, never global paragraph ordinals or IDs.
    # IDs need not be unique in real documents. Bind the path to these exact bytes.
    $path = [Collections.Generic.List[int]]::new()
    $current = $Node
    while ($current.ParentNode -is [Xml.XmlElement]) {
        [int]$index = 0
        if ($null -eq $NodeOrdinals -or -not $NodeOrdinals.TryGetValue($current, [ref]$index)) {
            $sibling = $current.PreviousSibling
            while ($null -ne $sibling) {
                if ($sibling.NodeType -eq [Xml.XmlNodeType]::Element) { $index++ }
                $sibling = $sibling.PreviousSibling
            }
        }
        $path.Insert(0,$index)
        $current = $current.ParentNode
    }
    if ($current.LocalName -ceq 'masterPage' -and $current.NamespaceURI -cin @('','http://www.hancom.co.kr/hwpml/2011/master-page')) {
        if ($Node.LocalName -cne 'run') { return $null }
    } elseif ($current.LocalName -cne 'sec' -or $current.NamespaceURI -cne 'http://www.hancom.co.kr/hwpml/2011/section') { return $null }
    [pscustomobject][ordered]@{
        version = '1.0'; sourceSha256 = $SourceSha256; part = $Part
        path = @($path); kind = $Node.LocalName
    }
}

function Get-HwpxSectionLayoutData {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][Xml.XmlDocument]$Document,
        [Parameter(Mandatory)][string]$SectionName,
        [Parameter(Mandatory)][int]$ParagraphStartIndex,
        [string]$SourceSha256 = '',
        [Collections.Generic.Dictionary[Xml.XmlNode, int]]$NodeOrdinals = $null
    )

    $paragraphModels = [Collections.Generic.List[object]]::new()
    foreach ($paragraph in @($Document.SelectNodes("//*[local-name()='p']"))) {
        $text = Get-HwpxParagraphText -Paragraph $paragraph
        $charRuns = [Collections.Generic.List[object]]::new()
        $runTextPosition = 0
        foreach ($run in @($paragraph.SelectNodes("./*[local-name()='run']"))) {
            $runText = Get-HwpxRunText -Run $run -Paragraph $paragraph
            $runInfo = [ordered]@{
                index = $charRuns.Count
                text = $runText
                address = New-HwpxNodeAddress $run $SectionName $SourceSha256 -NodeOrdinals $NodeOrdinals
                start = $runTextPosition
                charShapeId = Get-HwpxNodeIntegerAttribute -Node $run -LocalName 'charPrIDRef'
            }
            if ($run.ChildNodes.Count -gt 1 -or ($run.HasChildNodes -and $run.FirstChild.ChildNodes.Count -gt 1)) {
                $parts = [Collections.Generic.List[object]]::new()
                foreach ($t in $run.ChildNodes) {
                    if ($t.LocalName -cne 't' -or $t.NamespaceURI -cne 'http://www.hancom.co.kr/hwpml/2011/paragraph') { continue }
                    foreach ($leaf in $t.ChildNodes) {
                        if ($leaf.NodeType -in @('Text','CDATA','Whitespace','SignificantWhitespace')) {
                            $parts.Add([pscustomobject]@{partIndex=$parts.Count;text=$leaf.Value})
                        }
                    }
                }
                if ($parts.Count -gt 0) { $runInfo.textParts=@($parts) }
            }
            $charRuns.Add([pscustomobject]$runInfo)
            $runTextPosition += $runText.Length
        }
        $lineSegments = [Collections.Generic.List[object]]::new()
        foreach ($segment in @($paragraph.SelectNodes("./*[local-name()='linesegarray']/*[local-name()='lineseg']"))) {
            $flags = [uint32](Get-HwpxNodeIntegerAttribute -Node $segment -LocalName 'flags')
            $lineSegments.Add([pscustomobject][ordered]@{
                index = $lineSegments.Count
                textStart = Get-HwpxNodeIntegerAttribute -Node $segment -LocalName 'textpos'
                verticalPosition = New-HwpxMeasurement -Raw (Get-HwpxNodeIntegerAttribute -Node $segment -LocalName 'vertpos')
                lineHeight = New-HwpxMeasurement -Raw (Get-HwpxNodeIntegerAttribute -Node $segment -LocalName 'vertsize')
                textHeight = New-HwpxMeasurement -Raw (Get-HwpxNodeIntegerAttribute -Node $segment -LocalName 'textheight')
                baseline = New-HwpxMeasurement -Raw (Get-HwpxNodeIntegerAttribute -Node $segment -LocalName 'baseline')
                lineSpacing = New-HwpxMeasurement -Raw (Get-HwpxNodeIntegerAttribute -Node $segment -LocalName 'spacing')
                columnStart = New-HwpxMeasurement -Raw (Get-HwpxNodeIntegerAttribute -Node $segment -LocalName 'horzpos')
                segmentWidth = New-HwpxMeasurement -Raw (Get-HwpxNodeIntegerAttribute -Node $segment -LocalName 'horzsize')
                flagsRaw = $flags
                isPageFirst = ($flags -band 0x1) -ne 0
                isColumnFirst = ($flags -band 0x2) -ne 0
                isEmpty = ($flags -band 0x10000) -ne 0
                isLineFirst = ($flags -band 0x20000) -ne 0
                isLineLast = ($flags -band 0x40000) -ne 0
                text = ''
            })
        }
        $storedLines = [Collections.Generic.List[object]]::new()
        $lineStarts = @($lineSegments | Where-Object { $_.Index -eq 0 -or $_.IsLineFirst })
        for ($lineIndex = 0; $lineIndex -lt $lineStarts.Count; $lineIndex++) {
            $start = [Math]::Min($text.Length, [int]$lineStarts[$lineIndex].TextStart)
            $end = if ($lineIndex -lt ($lineStarts.Count - 1)) { [Math]::Min($text.Length, [int]$lineStarts[$lineIndex + 1].TextStart) } else { $text.Length }
            $storedLines.Add([pscustomobject][ordered]@{ index=$lineIndex; textStart=$start; textEnd=$end; text=$text.Substring($start, $end - $start) })
        }
        $paragraphModels.Add([pscustomobject][ordered]@{
            index = $ParagraphStartIndex + $paragraphModels.Count
            address = New-HwpxNodeAddress $paragraph $SectionName $SourceSha256 -NodeOrdinals $NodeOrdinals
            section = $SectionName
            recordLevel = $null
            text = $text
            rawCharacterCount = $text.Length
            declaredCharacterCount = $text.Length
            paraShapeId = Get-HwpxNodeIntegerAttribute -Node $paragraph -LocalName 'paraPrIDRef'
            styleId = Get-HwpxNodeIntegerAttribute -Node $paragraph -LocalName 'styleIDRef'
            breakTypeRaw = $null
            pageBreak = Get-HwpxNodeBooleanAttribute -Node $paragraph -LocalName 'pageBreak'
            columnBreak = Get-HwpxNodeBooleanAttribute -Node $paragraph -LocalName 'columnBreak'
            controlMask = $null
            instanceId = Get-HwpxNodeAttribute -Node $paragraph -LocalName 'id'
            charShapeRuns = @($charRuns)
            lineSegments = @($lineSegments)
            storedLines = @($storedLines)
        })
    }

    $pageDefinitions = [Collections.Generic.List[object]]::new()
    foreach ($pageNode in @($Document.SelectNodes("//*[local-name()='pagePr']"))) {
        $width = Get-HwpxNodeIntegerAttribute -Node $pageNode -LocalName 'width'
        $height = Get-HwpxNodeIntegerAttribute -Node $pageNode -LocalName 'height'
        $landscape = Get-HwpxNodeAttribute -Node $pageNode -LocalName 'landscape'
        $orientation = switch ($landscape) { 'WIDELY' { 'PORTRAIT' }; 'NARROWLY' { 'LANDSCAPE' }; default { 'UNKNOWN' } }
        $marginNode = $pageNode.SelectSingleNode("./*[local-name()='margin']")
        $getMargin = {
            param($Name)
            if ($null -eq $marginNode) { return 0 }
            Get-HwpxNodeIntegerAttribute -Node $marginNode -LocalName $Name
        }
        $pageDefinitions.Add([pscustomobject][ordered]@{
            index = $pageDefinitions.Count
            orientation = $orientation
            landscapeRaw = $landscape
            paperWidth = New-HwpxMeasurement -Raw $width
            paperHeight = New-HwpxMeasurement -Raw $height
            width = New-HwpxMeasurement -Raw $(if ($orientation -eq 'LANDSCAPE') { $height } else { $width })
            height = New-HwpxMeasurement -Raw $(if ($orientation -eq 'LANDSCAPE') { $width } else { $height })
            margins = [pscustomobject][ordered]@{
                left = New-HwpxMeasurement -Raw (& $getMargin 'left')
                right = New-HwpxMeasurement -Raw (& $getMargin 'right')
                top = New-HwpxMeasurement -Raw (& $getMargin 'top')
                bottom = New-HwpxMeasurement -Raw (& $getMargin 'bottom')
                header = New-HwpxMeasurement -Raw (& $getMargin 'header')
                footer = New-HwpxMeasurement -Raw (& $getMargin 'footer')
                gutter = New-HwpxMeasurement -Raw (& $getMargin 'gutter')
            }
            gutterType = Get-HwpxNodeAttribute -Node $pageNode -LocalName 'gutterType'
            attributesRaw = $null
        })
    }
    [pscustomobject][ordered]@{
        paragraphs = @($paragraphModels)
        pageDefinitions = @($pageDefinitions)
        lineSegmentCount = @($paragraphModels | ForEach-Object { $_.LineSegments }).Count
    }
}

function Get-HwpxElementProperties {
    param([Xml.XmlNode]$Node,[int]$Depth=0,[switch]$PreserveXml)
    if ($null -eq $Node) {return $null}
    if ($Node.NamespaceURI -ceq 'http://www.hancom.co.kr/hwpml/2011/paragraph' -and
        $Node.LocalName -cin @('edit','btn','radioBtn','checkBtn','comboBox','listBox','scrollBar')) {
        return (Get-HwpxFormObjectData $Node).properties
    }
    $attributes=[ordered]@{}
    # Qualified extension attributes must not replace unqualified schema values.
    foreach ($a in $Node.Attributes) {$attributes[$a.Name]=$a.Value}
    $text=[Text.StringBuilder]::new()
    $children=[Collections.Generic.List[object]]::new()
    foreach ($child in $Node.ChildNodes) {
        if ($child.NodeType -in @([Xml.XmlNodeType]::Text, [Xml.XmlNodeType]::CDATA,
                [Xml.XmlNodeType]::SignificantWhitespace, [Xml.XmlNodeType]::Whitespace)) {
            $null=$text.Append($child.Value)
        }
        elseif ($Depth -lt 4 -and $child.NodeType -eq [Xml.XmlNodeType]::Element -and
                $child.LocalName -notin @('subList','drawText','tr','t')) {
            $children.Add((Get-HwpxElementProperties -Node $child -Depth ($Depth+1)))
        }
    }
    $properties=[pscustomobject][ordered]@{
        element=$Node.LocalName
        attributes=[pscustomobject]$attributes
        children=@($children)
        namespaceUri=$Node.NamespaceURI
        text=$text.ToString()
    }
    # The existing shallow projection remains convenient for callers. Store full
    # resource XML once at its root so deeper/omitted nodes, mixed-content order
    # and qualified attributes survive too; do not duplicate entire control bodies.
    if ($PreserveXml) {$properties | Add-Member NoteProperty xml $Node.OuterXml}
    $properties
}

function Get-HwpxTableStructures {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][Xml.XmlDocument]$Document,
        [Parameter(Mandatory)][string]$SectionName,
        [Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.List[object]]$Tables,
        [Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.List[string]]$StructureWarnings,
        [ValidateRange(1, 100000000)][long]$MaximumGridSlots = 5000000,
        [string]$SourceSha256 = '',
        [Collections.Generic.Dictionary[Xml.XmlNode, int]]$NodeOrdinals = $null
    )

    foreach ($tableNode in @($Document.SelectNodes("//*[local-name()='tbl']"))) {
        $tableIndex = $Tables.Count
        $rowNodes = @($tableNode.SelectNodes("./*[local-name()='tr']"))
        $cells = [Collections.Generic.List[object]]::new()
        $derivedColumnCount = 0
        for ($rowIndex = 0; $rowIndex -lt $rowNodes.Count; $rowIndex++) {
            $cellNodes = @($rowNodes[$rowIndex].SelectNodes("./*[local-name()='tc']"))
            $fallbackColumn = 0
            foreach ($cellNode in $cellNodes) {
                $addressNode = $cellNode.SelectSingleNode("./*[local-name()='cellAddr']")
                $spanNode = $cellNode.SelectSingleNode("./*[local-name()='cellSpan']")
                $sizeNode = $cellNode.SelectSingleNode("./*[local-name()='cellSz']")
                $marginNode = $cellNode.SelectSingleNode("./*[local-name()='cellMargin']")
                $subListNode = $cellNode.SelectSingleNode("./*[local-name()='subList']")

                if ($null -eq $addressNode) {
                    $StructureWarnings.Add(
                        "$SectionName 표 $tableIndex 셀 $($cells.Count)에 cellAddr가 없어 tr/tc 순서로 주소를 복원했습니다."
                    )
                    $rowAddress = $rowIndex
                    $columnAddress = $fallbackColumn
                }
                else {
                    $rowAddress = Get-HwpxNodeIntegerAttribute -Node $addressNode -LocalName 'rowAddr' -Default $rowIndex
                    $columnAddress = Get-HwpxNodeIntegerAttribute -Node $addressNode -LocalName 'colAddr' -Default $fallbackColumn
                }
                $rowSpan = if ($null -eq $spanNode) { 1 } else {
                    Get-HwpxNodeIntegerAttribute -Node $spanNode -LocalName 'rowSpan' -Default 1
                }
                $columnSpan = if ($null -eq $spanNode) { 1 } else {
                    Get-HwpxNodeIntegerAttribute -Node $spanNode -LocalName 'colSpan' -Default 1
                }
                $fallbackColumn = [Math]::Max($fallbackColumn, $columnAddress + [Math]::Max(1, $columnSpan))
                $derivedColumnCount = [Math]::Max($derivedColumnCount, $columnAddress + [Math]::Max(1, $columnSpan))

                $paragraphs = [Collections.Generic.List[string]]::new()
                if ($null -ne $subListNode) {
                    foreach ($paragraphNode in @($subListNode.SelectNodes("./*[local-name()='p']"))) {
                        $paragraphs.Add((Get-HwpxParagraphText -Paragraph $paragraphNode))
                    }
                }
                $paragraphArray = @($paragraphs)
                $cells.Add([pscustomobject][ordered]@{
                    index = $cells.Count
                    address = New-HwpxNodeAddress $cellNode $SectionName $SourceSha256 -NodeOrdinals $NodeOrdinals
                    id = ('table-{0}-cell-{1}' -f $tableIndex, $cells.Count)
                    name = Get-HwpxNodeAttribute -Node $cellNode -LocalName 'name'
                    rowAddress = $rowAddress
                    columnAddress = $columnAddress
                    rowSpan = $rowSpan
                    columnSpan = $columnSpan
                    width = if ($null -eq $sizeNode) { 0 } else {
                        Get-HwpxNodeIntegerAttribute -Node $sizeNode -LocalName 'width'
                    }
                    height = if ($null -eq $sizeNode) { 0 } else {
                        Get-HwpxNodeIntegerAttribute -Node $sizeNode -LocalName 'height'
                    }
                    margins = [pscustomobject][ordered]@{
                        left = if ($null -eq $marginNode) { 0 } else { Get-HwpxNodeIntegerAttribute -Node $marginNode -LocalName 'left' }
                        right = if ($null -eq $marginNode) { 0 } else { Get-HwpxNodeIntegerAttribute -Node $marginNode -LocalName 'right' }
                        top = if ($null -eq $marginNode) { 0 } else { Get-HwpxNodeIntegerAttribute -Node $marginNode -LocalName 'top' }
                        bottom = if ($null -eq $marginNode) { 0 } else { Get-HwpxNodeIntegerAttribute -Node $marginNode -LocalName 'bottom' }
                    }
                    borderFillId = Get-HwpxNodeIntegerAttribute -Node $cellNode -LocalName 'borderFillIDRef'
                    cellFlagsRaw = $null
                    hasMargin = Get-HwpxNodeBooleanAttribute -Node $cellNode -LocalName 'hasMargin'
                    protect = Get-HwpxNodeBooleanAttribute -Node $cellNode -LocalName 'protect'
                    header = Get-HwpxNodeBooleanAttribute -Node $cellNode -LocalName 'header'
                    editable = Get-HwpxNodeBooleanAttribute -Node $cellNode -LocalName 'editable'
                    dirty = Get-HwpxNodeBooleanAttribute -Node $cellNode -LocalName 'dirty'
                    paragraphCountDeclared = $paragraphArray.Count
                    paragraphs = $paragraphArray
                    text = $paragraphArray -join "`r`n"
                    listPropertiesRaw = $null
                    textDirectionCode = $null
                    textDirection = if ($null -eq $subListNode) { '' } else { Get-HwpxNodeAttribute -Node $subListNode -LocalName 'textDirection' }
                    lineWrapCode = $null
                    lineWrap = if ($null -eq $subListNode) { '' } else { Get-HwpxNodeAttribute -Node $subListNode -LocalName 'lineWrap' }
                    verticalAlignmentCode = $null
                    verticalAlignment = if ($null -eq $subListNode) { '' } else { Get-HwpxNodeAttribute -Node $subListNode -LocalName 'vertAlign' }
                })
            }
        }

        $rowCount = Get-HwpxNodeIntegerAttribute -Node $tableNode -LocalName 'rowCnt' -Default $rowNodes.Count
        $columnCount = Get-HwpxNodeIntegerAttribute -Node $tableNode -LocalName 'colCnt' -Default $derivedColumnCount
        if ($rowCount -lt 1 -or $columnCount -lt 1) {
            $StructureWarnings.Add("$SectionName 표 $tableIndex 행·열 수를 복원할 수 없어 빈 그리드로 반환했습니다.")
            $rowCount = [Math]::Max(0, $rowCount)
            $columnCount = [Math]::Max(0, $columnCount)
        }
        $rowSizes = [object[]]::new($rowCount)
        for ($rowIndex = 0; $rowIndex -lt $rowCount; $rowIndex++) {
            $directHeights = @(
                $cells | Where-Object {
                    [int]$_.RowAddress -eq $rowIndex -and [int]$_.RowSpan -eq 1 -and [long]$_.Height -gt 0
                } | ForEach-Object { [long]$_.Height }
            )
            if ($directHeights.Count -gt 0) {
                $rowSizes[$rowIndex] = [long](($directHeights | Measure-Object -Maximum).Maximum)
            }
        }
        $inMarginNode = $tableNode.SelectSingleNode("./*[local-name()='inMargin']")
        $outMarginNode = $tableNode.SelectSingleNode("./*[local-name()='outMargin']")
        $positionNode = $tableNode.SelectSingleNode("./*[local-name()='pos']")
        $validZones = [Collections.Generic.List[object]]::new()
        foreach ($zoneNode in @($tableNode.SelectNodes(
                    "./*[local-name()='cellzoneList']/*[local-name()='cellzone']"
                ))) {
            $validZones.Add([pscustomobject][ordered]@{
                index = $validZones.Count
                startColumnAddress = Get-HwpxNodeIntegerAttribute -Node $zoneNode -LocalName 'startColAddr'
                startRowAddress = Get-HwpxNodeIntegerAttribute -Node $zoneNode -LocalName 'startRowAddr'
                endColumnAddress = Get-HwpxNodeIntegerAttribute -Node $zoneNode -LocalName 'endColAddr'
                endRowAddress = Get-HwpxNodeIntegerAttribute -Node $zoneNode -LocalName 'endRowAddr'
                borderFillId = Get-HwpxNodeIntegerAttribute -Node $zoneNode -LocalName 'borderFillIDRef'
            })
        }
        $label = "$SectionName 표 $tableIndex"
        $grid = @(New-HwpTableGrid -RowCount $rowCount -ColumnCount $columnCount -Cells @($cells) `
            -Warnings $StructureWarnings -TableLabel $label -MaximumGridSlots $MaximumGridSlots)

        $Tables.Add([pscustomobject][ordered]@{
            index = $tableIndex
            address = New-HwpxNodeAddress $tableNode $SectionName $SourceSha256 -NodeOrdinals $NodeOrdinals
            section = $SectionName
            source = 'hwpx-package'
            recordLevel = $null
            rowCount = $rowCount
            columnCount = $columnCount
            cellSpacing = Get-HwpxNodeIntegerAttribute -Node $tableNode -LocalName 'cellSpacing'
            innerMargins = [pscustomobject][ordered]@{
                left = if ($null -eq $inMarginNode) { 0 } else { Get-HwpxNodeIntegerAttribute -Node $inMarginNode -LocalName 'left' }
                right = if ($null -eq $inMarginNode) { 0 } else { Get-HwpxNodeIntegerAttribute -Node $inMarginNode -LocalName 'right' }
                top = if ($null -eq $inMarginNode) { 0 } else { Get-HwpxNodeIntegerAttribute -Node $inMarginNode -LocalName 'top' }
                bottom = if ($null -eq $inMarginNode) { 0 } else { Get-HwpxNodeIntegerAttribute -Node $inMarginNode -LocalName 'bottom' }
            }
            rowSizes = @($rowSizes)
            outerMargins = [pscustomobject][ordered]@{
                left = if ($null -eq $outMarginNode) { 0 } else { Get-HwpxNodeIntegerAttribute -Node $outMarginNode -LocalName 'left' }
                right = if ($null -eq $outMarginNode) { 0 } else { Get-HwpxNodeIntegerAttribute -Node $outMarginNode -LocalName 'right' }
                top = if ($null -eq $outMarginNode) { 0 } else { Get-HwpxNodeIntegerAttribute -Node $outMarginNode -LocalName 'top' }
                bottom = if ($null -eq $outMarginNode) { 0 } else { Get-HwpxNodeIntegerAttribute -Node $outMarginNode -LocalName 'bottom' }
            }
            borderFillId = Get-HwpxNodeIntegerAttribute -Node $tableNode -LocalName 'borderFillIDRef'
            properties = [pscustomobject][ordered]@{
                raw = $null
                pageBreakCode = $null
                pageBreak = Get-HwpxNodeAttribute -Node $tableNode -LocalName 'pageBreak'
                treatAsChar = if ($null -eq $positionNode) { $null } else { Get-HwpxNodeBooleanAttribute -Node $positionNode -LocalName 'treatAsChar' }
                repeatHeader = Get-HwpxNodeBooleanAttribute -Node $tableNode -LocalName 'repeatHeader'
                noAdjust = Get-HwpxNodeBooleanAttribute -Node $tableNode -LocalName 'noAdjust'
            }
            validZones = @($validZones)
            cells = @($cells)
            grid = $grid
        })
    }
}

function Get-HwpxSectionData {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [Xml.XmlDocument]$Document,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$SectionName,

        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [AllowEmptyCollection()]
        [Collections.Generic.List[object]]$Controls,

        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [AllowEmptyCollection()]
        [Collections.Specialized.OrderedDictionary]$FieldMap,
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [Collections.Generic.List[object]]$Tables,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [Collections.Generic.List[string]]$StructureWarnings,
        [string]$SourceSha256 = '',
        [Collections.Generic.Dictionary[Xml.XmlNode, int]]$NodeOrdinals = $null
    )

    $paragraphs = [Collections.Generic.List[string]]::new()
    foreach ($paragraph in @($Document.SelectNodes("//*[local-name()='p']"))) {
        $paragraphs.Add((Get-HwpxParagraphText -Paragraph $paragraph))
    }

    $controlMap = @{
        tbl = 'tbl'
        pic = 'pic'
        fieldBegin = 'fieldBegin'
        equation = 'eqed'
        footNote = 'fn'
        endNote = 'en'
        header = 'head'
        footer = 'foot'
        rect = 'rect'
        ellipse = 'ellipse'
        line = 'line'
        bookmark = 'bookmark'
        compose = 'compose'
        dutmal = 'dutmal'
        indexmark = 'indexmark'
        autoNum = 'autoNum'
        pageNum = 'pageNum'
    }
    $formNames=@('edit','btn','radioBtn','checkBtn','comboBox','listBox','scrollBar')
    $hasForms=$false
    $fieldControls=[Collections.Generic.Dictionary[Xml.XmlNode,object]]::new()
    foreach ($node in @($Document.SelectNodes(
        "//*[local-name()='tbl' or local-name()='pic' or local-name()='fieldBegin' or " +
        "local-name()='equation' or local-name()='footNote' or local-name()='endNote' or " +
        "local-name()='header' or local-name()='footer' or local-name()='rect' or local-name()='ellipse' or local-name()='line' or local-name()='bookmark' or " +
        "local-name()='compose' or local-name()='dutmal' or local-name()='indexmark' or local-name()='autoNum' or local-name()='pageNum' or " +
        "(namespace-uri()='http://www.hancom.co.kr/hwpml/2011/paragraph' and (local-name()='edit' or local-name()='btn' or local-name()='radioBtn' or " +
        "local-name()='checkBtn' or local-name()='comboBox' or local-name()='listBox' or local-name()='scrollBar'))]"
    ))) {
        if ($node.LocalName -cin $formNames) {
            $hasForms=$true
            $form=Get-HwpxFormObjectData $node
            $controls.Add([pscustomobject]@{
                index=$Controls.Count; ctrlId='form'; userDesc=$node.LocalName
                instanceId=$node.GetAttribute('id'); section=$SectionName; source='hwpx-package'
                properties=$form.properties; displayText=$form.displayText
                address=New-HwpxNodeAddress $node $SectionName $SourceSha256 -NodeOrdinals $NodeOrdinals
            })
            continue
        }
        $controls.Add([pscustomobject]@{
            index = $Controls.Count
            address = New-HwpxNodeAddress $node $SectionName $SourceSha256 -NodeOrdinals $NodeOrdinals
            ctrlId = [string]$controlMap[$node.LocalName]
            userDesc = $node.LocalName
            instanceId = (Get-HwpxNodeAttribute -Node $node -LocalName 'id')
            section = $SectionName
            source = 'hwpx-package'
            properties = Get-HwpxElementProperties $node
        })
        if ($node.LocalName -ceq 'fieldBegin') { $fieldControls[$node]=$controls[$controls.Count-1] }
    }

    $activeFields = [Collections.Generic.List[object]]::new()
    $fieldNodes = @($Document.SelectNodes(
        "//text() | //*[local-name()='fieldBegin' or local-name()='fieldEnd' or local-name()='lineBreak' or local-name()='tab' or local-name()='nbSpace' or local-name()='fwSpace' or local-name()='hypen']"
    ))
    foreach ($node in $fieldNodes) {
        if ($node.LocalName -eq 'fieldBegin') {
            $activeFields.Add([pscustomobject]@{
                Begin = $node
                Id = Get-HwpxNodeAttribute -Node $node -LocalName 'id'
                Name = Get-HwpxNodeAttribute -Node $node -LocalName 'name'
                Text = [Text.StringBuilder]::new()
            })
            continue
        }

        if ($node.LocalName -ne 'fieldEnd') {
            $token=Get-HwpxTextToken -Node $node
            if ($null -ne $token) {
                foreach ($active in $activeFields) {
                    $null = $active.Text.Append($token)
                }
            }
            continue
        }

        $beginId = Get-HwpxNodeAttribute -Node $node -LocalName 'beginIDRef'
        $matchingIndex = -1
        for ($index = $activeFields.Count - 1; $index -ge 0; $index--) {
            if ([string]::IsNullOrEmpty($beginId) -or $activeFields[$index].Id -eq $beginId) {
                $matchingIndex = $index
                break
            }
        }
        if ($matchingIndex -lt 0) {
            continue
        }

        $completed = $activeFields[$matchingIndex]
        $activeFields.RemoveAt($matchingIndex)
        if ($fieldControls.ContainsKey($completed.Begin)) {
            $fieldControls[$completed.Begin] | Add-Member NoteProperty displayText ($completed.Text.ToString())
        }
        if (-not [string]::IsNullOrWhiteSpace($completed.Name) -and -not $FieldMap.Contains($completed.Name)) {
            $FieldMap.Add($completed.Name, $completed.Text.ToString())
        }
    }

    foreach ($unfinished in $activeFields) {
        if (-not [string]::IsNullOrWhiteSpace($unfinished.Name) -and -not $FieldMap.Contains($unfinished.Name)) {
            $FieldMap.Add($unfinished.Name, $unfinished.Text.ToString())
        }
    }

    if ($hasForms) {
        $StructureWarnings.Add('양식 개체는 일반 텍스트와 구분해 controls에 표시합니다. 연결 명령과 암호 입력값은 표시하지 않습니다.')
    }
    Get-HwpxTableStructures -Document $Document -SectionName $SectionName -Tables $Tables `
        -StructureWarnings $StructureWarnings -SourceSha256 $SourceSha256 -NodeOrdinals $NodeOrdinals

    @($paragraphs)
}

function Get-HwpxMasterPageData {
    param([xml]$Document,$Owner,$SourceHash,$StructureWarnings)
    Assert-HwpxMasterDocument $Document $Owner
    $root=$Document.DocumentElement
    $list=$root.SelectSingleNode('*')
    $controls=[Collections.Generic.List[object]]::new()
    $tables=[Collections.Generic.List[object]]::new()
    $fields=[Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
    $index=New-HwpxNodeOrdinalIndex -Document $Document
    # A shared master would affect several sections. Inspect it without edit addresses.
    $hash=if ($Owner.Sections.Count -eq 1) { $SourceHash } else { '' }
    $lines=@(Get-HwpxSectionData -Document $Document -SectionName $Owner.Part -Controls $controls `
        -FieldMap $fields -Tables $tables -StructureWarnings $StructureWarnings -SourceSha256 $hash -NodeOrdinals $index)
    $layout=Get-HwpxSectionLayoutData -Document $Document -SectionName $Owner.Part `
        -ParagraphStartIndex 0 -SourceSha256 $hash -NodeOrdinals $index
    [pscustomobject][ordered]@{
        id = $Owner.Id; part = $Owner.Part; type = $root.GetAttribute('type')
        sectionIndexes = @($Owner.Sections)
        pageNumber = Get-HwpxNodeIntegerAttribute $root 'pageNumber'
        pageDuplicate = Get-HwpxNodeBooleanAttribute $root 'pageDuplicate'
        pageFront = Get-HwpxNodeBooleanAttribute $root 'pageFront'
        textWidth = Get-HwpxNodeIntegerAttribute $list 'textWidth'
        textHeight = Get-HwpxNodeIntegerAttribute $list 'textHeight'
        text = $lines -join "`r`n"; paragraphs = @($layout.Paragraphs)
        tables = @($tables); controls = @($controls); fields = [pscustomobject]$fields
    }
}

function Get-HwpxSpineSectionEntries {
    param($EntryMap,[long]$MaximumCharacters,$Items)
    $manifest = Read-HwpxXmlEntry -Entry $EntryMap['Contents/content.hpf'] -MaximumCharacters $MaximumCharacters
    $ns = [Xml.XmlNamespaceManager]::new($manifest.NameTable)
    $ns.AddNamespace('opf','http://www.idpf.org/2007/opf/')
    if ($null -eq $manifest.SelectSingleNode('/opf:package/opf:spine',$ns)) {
        throw [IO.InvalidDataException]::new('HWPX manifest spine is missing or invalid.')
    }
    foreach ($item in $manifest.SelectNodes('/opf:package/opf:manifest/opf:item',$ns)) {
        $id=$item.GetAttribute('id'); $href=$item.GetAttribute('href')
        if ([string]::IsNullOrWhiteSpace($id) -or $items.ContainsKey($id)) {
            throw [IO.InvalidDataException]::new('HWPX manifest IDs are missing or duplicated.')
        }
        $items.Add($id,$href)
    }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $sections = [Collections.Generic.List[object]]::new()
    foreach ($reference in $manifest.SelectNodes('/opf:package/opf:spine/opf:itemref',$ns)) {
        $id=$reference.GetAttribute('idref')
        if (-not $items.ContainsKey($id)) { throw [IO.InvalidDataException]::new('HWPX spine references a missing manifest item.') }
        $path=$items[$id]
        if (-not (Test-HwpxEntryPath $path) -or -not $EntryMap.ContainsKey($path) -or -not $seen.Add($path)) {
            throw [IO.InvalidDataException]::new('HWPX spine path is missing, unsafe or duplicated.')
        }
        $entry=$EntryMap[$path]
        $xml=Read-HwpxXmlEntry -Entry $entry -MaximumCharacters $MaximumCharacters
        if ($xml.DocumentElement.LocalName -ceq 'sec' -and
            $xml.DocumentElement.NamespaceURI -ceq 'http://www.hancom.co.kr/hwpml/2011/section') {
            $sections.Add($entry)
        }
    }
    if ($sections.Count -eq 0) { throw [IO.InvalidDataException]::new('HWPX spine contains no section documents.') }
    return $sections.ToArray()
}

function Get-HwpxPackageInspection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$LiteralPath,

        [ValidateRange(1, 100000)]
        [int]$MaximumEntries = 10000,

        [ValidateRange(1, 2147483648)]
        [long]$MaximumUncompressedBytes = 536870912,

        [ValidateRange(1, 268435456)]
        [long]$MaximumXmlCharacters = 67108864
    )

    Add-Type -AssemblyName System.IO.Compression
    $resolvedPath = Resolve-HwpLiteralPath -LiteralPath $LiteralPath
    $warnings = [Collections.Generic.List[string]]::new()
    $stream = [IO.File]::Open($resolvedPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
        $hasher = [Security.Cryptography.SHA256]::Create()
        try { $sourceHash = [BitConverter]::ToString($hasher.ComputeHash($stream)).Replace('-','').ToLowerInvariant() }
        finally { $hasher.Dispose() }
        $stream.Position = 0
        $archive = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Read, $true)
        try {
            if ($archive.Entries.Count -gt $MaximumEntries) {
                return New-HwpResult -Status BLOCKED -Command inspect-hwpx-package -Errors @(
                    "HWPX ZIP 항목 수가 안전 한도 $MaximumEntries 개를 초과했습니다."
                )
            }

            $entryMap = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
            [long]$totalLength = 0
            foreach ($entry in $archive.Entries) {
                if (-not (Test-HwpxEntryPath -EntryName $entry.FullName)) {
                    return New-HwpResult -Status BLOCKED -Command inspect-hwpx-package -Errors @(
                        "HWPX ZIP 항목의 경로가 안전하지 않습니다: $($entry.FullName)"
                    )
                }
                if ($entryMap.ContainsKey($entry.FullName)) {
                    return New-HwpResult -Status BLOCKED -Command inspect-hwpx-package -Errors @(
                        "HWPX ZIP에 중복 경로가 있습니다: $($entry.FullName)"
                    )
                }
                $entryMap.Add($entry.FullName, $entry)
                $totalLength += [long]$entry.Length
                if ($totalLength -gt $MaximumUncompressedBytes) {
                    return New-HwpResult -Status BLOCKED -Command inspect-hwpx-package -Errors @(
                        'HWPX ZIP의 전체 압축 해제 크기가 안전 한도를 초과했습니다.'
                    )
                }
            }

            if (-not $entryMap.ContainsKey('mimetype')) {
                return New-HwpResult -Status BLOCKED -Command inspect-hwpx-package -Errors @(
                    'HWPX ZIP에 mimetype 항목이 없습니다.'
                )
            }
            $mimeEntry = $entryMap['mimetype']
            if ([long]$mimeEntry.Length -gt 128) {
                return New-HwpResult -Status BLOCKED -Command inspect-hwpx-package -Errors @(
                    'HWPX mimetype 항목이 비정상적으로 큽니다.'
                )
            }
            $mimeStream = $mimeEntry.Open()
            try {
                $mimeReader = [IO.StreamReader]::new($mimeStream, [Text.UTF8Encoding]::new($false), $true, 128, $true)
                try {
                    $mimeType = $mimeReader.ReadToEnd().Trim()
                }
                finally {
                    $mimeReader.Dispose()
                }
            }
            finally {
                $mimeStream.Dispose()
            }
            if ($mimeType -ne 'application/hwp+zip') {
                return New-HwpResult -Status BLOCKED -Command inspect-hwpx-package -Errors @(
                    "HWPX mimetype 값이 올바르지 않습니다: $mimeType"
                )
            }
            if ($archive.Entries.Count -gt 0 -and $archive.Entries[0].FullName -ne 'mimetype') {
                $warnings.Add('HWPX mimetype 항목이 ZIP의 첫 번째 항목이 아닙니다.')
            }

            $items = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
            $masterParts = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
            $masters = [Collections.Generic.List[object]]::new()
            $sectionEntries = if ($entryMap.ContainsKey('Contents/content.hpf')) {
                @(Get-HwpxSpineSectionEntries -EntryMap $entryMap -MaximumCharacters $MaximumXmlCharacters -Items $items)
            } else {
                $warnings.Add('HWPX content.hpf가 없어 구역 파일명 순서로 제한적으로 읽었습니다. 문서의 실제 읽기 순서는 검증되지 않았습니다.')
                @(
                $archive.Entries |
                    Where-Object { $_.FullName -match '^Contents/(?:section|sec)(?<number>\d+)\.xml$' } |
                    Sort-Object @{ Expression = {
                        if ($_.FullName -match '(?<number>\d+)\.xml$') { [int]$Matches.number } else { [int]::MaxValue }
                    } }, FullName
                )
            }
            $sectionEntries = @($sectionEntries)
            if ($sectionEntries.Count -eq 0) {
                return New-HwpResult -Status BLOCKED -Command inspect-hwpx-package -Errors @(
                    'HWPX ZIP에 Contents/sectionN.xml 본문이 없습니다.'
                )
            }

            $paragraphs = [Collections.Generic.List[string]]::new()
            $layoutParagraphs = [Collections.Generic.List[object]]::new()
            $sections = [Collections.Generic.List[object]]::new()
            $controls = [Collections.Generic.List[object]]::new()
            $tables = [Collections.Generic.List[object]]::new()
            $structureWarnings = [Collections.Generic.List[string]]::new()
            $fields = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
            $resources = [pscustomobject]@{
                fonts = @(); borderFills = @(); charShapes = @(); paraShapes = @()
                styles = @(); tabProperties = @(); numberings = @(); bullets = @()
            }
            if ($entryMap.ContainsKey('Contents/header.xml')) {
                $headerDocument = Read-HwpxXmlEntry -Entry $entryMap['Contents/header.xml'] -MaximumCharacters $MaximumXmlCharacters
                $resources = Get-HwpxHeaderResources -Document $headerDocument
            }
            $lineSegmentCount = 0
            foreach ($sectionEntry in $sectionEntries) {
                $document = Read-HwpxXmlEntry -Entry $sectionEntry -MaximumCharacters $MaximumXmlCharacters
                $nodeOrdinals = New-HwpxNodeOrdinalIndex -Document $document
                foreach ($paragraph in @(Get-HwpxSectionData -Document $document -SectionName $sectionEntry.FullName `
                    -Controls $controls -FieldMap $fields -Tables $tables -StructureWarnings $structureWarnings -SourceSha256 $sourceHash -NodeOrdinals $nodeOrdinals)) {
                    $paragraphs.Add([string]$paragraph)
                }
                $layoutData = Get-HwpxSectionLayoutData -Document $document -SectionName $sectionEntry.FullName `
                    -ParagraphStartIndex $layoutParagraphs.Count -SourceSha256 $sourceHash -NodeOrdinals $nodeOrdinals
                foreach ($layoutParagraph in @($layoutData.Paragraphs)) { $layoutParagraphs.Add($layoutParagraph) }
                $sections.Add([pscustomobject][ordered]@{
                    index = $sections.Count
                    name = $sectionEntry.FullName
                    paragraphStartIndex = $layoutParagraphs.Count - @($layoutData.Paragraphs).Count
                    paragraphCount = @($layoutData.Paragraphs).Count
                    pageDefinitions = @($layoutData.PageDefinitions)
                    masterPageIds = @(Get-HwpxMasterReferences $document $items $masterParts $sections.Count)
                    grid = @($document.SelectNodes("//*[local-name()='secPr']/*[local-name()='grid' and namespace-uri()='http://www.hancom.co.kr/hwpml/2011/paragraph']") | ForEach-Object {
                        [pscustomobject]@{
                            lineGrid = Get-HwpxNodeIntegerAttribute $_ 'lineGrid'
                            charGrid = Get-HwpxNodeIntegerAttribute $_ 'charGrid'
                            wonggojiFormat = Get-HwpxNodeBooleanAttribute $_ 'wonggojiFormat'
                        }
                    })
                    sectionOptions = @($document.SelectNodes("//*[local-name()='secPr' and namespace-uri()='http://www.hancom.co.kr/hwpml/2011/paragraph']") | ForEach-Object {Get-HwpxElementProperties $_})
                    startNumbers = @($document.SelectNodes("//*[local-name()='secPr']/*[local-name()='startNum' and namespace-uri()='http://www.hancom.co.kr/hwpml/2011/paragraph']") | ForEach-Object {Get-HwpxElementProperties $_})
                    visibility = @($document.SelectNodes("//*[local-name()='secPr']/*[local-name()='visibility' and namespace-uri()='http://www.hancom.co.kr/hwpml/2011/paragraph']") | ForEach-Object {Get-HwpxElementProperties $_})
                    columns = @($document.SelectNodes("//*[local-name()='colPr']") | ForEach-Object {Get-HwpxElementProperties $_})
                    pageBorders = @($document.SelectNodes("//*[local-name()='pageBorderFill']") | ForEach-Object {Get-HwpxElementProperties $_})
                    noteDefinitions = @($document.SelectNodes("//*[local-name()='secPr' and namespace-uri()='http://www.hancom.co.kr/hwpml/2011/paragraph']/*[(local-name()='footNotePr' or local-name()='endNotePr') and namespace-uri()='http://www.hancom.co.kr/hwpml/2011/paragraph']") | ForEach-Object {
                        [pscustomobject]@{kind=$(if($_.LocalName -ceq 'footNotePr'){'footnote'}else{'endnote'});properties=(Get-HwpxElementProperties $_ -PreserveXml)}
                    })
                    storedPageFirstLineCount = 0
                })
                $lineSegmentCount += [int]$layoutData.LineSegmentCount
            }

            Assert-HwpxMasterPaths $items $masterParts
            foreach ($owner in $masterParts.Values) {
                if (!$entryMap.ContainsKey($owner.Part) -or $entryMap[$owner.Part].FullName -cne $owner.Part) {
                    throw [IO.InvalidDataException]::new('Missing HWPX master page part.')
                }
                $masterXml=Read-HwpxXmlEntry -Entry $entryMap[$owner.Part] -MaximumCharacters $MaximumXmlCharacters
                $masters.Add((Get-HwpxMasterPageData $masterXml $owner $sourceHash $structureWarnings))
            }

            $warnings.Add('HWPX를 ZIP/XML 구조로 읽고 글꼴·문단·테두리·용지 설정을 함께 검사했습니다. 최종 페이지 수와 픽셀 레이아웃은 별도 렌더러로 확인해야 합니다.')
            foreach ($structureWarning in $structureWarnings) { $warnings.Add($structureWarning) }
            New-HwpResult -Status PASS_WITH_WARNINGS -Command inspect-hwpx-package -Data ([pscustomobject]@{
                Path = $resolvedPath
                SourceSha256 = $sourceHash
                Text = $paragraphs -join "`r`n"
                Fields = [pscustomobject]$fields
                Controls = @($controls)
                Tables = @($tables)
                Resources = $resources
                Paragraphs = @($layoutParagraphs)
                Sections = @($sections)
                MasterPages = @($masters)
                Layout = [pscustomobject][ordered]@{
                    source = 'HWPX_XML'
                    storedLineLayoutAvailable = $lineSegmentCount -gt 0
                    lineSegmentCount = $lineSegmentCount
                    pageCountSource = 'UNAVAILABLE_WITHOUT_RENDERER'
                    exactRenderingVerified = $false
                }
                PageCount = 0
                SectionCount = $sectionEntries.Count
                EntryCount = $archive.Entries.Count
                UncompressedBytes = $totalLength
                NativeLayoutVerified = $false
            }) -Warnings @($warnings)
        }
        finally {
            $archive.Dispose()
        }
    }
    catch [IO.InvalidDataException] {
        New-HwpResult -Status BLOCKED -Command inspect-hwpx-package -Errors @(
            "HWPX ZIP을 읽을 수 없습니다: $($_.Exception.Message)"
        )
    }
    catch [Xml.XmlException] {
        New-HwpResult -Status BLOCKED -Command inspect-hwpx-package -Errors @(
            "HWPX XML을 안전하게 읽을 수 없습니다: $($_.Exception.Message)"
        )
    }
    catch {
        New-HwpResult -Status FAILED -Command inspect-hwpx-package -Errors @(
            "HWPX 패키지 검사 중 오류가 발생했습니다: $($_.Exception.Message)"
        )
    }
    finally {
        $stream.Dispose()
    }
}

function Get-HwpInspection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$LiteralPath,

        [object]$ExecutionContext = (New-HwpExecutionContext),

        [object]$Capabilities = (Get-HwpCapabilitySnapshot -ExecutionContext $ExecutionContext),

        [scriptblock]$SessionFactory = { param($executionContext) New-HwpSession -ExecutionContext $executionContext },

        [AllowNull()]
        [scriptblock]$SecurityModuleReader = $null
    )

    $resolvedPath = ''
    $sha256 = ''
    $detectedKind = 'UNKNOWN'
    try {
        $format = Get-HwpFileKind -LiteralPath $LiteralPath
        $resolvedPath = $format.Path
        $detectedKind = $format.DetectedKind
        $sha256 = Get-HwpSha256 -LiteralPath $resolvedPath
    }
    catch {
        return New-HwpInspectionRecord -Status FAILED -Path ([IO.Path]::GetFullPath($LiteralPath)) -Errors @(
            $_.Exception.Message
        )
    }

    if (-not $format.ExtensionMatches) {
        return New-HwpInspectionRecord -Status BLOCKED -Path $resolvedPath -Sha256 $sha256 `
            -DetectedKind $detectedKind -Errors @('확장자와 실제 파일 형식이 다릅니다.')
    }

    if ($detectedKind -eq 'HWPX-ZIP') {
        $package = Get-HwpxPackageInspection -LiteralPath $resolvedPath
        if ($package.Status -eq 'BLOCKED' -or $package.Status -eq 'FAILED') {
            return New-HwpInspectionRecord -Status $package.Status -Path $resolvedPath -Sha256 $sha256 `
                -DetectedKind $detectedKind -Warnings @($package.Warnings) -Errors @($package.Errors)
        }

        return New-HwpInspectionRecord -Status $package.Status -Path $resolvedPath -Sha256 $package.Data.SourceSha256 `
            -DetectedKind $detectedKind -Text ([string]$package.Data.Text) -Fields $package.Data.Fields `
            -Controls @($package.Data.Controls) -Tables @($package.Data.Tables) `
            -Resources $package.Data.Resources -Paragraphs @($package.Data.Paragraphs) `
            -Sections @($package.Data.Sections) -MasterPages @($package.Data.MasterPages) -Layout $package.Data.Layout `
            -PageCount ([int]$package.Data.PageCount) `
            -Warnings @($package.Warnings)
    }

    $route = Resolve-HwpBackend -Command inspect -DetectedKind $detectedKind `
        -ExecutionContext $ExecutionContext -Capabilities $Capabilities
    if ($route.Status -ne 'PASS') {
        return New-HwpInspectionRecord -Status $route.Status -Path $resolvedPath `
            -Sha256 $sha256 -DetectedKind $detectedKind `
            -Warnings @($route.Warnings) -Errors @($route.Errors)
    }
    if ($route.BackendId -eq 'hwp-portable') {
        $portable = Get-HwpPortableInspection -LiteralPath $resolvedPath -ExpectedSha256 $sha256
        if ($portable.Status -eq 'BLOCKED' -or $portable.Status -eq 'FAILED') {
            return New-HwpInspectionRecord -Status $portable.Status -Path $resolvedPath -Sha256 $sha256 `
                -DetectedKind $detectedKind -Warnings @($portable.Warnings) -Errors @($portable.Errors)
        }

        return New-HwpInspectionRecord -Status $portable.Status -Path $resolvedPath -Sha256 $sha256 `
            -DetectedKind $detectedKind -Text ([string]$portable.Data.Text) `
            -Fields $portable.Data.Fields -Controls @($portable.Data.Controls) `
            -Tables @($portable.Data.Tables) -Resources $portable.Data.Resources `
            -Paragraphs @($portable.Data.Paragraphs) -Sections @($portable.Data.Sections) `
            -Layout $portable.Data.Layout -PageCount ([int]$portable.Data.PageCount) `
            -Warnings @($portable.Warnings)
    }
    if ($route.BackendId -ne 'hancom-interactive') {
        return New-HwpInspectionRecord -Status BLOCKED -Path $resolvedPath `
            -Sha256 $sha256 -DetectedKind $detectedKind `
            -Errors @("백엔드 구현이 현재 단계에 없습니다: $($route.BackendId)")
    }

    $session = $null
    try {
        $session = & $SessionFactory $ExecutionContext
        if ($null -eq $session) {
            throw '세션 팩터리가 한컴 세션을 반환하지 않았습니다.'
        }

        $openResult = if ($detectedKind -eq 'HWP-BINARY') {
            Open-HwpDocumentFromMemory -Session $session -LiteralPath $resolvedPath
        }
        elseif ($null -ne $SecurityModuleReader) {
            Open-HwpDocumentReadOnly -Session $session -LiteralPath $resolvedPath -SecurityModuleReader $SecurityModuleReader
        }
        else {
            Open-HwpDocumentReadOnly -Session $session -LiteralPath $resolvedPath
        }
        if ($openResult.Status -eq 'BLOCKED' -or $openResult.Status -eq 'FAILED') {
            return New-HwpInspectionRecord -Status $openResult.Status -Path $resolvedPath -Sha256 $sha256 `
                -DetectedKind $detectedKind -Warnings @($openResult.Warnings) -Errors @($openResult.Errors) `
                -HancomVersion ([string]$session.Version)
        }

        $text = Get-HwpPlainText -Session $session
        $fields = Get-HwpFieldMap -Session $session
        $controls = @(Get-HwpControlInventory -Session $session)
        $pageCount = [int]$session.Hwp.PageCount
        $status = if ($openResult.Warnings.Count -gt 0) { 'PASS_WITH_WARNINGS' } else { 'PASS' }

        New-HwpInspectionRecord -Status $status -Path $resolvedPath -Sha256 $sha256 `
            -DetectedKind $detectedKind -Text $text -Fields $fields -Controls $controls `
            -PageCount $pageCount -Warnings @($openResult.Warnings) -HancomVersion ([string]$session.Version)
    }
    catch {
        New-HwpInspectionRecord -Status FAILED -Path $resolvedPath -Sha256 $sha256 `
            -DetectedKind $detectedKind -Errors @($_.Exception.Message) `
            -HancomVersion $(if ($null -ne $session) { [string]$session.Version } else { '' })
    }
    finally {
        if ($null -ne $session) {
            Close-HwpSession -Session $session
        }
    }
}

Export-ModuleMember -Function @(
    'Open-HwpDocumentReadOnly',
    'Open-HwpDocumentFromMemory',
    'Get-HwpPlainText',
    'Get-HwpFieldMap',
    'Get-HwpControlInventory',
    'Get-HwpxPackageInspection',
    'Get-HwpInspection'
)
