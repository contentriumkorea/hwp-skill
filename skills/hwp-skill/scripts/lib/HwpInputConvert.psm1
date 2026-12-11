Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'HwpCommon.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'HwpPortable.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'HwpInspect.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'HwpDocumentModel.psm1') -ErrorAction Stop

function Test-HwpConversionTextEqual {
    param([AllowEmptyString()][string]$Left,[AllowEmptyString()][string]$Right)
    return [string]::Equals($Left,$Right,[StringComparison]::Ordinal)
}

function Assert-HwpInputRecordSubset {
    param($Records,[switch]$AuditedImages,[switch]$AuditedClickFields,[switch]$AuditedFormulaFields,[switch]$AuditedPageNumber,[switch]$AuditedHyperlinks,[switch]$AuditedColumns,[switch]$AuditedHeaderFooter)
    foreach($record in $Records){
        $allowed=@(0x42,0x43,0x44,0x45,0x47,0x48,0x49,0x4A,0x4B,0x4D)
        if($AuditedImages){$allowed+=@(0x4C,0x55)}
        if($AuditedClickFields){$allowed+=0x57}
        if($record.tagId -notin $allowed){throw 'Source record has no independent conversion preservation check.'}
        if($record.tagId -eq 0x47){
            if($record.payload.Length -lt 8){throw 'Source control header is truncated.'}
            $id=[Text.Encoding]::ASCII.GetString($record.payload,0,4)
            $allowedIds=@('dces','dloc',' lbt');if($AuditedImages){$allowedIds+=' osg'}
            if($AuditedClickFields){$allowedIds+='klc%'}
            if($AuditedFormulaFields){$allowedIds+='umf%'}
            if($AuditedPageNumber){$allowedIds+='pngp'}
            if($AuditedHyperlinks){$allowedIds+='klh%'}
            if($AuditedHeaderFooter){$allowedIds+=@('daeh','toof')}
            if($id -cnotin $allowedIds){throw 'Source control needs independent correspondence before conversion.'}
            if($id -ceq 'dloc' -and -not $AuditedColumns -and (([BitConverter]::ToUInt16($record.payload,4) -shr 2) -band 0xFF) -ne 1){throw 'Multi-column source conversion is not independently verified.'}
            if($id -ceq 'dces' -and [BitConverter]::ToUInt32($record.payload,4) -ne 0){throw 'Advanced source section flags are not independently verified.'}
        }
    }
}

function Assert-HwpInputStructure {
    param([string]$Path,$Source,[switch]$AuditedImages,[switch]$AuditedClickFields,[switch]$AuditedFormulaFields,[switch]$AuditedPageNumber,[switch]$AuditedHyperlinks,[switch]$AuditedHeaderFooter,[hashtable]$AuditedSectionPresentations,[hashtable]$AuditedColumns)
    $session=[Contentrium.HwpSkill.CompoundFileReader]::Open($Path)
    try{
        foreach($section in $Source.Sections){
            $bytes=$session.ReadStream('BodyText',$section.name,134217728)
            if($Source.Compressed){$bytes=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($bytes,536870912)}
            $records=@(Get-HwpPortableRecords $bytes)
            if($null -ne $AuditedSectionPresentations -and $AuditedSectionPresentations.ContainsKey([string]$section.name) -and $AuditedSectionPresentations[[string]$section.name]){
                $indexes=Get-HwpSectionPresentationIndexes $records
                if($indexes.Count -ne 1){throw 'Section presentation audit no longer matches source.'}
                $records=@(for($i=0;$i -lt $records.Count;$i++){if($i -ne $indexes[0]){$records[$i]}})
            }
            $columnAudited=$null -ne $AuditedColumns -and $AuditedColumns.ContainsKey([string]$section.name) -and $AuditedColumns[[string]$section.name]
            Assert-HwpInputRecordSubset $records -AuditedImages:$AuditedImages -AuditedClickFields:$AuditedClickFields -AuditedFormulaFields:$AuditedFormulaFields -AuditedPageNumber:$AuditedPageNumber -AuditedHyperlinks:$AuditedHyperlinks -AuditedColumns:$columnAudited -AuditedHeaderFooter:$AuditedHeaderFooter
        }
    }finally{$session.Dispose()}
}

function Assert-HwpTransientCellState {
    param($Source,$Worker)
    $count=0
    foreach($table in @($Source.Tables)){
        foreach($cell in @($table.cells)){
            if(([int]$cell.cellFlagsRaw -band 0x0500) -ne 0){$count++}
        }
    }
    $claimed=$Worker.status -ceq 'PENDING_AUDIT' -and @($Worker.audits) -ccontains 'cell_state'
    if($count -gt 0){
        if($Worker.engine -cne 'HwpForge Rust' -or -not $claimed -or
           $null -eq $Worker.PSObject.Properties['transientCellCount'] -or
           [long]$Worker.transientCellCount -ne $count){throw 'HWP-only table cell state was not independently verified.'}
    }elseif($claimed){throw 'Worker reported HWP-only cell state absent from the source.'}
    return $count
}

function Assert-HwpConversionPath {
    param([string]$Path)
    $current=[IO.Path]::GetFullPath($Path)
    while(-not [string]::IsNullOrWhiteSpace($current)){
        $item=Get-Item -LiteralPath $current -Force -ErrorAction SilentlyContinue
        if($null -ne $item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)){
            throw 'Conversion paths cannot traverse symbolic links or junctions.'
        }
        $parent=[IO.Directory]::GetParent($current)
        if($null -eq $parent){break};$current=$parent.FullName
    }
}

function Assert-HwpConvertedTableBounds {
    param([string]$Path)
    $scoped=Import-Module (Join-Path $PSScriptRoot 'HwpHwpxScopedEdit.psm1') -PassThru -ErrorAction Stop
    & $scoped {
        param($file)
        $stream=[IO.File]::Open($file,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
        try{
            $package=Read-ScopedPackage $stream
            $smallMarginOverflows=0
            foreach($part in $package.Sections){
                $ns=New-ScopedNamespaces $package.Xml[$part]
                foreach($table in $package.Xml[$part].SelectNodes('//hp:tbl',$ns)){
                    $overflow=$false
                    Assert-ScopedTableBounds $table $package -AllowTinyOuterMarginOverflow -OverflowObserved ([ref]$overflow)
                    if($overflow){$smallMarginOverflows++}
                }
            }
            return $smallMarginOverflows
        }finally{$stream.Dispose()}
    } $Path
}

# HwpForge's Python wheel materializes inherited padding as explicit padding.
# Restore only the source inheritance bit, after independently matching each
# table/cell and its effective padding. The normal full audit runs afterwards.
function Repair-HwpPythonCellMarginInheritance {
    param([string]$Path,$Source,$Actual)
    $sourceTables=@($Source.Tables);$actualTables=@($Actual.Tables)
    if($sourceTables.Count -ne $actualTables.Count){throw 'Converted table count differs.'}
    if($sourceTables.Count -eq 0){return $false}
    $changes=[Collections.Generic.List[object]]::new()
    $ordinals=@{}
    for($i=0;$i -lt $sourceTables.Count;$i++){
        $src=$sourceTables[$i];$dst=$actualTables[$i];$part=[string]$dst.section
        if(-not $ordinals.ContainsKey($part)){$ordinals[$part]=0}
        $ordinal=$ordinals[$part];$ordinals[$part]++
        if($src.rowCount -ne $dst.rowCount -or $src.columnCount -ne $dst.columnCount -or @($src.cells).Count -ne @($dst.cells).Count){throw 'Converted table dimensions differ.'}
        foreach($cell in $src.cells){
            $matches=@($dst.cells|Where-Object {$_.rowAddress -eq $cell.rowAddress -and $_.columnAddress -eq $cell.columnAddress})
            if($matches.Count -ne 1){throw 'Converted table cell address is missing or ambiguous.'}
            $found=$matches[0]
            foreach($name in @('rowSpan','columnSpan','width','height')){if($cell.$name -ne $found.$name){throw "Converted table cell $name differs."}}
            if(-not (Test-HwpConversionTextEqual $cell.text $found.text)){throw 'Converted table cell text differs.'}
            foreach($side in @('left','right','top','bottom')){
                $expected=if($cell.hasMargin){$cell.margins.$side}else{$src.innerMargins.$side}
                if($expected -ne $found.margins.$side){throw 'Converted effective table cell margin differs.'}
            }
            if([bool]$cell.hasMargin -ne [bool]$found.hasMargin){
                $changes.Add([pscustomobject]@{Part=$part;Table=$ordinal;Row=[int]$cell.rowAddress;Column=[int]$cell.columnAddress;Value=[int][bool]$cell.hasMargin})
            }
        }
    }
    if($changes.Count -eq 0){return $false}
    $zip=[IO.Compression.ZipFile]::Open($Path,[IO.Compression.ZipArchiveMode]::Update)
    try{
        foreach($group in @($changes|Group-Object Part)){
            $entry=$zip.GetEntry($group.Name)
            if($null -eq $entry -or $entry.Length -gt 100MB){throw 'Converted section cannot be safely repaired.'}
            $settings=[Xml.XmlReaderSettings]::new();$settings.DtdProcessing=[Xml.DtdProcessing]::Prohibit;$settings.XmlResolver=$null;$settings.MaxCharactersInDocument=100MB
            $input=$entry.Open();$reader=[Xml.XmlReader]::Create($input,$settings)
            try{$doc=[Xml.XmlDocument]::new();$doc.PreserveWhitespace=$true;$doc.XmlResolver=$null;$doc.Load($reader)}finally{$reader.Dispose();$input.Dispose()}
            $tables=@($doc.SelectNodes("//*[local-name()='tbl']"))
            foreach($change in $group.Group){
                if($change.Table -ge $tables.Count){throw 'Converted table node is missing.'}
                $nodes=@($tables[$change.Table].SelectNodes("./*[local-name()='tr']/*[local-name()='tc']")|Where-Object {
                    $a=$_.SelectSingleNode("./*[local-name()='cellAddr']")
                    $null -ne $a -and $a.GetAttribute('rowAddr') -ceq [string]$change.Row -and $a.GetAttribute('colAddr') -ceq [string]$change.Column
                })
                if($nodes.Count -ne 1){throw 'Converted table cell node is missing or ambiguous.'}
                $nodes[0].SetAttribute('hasMargin',[string]$change.Value)
            }
            $memory=[IO.MemoryStream]::new()
            try{
                $writerSettings=[Xml.XmlWriterSettings]::new();$writerSettings.Encoding=[Text.UTF8Encoding]::new($false);$writerSettings.CloseOutput=$false
                $writer=[Xml.XmlWriter]::Create($memory,$writerSettings)
                try{$doc.Save($writer)}finally{$writer.Dispose()}
                $bytes=$memory.ToArray()
            }finally{$memory.Dispose()}
            $name=$entry.FullName;$entry.Delete();$replacement=$zip.CreateEntry($name,[IO.Compression.CompressionLevel]::Optimal)
            $output=$replacement.Open();try{$output.Write($bytes,0,$bytes.Length)}finally{$output.Dispose()}
        }
    }finally{$zip.Dispose()}
    return $true
}

function Assert-HwpInputConversionContent {
    param($Source,$Actual,[switch]$AuditedImages)
    if($Actual.Status -notin @('PASS','PASS_WITH_WARNINGS') -or $Actual.DetectedKind -cne 'HWPX-ZIP'){
        throw 'Converted package is not readable HWPX.'
    }
    if(@($Source.Paragraphs).Count -ne @($Actual.Paragraphs).Count){throw 'Converted paragraph count differs.'}
    for($i=0;$i -lt @($Source.Paragraphs).Count;$i++){
        if(-not (Test-HwpConversionTextEqual $Source.Paragraphs[$i].text $Actual.Paragraphs[$i].text)){
            throw "Converted paragraph $i text differs from the HWP source."
        }
    }
    Assert-HwpInputStyles $Source $Actual
    if(@($Source.Sections).Count -ne @($Actual.Sections).Count){throw 'Converted section count differs.'}
    for($i=0;$i -lt @($Source.Sections).Count;$i++){
        $a=@($Source.Sections[$i].pageDefinitions);$b=@($Actual.Sections[$i].pageDefinitions)
        if($a.Count -ne 1 -or $b.Count -ne 1){throw 'Conversion requires one unambiguous page definition per section.'}
        if($a[0].orientation -cne $b[0].orientation -or $a[0].width.raw -ne $b[0].width.raw -or $a[0].height.raw -ne $b[0].height.raw){throw 'Converted page dimensions or orientation differ.'}
        if($a[0].bindingMethodCode -ne 0 -or $b[0].gutterType -cne 'LEFT_ONLY'){throw 'Advanced page binding is not independently verified for conversion.'}
        foreach($side in @('left','right','top','bottom','header','footer','gutter')){
            if($a[0].margins.$side.raw -ne $b[0].margins.$side.raw){throw "Converted page $side margin differs."}
        }
    }
    if(@($Source.Tables).Count -ne @($Actual.Tables).Count){throw 'Converted table count differs.'}
    for($i=0;$i -lt @($Source.Tables).Count;$i++){
        $a=$Source.Tables[$i];$b=$Actual.Tables[$i]
        if($a.rowCount -ne $b.rowCount -or $a.columnCount -ne $b.columnCount -or @($a.cells).Count -ne @($b.cells).Count){throw 'Converted table dimensions differ.'}
        if($a.cellSpacing -ne $b.cellSpacing){throw 'Converted table cell spacing differs.'}
        if($a.properties.pageBreak -cne $b.properties.pageBreak -or $a.properties.repeatHeader -ne $b.properties.repeatHeader){throw 'Converted table page splitting or header repetition differs.'}
        if(@($a.validZones).Count -gt 0){throw 'Table valid-zone styling is not independently verified for conversion.'}
        foreach($side in @('left','right','top','bottom')){if($a.innerMargins.$side -ne $b.innerMargins.$side){throw 'Converted table inner margin differs.'}}
        if(-not (Test-HwpConversionTextEqual (Get-HwpConversionBorderSignature $Source.Resources.borderFills $a.borderFillId $true) (Get-HwpConversionBorderSignature $Actual.Resources.borderFills $b.borderFillId $false))){throw 'Converted table border differs.'}
        foreach($cell in $a.cells){
            $matches=@($b.cells|Where-Object {$_.rowAddress -eq $cell.rowAddress -and $_.columnAddress -eq $cell.columnAddress})
            if($matches.Count -ne 1){throw 'Converted table cell address is missing or ambiguous.'}
            $found=$matches[0]
            foreach($name in @('rowSpan','columnSpan','width','height')){if($cell.$name -ne $found.$name){throw "Converted table cell $name differs."}}
            if(-not (Test-HwpConversionTextEqual $cell.text $found.text)){throw 'Converted table cell text differs.'}
            if($cell.lineWrapCode -ne 0){throw 'Advanced native cell wrapping is not independently verified.'}
            if($cell.verticalAlignment -cne $found.verticalAlignment -or $cell.textDirection -cne $found.textDirection -or $found.lineWrap -cne 'BREAK'){throw 'Converted cell alignment, direction or wrapping differs.'}
            foreach($flag in @('hasMargin','protect','header','editable','dirty')){
                if([bool]$cell.$flag -ne [bool]$found.$flag){throw "Converted table cell $flag flag differs."}
            }
            foreach($side in @('left','right','top','bottom')){
                $expected=if($cell.hasMargin){$cell.margins.$side}else{$a.innerMargins.$side}
                if($expected -ne $found.margins.$side){throw 'Converted effective table cell margin differs.'}
            }
            if(-not (Test-HwpConversionTextEqual (Get-HwpConversionBorderSignature $Source.Resources.borderFills $cell.borderFillId $true) (Get-HwpConversionBorderSignature $Actual.Resources.borderFills $found.borderFillId $false))){throw 'Converted table cell border differs.'}
        }
    }
    # A hash inventory alone cannot prove source picture-to-asset correspondence.
    $permittedControls=if($AuditedImages){@('tbl','pic')}else{@('tbl')}
    if(@($Source.Controls|Where-Object {$_.ctrlId -notin $permittedControls}).Count -gt 0 -or (-not $AuditedImages -and @($Source.BinaryAssets).Count -gt 0)){
        throw 'Source pictures, equations or binary assets need verified object correspondence; conversion is not promoted.'
    }
    return $true
}

function Get-HwpConversionBorderSignature {
    param($Resources,[long]$Id,[bool]$Native)
    if($Id -eq 0){return 'NONE'}
    $shape=Get-HwpConversionResource $Resources $Id
    if($Native -and ($shape.slashCode -ne 0 -or $shape.backSlashCode -ne 0)){throw 'HWP diagonal borders require further verified conversion mapping.'}
    $sig=[ordered]@{threeD=[bool]$shape.threeD;shadow=[bool]$shape.shadow;center=[bool]$shape.centerLine}
    $empty=-not ($shape.threeD -or $shape.shadow -or $shape.centerLine)
    foreach($side in @('Left','Right','Top','Bottom')){
        $line=$shape.borders.$side
        if($Native){
            $names=@('NONE','SOLID','DOT','DASH','DASH_DOT','DASH_DOT_DOT','LONG_DASH','CIRCLE','DOUBLE_SLIM','SLIM_THICK','THICK_SLIM','SLIM_THICK_SLIM','WAVE','DOUBLEWAVE','THICK3D','THICKREV3D','3D','REV3D')
            $code=[int]$line.typeCode
            if($code -lt 0 -or $code -ge $names.Count){throw 'This HWP border pattern is not independently verified for conversion.'}
            $type=$names[$code]
        }else{$type=[string]$line.type}
        $sig[$side]=$type
        if($type -cne 'NONE'){$empty=$false;$sig[$side+'Width']=$line.widthMm;$sig[$side+'Color']=([string]$line.color).ToUpperInvariant()}
    }
    if($Native -and ($shape.fill.typeRaw -notin @(0,1) -or ($null -ne $shape.fill.solid -and $shape.fill.solid.patternType -ne -1))){throw 'Advanced HWP fill is not independently verified for conversion.'}
    if($null -ne $shape.fill.gradient -or $null -ne $shape.fill.image){throw 'Advanced HWPX fill cannot be certified for conversion.'}
    $background=if($null -eq $shape.fill.solid){'NONE'}else{([string]$shape.fill.solid.backgroundColor).ToUpperInvariant()}
    $sig['background']=$background
    if($background -cne 'NONE'){$empty=$false}
    if($empty){return 'NONE'}
    return ($sig|ConvertTo-Json -Compress)
}

function Get-HwpConversionResource {
    param($Resources,[long]$Id)
    $matches=@($Resources|Where-Object {$_.id -eq $Id})
    if($matches.Count -ne 1){throw 'Missing or ambiguous font/paragraph resource during conversion verification.'}
    return $matches[0]
}

function Get-HwpConversionCharSignature {
    param($Shape,[bool]$Native,$Resources)
    $result=[ordered]@{size=$Shape.fontSizeRaw;color=([string]$Shape.textColor).ToUpperInvariant();shade=([string]$Shape.shadeColor).ToUpperInvariant()}
    foreach($name in @('bold','italic','emboss','engrave','superscript','subscript','useFontSpace','kerning')){$result[$name]=[bool]$Shape.attributes.$name}
    foreach($lang in @('Hangul','Latin','Hanja','Japanese','Other','Symbol','User')){$result['font'+$lang]=[string]$Shape.resolvedFontNames.$lang}
    $result['border']=Get-HwpConversionBorderSignature $Resources.borderFills $Shape.borderFillId $Native
    if($Native){
        $strikeFlag=([uint32]$Shape.attributesRaw -shr 18) -band 7
        if($strikeFlag -notin @(0,1)){throw 'Unsupported HWP strikeout properties.'}
        $allowed=[uint32]0x4201FFFF
        if($strikeFlag -eq 1){$allowed=$allowed -bor [uint32]0x3C040000}
        $unknownMask=[uint32]::MaxValue -bxor $allowed
        if(([uint32]$Shape.attributesRaw -band $unknownMask) -ne 0 -or $Shape.attributes.outlineCode -ne 0 -or $Shape.attributes.shadowCode -ne 0){throw 'Advanced font effects are not independently verified for HWP conversion.'}
        foreach($name in @('ratios','spacings','relativeSizes','offsets')){
            foreach($lang in @('Hangul','Latin','Hanja','Japanese','Other','Symbol','User')){$result[$name+$lang]=[int]$Shape.$name.$lang}
        }
        $type=@('NONE','BOTTOM','CENTER','TOP')[[int]$Shape.attributes.underlineTypeCode]
        if($strikeFlag -eq 1 -and $type -ceq 'CENTER'){$type='NONE'}
        $result['underline']=$type
        if($type -cne 'NONE'){
            $underlineShapes=@('SOLID','DOT','DASH','DASH_DOT','DASH_DOT_DOT','LONG_DASH','CIRCLE','DOUBLE_SLIM','SLIM_THICK','THICK_SLIM','SLIM_THICK_SLIM','WAVE')
            $shapeCode=[int]$Shape.attributes.underlineShapeCode
            if($shapeCode -lt 0 -or $shapeCode -ge $underlineShapes.Count){throw 'Unsupported native underline shape.'}
            $result['underlineShape']=$underlineShapes[$shapeCode];$result['underlineColor']=([string]$Shape.underlineColor).ToUpperInvariant()
        }
        $result['strikeout']='NONE'
        if($strikeFlag -eq 1){
            $shapeCode=([uint32]$Shape.attributesRaw -shr 26) -band 15
            $strikeShapes=@('SOLID','DOT','DASH','DASH_DOT','DASH_DOT_DOT','LONG_DASH','CIRCLE','DOUBLE_SLIM','SLIM_THICK','THICK_SLIM','SLIM_THICK_SLIM','WAVE')
            if($shapeCode -ge $strikeShapes.Count -or [string]::IsNullOrEmpty([string]$Shape.strikeColor) -or $Shape.strikeColor -ceq 'NONE'){throw 'Unsupported HWP strikeout shape or color.'}
            $result['strikeout']=$strikeShapes[$shapeCode];$result['strikeoutColor']=([string]$Shape.strikeColor).ToUpperInvariant()
        }
    }else{
        foreach($pair in @(@('ratios','ratio'),@('spacings','spacing'),@('relativeSizes','relSz'),@('offsets','offset'))){
            $nodes=@($Shape.properties.children|Where-Object element -CEQ $pair[1])
            if($nodes.Count -ne 1){throw 'Converted language font geometry is missing.'}
            foreach($lang in @('Hangul','Latin','Hanja','Japanese','Other','Symbol','User')){$result[$pair[0]+$lang]=[int]$nodes[0].attributes.($lang.ToLowerInvariant())}
        }
        $underline=@($Shape.properties.children|Where-Object element -CEQ 'underline')
        if($underline.Count -ne 1){throw 'Converted underline style cannot be verified.'}
        $result['underline']=[string]$underline[0].attributes.type
        if($result['underline'] -cne 'NONE'){$result['underlineShape']=[string]$underline[0].attributes.shape;$result['underlineColor']=([string]$underline[0].attributes.color).ToUpperInvariant()}
        $strikeout=@($Shape.properties.children|Where-Object element -CEQ 'strikeout')
        if($strikeout.Count -ne 1){throw 'Converted strikeout style cannot be verified.'}
        $result['strikeout']=[string]$strikeout[0].attributes.shape
        if($result['strikeout'] -cne 'NONE'){$result['strikeoutColor']=([string]$strikeout[0].attributes.color).ToUpperInvariant()}
    }
    return ($result|ConvertTo-Json -Depth 4 -Compress)
}

function Assert-HwpInputStyles {
    param($Source,$Actual)
    $nativeChars=@{};$xmlChars=@{}
    foreach($p in $Source.Paragraphs){foreach($r in $p.charShapeRuns){$nativeChars[[long]$r.charShapeId]=$null}}
    foreach($id in @($nativeChars.Keys)){$nativeChars[$id]=Get-HwpConversionCharSignature (Get-HwpConversionResource $Source.Resources.charShapes $id) $true $Source.Resources}
    foreach($p in $Actual.Paragraphs){foreach($r in $p.charShapeRuns){$xmlChars[[long]$r.charShapeId]=$null}}
    foreach($id in @($xmlChars.Keys)){$xmlChars[$id]=Get-HwpConversionCharSignature (Get-HwpConversionResource $Actual.Resources.charShapes $id) $false $Actual.Resources}
    for($i=0;$i -lt @($Source.Paragraphs).Count;$i++){
        $a=$Source.Paragraphs[$i];$b=$Actual.Paragraphs[$i]
        if(([int]$a.breakTypeRaw -band 4) -ne $(if($b.pageBreak){4}else{0}) -or ([int]$a.breakTypeRaw -band 8) -ne $(if($b.columnBreak){8}else{0})){throw 'Converted paragraph page/column break differs.'}
        $s=Get-HwpConversionResource $Source.Resources.paraShapes $a.paraShapeId
        $t=Get-HwpConversionResource $Actual.Resources.paraShapes $b.paraShapeId
        if(-not (Test-HwpConversionTextEqual (Get-HwpConversionBorderSignature $Source.Resources.borderFills $s.borderFillId $true) (Get-HwpConversionBorderSignature $Actual.Resources.borderFills $t.borderFillId $false))){throw 'Converted paragraph border differs.'}
        if($s.alignment -cne $t.alignment -or $s.indent.point -ne $t.indent.point){throw 'Converted paragraph alignment or indent differs.'}
        foreach($side in @('left','right','before','after')){if($s.margins.$side.point -ne $t.margins.$side.point){throw 'Converted paragraph margin differs.'}}
        $lineType=if($s.lineSpacing.type -ceq 'MINIMUM'){'AT_LEAST'}else{$s.lineSpacing.type}
        if($lineType -cnotin @('PERCENT','FIXED','BETWEEN_LINES','AT_LEAST')){throw 'Unsupported paragraph line spacing type.'}
        if($lineType -cne 'PERCENT' -and ($null -eq $s.lineSpacing.measurement -or $null -eq $t.lineSpacing.measurement)){throw 'Missing paragraph line spacing measurement.'}
        $sourceLineValue=if($lineType -ceq 'PERCENT'){$s.lineSpacing.value}else{$s.lineSpacing.measurement.point}
        $lineValue=if($lineType -ceq 'PERCENT'){$t.lineSpacing.value}else{$t.lineSpacing.measurement.point}
        if($lineType -cne $t.lineSpacing.type -or $sourceLineValue -ne $lineValue){throw 'Converted paragraph line spacing differs.'}
        $shapeXml=[Xml.XmlDocument]::new();$shapeXml.XmlResolver=$null;$shapeXml.LoadXml($t.properties.xml)
        $breaks=$shapeXml.DocumentElement.SelectSingleNode('*[local-name()="breakSetting"]')
        foreach($flag in @('widowOrphan','keepWithNext','keepLines','pageBreakBefore')){
            if($null -eq $breaks -or [bool]$s.$flag -ne ($breaks.GetAttribute($flag) -cin @('1','true'))){throw 'Converted paragraph break setting differs.'}
        }
        if($s.breakNonLatinWordCode -notin @(0,1) -or $breaks.GetAttribute('breakNonLatinWord') -cne @('BREAK_WORD','KEEP_WORD')[[int]$s.breakNonLatinWordCode]){throw 'Converted Korean word wrapping differs.'}
        if($s.breakLatinWordCode -notin @(0,1,2) -or $breaks.GetAttribute('breakLatinWord') -cne @('KEEP_WORD','HYPHENATION','BREAK_WORD')[[int]$s.breakLatinWordCode]){throw 'Converted Latin word wrapping differs.'}
        $auto=$shapeXml.DocumentElement.SelectSingleNode('*[local-name()="autoSpacing"]')
        if($null -eq $auto -or [bool]$s.autoSpacing.eAsianEnglish -ne ($auto.GetAttribute('eAsianEng') -cin @('1','true')) -or [bool]$s.autoSpacing.eAsianNumber -ne ($auto.GetAttribute('eAsianNum') -cin @('1','true'))){throw 'Converted paragraph automatic spacing differs.'}
        if([bool]$s.snapToGrid -ne ($shapeXml.DocumentElement.GetAttribute('snapToGrid') -cin @('1','true'))){throw 'Converted paragraph grid setting differs.'}
        $left=@($a.charShapeRuns);$right=@($b.charShapeRuns)
        if($left.Count -eq 0 -or $right.Count -eq 0 -or $left[0].textStart -ne 0 -or $right[0].start -ne 0){throw 'Missing initial font run during conversion verification.'}
        if($a.text.Length -eq 0){
            # Hidden control runs can precede the run for the paragraph mark.
            # If an object begins the paragraph and has a different font, its
            # own run must remain distinct and independently match as well.
            if((([uint32]$a.controlMask -band 0x1800) -ne 0) -and (([uint32]$a.controlMask -band 4) -eq 0) -and $left.Count -gt 1){
                $firstFont=$nativeChars[[long]$left[0].charShapeId];$lastFont=$nativeChars[[long]$left[-1].charShapeId]
                if(-not (Test-HwpConversionTextEqual $firstFont $lastFont)){
                    if($right.Count -lt 2){throw 'Converted object and paragraph mark fonts are not independently represented.'}
                    if(-not (Test-HwpConversionTextEqual $firstFont $xmlChars[[long]$right[0].charShapeId])){throw 'Converted object run font properties differ.'}
                }
            }
            if(-not (Test-HwpConversionTextEqual $nativeChars[[long]$left[-1].charShapeId] $xmlChars[[long]$right[-1].charShapeId])){throw 'Converted empty paragraph font properties differ.'}
            continue
        }
        $positions=[Collections.Generic.SortedSet[long]]::new()
        foreach($r in $left){if($null -eq $r.textStart){throw 'Invalid raw font run offset.'};$null=$positions.Add([long]$r.textStart)}
        foreach($r in $right){$null=$positions.Add([long]$r.start)}
        $li=0;$ri=0
        foreach($position in $positions){
            if($position -ge $a.text.Length){continue}
            while($li+1 -lt $left.Count -and $left[$li+1].textStart -le $position){$li++}
            while($ri+1 -lt $right.Count -and $right[$ri+1].start -le $position){$ri++}
            if(-not (Test-HwpConversionTextEqual $nativeChars[[long]$left[$li].charShapeId] $xmlChars[[long]$right[$ri].charShapeId])){throw "Converted paragraph $i font properties differ."}
        }
    }
}

function Copy-HwpNativeWorkerForExecution {
    param([Parameter(Mandatory)][string]$Source,[Parameter(Mandatory)][string]$Workspace,
        [Parameter(Mandatory)][string]$ExpectedSha256,[switch]$MakeExecutable)
    Assert-HwpConversionPath $Source
    Assert-HwpConversionPath $Workspace
    if($ExpectedSha256 -cnotmatch '^[0-9a-f]{64}$'){throw 'Invalid native worker checksum.'}
    $target=Join-Path $Workspace '.hwp-native-worker'
    Assert-HwpConversionPath $target
    $input=[IO.File]::Open($Source,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    try{
        if($input.Length -le 0 -or $input.Length -gt 100MB){throw 'Native worker size is invalid.'}
        $output=[IO.File]::Open($target,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
        try{$input.CopyTo($output);$output.Flush($true)}finally{$output.Dispose()}
    }finally{$input.Dispose()}
    if((Get-HwpSha256 $target) -cne $ExpectedSha256){throw 'Native worker copy checksum differs.'}
    if($MakeExecutable){
        $start=[Diagnostics.ProcessStartInfo]::new()
        $start.FileName='/bin/chmod';$start.UseShellExecute=$false;$start.CreateNoWindow=$true
        $start.ArgumentList.Add('u=rwx,go=');$start.ArgumentList.Add($target)
        $process=[Diagnostics.Process]::new();$process.StartInfo=$start
        try{
            $null=$process.Start()
            if(-not $process.WaitForExit(5000)){$process.Kill();$process.WaitForExit();throw 'Setting native worker permissions timed out.'}
            if($process.ExitCode -ne 0){throw 'Setting native worker permissions failed.'}
        }finally{$process.Dispose()}
        if((Get-HwpSha256 $target) -cne $ExpectedSha256){throw 'Native worker changed while preparing execution.'}
    }
    return $target
}

function Invoke-HwpInputWorker {
    param([string]$InputPath,[string]$OutputPath,[string]$Workspace,[ValidateRange(1,120)][int]$TimeoutSeconds=60,
        [ValidateSet('convert_hwp.py','convert_pdf.py')][string]$WorkerName='convert_hwp.py',[string[]]$ExtraArguments=@())
    $report=Join-Path $Workspace 'worker.json'
    $native=$null
    if($WorkerName -ceq 'convert_hwp.py'){
        $vendor=Join-Path $PSScriptRoot '../../vendor/native-hwp-convert'
        $manifest=Join-Path $vendor 'manifest.json'
        if(Test-Path -LiteralPath $manifest -PathType Leaf){
            $spec=Get-Content -LiteralPath $manifest -Raw -Encoding UTF8 | ConvertFrom-Json
            $platform='';$expected=''
            if([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and [string][Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ceq 'X64'){$platform='windows-x64';$expected='windows-x64/contentrium-hwp-convert.exe'}
            elseif([Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([Runtime.InteropServices.OSPlatform]::OSX)){
                $arch=[string][Runtime.InteropServices.RuntimeInformation]::OSArchitecture
                if($arch -ceq 'Arm64'){$platform='macos-arm64';$expected='macos-arm64/contentrium-hwp-convert'}
                elseif($arch -ceq 'X64'){$platform='macos-x64';$expected='macos-x64/contentrium-hwp-convert'}
            }
            $entries=@($spec.artifacts|Where-Object {$_.platform -ceq $platform})
            if($entries.Count -gt 1){throw 'Ambiguous bundled native converter manifest.'}
            if($platform -and $entries.Count -eq 1){
                if($entries[0].file -cne $expected){throw 'Invalid bundled native converter manifest.'}
                $native=Join-Path $vendor $entries[0].file
                Assert-HwpConversionPath $native
                if(-not (Test-Path -LiteralPath $native -PathType Leaf) -or (Get-HwpSha256 $native) -cne $entries[0].sha256){throw 'Bundled native converter is missing or has an invalid SHA-256.'}
            }
        }
    }
    if($null -ne $native){
        $executable=if($platform -in @('macos-arm64','macos-x64')){Copy-HwpNativeWorkerForExecution -Source $native -Workspace $Workspace -ExpectedSha256 ([string]$entries[0].sha256) -MakeExecutable}else{$native}
        $arguments=@('--input',$InputPath,'--output',$OutputPath,'--report',$report,'--candidate-mode','image-audit')
    }else{
        $python=$null
        foreach($name in @('python3','python')){
            $candidate=Get-Command $name -CommandType Application -ErrorAction SilentlyContinue|Select-Object -First 1
            if($null -ne $candidate -and $candidate.Source -notmatch '[\\/]WindowsApps[\\/]'){$python=$candidate;break}
        }
        if($null -eq $python){throw 'Offline HWP conversion requires CPython 3.9+ on this platform; Hancom will not be started.'}
        $executable=$python.Source
        $arguments=@('-I','-S','-B',(Join-Path $PSScriptRoot ('../'+$WorkerName)),'--input',$InputPath,'--output',$OutputPath,'--scratch',$Workspace,'--report',$report)+$ExtraArguments
    }
    $start=[Diagnostics.ProcessStartInfo]::new()
    $start.FileName=$executable;$start.UseShellExecute=$false;$start.CreateNoWindow=$true
    $start.RedirectStandardOutput=$true;$start.RedirectStandardError=$true
    $start.WorkingDirectory=$Workspace
    $start.EnvironmentVariables['TEMP']=$Workspace;$start.EnvironmentVariables['TMP']=$Workspace
    if($start.PSObject.Properties.Name -contains 'ArgumentList'){
        foreach($arg in $arguments){$start.ArgumentList.Add($arg)}
    }else{
        $quoted=@(foreach($arg in $arguments){'"'+([regex]::Replace(([regex]::Replace($arg,'(\\*)"','$1$1\"')),'(\\+)$','$1$1'))+'"'})
        $start.Arguments=$quoted -join ' '
    }
    $process=[Diagnostics.Process]::new();$process.StartInfo=$start
    try {
        $null=$process.Start();$stdout=$process.StandardOutput.ReadToEndAsync();$stderr=$process.StandardError.ReadToEndAsync()
        if(-not $process.WaitForExit($TimeoutSeconds*1000)){$process.Kill();$process.WaitForExit();throw 'HWP conversion timed out; source preserved.'}
        $outText=$stdout.GetAwaiter().GetResult();$errorText=$stderr.GetAwaiter().GetResult()
        if(-not (Test-Path -LiteralPath $report -PathType Leaf) -or (Get-Item -LiteralPath $report).Length -gt 2MB){throw 'HWP worker did not provide a bounded verification report.'}
        $r=[IO.File]::ReadAllText($report,[Text.UTF8Encoding]::new($false,$true))|ConvertFrom-Json
        $pending=$false
        if($null -ne $native -and $r.status -ceq 'PENDING_AUDIT' -and $r.engine -ceq 'HwpForge Rust' -and $null -ne $r.PSObject.Properties['warningCount'] -and $null -ne $r.PSObject.Properties['audits']){
            $audits=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal);$valid=$true
            foreach($name in @($r.audits)){if([string]$name -cnotin @('image','click','formula','page_number','hyperlink','cell_state','header_footer') -or -not $audits.Add([string]$name)){$valid=$false}}
            $expected=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            if($audits.Contains('image')){$null=$expected.Add('image.geometry.audit_pending: picture source correspondence and rendering require independent verification')}
            if($audits.Contains('formula')){$null=$expected.Add('field.formula.audit_pending: formula field output requires independent preservation verification')}
            if($audits.Contains('cell_state')){$null=$expected.Add('table.cell.state.audit_pending: HWP-only cell state requires independent verification and disclosure')}
            foreach($w in @($r.warnings)){if($w.code -cne 'PROJECTION_FALLBACK' -or -not $expected.Remove([string]$w.message)){$valid=$false}}
            $pending=$valid -and $audits.Count -gt 0 -and $r.warningCount -eq @($r.warnings).Count -and $expected.Count -eq 0
        }
        if($process.ExitCode -ne 0 -or ($r.status -cne 'PASS' -and -not $pending)){
            $codes=@($r.warnings|ForEach-Object {if($null -ne $_.PSObject.Properties['code']){[string]$_.code}}|Select-Object -Unique)
            if($null -ne $r.PSObject.Properties['reasonCodes'] -and @($r.reasonCodes) -ccontains 'UNVERIFIED_CELL_FLAGS'){$codes+=@('UNVERIFIED_CELL_FLAGS')}
            $details=if($codes.Count){' ('+($codes -join ', ')+')'}else{''}
            if($null -ne $r.PSObject.Properties['formulaHeaders'] -and $null -ne $r.formulaHeaders){
                $details+=' Formula field headers read: '+[string]$r.formulaHeaders.parsed+'; rejected: '+[string]$r.formulaHeaders.rejected+'. This formula or another document feature is not supported.'
            }
            throw ('HWP conversion refused: '+[string]$r.error+$details)
        }
        if(-not $pending -and @($r.warnings).Count -ne 0){throw 'HWP conversion reported unsupported content.'}
        return $r
    }finally{$process.Dispose()}
}

function Write-HwpConversionCandidate {
    param([string]$Candidate,[string]$Output,[string]$ExpectedSha256)
    Assert-HwpConversionPath $Output
    $capture=[IO.File]::Open($Candidate,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    try{
        if($capture.Length -gt 100MB){throw 'Conversion candidate exceeds its bound.'}
        $bytes=[byte[]]::new([int]$capture.Length);$offset=0
        while($offset -lt $bytes.Length){$read=$capture.Read($bytes,$offset,$bytes.Length-$offset);if($read -eq 0){throw 'Conversion candidate truncated before commit.'};$offset+=$read}
        if($capture.ReadByte() -ne -1){throw 'Conversion candidate grew before commit.'}
    }finally{$capture.Dispose()}
    $sha=[Security.Cryptography.SHA256]::Create()
    try{$byteHash=([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-','').ToLowerInvariant()}finally{$sha.Dispose()}
    if($byteHash -cne $ExpectedSha256){throw 'Conversion candidate bytes changed before commit.'}
    $destination=$null;$created=$false
    try{
        $destination=[IO.File]::Open($Output,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
        $created=$true
        $destination.Write($bytes,0,$bytes.Length);$destination.Flush($true)
    }catch{
        if($null -ne $destination){$destination.Dispose();$destination=$null}
        if($created){Assert-HwpConversionPath $Output;[IO.File]::Delete($Output)}
        throw
    }finally{if($null -ne $destination){$destination.Dispose()}}
}

function Invoke-HwpToHwpx {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$LiteralPath,
        [Parameter(Mandatory)][string]$OutputPath
    )
    $workspace='';$workspaceOwned=$false;$sourceStream=$null;$result=$null
    try {
        $kind=Get-HwpFileKind -LiteralPath $LiteralPath
        if(-not $kind.ExtensionMatches -or $kind.DetectedKind -cne 'HWP-BINARY'){throw 'Conversion input must be an HWP/HWT 5.x compound file, not a renamed file.'}
        $output=[IO.Path]::GetFullPath($OutputPath)
        if([IO.Path]::GetExtension($output).ToLowerInvariant() -cne '.hwpx'){throw 'Conversion output must use .hwpx.'}
        if(Test-Path -LiteralPath $output){throw 'Conversion never overwrites an existing result.'}
        $directory=[IO.Path]::GetDirectoryName($output)
        if(-not (Test-Path -LiteralPath $directory -PathType Container)){throw 'Conversion output directory does not exist.'}
        Assert-HwpConversionPath $output
        $sourceStream=[IO.File]::Open($kind.Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
        if($sourceStream.Length -gt 100MB){throw 'HWP conversion input exceeds 100 MiB.'}
        $sha=[Security.Cryptography.SHA256]::Create()
        try{$sourceHash=([BitConverter]::ToString($sha.ComputeHash($sourceStream))).Replace('-','').ToLowerInvariant()}finally{$sha.Dispose()}
        $sourceStream.Position=0
        $workspace=Join-Path $directory ('.hwp-convert-'+[guid]::NewGuid().ToString('N'))
        $null=New-Item -ItemType Directory -Path $workspace -ErrorAction Stop
        $workspaceOwned=$true
        Assert-HwpConversionPath $workspace
        $snapshot=Join-Path $workspace 'source.hwp'
        $copy=[IO.File]::Open($snapshot,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
        try{$sourceStream.CopyTo($copy)}finally{$copy.Dispose()}
        if((Get-HwpSha256 $snapshot) -cne $sourceHash){throw 'HWP input changed while taking its read-only snapshot.'}
        $source=Get-HwpPortableInspection -LiteralPath $snapshot -ExpectedSha256 $sourceHash -MaximumFileBytes 104857600
        if($source.Status -notin @('PASS','PASS_WITH_WARNINGS')){throw ($source.Errors -join ' ')}
        $candidate=Join-Path $workspace 'candidate.hwpx'
        $worker=Invoke-HwpInputWorker -InputPath $snapshot -OutputPath $candidate -Workspace $workspace
        $transientCellCount=Assert-HwpTransientCellState -Source $source.Data -Worker $worker
        $actual=Get-HwpInspection -LiteralPath $candidate
        if($actual.Sha256 -cne $worker.outputSha256){throw 'Converted candidate differs from worker output.'}
        if($worker.engine -ceq 'HwpForge' -and (Repair-HwpPythonCellMarginInheritance -Path $candidate -Source $source.Data -Actual $actual)){
            $actual=Get-HwpInspection -LiteralPath $candidate
        }
        if($worker.engine -ceq 'HwpForge Rust' -and $null -ne $worker.PSObject.Properties['nativeHyphenMappingUnverified'] -and $worker.nativeHyphenMappingUnverified -eq $true){
            Import-Module (Join-Path $PSScriptRoot 'HwpHyphenAudit.psm1') -ErrorAction Stop
            $null=Assert-HwpHyphenConversionForAudit -SourcePath $snapshot -Source $source.Data -CandidatePath $candidate
        }
        $imageAudited=$false
        if($worker.status -ceq 'PENDING_AUDIT' -and @($worker.audits) -ccontains 'image'){
            Import-Module (Join-Path $PSScriptRoot 'HwpImageAudit.psm1') -ErrorAction Stop
            $imageCount=Assert-HwpImageConversionForAudit -SourcePath $snapshot -Source $source.Data -CandidatePath $candidate
            if($imageCount -le 0){throw 'Independent image audit produced no verified pictures.'}
            $imageAudited=$true
        }
        $clickAudited=$false
        if($worker.status -ceq 'PENDING_AUDIT' -and @($worker.audits) -ccontains 'click'){
            Import-Module (Join-Path $PSScriptRoot 'HwpClickHereAudit.psm1') -ErrorAction Stop
            $clickCount=Assert-HwpClickConversionForAudit -SourcePath $snapshot -Source $source.Data -CandidatePath $candidate
            if($clickCount -le 0){throw 'Independent click field audit produced no verified fields.'}
            $clickAudited=$true
        }
        $formulaAudited=$false
        if($worker.status -ceq 'PENDING_AUDIT' -and @($worker.audits) -ccontains 'formula'){
            Import-Module (Join-Path $PSScriptRoot 'HwpFormulaAudit.psm1') -ErrorAction Stop
            $formulaCount=Assert-HwpFormulaConversionForAudit -SourcePath $snapshot -Source $source.Data -CandidatePath $candidate
            if($formulaCount -le 0){throw 'Independent formula field audit produced no verified fields.'}
            $formulaAudited=$true
        }
        $pageNumberAudited=$false
        if($worker.status -ceq 'PENDING_AUDIT' -and @($worker.audits) -ccontains 'page_number'){
            Import-Module (Join-Path $PSScriptRoot 'HwpPageNumberAudit.psm1') -ErrorAction Stop
            $pageNumberCount=Assert-HwpPageNumberConversionForAudit -SourcePath $snapshot -Source $source.Data -CandidatePath $candidate
            if($pageNumberCount -le 0){throw 'Independent page-number audit found no verified controls.'}
            $pageNumberAudited=$true
        }
        $hyperlinkAudited=$false
        if($worker.status -ceq 'PENDING_AUDIT' -and @($worker.audits) -ccontains 'hyperlink'){
            Import-Module (Join-Path $PSScriptRoot 'HwpHyperlinkAudit.psm1') -ErrorAction Stop
            $linkCount=Assert-HwpHyperlinkConversionForAudit -SourcePath $snapshot -Source $source.Data -CandidatePath $candidate
            if($linkCount -lt 1 -or $linkCount -gt 1024){throw 'Independent hyperlink audit did not verify the links.'}
            $hyperlinkAudited=$true
        }
        $headerFooterAudited=$false
        if($worker.status -ceq 'PENDING_AUDIT' -and @($worker.audits) -ccontains 'header_footer'){
            Import-Module (Join-Path $PSScriptRoot 'HwpHeaderFooterAudit.psm1') -ErrorAction Stop
            $count=Assert-HwpHeaderFooterConversionForAudit -SourcePath $snapshot -Source $source.Data -CandidatePath $candidate
            if($count -lt 1 -or $count -gt 1024){throw 'Independent header/footer audit did not verify the controls.'}
            $headerFooterAudited=$true
        }
        Import-Module (Join-Path $PSScriptRoot 'HwpSectionPresentationAudit.psm1') -ErrorAction Stop
        $sectionPresentations=Assert-HwpSectionPresentationConversionForAudit -SourcePath $snapshot -Source $source.Data -CandidatePath $candidate
        Import-Module (Join-Path $PSScriptRoot 'HwpColumnAudit.psm1') -ErrorAction Stop
        $columns=Assert-HwpColumnConversionForAudit -SourcePath $snapshot -Source $source.Data -CandidatePath $candidate
        $null=Assert-HwpInputConversionContent -Source $source.Data -Actual $actual -AuditedImages:$imageAudited
        Assert-HwpInputStructure $snapshot $source.Data -AuditedImages:$imageAudited -AuditedClickFields:$clickAudited -AuditedFormulaFields:$formulaAudited -AuditedPageNumber:$pageNumberAudited -AuditedHyperlinks:$hyperlinkAudited -AuditedHeaderFooter:$headerFooterAudited -AuditedSectionPresentations $sectionPresentations -AuditedColumns $columns
        $smallMarginOverflows=Assert-HwpConvertedTableBounds $candidate
        if((Get-HwpSha256 $kind.Path) -cne $sourceHash -or (Get-HwpSha256 $snapshot) -cne $sourceHash){throw 'HWP source changed during conversion.'}
        Assert-HwpConversionPath $output
        if((Get-HwpSha256 $candidate) -cne $actual.Sha256){throw 'HWPX candidate changed during verification.'}
        Write-HwpConversionCandidate -Candidate $candidate -Output $output -ExpectedSha256 $actual.Sha256
        $layoutWarning='HWP 원본을 보존하고 HWPX 작업본을 만들었습니다. 실제 한컴 조판·인쇄는 검증하지 않았습니다.'
        if(@($source.Data.Tables).Count -gt 0 -and $worker.engine -cne 'HwpForge Rust'){$layoutWarning+=' 표의 원본 위치 기준과 이동값 일치는 아직 검증하지 못했습니다.'}
        $result=New-HwpResult -Status PASS_WITH_WARNINGS -Command convert-hwpx -Data ([pscustomobject]@{
            SourcePath=$kind.Path;SourceSha256=$sourceHash;OutputPath=$output;OutputSha256=$actual.Sha256
            Engine=$(if($worker.engine -ceq 'HwpForge Rust'){'HwpForge Rust 0.16.11'}else{'HwpForge 0.16.11'});Offline=$true;NativeLayoutVerified=$false;TemporaryPath=$workspace
        }) -Warnings @($layoutWarning)
        if($formulaAudited){$result.Warnings+=@('수식 명령과 저장된 결과는 대조했으나 한컴에서 수식 재계산 동작은 검증하지 않았습니다.')}
        if($transientCellCount -gt 0){$result.Warnings+=@("표 셀 ${transientCellCount}개의 HWP 작업 상태값은 한컴의 HWPX 저장 방식과 같이 전달되지 않습니다. 원본 HWP는 보존했으며 한컴에서의 실제 표시·편집 상태는 확인이 필요합니다.")}
        if($smallMarginOverflows -gt 0){$result.Warnings+=@("표 ${smallMarginOverflows}개의 바깥 여백이 본문 영역을 최대 8 HWP 단위(약 0.03mm) 벗어납니다. 표 자체는 영역 안에 있으나 실제 한컴 배치와 인쇄는 확인이 필요합니다.")}
        if($worker.engine -ceq 'HwpForge Rust' -and $null -ne $worker.PSObject.Properties['nativeHyphenMappingUnverified'] -and $worker.nativeHyphenMappingUnverified -eq $true){$result.Warnings+=@('특수 하이픈은 공개 형식 자료와 설치된 한컴 구성요소의 태그를 기준으로 보존했으며 실제 한컴 저장·표시는 아직 검증하지 못했습니다.')}
    }catch{
        $result=New-HwpResult -Status BLOCKED -Command convert-hwpx -Data ([pscustomobject]@{TemporaryPath=$workspace}) -Errors @($_.Exception.Message)
    }finally{
        if($null -ne $sourceStream){$sourceStream.Dispose()}
        if($workspaceOwned -and $workspace -and (Test-Path -LiteralPath $workspace)){
            try {
                Assert-HwpConversionPath $workspace
                if(@(Get-ChildItem -LiteralPath $workspace -Recurse -Force|Where-Object {$_.Attributes -band [IO.FileAttributes]::ReparsePoint}).Count){throw 'Workspace contains a link; cleanup refused.'}
                [IO.Directory]::Delete($workspace,$true)
                if($null -ne $result){$result.Data.TemporaryPath=''}
            }catch{
                if($null -ne $result){$result.Warnings+=@('Temporary conversion workspace could not be safely removed: '+$workspace)}
            }
        }
    }
    return $result
}

Export-ModuleMember -Function @('Invoke-HwpToHwpx','Assert-HwpInputConversionContent','Assert-HwpConversionPath','Invoke-HwpInputWorker','Write-HwpConversionCandidate')
