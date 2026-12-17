Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpSectionPresentationAudit.psm1') -Force

function New-FormControlHeader {
    param([string]$Tag,[string]$Command)
    $flags=if($Tag -ceq 'klc%'){@(1,0,0,0,9)}else{@(0,0,0,0,8)}
    return ,([byte[]]([Text.Encoding]::ASCII.GetBytes($Tag)+$flags+[BitConverter]::GetBytes([uint16]$Command.Length)+
        [Text.Encoding]::Unicode.GetBytes($Command)+@(121,0,0,0,0,0,0,0)))
}

function New-FormPromptSample {
    $header=[byte[]]::new(24)
    $header[0]=22
    $header[12]=1
    $text=[byte[]](@(3,0,107,108,99,37,0,0,0,0,0,0,0,0,3,0)+[Text.Encoding]::Unicode.GetBytes('이름 입력')+
        @(4,0,107,108,99,9,1,0,0,0,0,0,0,0,4,0,13,0))
    $records=@(
        @{tagId=0x42;level=0;payload=$header}
        @{tagId=0x43;level=1;payload=$text}
        @{tagId=0x44;level=1;payload=[byte[]]::new(8)}
        @{tagId=0x47;level=1;payload=(New-FormControlHeader 'klc%' '이름 입력;')}
        @{tagId=0x57;level=2;payload=[byte[]]@(27,2,1,0,0,0,0,64,1,0,0,0)}
    )
    $body='Direction:wstring:5:이름 입력 HelpState:wstring:0:  '
    $command='Clickhere:set:{0}:{1}' -f ($body.Length-1),$body
    $xml='<hp:p xmlns:hp="http://www.hancom.co.kr/hwpml/2011/paragraph"><hp:run charPrIDRef="0"><hp:ctrl>'+
        '<hp:fieldBegin id="121" type="CLICK_HERE" name="" editable="1" dirty="0" zorder="-1" fieldid="627272811" metaTag="">'+
        '<hp:parameters cnt="3" name=""><hp:integerParam name="Prop">9</hp:integerParam>'+
        '<hp:stringParam name="Command">'+$command+'</hp:stringParam><hp:stringParam name="Direction">이름 입력</hp:stringParam>'+
        '</hp:parameters></hp:fieldBegin></hp:ctrl><hp:t>이름 입력</hp:t><hp:ctrl>'+
        '<hp:fieldEnd beginIDRef="121" fieldid="627272811"/></hp:ctrl></hp:run></hp:p>'
    return @{records=$records;xml=$xml}
}

function Invoke-FormPromptCheck {
    param($Sample)
    & (Get-Module HwpSectionPresentationAudit) {
        param($original)
        $marks=0;$prompts=0
        $ids=[Collections.Generic.HashSet[string]]::new()
        $dynamic=Assert-HwpDynamicFields $original.records ([xml]$original.xml) $ids ([ref]$marks) ([ref]$prompts)
        return "$dynamic/$marks/$prompts/$($ids.Count)"
    } $Sample
}

Describe 'Independent HWP form verification' {
    It 'checks a legacy plain click prompt against the native markers, name, command and styling' {
        Invoke-FormPromptCheck (New-FormPromptSample) | Should Be '0/0/1/1'
        foreach($value in @('beginIDRef="121"','editable="1"','charPrIDRef="0"','<hp:t>이름','Direction:wstring:5','name=""')){
            $sample=New-FormPromptSample
            $sample.xml=$sample.xml.Replace($value,($value.Substring(0,$value.Length-1)+'X'+$value.Substring($value.Length-1)))
            {Invoke-FormPromptCheck $sample} | Should Throw
        }
    }

    It 'rejects invalid name metadata, wire positions, endpoint flags, style ranges and data bindings' {
        foreach($fault in 'name','length','end','style','binding'){
            $sample=New-FormPromptSample
            switch($fault){
                'name' {$sample.records[4].payload[10]=1}
                'length' {$sample.records[0].payload[0]=21}
                'end' {$sample.records[1].payload[32]=0}
                'style' {$sample.records[2].payload[0]=1}
                'binding' {$sample.records[3].payload=New-FormControlHeader 'klc%' '이름 XML:set:0:;'}
            }
            {Invoke-FormPromptCheck $sample} | Should Throw
        }
    }

    It 'preserves known user data and date codes without evaluating other commands' {
        foreach($pair in @(@('rsu%','$Department','USER_INFO'),@('tdd%',':1년 2월 3일;만든 날짜','DOC_DATE'),@('etd%',':1년 2월 3일','DATE'))){
            $bytes=New-FormControlHeader $pair[0] $pair[1]
            $field=& (Get-Module HwpSectionPresentationAudit) {param($b) Get-HwpDynamicFieldDefinition $b} $bytes
            $field.type | Should Be $pair[2]
            $field.params.Command | Should Be $pair[1]
            $bytes=New-FormControlHeader $pair[0] 'unknown'
            {& (Get-Module HwpSectionPresentationAudit) {param($b) Get-HwpDynamicFieldDefinition $b} $bytes} | Should Throw
        }
    }

    It 'does not silently discard metadata attached to a point bookmark' {
        $bytes=[Text.Encoding]::ASCII.GetBytes('mkob')
        $name=[byte[]]@(27,2,1,0,0,0,0,64,1,0,1,0,65,0)
        $mark=& (Get-Module HwpSectionPresentationAudit) {param($b,$n) Get-HwpInlineMarkDefinition $b $n} $bytes $name
        $mark.name | Should Be 'bookmark'
        $mark.attrs.name | Should Be 'A'
        {& (Get-Module HwpSectionPresentationAudit) {param($b,$n) Get-HwpInlineMarkDefinition $b $n} $bytes ($name+0)} | Should Throw
    }
}
