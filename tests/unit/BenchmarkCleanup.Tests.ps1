Describe 'Benchmark cleanup preserves recovery until owned work has stopped' {
    BeforeAll {
        $projectRoot=Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        Import-Module (Join-Path $projectRoot 'modules/TrafficProfileManager.Core/TrafficProfileManager.Core.psd1') -Force
        . (Join-Path $projectRoot 'tools/benchmark-session.ps1')
        . (Join-Path $projectRoot 'tools/benchmark-runtime.ps1')

        function Start-CleanupFixtureWorker([switch]$ExitImmediately) {
            $body=if($ExitImmediately){'[Console]::Out.Write("fixture output"); exit 0'}else{'Start-Sleep -Seconds 60'}
            $info=New-TpmProcessStartInfo -FilePath powershell.exe -CreateNoWindow -RedirectStandardOutput -RedirectStandardError `
                -ArgumentList @('-NoLogo','-NoProfile','-NonInteractive','-Command',$body)
            $worker=[Diagnostics.Process]::Start($info)
            [void]$worker.Handle
            $observer=[Diagnostics.Process]::GetProcessById($worker.Id)
            [void]$observer.Handle
            $script:cleanupWorkers.Add([pscustomobject]@{Worker=$worker;Observer=$observer})
            return $worker
        }
    }

    BeforeEach {
        $script:appRoot=Join-Path $TestDrive ([Guid]::NewGuid().ToString('N')+" cleanup user's path")
        $script:stateRoot=Join-Path $script:appRoot 'state'
        New-Item -ItemType Directory -Path $script:stateRoot,(Join-Path $script:appRoot 'tools'),(Join-Path $script:appRoot 'config')|Out-Null
        @'
param([string]$Action)
$root=Split-Path -Parent $PSScriptRoot
[IO.File]::AppendAllText((Join-Path $root 'mapping-calls.txt'),$Action+[Environment]::NewLine)
if($Action -eq 'cleanup' -and (Test-Path -LiteralPath (Join-Path $root 'fail-cleanup.flag'))){throw 'fixture cleanup failed'}
'@|Set-Content -LiteralPath (Join-Path $script:appRoot 'tools/manage-network-mappings.ps1') -Encoding UTF8
        $script:settingsPath=Join-Path $script:appRoot 'config/benchmark.json'
        [IO.File]::WriteAllText($script:settingsPath,'{"fixture":"settings must survive cleanup"}')
        $script:benchmarkSessionId=[Guid]::NewGuid().ToString('N')
        $script:benchmarkHostList=Join-Path $script:stateRoot ('benchmark-domains-'+$script:benchmarkSessionId+'.txt')
        [IO.File]::WriteAllText($script:benchmarkHostList,'fixture.example')
        Set-TpmBenchmarkSession $script:appRoot ([pscustomobject]@{schemaVersion=1;sessionId=$script:benchmarkSessionId;closing=$false})
        $script:managedMappingsInstalled=$true
        $script:settings=[pscustomobject]@{shutdownTimeoutSeconds=1;switchDelaySeconds=0}
        $script:benchmarkShutdownFailed=$false
        $script:benchmarkLaunchId='';$script:benchmarkProfileId=''
        $script:benchmarkRuntime=$null;$script:benchmarkIdentity=$null
        $script:benchmarkWatcher=$null;$script:controller=$null
        $script:controllerOutput=$null;$script:controllerErrors=$null
        $script:controllerOutputPath=$null;$script:controllerErrorPath=$null
        $script:cleanupWorkers=New-Object 'Collections.Generic.List[object]'
        Mock Write-Warning {}
    }

    AfterEach {
        foreach($item in $script:cleanupWorkers){
            try {
                if(-not $item.Observer.HasExited){$item.Observer.Kill();[void]$item.Observer.WaitForExit(5000)}
            } finally {
                $item.Observer.Dispose()
                $item.Worker.Dispose()
            }
        }
    }

    It 'keeps its watcher and recovery files when mapping cleanup fails' {
        [IO.File]::WriteAllText((Join-Path $script:appRoot 'fail-cleanup.flag'),'fail')
        $script:benchmarkWatcher=Start-CleanupFixtureWorker
        $observer=$script:cleanupWorkers[0].Observer

        {Stop-BenchmarkSession $true}|Should -Throw '*fixture cleanup failed*'

        $session=Get-TpmBenchmarkSession $script:appRoot
        $session.sessionId|Should -Be $script:benchmarkSessionId
        $session.closing|Should -BeTrue
        $observer.HasExited|Should -BeFalse
        $script:benchmarkWatcher|Should -Not -BeNullOrEmpty
        Test-Path -LiteralPath $script:benchmarkHostList|Should -BeTrue
        [IO.File]::ReadAllText($script:settingsPath)|Should -Be '{"fixture":"settings must survive cleanup"}'
        [IO.File]::ReadAllLines((Join-Path $script:appRoot 'mapping-calls.txt'))|Should -Be @('cleanup')
    }

    It 'removes its session and target list and confirms the watcher exited after cleanup succeeds' {
        $script:benchmarkWatcher=Start-CleanupFixtureWorker
        $observer=$script:cleanupWorkers[0].Observer

        {Stop-BenchmarkSession $true}|Should -Not -Throw

        Get-TpmBenchmarkSession $script:appRoot|Should -BeNullOrEmpty
        Test-Path -LiteralPath $script:benchmarkHostList|Should -BeFalse
        $observer.HasExited|Should -BeTrue
        $script:benchmarkWatcher|Should -BeNullOrEmpty
        [IO.File]::ReadAllText($script:settingsPath)|Should -Be '{"fixture":"settings must survive cleanup"}'
        [IO.File]::ReadAllLines((Join-Path $script:appRoot 'mapping-calls.txt'))|Should -Be @('cleanup')
    }

    It 'makes a shutdown timeout fatal and refuses to launch the next profile' {
        $script:controller=Start-CleanupFixtureWorker
        $script:benchmarkLaunchId=[Guid]::NewGuid().ToString('N')
        $observer=$script:cleanupWorkers[0].Observer
        Mock New-TpmProcessStartInfo {throw 'No further process may be launched after a shutdown timeout.'}

        {Stop-ActiveProfile}|Should -Throw '*previous profile is still stopping*'

        $script:benchmarkShutdownFailed|Should -BeTrue
        $observer.HasExited|Should -BeFalse
        $stopPath=Join-Path $script:stateRoot ("foreground-stop-$($script:controller.Id)-$($script:benchmarkLaunchId).flag")
        Test-Path -LiteralPath $stopPath|Should -BeTrue
        {Start-Profile 'next-fixture'}|Should -Throw '*previous profile is still stopping*'
        Should -Invoke New-TpmProcessStartInfo -Times 0 -Exactly
    }

    It 'disposes the exited controller even when saving its startup log fails' {
        $worker=Start-CleanupFixtureWorker -ExitImmediately
        $script:controller=$worker
        $script:controllerOutput=$worker.StandardOutput.ReadToEndAsync()
        $script:controllerErrors=$worker.StandardError.ReadToEndAsync()
        $script:controllerOutputPath=$script:stateRoot
        $script:controllerErrorPath=Join-Path $script:stateRoot 'controller.stderr.log'
        if(-not $worker.WaitForExit(10000)){throw 'The harmless controller fixture did not exit.'}

        {Stop-ActiveProfile}|Should -Not -Throw

        $script:controller|Should -BeNullOrEmpty
        $script:benchmarkRuntime|Should -BeNullOrEmpty
        $script:benchmarkIdentity|Should -BeNullOrEmpty
        $script:benchmarkShutdownFailed|Should -BeFalse
        {$worker.WaitForExit(0)}|Should -Throw
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter {$Message -like 'Startup log could not be saved:*'}
    }
}
