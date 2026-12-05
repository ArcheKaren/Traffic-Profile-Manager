param(
    [Parameter(Mandatory = $true)][int]$ControllerPid,
    [Parameter(Mandatory = $true)][int64]$ControllerStartTicks,
    [Parameter(Mandatory = $true)]
    [ValidateScript({ $parsed = [Guid]::Empty; [Guid]::TryParse($_, [ref]$parsed) })][string]$SessionId,
    [Parameter(Mandatory = $true)][string]$ListPath
)

$ErrorActionPreference = 'Stop'
$appRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'benchmark-session.ps1')

function Get-SessionProcess([int]$ProcessId, [int64]$StartTicks, [string]$Executable = '') {
    if ($ProcessId -le 0 -or $StartTicks -le 0) { return $null }
    $process = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (-not $process) { return $null }
    try {
        [void]$process.Handle
        if ($process.StartTime.ToUniversalTime().Ticks -ne $StartTicks -or
            ($Executable -and [IO.Path]::GetFullPath($process.Path) -ine [IO.Path]::GetFullPath($Executable))) {
            $process.Dispose()
            return $null
        }
        return $process
    } catch {
        $process.Dispose()
        return $null
    }
}

$parent = Get-SessionProcess $ControllerPid $ControllerStartTicks
if ($parent) {
    try {
        while (-not $parent.HasExited) {
            $currentSession = Get-TpmBenchmarkSession $appRoot
            if (-not $currentSession -or [string]$currentSession.sessionId -ne $SessionId -or $currentSession.closing) { break }
            Start-Sleep -Milliseconds 250
        }
    } finally { $parent.Dispose() }
}

Invoke-TpmBenchmarkSessionLock $appRoot {
    $session = Get-TpmBenchmarkSession $appRoot
    if (-not $session -or [string]$session.sessionId -ne $SessionId -or
        [int]$session.controllerPid -ne $ControllerPid -or
        [int64]$session.controllerStartTimeUtcTicks -ne $ControllerStartTicks) { return }

    $identityPath = Join-Path $appRoot 'state/winws2.identity.json'
    $ownedIdentity = $null
    $deadline = [DateTime]::UtcNow.AddSeconds(40)
    do {
        $identity = $null
        try { $identity = [IO.File]::ReadAllText($identityPath) | ConvertFrom-Json }
        catch [IO.FileNotFoundException] { }
        if ($identity -and [string]$identity.benchmarkSession -eq $SessionId) {
            if ([string]::IsNullOrWhiteSpace([string]$identity.executable)) { throw 'The comparison runtime identity has no executable path; cleanup was deferred.' }
            $ownedIdentity = $identity
            $runtime = Get-SessionProcess ([int]$identity.pid) ([int64]$identity.startTimeUtcTicks) ([string]$identity.executable)
            if ($runtime) {
                try {
                    $runtime.Kill()
                    if (-not $runtime.WaitForExit(5000)) { throw 'The comparison runtime has not stopped; cleanup was deferred.' }
                } finally { $runtime.Dispose() }
            }
        }
        $workers = @(
            Get-SessionProcess ([int]$session.profileControllerPid) ([int64]$session.profileControllerStartTimeUtcTicks)
            if ($ownedIdentity) {
                Get-SessionProcess ([int]$ownedIdentity.controllerPid) ([int64]$ownedIdentity.controllerStartTimeUtcTicks)
                Get-SessionProcess ([int]$ownedIdentity.watcherPid) ([int64]$ownedIdentity.watcherStartTimeUtcTicks)
            }
        ) | Where-Object { $null -ne $_ }
        $workersAlive = @($workers).Count -gt 0
        foreach ($worker in $workers) { $worker.Dispose() }
        if (-not $workersAlive) { break }
        if ([DateTime]::UtcNow -ge $deadline) { throw 'Comparison workers have not finished; cleanup was deferred.' }
        Start-Sleep -Milliseconds 100
    } while ($true)
    & (Join-Path $appRoot 'tools/manage-network-mappings.ps1') cleanup *> $null

    # Only this session's list can be removed, even if a caller supplied another path.
    $expectedList = Join-Path $appRoot ("state/benchmark-domains-$SessionId.txt")
    if ([IO.Path]::GetFullPath($ListPath) -ieq [IO.Path]::GetFullPath($expectedList) -and
        (Test-Path -LiteralPath $expectedList -PathType Leaf)) {
        Remove-Item -LiteralPath $expectedList -Force
    }
    Set-TpmBenchmarkSession $appRoot $null
}
