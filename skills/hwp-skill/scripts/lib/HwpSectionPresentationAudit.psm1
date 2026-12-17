Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'HwpMasterAudit.ps1')

function Get-HwpSectionPresentationIndexes {
    param([object[]]$Records)
    $parent=$null;$found=[Collections.Generic.List[int]]::new()
    for($i=0;$i -lt $Records.Count;$i++){
        $r=$Records[$i]
        if($null -ne $parent -and $r.level -le $parent){$parent=$null}
        if($r.tagId -eq 0x57 -and $null -ne $parent -and $r.level -eq ($parent+1)){
            if($found.Count -ne 0 -or $r.payload.Length -ne 280){throw 'Unsupported section presentation record.'}
            $sha=[Security.Cryptography.SHA256]::Create()
            try{$hash=([BitConverter]::ToString($sha.ComputeHash([byte[]]$r.payload))).Replace('-','').ToLowerInvariant()}finally{$sha.Dispose()}
            if($hash -cnotin @('7b7d797f78e5a30707da88a1cfa369ffcbbbb0f63dc04c2524a84e674732f12c','6e323a37209ca780bdb2478ab7095b7187f0f790b2445e97b003739f65d9856c')){throw 'Unverified section presentation data.'}
            $found.Add($i)
        }
        if($r.tagId -eq 0x47 -and $r.payload.Length -ge 4 -and [Text.Encoding]::ASCII.GetString($r.payload,0,4) -ceq 'dces'){$parent=[int]$r.level}
    }
    return ,$found.ToArray()
}

function Assert-HwpPresentationAttributes {
    param([Xml.XmlElement]$Node,[hashtable]$Expected)
    foreach($attr in @($Node.Attributes)){
        if($attr.NamespaceURI -ceq 'http://www.w3.org/2000/xmlns/'){continue}
        if($attr.NamespaceURI -cne '' -or -not $Expected.ContainsKey($attr.LocalName) -or $attr.Value -cne $Expected[$attr.LocalName]){throw 'Unexpected section presentation attribute.'}
    }
    foreach($key in $Expected.Keys){if(-not $Node.HasAttribute($key) -or $Node.GetAttribute($key) -cne $Expected[$key]){throw 'HWP and HWPX section presentation attributes differ.'}}
}

function Assert-HwpSectionOptions {
    param([object[]]$Records,[Xml.XmlDocument]$Target)
    $defs=@($Records | Where-Object {$_.tagId -eq 0x47 -and $_.payload.Length -ge 4 -and [Text.Encoding]::ASCII.GetString($_.payload,0,4) -ceq 'dces'})
    if($defs.Count -ne 1 -or $defs[0].payload.Length -lt 28){throw 'Missing or ambiguous HWP section definition.'}
    $p=$defs[0].payload
    $flags=[BitConverter]::ToUInt32($p,4)
    $parity=($flags -shr 20) -band 3
    if((($flags -band 0x380027) -ne $flags -and $flags -ne 0x20400000) -or $parity -eq 3){throw 'Unsupported HWP section flags.'}
    $page=[BitConverter]::ToUInt16($p,20)
    if($page -eq 1 -or ($parity -ne 0 -and $page -ne 0)){throw 'Unverified HWP section page start.'}
    $ns=[Xml.XmlNamespaceManager]::new($Target.NameTable)
    $ns.AddNamespace('hp','http://www.hancom.co.kr/hwpml/2011/paragraph')
    $roots=$Target.SelectNodes('//hp:secPr',$ns)
    $nodes=$Target.SelectNodes('//hp:secPr/hp:visibility',$ns)
    if($roots.Count -ne 1 -or $nodes.Count -ne 1){throw 'Missing or duplicate HWPX section visibility.'}
    $grid=$roots[0].SelectNodes('hp:grid',$ns)
    if ($grid.Count -gt 1 -or (($flags -eq 0x20400000 -or [BitConverter]::ToUInt32($p,10)) -and $grid.Count -ne 1)) {throw 'Missing or duplicate section grid.'}
    if ($grid.Count -and ($grid[0].GetAttribute('lineGrid') -cne [string][BitConverter]::ToInt16($p,10) -or
        $grid[0].GetAttribute('charGrid') -cne [string][BitConverter]::ToInt16($p,12) -or
        $grid[0].GetAttribute('wonggojiFormat') -cne [string](($flags -shr 22) -band 1))) {throw 'Converted section grid differs.'}
    $v=$nodes[0]
    $start=$roots[0].SelectNodes('hp:startNum',$ns)
    if($start.Count -ne 1 -or $start[0].GetAttribute('pageStartsOn') -cne @('BOTH','EVEN','ODD')[$parity] -or
       $start[0].GetAttribute('page') -cne [string]$page){throw 'Converted section page start differs.'}
    foreach($entry in @(@('pic',22),@('tbl',24),@('equation',26))){
        if([BitConverter]::ToUInt16($p,$entry[1]) -ne 0 -or $start[0].GetAttribute($entry[0]) -cne '0'){throw 'Unverified section object numbering.'}
    }
    foreach($entry in @(@('spaceColumns',8),@('outlineShapeIDRef',18))){
        if($roots[0].GetAttribute($entry[0]) -cne [string][BitConverter]::ToUInt16($p,$entry[1])){throw 'Converted section gap or outline reference differs.'}
    }
    foreach($entry in @(@('hideFirstHeader',0),@('hideFirstFooter',1),@('hideFirstMasterPage',2),@('hideFirstPageNum',5),@('hideFirstEmptyLine',19))){
        if($v.GetAttribute($entry[0]) -cne [string](($flags -shr $entry[1]) -band 1)){throw 'Converted section visibility differs.'}
    }
    if($v.GetAttribute('fill') -cne 'SHOW_ALL' -or $v.GetAttribute('border') -cne 'SHOW_ALL' -or $v.GetAttribute('showLineNumber') -cne '0'){throw 'Unverified section visibility mode.'}
}

function Assert-HwpSectionPresentationNode {
    param([Xml.XmlDocument]$Target,[bool]$Expected)
    $ns=[Xml.XmlNamespaceManager]::new($Target.NameTable)
    $ns.AddNamespace('hp','http://www.hancom.co.kr/hwpml/2011/paragraph')
    $ns.AddNamespace('hc','http://www.hancom.co.kr/hwpml/2011/core')
    $sec=@($Target.SelectNodes('//hp:secPr',$ns))
    if($sec.Count -ne 1){throw 'Missing or duplicate section definition.'}
    $nodes=@($sec[0].SelectNodes('./hp:presentation',$ns))
    if(-not $Expected){if($nodes.Count -ne 0){throw 'Unexpected HWPX section presentation.'};return}
    if($nodes.Count -ne 1){throw 'Missing or duplicate HWPX section presentation.'}
    $presentation=$nodes[0]
    Assert-HwpPresentationAttributes $presentation @{effect='none';soundIDRef='';invertText='1';autoshow='0';showtime='0';applyto='WholeDoc'}
    $children=@($presentation.SelectNodes('./*'));if($children.Count -ne 1 -or $children[0].LocalName -cne 'fillBrush' -or $children[0].NamespaceURI -cne $ns.LookupNamespace('hc')){throw 'Unexpected section fill brush.'}
    Assert-HwpPresentationAttributes $children[0] @{}
    $gradient=@($children[0].SelectNodes('./*'));if($gradient.Count -ne 1 -or $gradient[0].LocalName -cne 'gradation' -or $gradient[0].NamespaceURI -cne $ns.LookupNamespace('hc')){throw 'Unexpected section gradient.'}
    Assert-HwpPresentationAttributes $gradient[0] @{type='LINEAR';angle='0';centerX='50';centerY='0';step='100';colorNum='2';stepCenter='50';alpha='0'}
    $colors=@($gradient[0].SelectNodes('./*'));if($colors.Count -ne 2){throw 'Unexpected section gradient colors.'}
    for($i=0;$i -lt 2;$i++){
        if($colors[$i].LocalName -cne 'color' -or $colors[$i].NamespaceURI -cne $ns.LookupNamespace('hc') -or $colors[$i].HasChildNodes){throw 'Unexpected section gradient color.'}
        Assert-HwpPresentationAttributes $colors[$i] @{value=@('#0000FF','#000000')[$i]}
    }
}

. (Join-Path $PSScriptRoot 'HwpHorizontalLineAudit.ps1')
. (Join-Path $PSScriptRoot 'HwpRectangleAudit.ps1')
. (Join-Path $PSScriptRoot 'HwpInlineMarkAudit.ps1')
. (Join-Path $PSScriptRoot 'HwpDynamicFieldAudit.ps1')

function Assert-HwpSectionPresentationConversionForAudit {
    param([string]$SourcePath,$Source,[string]$CandidatePath,[hashtable]$LineSections,[hashtable]$DynamicSections,[hashtable]$InlineSections,[hashtable]$PromptSections,[hashtable]$RectangleSections)
    Import-Module (Join-Path $PSScriptRoot 'HwpPortable.psm1') -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot 'HwpDocumentModel.psm1') -ErrorAction Stop
    Add-Type -AssemblyName System.IO.Compression
    $file=[IO.File]::Open($CandidatePath,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    try{
        if($file.Length -gt 100MB){throw 'HWPX package exceeds the audit limit.'}
        $zip=[IO.Compression.ZipArchive]::new($file,[IO.Compression.ZipArchiveMode]::Read,$true)
        try{
            if($zip.Entries.Count -gt 100000){throw 'HWPX package has too many entries.'}
            $compound=[Contentrium.HwpSkill.CompoundFileReader]::Open($SourcePath)
            try{
                $verified=@{}
                $fieldIds=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
                foreach($section in @($Source.Sections)){
                    if($section.name -cnotmatch '^Section(0|[1-9][0-9]*)$'){throw 'Unsupported HWP section name.'}
                    $name='Contents/section'+$Matches[1]+'.xml';$entries=@($zip.Entries|Where-Object {$_.FullName -ceq $name})
                    if($entries.Count -ne 1 -or $entries[0].Length -gt 128MB){throw 'Missing, duplicated or oversized HWPX section.'}
                    $stream=$entries[0].Open()
                    try{$settings=[Xml.XmlReaderSettings]::new();$settings.DtdProcessing=[Xml.DtdProcessing]::Prohibit;$settings.XmlResolver=$null;$settings.MaxCharactersInDocument=128MB
                        $reader=[Xml.XmlReader]::Create($stream,$settings)
                        try{$target=[Xml.XmlDocument]::new();$target.XmlResolver=$null;$target.PreserveWhitespace=$true;$target.Load($reader)}finally{$reader.Dispose()}
                    }finally{$stream.Dispose()}
                    $bytes=$compound.ReadStream('BodyText',$section.name,134217728)
                    if($Source.Compressed){$bytes=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($bytes,536870912)}
                    $records=@(Get-HwpPortableRecords $bytes)
                    Assert-HwpSectionOptions $records $target
                    $manuscript=$false
                    if ($section.PSObject.Properties['masterPageCount'] -and $section.masterPageCount -gt 0) {
                        $manuscript=$section.masterPages.Count -eq 1 -and $section.masterPages[0].type -ceq 'BOTH'
                        Join-HwpMasterForAudit $zip $target $records $section
                    }
                    if($null -ne $RectangleSections){
                        $boxes=Assert-HwpRectangles $records $target -Manuscript:$manuscript
                        if($boxes){$RectangleSections[[string]$section.name]=$boxes}
                    }
                    if($null -ne $LineSections){
                        $lineCount=Assert-HwpHorizontalLines $records $target
                        if($lineCount -gt 0){$LineSections[[string]$section.name]=$lineCount}
                    }
                    if($null -ne $DynamicSections){
                        $marks=0;$prompts=0
                        $fieldCount=Assert-HwpDynamicFields $records $target $fieldIds ([ref]$marks) ([ref]$prompts)
                        if($prompts -gt 0 -and $null -ne $PromptSections){$PromptSections[[string]$section.name]=$prompts}
                        if($marks -gt 0 -and $null -ne $InlineSections){$InlineSections[[string]$section.name]=$marks}
                        if($fieldCount -gt 0){$DynamicSections[[string]$section.name]=$fieldCount}
                    }
                    $indexes=Get-HwpSectionPresentationIndexes $records
                    Assert-HwpSectionPresentationNode $target ($indexes.Count -eq 1)
                    $verified[[string]$section.name]=$indexes.Count -eq 1
                }
                return $verified
            }finally{$compound.Dispose()}
        }finally{$zip.Dispose()}
    }finally{$file.Dispose()}
}
Export-ModuleMember -Function Get-HwpSectionPresentationIndexes,Assert-HwpSectionPresentationNode,Assert-HwpSectionPresentationConversionForAudit
