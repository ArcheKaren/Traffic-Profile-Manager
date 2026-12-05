# Session callers hold this lock while claiming, stopping or cleaning a comparison.
function Invoke-TpmBenchmarkSessionLock {
    param([string]$AppRoot, [scriptblock]$Operation, [int]$TimeoutSeconds = 45)
    $stateRoot = Join-Path $AppRoot 'state'
    [void][IO.Directory]::CreateDirectory($stateRoot)
    $lockPath = Join-Path $stateRoot 'benchmark.lock'
    $deadline = [DateTime]::UtcNow.AddSeconds([Math]::Max(0, $TimeoutSeconds))
    $stream = $null
    try {
        do {
            try {
                $stream = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
                break
            } catch [IO.IOException] {
                if ([DateTime]::UtcNow -ge $deadline) { throw 'Another comparison is still changing its session state.' }
                Start-Sleep -Milliseconds 50
            }
        } while ($true)
        & $Operation
    } finally {
        if ($stream) { $stream.Dispose() }
    }
}

function Get-TpmBenchmarkSession {
    param([string]$AppRoot)
    $path = Join-Path $AppRoot 'state/benchmark-session.json'
    if (-not [IO.File]::Exists($path)) { return $null }
    [IO.File]::ReadAllText($path) | ConvertFrom-Json -ErrorAction Stop
}

function Set-TpmBenchmarkSession {
    param([string]$AppRoot, [AllowNull()][object]$Session)
    $path = Join-Path $AppRoot 'state/benchmark-session.json'
    if ($null -eq $Session) {
        if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
        return
    }
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $path))
    $temporary = $path + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($temporary, ($Session | ConvertTo-Json -Depth 12), [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($path)) { [IO.File]::Replace($temporary, $path, [NullString]::Value) }
        else { [IO.File]::Move($temporary, $path) }
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}
