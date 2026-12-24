<#
.SYNOPSIS
  Clean finished GitHub Actions runs older than seven days (MyHR/MEHR: 90 days) across musikfed repos.
.DESCRIPTION
  Deletes only finished runs (including their run logs/artifacts) and optionally
  caches unused for 14 days. Never deletes source code, workflow YAML, Git
  branches, commits or GitHub Releases.
  The default -Scope Self works with the workflow GITHUB_TOKEN. -Scope All
  needs a fine-grained token with Actions:write on all selected repositories.
.EXAMPLE
  ./Manage-GitHub-Actions.ps1 -Scope Self -Repository musikfed/muzikfed -DryRun
.EXAMPLE
  ./Manage-GitHub-Actions.ps1 -Scope All -CleanUnusedCaches
#>
[CmdletBinding()]
param(
  [ValidateSet('Self','All')][string]$Scope = 'Self',
  [ValidateRange(1,720)][int]$OlderThanHours = 168,
  [ValidateRange(1,365)][int]$UnusedCacheDays = 14,
  [ValidateRange(1,10000)][int]$MaxDeletes = 60,
  [ValidateRange(1,50)][int]$MaxErrors = 5,
  [ValidatePattern('^[A-Za-z0-9-]+$')][string]$Owner = 'musikfed',
  [string]$Repository = $env:GITHUB_REPOSITORY,
  [switch]$CleanUnusedCaches,
  [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
  throw 'GitHub CLI (gh) is required: https://cli.github.com/'
}
function Get-SafeStatus {
  param($Output)
  $message = ($Output | ForEach-Object { $_.ToString() }) -join ' '
  if ($message -match 'HTTP\s+(\d{3})') { return "HTTP $($Matches[1])" }
  if ($message -match 'Resource not accessible|permission|forbidden') { return 'PERMISSION_DENIED' }
  if ($message -match 'rate limit') { return 'RATE_LIMITED' }
  return 'API_ERROR'
}
function Get-ApiLines {
  param([string]$Endpoint, [string]$Query)
  $lines = @(& gh api --paginate $Endpoint --jq $Query 2>&1)
  if ($LASTEXITCODE -ne 0) {
    throw "GitHub API read failed: $(Get-SafeStatus $lines)"
  }
  return $lines
}
function Remove-ApiItem {
  param([string]$Endpoint)
  $response = @(& gh api -X DELETE $Endpoint --silent 2>&1)
  if ($LASTEXITCODE -ne 0) {
    throw "GitHub API deletion failed: $(Get-SafeStatus $response)"
  }
  Start-Sleep -Milliseconds 350
}
if ($Scope -eq 'Self') {
  if (-not $Repository -or $Repository -notmatch ('^' + [regex]::Escape($Owner) + '/[A-Za-z0-9_.-]+$')) {
    throw 'Self mode needs -Repository musikfed/NAME or GITHUB_REPOSITORY.'
  }
  $repos = @($Repository)
} else {
  $repos = @(Get-ApiLines -Endpoint 'user/repos?affiliation=owner&per_page=100' -Query '.[] | select(.archived == false) | .full_name' | Where-Object { $_ -like "$Owner/*" } | Sort-Object -Unique)
  if ($repos.Count -eq 0) {
    throw 'No repositories found. Check token permissions (Actions: write) and scope.'
  }
}
$cutoff = (Get-Date).ToUniversalTime().AddHours(-$OlderThanHours)
$cacheCutoff = (Get-Date).ToUniversalTime().AddDays(-$UnusedCacheDays)
Write-Host "Housekeeping scope: $Scope; repositories: $($repos.Count); dry-run: $([bool]$DryRun)"
Write-Host "Finished runs last updated before UTC $($cutoff.ToString('u')) will be deleted (MyHR and MEHR use at least 90 days)."
if ($CleanUnusedCaches) { Write-Host "Caches last accessed before UTC $($cacheCutoff.ToString('u')) will be deleted." }
$foundRuns = 0
$deletedRuns = 0
$foundCaches = 0
$deletedCaches = 0
$errors = 0
$attempts = 0
$scanned = 0
$queues = [System.Collections.Generic.List[object]]::new()

function Get-OldIds {
  param([object[]]$Rows, [datetime]$Before)
  $eligible = foreach ($row in $Rows) {
    $parts = $row -split '\t'
    if ($parts.Count -lt 2 -or $parts[0] -notmatch '^\d+$') { continue }
    try { $stamp = [DateTimeOffset]::Parse($parts[1]).UtcDateTime }
    catch { continue }
    if ($stamp -lt $Before) { [pscustomobject]@{ Id = $parts[0]; Stamp = $stamp } }
  }
  $eligible | Sort-Object Stamp | ForEach-Object { $_.Id }
}

# Discover candidates in every accessible repository before spending the deletion budget.
# GitHub caps filtered run searches at 1,000 results; repeated sweeps drain the backlog.
foreach ($repo in $repos) {
  if ($errors -ge $MaxErrors) { Write-Warning 'Error limit reached; remaining repositories skipped.'; break }
  Write-Host "---- $repo ----"
  $scanned++
  $repoHours = if ($repo -ieq "$Owner/myhr" -or $repo -ieq "$Owner/mehr") { [Math]::Max($OlderThanHours, 2160) } else { $OlderThanHours }
  $repoCutoff = (Get-Date).ToUniversalTime().AddHours(-$repoHours)
  $repoCreatedFilter = [Uri]::EscapeDataString('<' + $repoCutoff.ToString('yyyy-MM-ddTHH:mm:ssZ'))
  Write-Host "Run retention for $repo : $repoHours hours"
  $items = [System.Collections.Generic.Queue[object]]::new()
  try {
    $runsEndpoint = "repos/$repo/actions/runs?status=completed&created=$repoCreatedFilter&per_page=100"
    $rows = @(Get-ApiLines -Endpoint $runsEndpoint -Query '.workflow_runs[] | [.id, .updated_at] | @tsv')
    $oldRuns = @(Get-OldIds -Rows $rows -Before $repoCutoff)
    $foundRuns += $oldRuns.Count
    Write-Host "Completed runs older than cutoff: $($oldRuns.Count)"
    foreach ($id in $oldRuns) {
      $items.Enqueue([pscustomobject]@{ Kind = 'run'; Id = $id })
    }
  } catch {
    $errors++
    Write-Warning "Skipping $repo : $($_.Exception.Message)"
    continue
  }
  if ($CleanUnusedCaches) {
    try {
      $cacheRows = @(Get-ApiLines -Endpoint "repos/$repo/actions/caches?per_page=100&sort=last_accessed_at&direction=asc" -Query '.actions_caches[] | [.id, .last_accessed_at] | @tsv')
      $oldCaches = @(Get-OldIds -Rows $cacheRows -Before $cacheCutoff)
      $foundCaches += $oldCaches.Count
      Write-Host "Unused caches older than cutoff: $($oldCaches.Count)"
      foreach ($id in $oldCaches) {
        $items.Enqueue([pscustomobject]@{ Kind = 'cache'; Id = $id })
      }
    } catch {
      $errors++
      Write-Warning "$repo : cache listing failed: $($_.Exception.Message)"
    }
  }
  if ($items.Count -gt 0) {
    $queues.Add([pscustomobject]@{ Repo = $repo; Items = $items; Blocked = $false; Removed = 0 })
  }
}

# Round robin: at most one deletion per repository in each pass.
# Rotate the starting position by workflow run number to prevent starvation
# even if the repository count eventually exceeds the global budget.
if (-not $DryRun -and $queues.Count -gt 0) {
  $rotation = 0
  [long]$sequence = 0
  if ([long]::TryParse($env:GITHUB_RUN_NUMBER, [ref]$sequence)) {
    $rotation = [int]($sequence % $queues.Count)
  }
  while ($attempts -lt $MaxDeletes -and $errors -lt $MaxErrors) {
    $didWork = $false
    for ($i = 0; $i -lt $queues.Count; $i++) {
      if ($attempts -ge $MaxDeletes -or $errors -ge $MaxErrors) { break }
      $q = $queues[($rotation + $i) % $queues.Count]
      if ($q.Blocked -or $q.Items.Count -eq 0) { continue }
      $didWork = $true
      $item = $q.Items.Dequeue()
      $repo = $q.Repo
      $kindPath = if ($item.Kind -eq 'run') { 'runs' } else { 'caches' }
      try {
        $attempts++
        Remove-ApiItem -Endpoint "repos/$repo/actions/$kindPath/$($item.Id)"
        if ($item.Kind -eq 'run') { $deletedRuns++ } else { $deletedCaches++ }
        $q.Removed++
      } catch {
        $errors++
        $q.Blocked = $true
        Write-Warning "$repo : $($_.Exception.Message); skipping remaining deletions in this repository."
      }
    }
    if (-not $didWork) { break }
  }
  if ($errors -ge $MaxErrors) { Write-Warning 'Error limit reached; deletion stopped.' }
  if ($attempts -ge $MaxDeletes) { Write-Warning "Limit of $MaxDeletes delete attempts reached; remaining history will be handled in later sweeps." }
  foreach ($q in $queues) {
    Write-Host "RESULT: $($q.Repo) deleted=$($q.Removed); candidates remaining=$($q.Items.Count); blocked=$($q.Blocked)"
  }
}
Write-Host "SUMMARY: repositories scanned=$scanned/$($repos.Count); runs found=$foundRuns, runs deleted=$deletedRuns; caches found=$foundCaches, caches deleted=$deletedCaches; errors=$errors; delete attempts=$attempts"
if ($DryRun) { Write-Host 'PREVIEW ONLY. No items deleted.' }
if ($errors -gt 0) { exit 1 }
