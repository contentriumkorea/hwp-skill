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
