param(
    [Parameter(Mandatory=$true)][string]$AppRoot,
    [Parameter(Mandatory=$true)][string]$SessionId
)

$ErrorActionPreference='Stop'
$stateRoot=Join-Path $AppRoot 'state'
$shellPath=(Get-Process -Id $PID).Path
$info=New-Object Diagnostics.ProcessStartInfo
$info.FileName=$shellPath
$info.Arguments='-NoLogo -NoProfile -ExecutionPolicy Bypass -Command "Start-Sleep -Seconds 120"'
$info.UseShellExecute=$false
$info.CreateNoWindow=$true
$runtime=$null
try {
    $runtime=[Diagnostics.Process]::Start($info)
    [void]$runtime.Handle
    $identity=[ordered]@{
        pid=$runtime.Id
        startTimeUtcTicks=$runtime.StartTime.ToUniversalTime().Ticks
        executable=$shellPath
        benchmarkSession=$SessionId
        controllerPid=$PID
        controllerStartTimeUtcTicks=(Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
    }
    $json=$identity|ConvertTo-Json
    [IO.File]::WriteAllText((Join-Path $stateRoot 'runtime-owner.json'),$json)
    [IO.File]::WriteAllText((Join-Path $stateRoot 'controller-waiting.flag'),'waiting')
    $deadline=[DateTime]::UtcNow.AddSeconds(15)
    while(-not [IO.File]::Exists((Join-Path $stateRoot 'publish-identity.flag'))) {
        if([DateTime]::UtcNow -ge $deadline) {throw 'Fixture identity publication was never released.'}
        Start-Sleep -Milliseconds 50
    }
    Start-Sleep -Milliseconds 300
    $identityPath=Join-Path $stateRoot 'winws2.identity.json'
    [IO.File]::WriteAllText(($identityPath+'.tmp'),$json)
    [IO.File]::Move(($identityPath+'.tmp'),$identityPath)
    [IO.File]::WriteAllText((Join-Path $stateRoot 'winws2.windows.pid'),[string]$runtime.Id)
    if(-not $runtime.WaitForExit(10000)) {throw 'Fixture runtime was not stopped by the session watcher.'}
    [IO.File]::WriteAllText((Join-Path $stateRoot 'runtime-stopped.flag'),'stopped')
} finally {
    if($runtime) {
        if(-not $runtime.HasExited) {$runtime.Kill();[void]$runtime.WaitForExit(5000)}
        $runtime.Dispose()
    }
}
