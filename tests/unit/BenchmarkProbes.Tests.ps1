Describe 'Benchmark HTTP probes without live network traffic' {
    BeforeAll {
        $projectRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        Import-Module (Join-Path $projectRoot 'modules/TrafficProfileManager.Core/TrafficProfileManager.Core.psd1') -Force
        . (Join-Path $projectRoot 'tools/benchmark-library.ps1')
        $script:realProbeStartInfo = (Get-Command New-TpmProcessStartInfo).ScriptBlock

        $tokens = $null
        $parseErrors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $projectRoot 'tools/profile-benchmark.ps1'),
            [ref]$tokens,
            [ref]$parseErrors
        )
        if ($parseErrors.Count) {
            throw ('Cannot load benchmark probe functions: ' + ($parseErrors.Message -join '; '))
        }
        foreach ($name in @('Read-Targets', 'Get-CurlArgumentList', 'New-CurlStartInfo', 'Invoke-CurlRetry', 'Update-CertificateChainCache', 'Invoke-TargetChecks')) {
            $definition = $ast.Find({
                param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
            }, $true)
            if (-not $definition) { throw "Benchmark probe function was not found: $name" }
            . ([scriptblock]::Create($definition.Extent.Text))
        }

        function New-ProbeTarget([string]$Name) {
            [pscustomobject]@{ Name = $Name; Url = "https://$Name.example/"; Host = "$Name.example" }
        }
    }

    BeforeEach {
        $script:TimeoutSeconds = 5
        $script:targetPath = Join-Path $projectRoot 'tests/targets.txt'
        $script:probeResponses = @{}
        Mock New-CurlStartInfo {
            param($Target)
            $response = $script:probeResponses[$Target.Name]
            if (-not $response) { throw "No fake response for target $($Target.Name)." }
            $outputLiteral = "'" + ([string]$response.HttpCode).Replace("'", "''") + "'"
            $errorLiteral = "'" + ([string]$response.Detail).Replace("'", "''") + "'"
            $body = '[Console]::Out.Write({0}); [Console]::Error.Write({1}); exit {2}' -f $outputLiteral, $errorLiteral, [int]$response.ExitCode
            $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($body))
            & $script:realProbeStartInfo -FilePath powershell.exe `
                -ArgumentList @('-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand', $encoded) `
                -CreateNoWindow -RedirectStandardOutput -RedirectStandardError
        }
        Mock Update-CertificateChainCache { throw 'Tests must not inspect a real TLS certificate.' }
        Mock Invoke-CurlRetry { throw 'Tests must not retry with real curl.' }
    }

    It 'keeps the YouTube site target and omits static image and video CDN targets' {
        $targets = @(Read-Targets)
        $youtubeTargets = @($targets | Where-Object Name -in @('YouTube', 'YouTubeVideoCDN'))

        $youtubeTargets.Count | Should -Be 1
        $youtubeTargets[0].Url | Should -Be 'https://www.youtube.com/'
        $targets.Name | Should -Not -Contain 'YouTubeImages'
        $targets.Name | Should -Not -Contain 'YouTubeVideoCDN'
    }

    It 'keeps a preceding HTTP 200 separate from a subsequent <Label> response' -ForEach @(
        @{ Label = 'empty'; Output = '' }
        @{ Label = 'HTTP 000'; Output = '000' }
    ) {
        $script:probeResponses = @{
            first = @{ HttpCode = '200'; ExitCode = 0; Detail = '' }
            second = @{ HttpCode = $Output; ExitCode = 0; Detail = 'fixture: no HTTP response' }
        }
        $checks = @(Invoke-TargetChecks @((New-ProbeTarget first), (New-ProbeTarget second)))

        $checks.Count | Should -Be 2
        $checks[0].Target | Should -Be first
        $checks[0].Success | Should -BeTrue
        $checks[0].Healthy | Should -BeTrue
        $checks[0].HttpCode | Should -Be '200'
        $checks[1].Target | Should -Be second
        $checks[1].Success | Should -BeOfType ([bool])
        $checks[1].Healthy | Should -BeOfType ([bool])
        $checks[1].Success | Should -BeFalse
        $checks[1].Healthy | Should -BeFalse
        $checks[1].HttpCode | Should -Be '000'
        $checks[1].ExitCode | Should -Be 0
        $checks[1].Detail | Should -Be 'fixture: no HTTP response'
        Should -Invoke New-CurlStartInfo -Times 2 -Exactly
        Should -Invoke Update-CertificateChainCache -Times 0 -Exactly
        Should -Invoke Invoke-CurlRetry -Times 0 -Exactly
    }

    It 'rejects an HTTP 200 output when the transfer exits with a timeout' {
        $script:probeResponses.timeout = @{ HttpCode = '200'; ExitCode = 28; Detail = 'fixture: transfer timeout' }
        $check = @(Invoke-TargetChecks @((New-ProbeTarget timeout)))[0]

        $check.Success | Should -BeFalse
        $check.Healthy | Should -BeFalse
        $check.HttpCode | Should -Be '200'
        $check.ExitCode | Should -Be 28
        $check.Detail | Should -Be 'fixture: transfer timeout'
        Should -Invoke Update-CertificateChainCache -Times 0 -Exactly
        Should -Invoke Invoke-CurlRetry -Times 0 -Exactly
    }

    It 'counts an HTTP 500 as reachable while keeping it unhealthy' {
        $script:probeResponses.server = @{ HttpCode = '500'; ExitCode = 0; Detail = '' }
        $check = @(Invoke-TargetChecks @((New-ProbeTarget server)))[0]

        $check.Success | Should -BeTrue
        $check.Healthy | Should -BeFalse
        $check.HttpCode | Should -Be '500'
        $check.ExitCode | Should -Be 0
        Should -Invoke Update-CertificateChainCache -Times 0 -Exactly
        Should -Invoke Invoke-CurlRetry -Times 0 -Exactly
    }

    It 'keeps HTTP 000 failed after a trusted certificate refresh and retry' {
        $script:probeResponses.expired = @{ HttpCode = '000'; ExitCode = 35; Detail = 'fixture: SEC_E_CERT_EXPIRED' }
        Mock Update-CertificateChainCache { [pscustomobject]@{ Trusted = $true; Summary = 'fixture: trusted chain' } }
        Mock Invoke-CurlRetry { [pscustomobject]@{ HttpCode = '000'; ExitCode = 0; Detail = 'fixture: retry has no response' } }
        $check = @(Invoke-TargetChecks @((New-ProbeTarget expired)))[0]

        $check.Success | Should -BeFalse
        $check.Healthy | Should -BeFalse
        $check.HttpCode | Should -Be '000'
        $check.ExitCode | Should -Be 0
        $check.Detail | Should -Match 'fixture: retry has no response'
        $check.Detail | Should -Match 'fixture: trusted chain'
        Should -Invoke Update-CertificateChainCache -Times 1 -Exactly -ParameterFilter { $HostName -eq 'expired.example' }
        Should -Invoke Invoke-CurlRetry -Times 1 -Exactly -ParameterFilter { $Target.Name -eq 'expired' }
    }
}
