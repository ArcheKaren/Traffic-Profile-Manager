Describe 'Comparison workflow without live network traffic' {
    BeforeAll {
        $projectRoot=Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        Import-Module (Join-Path $projectRoot 'modules/TrafficProfileManager.Maintenance/TrafficProfileManager.Maintenance.psd1') -Force
        Import-Module (Join-Path $projectRoot 'modules/TrafficProfileManager.Console/TrafficProfileManager.Console.psd1') -Force
        Import-Module (Join-Path $projectRoot 'modules/TrafficProfileManager.Core/TrafficProfileManager.Core.psd1') -Force
        . (Join-Path $projectRoot 'tools/benchmark-library.ps1')
        . (Join-Path $projectRoot 'tools/benchmark-session.ps1')
        . (Join-Path $projectRoot 'tools/benchmark-runtime.ps1')
        $script:realStartInfo=(Get-Command New-TpmProcessStartInfo).ScriptBlock
        function Read-Targets {
            if ($script:includeYouTubeTargets) {
                return @(
                    [pscustomobject]@{Name='YouTube';Url='https://www.youtube.com';Host='www.youtube.com'},
                    [pscustomobject]@{Name='YouTubeShort';Url='https://youtu.be';Host='youtu.be'},
                    [pscustomobject]@{Name='YouTubeVideoRedirect';Url='https://redirector.googlevideo.com';Host='redirector.googlevideo.com'},
                    [pscustomobject]@{Name='Other';Url='https://other.example';Host='other.example'}
                )
            }
            return @([pscustomobject]@{Name='one';Url='https://one.example';Host='one.example'},[pscustomobject]@{Name='two';Url='https://two.example';Host='two.example'})
        }
        function Start-Profile([string]$Id){
            $script:fakeProfile=$Id
            $script:startedProfiles.Add($Id)
            if($Id -eq $script:startupFailureId){
                $failure=[InvalidOperationException]::new('fixture: profile startup failed')
                $failure.Data['FailureKind']='startup'
                throw $failure
            }
        }
        function Stop-ActiveProfile {$script:fakeProfile=''}
        function Invoke-TargetChecks($Targets,[string]$ProfileLabel='',[int]$Round=1){
            $script:checkedProfiles.Add($script:fakeProfile)
            foreach($target in $Targets){$success=$script:fakeProfile -eq $script:reachableProfile;[pscustomobject]@{Target=$target.Name;Url=$target.Url;Success=$success;Healthy=$success;HttpCode=$(if($success){'200'}else{'000'});ExitCode=$(if($success){0}else{28});Detail='fixture'}}
        }
        function Invoke-TpmYouTubePlaybackProbe([string]$AppRoot){
            if($script:youtubeProbeFailure){throw [IO.IOException]::new($script:youtubeProbeFailure)}
            $success=$script:fakeProfile -eq $script:reachableProfile
            [pscustomobject]@{Target='YouTubeVideoPlayback';Url='https://www.youtube.com/watch?v=aqz-KE-bpKQ';Success=$success;Healthy=$success;HttpCode=$(if($success){'PLAYING'}else{'FAILED'});ExitCode=$(if($success){0}else{1});Detail='fixture'}
        }
    }
    BeforeEach {
        $appRoot=Join-Path $TestDrive ([Guid]::NewGuid().ToString('N').Substring(0,8))
        New-Item -ItemType Directory -Path $appRoot|Out-Null
        foreach($dir in @('config','lists','assets')){Copy-Item -LiteralPath (Join-Path $projectRoot $dir) -Destination (Join-Path $appRoot $dir) -Recurse}
        New-Item -ItemType Directory -Path (Join-Path $appRoot 'tools')|Out-Null
        [IO.File]::WriteAllText((Join-Path $appRoot 'tools/manage-network-mappings.ps1'),'param($Action) Add-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot) "mapping-calls.txt") -Value $Action')
        $profileCatalog=@([pscustomobject]@{Id='strategy-wa-pc-pos1';Label='Base';Number=1},[pscustomobject]@{Id='strategy-variant-quic';Label='QUIC';Number=2})
        $invalidProfiles=@();$Profiles=@();$NonInteractive=$true;$Mode='quick';$Rounds=1;$SkipBaseline=$false
        $settings=[pscustomobject]@{baseline=$true;fullRounds=2;quickRounds=1;finalistCount=1;finalistExtraRounds=2}
        $resultRoot=Join-Path $appRoot 'test-results';$stateRoot=Join-Path $appRoot 'state';$benchmarkHostList=Join-Path $stateRoot 'benchmark-domains.txt'
        $script:managedMappingsInstalled=$false;$script:fakeProfile='';$script:startedProfiles=New-Object 'Collections.Generic.List[string]'
        $script:checkedProfiles=New-Object 'Collections.Generic.List[string]'
        $script:includeYouTubeTargets=$false
        $script:youtubeProbeFailure=''
        $script:startupFailureId='';$script:reachableProfile='strategy-wa-pc-pos1'
        $script:benchmarkSessionId='';$script:benchmarkLaunchId='';$script:benchmarkProfileId=''
        $script:benchmarkRuntime=$null;$script:benchmarkIdentity=$null;$script:controller=$null
        $script:benchmarkWatcher=$null;$script:benchmarkShutdownFailed=$false
        $script:controllerOutput=$null;$script:controllerErrors=$null
        $script:controllerOutputPath=$null;$script:controllerErrorPath=$null
        $originalBenchmarkEnvironment=$env:TRAFFIC_PROFILE_BENCHMARK_LIST
        Mock Test-TpmIsAdministrator {return $true}
        Mock Get-Service {}
        Mock Get-Process {param($Id,$Name) if($Id){return [pscustomobject]@{StartTime=[DateTime]::Now}}}
        Mock Write-TpmUi {}
        Mock New-TpmProcessStartInfo {& $script:realStartInfo -FilePath powershell.exe -ArgumentList @('-NoLogo','-NoProfile','-NonInteractive','-Command','exit 0') -CreateNoWindow -RedirectStandardOutput -RedirectStandardError}
    }
    It 'measures the baseline, repeats leaders and keeps reports compatible with saved results' {
        . (Join-Path $projectRoot 'tools/benchmark-run.ps1')
        $rows=@(Import-Csv (Get-ChildItem $resultRoot -Filter '*.csv').FullName)
        @($rows|Where-Object ProfileId -eq '__baseline__').Count|Should -Be 3
        @($rows|Where-Object ProfileId -eq 'strategy-wa-pc-pos1').Count|Should -Be 9
        @($rows|Where-Object ProfileId -eq 'strategy-variant-quic').Count|Should -Be 3
        @($rows|Where-Object Target -eq 'YouTubeVideoPlayback').Count|Should -Be 5
        @($rows|Where-Object {$_.Target -eq 'YouTubeVideoPlayback' -and $_.ProfileId -eq 'strategy-wa-pc-pos1'}).Count|Should -Be 3
        @($rows|Where-Object {$_.Target -eq 'YouTubeVideoPlayback' -and $_.ProfileId -eq 'strategy-wa-pc-pos1' -and $_.Round -ne '1'}).Count|Should -Be 2
        $results=@(Get-TpmComparisonResults $appRoot)
        $results[0].ranking[0].profileId|Should -Be strategy-wa-pc-pos1
        $results[0].ranking[0].stable|Should -Be 3
        $results[0].ranking.profileId|Should -Not -Contain '__baseline__'
        [IO.File]::ReadAllLines((Join-Path $appRoot 'mapping-calls.txt'))|Should -Be @('install','cleanup')
        Test-Path -LiteralPath $benchmarkHostList|Should -BeFalse
        Test-Path -LiteralPath (Join-Path $stateRoot 'benchmark-session.json')|Should -BeFalse
    }
    It 'keeps HTTP target results when the YouTube playback probe hits a locked browser cache file' {
        $script:youtubeProbeFailure="The process cannot access the file 'journal.baj' because it is being used by another process."
        . (Join-Path $projectRoot 'tools/benchmark-run.ps1')

        $rows=@(Import-Csv (Get-ChildItem $resultRoot -Filter '*.csv').FullName)
        $profileHttpRows=@($rows|Where-Object {$_.ProfileId -eq 'strategy-wa-pc-pos1' -and $_.Target -in @('one','two')})
        $profileHttpRows.Count|Should -Be 6
        @($profileHttpRows|Where-Object {$_.Success -ne 'True' -or $_.Detail -ne 'fixture'}).Count|Should -Be 0
        $videoRows=@($rows|Where-Object Target -eq 'YouTubeVideoPlayback')
        $videoRows.Count|Should -Be 5
        @($videoRows|Where-Object {$_.Success -ne 'False' -or $_.HttpCode -ne 'FAILED' -or $_.FailureKind -ne 'video playback' -or $_.Detail -ne $script:youtubeProbeFailure}).Count|Should -Be 0
    }
    It 'places the video playback result beside the YouTube HTTP targets' {
        $script:includeYouTubeTargets=$true
        . (Join-Path $projectRoot 'tools/benchmark-run.ps1')

        $rows=@(Import-Csv (Get-ChildItem $resultRoot -Filter '*.csv').FullName)
        $baselineRound=@($rows|Where-Object {$_.ProfileId -eq '__baseline__' -and $_.Round -eq '1'})
        @($baselineRound.Target)|Should -Be @('YouTube','YouTubeShort','YouTubeVideoRedirect','YouTubeVideoPlayback','Other')
    }
    It 'cancels before mappings, reports or worker processes are created' {
        $NonInteractive=$false
        Mock Read-TpmUi {'0'}
        . (Join-Path $projectRoot 'tools/benchmark-run.ps1')
        $script:startedProfiles.Count|Should -Be 0
        Test-Path -LiteralPath (Join-Path $appRoot 'mapping-calls.txt')|Should -BeFalse
        Test-Path -LiteralPath $resultRoot|Should -BeFalse
        Should -Invoke New-TpmProcessStartInfo -Times 0 -Exactly
    }
    It 'uses repeated checks for all profiles in full mode without finalist-only extra rounds' {
        $Mode='full';$Rounds=2
        . (Join-Path $projectRoot 'tools/benchmark-run.ps1')
        $rows=@(Import-Csv (Get-ChildItem $resultRoot -Filter '*.csv').FullName)
        $rows.Count|Should -Be 18
        foreach($group in @($rows|Group-Object ProfileId)){$group.Count|Should -Be 6}
    }
    It 'skips endpoint checks after startup failure and measures the following profile' {
        $script:startupFailureId='strategy-wa-pc-pos1'
        $script:reachableProfile='strategy-variant-quic'
        . (Join-Path $projectRoot 'tools/benchmark-run.ps1')

        $rows=@(Import-Csv (Get-ChildItem $resultRoot -Filter '*.csv').FullName)
        @($rows|Where-Object ProfileId -eq '__baseline__').Count|Should -Be 3
        @($script:checkedProfiles|Where-Object {$_ -eq ''}).Count|Should -Be 1
        $script:checkedProfiles|Should -Not -Contain 'strategy-wa-pc-pos1'
        @($script:checkedProfiles|Where-Object {$_ -eq 'strategy-variant-quic'}).Count|Should -Be 3
        @($script:startedProfiles|Where-Object {$_ -eq 'strategy-wa-pc-pos1'}).Count|Should -Be 1
        $failedRows=@($rows|Where-Object ProfileId -eq 'strategy-wa-pc-pos1')
        $failedRows.Count|Should -Be 3
        foreach($row in $failedRows){
            $row.FailureKind|Should -Be startup
            $row.Success|Should -Be 'False'
            $row.Healthy|Should -Be 'False'
            $row.HttpCode|Should -Be '000'
            $row.Detail|Should -Be 'fixture: profile startup failed'
        }
        $ranking=@(Get-TpmBenchmarkRanking $rows)
        $ranking[0].ProfileId|Should -Be 'strategy-variant-quic'
        $ranking[0].Tested|Should -BeTrue
        $ranking[0].Score|Should -Be 100
        $unstarted=@($ranking|Where-Object ProfileId -eq 'strategy-wa-pc-pos1')[0]
        $unstarted.Tested|Should -BeFalse
        $unstarted.Total|Should -Be 0
        $unstarted.StartupFailures|Should -Be 1
        Should -Invoke Write-TpmUi -Times 0 -Exactly -ParameterFilter { ($Object -join ' ') -eq 'Best result: Base' }
        Should -Invoke Write-TpmUi -Times 1 -Exactly -ParameterFilter { ($Object -join ' ') -eq 'Best result: QUIC' }
        [IO.File]::ReadAllLines((Join-Path $appRoot 'mapping-calls.txt'))|Should -Be @('install','cleanup')
        Test-Path -LiteralPath $benchmarkHostList|Should -BeFalse
        Test-Path -LiteralPath (Join-Path $stateRoot 'benchmark-session.json')|Should -BeFalse
    }
    It 'refuses an existing traffic process without starting or stopping it' {
        Mock Get-Process {return [pscustomobject]@{Id=123}}
        {. (Join-Path $projectRoot 'tools/benchmark-run.ps1')}|Should -Throw '*Stop running profiles*'
        $script:startedProfiles.Count|Should -Be 0
        Test-Path -LiteralPath (Join-Path $appRoot 'mapping-calls.txt')|Should -BeFalse
    }
}
