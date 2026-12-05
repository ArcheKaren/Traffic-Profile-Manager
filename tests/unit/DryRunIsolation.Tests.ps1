Describe 'Dry-run argument isolation' {
    BeforeAll {
        $projectRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        Import-Module (Join-Path $projectRoot 'modules/TrafficProfileManager.Controller/TrafficProfileManager.Controller.psd1') -Force
        $controller = Get-Module TrafficProfileManager.Controller
        $fixtureRoot = Join-Path $TestDrive "dry-run user's configuration"
        New-Item -ItemType Directory -Path $fixtureRoot | Out-Null
        foreach ($directory in @('config', 'lists', 'assets')) {
            Copy-Item -LiteralPath (Join-Path $projectRoot $directory) -Destination (Join-Path $fixtureRoot $directory) -Recurse
        }
        Invoke-TpmControllerCommand -AppRoot $fixtureRoot -Command init *> $null
        # Argument generation only checks these paths; no executable is started.
        foreach ($name in @('winws2.exe', 'zapret-lib.lua', 'zapret-antidpi.lua')) {
            [IO.File]::WriteAllText((Join-Path $fixtureRoot "runtime/$name"), 'fixture')
        }
        [IO.File]::WriteAllText((Join-Path $fixtureRoot 'lists/user-ips.txt'), '203.0.113.8')
        $profiles = @(& $controller { param($Root) Get-TrafficProfiles $Root } $fixtureRoot)

        function Get-IsolatedWinwsArguments([bool]$DryRun, [string]$ProfileId = '', [string]$Root = $fixtureRoot) {
            & $controller {
                param($Root, $ValidateOnly, $Id)
                $script:AppRoot = $Root
                Build-WinwsArguments $ValidateOnly $Id
            } $Root $DryRun $ProfileId
        }
    }

    It 'disables duplicate-instance checking only for parameter validation' {
        $arguments = @(Get-IsolatedWinwsArguments $true)
        $arguments | Should -Contain '--dry-run'
        $arguments | Should -Contain '--wf-dup-check=0'
        $arguments | Should -Not -Contain '--daemon'
        @($arguments | Where-Object { $_.StartsWith('--pidfile=') }).Count | Should -Be 0
    }

    It 'retains daemon and PID handling with default duplicate protection for normal launches' {
        $arguments = @(Get-IsolatedWinwsArguments $false)
        $arguments | Should -Contain '--daemon'
        $arguments | Should -Contain ("--pidfile=" + (Join-Path $fixtureRoot 'state\winws2.pid'))
        $arguments | Should -Not -Contain '--dry-run'
        @($arguments | Where-Object { $_.StartsWith('--wf-dup-check') }).Count | Should -Be 0
    }

    It 'uses Base rules by default and puts MD5 in a dedicated service rule' {
        $base = @(Get-IsolatedWinwsArguments $true 'strategy-wa-pc-pos1') -join "`n"
        $combined = @(Get-IsolatedWinwsArguments $true 'strategy-combined-selective-md5') -join "`n"
        $combinedRules = $combined -split '(?m)(?=^--new=)'
        $md5RulePattern = '--new=selective-md5-tls-first*'
        $md5Tls = ($combinedRules -like $md5RulePattern) -split "`n"

        (($combinedRules -notlike $md5RulePattern) -join '') | Should -BeExactly $base
        $combined.IndexOf('--new=selective-md5-tls-first') |
            Should -BeLessThan $combined.IndexOf('--new=tls-domain')
        $md5Tls | Should -Contain '--filter-tcp=443'
        $md5Tls | Should -Contain '--filter-l7=tls'
        foreach ($file in 'lists\domains-exclude.txt', 'lists\user-domains-exclude.txt') {
            $md5Tls | Should -Contain ('--hostlist-exclude=' + (Join-Path $fixtureRoot $file))
        }

        $hosts = (($md5Tls -match '^--hostlist-domains=') -replace '^--hostlist-domains=') -split ','
        foreach ($domain in 'instagram.com', 'threads.com', 'x.com', 'signal.org', 'archive.org', 'linkedin.com', '7tv.app') {
            $hosts | Should -Contain $domain
        }
        @($hosts -match 'youtube|youtu\.be|google|gstatic|ggpht|ytimg') | Should -BeNullOrEmpty
        $md5Tls | Should -Contain '--lua-desync=fake:blob=sample_tls:tcp_md5:tcp_seq=-10000:repeats=6'
    }

    It 'emits dedicated rules once when all traffic is enabled without target lists' {
        Mock Get-TpmMeaningfulLines {} -ModuleName TrafficProfileManager.Controller
        Mock Get-Config {
            [pscustomobject]@{runtimePath='';allowAllWithoutTargets=$true;autoHostlist=$false;debug=$false}
        } -ModuleName TrafficProfileManager.Controller

        $arguments = @(Get-IsolatedWinwsArguments $true 'strategy-combined-selective-md5')
        $arguments | Should -Contain '--new=tls-all'
        @($arguments -match '^--(?:name|new)=selective-md5-tls-').Count | Should -Be 1
        @($arguments -eq '--new=discord-media-all').Count | Should -Be 1
        @($arguments -match '\{app\}').Count | Should -Be 0
    }

    It 'keeps the rule order and target filters for <Scenario>' -TestCases @(
        @{ Scenario = 'domains only'; EnableGame = $false }
        @{ Scenario = 'domains, IPs, and game transport'; EnableGame = $true }
    ) {
        param($Scenario, $EnableGame)

        $root = Join-Path $TestDrive ('targets-' + [Guid]::NewGuid().ToString('N'))
        Copy-Item -LiteralPath $fixtureRoot -Destination $root -Recurse
        $lists = @{
            'domains.txt' = 'target.example'
            'user-domains.txt' = 'custom.example'
            'domains-exclude.txt' = 'skip.example'
            'user-domains-exclude.txt' = 'custom-skip.example'
            'ips.txt' = ''
            'ips-exclude.txt' = '192.0.2.0/24'
            'user-ips.txt' = ''
            'user-ips-exclude.txt' = '203.0.113.99'
        }
        if ($EnableGame) {
            $lists['ips.txt'] = '203.0.113.0/24'
            $lists['user-ips.txt'] = '198.51.100.8'
            $gamePath = Join-Path $root 'config/game-filters/routing-fixture'
            New-Item -ItemType Directory -Path $gamePath | Out-Null
            $gameFiles = @{
                'filter.json' = '{"schemaVersion":2,"id":"routing-fixture","displayName":"Routing fixture","transport":{"mode":"all","preset":"balanced","tcpPorts":"12000","udpPorts":"22000","udpFake":"assets/ACTIVE_GAME_UDP.bin"}}'
                'hosts.txt' = ''
                'domains.txt' = 'game.example'
                'domains-exclude.txt' = 'game-skip.example'
                'ips.txt' = '198.51.100.16/28'
                'ips-exclude.txt' = '198.51.100.22'
            }
            foreach ($file in $gameFiles.GetEnumerator()) {
                [IO.File]::WriteAllText((Join-Path $gamePath $file.Key), $file.Value)
            }
            [IO.File]::WriteAllText((Join-Path $root 'state/enabled-game-filters.txt'), 'routing-fixture')
        }
        foreach ($file in $lists.GetEnumerator()) {
            [IO.File]::WriteAllText((Join-Path $root "lists/$($file.Key)"), $file.Value)
        }

        $arguments = @(Get-IsolatedWinwsArguments $false 'strategy-wa-pc-pos1' $root)
        $selectors = [ordered]@{}
        $rule = ''
        foreach ($argument in $arguments) {
            if ($argument -match '^--(?:name|new)=(.+)$') {
                $rule = $Matches[1]
                $selectors.Add($rule, [Collections.Generic.List[string]]::new())
            } elseif ($rule -and $argument -match '^--(?:filter-|hostlist|ipset)') {
                $selectors[$rule].Add($argument.Replace($root + '\', ''))
            }
        }

        $expectedOrder = @('discord-tls-first', 'whatsapp-pc-pos1-first', 'http-domain', 'tls-domain', 'quic-domain')
        $domainTargets = @('--hostlist=lists\domains.txt', '--hostlist=lists\user-domains.txt')
        $domainExcludes = @('--hostlist-exclude=lists\domains-exclude.txt', '--hostlist-exclude=lists\user-domains-exclude.txt')
        if ($EnableGame) {
            $expectedOrder += @('http-ip', 'tls-ip', 'quic-ip', 'discord-media-all', 'tpm-game-routing-fixture-tcp', 'tpm-game-routing-fixture-udp')
            $domainTargets += '--hostlist=config\game-filters\routing-fixture\domains.txt'
            $domainExcludes += '--hostlist-exclude=config\game-filters\routing-fixture\domains-exclude.txt'
        } else {
            $expectedOrder += 'discord-media-all'
        }
        ($selectors.Keys -join ',') | Should -BeExactly ($expectedOrder -join ',')
        $domainTls = @('--filter-tcp=443', '--filter-l7=tls') + $domainTargets + $domainExcludes
        ($selectors['tls-domain'] -join ',') | Should -BeExactly ($domainTls -join ',')
        if ($EnableGame) {
            $gameTarget = '--ipset=config\game-filters\routing-fixture\ips.txt'
            $ipExcludes = @(
                '--ipset-exclude=lists\ips-exclude.txt'
                '--ipset-exclude=lists\user-ips-exclude.txt'
                '--ipset-exclude=config\game-filters\routing-fixture\ips-exclude.txt'
            )
            $ipTls = @('--filter-tcp=443', '--filter-l7=tls', '--ipset=lists\ips.txt', '--ipset=lists\user-ips.txt', $gameTarget) + $ipExcludes
            ($selectors['tls-ip'] -join ',') | Should -BeExactly ($ipTls -join ',')
            $tcp = @('--filter-tcp=12000', $gameTarget) + $ipExcludes
            $udp = @('--filter-udp=22000', $gameTarget) + $ipExcludes
            ($selectors['tpm-game-routing-fixture-tcp'] -join ',') | Should -BeExactly ($tcp -join ',')
            ($selectors['tpm-game-routing-fixture-udp'] -join ',') | Should -BeExactly ($udp -join ',')
            $arguments | Should -Contain '--wf-tcp-out=80,443,2053,2083,2087,2096,8443,12000'
            $arguments | Should -Contain '--wf-udp-out=443,19294-19344,22000,50000-50100'
        }
    }

    It 'validates the same capture filters, files and profile actions used by normal launches' {
        $profiles.Count | Should -BeGreaterThan 0
        foreach ($profile in $profiles) {
            $dryRunArguments = @(Get-IsolatedWinwsArguments $true $profile.Id)
            $normalArguments = @(Get-IsolatedWinwsArguments $false $profile.Id)
            @($normalArguments | Where-Object { $_ -match '^--wf-(tcp|udp)-(in|out)=|^--wf-raw-part=' }).Count | Should -BeGreaterThan 0
            @($normalArguments | Where-Object { $_.StartsWith('--lua-desync=') }).Count | Should -BeGreaterThan 0
            $dryRunContent = @($dryRunArguments | Where-Object { $_ -notin @('--dry-run', '--wf-dup-check=0') })
            $normalContent = @($normalArguments | Where-Object { $_ -ne '--daemon' -and -not $_.StartsWith('--pidfile=') })
            (ConvertTo-Json -InputObject $dryRunContent -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $normalContent -Compress) -Because "profile '$($profile.Id)' must keep its real launch parameters during validation"
        }
    }
}
