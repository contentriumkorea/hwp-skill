$script:module=Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpDocumentModel.psm1') -Force -PassThru

Describe 'HWP paragraph unit interpretation' {
    It 'interprets legacy paragraph distances at the native half scale while preserving raw values' {
        $bytes=[byte[]]::new(54)
        [Array]::Copy([BitConverter]::GetBytes([int32]2000),0,$bytes,4,4)
        [Array]::Copy([BitConverter]::GetBytes([int32]-400),0,$bytes,12,4)
        [Array]::Copy([BitConverter]::GetBytes([int32]600),0,$bytes,16,4)
        [Array]::Copy([BitConverter]::GetBytes([uint32]1),0,$bytes,46,4)
        [Array]::Copy([BitConverter]::GetBytes([uint32]2800),0,$bytes,50,4)
        $shape=& $script:module {param($b) ConvertFrom-HwpPortableParaShapePayload -Bytes $b -RecordIndex 0} $bytes
        $shape.margins.left.raw | Should Be 2000
        $shape.margins.left.point | Should Be 10
        $shape.indent.raw | Should Be -400
        $shape.indent.point | Should Be -2
        $shape.margins.before.point | Should Be 3
        $shape.lineSpacing.value | Should Be 2800
        $shape.lineSpacing.measurement.point | Should Be 14
    }
    It 'keeps ordinary page measurements and percentage spacing unchanged' {
        $bytes=[byte[]]::new(54)
        [Array]::Copy([BitConverter]::GetBytes([uint32]160),0,$bytes,50,4)
        $result=& $script:module {param($b) [pscustomobject]@{shape=(ConvertFrom-HwpPortableParaShapePayload -Bytes $b -RecordIndex 0);page=(New-HwpMeasurement -Raw 2000)}} $bytes
        $result.page.point | Should Be 20
        $result.shape.lineSpacing.type | Should Be 'PERCENT'
        $result.shape.lineSpacing.value | Should Be 160
    }
}

Describe 'HWP half-unit conversion audit' {
    $script:unitModule=Import-Module (Join-Path $PSScriptRoot '../skills/hwp-skill/scripts/lib/HwpInputConvert.psm1') -Force -PassThru
    $script:units='<hh:paraPr xmlns:hh="http://www.hancom.co.kr/hwpml/2011/head" xmlns:hc="http://www.hancom.co.kr/hwpml/2011/core" xmlns:hp="http://www.hancom.co.kr/hwpml/2011/paragraph">'+
        '<hp:switch><hp:case hp:required-namespace="http://www.hancom.co.kr/hwpml/2016/HwpUnitChar">'+
        '<hh:margin><hc:left value="200" unit="HWPUNIT"/><hc:intent value="-200" unit="HWPUNIT"/></hh:margin><hh:lineSpacing value="500" type="FIXED" unit="HWPUNIT"/></hp:case>'+
        '<hp:default><hh:margin><hc:left value="401" unit="HWPUNIT"/><hc:intent value="-401" unit="HWPUNIT"/></hh:margin><hh:lineSpacing value="1001" type="FIXED" unit="HWPUNIT"/></hp:default></hp:switch></hh:paraPr>'
    It 'requires the original signed value and truncation toward zero in one switch' {
        { & $script:unitModule { param($x)
            Assert-HwpHalfUnit ([xml]$x) 'left' 401
            Assert-HwpHalfUnit ([xml]$x) 'intent' -401
            Assert-HwpHalfUnit ([xml]$x) 'lineSpacing' 1001 'FIXED'
        } $script:units } | Should Not Throw
    }
    It 'rejects unrelated, differently scaled and incorrectly rounded measurements' {
        foreach ($bad in @(
            $script:units.Replace('200','201')
            $script:units.Replace('401','402')
            $script:units.Replace('HWPUNIT','POINT')
            $script:units.Replace('HwpUnitChar','Unexpected')
            $script:units.Replace('<hp:default>','</hp:switch><hp:switch><hp:default>')
        )) {
            { & $script:unitModule { param($x) Assert-HwpHalfUnit ([xml]$x) 'left' 401 } $bad } | Should Throw
        }
        { & $script:unitModule { param($x) Assert-HwpHalfUnit ([xml]$x) 'lineSpacing' 1001 'PERCENT' } ($script:units.Replace('FIXED','PERCENT')) } | Should Throw
        { & $script:unitModule { param($x) Assert-HwpHalfUnit ([xml]$x) 'left' 400 } ($script:units.Replace('401','400')) } | Should Throw
    }
}
