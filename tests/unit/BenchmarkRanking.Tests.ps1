Describe 'Repeated comparison and baseline ranking' {
    BeforeAll {
        $projectRoot=Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        . (Join-Path $projectRoot 'tools/benchmark-library.ps1')
        function New-Check([string]$Profile,[string]$Target,[int]$Round,[bool]$Success,[int]$Number=1,[string]$FailureKind='HTTP'){[pscustomobject]@{ProfileId=$Profile;ProfileNumber=$Number;Profile=$Profile;Target=$Target;Round=$Round;Success=$Success;Healthy=$Success;FailureKind=$FailureKind}}
    }
    It 'never recommends the no-profile baseline as a runnable strategy' {
        $rows=@((New-Check '__baseline__' a 1 $true),(New-Check real a 1 $true))
        $ranking=@(Get-TpmBenchmarkRanking $rows)
        $ranking.Count|Should -Be 1
        $ranking[0].ProfileId|Should -Be real
    }
    It 'scores the best round while using every completed round for stability' {
        $rows=@(
            (New-Check a one 1 $true),
            (New-Check a two 1 $false),
            (New-Check a one 2 $true),
            (New-Check a two 2 $true),
            (New-Check a one 3 $false),
            (New-Check a two 3 $false)
        )
        $result=@(Get-TpmBenchmarkRanking $rows)[0]
        $result.Score|Should -Be 100
        $result.Passed|Should -Be 2
        $result.Total|Should -Be 2
        $result.BestRound|Should -Be 2
        $result.Stable|Should -Be 0
        $result.RepeatedTargets|Should -Be 2
        (@(Get-TpmBenchmarkRanking @((New-Check b one 1 $true)))[0]).RepeatedTargets|Should -Be 0
    }
    It 'ranks reliable responses ahead of reachable server errors at equal reachability' {
        $a=New-Check a one 1 $true 1;$a.Healthy=$false
        $b=New-Check b one 1 $true 2
        (@(Get-TpmBenchmarkRanking @($a,$b))[0]).ProfileId|Should -Be b
    }
    It 'supports CSV string booleans without counting False as success' {
        $rows=@([pscustomobject]@{ProfileId='a';ProfileNumber='1';Profile='A';Target='one';Round='1';Success='False';Healthy='False'})
        (@(Get-TpmBenchmarkRanking $rows)[0]).Score|Should -Be 0
    }
    It 'scores a successful retry after an initial startup failure' {
        $rows=@(
            (New-Check a one 1 $false 1 startup),
            (New-Check a two 1 $false 1 startup),
            (New-Check a one 2 $true),
            (New-Check a two 2 $true)
        )
        $result=@(Get-TpmBenchmarkRanking $rows)[0]
        $result.Tested|Should -BeTrue
        $result.Score|Should -Be 100
        $result.Passed|Should -Be 2
        $result.Total|Should -Be 2
        $result.BestRound|Should -Be 2
        $result.StartupFailures|Should -Be 1
        $result.RepeatedTargets|Should -Be 0
        $result.Stable|Should -Be 0
    }
    It 'does not claim HTTP measurements when every launch failed' {
        $rows=@(
            (New-Check a one 1 $false 1 startup),
            (New-Check a two 1 $false 1 startup),
            (New-Check a one 2 $false 1 startup),
            (New-Check a two 2 $false 1 startup)
        )
        $result=@(Get-TpmBenchmarkRanking $rows)[0]
        $result.Tested|Should -BeFalse
        $result.Total|Should -Be 0
        $result.Passed|Should -Be 0
        $result.StartupFailures|Should -Be 2
        $result.RepeatedTargets|Should -Be 0
    }
    It 'canonicalizes <Label> as an unsuccessful HTTP 000 result' -ForEach @(
        @{Label='HTTP 000';Code='000'},
        @{Label='an empty status';Code=''},
        @{Label='a null status';Code=$null},
        @{Label='text mixed with a status';Code='HTTP 200'},
        @{Label='a short status';Code='20'},
        @{Label='a long status';Code='0200'},
        @{Label='multiple status lines';Code="200`n000"}
    ) {
        $status=Get-TpmBenchmarkCheckStatus 0 $Code
        $status.HttpCode|Should -Be '000'
        $status.Success|Should -BeOfType ([bool])
        $status.Healthy|Should -BeOfType ([bool])
        $status.Success|Should -BeFalse
        $status.Healthy|Should -BeFalse
    }
    It 'trims a valid HTTP status and requires a successful transfer' {
        $success=Get-TpmBenchmarkCheckStatus 0 " 200`r`n"
        $success.HttpCode|Should -Be '200'
        $success.Success|Should -BeTrue
        $success.Healthy|Should -BeTrue
        $timeout=Get-TpmBenchmarkCheckStatus 28 '200'
        $timeout.Success|Should -BeFalse
        $timeout.Healthy|Should -BeFalse
    }
    It 'rejects malformed text settings and excessive retries' {
        $path=Join-Path $TestDrive 'benchmark.json'
        [IO.File]::WriteAllText($path,'{"schemaVersion":1,"fullRounds":99}')
        {Get-TpmBenchmarkSettings $path full}|Should -Throw '*fullRounds*'
        [IO.File]::WriteAllText($path,'{"schemaVersion":1,"baseline":"false"}')
        {Get-TpmBenchmarkSettings $path quick}|Should -Throw '*boolean*'
    }
    It 'accepts configurable readiness and shutdown bounds with zero warmup and switch delay' {
        $path=Join-Path $TestDrive 'benchmark-timings.json'
        [IO.File]::WriteAllText($path,'{"schemaVersion":1,"startupSeconds":0,"startupTimeoutSeconds":180,"mappingTimeoutSeconds":1,"shutdownTimeoutSeconds":180,"switchDelaySeconds":0}')
        $settings=Get-TpmBenchmarkSettings $path quick
        $settings.startupSeconds|Should -Be 0
        $settings.startupTimeoutSeconds|Should -Be 180
        $settings.mappingTimeoutSeconds|Should -Be 1
        $settings.shutdownTimeoutSeconds|Should -Be 180
        $settings.switchDelaySeconds|Should -Be 0
    }
    It 'supplies timing defaults for an existing settings file without the new options' {
        $path=Join-Path $TestDrive 'benchmark-legacy.json'
        [IO.File]::WriteAllText($path,'{"schemaVersion":1,"quickRounds":1}')
        $settings=Get-TpmBenchmarkSettings $path quick
        $settings.startupTimeoutSeconds|Should -BeGreaterThan 0
        $settings.mappingTimeoutSeconds|Should -BeGreaterThan 0
        $settings.shutdownTimeoutSeconds|Should -BeGreaterThan 0
        $settings.switchDelaySeconds|Should -BeGreaterOrEqual 0
    }
    It 'rejects <Setting> timing value <Value>' -ForEach @(
        @{Setting='startupTimeoutSeconds';Value=0},
        @{Setting='startupTimeoutSeconds';Value=181},
        @{Setting='mappingTimeoutSeconds';Value=0},
        @{Setting='mappingTimeoutSeconds';Value=181},
        @{Setting='shutdownTimeoutSeconds';Value=0},
        @{Setting='shutdownTimeoutSeconds';Value=181},
        @{Setting='switchDelaySeconds';Value=-1},
        @{Setting='switchDelaySeconds';Value=31},
        @{Setting='mappingTimeoutSeconds';Value='60'}
    ) {
        $path=Join-Path $TestDrive 'benchmark-invalid-timing.json'
        $document=@{schemaVersion=1}
        $document[$Setting]=$Value
        [IO.File]::WriteAllText($path,($document|ConvertTo-Json))
        {Get-TpmBenchmarkSettings $path quick}|Should -Throw "*$Setting*"
    }
    It 'labels errors by observed stage without claiming a DPI cause' {
        Get-TpmBenchmarkFailureKind 6 '000'|Should -Be DNS
        Get-TpmBenchmarkFailureKind 60 '000'|Should -Be TLS
        Get-TpmBenchmarkFailureKind 28 '000'|Should -Be timeout
        Get-TpmBenchmarkFailureKind 0 '503'|Should -Be 'HTTP 5xx'
    }
}
