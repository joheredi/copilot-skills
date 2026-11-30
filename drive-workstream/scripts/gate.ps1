<#
.SYNOPSIS
  Verifies the drive-workstream merge gate for one PR in a single call.

.DESCRIPTION
  Checks the PR's current head SHA against all four gate conditions:
    1. every required status check concluded success on the head
    2. the reviewer's latest review is APPROVED on the head
    3. zero unresolved review threads
    4. mergeStateStatus is CLEAN
  Required checks come from the base branch's rulesets unless -RequiredChecks is passed.
  Prints one JSON object and exits 0 only when the gate passes; MERGE_WITH shows
  the exact merge command, pinned to the verified head.

.EXAMPLE
  pwsh scripts/gate.ps1 -Repo maneman/copal -Pr 2086
#>
param(
  [Parameter(Mandatory)] [string] $Repo,
  [Parameter(Mandatory)] [int] $Pr,
  [string] $Reviewer = 'copilot-pull-request-reviewer',
  [string[]] $RequiredChecks
)
$ErrorActionPreference = 'Stop'
$owner, $name = $Repo.Split('/')

$query = @'
query($owner:String!, $name:String!, $pr:Int!) {
  repository(owner:$owner, name:$name) {
    pullRequest(number:$pr) {
      state baseRefName headRefOid mergeStateStatus
      reviews(last:50) { nodes { author { login } state body submittedAt commit { oid } } }
      reviewThreads(first:100) { nodes { isResolved } }
    }
  }
}
'@
$p = (gh api graphql -f query=$query -F owner=$owner -F name=$name -F pr=$Pr | ConvertFrom-Json).data.repository.pullRequest
$head = $p.headRefOid

if (-not $RequiredChecks) {
  $rules = gh api "repos/$Repo/rules/branches/$($p.baseRefName)" | ConvertFrom-Json
  $RequiredChecks = @($rules | Where-Object type -eq 'required_status_checks' |
    ForEach-Object { $_.parameters.required_status_checks.context }) | Select-Object -Unique
}

$runs = (gh api "repos/$Repo/commits/$head/check-runs?per_page=100" | ConvertFrom-Json).check_runs
$statuses = (gh api "repos/$Repo/commits/$head/status" | ConvertFrom-Json).statuses
$checks = foreach ($c in $RequiredChecks) {
  $conclusions = @($runs | Where-Object name -eq $c | ForEach-Object { if ($_.status -eq 'completed') { $_.conclusion } else { $_.status } }) +
                 @($statuses | Where-Object context -eq $c | ForEach-Object state)
  # A cancelled duplicate is fine when another run of the same check succeeded.
  $result = if ($conclusions -contains 'success') { 'success' } elseif ($conclusions) { $conclusions[0] } else { 'missing' }
  [pscustomobject]@{ name = $c; result = $result }
}

$review = $p.reviews.nodes | Where-Object { $_.author.login -eq $Reviewer } | Select-Object -Last 1
$unresolved = @($p.reviewThreads.nodes | Where-Object { -not $_.isResolved }).Count

$failures = @()
if ($p.state -ne 'OPEN') { $failures += "state=$($p.state)" }
$checks | Where-Object result -ne 'success' | ForEach-Object { $failures += "check '$($_.name)'=$($_.result)" }
if (-not $review) { $failures += 'no review from reviewer' }
elseif ($review.state -ne 'APPROVED') { $failures += "review=$($review.state)" }
elseif ($review.commit.oid -ne $head) { $failures += 'approval is on an older head' }
if ($unresolved -gt 0) { $failures += "unresolved_threads=$unresolved" }
if ($p.mergeStateStatus -ne 'CLEAN') { $failures += "mergeState=$($p.mergeStateStatus)" }

$pass = $failures.Count -eq 0
[pscustomobject]@{
  pr                 = $Pr
  head               = $head
  pass               = $pass
  failures           = $failures
  checks             = @($checks)
  review_state       = $review.state
  review_on_head     = ($review.commit.oid -eq $head)
  review_body        = if ($review.body) { $review.body.Substring(0, [Math]::Min(600, $review.body.Length)) } else { '' }
  unresolved_threads = $unresolved
  merge_state        = $p.mergeStateStatus
  MERGE_WITH         = if ($pass) { "gh pr merge $Pr -R $Repo --squash --match-head-commit $head" } else { $null }
} | ConvertTo-Json -Depth 4
exit ([int](-not $pass))
