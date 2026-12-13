$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$tempBase = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$sandbox = Join-Path $tempBase ('Gui-Bootstrap-L3-Stage-Smoke-' + [guid]::NewGuid().ToString('N'))
$source = Join-Path $sandbox 'source'
$project = Join-Path $sandbox 'worktree'
$taskId = 'TEST_BOOT_L3S_' + [guid]::NewGuid().ToString('N')
$checks = New-Object Collections.ArrayList
$utf8 = New-Object Text.UTF8Encoding($false)
$hostExecutable = (Get-Process -Id $PID).Path
$bootstrapStateRoot = Join-Path $root 'runtime\bootstrap-lite'
$bootstrapStateBefore = @()
if (Test-Path -LiteralPath $bootstrapStateRoot) {
    $bootstrapStateBefore = @(Get-ChildItem -LiteralPath $bootstrapStateRoot -File | ForEach-Object { $_.FullName })
}

function Check([string]$Name, [bool]$Condition, [string]$Detail = '') {
    [void]$checks.Add(($(if ($Condition) { 'PASS' } else { 'FAIL' }) + '|' + $Name + '|' + $Detail))
}
function Invoke-Script([string]$Path, [string[]]$ArgumentList, [string]$WorkingDirectory = '') {
    if ($WorkingDirectory) { Push-Location $WorkingDirectory }
    try {
        $raw = @(& $hostExecutable -NoProfile -NonInteractive -File $Path @ArgumentList 2>&1)
    } finally {
        if ($WorkingDirectory) { Pop-Location }
    }
    return [pscustomobject]@{ Code = [int]$LASTEXITCODE; Raw = ($raw -join [Environment]::NewLine) }
}
function Remove-TaskRuntime([string]$Kind, [string]$Id) {
    if ($Id -notmatch '^TEST_BOOT_L3S_[A-Fa-f0-9]+$') { throw ('UNSAFE_TASK_ID:' + $Id) }
    $kindRoot = [IO.Path]::GetFullPath((Join-Path $root ('runtime\' + $Kind))).TrimEnd('\')
    $target = [IO.Path]::GetFullPath((Join-Path $kindRoot $Id))
    if (-not $target.StartsWith($kindRoot + '\', [StringComparison]::OrdinalIgnoreCase)) { throw ('UNSAFE_RUNTIME_CLEANUP:' + $target) }
    if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Recurse -Force }
}

try {
    New-Item -ItemType Directory -Path $source -Force | Out-Null
    git -C $source init --quiet
    git -C $source config user.email 'l3-binding-smoke@example.invalid'
    git -C $source config user.name 'L3 Binding Smoke'
    git -C $source checkout --quiet -b test/source
    [IO.File]::WriteAllText((Join-Path $source 'target.txt'), 'fixture', $utf8)
    git -C $source add target.txt
    git -C $source commit --quiet -m 'test: source baseline'
    $baseline = [string](git -C $source rev-parse HEAD)
    $sourceBinding = Invoke-Script -Path (Join-Path $root 'scripts\repository-binding-gate.ps1') -ArgumentList @(
        '-Stage','Source','-ExpectedProjectRoot',$source,'-ExpectedGitRoot',$source,'-ExpectedSourceBranch','test/source','-ExpectedSourceHead',$baseline
    ) -WorkingDirectory $source
    Check 'source-binding-passed-before-worktree-create' ($sourceBinding.Code -eq 0 -and $sourceBinding.Raw -match '"status":"PASSED"') $sourceBinding.Raw
    git -C $source worktree add --quiet -b test/worktree $project $baseline

    $contextPlanPath = Join-Path $root ('runtime\context\' + $taskId + '\context-plan.json')
    $inputs = [ordered]@{
        'budget-guard' = [ordered]@{
            Action = 'Start'; TaskId = $taskId; RiskLevel = 'L3_STAGE'
            ProjectPath = $project; ExecutorRoot = $root
        }
        'context-selector' = [ordered]@{
            Action = 'InitializeAndBuildPlan'; TaskId = $taskId; ProjectPath = $project
            RiskLevel = 'L3_STAGE'; ExplicitPaths = 'target.txt'
            BudgetTaskId = $taskId; ExecutorRoot = $root
        }
        'model-router' = [ordered]@{
            Action = 'Initialize'; TaskId = $taskId; ProjectPath = $project; RiskLevel = 'L3_STAGE'
            CurrentProvider = 'openai'; CurrentModel = 'runtime-selected'; ContextPlanPath = $contextPlanPath
            BudgetTaskId = $taskId; ContextTaskId = $taskId; ExecutorRoot = $root
        }
        'memory-compressor' = [ordered]@{
            Action = 'Initialize'; TaskId = $taskId; ProjectPath = $project; RiskLevel = 'L3_STAGE'
            BudgetTaskId = $taskId; ContextTaskId = $taskId; ExecutorRoot = $root
        }
    }
    $inputsPath = Join-Path $sandbox 'capability-inputs.json'
    [IO.File]::WriteAllText($inputsPath, ($inputs | ConvertTo-Json -Depth 20), $utf8)

    $entry = Invoke-Script -Path (Join-Path $root 'scripts\bootstrap-entry.ps1') -ArgumentList @(
        '-TaskId', $taskId,
        '-TaskSummary', 'complete application architecture change with coordinated QA and memory handoff',
        '-ProjectPath', $project, '-RiskLevel', 'L3_STAGE',
        '-ExplicitPaths', 'target.txt', '-TargetModules', 'example',
        '-CurrentProvider', 'openai', '-CurrentModel', 'runtime-selected',
        '-RuntimeIdentityVerified', '-RequireProjectMemory', '-StateTtlMinutes', '0',
        '-CapabilityInputsPath', $inputsPath, '-ExecutorRoot', $root,
        '-BindingStage','Worktree','-ExpectedProjectRoot',$source,'-ExpectedGitRoot',$source,'-ExpectedSourceBranch','test/source',
        '-ExpectedSourceHead',$baseline,'-ExpectedWorktree',$project,'-ExpectedBranch','test/worktree','-AllowedBaselineHead',$baseline
    ) -WorkingDirectory $project
    $result = $null
    try { $result = $entry.Raw | ConvertFrom-Json } catch { }
    Check 'bootstrap-exit-zero' ($entry.Code -eq 0) $entry.Raw
    Check 'bootstrap-result-json' ($null -ne $result) $entry.Raw
    if ($null -ne $result) {
        Check 'bootstrap-c3-l3-stage-succeeded' ($result.status -eq 'SUCCEEDED' -and $result.complexity_level -eq 'C3' -and $result.risk_level -eq 'L3_STAGE') ($result | ConvertTo-Json -Compress -Depth 8)
        $missing = @('context-selector', 'model-router', 'memory-compressor') | Where-Object { $_ -notin @($result.executed_capabilities) }
        Check 'worktree-binding-passed-before-capabilities' ($result.repository_binding_status -eq 'PASSED' -and $result.binding_stage -eq 'Worktree') ($result | ConvertTo-Json -Compress -Depth 8)
        Check 'real-capability-chain-executed' (@($missing).Count -eq 0) ($missing -join ',')
        Check 'single-bootstrap-and-executor' ($result.bootstrap_invocation_count -eq 1 -and $result.capability_executor_invocation_count -eq 1) ('bootstrap=' + $result.bootstrap_invocation_count + ' executor=' + $result.capability_executor_invocation_count)
        Check 'no-risk-downgrade' ($result.risk_level -eq 'L3_STAGE') ([string]$result.risk_level)
    }

    $routerStatusPath = Join-Path $root ('runtime\router\' + $taskId + '\route-status.json')
    $memoryStatusPath = Join-Path $root ('runtime\memory\' + $taskId + '\memory-status.json')
    Check 'context-plan-exists-before-router' (Test-Path -LiteralPath $contextPlanPath) $contextPlanPath
    Check 'router-initialized' (Test-Path -LiteralPath $routerStatusPath) $routerStatusPath
    Check 'memory-initialized' (Test-Path -LiteralPath $memoryStatusPath) $memoryStatusPath
    if (Test-Path -LiteralPath $memoryStatusPath) {
        $memoryStatus = Get-Content -LiteralPath $memoryStatusPath -Raw -Encoding UTF8 | ConvertFrom-Json
        Check 'memory-kept-l3-stage' ($memoryStatus.risk_level -eq 'L3_STAGE') ([string]$memoryStatus.risk_level)
    }
} finally {
    foreach ($kind in @('memory', 'router', 'context', 'budget')) { Remove-TaskRuntime $kind $taskId }
    $reservation = Join-Path $root ('runtime\starts\' + $taskId + '.started')
    if (Test-Path -LiteralPath $reservation -PathType Leaf) { Remove-Item -LiteralPath $reservation -Force }
    if (Test-Path -LiteralPath $bootstrapStateRoot) {
        $newStateFiles = @(Get-ChildItem -LiteralPath $bootstrapStateRoot -File | Where-Object { $_.FullName -notin $bootstrapStateBefore })
        foreach ($file in $newStateFiles) {
            $resolvedFile = [IO.Path]::GetFullPath($file.FullName)
            $resolvedRoot = [IO.Path]::GetFullPath($bootstrapStateRoot).TrimEnd('\')
            if (-not $resolvedFile.StartsWith($resolvedRoot + '\', [StringComparison]::OrdinalIgnoreCase)) { throw ('UNSAFE_BOOTSTRAP_STATE_CLEANUP:' + $resolvedFile) }
            Remove-Item -LiteralPath $resolvedFile -Force
        }
    }
    $resolved = [IO.Path]::GetFullPath($sandbox)
    $prefix = $tempBase + '\Gui-Bootstrap-L3-Stage-Smoke-'
    if (-not $resolved.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { throw ('UNSAFE_FIXTURE_CLEANUP:' + $resolved) }
    if (Test-Path -LiteralPath $resolved) { Remove-Item -LiteralPath $resolved -Recurse -Force }
}

$checks | ForEach-Object { Write-Output $_ }
$failed = @($checks | Where-Object { $_ -like 'FAIL|*' })
Write-Output ('BOOTSTRAP_L3_STAGE_SMOKE_TESTS=' + $checks.Count)
if ($failed.Count) { Write-Output ('RESULT=FAIL (' + $failed.Count + ')'); exit 1 }
Write-Output 'RESULT=PASS'
