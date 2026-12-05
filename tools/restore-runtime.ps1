[CmdletBinding()]
param(
    [string]$ArchivePath = "",

    [string]$RootPath = ""
)

$ErrorActionPreference = "Stop"
$projectRoot = if ($RootPath) {
    [IO.Path]::GetFullPath($RootPath)
} else {
    Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
}
Import-Module (
    Join-Path $projectRoot `
        "modules\TrafficProfileManager.Operations\TrafficProfileManager.Operations.psd1"
) -ErrorAction Stop
Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) (
    "modules\TrafficProfileManager.Runtime\TrafficProfileManager.Runtime.psd1"
)) -ErrorAction Stop

$downloadedArchive = -not $ArchivePath
$archive = if ($downloadedArchive) {
    Join-Path ([IO.Path]::GetTempPath()) (
        "tpm-runtime-{0}.zip" -f [Guid]::NewGuid().ToString("N")
    )
} else {
    [IO.Path]::GetFullPath($ArchivePath)
}

try {
    Write-TpmOperationLog `
        -AppRoot $projectRoot `
        -Component "runtime-restore" `
        -Operation "restore" `
        -Status "started" `
        -Data @{ archive = $archive }
    $manifestPath = Join-Path $projectRoot "runtime\SOURCE.json"
    $manifest = Get-TpmRuntimeManifest $manifestPath
    $legacy = $null -ne $manifest.bootstrapRelease
    if ($downloadedArchive) {
        if ($legacy) { throw "Specify -ArchivePath for a legacy bootstrap manifest." }
        Invoke-WebRequest -Uri $manifest.source -OutFile $archive -UseBasicParsing -TimeoutSec 120
    }
    $archiveHash = if ($legacy) { $manifest.bootstrapRelease.sha256 } else { $manifest.archiveSha256 }
    $archiveLabel = if ($legacy) { "bootstrap archive" } else { "upstream archive" }

    Add-Type -AssemblyName System.IO.Compression
    $archiveStream = [IO.File]::OpenRead($archive)
    try {
        Assert-TpmRuntimeContent -Stream $archiveStream -Sha256 $archiveHash -Label $archiveLabel
        $archiveStream.Position = 0
        $zip = [IO.Compression.ZipArchive]::new($archiveStream, [IO.Compression.ZipArchiveMode]::Read, $true)
        try {
            $runtimeRoot = Join-Path $projectRoot "runtime"
            $files = foreach ($property in $manifest.runtimeFiles.PSObject.Properties) {
                $metadata = $property.Value
                $destination = Resolve-TpmRuntimePath $runtimeRoot $metadata.path
                $archivePathValue = if ($legacy) {
                    "TrafficProfileManager/runtime/" + $metadata.releasePath
                } else {
                    [string]$metadata.archivePath
                }
                [void](Resolve-TpmRuntimePath $runtimeRoot $archivePathValue)
                $entryName = $archivePathValue.Replace("\", "/")
                $entry = $zip.GetEntry($entryName)
                if (-not $entry -or $entry.Length -ne [int64]$metadata.length) {
                    throw "Runtime archive entry is missing or has the wrong size: $entryName"
                }
                $entryStream = $entry.Open()
                try {
                    Assert-TpmRuntimeContent -Stream $entryStream `
                        -Sha256 $metadata.sha256 -Length $metadata.length -Label $entryName
                } finally {
                    $entryStream.Dispose()
                }
                [pscustomobject]@{ Entry = $entry; Destination = $destination }
            }
            foreach ($file in $files) {
                $directory = Split-Path -Parent $file.Destination
                New-Item -ItemType Directory -Path $directory -Force | Out-Null
                $temporary = Join-Path $directory (".{0}.tmp" -f [Guid]::NewGuid().ToString("N"))
                try {
                    $entryStream = $file.Entry.Open()
                    try {
                        $outputStream = [IO.File]::Open(
                            $temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None
                        )
                        try { $entryStream.CopyTo($outputStream) } finally { $outputStream.Dispose() }
                    } finally {
                        $entryStream.Dispose()
                    }
                    Move-Item -LiteralPath $temporary -Destination $file.Destination -Force
                } finally {
                    if (Test-Path -LiteralPath $temporary -PathType Leaf) {
                        Remove-Item -LiteralPath $temporary -Force
                    }
                }
            }
        } finally {
            $zip.Dispose()
        }
    } finally {
        $archiveStream.Dispose()
    }

    Write-TpmOperationLog `
        -AppRoot $projectRoot `
        -Component "runtime-restore" `
        -Operation "restore" `
        -Status "succeeded" `
        -Data @{ archive = $archive }
    Write-Host "Verified runtime restored from $archive" -ForegroundColor Green
} catch {
    $restoreError = $_
    try {
        Write-TpmOperationLog `
            -AppRoot $projectRoot `
            -Component "runtime-restore" `
            -Operation "restore" `
            -Status "failed" `
            -Message $restoreError.Exception.Message `
            -Data @{ archive = $archive }
    } catch {
        Write-Warning "The runtime restore journal could not be updated: $($_.Exception.Message)"
    }
    throw $restoreError
} finally {
    if ($downloadedArchive -and (Test-Path -LiteralPath $archive -PathType Leaf)) {
        Remove-Item -LiteralPath $archive -Force
    }
}
