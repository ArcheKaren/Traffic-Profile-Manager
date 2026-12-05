param(
    [Parameter(Mandatory = $true)]
    [int]$ControllerPid,

    [Parameter(Mandatory = $true)]
    [int64]$ControllerStartTicks,

    [Parameter(Mandatory = $true)]
    [int]$WinwsPid,

    [Parameter(Mandatory = $true)]
    [int64]$WinwsStartTicks,

    [Parameter(Mandatory = $true)]
    [string]$WinwsPath,

    [string]$ReadyPath = "",

    [switch]$CleanupMappings
)

$ErrorActionPreference = "SilentlyContinue"
$appRoot = Split-Path -Parent $PSScriptRoot
$started = [DateTime]::UtcNow
$nextRefresh = [DateTime]::UtcNow

function Remove-ForegroundMappings {
    $lastError = $null
    for ($attempt = 0; $attempt -lt 5; $attempt++) {
        try {
            & (Join-Path $appRoot "tools\manage-network-mappings.ps1") cleanup
            return
        } catch {
            $lastError = $_
            Start-Sleep -Milliseconds 250
        }
    }
    if ($lastError) { Write-Error $lastError }
}

function Get-MatchingProcess(
    [int]$ProcessId,
    [int64]$StartTicks,
    [string]$ExpectedPath = ""
) {
    $process = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (-not $process) { return $null }
    try {
        [void]$process.Handle
        if ($process.StartTime.ToUniversalTime().Ticks -ne $StartTicks) {
            $process.Dispose()
            return $null
        }
        if (
            $ExpectedPath -and
            [IO.Path]::GetFullPath($process.Path) -ine
                [IO.Path]::GetFullPath($ExpectedPath)
        ) {
            $process.Dispose()
            return $null
        }
        return $process
    } catch {
        $process.Dispose()
        return $null
    }
}

function Test-MatchingProcess([int]$ProcessId, [int64]$StartTicks, [string]$ExpectedPath = '') {
    $process = Get-MatchingProcess $ProcessId $StartTicks $ExpectedPath
    if (-not $process) { return $false }
    $process.Dispose()
    return $true
}

while (
    (Test-MatchingProcess $ControllerPid $ControllerStartTicks) -and
    (Test-MatchingProcess $WinwsPid $WinwsStartTicks $WinwsPath)
) {
    $mappingReady = -not $ReadyPath -or
        (Test-Path -LiteralPath $ReadyPath -PathType Leaf)
    if (
        $CleanupMappings -and
        $mappingReady -and
        [DateTime]::UtcNow -ge $nextRefresh
    ) {
        & (Join-Path $appRoot "tools\manage-network-mappings.ps1") refresh *> $null
        $elapsed = ([DateTime]::UtcNow - $started).TotalSeconds
        $nextRefresh = [DateTime]::UtcNow.AddSeconds(
            $(if ($elapsed -lt 30) { 3 } else { 30 })
        )
    }
    Start-Sleep -Milliseconds 250
}

if (-not (Test-MatchingProcess $ControllerPid $ControllerStartTicks)) {
    $winwsProcess = Get-MatchingProcess $WinwsPid $WinwsStartTicks $WinwsPath
    if ($winwsProcess) {
        try {
            $winwsProcess.Kill()
            if (-not $winwsProcess.WaitForExit(5000)) { throw 'The foreground runtime has not stopped; cleanup was deferred.' }
        } catch {
            Write-Error $_ -ErrorAction Continue
            exit 1
        } finally { $winwsProcess.Dispose() }
    }
}

if ($CleanupMappings) {
    Remove-ForegroundMappings
}
$windowsPidPath = Join-Path $appRoot "state\winws2.windows.pid"
if (Test-Path -LiteralPath $windowsPidPath -PathType Leaf) {
    $storedPid = 0
    if (
        [int]::TryParse(
            (Get-Content -Raw -LiteralPath $windowsPidPath).Trim(),
            [ref]$storedPid
        ) -and
        $storedPid -eq $WinwsPid
    ) {
        Remove-Item `
            -LiteralPath $windowsPidPath `
            -Force `
            -ErrorAction SilentlyContinue
    }
}
$identityPath = Join-Path $appRoot "state\winws2.identity.json"
if (Test-Path -LiteralPath $identityPath -PathType Leaf) {
    try {
        $identity = Get-Content -Raw -LiteralPath $identityPath |
            ConvertFrom-Json
        if (
            [int]$identity.pid -eq $WinwsPid -and
            [int64]$identity.startTimeUtcTicks -eq $WinwsStartTicks
        ) {
            Remove-Item `
                -LiteralPath $identityPath `
                -Force `
                -ErrorAction SilentlyContinue
        }
    } catch {}
}
if ($ReadyPath -and (Test-Path -LiteralPath $ReadyPath)) {
    Remove-Item -LiteralPath $ReadyPath -Force -ErrorAction SilentlyContinue
}
