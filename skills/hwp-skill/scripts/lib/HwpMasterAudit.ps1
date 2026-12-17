# The Rust worker creates a candidate. Reopen the master independently in
# PowerShell before including it in the existing text, cell and style checks.
function Join-HwpMasterForAudit {
    param($Zip,[xml]$Target,$Records,$Section)
    $ns=[Xml.XmlNamespaceManager]::new($Target.NameTable)
    $ns.AddNamespace('hp','http://www.hancom.co.kr/hwpml/2011/paragraph')
    $ref=$Target.SelectNodes('//hp:secPr/hp:masterPage',$ns)
    if ($Section.masterPageCount -ne 1 -or $Section.masterPages.Count -ne 1 -or
        $ref.Count -ne 1 -or $ref[0].GetAttribute('idRef') -cne 'masterpage0' -or
        $ref[0].ParentNode.GetAttribute('masterPageCnt') -cne '1') { throw 'Master page owner differs.' }
    $entries=@($Zip.Entries | Where-Object { $_.FullName -ceq 'Contents/masterpage0.xml' })
    if ($entries.Count -ne 1 -or $entries[0].Length -gt 16MB) { throw 'Missing or oversized master part.' }
    $settings=[Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing=[Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver=$null
    $settings.MaxCharactersInDocument=16MB
    $stream=$entries[0].Open()
    try {
        $reader=[Xml.XmlReader]::Create($stream,$settings)
        try {
            $xml=[Xml.XmlDocument]::new()
            $xml.XmlResolver=$null
            $xml.PreserveWhitespace=$true
            $xml.Load($reader)
        } finally { $reader.Dispose() }
    } finally { $stream.Dispose() }

    $master=$Section.masterPages[0]
    $root=$xml.DocumentElement
    $list=$root.SelectSingleNode('hp:subList',$ns)
    if ($null -eq $list -or $root.LocalName -cne 'masterPage' -or $root.NamespaceURI -cne '' -or
        $root.GetAttribute('id') -cne 'masterpage0' -or $root.GetAttribute('type') -cne $master.type -or
        $root.GetAttribute('pageDuplicate') -cne '0' -or $root.GetAttribute('pageFront') -cne '0' -or
        $list.GetAttribute('textWidth') -cne [string]$master.textWidth -or
        $list.GetAttribute('textHeight') -cne [string]$master.textHeight -or
        $list.GetAttribute('textDirection') -cne 'HORIZONTAL' -or $list.GetAttribute('vertAlign') -cne 'TOP' -or
        $list.GetAttribute('lineWrap') -cne 'BREAK' -or $list.SelectNodes('hp:p',$ns).Count -ne 1 -or
        $master.declaredParagraphCount -ne 1 -or $Target.SelectNodes('//hp:p',$ns).Count -ne $master.paragraphStartIndex -or
        $list.SelectNodes('.//hp:p',$ns).Count -ne $master.paragraphCount -or $Target.SelectNodes('//hp:tbl',$ns).Count) {
        throw 'Master list attributes, body paragraph count or table ownership differs.'
    }
    $headers=@($Records | Where-Object { $_.tagId -eq 0x48 -and $_.payload.Length -eq 34 })
    if ($headers.Count -ne 1) { throw 'Ambiguous master page source list.' }
    $header=$headers[0].payload
    $type=[BitConverter]::ToUInt16($header,18)
    $tables=$list.SelectNodes('.//hp:tbl',$ns)
    if ($master.type -ceq 'BOTH') {
        if ($type -ne 0 -or !$Section.grid[0].wonggojiFormat -or $master.paragraphStartIndex -ne 1 -or
            $headers[0].level -ne 2 -or $tables.Count -ne 1 -or $master.tableCount -ne 1 -or
            $root.GetAttribute('pageNumber') -cne '0' -or $null -eq $list.SelectSingleNode('hp:p/hp:run/hp:tbl',$ns)) {
            throw 'Manuscript grid does not have one master table.'
        }
        $masterColumns=$list.SelectNodes('.//hp:colPr',$ns)
        $inner=@($Records|Where-Object { $_.tagId -eq 0x47 -and $_.level -eq 3 -and $_.payload.Length -ge 4 -and [Text.Encoding]::ASCII.GetString($_.payload,0,4) -ceq 'dloc' })
        if ($masterColumns.Count -ne $inner.Count -or $inner.Count -gt 1) { throw 'Master column count differs.' }
        if ($inner.Count) {
            $col=$masterColumns[0]
            if ([BitConverter]::ToString($inner[0].payload) -cne '64-6C-6F-63-04-10-00-00-00-00-00-00-00-00-00-00' -or
                $null -eq $list.SelectSingleNode('hp:p/hp:run[1]/hp:ctrl[1]/hp:colPr',$ns) -or
                $col.GetAttribute('colCount') -cne '1' -or $col.GetAttribute('sameSz') -cne '1' -or
                $col.GetAttribute('sameGap') -cne '0' -or $col.GetAttribute('type') -cne 'NEWSPAPER' -or
                $col.GetAttribute('layout') -cne 'LEFT' -or $col.HasChildNodes) {throw 'Master column definition differs.'}
        }
        $controls=@($Records | Where-Object { $_.tagId -eq 0x47 -and $_.payload.Length -ge 4 -and [Text.Encoding]::ASCII.GetString($_.payload,0,4) -ceq ' lbt' })
        if ($controls.Count -ne 1 -or $controls[0].level -ne 3 -or $controls[0].payload.Length -ne 48 -or
            [BitConverter]::ToUInt32($controls[0].payload,4) -ne 0x182a2000) { throw 'Unexpected master table anchor.' }
        $p=$controls[0].payload
        $tbl=$tables[0]
        $pos=$tbl.SelectSingleNode('hp:pos',$ns)
        $size=$tbl.SelectSingleNode('hp:sz',$ns)
        $margin=$tbl.SelectSingleNode('hp:outMargin',$ns)
        if ($null -eq $pos -or $null -eq $size -or $null -eq $margin -or
            $pos.GetAttribute('vertRelTo') -cne 'PAPER' -or $pos.GetAttribute('horzRelTo') -cne 'PAPER' -or
            $pos.GetAttribute('treatAsChar') -cne '0' -or $pos.GetAttribute('vertAlign') -cne 'TOP' -or
            $pos.GetAttribute('horzAlign') -cne 'LEFT' -or $pos.GetAttribute('flowWithText') -cne '1' -or
            $size.GetAttribute('widthRelTo') -cne 'ABSOLUTE' -or $size.GetAttribute('heightRelTo') -cne 'ABSOLUTE') {
            throw 'Master table paper reference differs.'
        }
        foreach ($pair in @(@($pos,'vertOffset',8),@($pos,'horzOffset',12),@($size,'width',16),@($size,'height',20),@($tbl,'zOrder',24),@($tbl,'id',36))) {
            if ($pair[0].GetAttribute($pair[1]) -cne [string][BitConverter]::ToUInt32($p,$pair[2])) { throw 'Master table placement differs.' }
        }
        foreach ($side in @(@('left',28),@('right',30),@('top',32),@('bottom',34))) {
            if ($margin.GetAttribute($side[0]) -cne [string][BitConverter]::ToUInt16($p,$side[1])) { throw 'Master table margin differs.' }
        }
        $page=$Section.pageDefinitions[0]
        if ([long]$pos.GetAttribute('horzOffset') + [long]$size.GetAttribute('width') -gt $page.width.raw -or
            [long]$pos.GetAttribute('vertOffset') + [long]$size.GetAttribute('height') -gt $page.height.raw) {
            throw 'Master table exceeds the physical paper.'
        }
    } elseif ($master.type -cne 'OPTIONAL_PAGE' -or $headers[0].level -ne 1 -or $type -ne 5 -or
        $root.GetAttribute('pageNumber') -cne '2' -or $master.tableCount -or $tables.Count -or
        $master.paragraphCount -ne 1 -or $list.SelectNodes('hp:p/hp:run/hp:t',$ns).Count -ne 1) {
        throw 'Unverified optional page master properties.'
    }
    # In-memory audit tree only. This order matches the native record stream.
    $paragraph=$list.SelectSingleNode('hp:p',$ns)
    $null=$Target.DocumentElement.AppendChild($Target.ImportNode($paragraph,$true))
}
