param(
    [Parameter(Mandatory=$true)][string]$HelperPath,
    [Parameter(Mandatory=$true)][string]$AppRoot,
    [int]$TimeoutSeconds=1
)

$ErrorActionPreference='Stop'
. $HelperPath
$acquired=$false
try {
    Invoke-TpmBenchmarkSessionLock -AppRoot $AppRoot -TimeoutSeconds $TimeoutSeconds -Operation {
        $script:acquired=$true
    }
} catch {
    if ($_.Exception.Message -notmatch '(?i)timed?\s*out|timeout|lock|another comparison') { throw }
}
[pscustomobject]@{Acquired=$acquired}|ConvertTo-Json -Compress
