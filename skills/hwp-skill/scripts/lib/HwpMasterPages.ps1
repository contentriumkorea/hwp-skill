# Shared by inspection and editing. A filename alone never identifies a master.
function Get-HwpxMasterReferences {
    param([xml]$Section, $Items, $ByPart, [int]$SectionIndex)
    $ns = [Xml.XmlNamespaceManager]::new($Section.NameTable)
    $ns.AddNamespace('hp','http://www.hancom.co.kr/hwpml/2011/paragraph')
    $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($properties in $Section.DocumentElement.SelectNodes('hp:p/hp:run/hp:secPr',$ns)) {
        $refs = $properties.SelectNodes('hp:masterPage',$ns)
        $count = $properties.GetAttribute('masterPageCnt')
        if (($properties.HasAttribute('masterPageCnt') -and ($count -cnotmatch '^[0-9]{1,5}$' -or [int]$count -ne $refs.Count)) -or
            ($refs.Count -gt 0 -and !$properties.HasAttribute('masterPageCnt'))) {
            throw [IO.InvalidDataException]::new('Inconsistent HWPX master page count.')
        }
        foreach ($reference in $refs) {
            $id = $reference.GetAttribute('idRef')
            if ([string]::IsNullOrWhiteSpace($id) -or !$Items.ContainsKey($id) -or !$ids.Add($id)) {
                throw [IO.InvalidDataException]::new('Missing or duplicate master page reference.')
            }
            $part = $Items[$id]
            if ($part -cnotmatch '^Contents/[^/\\:\x00-\x1f]+[.]xml\z' -or $part -ieq 'Contents/header.xml') {
                throw [IO.InvalidDataException]::new('Unsafe master page path.')
            }
            if (!$ByPart.ContainsKey($part)) {
                if ($ByPart.Count -ge 4096) { throw [IO.InvalidDataException]::new('Too many master pages.') }
                $ByPart.Add($part,[pscustomobject]@{Id=$id; Part=$part; Sections=[Collections.Generic.List[int]]::new()})
            }
            $owner=$ByPart[$part]
            if ($owner.Id -cne $id -or $owner.Part -cne $part) {
                throw [IO.InvalidDataException]::new('Aliased master page path.')
            }
            $owner.Sections.Add($SectionIndex)
            $id
        }
    }
    if ($ids.Count -ne $Section.SelectNodes('//hp:masterPage',$ns).Count) {
        throw [IO.InvalidDataException]::new('A master page reference is outside section properties.')
    }
}

function Assert-HwpxMasterPaths {
    param($Items, $ByPart)
    if (!$ByPart.Count) { return }
    foreach ($item in $Items.GetEnumerator()) {
        if ($ByPart.ContainsKey($item.Value) -and $ByPart[$item.Value].Id -cne $item.Key) {
            throw [IO.InvalidDataException]::new('A master page path is used by multiple manifest items.')
        }
    }
}

function Assert-HwpxMasterDocument {
    param([xml]$Document, $Owner)
    $root=$Document.DocumentElement
    if ($null -eq $root -or $root.LocalName -cne 'masterPage' -or
        $root.NamespaceURI -cnotin @('','http://www.hancom.co.kr/hwpml/2011/master-page') -or
        $root.GetAttribute('id') -cne $Owner.Id -or
        $root.GetAttribute('type') -cnotin @('BOTH','EVEN','ODD','OPTIONAL_PAGE') -or
        $root.SelectNodes('*').Count -ne 1 -or
        $root.SelectNodes("*[local-name()='subList' and namespace-uri()='http://www.hancom.co.kr/hwpml/2011/paragraph']").Count -ne 1 -or
        $null -ne $root.SelectSingleNode(".//*[local-name()='masterPage' or local-name()='secPr']")) {
        throw [IO.InvalidDataException]::new('Invalid master page document, identity or content list.')
    }
}
