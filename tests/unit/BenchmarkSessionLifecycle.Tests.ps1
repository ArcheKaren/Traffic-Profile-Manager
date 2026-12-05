Describe 'Benchmark session ownership and cleanup' {
    BeforeAll {
        $projectRoot=Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        $helperPath=Join-Path $projectRoot 'tools/benchmark-session.ps1'
        Import-Module (Join-Path $projectRoot 'modules/TrafficProfileManager.Core/TrafficProfileManager.Core.psd1') -Force
        . $helperPath
        $shellPath=(Get-Process -Id $PID).Path

        function New-SessionFixture {
            $root=Join-Path $TestDrive ([Guid]::NewGuid().ToString('N')+" session user's path")
            New-Item -ItemType Directory -Path (Join-Path $root 'state'),(Join-Path $root 'tools')|Out-Null
            foreach($name in @('watch-benchmark.ps1','benchmark-session.ps1')) {
                Copy-Item -LiteralPath (Join-Path $projectRoot ('tools/'+$name)) -Destination (Join-Path $root ('tools/'+$name))
            }
            @'
param([string]$Action)
$root=Split-Path -Parent $PSScriptRoot
[IO.File]::AppendAllText((Join-Path $root 'mapping-calls.txt'),$Action+[Environment]::NewLine)
'@|Set-Content -LiteralPath (Join-Path $root 'tools/manage-network-mappings.ps1') -Encoding UTF8
            @'
param([string]$Command)
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'global-stop-called.txt'),$Command)
'@|Set-Content -LiteralPath (Join-Path $root 'zapretctl.ps1') -Encoding UTF8
            return $root
        }

        function Start-SessionFixtureWorker([string[]]$Arguments) {
            $info=New-TpmProcessStartInfo -FilePath $shellPath -CreateNoWindow -RedirectStandardOutput -RedirectStandardError -ArgumentList (@('-NoLogo','-NoProfile','-ExecutionPolicy','Bypass')+$Arguments)
            $process=[Diagnostics.Process]::Start($info)
            [void]$process.Handle
            return $process
        }

        function Complete-SessionFixtureWorker($Process) {
            $output=$Process.StandardOutput.ReadToEndAsync()
            $errors=$Process.StandardError.ReadToEndAsync()
            if(-not $Process.WaitForExit(15000)) {
                $Process.Kill()
                [void]$Process.WaitForExit(5000)
                throw 'Session fixture worker timed out.'
            }
            if($Process.ExitCode -ne 0) {throw ('Session fixture worker failed: '+$errors.GetAwaiter().GetResult())}
            return $output.GetAwaiter().GetResult()
        }

        function Stop-SessionFixtureWorker($Process) {
            if($Process) {
                if(-not $Process.HasExited) {$Process.Kill();[void]$Process.WaitForExit(5000)}
                $Process.Dispose()
            }
        }

        function New-SessionFixtureState([string]$SessionId) {
            return [pscustomobject]@{
                schemaVersion=1
                sessionId=$SessionId
                controllerPid=[int]::MaxValue
                controllerStartTimeUtcTicks=1
                profileControllerPid=([int]::MaxValue-1)
                profileControllerStartTimeUtcTicks=1
            }
        }

        function Start-SessionFixtureWatcher([string]$Root,[string]$SessionId,[string]$ListPath) {
            return Start-SessionFixtureWorker @('-File',(Join-Path $Root 'tools/watch-benchmark.ps1'),'-ControllerPid',[string][int]::MaxValue,'-ControllerStartTicks','1','-SessionId',$SessionId,'-ListPath',$ListPath)
        }
    }

    It 'stores and removes session state without deleting the stable lock file' {
        $root=New-SessionFixture
        $session=New-SessionFixtureState ([Guid]::NewGuid().ToString('N'))
        Get-TpmBenchmarkSession -AppRoot $root|Should -BeNullOrEmpty
        Invoke-TpmBenchmarkSessionLock -AppRoot $root -Operation {
            Set-TpmBenchmarkSession -AppRoot $root -Session $session
        }
        $stored=Get-TpmBenchmarkSession -AppRoot $root
        $stored.sessionId|Should -Be $session.sessionId
        $stored.controllerPid|Should -Be $session.controllerPid
        Test-Path -LiteralPath (Join-Path $root 'state/benchmark.lock')|Should -BeTrue
        Invoke-TpmBenchmarkSessionLock -AppRoot $root -Operation {
            Set-TpmBenchmarkSession -AppRoot $root -Session $null
        }
        Get-TpmBenchmarkSession -AppRoot $root|Should -BeNullOrEmpty
        Test-Path -LiteralPath (Join-Path $root 'state/benchmark.lock')|Should -BeTrue
    }

    It 'atomically updates an existing session repeatedly while preserving its ownership fields' {
        $root=New-SessionFixture
        $session=New-SessionFixtureState ([Guid]::NewGuid().ToString('N'))
        Invoke-TpmBenchmarkSessionLock -AppRoot $root -Operation {
            Set-TpmBenchmarkSession -AppRoot $root -Session $session
            $session|Add-Member -NotePropertyName cleanupWatcherPid -NotePropertyValue 12345
            Set-TpmBenchmarkSession -AppRoot $root -Session $session
            $stored=Get-TpmBenchmarkSession -AppRoot $root
            $stored.cleanupWatcherPid|Should -Be 12345
            $stored|Add-Member -NotePropertyName closing -NotePropertyValue $true
            Set-TpmBenchmarkSession -AppRoot $root -Session $stored
        }
        $stored=Get-TpmBenchmarkSession -AppRoot $root
        $stored.schemaVersion|Should -Be 1
        $stored.sessionId|Should -Be $session.sessionId
        $stored.controllerPid|Should -Be $session.controllerPid
        $stored.controllerStartTimeUtcTicks|Should -Be $session.controllerStartTimeUtcTicks
        $stored.profileControllerPid|Should -Be $session.profileControllerPid
        $stored.profileControllerStartTimeUtcTicks|Should -Be $session.profileControllerStartTimeUtcTicks
        $stored.cleanupWatcherPid|Should -Be 12345
        $stored.closing|Should -BeTrue
        @(Get-ChildItem -LiteralPath (Join-Path $root 'state') -Filter '*.tmp').Count|Should -Be 0
        Test-Path -LiteralPath (Join-Path $root 'state/benchmark.lock')|Should -BeTrue
    }

    It 'excludes another process from the session lock and releases the lock afterwards' {
        $root=New-SessionFixture
        $attempt=$null
        try {
            Invoke-TpmBenchmarkSessionLock -AppRoot $root -Operation {
                $script:attempt=Start-SessionFixtureWorker @('-File',(Join-Path $projectRoot 'tests/fixtures/benchmark-session-lock-attempt.ps1'),'-HelperPath',$helperPath,'-AppRoot',$root)
                $locked=Complete-SessionFixtureWorker $script:attempt|ConvertFrom-Json
                $locked.Acquired|Should -BeFalse
            }
            Stop-SessionFixtureWorker $script:attempt
            $script:attempt=Start-SessionFixtureWorker @('-File',(Join-Path $projectRoot 'tests/fixtures/benchmark-session-lock-attempt.ps1'),'-HelperPath',$helperPath,'-AppRoot',$root)
            $released=Complete-SessionFixtureWorker $script:attempt|ConvertFrom-Json
            $released.Acquired|Should -BeTrue
        } finally {Stop-SessionFixtureWorker $script:attempt;$script:attempt=$null}
    }

    It 'leaves a newer session, both target lists, mappings and runtime untouched' {
        $root=New-SessionFixture
        $oldId=[Guid]::NewGuid().ToString('N')
        $newId=[Guid]::NewGuid().ToString('N')
        $oldList=Join-Path $root ("state/benchmark-domains-$oldId.txt")
        $newList=Join-Path $root ("state/benchmark-domains-$newId.txt")
        [IO.File]::WriteAllText($oldList,'old.example')
        [IO.File]::WriteAllText($newList,'new.example')
        $runtime=$null;$watcher=$null
        try {
            $runtime=Start-SessionFixtureWorker @('-Command','Start-Sleep -Seconds 120')
            $identity=@{pid=$runtime.Id;startTimeUtcTicks=$runtime.StartTime.ToUniversalTime().Ticks;executable=$shellPath;benchmarkSession=$newId}
            $identity|ConvertTo-Json|Set-Content -LiteralPath (Join-Path $root 'state/winws2.identity.json') -Encoding UTF8
            [IO.File]::WriteAllText((Join-Path $root 'state/winws2.windows.pid'),[string]$runtime.Id)
            Set-TpmBenchmarkSession -AppRoot $root -Session (New-SessionFixtureState $newId)
            $watcher=Start-SessionFixtureWatcher $root $oldId $oldList
            [void](Complete-SessionFixtureWorker $watcher)
            $runtime.HasExited|Should -BeFalse
            (Get-TpmBenchmarkSession -AppRoot $root).sessionId|Should -Be $newId
            Test-Path -LiteralPath $oldList|Should -BeTrue
            Test-Path -LiteralPath $newList|Should -BeTrue
            Test-Path -LiteralPath (Join-Path $root 'mapping-calls.txt')|Should -BeFalse
            Test-Path -LiteralPath (Join-Path $root 'global-stop-called.txt')|Should -BeFalse
        } finally {Stop-SessionFixtureWorker $watcher;Stop-SessionFixtureWorker $runtime}
    }

    It 'cleans its abandoned session and stops only its matching runtime identity' {
        $root=New-SessionFixture
        $sessionId=[Guid]::NewGuid().ToString('N')
        $list=Join-Path $root ("state/benchmark-domains-$sessionId.txt")
        [IO.File]::WriteAllText($list,'owned.example')
        $runtime=$null;$unrelated=$null;$watcher=$null
        try {
            $runtime=Start-SessionFixtureWorker @('-Command','Start-Sleep -Seconds 120')
            $unrelated=Start-SessionFixtureWorker @('-Command','Start-Sleep -Seconds 120')
            $identity=@{
                pid=$runtime.Id
                startTimeUtcTicks=$runtime.StartTime.ToUniversalTime().Ticks
                executable=$shellPath
                benchmarkSession=$sessionId
                controllerPid=([int]::MaxValue-1)
                controllerStartTimeUtcTicks=1
            }
            $identity|ConvertTo-Json|Set-Content -LiteralPath (Join-Path $root 'state/winws2.identity.json') -Encoding UTF8
            [IO.File]::WriteAllText((Join-Path $root 'state/winws2.windows.pid'),[string]$runtime.Id)
            Set-TpmBenchmarkSession -AppRoot $root -Session (New-SessionFixtureState $sessionId)
            $watcher=Start-SessionFixtureWatcher $root $sessionId $list
            [void](Complete-SessionFixtureWorker $watcher)
            $runtime.WaitForExit(5000)|Should -BeTrue
            $unrelated.HasExited|Should -BeFalse
            (@(Get-Content -LiteralPath (Join-Path $root 'mapping-calls.txt')) -contains 'cleanup')|Should -BeTrue
            Test-Path -LiteralPath $list|Should -BeFalse
            Get-TpmBenchmarkSession -AppRoot $root|Should -BeNullOrEmpty
            Test-Path -LiteralPath (Join-Path $root 'global-stop-called.txt')|Should -BeFalse
        } finally {Stop-SessionFixtureWorker $watcher;Stop-SessionFixtureWorker $runtime;Stop-SessionFixtureWorker $unrelated}
    }

    It 'preserves a live process when its identity has a different <Mismatch>' -TestCases @(
        @{Mismatch='session'},@{Mismatch='start time'},@{Mismatch='executable'}
    ) {
        param($Mismatch)
        $root=New-SessionFixture
        $sessionId=[Guid]::NewGuid().ToString('N')
        $list=Join-Path $root ("state/benchmark-domains-$sessionId.txt")
        [IO.File]::WriteAllText($list,'owned.example')
        $runtime=$null;$watcher=$null
        try {
            $runtime=Start-SessionFixtureWorker @('-Command','Start-Sleep -Seconds 120')
            $identity=@{pid=$runtime.Id;startTimeUtcTicks=$runtime.StartTime.ToUniversalTime().Ticks;executable=$shellPath;benchmarkSession=$sessionId}
            switch($Mismatch) {
                'session' {$identity.benchmarkSession=[Guid]::NewGuid().ToString('N')}
                'start time' {$identity.startTimeUtcTicks++}
                'executable' {$identity.executable=Join-Path $root 'unrelated.exe'}
            }
            $identity|ConvertTo-Json|Set-Content -LiteralPath (Join-Path $root 'state/winws2.identity.json') -Encoding UTF8
            [IO.File]::WriteAllText((Join-Path $root 'state/winws2.windows.pid'),[string]$runtime.Id)
            Set-TpmBenchmarkSession -AppRoot $root -Session (New-SessionFixtureState $sessionId)
            $watcher=Start-SessionFixtureWatcher $root $sessionId $list
            [void](Complete-SessionFixtureWorker $watcher)
            $runtime.HasExited|Should -BeFalse
            Test-Path -LiteralPath (Join-Path $root 'global-stop-called.txt')|Should -BeFalse
        } finally {Stop-SessionFixtureWorker $watcher;Stop-SessionFixtureWorker $runtime}
    }

    It 'cleans a closing session while its parent process is still alive' {
        $root=New-SessionFixture
        $sessionId=[Guid]::NewGuid().ToString('N')
        $list=Join-Path $root ("state/benchmark-domains-$sessionId.txt")
        [IO.File]::WriteAllText($list,'owned.example')
        $parentTicks=(Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
        $session=New-SessionFixtureState $sessionId
        $session.controllerPid=$PID
        $session.controllerStartTimeUtcTicks=$parentTicks
        $session|Add-Member -NotePropertyName closing -NotePropertyValue $true
        $watcher=$null
        try {
            Set-TpmBenchmarkSession -AppRoot $root -Session $session
            $watcher=Start-SessionFixtureWorker @('-File',(Join-Path $root 'tools/watch-benchmark.ps1'),'-ControllerPid',[string]$PID,'-ControllerStartTicks',[string]$parentTicks,'-SessionId',$sessionId,'-ListPath',$list)
            [void](Complete-SessionFixtureWorker $watcher)
            Get-Process -Id $PID|Should -Not -BeNullOrEmpty
            (@(Get-Content -LiteralPath (Join-Path $root 'mapping-calls.txt')) -contains 'cleanup')|Should -BeTrue
            Test-Path -LiteralPath $list|Should -BeFalse
            Get-TpmBenchmarkSession -AppRoot $root|Should -BeNullOrEmpty
        } finally {Stop-SessionFixtureWorker $watcher}
    }

    It 'waits for an owned controller to publish its runtime identity after cleanup has started' {
        $root=New-SessionFixture
        $sessionId=[Guid]::NewGuid().ToString('N')
        $list=Join-Path $root ("state/benchmark-domains-$sessionId.txt")
        [IO.File]::WriteAllText($list,'owned.example')
        $controller=$null;$runtime=$null;$watcher=$null
        try {
            $controller=Start-SessionFixtureWorker @('-File',(Join-Path $projectRoot 'tests/fixtures/benchmark-delayed-identity-controller.ps1'),'-AppRoot',$root,'-SessionId',$sessionId)
            $waitingPath=Join-Path $root 'state/controller-waiting.flag'
            $deadline=[DateTime]::UtcNow.AddSeconds(15)
            while(-not [IO.File]::Exists($waitingPath)) {
                if($controller.HasExited -or [DateTime]::UtcNow -ge $deadline) {throw 'Delayed identity controller did not become ready.'}
                Start-Sleep -Milliseconds 50
            }
            $owner=Get-Content -Raw -LiteralPath (Join-Path $root 'state/runtime-owner.json')|ConvertFrom-Json
            $runtime=Get-Process -Id ([int]$owner.pid)
            [void]$runtime.Handle
            $runtime.StartTime.ToUniversalTime().Ticks|Should -Be $owner.startTimeUtcTicks
            $session=New-SessionFixtureState $sessionId
            $session.profileControllerPid=$controller.Id
            $session.profileControllerStartTimeUtcTicks=$controller.StartTime.ToUniversalTime().Ticks
            Set-TpmBenchmarkSession -AppRoot $root -Session $session
            $watcher=Start-SessionFixtureWatcher $root $sessionId $list

            # Wait for the watcher's cleanup lock before permitting identity publication.
            $lockPath=Join-Path $root 'state/benchmark.lock'
            $lockHeld=$false
            $deadline=[DateTime]::UtcNow.AddSeconds(15)
            while(-not $lockHeld) {
                $probe=$null
                try {$probe=[IO.File]::Open($lockPath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)}
                catch [IO.IOException] {$lockHeld=$true}
                finally {if($probe){$probe.Dispose()}}
                if($watcher.HasExited -or [DateTime]::UtcNow -ge $deadline) {throw 'The watcher did not wait for the delayed identity.'}
                if(-not $lockHeld) {Start-Sleep -Milliseconds 50}
            }
            Test-Path -LiteralPath (Join-Path $root 'state/winws2.identity.json')|Should -BeFalse
            [IO.File]::WriteAllText((Join-Path $root 'state/publish-identity.flag'),'publish')
            [void](Complete-SessionFixtureWorker $watcher)
            [void](Complete-SessionFixtureWorker $controller)
            $runtime.HasExited|Should -BeTrue
            Test-Path -LiteralPath (Join-Path $root 'state/runtime-stopped.flag')|Should -BeTrue
            (@(Get-Content -LiteralPath (Join-Path $root 'mapping-calls.txt')) -contains 'cleanup')|Should -BeTrue
            Test-Path -LiteralPath $list|Should -BeFalse
            Get-TpmBenchmarkSession -AppRoot $root|Should -BeNullOrEmpty
        } finally {Stop-SessionFixtureWorker $watcher;Stop-SessionFixtureWorker $controller;Stop-SessionFixtureWorker $runtime}
    }

    It 'defers cleanup when a matching runtime identity has no executable path' {
        $root=New-SessionFixture
        $sessionId=[Guid]::NewGuid().ToString('N')
        $list=Join-Path $root ("state/benchmark-domains-$sessionId.txt")
        [IO.File]::WriteAllText($list,'owned.example')
        $runtime=$null;$watcher=$null
        try {
            $runtime=Start-SessionFixtureWorker @('-Command','Start-Sleep -Seconds 120')
            @{pid=$runtime.Id;startTimeUtcTicks=$runtime.StartTime.ToUniversalTime().Ticks;benchmarkSession=$sessionId}|ConvertTo-Json|Set-Content -LiteralPath (Join-Path $root 'state/winws2.identity.json') -Encoding UTF8
            Set-TpmBenchmarkSession -AppRoot $root -Session (New-SessionFixtureState $sessionId)
            $watcher=Start-SessionFixtureWatcher $root $sessionId $list
            $output=$watcher.StandardOutput.ReadToEndAsync()
            $errors=$watcher.StandardError.ReadToEndAsync()
            $watcher.WaitForExit(15000)|Should -BeTrue
            $watcher.ExitCode|Should -Be 1
            $errors.GetAwaiter().GetResult()|Should -Match 'no executable path'
            $runtime.HasExited|Should -BeFalse
            (Get-TpmBenchmarkSession -AppRoot $root).sessionId|Should -Be $sessionId
            Test-Path -LiteralPath $list|Should -BeTrue
            Test-Path -LiteralPath (Join-Path $root 'mapping-calls.txt')|Should -BeFalse
            Test-Path -LiteralPath (Join-Path $root 'global-stop-called.txt')|Should -BeFalse
        } finally {Stop-SessionFixtureWorker $watcher;Stop-SessionFixtureWorker $runtime}
    }
}
