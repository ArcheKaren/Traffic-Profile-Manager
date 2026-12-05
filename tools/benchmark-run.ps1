# Executed in the comparison script's scope after its runtime helpers have been defined.
function Invoke-BenchmarkRound($Profile, [int]$Round) {
    Write-TpmUi ('{0} {1}: {2}' -f (Get-TpmText 'Round'),$Round,$Profile.Label) -Tone Title
    $roundStatus = Get-TpmText 'Profile {0} | round {1}' @($Profile.Label, $Round)
    $progressStart = 0
    $progressEnd = 0
    if ($Profile.Id -ne '__baseline__' -and $selected.Count -gt 0) {
        $progressRounds = [Math]::Max(1, $Rounds)
        $completedRounds = [Math]::Min($Round - 1, $progressRounds)
        $progressStart = 100 * (($profileIndex - 1) + ($completedRounds / $progressRounds)) / $selected.Count
        $progressEnd = 100 * (($profileIndex - 1) + ([Math]::Min($Round, $progressRounds) / $progressRounds)) / $selected.Count
    }
    Write-Progress -Id 0 `
        -Activity (Get-TpmText 'Traffic Profile Comparison') `
        -Status $roundStatus `
        -PercentComplete $progressStart
    $roundFailureKind=''
    try {
        try {
            if ($Profile.Id -ne '__baseline__') { Start-Profile $Profile.Id }
            $checks = @(Invoke-TargetChecks $targets $Profile.Label $Round)
        } catch {
            if ($script:benchmarkShutdownFailed) { throw }
            $message = $_.Exception.Message
            $roundFailureKind=if($_.Exception.Data['FailureKind']){[string]$_.Exception.Data['FailureKind']}else{'probe'}
            Write-TpmUi $message -Tone Error
            if($roundFailureKind -eq 'startup'){Write-TpmUi 'The profile did not start. Endpoint checks were skipped.' -Tone Warning}
            $failedTargets = @($targets)
            $failedTargets += [pscustomobject]@{Name='YouTubeVideoPlayback';Url='https://www.youtube.com/watch?v=aqz-KE-bpKQ'}
            $checks = @(foreach ($target in $failedTargets) { [pscustomobject]@{Target=$target.Name;Url=$target.Url;Success=$false;Healthy=$false;HttpCode='000';ExitCode=-1;Detail=$message} })
        }
        if (-not $roundFailureKind) {
            Write-Progress -Id 1 -ParentId 0 `
                -Activity (Get-TpmText 'YouTube playback') `
                -Status $roundStatus `
                -CurrentOperation 'YouTubeVideoPlayback'
            try {
                $checks += Invoke-TpmYouTubePlaybackProbe $appRoot
            } catch {
                $message = $_.Exception.Message
                Write-TpmUi ('YouTube playback probe failed: ' + $message) -Tone Error
                $checks += [pscustomobject]@{
                    Target='YouTubeVideoPlayback';Url='https://www.youtube.com/watch?v=aqz-KE-bpKQ'
                    Success=$false;Healthy=$false;HttpCode='FAILED';ExitCode=1
                    FailureKind='video playback';Detail=$message
                }
            }
        }
    } finally { if ($Profile.Id -ne '__baseline__') { Stop-ActiveProfile } }
    $orderedChecks = New-Object 'Collections.Generic.List[object]'
    $playbackCheck = $null
    $lastYouTubeCheckIndex = -1
    foreach ($check in $checks) {
        if ($check.Target -eq 'YouTubeVideoPlayback') {
            if (-not $playbackCheck) { $playbackCheck = $check }
            continue
        }
        $orderedChecks.Add($check)
        if ($check.Target -like 'YouTube*') {
            $lastYouTubeCheckIndex = $orderedChecks.Count - 1
        }
    }
    if ($playbackCheck) {
        if ($lastYouTubeCheckIndex -ge 0) {
            $checks = New-Object 'Collections.Generic.List[object]'
            for ($index = 0; $index -lt $orderedChecks.Count; $index++) {
                $checks.Add($orderedChecks[$index])
                if ($index -eq $lastYouTubeCheckIndex) { $checks.Add($playbackCheck) }
            }
            $checks = $checks.ToArray()
        } else {
            $orderedChecks.Add($playbackCheck)
            $checks = $orderedChecks.ToArray()
        }
    } else {
        $checks = $orderedChecks.ToArray()
    }
    foreach ($check in $checks) {
        if ($check.Target -eq 'YouTubeVideoPlayback') {
            $status = [pscustomobject]@{HttpCode=[string]$check.HttpCode;Success=[bool]$check.Success;Healthy=[bool]$check.Healthy}
            $failureKind = 'video playback'
        } else {
            $status=Get-TpmBenchmarkCheckStatus ([int]$check.ExitCode) ([string]$check.HttpCode)
            $failureKind = if($roundFailureKind){$roundFailureKind}else{Get-TpmBenchmarkFailureKind $check.ExitCode $status.HttpCode}
        }
        $rowFailureKind = if ($check.FailureKind) { [string]$check.FailureKind } else { $failureKind }
        $allResults.Add([pscustomobject]@{ProfileNumber=$Profile.Number;ProfileId=$Profile.Id;Profile=$Profile.Label;Round=$Round;Target=$check.Target;Url=$check.Url
            Success=$status.Success;Healthy=$status.Healthy;HttpCode=$status.HttpCode;ExitCode=$check.ExitCode;FailureKind=$(if($roundFailureKind){$roundFailureKind}else{$rowFailureKind});Detail=$check.Detail})
        if($roundFailureKind -eq 'startup'){continue}
        if ($check.Target -eq 'YouTubeVideoPlayback') {
            Write-TpmUi ('  {0,-22} {1}: {2}' -f $check.Target,$status.HttpCode,$check.Detail) -Tone $(if($status.Success){'Success'}else{'Error'})
        } else {
            $mark=if(-not $status.Success){'--'}elseif($status.Healthy){'OK'}else{'UP'}
            Write-TpmUi ('  {0,-18} {1,3} HTTP {2}' -f $check.Target,$mark,$status.HttpCode) -Tone $(if($status.Healthy){'Success'}elseif($status.Success){'Warning'}else{'Error'})
        }
    }
    Write-Progress -Id 1 -Activity (Get-TpmText 'YouTube playback') -Completed
    Write-Progress -Id 0 -Activity (Get-TpmText 'Traffic Profile Comparison') -Status $roundStatus -PercentComplete $progressEnd
}
try {
    if (-not (Test-TpmIsAdministrator)) { throw 'Run tools\Test Profiles.bat and approve the administrator prompt.' }
    if (-not (Get-Command curl.exe -ErrorAction SilentlyContinue)) { throw 'curl.exe is required and was not found.' }
    if (Get-Service -Name TrafficProfileService -ErrorAction SilentlyContinue | Where-Object Status -eq Running) { throw 'Stop the automatic service before running the comparison.' }
    if (@(Get-Process -Name winws2 -ErrorAction SilentlyContinue).Count) { throw 'Stop running profiles before starting the comparison. Existing sessions will not be stopped automatically.' }
    foreach ($profile in $invalidProfiles) { Write-TpmUi ($profile.Id+': '+$profile.Error) -Tone Error }
    if (-not $profileCatalog.Count) { throw 'No valid profile files were found.' }
    $targets = @(Read-Targets)
    $selected = if ($Profiles.Count) { @($profileCatalog | Where-Object Id -in $Profiles) } else { $profileCatalog }
    if ($Profiles.Count -and $selected.Count -ne @($Profiles | Select-Object -Unique).Count) { throw 'One or more profile IDs are unknown.' }
    Write-TpmUi 'Traffic Profile Comparison' -Tone Title
    Write-TpmUi ('Profiles: {0}   Endpoints: {1}' -f $selected.Count,$targets.Count)
    Write-TpmUi 'HTTP reachability does not verify game latency or voice connections.' -Tone Warning
    if (-not $NonInteractive) {
        Write-TpmMenuItem 1 'Quick: one pass and repeated checks of the leaders'
        Write-TpmMenuItem 2 'Full: repeated checks of every profile'
        Write-TpmMenuItem 0 'Cancel' -Navigation
        $choice=Read-TpmUi 'Select an option'
        if ($choice -eq '0' -or $choice -match '^(q|quit)$') { return }
        if ($choice -eq '2') { $Mode='full';if(-not $PSBoundParameters.ContainsKey('Rounds')){$Rounds=$settings.fullRounds} }
        elseif ($choice -eq '1') { $Mode='quick';if(-not $PSBoundParameters.ContainsKey('Rounds')){$Rounds=$settings.quickRounds} }
        elseif ($choice) { throw 'Invalid comparison mode.' }
    }
    # Preflight and the prompt precede files, mappings and worker processes.
    New-Item -ItemType Directory -Path $resultRoot,$stateRoot -Force | Out-Null
    $allResults=New-Object 'Collections.Generic.List[object]'
    $sessionInfo=Start-BenchmarkSession
    $benchmarkHostList=$sessionInfo.listPath
    if ($settings.baseline -and -not $SkipBaseline) {
        Write-TpmUi 'Baseline: no profile, current system DNS and hosts settings.' -Tone Info
        $baseline=[pscustomobject]@{Number=0;Id='__baseline__';Label='Baseline (no profile)'}
        for($round=1;$round -le $Rounds;$round++){Invoke-BenchmarkRound $baseline $round}
    }
    [IO.File]::WriteAllLines($benchmarkHostList,@('# Temporary comparison targets')+@(@($targets.Host)+'googlevideo.com'|Sort-Object -Unique),[Text.UTF8Encoding]::new($false))
    $env:TRAFFIC_PROFILE_BENCHMARK_LIST=$benchmarkHostList
    $watcherInfo=New-TpmProcessStartInfo -FilePath powershell.exe -ArgumentList @('-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $appRoot 'tools/watch-benchmark.ps1'),'-ControllerPid',[string]$PID,'-ControllerStartTicks',[string](Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks,'-SessionId',$script:benchmarkSessionId,'-ListPath',$benchmarkHostList) -CreateNoWindow
    Invoke-TpmBenchmarkSessionLock $appRoot {
        $script:benchmarkWatcher=[Diagnostics.Process]::Start($watcherInfo)
        $session=Get-TpmBenchmarkSession $appRoot
        $session.cleanupWatcherPid=$script:benchmarkWatcher.Id
        $session.cleanupWatcherStartTimeUtcTicks=$script:benchmarkWatcher.StartTime.ToUniversalTime().Ticks
        Set-TpmBenchmarkSession $appRoot $session
    }
    $script:managedMappingsInstalled=$true
    & (Join-Path $appRoot 'tools/manage-network-mappings.ps1') install | Out-Host
    $profileIndex=0
    foreach($profile in $selected){
        $profileIndex++
        Write-Progress -Id 0 -Activity (Get-TpmText 'Traffic Profile Comparison') -Status $profile.Label -PercentComplete (100*$profileIndex/$selected.Count)
        for($round=1;$round -le $Rounds;$round++){Invoke-BenchmarkRound $profile $round}
    }
    if($Mode -eq 'quick' -and $settings.finalistExtraRounds -gt 0){
        $leaders=@(Get-TpmBenchmarkRanking $allResults.ToArray() | Where-Object { $_.Tested -and $_.Passed -gt 0 } | Select-Object -First $settings.finalistCount)
        Write-TpmUi 'Rechecking the leading profiles' -Tone Title
        foreach($leader in $leaders){
            $profile=@($selected|Where-Object Id -eq $leader.ProfileId)[0]
            Write-Progress -Id 0 -Activity (Get-TpmText 'Traffic Profile Comparison') -Status $profile.Label
            for($extra=1;$extra -le $settings.finalistExtraRounds;$extra++){Invoke-BenchmarkRound $profile ($Rounds+$extra)}
        }
    }
    Write-Progress -Id 1 -Activity (Get-TpmText 'YouTube playback') -Completed
    Write-Progress -Id 0 -Activity (Get-TpmText 'Traffic Profile Comparison') -Completed
    $ranking=@(Get-TpmBenchmarkRanking $allResults.ToArray())
    $stamp=Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    $csvPath=Join-Path $resultRoot "profile-comparison-$stamp.csv"
    $textPath=Join-Path $resultRoot "profile-comparison-$stamp.txt"
    $allResults|Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding UTF8
    $baselineRows=@($allResults|Where-Object ProfileId -eq '__baseline__')
    $baselineBestRound=Get-TpmBenchmarkBestRound $baselineRows
    $baselineScore=if($baselineBestRound.Tested){$baselineBestRound.Score}else{$null}
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'modules/TrafficProfileManager.Maintenance/TrafficProfileManager.Maintenance.psd1') -ErrorAction Stop
    $snapshot=New-TpmConfigurationSnapshot $appRoot
    $metadata=[ordered]@{schemaVersion=2;generatedAt=[DateTimeOffset]::Now.ToString('o');version=(Get-TpmBuildInfo $appRoot).version;targets=@($targets.Url)+'https://www.youtube.com/watch?v=aqz-KE-bpKQ';profiles=@($selected.Id);mode=$Mode;rounds=$Rounds;baselineScore=$baselineScore;configurationSha256=$snapshot.contentSha256;timings=$settings;ranking=$ranking}
    [IO.File]::WriteAllText((Join-Path $resultRoot "profile-comparison-$stamp.json"),($metadata|ConvertTo-Json -Depth 12),[Text.UTF8Encoding]::new($false))
    $summary=@('Traffic Profile Comparison',"Created: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')","Mode: $Mode; initial rounds: $Rounds","Baseline reachability: $baselineScore",'Score = best single-round HTTP reachability and video playback; repeats also measure stability.','Startup failures are separate from HTTP measurements.','Quick mode repeats leaders only; single-pass results do not establish stability.','',($ranking|Format-Table Number,Profile,BestRound,Passed,Total,Score,Stable,RepeatedTargets,StartupFailures -AutoSize|Out-String).TrimEnd(),'', 'Errors by stage:',($allResults|Where-Object {-not $_.Healthy}|Group-Object FailureKind|Select-Object Name,Count|Format-Table -AutoSize|Out-String).TrimEnd())
    [IO.File]::WriteAllLines($textPath,$summary,[Text.UTF8Encoding]::new($false))
    Write-TpmUi 'Ranking' -Tone Title
    foreach($item in $ranking){
        if(-not $item.Tested){Write-TpmUi ('{0}. {1}: {2}' -f $item.Number,$item.Profile,(Get-TpmText 'not started')) -Tone Warning;continue}
        Write-TpmUi ('{0}. {1}: {2}% ({3}/{4})' -f $item.Number,$item.Profile,$item.Score,$item.Passed,$item.Total)
        Write-TpmUi ('  Best round: {0}' -f $item.BestRound)
        if($item.StartupFailures){Write-TpmUi ((Get-TpmText 'Startup failures')+': '+$item.StartupFailures) -Tone Warning}
        if($item.RepeatedTargets){Write-TpmUi ('  '+(Get-TpmText 'Stable targets')+': '+$item.Stable+'/'+$item.RepeatedTargets)}
    }
    Write-TpmUi 'Reports:'
    Write-TpmUi ('  '+$textPath);Write-TpmUi ('  '+$csvPath)
    if(-not @($ranking|Where-Object Tested).Count){Write-TpmUi 'Profiles could not start. See startup logs.' -Tone Warning}
    elseif(-not @($ranking|Where-Object Score -gt 0).Count){Write-TpmUi 'No reachable targets. A working strategy could not be recommended.' -Tone Warning}
    elseif($null -ne $baselineScore -and $baselineScore -ge $ranking[0].Score){Write-TpmUi 'No reachability improvement over the baseline was measured.' -Tone Warning}
    elseif($ranking[0].RepeatedTargets -lt $targets.Count -or $ranking[0].StartupFailures){Write-TpmUi 'The leading result needs repeated verification. Use full mode to confirm it.' -Tone Warning}
    else{Write-TpmUi ('Best result: '+$ranking[0].Profile) -Tone Success}
} finally {
    $profilesStopped=$false
    try { Stop-ActiveProfile;$profilesStopped=$true } finally {
        try { Stop-BenchmarkSession $profilesStopped } finally {
            Write-Progress -Id 1 -Activity (Get-TpmText 'YouTube playback') -Completed
            Write-Progress -Id 0 -Activity (Get-TpmText 'Traffic Profile Comparison') -Completed
            if($null -eq $originalBenchmarkEnvironment){Remove-Item Env:\TRAFFIC_PROFILE_BENCHMARK_LIST -ErrorAction SilentlyContinue}else{$env:TRAFFIC_PROFILE_BENCHMARK_LIST=$originalBenchmarkEnvironment}
        }
    }
}
