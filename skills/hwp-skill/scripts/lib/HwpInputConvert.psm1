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
    param($Records,[switch]$AuditedImages,[switch]$AuditedClickFields,[switch]$AuditedFormulaFields,[switch]$AuditedPageNumber,[switch]$AuditedHyperlinks,[switch]$AuditedColumns,[switch]$AuditedHeaderFooter,[switch]$AuditedSectionOptions,[switch]$AuditedLines,[switch]$AuditedDynamicFields,[switch]$AuditedInlineMarks,[switch]$AuditedClickPrompts,[switch]$AuditedRectangles)
    foreach($record in $Records){
        $allowed=@(0x42,0x43,0x44,0x45,0x47,0x48,0x49,0x4A,0x4B,0x4D)
        if($AuditedImages){$allowed+=@(0x4C,0x55)}
        if($AuditedLines){$allowed+=@(0x4C,0x4E)}
        if($AuditedRectangles){$allowed+=@(0x4C,0x4F)}
        if($AuditedClickFields){$allowed+=0x57}
        if($record.tagId -notin $allowed){throw 'Source record has no independent conversion preservation check.'}
        if($record.tagId -eq 0x47){
            if($record.payload.Length -lt 8 -and !($AuditedInlineMarks -and $record.payload.Length -eq 4 -and
                [Text.Encoding]::ASCII.GetString($record.payload) -ceq 'mkob')){throw 'Source control header is truncated.'}
            $id=[Text.Encoding]::ASCII.GetString($record.payload,0,4)
            $allowedIds=@('dces','dloc',' lbt');if($AuditedImages -or $AuditedLines -or $AuditedRectangles){$allowedIds+=' osg'}
            if($AuditedInlineMarks){$allowedIds+=@('spct','tudt','mxdi','mkob','onta')}
            if($AuditedDynamicFields){$allowedIds+=@('rsu%','tdd%','etd%')}
            if($AuditedClickFields -or $AuditedClickPrompts){$allowedIds+='klc%'}
            if($AuditedFormulaFields){$allowedIds+='umf%'}
            if($AuditedPageNumber){$allowedIds+='pngp'}
            if($AuditedHyperlinks){$allowedIds+='klh%'}
            if($AuditedHeaderFooter){$allowedIds+=@('daeh','toof')}
            if($id -cnotin $allowedIds){throw 'Source control needs independent correspondence before conversion.'}
            if($id -ceq 'dloc' -and -not $AuditedColumns -and (([BitConverter]::ToUInt16($record.payload,4) -shr 2) -band 0xFF) -ne 1){throw 'Multi-column source conversion is not independently verified.'}
            if($id -ceq 'dces' -and [BitConverter]::ToUInt32($record.payload,4) -ne 0 -and -not $AuditedSectionOptions){throw 'Advanced source section flags are not independently verified.'}
        }
    }
}

function Assert-HwpInputStructure {
    param([string]$Path,$Source,[switch]$AuditedImages,[switch]$AuditedClickFields,[switch]$AuditedFormulaFields,[switch]$AuditedPageNumber,[switch]$AuditedHyperlinks,[switch]$AuditedHeaderFooter,[hashtable]$AuditedSectionPresentations,[hashtable]$AuditedColumns,[hashtable]$LineSections,[hashtable]$DynamicSections,[hashtable]$InlineSections,[hashtable]$PromptSections,[hashtable]$RectangleSections)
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
            $inlineAudited=$null -ne $InlineSections -and $InlineSections.ContainsKey([string]$section.name)
            $promptAudited=$null -ne $PromptSections -and $PromptSections.ContainsKey([string]$section.name)
            if($inlineAudited -or $promptAudited){
                # Only verified bookmark and prompt records consume their own name metadata.
                $records=@(for($j=0;$j -lt $records.Count;$j++){
                    $rec=$records[$j]
                    $rec
                    if($rec.tagId -eq 0x47 -and (
                        ($inlineAudited -and $rec.payload.Length -eq 4 -and [Text.Encoding]::ASCII.GetString($rec.payload) -ceq 'mkob') -or
                        ($promptAudited -and $rec.payload.Length -ge 8 -and [Text.Encoding]::ASCII.GetString($rec.payload,0,4) -ceq 'klc%' -and
                            [BitConverter]::ToUInt32($rec.payload,4) -eq 1))){
                        if($promptAudited -and $rec.level -eq 1 -and $rec.payload.Length -ge 19 -and
                            [Text.Encoding]::ASCII.GetString($rec.payload,0,4) -ceq 'klc%' -and
                            $j+1 -lt $records.Count -and $records[$j+1].tagId -eq 0x42 -and $records[$j+1].level -eq 0){
                            # The dynamic field audit already matched the unnamed
                            # two-part legacy prompt. Do not skip the next paragraph.
                            continue
                        }
                        $j++
                        if($j -ge $records.Count -or $records[$j].tagId -ne 0x57 -or $records[$j].level -ne $rec.level+1){
                            throw 'Missing verified control metadata.'
                        }
                    }
                })
            }
            $columnAudited=$null -ne $AuditedColumns -and $AuditedColumns.ContainsKey([string]$section.name) -and $AuditedColumns[[string]$section.name]
            $optionsAudited=$null -ne $AuditedSectionPresentations -and $AuditedSectionPresentations.ContainsKey([string]$section.name)
            Assert-HwpInputRecordSubset $records -AuditedImages:$AuditedImages -AuditedClickFields:$AuditedClickFields -AuditedFormulaFields:$AuditedFormulaFields -AuditedPageNumber:$AuditedPageNumber -AuditedHyperlinks:$AuditedHyperlinks -AuditedColumns:$columnAudited -AuditedHeaderFooter:$AuditedHeaderFooter -AuditedSectionOptions:$optionsAudited -AuditedInlineMarks:$inlineAudited -AuditedClickPrompts:$promptAudited -AuditedDynamicFields:($null -ne $DynamicSections -and $DynamicSections.ContainsKey([string]$section.name)) -AuditedRectangles:($null -ne $RectangleSections -and $RectangleSections.ContainsKey([string]$section.name)) -AuditedLines:($null -ne $LineSections -and $LineSections.ContainsKey([string]$section.name))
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
    param([string]$Path,[string]$FitCandidateSha256,[ref]$FitResult,[switch]$SplitTallTables,[switch]$FitWideTables)
    $scoped=Import-Module (Join-Path $PSScriptRoot 'HwpHwpxScopedEdit.psm1') -PassThru -ErrorAction Stop
    & $scoped {
        param($file,$expected,$fit,$splitTall,$fitWide)
        # Only the already audited private worker candidate may be adjusted.
        # A normal bounds check (including every edit) stays read-only.
        $canFit=($expected -cmatch '^[0-9a-f]{64}$' -and $null -ne $fit)
        $access=if($canFit){[IO.FileAccess]::ReadWrite}else{[IO.FileAccess]::Read}
        $stream=[IO.File]::Open($file,[IO.FileMode]::Open,$access,[IO.FileShare]::None)
        try{
            if($canFit -and (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash.ToLowerInvariant() -cne $expected){throw 'HWPX candidate changed before checking table margins.'}
            $package=Read-ScopedPackage $stream
            $smallMarginOverflows=0
            $changed=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            $adjusted=0;$ordinal=-1;$resized=@{}
            $splits=[Collections.Generic.List[int]]::new()
            foreach($part in $package.Sections){
                $ns=New-ScopedNamespaces $package.Xml[$part]
                foreach($table in $package.Xml[$part].SelectNodes('//hp:tbl',$ns)){
                    $ordinal++;$overflow=$false;$fitted=$false;$split=$false;$widthChange=$null
                    Assert-ScopedTableBounds $table $package -AllowTinyOuterMarginOverflow -OverflowObserved ([ref]$overflow) -FitImportedInlineMargins:$canFit -MarginsAdjusted ([ref]$fitted) -SplitTallTables:$splitTall -SplitApplied ([ref]$split) -FitWideTables:$fitWide -WidthChange ([ref]$widthChange)
                    if($null -ne $widthChange){$resized[$ordinal]=$widthChange;$null=$changed.Add($part)}
                    if($split){$splits.Add($ordinal);$null=$changed.Add($part)}
                    if($overflow){$smallMarginOverflows++}
                    if($fitted){$adjusted++;$null=$changed.Add($part)}
                }
            }
            if($changed.Count -gt 0){
                $stream.Position=0
                $zip=[IO.Compression.ZipArchive]::new($stream,[IO.Compression.ZipArchiveMode]::Update,$true)
                try{
                    foreach($part in $changed){
                        $bytes=ConvertTo-ScopedXmlBytes $package.Xml[$part]
                        if($bytes.Length -gt 16MB){throw 'Adjusted section exceeds 16 MiB.'}
                        $package.Parts[$part].Bytes=$bytes
                        $output=$zip.GetEntry($part).Open()
                        try{$output.SetLength(0);$output.Write($bytes,0,$bytes.Length)}finally{$output.Dispose()}
                    }
                }finally{$zip.Dispose()}
                $stream.Flush($true)
                $verified=Read-ScopedPackage $stream
                if($verified.Parts.Count -ne $package.Parts.Count){throw 'Adjusted package part count differs.'}
                foreach($part in $package.Order){
                    if(-not $verified.Parts.ContainsKey($part) -or
                       (Get-ScopedBytesHash $package.Parts[$part].Bytes) -cne (Get-ScopedBytesHash $verified.Parts[$part].Bytes)){throw 'Reopened adjusted payload differs.'}
                }
                $stream.Position=0
                $fit.Value=[pscustomobject]@{Count=$adjusted;Splits=$splits.ToArray();Resized=$resized;Sha256=(Get-FileHash -InputStream $stream -Algorithm SHA256).Hash.ToLowerInvariant()}
            }
            return $smallMarginOverflows
        }finally{$stream.Dispose()}
    } $Path $FitCandidateSha256 $FitResult $SplitTallTables.IsPresent $FitWideTables.IsPresent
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
    param($Source,$Actual,[switch]$AuditedImages,[int[]]$SplitIndexes=@(),[hashtable]$Resized=@{})
    if($Actual.Status -notin @('PASS','PASS_WITH_WARNINGS') -or $Actual.DetectedKind -cne 'HWPX-ZIP'){
        throw 'Converted package is not readable HWPX.'
    }
    if ($Actual.PSObject.Properties['masterPages'] -and $Actual.masterPages.Count) {
        if ($Actual.masterPages.Count -ne 1 -or $Source.sections.Count -ne 1 -or $Source.sections[0].masterPageCount -ne 1 -or
            $Actual.masterPages[0].id -cne 'masterpage0' -or $Actual.masterPages[0].part -cne 'Contents/masterpage0.xml' -or
            $Actual.masterPages[0].type -cne $Source.sections[0].masterPages[0].type -or
            $Actual.paragraphs.Count -ne $Source.sections[0].masterPages[0].paragraphStartIndex -or
            $Actual.tables.Count -ne 0 -or $Actual.masterPages[0].tables.Count -ne $Source.tables.Count) {
            throw 'Converted master or table owner differs.'
        }
        # Preserve public body-only views. Native order includes the master at the end.
        $Actual=[pscustomobject]@{
            Sections=$Actual.sections;Resources=$Actual.resources
            Paragraphs=@($Actual.paragraphs)+@($Actual.masterPages[0].paragraphs)
            Tables=@($Actual.masterPages[0].tables)
        }
    }
    if(@($Source.Paragraphs).Count -ne @($Actual.Paragraphs).Count){throw 'Converted paragraph count differs.'}
    for($i=0;$i -lt @($Source.Paragraphs).Count;$i++){
        if(-not (Test-HwpConversionTextEqual $Source.Paragraphs[$i].text $Actual.Paragraphs[$i].text)){
            throw "Converted paragraph $i text differs from the HWP source."
        }
    }
    # All indexes live for one comparison only. A second pass after a
    # layout repair always checks the reopened document from scratch.
    $sourceStyles=New-HwpConversionIndexes $Source.Resources
    $actualStyles=New-HwpConversionIndexes $Actual.Resources
    Assert-HwpInputStyles $Source $Actual $sourceStyles $actualStyles
    if(@($Source.Sections).Count -ne @($Actual.Sections).Count){throw 'Converted section count differs.'}
    for($i=0;$i -lt @($Source.Sections).Count;$i++){
        $a=@($Source.Sections[$i].pageDefinitions);$b=@($Actual.Sections[$i].pageDefinitions)
        if($a.Count -ne 1 -or $b.Count -ne 1){throw 'Conversion requires one unambiguous page definition per section.'}
        if($a[0].orientation -cne $b[0].orientation -or $a[0].width.raw -ne $b[0].width.raw -or $a[0].height.raw -ne $b[0].height.raw){throw 'Converted page dimensions or orientation differ.'}
        if($a[0].bindingMethodCode -notin @(0,1) -or $b[0].gutterType -cne @('LEFT_ONLY','LEFT_RIGHT')[[int]$a[0].bindingMethodCode]){throw 'Converted page binding differs or is unsupported.'}
        foreach($side in @('left','right','top','bottom','header','footer','gutter')){
            if($a[0].margins.$side.raw -ne $b[0].margins.$side.raw){throw "Converted page $side margin differs."}
        }
    }
    if(@($Source.Tables).Count -ne @($Actual.Tables).Count){throw 'Converted table count differs.'}
    for($i=0;$i -lt @($Source.Tables).Count;$i++){
        $a=$Source.Tables[$i];$b=$Actual.Tables[$i]
        if($a.rowCount -ne $b.rowCount -or $a.columnCount -ne $b.columnCount -or @($a.cells).Count -ne @($b.cells).Count){throw 'Converted table dimensions differ.'}
        if($a.cellSpacing -ne $b.cellSpacing){throw 'Converted table cell spacing differs.'}
        $expectedBreak=$a.properties.pageBreak
        if($SplitIndexes -contains $i){
            if($b.properties.treatAsChar -ne $false){throw 'Split working table is still inline.'}
            $expectedBreak='CELL'
        }
        if($expectedBreak -cne $b.properties.pageBreak -or $a.properties.repeatHeader -ne $b.properties.repeatHeader){throw 'Converted table page splitting or header repetition differs.'}
        if(@($a.validZones).Count -ne @($b.validZones).Count){throw 'Converted table zone count differs.'}
        for($zi=0;$zi -lt @($a.validZones).Count;$zi++){
            $zone=$a.validZones[$zi];$other=$b.validZones[$zi]
            if(-not $zone.coordinatesVerified -or $zone.borderFillId -lt 1){throw 'Unverified table zone coordinates or fill.'}
            foreach($key in @('startColumnAddress','startRowAddress','endColumnAddress','endRowAddress','borderFillId')){
                if($zone.$key -ne $other.$key){throw 'Converted table zone range or border ID differs.'}
            }
            if(-not (Test-HwpConversionTextEqual (Get-HwpCachedBorderSignature $sourceStyles $zone.borderFillId $true) (Get-HwpCachedBorderSignature $actualStyles $other.borderFillId $false))){throw 'Converted table zone border differs.'}
        }
        foreach($side in @('left','right','top','bottom')){if($a.innerMargins.$side -ne $b.innerMargins.$side){throw 'Converted table inner margin differs.'}}
        if(-not (Test-HwpConversionTextEqual (Get-HwpCachedBorderSignature $sourceStyles $a.borderFillId $true) (Get-HwpCachedBorderSignature $actualStyles $b.borderFillId $false))){throw 'Converted table border differs.'}
        $byCell=@{}
        foreach($candidateCell in $b.cells){
            $key="$($candidateCell.rowAddress),$($candidateCell.columnAddress)"
            if($byCell.ContainsKey($key)){throw 'Converted table cell address is missing or ambiguous.'}
            $byCell[$key]=$candidateCell
        }
        foreach($cell in $a.cells){
            $key="$($cell.rowAddress),$($cell.columnAddress)"
            $found=$byCell[$key]
            if($null -eq $found){throw 'Converted table cell address is missing or ambiguous.'}
            $byCell.Remove($key)
            foreach($name in @('rowSpan','columnSpan','height')){if($cell.$name -ne $found.$name){throw "Converted table cell $name differs."}}
            $expectedWidth=$cell.width
            if($Resized.ContainsKey($i)){
                $change=$Resized[$i];$edges=$change.ColumnEdges;$first=[int]$cell.columnAddress;$last=$first+[int]$cell.columnSpan
                if($edges.Count -ne $a.columnCount+1 -or $first -lt 0 -or $last -ge $edges.Count -or $first -ge $last -or
                   $edges[0] -ne 0 -or $edges[-1] -ne $change.Width -or $change.OriginalWidth -le $change.Width){throw 'Fitted column boundaries differ.'}
                $expectedWidth=$edges[$last]-$edges[$first]
            }
            if($expectedWidth -ne $found.width){throw 'Converted table cell width differs.'}
            if(-not (Test-HwpConversionTextEqual $cell.text $found.text)){throw 'Converted table cell text differs.'}
            if($cell.lineWrapCode -notin @(0,1,2)){throw 'Unsupported native cell wrapping.'}
            $expectedWrap=@('BREAK','SQUEEZE','KEEP')[[int]$cell.lineWrapCode]
            if($cell.verticalAlignment -cne $found.verticalAlignment -or $cell.textDirection -cne $found.textDirection -or $found.lineWrap -cne $expectedWrap){throw 'Converted cell alignment, direction or wrapping differs.'}
            foreach($flag in @('hasMargin','protect','header','editable','dirty')){
                if([bool]$cell.$flag -ne [bool]$found.$flag){throw "Converted table cell $flag flag differs."}
            }
            foreach($side in @('left','right','top','bottom')){
                $expected=if($cell.hasMargin){$cell.margins.$side}else{$a.innerMargins.$side}
                if($expected -ne $found.margins.$side){throw 'Converted effective table cell margin differs.'}
            }
            if(-not (Test-HwpConversionTextEqual (Get-HwpCachedBorderSignature $sourceStyles $cell.borderFillId $true) (Get-HwpCachedBorderSignature $actualStyles $found.borderFillId $false))){throw 'Converted table cell border differs.'}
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
    $sig=[ordered]@{threeD=[bool]$shape.threeD;shadow=[bool]$shape.shadow;center=[bool]$shape.centerLine}
    $empty=-not ($shape.threeD -or $shape.shadow -or $shape.centerLine)
    if($Native){
        if(($shape.attributesRaw -band 0xFF00) -ne 0 -or $shape.slashCode -notin @(0,2) -or $shape.backSlashCode -notin @(0,2)){
            throw 'Unverified HWP diagonal border options.'
        }
        $sig['slash']=$shape.slashCode -eq 2
        $sig['backSlash']=$shape.backSlashCode -eq 2
    }else{
        foreach($key in @('slash','backSlash')){
            $node=$shape.$key
            if($null -ne $node -and ($node.attributes.type -cnotin @('CENTER','NONE') -or
               $node.attributes.Crooked -cne '0' -or $node.attributes.isCounter -cne '0')){throw 'Unverified HWPX diagonal border options.'}
            $sig[$key]=$null -ne $node -and $node.attributes.type -ceq 'CENTER'
        }
    }
    $sides=@('Left','Right','Top','Bottom')
    if($sig.slash -or $sig.backSlash){$empty=$false;$sides+='Diagonal'}
    foreach($side in $sides){
        $line=if($side -ceq 'Diagonal'){$shape.diagonal}else{$shape.borders.$side}
        if($Native){
            $names=@('NONE','SOLID','DOT','DASH','DASH_DOT','DASH_DOT_DOT','LONG_DASH','CIRCLE','DOUBLE_SLIM','SLIM_THICK','THICK_SLIM','SLIM_THICK_SLIM','WAVE','DOUBLEWAVE','THICK3D','THICKREV3D','3D','REV3D')
            $code=[int]$line.typeCode
            if($code -lt 0 -or $code -ge $names.Count){throw 'This HWP border pattern is not independently verified for conversion.'}
            $type=$names[$code]
        }else{$type=[string]$line.type}
        $sig[$side]=$type
        if($type -cne 'NONE'){$empty=$false;$sig[$side+'Width']=$line.widthMm;$sig[$side+'Color']=([string]$line.color).ToUpperInvariant()}
    }
    if($Native -and ($shape.fill.typeRaw -notin @(0,1,2,4) -or $shape.fill.extraBytes -ne 0)){throw 'Unsupported HWP fill data.'}
    if(-not $Native -and $shape.fill.brushCount -gt 1){throw 'Unsupported HWPX fill combination.'}
    if($shape.fill.alpha -ne 0){throw 'HWP fill transparency requires independent verification.'}
    if($null -ne $shape.fill.image){
        $image=$shape.fill.image
        if($Native){
            $modes=@{0='TILE';5='TOTAL';6='CENTER';15='ZOOM'}
            if(-not $modes.ContainsKey([int]$image.modeCode) -or $image.brightness -ne 0 -or $image.contrast -ne 0 -or
               $image.effectCode -ne 0 -or $image.binDataId -lt 1){throw 'Unsupported HWP image fill.'}
            $sig['mode']=$modes[[int]$image.modeCode]
            $sig['asset']='BIN{0:X4}' -f [int]$image.binDataId
        }else{
            $a=$image.source.attributes
            if($a.effect -cne 'REAL_PIC' -or $a.bright -cne '0' -or $a.contrast -cne '0' -or $a.alpha -cne '0'){throw 'Unsupported HWPX image fill effects.'}
            $sig['mode']=[string]$image.mode
            $sig['asset']=[string]$a.binaryItemIDRef
        }
        $empty=$false
    }
    if($null -ne $shape.fill.gradient){
        $g=$shape.fill.gradient
        if($g.colorCount -ne 2 -or @($g.colors).Count -ne 2 -or @($g.positions).Count -ne 0 -or $null -eq $g.stepCenter -or
            (-not $Native -and $g.childCount -ne 2)){throw 'Unsupported gradient color stops.'}
        if($Native){
            if($g.typeCode -notin @(1,2,3)){throw 'Unverified HWP gradient type.'}
            $sig['gradient']=@('','LINEAR','RADIAL','CONICAL')[$g.typeCode]
        }else{$sig['gradient']=[string]$g.type}
        foreach($key in @('angle','centerX','centerY','blur','stepCenter')){$sig[$key]=[long]$g.$key}
        $sig['colors']=@($g.colors|ForEach-Object {([string]$_).ToUpperInvariant()})
        $empty=$false
    }
    if($null -ne $shape.fill.solid -and $shape.fill.solid.patternType -ne -1){
        if($shape.fill.solid.patternType -notin @(0,1,2,3,4,5)){throw 'Unsupported fill hatch style.'}
        $sig['pattern']=[int]$shape.fill.solid.patternType
        $sig['hatchColor']=([string]$shape.fill.solid.patternColor).ToUpperInvariant()
        $empty=$false
    }
    $background=if($null -eq $shape.fill.solid){'NONE'}else{([string]$shape.fill.solid.backgroundColor).ToUpperInvariant()}
    $sig['background']=$background
    if($background -cne 'NONE'){$empty=$false}
    if($empty){return 'NONE'}
    return ($sig|ConvertTo-Json -Compress)
}

function New-HwpConversionIndexes {
    param($Resources)
    $indexes=@{borderSignatures=@{}}
    foreach($kind in @('charShapes','paraShapes','borderFills')){
        $byId=@{}
        foreach($item in $Resources.$kind){
            if($null -eq $item.id -or $byId.ContainsKey([long]$item.id)){throw 'Missing or ambiguous font/paragraph resource during conversion verification.'}
            $byId[[long]$item.id]=$item
        }
        $indexes[$kind]=$byId
    }
    return $indexes
}

function Get-HwpConversionResource {
    param($Resources,[long]$Id)
    if(!$Resources.ContainsKey($Id)){throw 'Missing or ambiguous font/paragraph resource during conversion verification.'}
    return $Resources[$Id]
}

function Get-HwpCachedBorderSignature {
    param($Styles,[long]$Id,[bool]$Native)
    if(!$Styles.borderSignatures.ContainsKey($Id)){
        $Styles.borderSignatures[$Id]=Get-HwpConversionBorderSignature $Styles.borderFills $Id $Native
    }
    return $Styles.borderSignatures[$Id]
}

function Get-HwpConversionCharSignature {
    param($Shape,[bool]$Native,$Resources)
    $result=[ordered]@{size=$Shape.fontSizeRaw;color=([string]$Shape.textColor).ToUpperInvariant();shade=([string]$Shape.shadeColor).ToUpperInvariant()}
    foreach($name in @('bold','italic','emboss','engrave','superscript','subscript','useFontSpace','kerning')){$result[$name]=[bool]$Shape.attributes.$name}
    foreach($lang in @('Hangul','Latin','Hanja','Japanese','Other','Symbol','User')){$result['font'+$lang]=[string]$Shape.resolvedFontNames.$lang}
    $result['border']=Get-HwpCachedBorderSignature $Resources $Shape.borderFillId $Native
    if($Native){
        $strikeFlag=([uint32]$Shape.attributesRaw -shr 18) -band 7
        if($strikeFlag -notin @(0,1)){throw 'Unsupported HWP strikeout properties.'}
        $allowed=[uint32]0x4221FFFF
        if($strikeFlag -eq 1){$allowed=$allowed -bor [uint32]0x3C040000}
        $unknownMask=[uint32]::MaxValue -bxor $allowed
        if(([uint32]$Shape.attributesRaw -band $unknownMask) -ne 0 -or $Shape.attributes.outlineCode -gt 6 -or $Shape.attributes.shadowCode -gt 2){throw 'Advanced font effects are not independently verified for HWP conversion.'}
        $result['outline']=@('NONE','SOLID','DOT','THICK','DASH','DASH_DOT','DASH_DOT_DOT')[[int]$Shape.attributes.outlineCode]
        $result['emphasis']=if(([uint32]$Shape.attributesRaw -band 0x200000) -ne 0){'DOT_ABOVE'}else{'NONE'}
        $result['shadow']=@('NONE','DROP','CONTINUOUS')[[int]$Shape.attributes.shadowCode]
        if($result.shadow -cne 'NONE'){
            $result['shadowX']=[int]$Shape.shadowOffset.x
            $result['shadowY']=[int]$Shape.shadowOffset.y
            $result['shadowColor']=([string]$Shape.shadowColor).ToUpperInvariant()
        }
        foreach($name in @('ratios','spacings','relativeSizes','offsets')){
            foreach($lang in @('Hangul','Latin','Hanja','Japanese','Other','Symbol','User')){$result[$name+$lang]=[int]$Shape.$name.$lang}
        }
        $type=@('NONE','BOTTOM','CENTER','TOP')[[int]$Shape.attributes.underlineTypeCode]
        if($strikeFlag -eq 1 -and $type -ceq 'CENTER'){$type='NONE'}
        $result['underline']=$type
        if($type -cne 'NONE'){
            $underlineShapes=@('SOLID','DOT','DASH','DASH_DOT','DASH_DOT_DOT','LONG_DASH','CIRCLE','DOUBLE_SLIM','SLIM_THICK','THICK_SLIM','SLIM_THICK_SLIM','WAVE','DOUBLEWAVE','THICK3D','THICKREV3D','3D')
            $shapeCode=[int]$Shape.attributes.underlineShapeCode
            if($shapeCode -lt 0 -or $shapeCode -ge $underlineShapes.Count){throw 'Unsupported native underline shape.'}
            $result['underlineShape']=$underlineShapes[$shapeCode];$result['underlineColor']=([string]$Shape.underlineColor).ToUpperInvariant()
        }
        $result['strikeout']='NONE'
        if($strikeFlag -eq 1){
            $shapeCode=([uint32]$Shape.attributesRaw -shr 26) -band 15
            $strikeShapes=@('SOLID','DOT','DASH','DASH_DOT','DASH_DOT_DOT','LONG_DASH','CIRCLE','DOUBLE_SLIM','SLIM_THICK','THICK_SLIM','SLIM_THICK_SLIM','WAVE','DOUBLEWAVE','THICK3D','THICKREV3D','3D')
            if($shapeCode -ge $strikeShapes.Count -or [string]::IsNullOrEmpty([string]$Shape.strikeColor) -or $Shape.strikeColor -ceq 'NONE'){throw 'Unsupported HWP strikeout shape or color.'}
            $result['strikeout']=$strikeShapes[$shapeCode];$result['strikeoutColor']=([string]$Shape.strikeColor).ToUpperInvariant()
        }
    }else{
        $outline=@($Shape.properties.children|Where-Object element -CEQ 'outline')
        $shadow=@($Shape.properties.children|Where-Object element -CEQ 'shadow')
        if($outline.Count -ne 1 -or $shadow.Count -ne 1){throw 'Missing or ambiguous HWPX character effects.'}
        $result['outline']=[string]$outline[0].attributes.type
        $result['emphasis']=[string]$Shape.properties.attributes.symMark
        $result['shadow']=[string]$shadow[0].attributes.type
        if($result.shadow -cne 'NONE'){
            $result['shadowX']=[int]$shadow[0].attributes.offsetX
            $result['shadowY']=[int]$shadow[0].attributes.offsetY
            $result['shadowColor']=([string]$shadow[0].attributes.color).ToUpperInvariant()
        }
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

# HWPX stores a modern integral unit beside the exact double-scale fallback.
# Accept odd native values only if both branches match the serialization rule.
function Assert-HwpHalfUnit {
    param([xml]$Style,[string]$Field,[long]$Raw,[string]$LineType='')
    if ($Raw % 2 -eq 0) { throw 'Converted paragraph measurement differs.' }
    $ns=[Xml.XmlNamespaceManager]::new($Style.NameTable)
    $ns.AddNamespace('hh','http://www.hancom.co.kr/hwpml/2011/head')
    $ns.AddNamespace('hp','http://www.hancom.co.kr/hwpml/2011/paragraph')
    $ns.AddNamespace('hc','http://www.hancom.co.kr/hwpml/2011/core')
    $path=if ($Field -ceq 'lineSpacing') { 'hh:lineSpacing' } else { "hh:margin/hc:$Field" }
    $cases=$Style.DocumentElement.SelectNodes("hp:switch/hp:case[@hp:required-namespace='http://www.hancom.co.kr/hwpml/2016/HwpUnitChar']/$path",$ns)
    $defaults=$Style.DocumentElement.SelectNodes("hp:switch/hp:default/$path",$ns)
    if ($cases.Count -ne 1 -or $defaults.Count -ne 1) { throw 'Converted paragraph measurement has no unique unit pair.' }
    $case=$cases[0];$default=$defaults[0]
    $parents=if ($Field -ceq 'lineSpacing') { 2 } else { 3 }
    $a=$case;$b=$default
    for ($i=0;$i -lt $parents;$i++) { $a=$a.ParentNode;$b=$b.ParentNode }
    if (![object]::ReferenceEquals($a,$b)) { throw 'Converted paragraph unit branches do not match.' }
    if ($case.GetAttribute('unit') -cne 'HWPUNIT' -or $default.GetAttribute('unit') -cne 'HWPUNIT' -or
        $default.GetAttribute('value') -cne [string]$Raw -or $case.GetAttribute('value') -cne [string][long][Math]::Truncate($Raw/2.0) -or
        ($Field -ceq 'lineSpacing' -and ($LineType -cnotin @('FIXED','AT_LEAST','BETWEEN_LINES') -or
            $case.GetAttribute('type') -cne $LineType -or $default.GetAttribute('type') -cne $LineType))) {
        throw 'Converted paragraph measurement differs between unit branches.'
    }
}

function Assert-HwpInputStyles {
    param($Source,$Actual,$sourceStyles,$actualStyles)
    $stylePairs=@{}
    $nativeChars=@{};$xmlChars=@{}
    foreach($p in $Source.Paragraphs){foreach($r in $p.charShapeRuns){$nativeChars[[long]$r.charShapeId]=$null}}
    foreach($id in @($nativeChars.Keys)){$nativeChars[$id]=Get-HwpConversionCharSignature (Get-HwpConversionResource $sourceStyles.charShapes $id) $true $sourceStyles}
    foreach($p in $Actual.Paragraphs){foreach($r in $p.charShapeRuns){$xmlChars[[long]$r.charShapeId]=$null}}
    foreach($id in @($xmlChars.Keys)){$xmlChars[$id]=Get-HwpConversionCharSignature (Get-HwpConversionResource $actualStyles.charShapes $id) $false $actualStyles}
    for($i=0;$i -lt @($Source.Paragraphs).Count;$i++){
        $a=$Source.Paragraphs[$i];$b=$Actual.Paragraphs[$i]
        if(([int]$a.breakTypeRaw -band 4) -ne $(if($b.pageBreak){4}else{0}) -or ([int]$a.breakTypeRaw -band 8) -ne $(if($b.columnBreak){8}else{0})){throw 'Converted paragraph page/column break differs.'}
        $pair="$($a.paraShapeId),$($b.paraShapeId)"
        if(!$stylePairs.ContainsKey($pair)){
            $stylePairs[$pair]=$true
            $s=Get-HwpConversionResource $sourceStyles.paraShapes $a.paraShapeId
            $t=Get-HwpConversionResource $actualStyles.paraShapes $b.paraShapeId
            if(-not (Test-HwpConversionTextEqual (Get-HwpCachedBorderSignature $sourceStyles $s.borderFillId $true) (Get-HwpCachedBorderSignature $actualStyles $t.borderFillId $false))){throw 'Converted paragraph border differs.'}
            if($s.borderConnect -ne $t.borderConnect -or $s.borderIgnoreMargin -ne $t.borderIgnoreMargin){throw 'Converted paragraph border flags differ.'}
            foreach($side in @('left','right','top','bottom')){if($s.borderOffsets.$side.raw -ne $t.borderOffsets.$side.raw){throw 'Converted paragraph border offset differs.'}}
            $shapeXml=[Xml.XmlDocument]::new();$shapeXml.XmlResolver=$null;$shapeXml.LoadXml($t.properties.xml)
            if($s.alignment -cne $t.alignment){throw 'Converted paragraph alignment or indent differs.'}
            if($s.indent.point -ne $t.indent.point){Assert-HwpHalfUnit $shapeXml 'intent' $s.indent.raw}
            foreach($side in @('left','right','before','after')){
                if($s.margins.$side.point -ne $t.margins.$side.point){
                    $field=if($side -ceq 'before'){'prev'}elseif($side -ceq 'after'){'next'}else{$side}
                    Assert-HwpHalfUnit $shapeXml $field $s.margins.$side.raw
                }
            }
            $lineType=if($s.lineSpacing.type -ceq 'MINIMUM'){'AT_LEAST'}else{$s.lineSpacing.type}
            if($lineType -cnotin @('PERCENT','FIXED','BETWEEN_LINES','AT_LEAST')){throw 'Unsupported paragraph line spacing type.'}
            if($lineType -cne 'PERCENT' -and ($null -eq $s.lineSpacing.measurement -or $null -eq $t.lineSpacing.measurement)){throw 'Missing paragraph line spacing measurement.'}
            $sourceLineValue=if($lineType -ceq 'PERCENT'){$s.lineSpacing.value}else{$s.lineSpacing.measurement.point}
            $lineValue=if($lineType -ceq 'PERCENT'){$t.lineSpacing.value}else{$t.lineSpacing.measurement.point}
            if($lineType -cne $t.lineSpacing.type -or ($lineType -ceq 'PERCENT' -and $sourceLineValue -ne $lineValue)){throw 'Converted paragraph line spacing differs.'}
            if($sourceLineValue -ne $lineValue){Assert-HwpHalfUnit $shapeXml 'lineSpacing' $s.lineSpacing.measurement.raw $lineType}
            $fontHeight=$shapeXml.DocumentElement.GetAttribute('fontLineHeight')
            if($fontHeight -cnotin @('0','1','true','false') -or [bool]$s.fontLineHeight -ne ($fontHeight -cin @('1','true'))){throw 'Converted paragraph font line height differs.'}
            $breaks=$shapeXml.DocumentElement.SelectSingleNode('*[local-name()="breakSetting"]')
            foreach($flag in @('widowOrphan','keepWithNext','keepLines','pageBreakBefore')){
                if($null -eq $breaks -or [bool]$s.$flag -ne ($breaks.GetAttribute($flag) -cin @('1','true'))){throw 'Converted paragraph break setting differs.'}
            }
            if($s.breakNonLatinWordCode -notin @(0,1) -or $breaks.GetAttribute('breakNonLatinWord') -cne @('BREAK_WORD','KEEP_WORD')[[int]$s.breakNonLatinWordCode]){throw 'Converted Korean word wrapping differs.'}
            if($s.breakLatinWordCode -notin @(0,1,2) -or $breaks.GetAttribute('breakLatinWord') -cne @('KEEP_WORD','HYPHENATION','BREAK_WORD')[[int]$s.breakLatinWordCode]){throw 'Converted Latin word wrapping differs.'}
            $auto=$shapeXml.DocumentElement.SelectSingleNode('*[local-name()="autoSpacing"]')
            if($null -eq $auto -or [bool]$s.autoSpacing.eAsianEnglish -ne ($auto.GetAttribute('eAsianEng') -cin @('1','true')) -or [bool]$s.autoSpacing.eAsianNumber -ne ($auto.GetAttribute('eAsianNum') -cin @('1','true'))){throw 'Converted paragraph automatic spacing differs.'}
            if([bool]$s.snapToGrid -ne ($shapeXml.DocumentElement.GetAttribute('snapToGrid') -cin @('1','true'))){throw 'Converted paragraph grid setting differs.'}
        }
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
            foreach($name in @($r.audits)){if([string]$name -cnotin @('image','image_fill','line','rectangle','dynamic_fields','inline_marks','click_prompt','click','formula','page_number','hyperlink','cell_state','header_footer','master_page') -or -not $audits.Add([string]$name)){$valid=$false}}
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
        [Parameter(Mandatory)][string]$OutputPath,
        [switch]$SplitTallTables,
        [switch]$FitWideTables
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
        if($source.Data.TrackedChanges){throw '변경 추적 이력의 손실을 막기 위해 이 파일의 HWPX 변환을 중단했습니다. 원본 HWP를 읽을 수 있습니다.'}
        if (@($source.Data.Controls | Where-Object ctrlId -ceq 'form').Count) {
            throw '입력 상자·선택 단추 등 양식 개체의 동작과 연결을 보존할 수 없어 변환을 중단했습니다. 원본의 controls에서 개체를 확인할 수 있습니다.'
        }
        $withMaster=$false
        foreach ($section in $source.Data.Sections) {
            if ($section.masterPageCount -gt 0) {
                if ($source.Data.Sections.Count -ne 1 -or $section.masterPageCount -ne 1 -or $section.masterPages.Count -ne 1 -or
                    $section.masterPages[0].type -cnotin @('BOTH','OPTIONAL_PAGE')) {
                    throw '여러 바탕쪽의 적용 범위를 검증할 수 없어 변환을 중단했습니다. 원본은 읽을 수 있습니다.'
                }
                $withMaster=$true
            }
            foreach ($grid in $section.grid) {
                if (!$withMaster -and ($grid.lineGrid -ne 0 -or $grid.charGrid -ne 0 -or $grid.wonggojiFormat)) {
                    throw '원고지 또는 구역 격자 간격의 손실을 막기 위해 변환을 중단했습니다.'
                }
            }
        }
        $candidate=Join-Path $workspace 'candidate.hwpx'
        $worker=Invoke-HwpInputWorker -InputPath $snapshot -OutputPath $candidate -Workspace $workspace
        if ($withMaster -ne ($worker.engine -ceq 'HwpForge Rust' -and $worker.status -ceq 'PENDING_AUDIT' -and @($worker.audits) -ccontains 'master_page')) {
            throw '바탕쪽을 독립적으로 검증할 수 없는 변환 결과입니다.'
        }
        $transientCellCount=Assert-HwpTransientCellState -Source $source.Data -Worker $worker
        $actual=Get-HwpInspection -LiteralPath $candidate
        if($actual.Sha256 -cne $worker.outputSha256){throw 'Converted candidate differs from worker output.'}
        if($actual.MasterPages.Count -ne [int]$withMaster){throw '변환된 바탕쪽 개수가 원본과 다릅니다.'}
        if($worker.engine -ceq 'HwpForge' -and (Repair-HwpPythonCellMarginInheritance -Path $candidate -Source $source.Data -Actual $actual)){
            $actual=Get-HwpInspection -LiteralPath $candidate
        }
        if($worker.engine -ceq 'HwpForge Rust' -and $null -ne $worker.PSObject.Properties['nativeHyphenMappingUnverified'] -and $worker.nativeHyphenMappingUnverified -eq $true){
            Import-Module (Join-Path $PSScriptRoot 'HwpHyphenAudit.psm1') -ErrorAction Stop
            $null=Assert-HwpHyphenConversionForAudit -SourcePath $snapshot -Source $source.Data -CandidatePath $candidate
        }
        $imageAudited=$false
        if($worker.status -ceq 'PENDING_AUDIT' -and (@($worker.audits) -ccontains 'image' -or @($worker.audits) -ccontains 'image_fill')){
            Import-Module (Join-Path $PSScriptRoot 'HwpImageAudit.psm1') -ErrorAction Stop
            $imageCount=Assert-HwpImageConversionForAudit -SourcePath $snapshot -Source $source.Data -CandidatePath $candidate -FillResources $actual.Resources -IncludeFills:($worker.audits -ccontains 'image_fill') -OnlyFills:($worker.audits -cnotcontains 'image')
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
        $lineSections=@{};$rectangleSections=@{};$dynamicSections=@{};$inlineSections=@{};$promptSections=@{}
        $sectionPresentations=Assert-HwpSectionPresentationConversionForAudit -SourcePath $snapshot -Source $source.Data -CandidatePath $candidate -LineSections $lineSections -DynamicSections $dynamicSections -InlineSections $inlineSections -PromptSections $promptSections -RectangleSections $rectangleSections
        if(($promptSections.Count -gt 0) -ne ($worker.status -ceq 'PENDING_AUDIT' -and @($worker.audits) -ccontains 'click_prompt') -or
           ($promptSections.Count -gt 0 -and $clickAudited)){throw 'Click prompt audit declaration differs.'}
        if(($inlineSections.Count -gt 0) -ne ($worker.status -ceq 'PENDING_AUDIT' -and @($worker.audits) -ccontains 'inline_marks')){throw 'Inline control audit declaration differs.'}
        if(($dynamicSections.Count -gt 0) -ne ($worker.status -ceq 'PENDING_AUDIT' -and @($worker.audits) -ccontains 'dynamic_fields')){throw 'Automatic field audit declaration differs.'}
        if(($rectangleSections.Count -gt 0) -ne ($worker.status -ceq 'PENDING_AUDIT' -and @($worker.audits) -ccontains 'rectangle')){throw 'Rectangle audit declaration differs.'}
        if(($lineSections.Count -gt 0) -ne ($worker.status -ceq 'PENDING_AUDIT' -and @($worker.audits) -ccontains 'line')){throw 'Horizontal line audit declaration differs.'}
        Import-Module (Join-Path $PSScriptRoot 'HwpColumnAudit.psm1') -ErrorAction Stop
        $columns=Assert-HwpColumnConversionForAudit -SourcePath $snapshot -Source $source.Data -CandidatePath $candidate
        $null=Assert-HwpInputConversionContent -Source $source.Data -Actual $actual -AuditedImages:$imageAudited
        Assert-HwpInputStructure $snapshot $source.Data -AuditedImages:$imageAudited -AuditedClickFields:$clickAudited -AuditedFormulaFields:$formulaAudited -AuditedPageNumber:$pageNumberAudited -AuditedHyperlinks:$hyperlinkAudited -AuditedHeaderFooter:$headerFooterAudited -AuditedSectionPresentations $sectionPresentations -AuditedColumns $columns -LineSections $lineSections -DynamicSections $dynamicSections -InlineSections $inlineSections -PromptSections $promptSections -RectangleSections $rectangleSections
        $fit=$null
        $smallMarginOverflows=Assert-HwpConvertedTableBounds $candidate -FitCandidateSha256 $actual.Sha256 -FitResult ([ref]$fit) -SplitTallTables:$SplitTallTables -FitWideTables:$FitWideTables
        if($null -ne $fit){
            $actual=Get-HwpInspection -LiteralPath $candidate
            if($actual.Sha256 -cne $fit.Sha256){throw 'Adjusted candidate changed during inspection.'}
            $null=Assert-HwpInputConversionContent -Source $source.Data -Actual $actual -AuditedImages:$imageAudited -SplitIndexes $fit.Splits -Resized $fit.Resized
            $smallMarginOverflows=Assert-HwpConvertedTableBounds $candidate
        }
        if((Get-HwpSha256 $kind.Path) -cne $sourceHash -or (Get-HwpSha256 $snapshot) -cne $sourceHash){throw 'HWP source changed during conversion.'}
        Assert-HwpConversionPath $output
        if((Get-HwpSha256 $candidate) -cne $actual.Sha256){throw 'HWPX candidate changed during verification.'}
        Write-HwpConversionCandidate -Candidate $candidate -Output $output -ExpectedSha256 $actual.Sha256
        $layoutWarning='HWP 원본을 보존하고 HWPX 작업본을 만들었습니다. 실제 한컴 조판·인쇄는 검증하지 않았습니다.'
        if(@($source.Data.Tables).Count -gt 0 -and $worker.engine -cne 'HwpForge Rust'){$layoutWarning+=' 표의 원본 위치 기준과 이동값 일치는 아직 검증하지 못했습니다.'}
        $result=New-HwpResult -Status PASS_WITH_WARNINGS -Command convert-hwpx -Data ([pscustomobject]@{
            SourcePath=$kind.Path;SourceSha256=$sourceHash;OutputPath=$output;OutputSha256=$actual.Sha256
            SplitTableIndexes=$(if($null -ne $fit){,$fit.Splits}else{,@()})
            FittedTableWidths=@(if($null -ne $fit){foreach($i in @($fit.Resized.Keys|Sort-Object)){
                [pscustomobject]@{TableIndex=$i;OriginalWidth=$fit.Resized[$i].OriginalWidth;Width=$fit.Resized[$i].Width}
            }})
            AdjustedTableMargins=$(if($null -ne $fit){$fit.Count}else{0})
            Engine=$(if($worker.engine -ceq 'HwpForge Rust'){'HwpForge Rust 0.16.11'}else{'HwpForge 0.16.11'});Offline=$true;NativeLayoutVerified=$false;TemporaryPath=$workspace
        }) -Warnings @($layoutWarning)
        if($source.Data.PSObject.Properties['LegacyHwpPadding'] -and $source.Data.LegacyHwpPadding){
            $result.Warnings+=@($source.Warnings | Where-Object {$_ -like '*FAT*'})
        }
        if($null -ne $fit -and $fit.Splits.Count -gt 0){$result.Warnings+=@("새 작업본에서 본문 높이를 넘는 표 $($fit.Splits.Count)개를 셀 단위로 쪽을 넘기도록 변경했습니다. 셀 내용은 유지했고 실제 쪽 배치는 미검증입니다.")}
        if($null -ne $fit -and $fit.Resized.Count -gt 0){$result.Warnings+=@("새 작업본에서 표 $($fit.Resized.Count)개의 열 너비를 비례 축소했습니다. 글자와 병합 범위를 유지했으며 줄바꿈과 쪽 배치가 달라질 수 있습니다.")}
        if($null -ne $fit -and $fit.Count -gt 0){$result.Warnings+=@("본문 영역에 맞춰 표 $($fit.Count)개의 바깥 여백을 줄였습니다. 안쪽 여백은 유지했습니다.")}
        if($withMaster){$result.Warnings+=@('원본 바탕쪽을 본문과 분리하여 적용 위치와 문단을 대조했습니다. 한컴에서의 반복 배치와 자동 쪽 번호 표시는 미검증입니다.')}
        if($dynamicSections.Count){$result.Warnings+=@('날짜 또는 사용자 정보 필드의 원래 명령·표시값·서식을 보존했습니다. 한글에서 여는 환경에 따라 값이 갱신될 수 있으므로 외부 공유 전 확인하세요.')}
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
