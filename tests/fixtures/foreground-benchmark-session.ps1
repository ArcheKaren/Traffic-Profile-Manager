param([string]$ProjectRoot, [string]$FixtureRoot, [switch]$CooperativeStop)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $ProjectRoot 'modules/TrafficProfileManager.Core/TrafficProfileManager.Core.psd1') -Force
. (Join-Path $ProjectRoot 'modules/TrafficProfileManager.Controller/Private/AppState.ps1')
. (Join-Path $ProjectRoot 'modules/TrafficProfileManager.Controller/Private/RuntimeProcess.ps1')
$script:AppRoot = $FixtureRoot
function Ensure-Initialized {}
function Test-TpmIsAdministrator { $true }
function Get-RunningPid { $null }
function Find-RuntimeExecutable { (Get-Process -Id $PID).Path }
function Find-RuntimeFile { 'fixture' }
function Build-WinwsArguments {
    @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $FixtureRoot 'runtime.ps1'), '-StopPath', (Join-Path $FixtureRoot 'stop.flag'))
}
function Show-TpmProfileSession {}
function Write-TpmStatus {}
function Write-TpmProfileLogTail {}
function Start-Process {
    [CmdletBinding()]
    param([string]$FilePath, [string]$ArgumentList, [string]$WorkingDirectory, [switch]$NoNewWindow, [switch]$PassThru, [string]$RedirectStandardOutput, [string]$RedirectStandardError)
    [void]$PSBoundParameters.Remove('NoNewWindow')
    $PSBoundParameters.WindowStyle = 'Hidden'
    Microsoft.PowerShell.Management\Start-Process @PSBoundParameters
}
try { Start-ZapretForeground 'fixture' }
catch {
    if (-not $CooperativeStop -or $_.Exception.Message -notmatch '^winws2 exited with code -?\d+\.$') { throw }
}
