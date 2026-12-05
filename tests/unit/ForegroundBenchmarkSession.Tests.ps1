Describe 'Foreground comparison session ownership' {
    BeforeAll {
        $projectRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        Import-Module (Join-Path $projectRoot 'modules/TrafficProfileManager.Core/TrafficProfileManager.Core.psd1') -Force
    }
    It 'publishes launch ownership and stops without mapping work (cooperative stop: <CooperativeStop>)' -TestCases @(
        @{CooperativeStop=$false}, @{CooperativeStop=$true}
    ) {
        param([bool]$CooperativeStop)
        $root = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N') + " foreground user's path")
        New-Item -ItemType Directory -Path (Join-Path $root 'tools'), (Join-Path $root 'state') | Out-Null
        Copy-Item -LiteralPath (Join-Path $projectRoot 'tools/watch-foreground.ps1') -Destination (Join-Path $root 'tools/watch-foreground.ps1')
        @'
param([string]$Action)
Add-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'mapping-calls.txt') -Value $Action
'@ | Set-Content -LiteralPath (Join-Path $root 'tools/manage-network-mappings.ps1') -Encoding UTF8
        @'
param([string]$StopPath)
while (-not (Test-Path -LiteralPath $StopPath)) { Start-Sleep -Milliseconds 50 }
'@ | Set-Content -LiteralPath (Join-Path $root 'runtime.ps1') -Encoding UTF8
        $sessionId = [Guid]::NewGuid().ToString('N')
        $launchId = [Guid]::NewGuid().ToString('N')
        $arguments = @(
            '-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $projectRoot 'tests/fixtures/foreground-benchmark-session.ps1'), '-ProjectRoot', $projectRoot, '-FixtureRoot', $root
        )
        if ($CooperativeStop) { $arguments += '-CooperativeStop' }
        $info = New-TpmProcessStartInfo -FilePath (Get-Process -Id $PID).Path -CreateNoWindow -RedirectStandardOutput -RedirectStandardError -ArgumentList $arguments
        $info.EnvironmentVariables['TRAFFIC_PROFILE_BENCHMARK_LIST'] = Join-Path $root 'state/benchmark-list.txt'
        $info.EnvironmentVariables['TRAFFIC_PROFILE_BENCHMARK_SESSION'] = $sessionId
        $info.EnvironmentVariables['TRAFFIC_PROFILE_BENCHMARK_LAUNCH'] = $launchId
        $controller = [Diagnostics.Process]::Start($info)
        $runtime = $null
        $watcher = $null
        $unrelated = $null
        try {
            $unrelatedInfo = New-TpmProcessStartInfo -FilePath (Get-Process -Id $PID).Path -CreateNoWindow -ArgumentList @('-NoLogo', '-NoProfile', '-Command', 'Start-Sleep -Seconds 120')
            $unrelated = [Diagnostics.Process]::Start($unrelatedInfo)
            [void]$controller.Handle
            $output = $controller.StandardOutput.ReadToEndAsync()
            $errors = $controller.StandardError.ReadToEndAsync()
            $identityPath = Join-Path $root 'state/winws2.identity.json'
            $identity = $null
            $deadline = [DateTime]::UtcNow.AddSeconds(15)
            do {
                if (Test-Path -LiteralPath $identityPath) {
                    $identity = Get-Content -Raw -LiteralPath $identityPath | ConvertFrom-Json
                }
                if ($identity -and $identity.watcherPid -and (Test-Path -LiteralPath (Join-Path $root ("state/mapping-ready-$($identity.pid).flag")))) { break }
                if ($controller.HasExited) { throw $errors.GetAwaiter().GetResult() }
                Start-Sleep -Milliseconds 50
            } while ([DateTime]::UtcNow -lt $deadline)
            $identity.watcherPid | Should -BeGreaterThan 0
            $identity.controllerPid | Should -Be $controller.Id
            $identity.controllerStartTimeUtcTicks | Should -Be $controller.StartTime.ToUniversalTime().Ticks
            $identity.profileId | Should -Be 'fixture'
            $identity.benchmarkSession | Should -Be $sessionId
            $identity.benchmarkLaunch | Should -Be $launchId
            $identity.stdoutLog | Should -Match '\.stdout\.log$'
            $identity.stderrLog | Should -Match '\.stderr\.log$'
            $runtime = Get-Process -Id $identity.pid
            [void]$runtime.Handle
            $watcher = Get-Process -Id $identity.watcherPid
            [void]$watcher.Handle
            $watcher.StartTime.ToUniversalTime().Ticks | Should -Be $identity.watcherStartTimeUtcTicks
            $stopPath = Join-Path $root ("state/foreground-stop-$($controller.Id)-$launchId.flag")
            $foreignStopPath = Join-Path $root ("state/foreground-stop-$($controller.Id)-$([Guid]::NewGuid().ToString('N')).flag")
            [IO.File]::WriteAllText($foreignStopPath, 'unrelated launch')
            if ($CooperativeStop) {
                Remove-Item -LiteralPath $identityPath -Force
                [IO.File]::WriteAllText($stopPath, 'stop owned runtime without identity')
            } else { [IO.File]::WriteAllText((Join-Path $root 'stop.flag'), 'stop') }
            $controller.WaitForExit(15000) | Should -BeTrue
            $controller.ExitCode | Should -Be 0 -Because $errors.GetAwaiter().GetResult()
            $runtime.HasExited | Should -BeTrue
            $watcher.HasExited | Should -BeTrue
            $unrelated.HasExited | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $root 'mapping-calls.txt') | Should -BeFalse
            Test-Path -LiteralPath $identityPath | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $root 'state/winws2.windows.pid') | Should -BeFalse
            Test-Path -LiteralPath $stopPath | Should -BeFalse
            Test-Path -LiteralPath $foreignStopPath | Should -BeTrue
        } finally {
            [IO.File]::WriteAllText((Join-Path $root 'stop.flag'), 'stop')
            foreach ($process in @($runtime, $watcher, $controller, $unrelated)) {
                if ($process) {
                    if (-not $process.HasExited) { $process.Kill(); [void]$process.WaitForExit(5000) }
                    $process.Dispose()
                }
            }
        }
    }
}
