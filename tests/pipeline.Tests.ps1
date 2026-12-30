BeforeDiscovery {
    $script:versionCases = @(
        @{ Case = 'is lower than the highest released version'; Tags = @('v1.0.0', 'v1.1.0'); Version = '1.0.1'; Released = $false; Highest = 'v1.1.0' }
        @{ Case = 'is lower in numeric order (1.9.0 after 1.10.0)'; Tags = @('v1.10.0'); Version = '1.9.0'; Released = $false; Highest = 'v1.10.0' }
        @{ Case = 'is higher than every released version'; Tags = @('v1.0.0', 'v1.1.0'); Version = '1.2.0'; Released = $true; Highest = '' }
        @{ Case = 'is higher in numeric order (1.10.0 after 1.9.0)'; Tags = @('v1.9.0'); Version = '1.10.0'; Released = $true; Highest = '' }
        @{ Case = 'follows a rejected tag with a suffix'; Tags = @('v1.0.0', 'v1.3.0-rc.1'); Version = '1.3.0'; Released = $true; Highest = '' }
        @{ Case = 'is the first release'; Tags = @(); Version = '1.0.0'; Released = $true; Highest = '' }
        @{ Case = 'follows a data release whose tag is not a version'; Tags = @('v1.0.0', 'bench-data-parking-retest'); Version = '1.0.1'; Released = $true; Highest = '' }
    )
    $script:tagCases = @(
        @{ TagName = 'v1.2.0'; Valid = $true }
        @{ TagName = '1.2.0'; Valid = $false }
        @{ TagName = 'v1.2'; Valid = $false }
        @{ TagName = 'v1.2.0-beta.1'; Valid = $false }
        @{ TagName = 'v1.2.0.4'; Valid = $false }
        @{ TagName = 'vabc'; Valid = $false }
    )
    $script:mainCases = @(
        @{ Case = 'the tip of main'; Commit = 'main'; Valid = $true }
        @{ Case = 'an older commit of main'; Commit = 'main~1'; Valid = $true }
        @{ Case = 'a commit that is not on main'; Commit = 'side'; Valid = $false }
    )
    $script:notesCases = @(
        @{ Case = 'writes the generated body when it holds a merged pull request'; Releases = @('v1.0.0'); Body = 'Merged pull request https://github.com/o/r/pull/7'; GhExit = 0; Valid = $true; Prev = 'v1.0.0' }
        @{ Case = 'starts from the highest released version, not from a data release'; Releases = @('bench-data-x', 'v1.9.0', 'v1.10.0'); Body = 'Merged pull request https://github.com/o/r/pull/7'; GhExit = 0; Valid = $true; Prev = 'v1.10.0' }
        @{ Case = 'starts from the last release when a later tag was never released'; Releases = @('v1.0.0'); UnreleasedTag = 'v1.0.1'; Body = 'Merged pull request https://github.com/o/r/pull/7'; GhExit = 0; Valid = $true; Prev = 'v1.0.0' }
        @{ Case = 'generates without a previous tag when nothing is released'; Releases = @(); Body = 'First release https://github.com/o/r/pull/7'; GhExit = 0; Valid = $true; Prev = '' }
        @{ Case = 'blocks when the body holds no merged pull request'; Releases = @('v1.0.0'); Body = '**Full Changelog**: https://github.com/o/r/compare/v1.0.0...v1.1.0'; GhExit = 0; Valid = $false; ErrorMatch = 'The generated notes hold no merged pull request' }
        @{ Case = 'fails when the generate-notes call fails, even with a pull link in the body'; Releases = @('v1.0.0'); Body = 'Merged pull request https://github.com/o/r/pull/7'; GhExit = 1; Valid = $false }
        @{ Case = 'fails when the releases cannot be read'; Releases = @(); ListExit = 1; Body = 'Merged pull request https://github.com/o/r/pull/7'; GhExit = 0; Valid = $false }
    )
}

BeforeAll {
    $script:pipelinePath = Join-Path $PSScriptRoot '..\.github\workflows\pipeline.yml'
    # Git for Windows' own bash, wherever Git is installed (git --exec-path is
    # <Git>\mingw64\libexec\git-core); the bash.exe in System32 is WSL's.
    $script:bash = if ($env:OS -eq 'Windows_NT') { [IO.Path]::GetFullPath((Join-Path (git --exec-path) '..\..\..\bin\bash.exe')) } else { (Get-Command bash).Source }

    function Get-StepRunScript {
        param([string]$StepName)
        $lines = @(Get-Content -LiteralPath $pipelinePath)
        $nameAt = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match "^\s*- name: $([regex]::Escape($StepName))\s*$") { $nameAt = $i; break }
        }
        if ($nameAt -lt 0) { throw "pipeline.yml has no step named '$StepName'" }
        $runAt = -1
        for ($i = $nameAt + 1; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^\s*- name: ') { break }
            if ($lines[$i] -match '^(\s*)run: \|\s*$') { $runAt = $i; $runIndent = $Matches[1].Length; break }
        }
        if ($runAt -lt 0) { throw "step '$StepName' has no 'run: |' block" }
        $body = [System.Collections.Generic.List[string]]::new()
        for ($i = $runAt + 1; $i -lt $lines.Count; $i++) {
            $line = $lines[$i]
            if ($line.Trim() -and ($line.Length - $line.TrimStart().Length) -le $runIndent) { break }
            $body.Add($line)
        }
        $indent = ($body | Where-Object { $_.Trim() } | ForEach-Object { $_.Length - $_.TrimStart().Length } | Measure-Object -Minimum).Minimum
        ($body | ForEach-Object { if ($_.Length -ge $indent) { $_.Substring($indent) } else { '' } }) -join "`n"
    }

    function Invoke-VersionCheck {
        param([string[]]$Tags, [string]$Version)
        $repo = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $repo | Out-Null
        $saved = @{ VERSION = $env:VERSION; TAG = $env:TAG; GITHUB_SHA = $env:GITHUB_SHA; TAG_PREFIX = $env:TAG_PREFIX; GIT_CONFIG_GLOBAL = $env:GIT_CONFIG_GLOBAL }
        Push-Location $repo
        try {
            # No global git config, as on GitHub's runner: a contributor's own
            # (commit.gpgSign, tag.gpgSign, hooks) would change what git does here.
            $env:GIT_CONFIG_GLOBAL = Join-Path $TestDrive 'empty.gitconfig'
            New-Item -ItemType File -Path $env:GIT_CONFIG_GLOBAL -Force | Out-Null
            git -c init.defaultBranch=main init -q
            git -c user.name=test -c user.email=test@example.com commit -q --allow-empty -m first
            foreach ($tag in $Tags) { git tag $tag }
            git -c user.name=test -c user.email=test@example.com commit -q --allow-empty -m second
            git tag "v$Version"
            $env:VERSION = $Version
            $env:TAG = "v$Version"
            $env:TAG_PREFIX = 'v'
            $env:GITHUB_SHA = (git rev-parse HEAD)
            $checkFile = Join-Path $repo 'check.sh'
            $text = "gh() { echo 'release not found'; return 1; }`n" + (Get-StepRunScript 'Check the version is not released yet') + "`n"
            [System.IO.File]::WriteAllText($checkFile, $text)
            $ErrorActionPreference = 'Continue'
            # bash -e: how GitHub runs a step that names no shell on ubuntu-latest.
            $output = & $bash -e ($checkFile -replace '\\', '/') 2>&1 | Out-String
            [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
        } finally {
            Pop-Location
            foreach ($name in $saved.Keys) {
                if ($null -eq $saved[$name]) { Remove-Item -Path "env:$name" -ErrorAction SilentlyContinue }
                else { Set-Item -Path "env:$name" -Value $saved[$name] }
            }
        }
    }

    function Invoke-VersionTag {
        param([string]$TagName)
        $envFile = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType File -Path $envFile -Force | Out-Null
        $saved = @{ GITHUB_REF_NAME = $env:GITHUB_REF_NAME; TAG_PREFIX = $env:TAG_PREFIX; GITHUB_ENV = $env:GITHUB_ENV }
        Push-Location $TestDrive
        try {
            $env:GITHUB_REF_NAME = $TagName
            $env:TAG_PREFIX = 'v'
            $env:GITHUB_ENV = $envFile
            $scriptFile = Join-Path $TestDrive 'validate.sh'
            $text = (Get-StepRunScript 'Validate the release version') + "`n"
            [System.IO.File]::WriteAllText($scriptFile, $text)
            $ErrorActionPreference = 'Continue'
            $output = & $bash -e ($scriptFile -replace '\\', '/') 2>&1 | Out-String
            [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output; EnvFile = (Get-Content -LiteralPath $envFile -Raw) }
        } finally {
            Pop-Location
            foreach ($name in $saved.Keys) {
                if ($null -eq $saved[$name]) { Remove-Item -Path "env:$name" -ErrorAction SilentlyContinue }
                else { Set-Item -Path "env:$name" -Value $saved[$name] }
            }
        }
    }

    function Invoke-MainCheck {
        param([string]$Commit)
        $repo = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $repo | Out-Null
        $saved = @{ GITHUB_SHA = $env:GITHUB_SHA; GITHUB_REF_NAME = $env:GITHUB_REF_NAME; GIT_CONFIG_GLOBAL = $env:GIT_CONFIG_GLOBAL }
        Push-Location $repo
        try {
            $env:GIT_CONFIG_GLOBAL = Join-Path $TestDrive 'empty.gitconfig'
            New-Item -ItemType File -Path $env:GIT_CONFIG_GLOBAL -Force | Out-Null
            git -c init.defaultBranch=main init -q
            git -c user.name=test -c user.email=test@example.com commit -q --allow-empty -m first
            git branch side
            git -c user.name=test -c user.email=test@example.com commit -q --allow-empty -m second
            git update-ref refs/remotes/origin/main main
            git symbolic-ref HEAD refs/heads/side
            git -c user.name=test -c user.email=test@example.com commit -q --allow-empty -m unmerged
            $env:GITHUB_SHA = (git rev-parse $Commit)
            $env:GITHUB_REF_NAME = 'v1.2.0'
            $scriptFile = Join-Path $repo 'main.sh'
            [System.IO.File]::WriteAllText($scriptFile, (Get-StepRunScript 'Require a commit from main') + "`n")
            $ErrorActionPreference = 'Continue'
            $output = & $bash -e ($scriptFile -replace '\\', '/') 2>&1 | Out-String
            [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
        } finally {
            Pop-Location
            foreach ($name in $saved.Keys) {
                if ($null -eq $saved[$name]) { Remove-Item -Path "env:$name" -ErrorAction SilentlyContinue }
                else { Set-Item -Path "env:$name" -Value $saved[$name] }
            }
        }
    }

    function Invoke-NotesGate {
        param([string[]]$Releases, [string]$UnreleasedTag, [string]$Body, [int]$GhExit, [int]$ListExit)
        $repo = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $repo | Out-Null
        $notesFile = (Join-Path $repo 'notes.md') -replace '\\', '/'
        $argsFile = (Join-Path $repo 'gh-args.txt') -replace '\\', '/'
        $saved = @{ VERSION = $env:VERSION; TAG = $env:TAG; TAG_PREFIX = $env:TAG_PREFIX; GITHUB_SHA = $env:GITHUB_SHA; GITHUB_REPOSITORY = $env:GITHUB_REPOSITORY; NOTES = $env:NOTES; BODY_TEXT = $env:BODY_TEXT; GH_ARGS_FILE = $env:GH_ARGS_FILE; GH_EXIT = $env:GH_EXIT; RELEASES = $env:RELEASES; LIST_EXIT = $env:LIST_EXIT; GIT_CONFIG_GLOBAL = $env:GIT_CONFIG_GLOBAL }
        Push-Location $repo
        try {
            $env:GIT_CONFIG_GLOBAL = Join-Path $TestDrive 'empty.gitconfig'
            New-Item -ItemType File -Path $env:GIT_CONFIG_GLOBAL -Force | Out-Null
            git -c init.defaultBranch=main init -q
            git -c user.name=test -c user.email=test@example.com commit -q --allow-empty -m first
            foreach ($tag in $Releases) { git tag $tag }
            if ($UnreleasedTag) {
                git -c user.name=test -c user.email=test@example.com commit -q --allow-empty -m unreleased
                git tag $UnreleasedTag
            }
            git -c user.name=test -c user.email=test@example.com commit -q --allow-empty -m second
            $head = (git rev-parse HEAD)
            $env:VERSION = '1.1.0'
            $env:TAG = 'v1.1.0'
            $env:TAG_PREFIX = 'v'
            $env:GITHUB_SHA = $head
            $env:GITHUB_REPOSITORY = 'o/r'
            $env:NOTES = $notesFile
            $env:BODY_TEXT = $Body
            $env:GH_ARGS_FILE = $argsFile
            $env:GH_EXIT = "$GhExit"
            $env:RELEASES = $Releases -join "`n"
            $env:LIST_EXIT = "$ListExit"
            $scriptFile = Join-Path $repo 'notes.sh'
            $text = 'gh() { if [ "$1 $2" = "release list" ]; then printf ''%s\n'' "$RELEASES"; return $LIST_EXIT; fi; printf ''%s\n'' "$@" >> "$GH_ARGS_FILE"; printf ''%s'' "$BODY_TEXT"; return $GH_EXIT; }' + "`n" + (Get-StepRunScript 'Generate release notes from merged pull requests') + "`n"
            [System.IO.File]::WriteAllText($scriptFile, $text)
            $ErrorActionPreference = 'Continue'
            $output = & $bash -e ($scriptFile -replace '\\', '/') 2>&1 | Out-String
            $recorded = if (Test-Path -LiteralPath $argsFile) { @(Get-Content -LiteralPath $argsFile) } else { @() }
            $notes = if (Test-Path -LiteralPath $notesFile) { (Get-Content -LiteralPath $notesFile -Raw) } else { $null }
            [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output; Recorded = $recorded; Notes = $notes; Head = $head }
        } finally {
            Pop-Location
            foreach ($name in $saved.Keys) {
                if ($null -eq $saved[$name]) { Remove-Item -Path "env:$name" -ErrorAction SilentlyContinue }
                else { Set-Item -Path "env:$name" -Value $saved[$name] }
            }
        }
    }
}

Describe 'release job: the version check' {
    It 'lets the release through only when the version <Case>' -ForEach $versionCases {
        $result = Invoke-VersionCheck -Tags $Tags -Version $Version
        if ($Released) {
            $result.ExitCode | Should -Be 0 -Because $result.Output
        } else {
            $result.ExitCode | Should -Not -Be 0 -Because $result.Output
            if ($Highest) { $result.Output | Should -Match ([regex]::Escape($Highest)) }
        }
    }
}

Describe 'release job: GH_TOKEN' {
    It 'gives GH_TOKEN only to the release steps that call gh' {
        $lines = @(Get-Content -LiteralPath $pipelinePath)
        $jobAt = [array]::IndexOf($lines, '  release:')
        $jobAt | Should -BeGreaterThan -1
        $jobEnd = $lines.Count
        for ($i = $jobAt + 1; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^  \S') { $jobEnd = $i; break }
        }
        $jobEnv = [System.Collections.Generic.List[string]]::new()
        $steps = [System.Collections.Generic.List[object]]::new()
        $inEnv = $false
        $inSteps = $false
        for ($i = $jobAt + 1; $i -lt $jobEnd; $i++) {
            $line = $lines[$i]
            if ($line -match '^    steps:\s*$') { $inEnv = $false; $inSteps = $true; continue }
            if ($line -match '^    env:\s*$') { $inEnv = $true; continue }
            if ($line -match '^    \S') { $inEnv = $false; $inSteps = $false; continue }
            if ($inEnv) { $jobEnv.Add($line) }
            elseif ($inSteps) {
                if ($line -match '^      - (name|uses):') { $steps.Add([System.Collections.Generic.List[string]]::new()) }
                if ($steps.Count -gt 0) { $steps[$steps.Count - 1].Add($line) }
            }
        }
        $steps.Count | Should -BeGreaterThan 0
        $wrong = [System.Collections.Generic.List[string]]::new()
        if ($jobEnv -match 'GH_TOKEN') { $wrong.Add('the job-level env holds GH_TOKEN') }
        foreach ($step in $steps) {
            $text = $step -join "`n"
            $label = $step[0].Trim()
            $callsGh = $text -match '\bgh (release|api)\b'
            $hasToken = $step -contains '          GH_TOKEN: ${{ github.token }}'
            if ($callsGh -and -not $hasToken) { $wrong.Add("step '$label' calls gh but has no step-level GH_TOKEN") }
            if (-not $callsGh -and $text -match 'GH_TOKEN') { $wrong.Add("step '$label' has GH_TOKEN but does not call gh release or gh api") }
        }
        $wrong.Count | Should -Be 0 -Because ($wrong -join '; ')
    }
}

Describe 'release job: the main check' {
    It 'handles a tag on <Case>' -ForEach $mainCases {
        $result = Invoke-MainCheck -Commit $Commit
        if ($Valid) {
            $result.ExitCode | Should -Be 0 -Because $result.Output
        } else {
            $result.ExitCode | Should -Not -Be 0 -Because $result.Output
            $result.Output | Should -Match 'is not on main'
        }
    }
}

Describe 'release job: the version tag' {
    It 'accepts only a plain vX.Y.Z tag, got <TagName>' -ForEach $tagCases {
        $result = Invoke-VersionTag -TagName $TagName
        if ($Valid) {
            $result.ExitCode | Should -Be 0 -Because $result.Output
            $result.EnvFile | Should -Match 'VERSION=1\.2\.0'
            $result.EnvFile | Should -Match 'TAG=v1\.2\.0'
        } else {
            $result.ExitCode | Should -Not -Be 0 -Because $result.Output
        }
    }
}

Describe 'release job: the notes gate' {
    It '<Case>' -ForEach $notesCases {
        $result = Invoke-NotesGate -Releases $Releases -UnreleasedTag $UnreleasedTag -Body $Body -GhExit $GhExit -ListExit $ListExit
        if ($Valid) {
            $result.ExitCode | Should -Be 0 -Because $result.Output
            $result.Notes | Should -Be $Body
            $result.Recorded | Should -Contain 'repos/o/r/releases/generate-notes'
            $result.Recorded | Should -Contain 'tag_name=v1.1.0'
            $result.Recorded | Should -Contain "target_commitish=$($result.Head)"
            $prevArgs = @($result.Recorded | Where-Object { $_ -like 'previous_tag_name=*' }) -join ','
            $prevArgs | Should -Be $(if ($Prev) { "previous_tag_name=$Prev" } else { '' })
        } else {
            $result.ExitCode | Should -Not -Be 0 -Because $result.Output
            if ($ErrorMatch) { $result.Output | Should -Match ([regex]::Escape($ErrorMatch)) }
        }
    }
}

Describe 'pipeline: no CHANGELOG reference' {
    It 'holds no CHANGELOG reference' {
        $raw = Get-Content -LiteralPath $pipelinePath -Raw
        $raw | Should -Not -Match 'CHANGELOG'
    }
}

Describe 'live job: the lookup' {
    BeforeAll {
        function Invoke-Lookup([bool]$WithLive, [bool]$WithScript) {
            $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $dir '.github') -Force | Out-Null
            if ($WithLive) { New-Item -ItemType File -Path (Join-Path $dir '.github\live.ps1') | Out-Null }
            if ($WithScript) { New-Item -ItemType File -Path (Join-Path $dir 'stub.ps1') | Out-Null }
            $envFile = Join-Path $dir 'env'
            $step = Join-Path $dir 'lookup.ps1'
            [System.IO.File]::WriteAllText($step, ((Get-StepRunScript 'Find the live check') + "`n"))
            $saved = @{ LIVE = $env:LIVE; SCRIPT = $env:SCRIPT; GITHUB_OUTPUT = $env:GITHUB_OUTPUT }
            $env:LIVE = '.github/live.ps1'
            $env:SCRIPT = 'stub.ps1'
            $env:GITHUB_OUTPUT = $envFile
            Push-Location $dir
            try {
                $ErrorActionPreference = 'Continue'
                $output = & pwsh.exe -NoProfile -File $step 2>&1 | Out-String
                $recorded = if (Test-Path -LiteralPath $envFile) { [System.IO.File]::ReadAllText($envFile).Trim() } else { '' }
                [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output; Recorded = $recorded }
            } finally {
                Pop-Location
                foreach ($name in $saved.Keys) {
                    if ($null -eq $saved[$name]) { Remove-Item -Path "env:$name" -ErrorAction SilentlyContinue }
                    else { Set-Item -Path "env:$name" -Value $saved[$name] }
                }
            }
        }
    }

    It 'runs <Mode> for <Case>' -ForEach @(
        @{ Case = 'a repository that tracks a live check beside the script'; WithLive = $true; WithScript = $true; Mode = 'live' }
        @{ Case = 'a repository that tracks only the script'; WithLive = $false; WithScript = $true; Mode = 'status' }
        @{ Case = 'a repository that tracks neither'; WithLive = $false; WithScript = $false; Mode = '' }
    ) {
        $result = Invoke-Lookup -WithLive $WithLive -WithScript $WithScript
        $result.ExitCode | Should -Be 0 -Because $result.Output
        $result.Recorded | Should -Be $(if ($Mode) { "mode=$Mode" } else { '' })
    }
}
Describe 'live job: the live check of the repository' {
    BeforeAll {
        $script:hostExe = (Get-Process -Id $PID).Path
        function Invoke-LiveCheck([int]$CheckExit) {
            $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $dir '.github') -Force | Out-Null
            $root = Join-Path $dir 'temp'
            New-Item -ItemType Directory -Path $root | Out-Null
            $stub = @(
                'param($Script, $Root, $Ps)'
                '"Script=$Script"'
                '"Root=$Root"'
                '"Ps=$Ps"'
                '"Version=$($PSVersionTable.PSVersion)"'
                "exit $CheckExit"
            )
            [System.IO.File]::WriteAllText((Join-Path $dir '.github\live.ps1'), (($stub -join "`r`n") + "`r`n"))
            $step = Join-Path $dir 'live-step.ps1'
            $text = "`$ErrorActionPreference = 'Stop'`n" + (Get-StepRunScript 'Run the live check of the repository') + "`n"
            [System.IO.File]::WriteAllText($step, $text)
            $saved = @{ LIVE = $env:LIVE; SCRIPT = $env:SCRIPT; PS_EXE = $env:PS_EXE; RUNNER_TEMP = $env:RUNNER_TEMP }
            $env:LIVE = '.github/live.ps1'
            $env:SCRIPT = 'stub.ps1'
            $env:PS_EXE = $script:hostExe
            $env:RUNNER_TEMP = $root
            Push-Location $dir
            try {
                $ErrorActionPreference = 'Continue'
                $output = & pwsh.exe -NoProfile -File $step 2>&1 | Out-String
                [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output; Root = $root }
            } finally {
                Pop-Location
                foreach ($name in $saved.Keys) {
                    if ($null -eq $saved[$name]) { Remove-Item -Path "env:$name" -ErrorAction SilentlyContinue }
                    else { Set-Item -Path "env:$name" -Value $saved[$name] }
                }
            }
        }
    }

    It 'hands the paths and the PowerShell to the check and returns its exit code <CheckExit>' -ForEach @(
        @{ CheckExit = 0 }
        @{ CheckExit = 1 }
    ) {
        $result = Invoke-LiveCheck -CheckExit $CheckExit
        $result.Output | Should -Match 'Script=\.\\stub\.ps1' -Because $result.Output
        $result.Output | Should -Match ('Root=' + [regex]::Escape($result.Root))
        $result.Output | Should -Match ('Ps=' + [regex]::Escape($script:hostExe))
        $result.Output | Should -Match ('Version=' + [regex]::Escape($PSVersionTable.PSVersion.ToString()))
        $result.ExitCode | Should -Be $CheckExit -Because $result.Output
    }
}

Describe 'live job: the -Status run' {
    BeforeAll {
        function Invoke-LiveStep([int]$ScriptExit, [string[]]$Lines, [string[]]$ErrorLines = @()) {
            $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $dir | Out-Null
            $printed = @($Lines | ForEach-Object { '[Console]::Out.WriteLine("' + $_ + '")' })
            $body = @('param([switch]$Status)') + $printed + $ErrorLines + @('"Status=$Status"', "exit $ScriptExit")
            [System.IO.File]::WriteAllText((Join-Path $dir 'stub.ps1'), (($body -join "`r`n") + "`r`n"))
            $step = Join-Path $dir 'live-step.ps1'
            $text = "`$ErrorActionPreference = 'Stop'`n" + (Get-StepRunScript 'Run the script with -Status on the real system') + "`n"
            [System.IO.File]::WriteAllText($step, $text)
            $saved = @{ SCRIPT = $env:SCRIPT; PS_EXE = $env:PS_EXE }
            $env:SCRIPT = 'stub.ps1'
            $env:PS_EXE = (Get-Process -Id $PID).Path
            Push-Location $dir
            try {
                $ErrorActionPreference = 'Continue'
                $output = & pwsh.exe -NoProfile -File $step 2>&1 | Out-String
                [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
            } finally {
                Pop-Location
                foreach ($name in $saved.Keys) {
                    if ($null -eq $saved[$name]) { Remove-Item -Path "env:$name" -ErrorAction SilentlyContinue }
                    else { Set-Item -Path "env:$name" -Value $saved[$name] }
                }
            }
        }
    }

    It 'passes the output and exit code of <Case> through to the job' -ForEach @(
        @{ Case = 'a run that ends well'; ScriptExit = 0; Lines = @('Name   MSI     Mode', 'Fake NIC   Default   Line IRQ 5'); Valid = $true }
        @{ Case = 'a run that writes to stderr and ends well'; ScriptExit = 0; Lines = @('Name   MSI     Mode'); ErrorLines = @("Write-Error 'soft problem'", '[Console]::Error.WriteLine("note")'); Valid = $true }
        @{ Case = 'a run that fails'; ScriptExit = 1; Lines = @('ERROR: boom'); Valid = $false }
        @{ Case = 'a run that prints ERROR: and still exits 0'; ScriptExit = 0; Lines = @('ERROR: boom'); Valid = $false }
    ) {
        $result = Invoke-LiveStep -ScriptExit $ScriptExit -Lines $Lines -ErrorLines $ErrorLines
        $result.Output | Should -Match 'Status=True' -Because 'the step has to pass -Status'
        $result.Output | Should -Match "exit code: $ScriptExit"
        if ($Valid) {
            $result.ExitCode | Should -Be 0 -Because $result.Output
        } else {
            $result.ExitCode | Should -Not -Be 0 -Because $result.Output
        }
    }
}

Describe 'live job: advisory only' {
    It 'warns without blocking the release or a merge' {
        $lines = @(Get-Content -LiteralPath $pipelinePath)
        $jobAt = [array]::IndexOf($lines, '  live:')
        $jobAt | Should -BeGreaterThan -1
        $jobEnd = $lines.Count
        for ($i = $jobAt + 1; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^  \S') { $jobEnd = $i; break }
        }
        $job = $lines[$jobAt..($jobEnd - 1)] -join "`n"
        $job | Should -Match '(?m)^    continue-on-error: true\s*$'
        $lines | Where-Object { $_ -match '^    needs:' } | ForEach-Object { $_ | Should -Not -Match '\blive\b' }
    }
}
