BeforeDiscovery {
    $script:versionCases = @(
        @{ Case = 'is lower than the highest released version'; Tags = @('v1.0.0', 'v1.1.0'); Version = '1.0.1'; TagAtHead = $false; Released = $false; Highest = 'v1.1.0' }
        @{ Case = 'is lower in numeric order (1.9.0 after 1.10.0)'; Tags = @('v1.10.0'); Version = '1.9.0'; TagAtHead = $false; Released = $false; Highest = 'v1.10.0' }
        @{ Case = 'is already tagged at another commit'; Tags = @('v1.1.0'); Version = '1.1.0'; TagAtHead = $false; Released = $false; Highest = '' }
        @{ Case = 'is higher than every released version'; Tags = @('v1.0.0', 'v1.1.0'); Version = '1.2.0'; TagAtHead = $false; Released = $true; Highest = '' }
        @{ Case = 'is higher in numeric order (1.10.0 after 1.9.0)'; Tags = @('v1.9.0'); Version = '1.10.0'; TagAtHead = $false; Released = $true; Highest = '' }
        @{ Case = 'is the first release'; Tags = @(); Version = '1.0.0'; TagAtHead = $false; Released = $true; Highest = '' }
        @{ Case = 'follows a data release whose tag is not a version'; Tags = @('v1.0.0', 'bench-data-parking-retest'); Version = '1.0.1'; TagAtHead = $false; Released = $true; Highest = '' }
        @{ Case = 'is re-run with its tag already on this commit'; Tags = @('v1.0.0'); Version = '1.1.0'; TagAtHead = $true; Released = $true; Highest = '' }
    )
    $script:inputVersionCases = @(
        @{ InputVersion = '1.2.0'; Valid = $true }
        @{ InputVersion = ''; Valid = $false }
        @{ InputVersion = '1.2'; Valid = $false }
        @{ InputVersion = 'v1.2.0'; Valid = $false }
        @{ InputVersion = '1.2.0-beta.1'; Valid = $false }
        @{ InputVersion = '1.2.0.4'; Valid = $false }
        @{ InputVersion = 'abc'; Valid = $false }
    )
    $script:notesCases = @(
        @{ Case = 'writes the generated body when it holds a merged pull request'; Tags = @('v1.0.0'); Body = 'Merged pull request https://github.com/o/r/pull/7'; GhExit = 0; Valid = $true; CheckPrev = $true }
        @{ Case = 'blocks when the body holds no merged pull request'; Tags = @('v1.0.0'); Body = '**Full Changelog**: https://github.com/o/r/compare/v1.0.0...v1.1.0'; GhExit = 0; Valid = $false; CheckPrev = $false; ErrorMatch = 'The generated notes hold no merged pull request' }
        @{ Case = 'generates without a previous tag when none exists'; Tags = @(); Body = 'First release https://github.com/o/r/pull/7'; GhExit = 0; Valid = $true; CheckPrev = $false; SingleCommit = $false }
        @{ Case = 'generates from the root commit when the tag sits on the only commit'; Tags = @('v1.0.0'); Body = 'Root release https://github.com/o/r/pull/7'; GhExit = 0; Valid = $true; CheckPrev = $false; SingleCommit = $true }
        @{ Case = 'fails when the generate-notes call fails, even with a pull link in the body'; Tags = @('v1.0.0'); Body = 'Merged pull request https://github.com/o/r/pull/7'; GhExit = 1; Valid = $false; CheckPrev = $false; SingleCommit = $false }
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
        param([string[]]$Tags, [string]$Version, [bool]$TagAtHead)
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
            if ($TagAtHead) { git tag "v$Version" }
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
    function Invoke-VersionInput {
        param([string]$InputVersion)
        $envFile = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType File -Path $envFile -Force | Out-Null
        $saved = @{ INPUT_VERSION = $env:INPUT_VERSION; TAG_PREFIX = $env:TAG_PREFIX; GITHUB_ENV = $env:GITHUB_ENV }
        Push-Location $TestDrive
        try {
            $env:INPUT_VERSION = $InputVersion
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

    function Invoke-NotesGate {
        param([string[]]$Tags, [string]$Body, [int]$GhExit, [switch]$SingleCommit)
        $repo = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $repo | Out-Null
        $notesFile = (Join-Path $repo 'notes.md') -replace '\\', '/'
        $argsFile = (Join-Path $repo 'gh-args.txt') -replace '\\', '/'
        $saved = @{ VERSION = $env:VERSION; TAG = $env:TAG; TAG_PREFIX = $env:TAG_PREFIX; GITHUB_SHA = $env:GITHUB_SHA; GITHUB_REPOSITORY = $env:GITHUB_REPOSITORY; NOTES = $env:NOTES; BODY_TEXT = $env:BODY_TEXT; GH_ARGS_FILE = $env:GH_ARGS_FILE; GH_EXIT = $env:GH_EXIT; GIT_CONFIG_GLOBAL = $env:GIT_CONFIG_GLOBAL }
        Push-Location $repo
        try {
            $env:GIT_CONFIG_GLOBAL = Join-Path $TestDrive 'empty.gitconfig'
            New-Item -ItemType File -Path $env:GIT_CONFIG_GLOBAL -Force | Out-Null
            git -c init.defaultBranch=main init -q
            git -c user.name=test -c user.email=test@example.com commit -q --allow-empty -m first
            foreach ($tag in $Tags) { git tag $tag }
            if (-not $SingleCommit) { git -c user.name=test -c user.email=test@example.com commit -q --allow-empty -m second }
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
            $scriptFile = Join-Path $repo 'notes.sh'
            $text = 'gh() { printf ''%s\n'' "$@" >> "$GH_ARGS_FILE"; printf ''%s'' "$BODY_TEXT"; return $GH_EXIT; }' + "`n" + (Get-StepRunScript 'Generate release notes from merged pull requests') + "`n"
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
        $result = Invoke-VersionCheck -Tags $Tags -Version $Version -TagAtHead $TagAtHead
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

Describe 'release job: the version input' {
    It 'accepts only a plain X.Y.Z version, got <InputVersion>' -ForEach $inputVersionCases {
        $result = Invoke-VersionInput -InputVersion $InputVersion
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
        $result = Invoke-NotesGate -Tags $Tags -Body $Body -GhExit $GhExit -SingleCommit:$SingleCommit
        if ($Valid) {
            $result.ExitCode | Should -Be 0 -Because $result.Output
            $result.Notes | Should -Be $Body
            $result.Recorded | Should -Contain 'repos/o/r/releases/generate-notes'
            $result.Recorded | Should -Contain 'tag_name=v1.1.0'
            $result.Recorded | Should -Contain "target_commitish=$($result.Head)"
            if ($CheckPrev) { $result.Recorded | Should -Contain 'previous_tag_name=v1.0.0' }
            else { $result.Recorded | Should -Not -Contain 'previous_tag_name=v1.0.0' }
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
