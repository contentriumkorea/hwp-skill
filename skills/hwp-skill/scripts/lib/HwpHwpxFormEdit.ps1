. (Join-Path $PSScriptRoot 'HwpClickCommand.ps1')

# Keep each original control in place. Only plain text is writable here.
function Get-ScopedRunTextNodes {
    param([Xml.XmlElement]$Run, [switch]$Parts)
    foreach ($node in $Run.ChildNodes) {
        if ($node.NodeType -in @('Whitespace','SignificantWhitespace')) { continue }
        if ($node.NodeType -ne 'Element' -or $node.NamespaceURI -cne $script:ScopedHp) {
            throw 'Unknown run child.'
        }
        if ($node.LocalName -ceq 't') { $node; continue }
        if ($node.LocalName -ceq 'secPr') { continue }
        if ($Parts -and $node.LocalName -cin @('pic','rect','ellipse','line','tbl','equation','compose','dutmal')) { continue }
        if ($node.LocalName -cne 'ctrl' -or $node.SelectNodes('*').Count -eq 0) {
            throw 'Unsupported control-bearing run.'
        }
        foreach ($control in $node.ChildNodes) {
            if ($control.NodeType -in @('Whitespace','SignificantWhitespace')) { continue }
            if ($control.NodeType -ne 'Element' -or $control.NamespaceURI -cne $script:ScopedHp) {
                throw 'Unknown inline control.'
            }
            if ($control.LocalName -cin @('colPr','header','footer','pageNum','pageHiding','pageNumCtrl')) { continue }
            if ($Parts -and $control.LocalName -cin @('bookmark','footNote','endNote','indexmark','autoNum','newNum')) { continue }
            throw 'Use a field-specific edit for fields. Unknown controls are blocked.'
        }
    }
}

# A field can start and end in different runs or paragraphs. Index the
# original document once before planning edits, never the partially edited DOM.
function Get-ScopedFieldIndex {
    param([Xml.XmlDocument]$Document, [Xml.XmlNamespaceManager]$Ns)
    $inside=[Collections.Generic.HashSet[Xml.XmlNode]]::new()
    $pairs=[Collections.Generic.Dictionary[Xml.XmlNode,Xml.XmlNode]]::new()
    $duplicates=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $found=@{Inside=$inside;Pairs=$pairs;DuplicateIds=$duplicates}
    if (!$Document.SelectSingleNode('//hp:fieldBegin|//hp:fieldEnd',$Ns)) { return $found }
    $open=[Collections.Generic.Stack[Xml.XmlNode]]::new()
    foreach($node in $Document.SelectNodes('//hp:run|//hp:fieldBegin|//hp:fieldEnd',$Ns)) {
        if ($node.LocalName -ceq 'run') {
            if ($open.Count) {
                $null=$inside.Add($node)
                $null=$inside.Add($node.ParentNode)
            }
            continue
        }
        if ($node.LocalName -ceq 'fieldBegin') {
            $id=$node.GetAttribute('id')
            if (!$seen.Add($id)) { $null=$duplicates.Add($id) }
            if ($open.Count -ge 64) { throw 'Excessive field nesting.' }
            $open.Push($node)
            continue
        }
        if (!$open.Count) { throw 'Unmatched field end.' }
        $first=$open.Pop()
        if ($node.HasAttribute('beginIDRef') -and $node.GetAttribute('beginIDRef') -cne $first.GetAttribute('id')) {
            throw 'Field boundaries cross or disagree.'
        }
        if (!$open.Count) { $pairs.Add($first,$node) }
    }
    if ($open.Count) { throw 'Unclosed field in target section.' }
    return $found
}

# Follow the next element in the same run or the immediately following
# run. Never cross a paragraph, cell, object or an unrecognised XML node.
function Get-ScopedNextFieldElement {
    param([Xml.XmlElement]$Element)
    $next=$Element.NextSibling
    while ($next -and $next.NodeType -in @('Whitespace','SignificantWhitespace')) { $next=$next.NextSibling }
    if (!$next) {
        $run=$Element.ParentNode.NextSibling
        while ($run -and $run.NodeType -in @('Whitespace','SignificantWhitespace')) { $run=$run.NextSibling }
        if (!$run -or $run.LocalName -cne 'run' -or $run.NamespaceURI -cne $script:ScopedHp) {
            throw 'Missing consecutive field run.'
        }
        $next=$run.FirstChild
        while ($next -and $next.NodeType -in @('Whitespace','SignificantWhitespace')) { $next=$next.NextSibling }
    }
    if (!$next -or $next.NodeType -ne 'Element' -or $next.NamespaceURI -cne $script:ScopedHp) {
        throw 'Unsupported element in field range.'
    }
    return ,$next
}

function Assert-ScopedClickParameters {
    param([Xml.XmlElement]$Begin)
    $groups=$Begin.SelectNodes('*')
    if(!$groups.Count){return}
    $group=$groups[0]
    if($groups.Count -ne 1 -or $group.NamespaceURI -cne $script:ScopedHp -or $group.LocalName -cne 'parameters'){
        throw 'Unsupported click-here configuration.'
    }
    $params=$group.SelectNodes('*')
    if($group.HasAttribute('cnt') -and $group.GetAttribute('cnt') -cne [string]$params.Count){
        throw 'Click-here parameter count differs.'
    }
    $values=[Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    foreach($node in $params){
        $key=$node.GetAttribute('name')
        $kind=if($key -ceq 'Prop'){'integerParam'}else{'stringParam'}
        if($node.NamespaceURI -cne $script:ScopedHp -or $node.LocalName -cne $kind -or
            $key -cnotin @('Command','Direction','Prop','HelpState') -or $values.ContainsKey($key) -or $node.SelectNodes('*').Count){
            throw 'Bound or ambiguous click-here parameters.'
        }
        $values.Add($key,$node.InnerText)
    }
    if($values.ContainsKey('Prop') -and $values['Prop'] -cne '9'){throw 'Unsupported click-here property.'}
    if($values.ContainsKey('Command')){
        $data=Read-HwpPlainClickCommand $values['Command']
        if(!$values.ContainsKey('Direction') -or ![string]::Equals($data.Hint,$values['Direction'],[StringComparison]::Ordinal) -or
           ($values.ContainsKey('HelpState') -and ![string]::Equals($data.Help,$values['HelpState'],[StringComparison]::Ordinal))){
            throw 'Click-here command and parameter values disagree.'
        }
    }
}

function Get-ScopedClickTextTarget {
    param([Xml.XmlElement]$Begin,[Xml.XmlElement]$End,$Operation)
    $run=$Begin.ParentNode.ParentNode
    if ($run.LocalName -cne 'run' -or $run.ParentNode.LocalName -cne 'p' -or
        $End.ParentNode.LocalName -cne 'ctrl' -or $End.HasChildNodes -or
        $Begin.ParentNode.SelectNodes('*').Count -ne 1 -or $End.ParentNode.SelectNodes('*').Count -ne 1 -or
        $End.GetAttribute('beginIDRef') -cne $Begin.GetAttribute('id') -or
        $End.GetAttribute('fieldid') -cne $Begin.GetAttribute('fieldid')) { throw 'Invalid click-here field boundaries.' }
    $name=$Operation['name']
    if ($name -isnot [string] -or $name.Length -gt 4096 -or
        ![string]::Equals($name,$Begin.GetAttribute('name'),[StringComparison]::Ordinal) -or
        $Begin.GetAttribute('type') -cne 'CLICK_HERE' -or
        $Begin.GetAttribute('editable') -cnotin @('1','true') -or
        $Begin.GetAttribute('dirty') -cnotin @('0','1','false','true') -or
        $Begin.GetAttribute('id') -cnotmatch '^[0-9]+$' -or
        $Begin.GetAttribute('fieldid') -cnotmatch '^[0-9]+$' -or
        [string]::IsNullOrEmpty($Operation['text'])) { throw 'Expected an editable CLICK_HERE with matching name and nonempty value.' }
    foreach ($flag in @('protect','lock')) {
        if ($Begin.HasAttribute($flag) -and $Begin.GetAttribute($flag) -cnotin @('0','false')) { throw 'Protected click-here field.' }
    }
    Assert-ScopedClickParameters $Begin
    $text=Get-ScopedNextFieldElement $Begin.ParentNode
    if ($text.LocalName -cne 't' -or $text.SelectNodes('*|comment()|processing-instruction()').Count -gt 0 -or
        ![object]::ReferenceEquals((Get-ScopedNextFieldElement $text),$End.ParentNode)) {
        throw 'Click-here must enclose one plain text element.'
    }
    if (![string]::Equals($text.InnerText,$Operation['expectedText'],[StringComparison]::Ordinal)) {
        throw 'expectedText does not match the click-here value.'
    }
    return ,$text
}

function Assert-ScopedFormStrings {
    param($Operation, [string]$Location)
    foreach ($key in @('text','expectedText')) {
        if ($Operation[$key] -isnot [string] -or $Operation[$key].Length -gt 1MB -or $Operation[$key] -match '[\r\n\t]') {
            throw "$Location.$key must contain a single literal text part up to 1 MiB."
        }
        $null=[Xml.XmlConvert]::VerifyXmlChars($Operation[$key])
    }
}

function New-ScopedTextPartRun {
    param([Xml.XmlElement]$Run, $Operation, $Allocation)
    if ($Run.LocalName -cne 'run' -or $Run.NamespaceURI -cne $script:ScopedHp -or
        $Run.ParentNode.LocalName -cne 'p' -or $Run.ParentNode.NamespaceURI -cne $script:ScopedHp) {
        throw 'Form edits require an hp:run directly inside hp:p.'
    }
    $ns=New-ScopedNamespaces $Run.OwnerDocument
    if (-not $Allocation.ContainsKey('FormCharacters')) { $Allocation.FormCharacters=[long]0 }
    $Allocation.FormCharacters += $Run.OuterXml.Length + $Operation['text'].Length
    if ($Allocation.FormCharacters -gt 16MB) { throw 'Prepared form edits exceed 16 MiB.' }
    $copy=$Run.CloneNode($true)
    $wanted=Get-ScopedIndex $Operation['partIndex'] 'partIndex'
    $index=0
    $target=$null
    foreach ($t in @(Get-ScopedRunTextNodes $copy -Parts)) {
        foreach ($leaf in $t.ChildNodes) {
            if ($leaf.NodeType -eq 'Element' -and $leaf.NamespaceURI -ceq $script:ScopedHp -and
                $leaf.LocalName -cin @('tab','lineBreak','nbSpace','fwSpace','hypen') -and -not $leaf.HasChildNodes) { continue }
            if ($leaf.NodeType -notin @('Text','CDATA','Whitespace','SignificantWhitespace')) { throw 'Unsupported inline text marker.' }
            if ($index -eq $wanted) { $target=$leaf }
            $index++
        }
    }
    if ($null -eq $target -or -not [string]::Equals($target.Value,$Operation['expectedText'],[StringComparison]::Ordinal)) {
        throw 'Text part is absent or expectedText differs.'
    }
    $null=$target.ParentNode.ReplaceChild($copy.OwnerDocument.CreateTextNode($Operation['text']),$target)
    return ,$copy
}

function Remove-ScopedPreviewReferences {
    param($Package,$Changed)
    # Preview caches are invalid after edits. Remove only their declarations,
    # preserving package roots, RDF, foreign metadata and all real content.
    $namespaces=@{
        'META-INF/container.xml'=@('urn:oasis:names:tc:opendocument:xmlns:container','/x:container/x:rootfiles/x:rootfile','full-path','')
        'META-INF/manifest.xml'=@('urn:oasis:names:tc:opendocument:xmlns:manifest:1.0','/x:manifest/x:file-entry','full-path','urn:oasis:names:tc:opendocument:xmlns:manifest:1.0')
        'Contents/content.hpf'=@('http://www.idpf.org/2007/opf/','/x:package/x:manifest/x:item','href','')
    }
    foreach ($part in $namespaces.Keys) {
        if (-not $Package.Xml.ContainsKey($part)) { continue }
        $doc=$Package.Xml[$part]
        $spec=$namespaces[$part]
        $ns=[Xml.XmlNamespaceManager]::new($doc.NameTable)
        $ns.AddNamespace('x',$spec[0])
        foreach ($item in @($doc.SelectNodes($spec[1],$ns))) {
            if ($item.GetAttribute($spec[2],$spec[3]) -notmatch '^(?i:Preview)/') { continue }
            if ($part -ceq 'Contents/content.hpf') {
                $id=$item.GetAttribute('id')
                foreach ($ref in $doc.SelectNodes('//*[@idref or @fallback or @media-overlay]')) {
                    foreach ($attr in @('idref','fallback','media-overlay')) {
                        if ($ref.GetAttribute($attr) -ceq $id) { throw 'Preview resource is referenced as document content.' }
                    }
                }
            }
            $null=$item.ParentNode.RemoveChild($item)
            $null=$Changed.Add($part)
        }
    }
}

# Expose only data changes on unbound form controls. Radio buttons share
# state with other controls and cannot be toggled independently.
function Get-ScopedFormValueTarget {
    param([Xml.XmlElement]$Node,$Operation,$FieldIndex)
    $kind=$Node.LocalName
    $run=$Node.ParentNode
    if ($run.LocalName -cne 'run' -or $run.ParentNode.LocalName -cne 'p' -or
        $FieldIndex.Inside.Contains($run) -or $FieldIndex.Inside.Contains($run.ParentNode) -or
        $run.SelectSingleNode(".//*[local-name()='fieldBegin' or local-name()='fieldEnd']")) {
        throw 'Form control must be in a plain paragraph run, outside fields.'
    }
    if ($Operation['name'] -isnot [string] -or !$Node.HasAttribute('name') -or
        ![string]::Equals($Node.GetAttribute('name'),$Operation['name'],[StringComparison]::Ordinal)) {
        throw 'Form control name differs.'
    }
    foreach ($flag in 'enabled','editable') {
        if ($Node.GetAttribute($flag) -cnotin @('1','true')) { throw 'Only explicitly enabled and editable forms can be changed.' }
    }
    foreach ($flag in 'lock','protect','readOnly') {
        if ($Node.HasAttribute($flag) -and $Node.GetAttribute($flag) -cnotin @('0','false')) {
            throw 'Locked or read-only form control.'
        }
    }
    if ($Node.GetAttribute('command') -or $Node.GetAttribute('passwordChar') -or
        $Node.SelectSingleNode(".//*[local-name()='parameterset' or local-name()='metaTag' or local-name()='script' or local-name()='ctrl']")) {
        throw 'Bound, scripted and password controls are read-only.'
    }
    foreach ($child in $Node.SelectNodes('*')) {
        if ($child.NamespaceURI -cne $script:ScopedHp -or
            $child.LocalName -cnotin @('sz','pos','outMargin','formCharPr','shapeComment','text','listItem') -or $child.SelectSingleNode('*')) {
            throw 'Unexpected interactive form content.'
        }
    }
    $attr=''
    $target=$Node
    $value=$Operation['text']
    $ns=New-ScopedNamespaces $Node.OwnerDocument
    switch -CaseSensitive ($kind) {
        'edit' {
            $texts=$Node.SelectNodes('hp:text',$ns)
            if ($texts.Count -ne 1 -or $texts[0].Attributes.Count -or
                $texts[0].ChildNodes.Count -gt 1 -or
                ($texts[0].HasChildNodes -and $texts[0].FirstChild.NodeType -notin @('Text','Whitespace','SignificantWhitespace')) -or
                $Node.SelectSingleNode('hp:listItem',$ns)) { throw 'One literal form text node is required.' }
            $target=$texts[0]
            if ($Node.HasAttribute('maxLength')) {
                $limit=Get-ScopedXmlInteger $Node 'maxLength'
                if ($limit -lt 1 -or $value.Length -gt $limit) { throw 'Value exceeds form maxLength.' }
            }
            if ($Node.HasAttribute('numOnly') -and $Node.GetAttribute('numOnly') -cnotin @('0','false') -and
                ($Node.GetAttribute('numOnly') -cnotin @('1','true') -or $value -cnotmatch '\A[0-9]*\z')) {
                throw 'Numeric form requires digits.'
            }
        }
        'checkBtn' {
            $attr='value'
            if ($Node.GetAttribute('radioGroupName') -or $Node.SelectSingleNode('hp:listItem|hp:text',$ns) -or
                $Node.GetAttribute('value') -cnotin @('CHECKED','UNCHECKED') -or $value -cnotin @('CHECKED','UNCHECKED')) {
                throw 'Only independent, two-state checkbox values are supported.'
            }
        }
        {$_ -cin @('comboBox','listBox')} {
            $attr='selectedValue'
            $choices=$Node.SelectNodes('hp:listItem',$ns)
            $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            if ($choices.Count -gt 4096 -or $Node.SelectSingleNode('hp:text',$ns)) { throw 'Invalid form option list.' }
            foreach ($item in $choices) {
                if (!$item.HasAttribute('value') -or !$seen.Add($item.GetAttribute('value'))) { throw 'Missing or duplicate form option.' }
            }
            if (!$seen.Contains($value)) { throw 'Value is absent from form options.' }
        }
        default { throw 'Unsupported interactive form edit.' }
    }
    if ($attr -and !$target.HasAttribute($attr)) { throw 'Missing form value attribute.' }
    $original=if ($attr) { $target.GetAttribute($attr) } else { $target.InnerText }
    if (![string]::Equals($original,$Operation['expectedText'],[StringComparison]::Ordinal)) { throw 'Form expectedText differs.' }
    return @{Target=$target; Attribute=$attr}
}
