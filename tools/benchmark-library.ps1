function Get-TpmBenchmarkBestRound([object[]]$Rows) {
    $hasRounds = $Rows.Count -gt 0 -and 'Round' -in $Rows[0].PSObject.Properties.Name
    $roundGroups = if ($hasRounds) {
        @($Rows | Group-Object Round)
    } else {
        @([pscustomobject]@{Name='1';Group=$Rows})
    }
    $scores = @(
        foreach ($roundGroup in $roundGroups) {
            $measurements = @($roundGroup.Group | Where-Object { $_.FailureKind -ne 'startup' })
            $passed = @($measurements | Where-Object { $_.Success -eq $true -or $_.Success -eq 'True' }).Count
            $healthy = @($measurements | Where-Object { $_.Healthy -eq $true -or $_.Healthy -eq 'True' }).Count
            $roundNumber = 1
            if ($hasRounds -and -not [int]::TryParse([string]$roundGroup.Name, [ref]$roundNumber)) {
                continue
            }
            [pscustomobject]@{
                Round = $roundNumber
                Passed = $passed
                Total = $measurements.Count
                Healthy = $healthy
                Score = if ($measurements.Count) { [Math]::Round(100 * $passed / $measurements.Count, 1) } else { 0 }
                PassRate = if ($measurements.Count) { $passed / $measurements.Count } else { 0 }
                HealthyRate = if ($measurements.Count) { $healthy / $measurements.Count } else { 0 }
                Tested = ($measurements.Count -gt 0)
            }
        }
    )
    if (-not $scores.Count) {
        return [pscustomobject]@{Round=0;Passed=0;Total=0;Healthy=0;Score=0;Tested=$false}
    }
    return @(
        $scores |
            Sort-Object @{Expression='PassRate';Descending=$true},
                        @{Expression='HealthyRate';Descending=$true},
                        @{Expression='Round';Descending=$false}
    )[0]
}

function Get-TpmBenchmarkRanking([object[]]$Rows) {
    @(
        foreach ($group in @($Rows | Where-Object { $_.ProfileId -ne '__baseline__' } | Group-Object ProfileId)) {
            $items = @($group.Group)
            $startupFailures = @($items | Where-Object FailureKind -eq startup | Select-Object -ExpandProperty Round -Unique).Count
            $hasRounds = 'Round' -in $items[0].PSObject.Properties.Name
            $bestRound = Get-TpmBenchmarkBestRound $items
            $measured = @($items | Where-Object { $_.FailureKind -ne 'startup' })
            $stable = 0; $repeated = 0
            foreach ($target in @($measured | Group-Object Target)) {
                if ($target.Count -ge 2 -and $hasRounds -and 'Target' -in $items[0].PSObject.Properties.Name) {
                    $repeated++
                    if (-not @($target.Group | Where-Object { $_.Success -ne $true -and $_.Success -ne 'True' }).Count) { $stable++ }
                }
            }
            [pscustomobject]@{ProfileId=$group.Name;Number=$items[0].ProfileNumber;Profile=$items[0].Profile;Passed=$bestRound.Passed;Total=$bestRound.Total
                Score=$bestRound.Score;Healthy=$bestRound.Healthy;BestRound=$bestRound.Round;Stable=$stable;RepeatedTargets=$repeated
                Tested=$bestRound.Tested;StartupFailures=$startupFailures
                StablePercent=$(if($repeated){[Math]::Round(100*$stable/$repeated,1)}else{0})}
        }
    ) | Sort-Object @{Expression='Score';Descending=$true},@{Expression='StablePercent';Descending=$true},@{Expression={if($_.Total){$_.Healthy/$_.Total}else{0}};Descending=$true},@{Expression='Number';Descending=$false}
}

function Invoke-TpmYouTubePlaybackProbe {
    param(
        [Parameter(Mandatory = $true)][string]$AppRoot,
        [ValidateRange(5, 120)][int]$TimeoutSeconds = 35
    )

    $videoId = 'aqz-KE-bpKQ'
    $videoUrl = "https://www.youtube.com/watch?v=$videoId"
    $profileRoot = Join-Path (Join-Path $AppRoot 'state') (
        'youtube-probe-{0}' -f [Guid]::NewGuid().ToString('N')
    )
    $browserProcess = $null
    $listener = $null
    $detail = ''
    $success = $false
    $status = 'FAILED'
    $stdoutTask = $null
    $stderrTask = $null
    $cleanupFailure = ''
    $userDataDirectory = ''
    $browserPath = ''
    $resultStatus = ''
    $resultDetail = ''

    try {
        $browserCandidates = New-Object 'Collections.Generic.List[string]'
        $userChoicePath = 'HKCU:\Software\Microsoft\Windows\Shell\Associations\UrlAssociations\https\UserChoice'
        if (Test-Path -LiteralPath $userChoicePath) {
            $programId = (Get-ItemProperty -LiteralPath $userChoicePath -Name ProgId -ErrorAction Stop).ProgId
            $commandPath = "Registry::HKEY_CLASSES_ROOT\$programId\shell\open\command"
            if (Test-Path -LiteralPath $commandPath) {
                $command = (Get-Item -LiteralPath $commandPath -ErrorAction Stop).GetValue('')
                if ($command -match '^\s*"(?<path>[^"]+\.exe)"') {
                    $defaultBrowserPath = $Matches.path
                    if ([IO.Path]::GetFileName($defaultBrowserPath) -match '^(msedge|chrome)\.exe$') {
                        $browserCandidates.Add($defaultBrowserPath)
                    }
                }
            }
        }
        foreach ($candidate in @(
            (Join-Path $env:ProgramFiles 'Microsoft\Edge\Application\msedge.exe'),
            (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\msedge.exe'),
            (Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\Application\msedge.exe'),
            (Join-Path $env:ProgramFiles 'Google\Chrome\Application\chrome.exe'),
            (Join-Path ${env:ProgramFiles(x86)} 'Google\Chrome\Application\chrome.exe'),
            (Join-Path $env:LOCALAPPDATA 'Google\Chrome\Application\chrome.exe')
        )) {
            if ($candidate) { $browserCandidates.Add($candidate) }
        }
        foreach ($name in @('msedge.exe', 'chrome.exe')) {
            $command = Get-Command $name -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($command) { $browserCandidates.Add($command.Source) }
        }
        $browserPath = @(
            $browserCandidates |
                Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } |
                Select-Object -Unique |
                Select-Object -First 1
        )[0]
        if (-not $browserPath) {
            throw 'No installed headless Chromium browser was found (Edge or Chrome).'
        }

        $portProbe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        try {
            $portProbe.Start()
            $port = ([Net.IPEndPoint]$portProbe.LocalEndpoint).Port
        } finally {
            $portProbe.Stop()
        }
        $listener = [Net.HttpListener]::new()
        $listener.Prefixes.Add("http://127.0.0.1:$port/")
        $listener.Start()

        $page = @'
<!doctype html>
<html><head><meta charset="utf-8"><title>Playback probe</title></head>
<body><div id="player"></div><script>
var player;
var done = false;
function finish(status, detail) {
  if (done) return;
  done = true;
  document.body.setAttribute("data-tpm-video-status", status);
  document.body.setAttribute("data-tpm-video-detail", detail);
  fetch("/result?status=" + encodeURIComponent(status) + "&detail=" + encodeURIComponent(detail));
}
function onYouTubeIframeAPIReady() {
  player = new YT.Player("player", {
    width: 200,
    height: 200,
    videoId: "aqz-KE-bpKQ",
    playerVars: {autoplay: 1, controls: 0, disablekb: 1, playsinline: 1, rel: 0, origin: location.origin},
    events: {
      onReady: function(event) {
        event.target.mute();
        event.target.playVideo();
      },
      onStateChange: function(event) {
        if (event.data === YT.PlayerState.PLAYING) {
          var startedAt = player.getCurrentTime();
          var checkProgress = setInterval(function() {
            if (player.getCurrentTime() - startedAt >= 2) {
              clearInterval(checkProgress);
              finish("playing", "video advanced for at least 2 seconds");
            }
          }, 250);
        } else if (event.data === YT.PlayerState.ENDED && !done) {
          finish("failed", "video ended before playback could be confirmed");
        }
      },
      onError: function(event) {
        finish("failed", "YouTube player error " + event.data);
      }
    }
  });
}
setTimeout(function() {
  finish("failed", "timed out waiting for video playback");
}, 26000);
var tag = document.createElement("script");
tag.src = "https://www.youtube.com/iframe_api";
document.head.appendChild(tag);
</script><script src="/wait.js"></script></body></html>
'@
        $requestTask = $listener.GetContextAsync()
        $pageUrl = "http://127.0.0.1:$port/"
        $userDataDirectory = Join-Path $profileRoot 'browser-profile'
        New-Item -ItemType Directory -Path $userDataDirectory -Force | Out-Null
        $arguments = @(
            '--headless=new',
            '--disable-gpu',
            '--mute-audio',
            '--autoplay-policy=no-user-gesture-required',
            '--no-first-run',
            '--no-default-browser-check',
            '--disable-extensions',
            '--disable-background-mode',
            '--disable-crash-reporter',
            '--disable-cache',
            '--disk-cache-size=0',
            "--user-data-dir=$userDataDirectory",
            '--dump-dom',
            '--timeout=30000',
            $pageUrl
        )
        $startInfo = New-TpmProcessStartInfo -FilePath $browserPath `
            -ArgumentList $arguments -CreateNoWindow -RedirectStandardOutput -RedirectStandardError
        $browserProcess = [Diagnostics.Process]::Start($startInfo)
        $stdoutTask = $browserProcess.StandardOutput.ReadToEndAsync()
        $stderrTask = $browserProcess.StandardError.ReadToEndAsync()

        if (-not $requestTask.Wait(10000)) {
            throw 'Headless browser did not request the local playback probe page.'
        }
        $context = $requestTask.GetAwaiter().GetResult()
        try {
            $bytes = [Text.Encoding]::UTF8.GetBytes($page)
            $context.Response.ContentType = 'text/html; charset=utf-8'
            $context.Response.ContentLength64 = $bytes.Length
            $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
        } finally {
            $context.Response.Close()
        }

        $waitContext = $null
        $waitDeadline = [DateTime]::UtcNow.AddSeconds(10)
        while (-not $waitContext -and [DateTime]::UtcNow -lt $waitDeadline) {
            $nextRequest = $listener.GetContextAsync()
            $remaining = [Math]::Max(1, [int]($waitDeadline - [DateTime]::UtcNow).TotalMilliseconds)
            if (-not $nextRequest.Wait($remaining)) { break }
            $candidate = $nextRequest.GetAwaiter().GetResult()
            if ($candidate.Request.Url.AbsolutePath -eq '/wait.js') {
                $waitContext = $candidate
            } else {
                $candidate.Response.StatusCode = 204
                $candidate.Response.Close()
            }
        }
        if (-not $waitContext) {
            throw 'Headless browser did not wait for the playback probe result.'
        }

        $resultTask = $listener.GetContextAsync()
        if (-not $resultTask.Wait($TimeoutSeconds * 1000)) {
            throw "Timed out waiting for the browser playback result after $TimeoutSeconds seconds."
        }
        $resultContext = $resultTask.GetAwaiter().GetResult()
        try {
            if ($resultContext.Request.Url.AbsolutePath -ne '/result') {
                throw 'Headless browser returned an unexpected local playback probe request.'
            }
            $resultStatus = [string]$resultContext.Request.QueryString['status']
            $resultDetail = [string]$resultContext.Request.QueryString['detail']
            $resultContext.Response.StatusCode = 204
        } finally {
            $resultContext.Response.Close()
        }
        try {
            $waitBytes = [Text.Encoding]::UTF8.GetBytes('void 0;')
            $waitContext.Response.ContentType = 'application/javascript; charset=utf-8'
            $waitContext.Response.ContentLength64 = $waitBytes.Length
            $waitContext.Response.OutputStream.Write($waitBytes, 0, $waitBytes.Length)
        } finally {
            $waitContext.Response.Close()
        }
        [void]$listener.Stop()

        if (-not $browserProcess.WaitForExit(($TimeoutSeconds + 8) * 1000)) {
            throw "Headless browser exceeded the $TimeoutSeconds-second playback timeout."
        }
        $dom = $stdoutTask.GetAwaiter().GetResult()
        $browserError = $stderrTask.GetAwaiter().GetResult().Trim()
        if ($resultStatus -eq 'playing' -or $dom -match 'data-tpm-video-status="playing"') {
            $success = $true
            $status = 'PLAYING'
            $detail = 'Video playback advanced for at least 2 seconds.'
        } elseif ($resultStatus -eq 'failed') {
            $detail = $resultDetail
        } elseif ($dom -match 'data-tpm-video-detail="([^"]*)"') {
            $detail = [Net.WebUtility]::HtmlDecode($Matches[1])
        } elseif ($browserError) {
            $detail = $browserError.Substring(0, [Math]::Min(500, $browserError.Length))
        } else {
            $detail = "Headless browser exited with code $($browserProcess.ExitCode) without a playback result."
        }
    } catch {
        $detail = $_.Exception.Message
    } finally {
        if ($browserProcess) {
            if (-not $browserProcess.HasExited) {
                Stop-Process -Id $browserProcess.Id -Force -ErrorAction SilentlyContinue
                [void]$browserProcess.WaitForExit(5000)
            }
            $browserProcess.Dispose()
        }
        if ($listener) {
            if ($listener.IsListening) { $listener.Stop() }
            $listener.Close()
        }
        $resolvedProfileRoot = [IO.Path]::GetFullPath($profileRoot)
        $resolvedStateRoot = [IO.Path]::GetFullPath((Join-Path $AppRoot 'state')).TrimEnd('\') + '\'
        if (
            $resolvedProfileRoot.StartsWith($resolvedStateRoot, [StringComparison]::OrdinalIgnoreCase) -and
            (Split-Path -Leaf $resolvedProfileRoot) -match '^youtube-probe-[a-f0-9]{32}$' -and
            (Test-Path -LiteralPath $resolvedProfileRoot)
        ) {
            if ($userDataDirectory -and $browserPath) {
                $resolvedUserDataDirectory = [IO.Path]::GetFullPath($userDataDirectory)
                $resolvedBrowserPath = [IO.Path]::GetFullPath($browserPath)
                $matchesProbeProfile = {
                    param($candidate)
                    $candidate.ExecutablePath -and $candidate.CommandLine -and
                    [IO.Path]::GetFullPath([string]$candidate.ExecutablePath) -ieq $resolvedBrowserPath -and
                    $candidate.CommandLine.IndexOf(
                        $resolvedUserDataDirectory,
                        [StringComparison]::OrdinalIgnoreCase
                    ) -ge 0
                }
                $getProfileProcesses = {
                    @(
                        Get-CimInstance Win32_Process `
                            -Filter "Name='chrome.exe' OR Name='msedge.exe'" `
                            -ErrorAction Stop |
                            Where-Object { & $matchesProbeProfile $_ }
                    )
                }
                try {
                    $profileProcesses = @(& $getProfileProcesses)
                    foreach ($profileProcess in $profileProcesses) {
                        $processId = [int]$profileProcess.ProcessId
                        $currentProcess = @(
                            Get-CimInstance Win32_Process `
                                -Filter "ProcessId = $processId" `
                                -ErrorAction Stop |
                                Where-Object { & $matchesProbeProfile $_ }
                        )
                        if (-not $currentProcess.Count) { continue }
                        try {
                            Stop-Process -Id $processId -Force -ErrorAction Stop
                        } catch {
                            $stillOwned = @(
                                Get-CimInstance Win32_Process `
                                    -Filter "ProcessId = $processId" `
                                    -ErrorAction Stop |
                                    Where-Object { & $matchesProbeProfile $_ }
                            )
                            if ($stillOwned.Count) { throw }
                        }
                    }
                    $processDeadline = [DateTime]::UtcNow.AddSeconds(5)
                    do {
                        $profileProcesses = @(& $getProfileProcesses)
                        if (-not $profileProcesses.Count) { break }
                        Start-Sleep -Milliseconds 100
                    } while ([DateTime]::UtcNow -lt $processDeadline)
                    if ($profileProcesses.Count) {
                        $cleanupFailure = 'Browser processes still use the temporary profile after termination.'
                    }
                } catch {
                    $cleanupFailure = 'Could not stop the isolated browser processes: ' + $_.Exception.Message
                }
            }
            $profileRemovalFailure = ''
            for ($attempt = 0; $attempt -lt 8; $attempt++) {
                try {
                    Remove-Item -LiteralPath $resolvedProfileRoot -Recurse -Force -ErrorAction Stop
                    break
                } catch [IO.IOException] {
                    $profileRemovalFailure = $_.Exception.Message
                    if ($attempt -lt 7) { Start-Sleep -Milliseconds 250 }
                }
            }
            if ($profileRemovalFailure) {
                if ($cleanupFailure) {
                    $cleanupFailure += ' ' + $profileRemovalFailure
                } else {
                    $cleanupFailure = $profileRemovalFailure
                }
            }
        }
    }
    if ($cleanupFailure) {
        $detail = ($detail + ' Temporary browser profile cleanup failed after retries: ' + $cleanupFailure).Trim()
    }

    [pscustomobject]@{
        Target = 'YouTubeVideoPlayback'
        Url = $videoUrl
        Success = $success
        Healthy = $success
        HttpCode = $status
        ExitCode = [int](-not $success)
        Detail = $detail
    }
}

function Get-TpmBenchmarkCheckStatus([int]$ExitCode,[string]$HttpCode) {
    $code=$HttpCode.Trim()
    if($code -notmatch '^\d{3}$'){$code='000'}
    [pscustomobject]@{HttpCode=$code;Success=($ExitCode -eq 0 -and $code -match '^[2345]\d\d$');Healthy=($ExitCode -eq 0 -and $code -match '^[234]\d\d$')}
}

function Get-TpmBenchmarkFailureKind([int]$ExitCode, [string]$HttpCode) {
    if ($ExitCode -eq 6) { return 'DNS' }
    if ($ExitCode -in @(35,51,58,60,77,83,90,91)) { return 'TLS' }
    if ($ExitCode -eq 28) { return 'timeout' }
    if ($ExitCode -eq 7) { return 'TCP' }
    if ($ExitCode -eq 0 -and $HttpCode -match '^5') { return 'HTTP 5xx' }
    if ($ExitCode -eq 0 -and $HttpCode -match '^[234]') { return 'HTTP' }
    return 'connection'
}

function Get-TpmBenchmarkSettings([string]$Path, [string]$Mode) {
    $defaults = [pscustomobject]@{schemaVersion=1;timeoutSeconds=8;startupSeconds=3;startupTimeoutSeconds=30;mappingTimeoutSeconds=60;shutdownTimeoutSeconds=45;switchDelaySeconds=1;quickRounds=1;fullRounds=3;finalistCount=3;finalistExtraRounds=2;baseline=$true}
    if (Test-Path -LiteralPath $Path) {
        $value = [IO.File]::ReadAllText($Path) | ConvertFrom-Json
        if ($value -isnot [pscustomobject] -or $value.schemaVersion -ne 1) { throw 'Invalid benchmark settings schemaVersion.' }
        foreach ($field in $value.PSObject.Properties) {
            if ($field.Name -notin $defaults.PSObject.Properties.Name) { throw "Unknown benchmark setting: $($field.Name)" }
            $defaults.($field.Name) = $field.Value
        }
    }
    foreach ($name in @('timeoutSeconds','startupSeconds','startupTimeoutSeconds','mappingTimeoutSeconds','shutdownTimeoutSeconds','switchDelaySeconds','quickRounds','fullRounds','finalistCount','finalistExtraRounds')) {
        $number = $defaults.$name
        $minimum = if ($name -in @('startupSeconds','switchDelaySeconds','finalistExtraRounds')) {0} else {1}
        $maximum = if ($name -eq 'timeoutSeconds') {120} elseif ($name -in @('startupTimeoutSeconds','mappingTimeoutSeconds','shutdownTimeoutSeconds')) {180} elseif ($name -in @('startupSeconds','switchDelaySeconds')) {30} elseif ($name -eq 'finalistCount') {20} else {10}
        if ($number -isnot [int] -and $number -isnot [long]) { throw "benchmark.$name must be an integer." }
        if ($number -lt $minimum -or $number -gt $maximum) { throw "benchmark.$name must be between $minimum and $maximum." }
    }
    if ($defaults.baseline -isnot [bool]) { throw 'benchmark.baseline must be boolean.' }
    $defaults | Add-Member -NotePropertyName rounds -NotePropertyValue $(if ($Mode -eq 'full') {$defaults.fullRounds} else {$defaults.quickRounds})
    return $defaults
}
