# Canonical formal-task entry: minimal integrity -> Bootstrap-Lite -> Capability Executor.
[CmdletBinding(DefaultParameterSetName = 'Direct')]
param(
    [Parameter(ParameterSetName = 'Structured', Mandatory = $true)][string]$InputPath,
    [Parameter(ParameterSetName = 'Direct')][string]$TaskId = '',
    [Parameter(ParameterSetName = 'Direct')][string]$TaskSummary = '',
    [Parameter(ParameterSetName = 'Direct')][string]$ProjectPath = '',
    [Parameter(ParameterSetName = 'Direct')][string]$RiskLevel = '',
    [Parameter(ParameterSetName = 'Direct')][string[]]$ExplicitPaths = @(),
    [Parameter(ParameterSetName = 'Direct')][string[]]$TargetModules = @(),
    [Parameter(ParameterSetName = 'Direct')][string]$CurrentProvider = '',
    [Parameter(ParameterSetName = 'Direct')][string]$CurrentModel = '',
    [Parameter(ParameterSetName = 'Direct')][switch]$RuntimeIdentityVerified,
    [Parameter(ParameterSetName = 'Direct')][switch]$RequireProjectMemory,
    [Parameter(ParameterSetName = 'Direct')][string]$GovernanceCheckpoint = '',
    [Parameter(ParameterSetName = 'Direct')][int]$StateTtlMinutes = 480,
    [Parameter(ParameterSetName = 'Direct')][string]$CapabilityInputsPath = '',
    [Parameter(ParameterSetName = 'Direct')][ValidateSet('Source','Worktree')][string]$BindingStage = 'Source',
    [Parameter(ParameterSetName = 'Direct')][string]$ExpectedProjectRoot = '',
    [Parameter(ParameterSetName = 'Direct')][string]$ExpectedGitRoot = '',
    [Parameter(ParameterSetName = 'Direct')][string]$ExpectedSourceBranch = '',
    [Parameter(ParameterSetName = 'Direct')][string]$ExpectedSourceHead = '',
    [Parameter(ParameterSetName = 'Direct')][string]$ExpectedRepositoryIdentity = '',
    [Parameter(ParameterSetName = 'Direct')][string]$ExpectedWorktree = '',
    [Parameter(ParameterSetName = 'Direct')][string]$ExpectedBranch = '',
    [Parameter(ParameterSetName = 'Direct')][string]$AllowedBaselineHead = '',
    [switch]$DryRun,
    [string]$OutputPath = '',
    [string]$ExecutorRoot = '',
    [string]$PlannerPath = '',
    [string]$CapabilityExecutorPath = '',
    [string]$RegistryPath = ''
)

$ErrorActionPreference = 'Stop'
$Utf8NoBom = New-Object Text.UTF8Encoding($false)
$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Definition }
if (-not $ExecutorRoot) { $ExecutorRoot = Split-Path -Parent $scriptDir }

function Get-ObjectValue($Object, [string]$Name, $Default = $null) {
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $Default }
    return $property.Value
}
function ConvertTo-StringList($Value) {
    $items = New-Object Collections.ArrayList
    foreach ($item in @($Value)) {
        foreach ($piece in ([string]$item -split ',')) {
            $trimmed = $piece.Trim()
            if ($trimmed -and -not $items.Contains($trimmed)) { [void]$items.Add($trimmed) }
        }
    }
    return @($items)
}
function Get-EntryMode([string]$Complexity, [string]$Risk) {
    if ($Risk -eq 'L4') { return 'strict-governance' }
    switch ($Complexity) {
        'C0' { return 'lightweight' }
        'C1' { return 'targeted' }
        'C2' { return 'stage-governance' }
        'C3' { return 'full-governance' }
        default { return 'safe-stop' }
    }
}
function Write-EntryResult($Result) {
    $json = $Result | ConvertTo-Json -Depth 30
    if ($OutputPath -and -not $script:SuppressOutputWrite) {
        $fullOutput = [IO.Path]::GetFullPath($OutputPath)
        $parent = Split-Path -Parent $fullOutput
        if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        [IO.File]::WriteAllText($fullOutput, $json, $Utf8NoBom)
    }
    Write-Output $json
}
function New-SafeFailure([string]$Code, [string]$Message, [string]$KnownRisk, [string]$KnownTaskId, [string]$KnownProject, [int]$PlannerCount, [int]$ExecutorCount) {
    $strict = @('safety-risk-gate','budget-guard','context-selector','model-router','owner-approval','strict-governance')
    return [ordered]@{
        schema_version = 1
        task_id = if ($KnownTaskId) { $KnownTaskId } else { $null }
        project_path = if ($KnownProject) { $KnownProject } else { $null }
        complexity_level = 'UNKNOWN'
        risk_level = if ($KnownRisk) { $KnownRisk } else { 'UNKNOWN' }
        selected_capabilities = $strict
        skipped_capabilities = @()
        entry_mode = 'safe-stop'
        fallback_used = $true
        fallback_reason = $Code
        project_memory_required = $true
        state_reused = $false
        owner_action_required = $true
        status = 'FAILED_SAFE'
        input_mode = if ($PSCmdlet.ParameterSetName -eq 'Structured') { 'structured-json' } else { 'direct-cli' }
        bootstrap_invocation_count = $PlannerCount
        capability_executor_invocation_count = $ExecutorCount
        bootstrap_plan_id = $null
        capability_status = $null
        executed_capabilities = @()
        reused_capabilities = @()
        failure_code = $Code
        diagnostic = $Message
        broad_repository_scan = $false
        binding_stage = if ($BindingStage) { $BindingStage } else { $null }
        repository_binding_status = if ($Code -eq 'REPOSITORY_BINDING_MISMATCH') { 'BLOCKED' } elseif ($null -ne $bindingResult -and [string]$bindingResult.status -eq 'PASSED') { 'PASSED' } else { 'NOT_RUN' }
        repository_identity = if ($null -ne $bindingResult) { [string](Get-ObjectValue (Get-ObjectValue $bindingResult 'source' $null) 'repository_identity' '') } else { '' }
        created_at = (Get-Date).ToUniversalTime().ToString('o')
    }
}

$tempRoot = $null
$knownTaskId = $TaskId
$knownProject = $ProjectPath
$knownRisk = $RiskLevel
$entryResult = $null
$exitCode = 1
$plannerInvocationCount = 0
$capabilityInvocationCount = 0
$script:SuppressOutputWrite = $false

try {
    $ExecutorRoot = [IO.Path]::GetFullPath($ExecutorRoot).TrimEnd('\')
    $inputMode = if ($PSCmdlet.ParameterSetName -eq 'Structured') { 'structured-json' } else { 'direct-cli' }
    $runtimeVerified = [bool]$RuntimeIdentityVerified
    $memoryRequiredByHost = [bool]$RequireProjectMemory
    $capabilityInputs = $null

    if ($PSCmdlet.ParameterSetName -eq 'Structured') {
        if (-not (Test-Path -LiteralPath $InputPath -PathType Leaf)) { throw 'ENTRY_INPUT_NOT_FOUND' }
        $structured = Get-Content -LiteralPath $InputPath -Raw -Encoding utf8 | ConvertFrom-Json
        $allowed = @('schema_version','task_id','task_summary','project_path','risk_level','explicit_paths','target_modules','current_provider','current_model','runtime_identity_verified','require_project_memory','governance_checkpoint','state_ttl_minutes','dry_run','capability_inputs','binding_stage','expected_project_root','expected_git_root','expected_source_branch','expected_source_head','expected_repository_identity','expected_worktree','expected_branch','allowed_baseline_head')
        foreach ($name in @($structured.PSObject.Properties.Name)) {
            if ($name -notin $allowed) { throw ('ENTRY_INPUT_UNKNOWN_FIELD:' + $name) }
        }
        if ([int](Get-ObjectValue $structured 'schema_version' 0) -ne 1) { throw 'ENTRY_INPUT_UNSUPPORTED_SCHEMA' }
        $TaskId = [string](Get-ObjectValue $structured 'task_id' '')
        $TaskSummary = [string](Get-ObjectValue $structured 'task_summary' '')
        $ProjectPath = [string](Get-ObjectValue $structured 'project_path' '')
        $RiskLevel = [string](Get-ObjectValue $structured 'risk_level' '')
        $ExplicitPaths = @(ConvertTo-StringList (Get-ObjectValue $structured 'explicit_paths' @()))
        $TargetModules = @(ConvertTo-StringList (Get-ObjectValue $structured 'target_modules' @()))
        $CurrentProvider = [string](Get-ObjectValue $structured 'current_provider' '')
        $CurrentModel = [string](Get-ObjectValue $structured 'current_model' '')
        $runtimeVerified = [bool](Get-ObjectValue $structured 'runtime_identity_verified' $false)
        $memoryRequiredByHost = [bool](Get-ObjectValue $structured 'require_project_memory' $false)
        $GovernanceCheckpoint = [string](Get-ObjectValue $structured 'governance_checkpoint' '')
        $StateTtlMinutes = [int](Get-ObjectValue $structured 'state_ttl_minutes' 480)
        $DryRun = [bool](Get-ObjectValue $structured 'dry_run' ([bool]$DryRun))
        $capabilityInputs = Get-ObjectValue $structured 'capability_inputs' $null
        $BindingStage = [string](Get-ObjectValue $structured 'binding_stage' 'Source')
        $ExpectedProjectRoot = [string](Get-ObjectValue $structured 'expected_project_root' '')
        $ExpectedGitRoot = [string](Get-ObjectValue $structured 'expected_git_root' '')
        $ExpectedSourceBranch = [string](Get-ObjectValue $structured 'expected_source_branch' '')
        $ExpectedSourceHead = [string](Get-ObjectValue $structured 'expected_source_head' '')
        $ExpectedRepositoryIdentity = [string](Get-ObjectValue $structured 'expected_repository_identity' '')
        $ExpectedWorktree = [string](Get-ObjectValue $structured 'expected_worktree' '')
        $ExpectedBranch = [string](Get-ObjectValue $structured 'expected_branch' '')
        $AllowedBaselineHead = [string](Get-ObjectValue $structured 'allowed_baseline_head' '')
    } else {
        $ExplicitPaths = @(ConvertTo-StringList $ExplicitPaths)
        $TargetModules = @(ConvertTo-StringList $TargetModules)
        if ($CapabilityInputsPath) {
            if (-not (Test-Path -LiteralPath $CapabilityInputsPath -PathType Leaf)) { throw 'CAPABILITY_INPUTS_NOT_FOUND' }
            $capabilityInputs = Get-Content -LiteralPath $CapabilityInputsPath -Raw -Encoding utf8 | ConvertFrom-Json
        }
    }

    $knownTaskId = $TaskId
    $knownProject = $ProjectPath
    $knownRisk = $RiskLevel
    if ($BindingStage -notin @('Source','Worktree') -or [string]::IsNullOrWhiteSpace($ExpectedProjectRoot) -or [string]::IsNullOrWhiteSpace($ExpectedGitRoot)) {
        $script:SuppressOutputWrite = $true
        throw 'REPOSITORY_BINDING_MISMATCH:BINDING_INPUTS_REQUIRED'
    }
    $bindingGate = Join-Path $ExecutorRoot 'scripts\repository-binding-gate.ps1'
    if (-not (Test-Path -LiteralPath $bindingGate -PathType Leaf)) {
        $script:SuppressOutputWrite = $true
        throw 'REPOSITORY_BINDING_MISMATCH:BINDING_GATE_MISSING'
    }
    $bindingArgs = @{
        Stage=$BindingStage; ExpectedProjectRoot=$ExpectedProjectRoot; ExpectedGitRoot=$ExpectedGitRoot
        ExpectedSourceBranch=$ExpectedSourceBranch; ExpectedSourceHead=$ExpectedSourceHead
        ExpectedRepositoryIdentity=$ExpectedRepositoryIdentity; ExpectedWorktree=$ExpectedWorktree
        ExpectedBranch=$ExpectedBranch; AllowedBaselineHead=$AllowedBaselineHead
    }
    $bindingOutput = @(& $bindingGate @bindingArgs 2>&1)
    $bindingCode = if ($null -eq $LASTEXITCODE) { 0 } else { [int]$LASTEXITCODE }
    $bindingResult = $null
    try { $bindingResult = ($bindingOutput -join "`n") | ConvertFrom-Json } catch { }
    if ($bindingCode -ne 0 -or $null -eq $bindingResult -or [string]$bindingResult.status -ne 'PASSED') {
        $script:SuppressOutputWrite = $true
        $detail = if ($null -ne $bindingResult) { [string]$bindingResult.reason } else { ($bindingOutput -join ' ') }
        throw ('REPOSITORY_BINDING_MISMATCH:' + $detail)
    }
    if ($TaskId -notmatch '^[A-Za-z0-9_-]+$' -or $TaskId -match '\.\.') { throw 'ENTRY_INVALID_TASK_ID' }
    if ([string]::IsNullOrWhiteSpace($TaskSummary)) { throw 'ENTRY_TASK_SUMMARY_REQUIRED' }
    $validRisks = @('L1','L2','L3','L3_STAGE','INFRA','L4')
    if ($RiskLevel -notin $validRisks) { throw 'ENTRY_INVALID_OR_UNKNOWN_RISK' }
    if ($StateTtlMinutes -lt 0) { throw 'ENTRY_INVALID_STATE_TTL' }
    if ([string]::IsNullOrWhiteSpace($ProjectPath)) { throw 'ENTRY_PROJECT_PATH_REQUIRED' }
    $projectRoot = [IO.Path]::GetFullPath($ProjectPath).TrimEnd('\')
    $knownProject = $projectRoot
    if (-not (Test-Path -LiteralPath $projectRoot -PathType Container)) { throw 'ENTRY_PROJECT_ROOT_NOT_FOUND' }
    $expectedExecutionRoot = if ($BindingStage -eq 'Worktree') { [IO.Path]::GetFullPath($ExpectedWorktree).TrimEnd('\') } else { [IO.Path]::GetFullPath($ExpectedProjectRoot).TrimEnd('\') }
    if (-not $projectRoot.Equals($expectedExecutionRoot, [StringComparison]::OrdinalIgnoreCase)) { throw 'REPOSITORY_BINDING_MISMATCH:PROJECT_PATH_EXECUTION_ROOT_MISMATCH' }

    if (-not $PlannerPath) { $PlannerPath = Join-Path $ExecutorRoot 'skills\bootstrap-lite\scripts\bootstrap-lite.ps1' }
    if (-not $CapabilityExecutorPath) { $CapabilityExecutorPath = Join-Path $ExecutorRoot 'skills\capability-executor\scripts\capability-executor.ps1' }
    if (-not $RegistryPath) { $RegistryPath = Join-Path $ExecutorRoot 'registry\skills.yaml' }
    $integrityFiles = @((Join-Path $ExecutorRoot 'EXECUTOR_MANIFEST.yaml'), $PlannerPath, $CapabilityExecutorPath, $RegistryPath)
    foreach ($path in $integrityFiles) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw ('ENTRY_INTEGRITY_MISSING:' + (Split-Path -Leaf $path)) }
        if ((Get-Item -LiteralPath $path).Length -le 0) { throw ('ENTRY_INTEGRITY_EMPTY:' + (Split-Path -Leaf $path)) }
    }

    $tempBase = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
    $tempRoot = Join-Path $tempBase ('Gui-Bootstrap-Entry-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tempRoot | Out-Null
    $planPath = Join-Path $tempRoot 'bootstrap-plan.json'
    $capabilityResultPath = Join-Path $tempRoot 'capability-result.json'

    $plannerArgs = @{
        Action = 'Plan'; TaskId = $TaskId; TaskSummary = $TaskSummary; ProjectPath = $projectRoot; RiskLevel = $RiskLevel
        ExplicitPaths = $ExplicitPaths; TargetModules = $TargetModules; CurrentProvider = $CurrentProvider; CurrentModel = $CurrentModel
        RuntimeIdentityVerified = $runtimeVerified; RequireProjectMemory = $memoryRequiredByHost; GovernanceCheckpoint = $GovernanceCheckpoint
        OutputPath = $planPath; ExecutorRoot = $ExecutorRoot; StateTtlMinutes = $StateTtlMinutes
    }
    $plannerInvocationCount++
    $plannerOutput = @(& $PlannerPath @plannerArgs 2>&1)
    if (-not (Test-Path -LiteralPath $planPath -PathType Leaf)) { throw 'BOOTSTRAP_LITE_DID_NOT_WRITE_PLAN' }
    try { $plan = Get-Content -LiteralPath $planPath -Raw -Encoding utf8 | ConvertFrom-Json } catch { throw 'BOOTSTRAP_LITE_INVALID_JSON' }

    foreach ($required in @('schema_version','task_id','project_path','complexity_level','risk_level','selected_capabilities','skipped_capabilities','state_reused')) {
        if ($null -eq $plan.PSObject.Properties[$required]) { throw ('BOOTSTRAP_LITE_INVALID_MISSING:' + $required) }
    }
    if ([int]$plan.schema_version -ne 1) { throw 'BOOTSTRAP_LITE_UNSUPPORTED_SCHEMA' }
    if ([string]$plan.task_id -ne $TaskId) { throw 'BOOTSTRAP_LITE_TASK_ID_MISMATCH' }
    if (-not ([IO.Path]::GetFullPath([string]$plan.project_path).TrimEnd('\').Equals($projectRoot, [StringComparison]::OrdinalIgnoreCase))) { throw 'BOOTSTRAP_LITE_PROJECT_PATH_MISMATCH' }
    if ([string]$plan.complexity_level -notin @('C0','C1','C2','C3')) { throw 'BOOTSTRAP_LITE_UNKNOWN_COMPLEXITY' }
    if ([string]$plan.risk_level -notin $validRisks) { throw 'BOOTSTRAP_LITE_UNKNOWN_RISK' }
    if ([string]$plan.risk_level -ne $RiskLevel -and [string]$plan.risk_level -ne 'L4') { throw 'BOOTSTRAP_LITE_RISK_DOWNGRADE_OR_MISMATCH' }
    if ($plan.selected_capabilities -is [string] -or $plan.skipped_capabilities -is [string]) { throw 'BOOTSTRAP_LITE_CAPABILITIES_NOT_ARRAYS' }
    $selected = @($plan.selected_capabilities | ForEach-Object { [string]$_ } | Where-Object { $_ })
    $skipped = @($plan.skipped_capabilities | ForEach-Object { [string]$_ } | Where-Object { $_ })
    if ($selected.Count -eq 0) { throw 'BOOTSTRAP_LITE_EMPTY_SELECTION' }
    if (@($selected | Group-Object | Where-Object Count -gt 1).Count -gt 0) { throw 'BOOTSTRAP_LITE_DUPLICATE_SELECTION' }
    if (@($selected | Where-Object { $_ -in $skipped }).Count -gt 0) { throw 'BOOTSTRAP_LITE_SELECTED_SKIPPED_OVERLAP' }
    if ([string]$plan.risk_level -eq 'L4') {
        $missingStrict = @('budget-guard','context-selector','model-router','owner-approval','strict-governance') | Where-Object { $_ -notin $selected }
        if (@($missingStrict).Count -gt 0 -or -not [bool](Get-ObjectValue $plan 'owner_review_required' $false)) { throw 'BOOTSTRAP_LITE_L4_STRICT_GOVERNANCE_MISSING' }
    }
    if ($null -ne $capabilityInputs) { $plan | Add-Member -NotePropertyName capability_inputs -NotePropertyValue $capabilityInputs -Force }
    [IO.File]::WriteAllText($planPath, ($plan | ConvertTo-Json -Depth 30), $Utf8NoBom)

    $executorArgs = @{ PlanPath = $planPath; OutputPath = $capabilityResultPath; RegistryPath = $RegistryPath; ExecutorRoot = $ExecutorRoot; DryRun = [bool]$DryRun }
    $capabilityInvocationCount++
    $capabilityOutput = @(& $CapabilityExecutorPath @executorArgs 2>&1)
    $capabilityCode = if ($null -eq $LASTEXITCODE) { 0 } else { [int]$LASTEXITCODE }
    if (-not (Test-Path -LiteralPath $capabilityResultPath -PathType Leaf)) { throw 'CAPABILITY_EXECUTOR_DID_NOT_WRITE_RESULT' }
    try { $capabilityResult = Get-Content -LiteralPath $capabilityResultPath -Raw -Encoding utf8 | ConvertFrom-Json } catch { throw 'CAPABILITY_EXECUTOR_INVALID_JSON' }

    $ownerRequired = [bool](Get-ObjectValue $plan 'owner_review_required' $false) -or [bool](Get-ObjectValue $capabilityResult 'owner_action_required' $false)
    $capabilityStatus = [string](Get-ObjectValue $capabilityResult 'status' 'FAILED')
    if ($capabilityCode -ne 0 -or $capabilityStatus -eq 'FAILED') { $status = 'FAILED_SAFE'; $exitCode = 1 }
    elseif ($ownerRequired) { $status = 'OWNER_ACTION_REQUIRED'; $exitCode = 10 }
    elseif ($capabilityStatus -eq 'DRY_RUN') { $status = 'DRY_RUN'; $exitCode = 0 }
    else { $status = 'SUCCEEDED'; $exitCode = 0 }

    $entryResult = [ordered]@{
        schema_version = 1
        task_id = $TaskId
        project_path = $projectRoot
        complexity_level = [string]$plan.complexity_level
        risk_level = [string]$plan.risk_level
        selected_capabilities = $selected
        skipped_capabilities = $skipped
        entry_mode = Get-EntryMode ([string]$plan.complexity_level) ([string]$plan.risk_level)
        fallback_used = $false
        fallback_reason = $null
        project_memory_required = ('project-memory' -in $selected) -or [bool](Get-ObjectValue $plan 'project_memory_initialized' $false)
        state_reused = [bool]$plan.state_reused
        owner_action_required = $ownerRequired
        status = $status
        input_mode = $inputMode
        bootstrap_invocation_count = $plannerInvocationCount
        capability_executor_invocation_count = $capabilityInvocationCount
        bootstrap_plan_id = [string](Get-ObjectValue $plan 'bootstrap_plan_id' '')
        capability_status = $capabilityStatus
        executed_capabilities = @(Get-ObjectValue $capabilityResult 'executed_capabilities' @())
        reused_capabilities = @(Get-ObjectValue $capabilityResult 'reused_capabilities' @())
        failure_code = Get-ObjectValue $capabilityResult 'failure_code' $null
        project_memory_initialized = [bool](Get-ObjectValue $plan 'project_memory_initialized' $false) -or [bool](Get-ObjectValue $capabilityResult 'project_memory_initialized' $false)
        broad_repository_scan = [bool](Get-ObjectValue (Get-ObjectValue $plan 'instrumentation' $null) 'broad_repository_scan' $false)
        binding_stage = $BindingStage
        repository_binding_status = 'PASSED'
        repository_identity = [string](Get-ObjectValue (Get-ObjectValue $bindingResult 'source' $null) 'repository_identity' '')
        created_at = (Get-Date).ToUniversalTime().ToString('o')
    }
} catch {
    $failureMessage = $_.Exception.Message
    $failureCode = ($failureMessage -split ':')[0]
    if ($failureCode -eq 'REPOSITORY_BINDING_MISMATCH') { $script:SuppressOutputWrite = $true }
    $entryResult = New-SafeFailure $failureCode $failureMessage $knownRisk $knownTaskId $knownProject $plannerInvocationCount $capabilityInvocationCount
    $exitCode = 1
} finally {
    if ($tempRoot -and (Test-Path -LiteralPath $tempRoot)) {
        $resolvedTemp = [IO.Path]::GetFullPath($tempRoot)
        $resolvedBase = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
        if ($resolvedTemp.StartsWith($resolvedBase, [StringComparison]::OrdinalIgnoreCase) -and (Split-Path -Leaf $resolvedTemp) -like 'Gui-Bootstrap-Entry-*') {
            Remove-Item -LiteralPath $resolvedTemp -Recurse -Force
        }
    }
}

Write-EntryResult $entryResult
exit $exitCode
