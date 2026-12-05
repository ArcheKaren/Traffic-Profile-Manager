Describe 'Benchmark profile readiness and stop ordering' {
    BeforeAll {
        $projectRoot=Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        Import-Module (Join-Path $projectRoot 'modules/TrafficProfileManager.Core/TrafficProfileManager.Core.psd1') -Force
        Import-Module (Join-Path $projectRoot 'modules/TrafficProfileManager.Console/TrafficProfileManager.Console.psd1') -Force
        $script:originalStartInfo=(Get-Command New-TpmProcessStartInfo).ScriptBlock
        . (Join-Path $projectRoot 'tools/benchmark-session.ps1')
        . (Join-Path $projectRoot 'tools/benchmark-runtime.ps1')

        function Get-FixtureStartupFailure {
            try {Start-Profile 'fixture'} catch {return $_.Exception}
            throw 'Expected the fixture startup to fail.'
        }

        function Stop-FixtureProcess($Process) {
            if($Process) {
                if(-not $Process.HasExited) {$Process.Kill();[void]$Process.WaitForExit(5000)}
                $Process.Dispose()
            }
        }
    }

    BeforeEach {
        $script:stateRoot=Join-Path $TestDrive ([Guid]::NewGuid().ToString('N')+" state user's path")
        New-Item -ItemType Directory -Path $script:stateRoot|Out-Null
        $script:appRoot=$projectRoot
        $script:resultRoot=Join-Path $script:stateRoot 'results'
        Set-TpmUiRoot $script:stateRoot
        $script:settings=[pscustomobject]@{startupTimeoutSeconds=6;mappingTimeoutSeconds=5;shutdownTimeoutSeconds=8;switchDelaySeconds=0}
        $script:StartupSeconds=0
        $script:controller=$null
        $script:benchmarkRuntime=$null
        $script:benchmarkIdentity=$null
        $script:benchmarkSessionId=''
        $script:benchmarkProfileId=''
        $script:benchmarkLaunchId=''
        $script:benchmarkShutdownFailed=$false
        $script:managedMappingsInstalled=$false
        $script:readyDelay=0
        $script:runtimeExitAfter=-1
        $script:runtimeExitCode=23
        $script:cleanupDelay=0
        $script:fixtureLifetime=30000
        $script:identityMode='valid'
        $script:foreignProcessId=0
        $script:foreignProcess=$null
        $script:previousCleanupPath=''
        $script:previousCleanupSeenAtStart=$false
        Mock New-TpmProcessStartInfo {
            param($FilePath,$ArgumentList,$WorkingDirectory,$CreateNoWindow,$RedirectStandardOutput,$RedirectStandardError)
            if($script:previousCleanupPath) {$script:previousCleanupSeenAtStart=Test-Path -LiteralPath $script:previousCleanupPath}
            $arguments=@('-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $projectRoot 'tests/fixtures/benchmark-controller.ps1'),
                '-StateRoot',$script:stateRoot,'-ReadyDelayMs',[string]$script:readyDelay,
                '-RuntimeExitAfterMs',[string]$script:runtimeExitAfter,'-RuntimeExitCode',[string]$script:runtimeExitCode,
                '-CleanupDelayMs',[string]$script:cleanupDelay,'-LifetimeMs',[string]$script:fixtureLifetime,
                '-IdentityMode',$script:identityMode,'-ForeignProcessId',[string]$script:foreignProcessId)
            & $script:originalStartInfo -FilePath powershell.exe -ArgumentList $arguments -WorkingDirectory $WorkingDirectory `
                -CreateNoWindow:$CreateNoWindow -RedirectStandardOutput:$RedirectStandardOutput -RedirectStandardError:$RedirectStandardError
        }
        Mock Select-String {throw 'Benchmark must not inspect the system hosts file.'}
    }

    AfterEach {
        try {
            if($script:controller -and -not $script:benchmarkShutdownFailed) {Stop-ActiveProfile}
        } finally {
            Stop-FixtureProcess $script:controller
            $script:controller=$null
            # If an assertion fails before normal cleanup, still collect every fixture child.
            foreach($record in @(Get-ChildItem -LiteralPath $script:stateRoot -Filter 'runtime-owner-*.json' -ErrorAction SilentlyContinue)) {
                $owner=Get-Content -Raw -LiteralPath $record.FullName|ConvertFrom-Json
                $process=Get-BenchmarkProcess ([int]$owner.pid) ([int64]$owner.startTimeUtcTicks) ([string]$owner.executable)
                Stop-FixtureProcess $process
            }
            Stop-FixtureProcess $script:foreignProcess
        }
    }

    It 'accepts a live owned runtime and ready flag without looking up any host mapping' {
        {Start-Profile 'fixture'}|Should -Not -Throw
        $script:benchmarkRuntime.Id|Should -Not -Be $script:controller.Id
        $script:benchmarkIdentity.benchmarkLaunch|Should -Be $script:benchmarkLaunchId
        Test-Path -LiteralPath (Join-Path $script:stateRoot ("mapping-ready-$($script:benchmarkRuntime.Id).flag"))|Should -BeTrue
        Should -Invoke Select-String -Times 0 -Exactly
    }

    It 'waits for delayed mapping readiness before returning' {
        $script:readyDelay=1100
        $watch=[Diagnostics.Stopwatch]::StartNew()
        {Start-Profile 'fixture'}|Should -Not -Throw
        $watch.Stop()
        $watch.ElapsedMilliseconds|Should -BeGreaterOrEqual 1000
        Test-Path -LiteralPath (Join-Path $script:stateRoot ("mapping-ready-$($script:benchmarkRuntime.Id).flag"))|Should -BeTrue
        Should -Invoke Select-String -Times 0 -Exactly
    }

    It 'detects runtime exit during mapping while its controller is still alive' {
        $script:readyDelay=-1
        $script:runtimeExitAfter=650
        $script:cleanupDelay=700
        $failure=Get-FixtureStartupFailure
        $failure.Data['FailureKind']|Should -Be 'startup'
        $failure.Message|Should -Match 'runtime exit code 23'
        $failure.Message|Should -Match 'fixture runtime exited while controller alive: code 23'
        Test-Path -LiteralPath (Join-Path $script:stateRoot ("controller-after-runtime-exit-$($script:benchmarkLaunchId).flag"))|Should -BeTrue
    }

    It 'detects runtime exit during warmup after mapping readiness' {
        $script:StartupSeconds=2
        $script:runtimeExitAfter=650
        $script:cleanupDelay=700
        $failure=Get-FixtureStartupFailure
        $failure.Data['FailureKind']|Should -Be 'startup'
        $failure.Message|Should -Match 'runtime exit code 23'
        $owner=Get-Content -Raw -LiteralPath (Join-Path $script:stateRoot ("runtime-owner-$($script:benchmarkLaunchId).json"))|ConvertFrom-Json
        Test-Path -LiteralPath (Join-Path $script:stateRoot ("mapping-ready-$($owner.pid).flag"))|Should -BeTrue
    }

    It 'rejects <IdentityMode> identity even when a PID file and ready flag exist' -TestCases @(
        @{IdentityMode='missing'},@{IdentityMode='stale-launch'},@{IdentityMode='stale-pid'}
    ) {
        param($IdentityMode)
        $script:identityMode=$IdentityMode
        $script:settings.startupTimeoutSeconds=2
        $failure=Get-FixtureStartupFailure
        $failure.Data['FailureKind']|Should -Be 'startup'
        $failure.Message|Should -Match 'did not become ready'
        $script:benchmarkRuntime|Should -BeNullOrEmpty
        Test-Path -LiteralPath (Join-Path $script:stateRoot ("controller-stop-request-$($script:benchmarkLaunchId).flag"))|Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:stateRoot 'winws2.windows.pid')|Should -BeTrue
        @(Get-ChildItem -LiteralPath $script:stateRoot -Filter 'mapping-ready-*.flag').Count|Should -Be 1
    }

    It 'times out when a live owned runtime never finishes mapping preparation' {
        $script:readyDelay=-1
        $script:settings.mappingTimeoutSeconds=1
        $failure=Get-FixtureStartupFailure
        $failure.Data['FailureKind']|Should -Be 'startup'
        $failure.Message|Should -Match 'did not finish preparing mappings'
        Test-Path -LiteralPath (Join-Path $script:stateRoot ("controller-cleanup-$($script:benchmarkLaunchId).flag"))|Should -BeTrue
    }

    It 'preserves controller logs, runtime stderr and the actual runtime exit code on startup failure' {
        $script:readyDelay=-1
        $script:runtimeExitAfter=650
        $script:runtimeExitCode=37
        $script:cleanupDelay=500
        $failure=Get-FixtureStartupFailure
        $failure.Message|Should -Match 'runtime exit code 37'
        $failure.Message|Should -Match 'fixture controller stdout marker'
        $failure.Message|Should -Match 'fixture controller stderr marker'
        $failure.Message|Should -Match 'fixture runtime stderr marker'
        $failure.Message|Should -Match ([regex]::Escape($script:controllerOutputPath))
        $failure.Message|Should -Match ([regex]::Escape($script:controllerErrorPath))
        Get-Content -Raw -LiteralPath $script:controllerOutputPath|Should -Match 'fixture controller stdout marker'
        Get-Content -Raw -LiteralPath $script:controllerErrorPath|Should -Match 'fixture controller stderr marker'
    }

    It 'waits for controller cleanup longer than three seconds before starting the next profile' {
        $script:cleanupDelay=4000
        Start-Profile 'fixture'
        $firstLaunch=$script:benchmarkLaunchId
        $script:previousCleanupPath=Join-Path $script:stateRoot ("controller-cleanup-$firstLaunch.flag")
        $script:cleanupDelay=0
        $watch=[Diagnostics.Stopwatch]::StartNew()
        Start-Profile 'fixture'
        $watch.Stop()
        $watch.ElapsedMilliseconds|Should -BeGreaterOrEqual 3900
        $script:previousCleanupSeenAtStart|Should -BeTrue
        Test-Path -LiteralPath $script:previousCleanupPath|Should -BeTrue
        $script:benchmarkLaunchId|Should -Not -Be $firstLaunch
        $script:controller.HasExited|Should -BeFalse
    }

    It 'does not stop a foreign PID published by a stale launch identity' {
        $foreignInfo=& $script:originalStartInfo -FilePath powershell.exe -ArgumentList @('-NoLogo','-NoProfile','-Command','Start-Sleep -Seconds 45') -CreateNoWindow
        $script:foreignProcess=[Diagnostics.Process]::Start($foreignInfo)
        [void]$script:foreignProcess.Handle
        $script:foreignProcessId=$script:foreignProcess.Id
        $script:identityMode='foreign'
        $script:settings.startupTimeoutSeconds=2
        $failure=Get-FixtureStartupFailure
        $failure.Data['FailureKind']|Should -Be 'startup'
        $failure.Message|Should -Match 'did not become ready'
        $script:foreignProcess.HasExited|Should -BeFalse
    }
}
