param(
    [Parameter(Mandatory=$true)][string]$StateRoot,
    [int]$ReadyDelayMs=0,
    [int]$RuntimeExitAfterMs=-1,
    [int]$RuntimeExitCode=23,
    [int]$CleanupDelayMs=0,
    [int]$LifetimeMs=30000,
    [ValidateSet('valid','missing','stale-launch','stale-pid','foreign')][string]$IdentityMode='valid',
    [int]$ForeignProcessId=0
)

$ErrorActionPreference='Stop'
$shellPath=(Get-Process -Id $PID).Path
$launch=$env:TRAFFIC_PROFILE_BENCHMARK_LAUNCH
$exitSignal=Join-Path $StateRoot ("runtime-exit-$launch.flag")
$cleanupPath=Join-Path $StateRoot ("controller-cleanup-$launch.flag")
$stopRequestPath=Join-Path $StateRoot ("foreground-stop-$PID-$launch.flag")
$runtimeErrorPath=Join-Path $StateRoot ("runtime-$launch.stderr.log")
$runtime=$null

try {
    # This child only waits for a local file. It never invokes the application runtime.
    $childScript=@'
$ErrorActionPreference='Stop'
$signal=[Environment]::GetEnvironmentVariable('TPM_FIXTURE_EXIT_SIGNAL')
$deadline=[DateTime]::UtcNow.AddSeconds(45)
while(-not [IO.File]::Exists($signal) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 20 }
exit ([int][Environment]::GetEnvironmentVariable('TPM_FIXTURE_EXIT_CODE'))
'@
    $info=New-Object Diagnostics.ProcessStartInfo
    $info.FileName=$shellPath
    $info.UseShellExecute=$false
    $info.CreateNoWindow=$true
    $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($childScript))
    $info.Arguments='-NoLogo -NoProfile -ExecutionPolicy Bypass -EncodedCommand '+$encoded
    $info.EnvironmentVariables['TPM_FIXTURE_EXIT_SIGNAL']=$exitSignal
    $info.EnvironmentVariables['TPM_FIXTURE_EXIT_CODE']=[string]$RuntimeExitCode
    $runtime=[Diagnostics.Process]::Start($info)
    [void]$runtime.Handle
    $identity=[ordered]@{
        pid=$runtime.Id
        startTimeUtcTicks=$runtime.StartTime.ToUniversalTime().Ticks
        executable=$runtime.Path
        controllerPid=$PID
        controllerStartTimeUtcTicks=(Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
        profileId='fixture'
        benchmarkSession=[string]$env:TRAFFIC_PROFILE_BENCHMARK_SESSION
        benchmarkLaunch=$launch
        stderrLog=$runtimeErrorPath
    }
    $ownerJson=$identity|ConvertTo-Json
    [IO.File]::WriteAllText((Join-Path $StateRoot ("runtime-owner-$launch.json")),$ownerJson)
    [IO.File]::WriteAllText($runtimeErrorPath,'fixture runtime stderr marker')
    [Console]::Out.WriteLine('fixture controller stdout marker')
    [Console]::Error.WriteLine('fixture controller stderr marker')

    switch($IdentityMode) {
        'stale-launch' {$identity.benchmarkLaunch='previous-launch'}
        'stale-pid' {$identity.pid=[int]::MaxValue}
        'foreign' {
            $foreign=Get-Process -Id $ForeignProcessId -ErrorAction Stop
            try {
                $identity.pid=$foreign.Id
                $identity.startTimeUtcTicks=$foreign.StartTime.ToUniversalTime().Ticks
                $identity.executable=$foreign.Path
                $identity.benchmarkLaunch='previous-launch'
            } finally {$foreign.Dispose()}
        }
    }
    if($IdentityMode -ne 'missing') {
        $identityPath=Join-Path $StateRoot 'winws2.identity.json'
        $temporary=$identityPath+'.tmp'
        [IO.File]::WriteAllText($temporary,($identity|ConvertTo-Json))
        Move-Item -LiteralPath $temporary -Destination $identityPath -Force
    }
    # A PID file and ready marker are deliberately insufficient without the identity.
    [IO.File]::WriteAllText((Join-Path $StateRoot 'winws2.windows.pid'),[string]$runtime.Id)
    $started=[DateTime]::UtcNow
    $ready=$false
    while(-not $runtime.HasExited) {
        if([IO.File]::Exists($stopRequestPath)) {
            [IO.File]::WriteAllText((Join-Path $StateRoot ("controller-stop-request-$launch.flag")),'received')
            if(-not $runtime.HasExited) {
                try {$runtime.Kill()} catch {if(-not $runtime.HasExited){throw}}
            }
            [void]$runtime.WaitForExit(5000)
            break
        }
        $elapsed=([DateTime]::UtcNow-$started).TotalMilliseconds
        if(-not $ready -and $ReadyDelayMs -ge 0 -and $elapsed -ge $ReadyDelayMs) {
            [IO.File]::WriteAllText((Join-Path $StateRoot ("mapping-ready-$($identity.pid).flag")),'ready')
            $ready=$true
        }
        if(($RuntimeExitAfterMs -ge 0 -and $elapsed -ge $RuntimeExitAfterMs) -or $elapsed -ge $LifetimeMs) {
            [IO.File]::WriteAllText($exitSignal,'exit')
        }
        Start-Sleep -Milliseconds 20
    }
    [void]$runtime.WaitForExit(5000)
    [Console]::Error.WriteLine('fixture runtime exited while controller alive: code '+$runtime.ExitCode)
    [IO.File]::WriteAllText((Join-Path $StateRoot ("controller-after-runtime-exit-$launch.flag")),[string]$runtime.ExitCode)
    if($CleanupDelayMs) {Start-Sleep -Milliseconds $CleanupDelayMs}
    [IO.File]::WriteAllText($cleanupPath,[string][DateTime]::UtcNow.Ticks)
    [Console]::Out.WriteLine('fixture controller cleanup complete')
} finally {
    if($runtime) {
        if(-not $runtime.HasExited) {
            try {$runtime.Kill()} catch {if(-not $runtime.HasExited){throw}}
        }
        [void]$runtime.WaitForExit(5000)
        $runtime.Dispose()
    }
}
