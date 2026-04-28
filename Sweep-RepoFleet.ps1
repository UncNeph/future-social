Param(
    [string[]]$Owners = @("your-user"),
    [string[]]$Repos = @(),
    [switch]$IncludePrivate,
    [switch]$IncludeForks,
    [switch]$IncludeArchived,
    [string[]]$IncludePatterns = @("*"),
    [string[]]$ExcludePatterns = @(),
    [string[]]$LanguageAllowlist = @(),
    [string]$BranchPrefix = "chore/health-sweep",
    [string[]]$Reviewers = @("reviewer1","reviewer2"),
    [string[]]$Labels = @("maintenance","automated","health-sweep"),
    [int]$MaxParallel = 4,
    [switch]$DryRun,
    [switch]$SetupCI = $true,
    [switch]$SetupDependabot = $true,
    [switch]$SetupCodeQL = $true,
    [switch]$SetupPreCommit = $true,
    [switch]$UseDependabot = $true,
    [switch]$CleanOldBranches = $true,
    [switch]$CreatePR = $true,
    [switch]$Push = $true,
    [switch]$ConventionalCommits = $true,
    [switch]$SignCommits,
    [string]$ReportPath = (Join-Path (Get-Location) 'repo-sweep'),
    [int]$TimeoutPerRepoMinutes = 30
)

$ErrorActionPreference = 'Stop'

function Write-Log { param([string]$msg) Write-Output "[$(Get-Date -Format o)] $msg" }

function Check-Prereq {
    $tools = 'git','gh','python','ruff','pytest','mypy'
    foreach ($t in $tools) {
        if (-not (Get-Command $t -ErrorAction SilentlyContinue)) {
            Write-Log "Missing tool $t"; if (-not $AutoInstall) { continue } }
    }
}

function Get-Repos {
    if ($Repos.Count -gt 0) { return $Repos }
    $all = @()
    foreach ($owner in $Owners) {
        $visibility = if ($IncludePrivate) { 'all' } else { 'public' }
        $json = gh repo list $owner --json nameWithOwner,isPrivate,isFork,isArchived --limit 1000 --visibility $visibility | ConvertFrom-Json
        foreach ($r in $json) {
            if ((-not $IncludeForks) -and $r.isFork) { continue }
            if ((-not $IncludeArchived) -and $r.isArchived) { continue }
            $all += $r.nameWithOwner
        }
    }
    return $all
}

function Detect-Languages($path) {
    $langs = @()
    if (Test-Path (Join-Path $path 'package.json')) { $langs += 'Node' }
    if (Get-ChildItem -Path $path -Filter '*.py' -Recurse | Test-Path) { $langs += 'Python' }
    if (Test-Path (Join-Path $path 'go.mod')) { $langs += 'Go' }
    if (Test-Path (Join-Path $path 'Cargo.toml')) { $langs += 'Rust' }
    if (Get-ChildItem -Path $path -Recurse -Include '*.csproj','*.sln') { $langs += 'DotNet' }
    if (Test-Path (Join-Path $path 'pom.xml') -or Test-Path (Join-Path $path 'build.gradle')) { $langs += 'Java' }
    return $langs
}

function Run-Commands($cmds, $cwd) {
    $result = @{ExitCode=0;Output=@()}
    foreach ($c in $cmds) {
        Write-Log "Running $c"
        $proc = Start-Process bash -ArgumentList "-lc", $c -WorkingDirectory $cwd -PassThru -WindowStyle Hidden
        if (-not $proc.WaitForExit($TimeoutPerRepoMinutes*60*1000)) { $proc.Kill(); $result.ExitCode = 1; break }
        $stdout = $proc.StandardOutput.ReadToEnd(); $stderr = $proc.StandardError.ReadToEnd()
        $result.Output += $stdout,$stderr
        if ($proc.ExitCode -ne 0) { $result.ExitCode = $proc.ExitCode; break }
    }
    return $result
}

function Process-Repo {
    param($repo)
    $tmp = Join-Path $env:TEMP ([System.IO.Path]::GetRandomFileName())
    git clone --depth 1 "https://github.com/$repo" $tmp | Out-Null
    Set-Location $tmp
    $default = (gh repo view $repo --json defaultBranchRef | ConvertFrom-Json).defaultBranchRef.name
    git checkout -b "$BranchPrefix-$(Get-Date -Format yyyyMMdd)" origin/$default

    $langs = Detect-Languages $tmp
    $report = @("# Report for $repo","","Languages: $($langs -join ', ')")

    if ($langs -contains 'Python') {
        $cmds = @(
            'python -m pip install -U pip',
            'if [ -f requirements.txt ]; then pip install -r requirements.txt; fi',
            'ruff check .',
            'pytest -q',
            'mypy --strict .'
        )
        $result = Run-Commands $cmds $tmp
        $report += "Python checks exit code: $($result.ExitCode)"
    }

    if ($SetupCI) {
        New-Item -ItemType Directory -Force -Path (Join-Path $tmp '.github/workflows') | Out-Null
        Copy-Item (Join-Path $PSScriptRoot '.github/workflows/ci.yml') (Join-Path $tmp '.github/workflows/ci.yml') -Force
    }
    if ($SetupDependabot) {
        New-Item -ItemType Directory -Force -Path (Join-Path $tmp '.github') | Out-Null
        Copy-Item (Join-Path $PSScriptRoot '.github/dependabot.yml') (Join-Path $tmp '.github/dependabot.yml') -Force
    }
    if ($SetupPreCommit) {
        Copy-Item (Join-Path $PSScriptRoot '.pre-commit-config.yaml') (Join-Path $tmp '.pre-commit-config.yaml') -Force
    }
    $reportPath = Join-Path $tmp 'REPORT.md'
    $report | Set-Content $reportPath
    git status --short
    if (-not $DryRun) {
        git add .
        if ($SignCommits) { git config commit.gpgsign true }
        git commit -m "chore: health sweep" --no-verify
        if ($Push) { git push origin HEAD }
        if ($CreatePR) {
            gh pr create -B $default -t "Repo health sweep $(Get-Date -Format yyyy-MM-dd)" -b "Automated sweep" --label $Labels --reviewer $Reviewers
            gh pr comment --body (Get-Content $reportPath -Raw)
        }
    }
    Set-Location $PSScriptRoot
    Remove-Item $tmp -Recurse -Force
}

New-Item -ItemType Directory -Force -Path $ReportPath | Out-Null
$repos = Get-Repos
Write-Log "Processing $($repos.Count) repositories"
$repoResults = foreach -parallel ($r in $repos) -ThrottleLimit $MaxParallel { Process-Repo $r }

if ($repoResults | Where-Object { $_.ExitCode -ne 0 }) { exit 1 }
