function Get-BenchmarkOption([string]$Name, [int]$Default) {
    if ($settings -and $settings.PSObject.Properties[$Name]) { return [int]$settings.$Name }
    return $Default
}

function Get-BenchmarkProcess([int]$ProcessId, [int64]$Ticks, [string]$Path = '') {
    $process=$null
    try {
        $process = Get-Process -Id $ProcessId -ErrorAction Stop
        [void]$process.Handle
        if ($process.StartTime.ToUniversalTime().Ticks -ne $Ticks -or
            ($Path -and [IO.Path]::GetFullPath($process.Path) -ine [IO.Path]::GetFullPath($Path))) { $process.Dispose();return $null }
        return $process
    } catch { if($process){$process.Dispose()};return $null }
}

function Get-BenchmarkRuntimeIdentity([string]$ProfileId) {
    $path = Join-Path $stateRoot 'winws2.identity.json'
    try {
        $identity = [IO.File]::ReadAllText($path) | ConvertFrom-Json
        if ([string]::IsNullOrWhiteSpace([string]$identity.executable)) { return $null }
        if ($identity.benchmarkSession -ne $script:benchmarkSessionId -or
            $identity.benchmarkLaunch -ne $script:benchmarkLaunchId -or
            $identity.profileId -ne $ProfileId -or
            [int]$identity.controllerPid -ne $script:controller.Id -or
            [int64]$identity.controllerStartTimeUtcTicks -ne $script:controller.StartTime.ToUniversalTime().Ticks) { return $null }
        $runtime = Get-BenchmarkProcess ([int]$identity.pid) ([int64]$identity.startTimeUtcTicks) ([string]$identity.executable)
        if (-not $runtime) { return $null }
        $script:benchmarkRuntime = $runtime
        $script:benchmarkIdentity = $identity
        return $identity
    } catch { return $null }
}

function Save-BenchmarkControllerLogs {
    foreach ($item in @(@($script:controllerOutput,$script:controllerOutputPath),@($script:controllerErrors,$script:controllerErrorPath))) {
        if ($item[0] -and $item[1]) {
            try { if($item[0].Wait(2000)){[IO.File]::WriteAllText($item[1],$item[0].GetAwaiter().GetResult(),[Text.UTF8Encoding]::new($false))} }
            catch { Write-Warning ('Startup log could not be saved: '+$_.Exception.Message) }
        }
    }
}

function Stop-ActiveProfile {
    if (-not $script:controller) { return }
    if ($script:benchmarkShutdownFailed) { throw 'The previous profile is still stopping. The comparison was cancelled.' }
    $controller = $script:controller
    $stopPath=$null
    try {
    if(-not $controller.HasExited -and $script:benchmarkLaunchId -match '^[a-f0-9]{32}$'){
        $stopPath=Join-Path $stateRoot ("foreground-stop-$($controller.Id)-$($script:benchmarkLaunchId).flag")
        [IO.File]::WriteAllText($stopPath,'stop',[Text.UTF8Encoding]::new($false))
    }
    if (-not $script:benchmarkRuntime -and $script:benchmarkProfileId) { [void](Get-BenchmarkRuntimeIdentity $script:benchmarkProfileId) }
    if ($script:benchmarkRuntime -and -not $script:benchmarkRuntime.HasExited) {
        $identity = $script:benchmarkIdentity
        $owned = Get-BenchmarkProcess ([int]$identity.pid) ([int64]$identity.startTimeUtcTicks) ([string]$identity.executable)
        if ($owned) {
            try {
                Stop-Process -InputObject $owned -Force -ErrorAction Stop
                if (-not $owned.WaitForExit(5000)) { $script:benchmarkShutdownFailed=$true; throw 'The previous runtime did not stop. The comparison was cancelled.' }
            } finally { $owned.Dispose() }
        }
    }
    if (-not $controller.WaitForExit((Get-BenchmarkOption shutdownTimeoutSeconds 45)*1000)) {
        $script:benchmarkShutdownFailed=$true
        throw 'The previous profile is still stopping. The comparison was cancelled.'
    }
    } catch { $script:benchmarkShutdownFailed=$true;throw }
    Save-BenchmarkControllerLogs
    if($stopPath -and (Test-Path -LiteralPath $stopPath)){Remove-Item -LiteralPath $stopPath -Force}
    $controller.Dispose()
    if ($script:benchmarkRuntime) { $script:benchmarkRuntime.Dispose() }
    $script:controller=$null; $script:benchmarkRuntime=$null; $script:benchmarkIdentity=$null
    $delay=Get-BenchmarkOption switchDelaySeconds 1
    if ($delay) { Start-Sleep -Seconds $delay }
}

function Assert-BenchmarkRuntimeAlive([string]$ProfileId) {
    if ($script:controller.HasExited) { throw "Profile $ProfileId stopped during startup (controller exit code $($script:controller.ExitCode))." }
    if ($script:benchmarkRuntime -and $script:benchmarkRuntime.HasExited) { throw "Profile $ProfileId stopped during startup (runtime exit code $($script:benchmarkRuntime.ExitCode))." }
}

function Update-BenchmarkMappings {
    if (-not $script:managedMappingsInstalled -or -not $script:benchmarkSessionId) { return }
    try { & (Join-Path $appRoot 'tools/manage-network-mappings.ps1') refresh *> ($script:controllerOutputPath+'.mappings.log') }
    catch { Write-TpmUi ('Secure mappings could not be refreshed: '+$_.Exception.Message) -Tone Warning }
}

function Start-Profile([string]$ProfileId) {
    Stop-ActiveProfile
    $script:benchmarkLaunchId=[Guid]::NewGuid().ToString('N')
    $script:benchmarkProfileId=$ProfileId
    $script:benchmarkRuntime=$null; $script:benchmarkIdentity=$null
    $logRoot=Join-Path $resultRoot 'benchmark-logs'
    New-Item -ItemType Directory -Path $logRoot -Force | Out-Null
    $stamp=(Get-Date -Format 'yyyyMMdd-HHmmss-fff')+'-'+$ProfileId+'-'+$script:benchmarkLaunchId.Substring(0,8)
    $script:controllerOutputPath=Join-Path $logRoot ($stamp+'.stdout.log')
    $script:controllerErrorPath=Join-Path $logRoot ($stamp+'.stderr.log')
    $script:controllerOutput=$null; $script:controllerErrors=$null
    $startInfo=New-TpmProcessStartInfo -FilePath powershell.exe -ArgumentList @('-NoLogo','-NoProfile','-OutputFormat','Text','-ExecutionPolicy','Bypass','-File',(Join-Path $appRoot 'zapretctl.ps1'),'foreground',$ProfileId) -WorkingDirectory $appRoot -CreateNoWindow -RedirectStandardOutput -RedirectStandardError
    $startInfo.EnvironmentVariables['TRAFFIC_PROFILE_BENCHMARK_SESSION']=$script:benchmarkSessionId
    $startInfo.EnvironmentVariables['TRAFFIC_PROFILE_BENCHMARK_LAUNCH']=$script:benchmarkLaunchId
    try {
        $launch = {
            if ($script:benchmarkSessionId) {
                $session=Get-TpmBenchmarkSession $appRoot
                if (-not $session -or $session.sessionId -ne $script:benchmarkSessionId) { throw 'The comparison session has changed.' }
            }
            $script:controller=[Diagnostics.Process]::Start($startInfo)
            $script:controllerOutput=$script:controller.StandardOutput.ReadToEndAsync()
            $script:controllerErrors=$script:controller.StandardError.ReadToEndAsync()
            if ($script:benchmarkSessionId) {
                $session | Add-Member NoteProperty profileControllerPid $script:controller.Id -Force
                $session | Add-Member NoteProperty profileControllerStartTimeUtcTicks $script:controller.StartTime.ToUniversalTime().Ticks -Force
                Set-TpmBenchmarkSession $appRoot $session
            }
        }
        if ($script:benchmarkSessionId) { Invoke-TpmBenchmarkSessionLock $appRoot $launch } else { & $launch }
        $deadline=[DateTime]::UtcNow.AddSeconds((Get-BenchmarkOption startupTimeoutSeconds 30))
        $identity=$null
        do {
            Assert-BenchmarkRuntimeAlive $ProfileId
            $identity=Get-BenchmarkRuntimeIdentity $ProfileId
            if ($identity) { break }
            Start-Sleep -Milliseconds 100
        } while ([DateTime]::UtcNow -lt $deadline)
        if (-not $identity) { throw "Profile $ProfileId did not become ready." }
        $readyPath=Join-Path $stateRoot ("mapping-ready-$($identity.pid).flag")
        $deadline=[DateTime]::UtcNow.AddSeconds((Get-BenchmarkOption mappingTimeoutSeconds 60))
        do {
            Assert-BenchmarkRuntimeAlive $ProfileId
            if (Test-Path -LiteralPath $readyPath -PathType Leaf) { break }
            Start-Sleep -Milliseconds 100
        } while ([DateTime]::UtcNow -lt $deadline)
        if (-not (Test-Path -LiteralPath $readyPath -PathType Leaf)) { throw "Profile $ProfileId did not finish preparing mappings." }
        $deadline=[DateTime]::UtcNow.AddSeconds($StartupSeconds)
        do {
            Assert-BenchmarkRuntimeAlive $ProfileId
            if ([DateTime]::UtcNow -ge $deadline) { break }
            Start-Sleep -Milliseconds 100
        } while ($true)
        Update-BenchmarkMappings
        Assert-BenchmarkRuntimeAlive $ProfileId
    } catch {
        $reason=Get-TpmText $_.Exception.Message
        $identity=$script:benchmarkIdentity
        try { Stop-ActiveProfile } catch { throw }
        Save-BenchmarkControllerLogs
        $tail=@()
        foreach ($path in @($script:controllerErrorPath,$script:controllerOutputPath)) {
            if (Test-Path -LiteralPath $path -PathType Leaf) { $tail+=@(Get-Content -LiteralPath $path -Tail 10 -ErrorAction SilentlyContinue) }
        }
        foreach ($match in [regex]::Matches(($tail -join ' '),'foreground-[A-Za-z0-9-]+\.(?:stderr|stdout)\.log')) {
            $path=Join-Path (Join-Path $appRoot 'logs') $match.Value
            if (Test-Path -LiteralPath $path -PathType Leaf) { $tail+=@(Get-Content -LiteralPath $path -Tail 8 -ErrorAction SilentlyContinue) }
        }
        if ($identity -and $identity.stderrLog -and (Test-Path -LiteralPath $identity.stderrLog)) { $tail+=@(Get-Content -LiteralPath $identity.stderrLog -Tail 10) }
        $message=$reason+[Environment]::NewLine+($tail -join [Environment]::NewLine)+[Environment]::NewLine+((Get-TpmText 'Startup logs')+': '+$script:controllerOutputPath+'; '+$script:controllerErrorPath)
        $failure=[InvalidOperationException]::new($message)
        $failure.Data['FailureKind']='startup'
        throw $failure
    }
}

function Start-BenchmarkSession {
    $script:benchmarkSessionId=[Guid]::NewGuid().ToString('N')
    $script:benchmarkShutdownFailed=$false
    $script:benchmarkWatcher=$null
    $session=Invoke-TpmBenchmarkSessionLock $appRoot {
        $previous=Get-TpmBenchmarkSession $appRoot
        if ($previous) {
            $owner=Get-BenchmarkProcess ([int]$previous.controllerPid) ([int64]$previous.controllerStartTimeUtcTicks)
            $child=Get-BenchmarkProcess ([int]$previous.profileControllerPid) ([int64]$previous.profileControllerStartTimeUtcTicks)
            $watcher=Get-BenchmarkProcess ([int]$previous.cleanupWatcherPid) ([int64]$previous.cleanupWatcherStartTimeUtcTicks)
            $oldRuntime=$null;$oldWatcher=$null
            $identityPath=Join-Path $stateRoot 'winws2.identity.json'
            if(Test-Path -LiteralPath $identityPath){
                $oldIdentity=[IO.File]::ReadAllText($identityPath)|ConvertFrom-Json
                if($oldIdentity.benchmarkSession -eq $previous.sessionId){
                    if([string]::IsNullOrWhiteSpace([string]$oldIdentity.executable)){throw 'The previous comparison identity is incomplete. Wait for its cleanup.'}
                    if($oldIdentity.executable){$oldRuntime=Get-BenchmarkProcess ([int]$oldIdentity.pid) ([int64]$oldIdentity.startTimeUtcTicks) ([string]$oldIdentity.executable)}
                    $oldWatcher=Get-BenchmarkProcess ([int]$oldIdentity.watcherPid) ([int64]$oldIdentity.watcherStartTimeUtcTicks)
                }
            }
            $busy=[bool]($child -or $watcher -or $oldRuntime -or $oldWatcher)
            $active=[bool]($owner -and -not $previous.closing)
            foreach($process in @($owner,$child,$watcher,$oldRuntime,$oldWatcher)){if($process){$process.Dispose()}}
            if ($active) { throw 'A profile comparison is already running.' }
            if ($busy) { throw 'The previous comparison is still cleaning up. Try again shortly.' }
        }
        $current=[pscustomobject]@{schemaVersion=1;sessionId=$script:benchmarkSessionId;controllerPid=$PID;controllerStartTimeUtcTicks=(Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks;profileControllerPid=0;profileControllerStartTimeUtcTicks=0;cleanupWatcherPid=0;cleanupWatcherStartTimeUtcTicks=0;closing=$false}
        Set-TpmBenchmarkSession $appRoot $current
        return $current
    }
    return [pscustomobject]@{session=$session;listPath=(Join-Path $stateRoot ('benchmark-domains-'+$script:benchmarkSessionId+'.txt'))}
}

function Stop-BenchmarkSession([bool]$ProfilesStopped) {
    if (-not $script:benchmarkSessionId) { return }
    if (-not $ProfilesStopped) {
        Invoke-TpmBenchmarkSessionLock $appRoot {
            $session=Get-TpmBenchmarkSession $appRoot
            if ($session -and $session.sessionId -eq $script:benchmarkSessionId) { $session.closing=$true;Set-TpmBenchmarkSession $appRoot $session }
        }
        return
    }
    try { Invoke-TpmBenchmarkSessionLock $appRoot {
        $session=Get-TpmBenchmarkSession $appRoot
        if (-not $session -or $session.sessionId -ne $script:benchmarkSessionId) { return }
        if ($script:managedMappingsInstalled) { & (Join-Path $appRoot 'tools/manage-network-mappings.ps1') cleanup *> $null }
        if ($benchmarkHostList -and (Test-Path -LiteralPath $benchmarkHostList)) { Remove-Item -LiteralPath $benchmarkHostList -Force }
        Set-TpmBenchmarkSession $appRoot $null
    } } catch {
        Invoke-TpmBenchmarkSessionLock $appRoot {
            $session=Get-TpmBenchmarkSession $appRoot
            if($session -and $session.sessionId -eq $script:benchmarkSessionId){$session.closing=$true;Set-TpmBenchmarkSession $appRoot $session}
        }
        throw
    }
    if ($script:benchmarkWatcher) {
        if (-not $script:benchmarkWatcher.HasExited) { $script:benchmarkWatcher.Kill() }
        if (-not $script:benchmarkWatcher.WaitForExit(5000)) { throw 'The comparison cleanup watcher did not stop.' }
        $script:benchmarkWatcher.Dispose();$script:benchmarkWatcher=$null
    }
}
