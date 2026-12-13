# Bootstrap-Lite V1: deterministic complexity/risk gate and lazy bootstrap planner.
[CmdletBinding()]
param(
    [ValidateSet('Plan')][string]$Action = 'Plan',
    [string]$TaskId = '',
    [Parameter(Mandatory = $true)][string]$TaskSummary,
    [Parameter(Mandatory = $true)][string]$ProjectPath,
    [ValidateSet('L1','L2','L3','L3_STAGE','INFRA','L4')][string]$RiskLevel = 'L1',
    [string[]]$ExplicitPaths = @(),
    [string[]]$TargetModules = @(),
    [string]$CurrentProvider = '',
    [string]$CurrentModel = '',
    [switch]$RuntimeIdentityVerified,
    [switch]$RequireProjectMemory,
    [string]$GovernanceCheckpoint = '',
    [string]$OutputPath = '',
    [string]$ExecutorRoot = '',
    [int]$StateTtlMinutes = 480
)

$ErrorActionPreference = 'Stop'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Definition }
if (-not $ExecutorRoot) { $ExecutorRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $scriptDir)) }
$ExecutorRoot = [IO.Path]::GetFullPath($ExecutorRoot)
$projectRoot = [IO.Path]::GetFullPath($ProjectPath).TrimEnd('\')
if (-not (Test-Path -LiteralPath $projectRoot -PathType Container)) { throw "PROJECT-ROOT-NOT-FOUND: $projectRoot" }

function Get-Sha256([string]$Value) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Value))).Replace('-','').ToLowerInvariant()) }
    finally { $sha.Dispose() }
}
function Add-Unique([Collections.ArrayList]$List, [string[]]$Values) {
    foreach ($value in $Values) { if ($value -and -not $List.Contains($value)) { [void]$List.Add($value) } }
}

$summary = $TaskSummary.Trim()
$lower = $summary.ToLowerInvariant()
$pathCount = @($ExplicitPaths | Where-Object { $_ }).Count
$moduleCount = @($TargetModules | Where-Object { $_ }).Count
$c3 = $lower -match '(complete application|full application|architecture change|major migration|long-running|whole project|\u5b8c\u6574\u5e94\u7528|\u5b8c\u6574\u9879\u76ee|\u67b6\u6784\u53d8\u66f4|\u91cd\u5927\u8fc1\u79fb|\u957f\u671f\u5f00\u53d1)'
$c2 = $lower -match '(feature stage|stage delivery|multiple modules|multiple pages|coordinated.+qa|\u9636\u6bb5\u4ea4\u4ed8|\u591a\u4e2a\u6a21\u5757|\u591a\u6a21\u5757|\u591a\u4e2a\u9875\u9762)'
$c1 = $lower -match '(feature|bug|diagnos|implementation|\u666e\u901a\u529f\u80fd|\u4fee\u590d|\u6392\u9519|\u5b9e\u73b0)'
$micro = $pathCount -gt 0 -and $pathCount -le 3 -and $moduleCount -le 1 -and $lower -match '(text|copy|css|style|config|test correction|typo|\u6587\u672c|\u6587\u6848|\u6837\u5f0f|\u914d\u7f6e|\u9519\u522b\u5b57)'
if ($c3 -or $moduleCount -ge 5) { $complexity = 'C3' }
elseif ($c2 -or $moduleCount -ge 2 -or $pathCount -ge 8) { $complexity = 'C2' }
elseif ($micro -and -not $c1) { $complexity = 'C0' }
elseif ($c1 -or $pathCount -ge 2 -or $moduleCount -eq 1) { $complexity = 'C1' }
elseif ($pathCount -eq 1) { $complexity = 'C0' }
else { $complexity = 'C1' }

$reasons = New-Object Collections.ArrayList
[void]$reasons.Add("explicit_path_count=$pathCount")
[void]$reasons.Add("target_module_count=$moduleCount")
if ($c3) { [void]$reasons.Add('project_scope_signal') }
elseif ($c2) { [void]$reasons.Add('stage_scope_signal') }
elseif ($micro) { [void]$reasons.Add('explicit_micro_change_signal') }
else { [void]$reasons.Add('bounded_default_signal') }
$confidence = if ($c3 -or $c2 -or $micro) { 0.95 } elseif ($pathCount -gt 0 -or $moduleCount -gt 0) { 0.85 } else { 0.65 }

# Risk is independent. Cheap deterministic safety signals may only raise risk, never lower it.
$strictRiskPattern = '(credential|secret|api key|token|password|payment|production|security|data migration|destructive|irreversible|delete data|\u51ed\u636e|\u5bc6\u94a5|\u5bc6\u7801|\u652f\u4ed8|\u4ed8\u6b3e|\u751f\u4ea7|\u5b89\u5168|\u6570\u636e\u8fc1\u79fb|\u4e0d\u53ef\u9006|\u5220\u9664\u6570\u636e)'
$ownerOnlyPattern = '(owner-only|owner decision|\u8001\u677f\u51b3\u5b9a|\u4ec5\u8001\u677f)'
$effectiveRisk = $RiskLevel
if ($lower -match $strictRiskPattern -or $lower -match $ownerOnlyPattern) { $effectiveRisk = 'L4' }
$ownerReview = $effectiveRisk -eq 'L4'

$selected = New-Object Collections.ArrayList
$optional = New-Object Collections.ArrayList
Add-Unique $selected @('safety-risk-gate','developer','focused-tests','minimal-evidence-record')
switch ($complexity) {
    'C0' { Add-Unique $selected @('lightweight-budget','explicit-target-context'); Add-Unique $optional @('model-router') }
    'C1' { Add-Unique $selected @('lightweight-budget','targeted-context'); Add-Unique $optional @('model-router','memory-compressor') }
    'C2' { Add-Unique $selected @('budget-guard','context-selector','runtime-validation','qa','stage-acceptance','checkpoint'); Add-Unique $optional @('model-router','memory-compressor') }
    'C3' { Add-Unique $selected @('budget-guard','context-selector','model-router','project-planning','qa','product-acceptance','checkpoint','memory-compressor','handoff'); Add-Unique $optional @('specialist-roles') }
}
if (-not $RuntimeIdentityVerified -and $complexity -in @('C0','C1')) { Add-Unique $selected @('runtime-validation') }
if ($ownerReview) { Add-Unique $selected @('budget-guard','context-selector','model-router','owner-approval','strict-governance'); $optional.Remove('model-router') }

$memoryRequired = $RequireProjectMemory -or $complexity -in @('C2','C3') -or $ownerReview
if ($memoryRequired) { Add-Unique $selected @('project-memory') }

# Planning neither initializes memory nor reuses an earlier task's capabilities.
$fingerprint = Get-Sha256 (ConvertTo-Json -Compress -InputObject @(
    $TaskId, $projectRoot, $summary, $CurrentProvider, $CurrentModel, $RuntimeIdentityVerified.IsPresent,
    $GovernanceCheckpoint, $complexity, $effectiveRisk, @($ExplicitPaths), @($TargetModules), @($selected)
))
$started = @($selected)
$allCapabilities = @('safety-risk-gate','lightweight-budget','budget-guard','explicit-target-context','targeted-context','context-selector','runtime-validation','model-router','project-memory','developer','focused-tests','qa','stage-acceptance','project-planning','product-acceptance','checkpoint','memory-compressor','handoff','specialist-roles','owner-approval','strict-governance','minimal-evidence-record')
$skipped = @($allCapabilities | Where-Object { $_ -notin $started })
$legacyCount = 11

$result = [ordered]@{
    schema_version = 1
    task_id = if ($TaskId) { $TaskId } else { $null }
    project_path = $projectRoot
    complexity_level = $complexity
    confidence = $confidence
    reasons = @($reasons)
    risk_level = $effectiveRisk
    required_bootstrap_capabilities = @($selected)
    optional_capabilities = @($optional)
    owner_review_required = $ownerReview
    created_at = (Get-Date).ToUniversalTime().ToString('o')
    selected_capabilities = @($started)
    skipped_capabilities = $skipped
    project_memory_initialized = $false
    state_reused = $false
    bootstrap_plan_id = $fingerprint
    reason = "Applied deterministic $complexity bootstrap profile with independent $effectiveRisk risk gate."
    instrumentation = [ordered]@{ planned_governance_action_count = @($started).Count; legacy_full_bootstrap_capability_count = $legacyCount; broad_repository_scan = $false }
}

$json = $result | ConvertTo-Json -Depth 10
if ($OutputPath) {
    $parent = Split-Path -Parent ([IO.Path]::GetFullPath($OutputPath)); if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    [IO.File]::WriteAllText([IO.Path]::GetFullPath($OutputPath), $json, $Utf8NoBom)
}
Write-Output $json
