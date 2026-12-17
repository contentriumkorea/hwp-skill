Set-StrictMode -Version Latest

function Get-HwpColumnDefinitionsForAudit {
    param([object[]]$Records)
    $result=[Collections.Generic.List[object]]::new();$paragraph=-1;$marker=$false
    $cellHeader=$false;$inCell=$false;$paragraphLevel=-1
    foreach($record in $Records){
        $previousCell=$cellHeader
        $cellHeader=$record.tagId -eq 0x48 -and $record.level -eq 2 -and $record.payload.Length -eq 47
        if($record.tagId -eq 0x42){
            $paragraph++;$marker=$false;$paragraphLevel=$record.level
            $inCell=$paragraphLevel -eq 2 -and $previousCell
            continue
        }
        if($record.tagId -eq 0x43){
            $marker=$false;$p=[byte[]]$record.payload;$offset=0
            if($inCell){
                $marker=$record.level -eq 3 -and $p.Length -ge 16 -and [BitConverter]::ToString($p,0,16) -ceq '02-00-64-6C-6F-63-00-00-00-00-00-00-00-00-02-00'
                continue
            }
            if($record.level -ne 1 -or $paragraphLevel -ne 0){continue}
            while($offset+16 -le $p.Length -and $p[$offset] -eq 2 -and $p[$offset+1] -eq 0 -and $p[$offset+14] -eq 2 -and $p[$offset+15] -eq 0){
                $id=[Text.Encoding]::ASCII.GetString($p,$offset+2,4)
                if($id -ceq 'dloc'){$marker=$true;break}
                if($id -cne 'dces'){break};$offset+=16
            }
            continue
        }
        if($record.tagId -ne 0x47 -or $record.payload.Length -lt 4 -or [Text.Encoding]::ASCII.GetString($record.payload,0,4) -cne 'dloc'){continue}
        $p=[byte[]]$record.payload
        if($inCell -and ($record.level -ne 3 -or $p.Length -ne 16 -or
           [BitConverter]::ToString($p) -cne '64-6C-6F-63-04-10-00-00-00-00-00-00-00-00-00-00')){throw 'Unsupported HWP cell column definition.'}
        if($paragraph -lt 0 -or (!$inCell -and $record.level -ne 1) -or -not $marker -or $p.Length -lt 16 -or ($result.Count -gt 0 -and $result[$result.Count-1].paragraph -eq $paragraph)){throw 'Unsupported HWP column anchor.'}
        $properties=[BitConverter]::ToUInt16($p,4);$count=($properties -shr 2) -band 255;$gap=[BitConverter]::ToUInt16($p,6)
        if($count -lt 1 -or $count -gt 16){throw 'Unsupported HWP column definition.'}
        $widths=[Collections.Generic.List[object]]::new()
        if($properties -eq (0x1000 -bor ($count -shl 2)) -and $p.Length -eq 16 -and $p[8] -eq 0 -and $p[9] -eq 0){$lineStart=10}
        elseif($properties -eq ($count -shl 2) -and $count -eq 2 -and $gap -eq 0 -and $p.Length -eq 22 -and $p[14] -eq 0 -and $p[15] -eq 0){
            $first=[BitConverter]::ToUInt16($p,8);$between=[BitConverter]::ToUInt16($p,10);$second=[BitConverter]::ToUInt16($p,12)
            if($first -eq 0 -or $second -eq 0){throw 'Invalid HWP column width.'}
            $widths.Add([pscustomobject]@{width=$first;gap=$between});$widths.Add([pscustomobject]@{width=$second;gap=0});$lineStart=16
        }else{throw 'Unsupported HWP column definition.'}
        $line=$null
        if($p[$lineStart] -eq 0 -and $p[$lineStart+1] -eq 0 -and $p[$lineStart+2] -eq 0 -and $p[$lineStart+3] -eq 0 -and $p[$lineStart+4] -eq 0 -and $p[$lineStart+5] -eq 0){}
        elseif($widths.Count -eq 0 -and $p[$lineStart+5] -eq 0 -and $count -gt 1){
            switch (('{0}/{1}' -f $p[$lineStart],$p[$lineStart+1])) {
                '4/6' {$type='DASH_DOT';$width='0.4 mm'}
                '4/1' {$type='DASH_DOT';$width='0.12 mm'}
                '8/9' {$type='DOUBLE_SLIM';$width='0.7 mm'}
                default {throw 'Unsupported HWP column separator.'}
            }
            $line=[pscustomobject]@{type=$type;width=$width;color=('#{0:X2}{1:X2}{2:X2}' -f $p[$lineStart+2],$p[$lineStart+3],$p[$lineStart+4])}
        }
        else{throw 'Unsupported HWP column separator.'}
        $result.Add([pscustomobject]@{paragraph=$paragraph;inCell=$inCell;count=$count;gap=$gap;widths=$widths.ToArray();line=$line});$marker=$false
    }
    if($result.Count -eq 0 -or $result[0].paragraph -ne 0 -or $result[0].inCell){throw 'Missing initial HWP column definition.'}
    return ,$result.ToArray()
}

function Assert-HwpColumnNodesForAudit {
    param([Xml.XmlDocument]$Target,[object[]]$Expected)
    $ns=[Xml.XmlNamespaceManager]::new($Target.NameTable);$ns.AddNamespace('hp','http://www.hancom.co.kr/hwpml/2011/paragraph')
    $paragraphs=@($Target.SelectNodes('//hp:p',$ns));$nodes=@($Target.SelectNodes('//hp:colPr',$ns))
    if($nodes.Count -ne $Expected.Count){throw 'Converted column transition count differs.'}
    for($i=0;$i -lt $nodes.Count;$i++){
        $column=$nodes[$i];$source=$Expected[$i];$parent=$column.SelectSingleNode('ancestor::hp:p[1]',$ns)
        if($source.paragraph -ge $paragraphs.Count -or -not [object]::ReferenceEquals($parent,$paragraphs[$source.paragraph])){throw 'Converted column transition anchor differs.'}
        $cell=$parent.SelectSingleNode('parent::hp:subList/parent::hp:tc',$ns)
        if($source.inCell -ne ($null -ne $cell) -or ($source.inCell -and $null -ne $parent.SelectSingleNode('preceding-sibling::hp:p',$ns)) -or
           (!$source.inCell -and $null -ne $parent.SelectSingleNode('ancestor::hp:tc',$ns))){throw 'Converted cell column anchor differs.'}
        $run=$column.SelectSingleNode('parent::hp:ctrl/parent::hp:run',$ns)
        if($null -eq $run -or -not [object]::ReferenceEquals($run.ParentNode,$parent)){throw 'Converted column is not a direct paragraph control.'}
        foreach($prior in $parent.SelectNodes('.//*')){
            if([object]::ReferenceEquals($prior,$column)){break}
            if($prior.NamespaceURI -ceq $ns.LookupNamespace('hp') -and $prior.LocalName -cin @('t','tbl','pic','equation','container','line','rect','ellipse','polygon','arc','curve','textart')){throw 'Converted column follows paragraph content.'}
        }
        $same=if($source.widths.Count -eq 0){'1'}else{'0'}
        foreach($pair in @(@('type','NEWSPAPER'),@('layout','LEFT'),@('colCount',[string]$source.count),@('sameSz',$same),@('sameGap',[string]$source.gap))){if($column.GetAttribute($pair[0]) -cne $pair[1]){throw 'Converted column settings differ.'}}
        $children=@($column.SelectNodes('./*'))
        if($source.widths.Count -gt 0){
            if($children.Count -ne $source.widths.Count){throw 'Converted column widths differ.'}
            for($j=0;$j -lt $children.Count;$j++){if($children[$j].LocalName -cne 'colSz' -or $children[$j].NamespaceURI -cne $ns.LookupNamespace('hp') -or $children[$j].GetAttribute('width') -cne [string]$source.widths[$j].width -or $children[$j].GetAttribute('gap') -cne [string]$source.widths[$j].gap){throw 'Converted column widths differ.'}}
        }
        elseif($null -eq $source.line){if($children.Count -ne 0){throw 'Unexpected column separator.'}}
        else{
            if($children.Count -ne 1 -or $children[0].LocalName -cne 'colLine' -or $children[0].NamespaceURI -cne $ns.LookupNamespace('hp')){throw 'Missing or unsupported column separator.'}
            foreach($key in @('type','width','color')){if($children[0].GetAttribute($key) -cne $source.line.$key){throw 'Converted column separator differs.'}}
        }
    }
}

function Assert-HwpColumnConversionForAudit {
    param([string]$SourcePath,$Source,[string]$CandidatePath)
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
            try{$verified=@{};foreach($section in @($Source.Sections)){
                if($section.name -cnotmatch '^Section(0|[1-9][0-9]*)$'){throw 'Unsupported HWP section name.'}
                $name='Contents/section'+$Matches[1]+'.xml';$entries=@($zip.Entries|Where-Object {$_.FullName -ceq $name})
                if($entries.Count -ne 1 -or $entries[0].Length -gt 128MB){throw 'Missing, duplicated or oversized HWPX section.'}
                $stream=$entries[0].Open();try{$settings=[Xml.XmlReaderSettings]::new();$settings.DtdProcessing=[Xml.DtdProcessing]::Prohibit;$settings.XmlResolver=$null;$settings.MaxCharactersInDocument=128MB;$reader=[Xml.XmlReader]::Create($stream,$settings);try{$target=[Xml.XmlDocument]::new();$target.XmlResolver=$null;$target.Load($reader)}finally{$reader.Dispose()}}finally{$stream.Dispose()}
                $bytes=$compound.ReadStream('BodyText',$section.name,134217728);if($Source.Compressed){$bytes=[Contentrium.HwpSkill.CompoundFileReader]::ExpandDeflate($bytes,536870912)}
                $records=@(Get-HwpPortableRecords $bytes)
                if ($section.PSObject.Properties['masterPageCount'] -and $section.masterPageCount -eq 1 -and
                    $section.masterPages.Count -eq 1 -and $section.masterPages[0].type -ceq 'BOTH') {
                    # The manuscript list comes between the outer column marker and its control.
                    if ($records.Count -lt 19 -or $records[11].tagId -ne 0x48 -or
                        $records[11].level -ne 2 -or $records[-1].tagId -ne 0x47 -or $records[-1].level -ne 1) {
                        throw 'Unsupported manuscript column control.'
                    }
                    $records=@($records[0..10]) + @($records[-1])
                }
                $expected=Get-HwpColumnDefinitionsForAudit $records
                Assert-HwpColumnNodesForAudit $target $expected
                $verified[[string]$section.name]=$true
            };return $verified}finally{$compound.Dispose()}
        }finally{$zip.Dispose()}
    }finally{$file.Dispose()}
}
Export-ModuleMember -Function Get-HwpColumnDefinitionsForAudit,Assert-HwpColumnNodesForAudit,Assert-HwpColumnConversionForAudit
