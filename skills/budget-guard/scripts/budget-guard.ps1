#============================================================
#  budget-guard.ps1
#  Gui 共享全局 AI 执行总管 · Budget Guard V1.2.9
#
#  兼容 Windows PowerShell 5.1；脚本 UTF-8 BOM；无第三方模块；
#  无网络；不读取 API Key / auth.json / 聊天数据库。
#
#  动作：
#    Start | StartSuccessor | Resume | ContinueBudget | MigrateRuntimeContract | ProbeRuntimeWrite
#    RecordCycle | RecordCommand | RecordStrategy
#    RecordRead | RecordUsage | Check | Status | Checkpoint | Close
#
#  退出码：
#    0  正常
#    10 软上限（SOFT_LIMIT_REACHED，要求生成检查点）
#    20 硬上限（STOP_REQUIRED）或重复阻塞（BLOCKED_REPEAT_*）
#    30 配置或状态损坏（JSON 无法解析等）
#    40 输入无效（TaskId/路径/动作/参数错误、任务未启动或已关闭）
#
#  V1.1 新增：老板批准的任务级预算覆盖。
#    仅当 BudgetApprovalSource=owner 且非空 BudgetApprovalId 时，覆盖参数才生效；
#    覆盖预算不得超过安全上限；任务启动后不可修改；Resume 保留原预算。
#
#  V1.2 新增：动作计量与引导原子记录（启动悖论修正）。
#    Start 自身原子记录 BOOTSTRAP_STARTED（bootstrap_action_count=1，唯一引导动作）；
#    Start 之后所有工具动作必须 BeginAction/EndAction；Reconcile 校验 bootstrap 并阻断审计缺口。
#
#  V1 如实限制：
#    - Codex 当前未必提供每次 API 调用的实时 Token 数据；
#    - V1 不拦截 Codex 内部工具调用，靠执行总管协议强制调用；
#    - Token/缓存 Token/费用仅在外部明确提供时记录，缺失保持 null/unavailable；
#    - 硬停止是 STOP_REQUIRED 状态，不结束任何进程。
#============================================================
param(
    [string]$Action = '',
    [string]$TaskId = '',
    [string]$RiskLevel = '',
    [string]$ProjectPath = '',
    [string]$Provider = '',
    [string]$Model = '',
    [string]$ApprovedBudgetJson = '',
    [int]$SoftToolCycles = -1,
    [int]$HardToolCycles = -1,
    [int]$SoftMinutes = -1,
    [int]$HardMinutes = -1,
    [int]$SoftInputTokens = -1,
    [int]$HardInputTokens = -1,
    [int]$SoftOutputTokens = -1,
    [int]$HardOutputTokens = -1,
    [double]$SoftCostCny = -1,
    [double]$HardCostCny = -1,
    [int]$SoftToolActions = -1,
    [int]$HardToolActions = -1,
    [int]$SoftBatchSubActions = -1,
    [int]$HardBatchSubActions = -1,
    [string]$BudgetApprovalSource = '',
    [string]$BudgetApprovalId = '',
    [string]$ContinuationReason = '',
    [string]$ContinuationApprovalSource = '',
    [string]$ContinuationApprovalId = '',
    [string]$ParentTaskId = '',
    [string]$ParentCheckpoint = '',
    [string]$InheritedContextTaskId = '',
    [string]$InheritedRouterTaskId = '',
    [string[]]$InheritedEvidencePaths = @(),
    [string]$AuthorizedBy = '',
    [string]$AuthorizationTimestamp = '',
    [switch]$NoSecurityIncident,
    [switch]$NoDataDamage,
    [switch]$NoGitConflict,
    [switch]$NoIrreversibleMigrationRisk,
    [string]$ActionId = '',
    [string]$ActionType = '',
    [string]$Description = '',
    [int]$ExpectedSubActionCount = -1,
    [string[]]$RelatedPaths = @(),
    [int]$ExitCode = -1,
    [int]$ActualSubActionCount = -1,
    [string]$ResultSummary = '',
    [string]$BatchType = '',
    [int]$RequestedCount = -1,
    [int]$CompletedCount = -1,
    [int]$FailedCount = -1,
    [string]$ItemManifestPath = '',
    [long]$DeclaredToolActions = -1,
    [long]$DeclaredLogicalCycles = -1,
    [long]$DeclaredBatchSubActions = -1,
    [long]$DeclaredPreInitActionCount = -1,
    [string]$ReconcileSource = '',
    [string]$ReconcileId = '',
    [string]$ExecutorRoot = '',
    [string]$GuardRuntimeVersion = '',
    [string]$GuardRuntimePath = '',
    [string]$GuardRuntimeEntrypointPath = '',
    [string]$GuardRuntimeHash = '',
    [string]$Command = '',
    [string]$CommandFingerprint = '',
    [int]$CmdExitCode = 0,
    [switch]$Succeeded,
    [string]$StrategyId = '',
    [switch]$StrategySucceeded,
    [string]$FilePath = '',
    [string]$ContentSha256 = '',
    [long]$InputTokens = -1,
    [long]$OutputTokens = -1,
    [long]$CachedInputTokens = -1,
    [double]$CostCny = -1,
    [string]$UsageSource = '',
    [string]$Goal = '',
    [string]$Completed = '',
    [string]$Incomplete = '',
    [string]$NextStep = '',
    [string]$Blocker = '',
    [string]$RecommendModel = '',
    [string]$SummaryFilePath = '',
    [string]$Outcome = '',
    [string]$Summary = ''
)

$ErrorActionPreference = 'Stop'

$EXIT_OK = 0
$EXIT_SOFT = 10
$EXIT_HARD = 20
$EXIT_CORRUPT = 30
$EXIT_INVALID = 40
$EXIT_AUDIT_GAP = 60
$EXIT_RECONCILE_REQUIRED = 61
$Utf8Bom = New-Object System.Text.UTF8Encoding($true)
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$BudgetGuardVersion = '1.2.9'
$TerminalStatuses = @('STOP_REQUIRED', 'BLOCKED_REPEAT_COMMAND', 'BLOCKED_REPEAT_STRATEGY', 'BLOCKED_REPEATED_READ', 'BLOCKED_RUNTIME_TAMPERED', 'CLOSED', 'AUDIT_GAP_DETECTED', 'AUDIT_RECONCILED')
$ValidActionTypes = @('command', 'file-read', 'file-create', 'file-edit', 'file-delete', 'test', 'build', 'git', 'tool', 'batch', 'validation')
$ValidActionOutcomes = @('succeeded', 'failed', 'blocked', 'cancelled')
$ValidBatchTypes = @('read', 'write', 'test', 'build', 'git', 'other')

$ScriptsDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Definition }
$SkillDir = Split-Path -Parent $ScriptsDir
if (-not $ExecutorRoot) {
    $ExecutorRoot = [System.IO.Path]::GetFullPath((Split-Path -Parent (Split-Path -Parent $SkillDir)))
}
$ExecutorRoot = [System.IO.Path]::GetFullPath($ExecutorRoot)
$RuntimeBudgetRoot = Join-Path $ExecutorRoot 'runtime\budget'
$InheritedEvidencePaths = @($InheritedEvidencePaths | ForEach-Object { $_ -split ',' } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
$OwnDirProfilePath = Join-Path $ScriptsDir 'budget-profiles.json'
$ProfilePath = if (Test-Path -LiteralPath $OwnDirProfilePath) { $OwnDirProfilePath } else { Join-Path $SkillDir 'budget-profiles.json' }

function Exit-Guard {
    param([int]$Code, [string]$Message = '')
    if ($Message) { Write-Output ('ERROR|' + $Code + '|' + $Message) }
    exit $Code
}

function Test-TaskId {
    param([string]$Id)
    if ([string]::IsNullOrWhiteSpace($Id)) { return $false }
    if ($Id -notmatch '^[A-Za-z0-9_-]+$') { return $false }
    if ($Id -match '\.\.') { return $false }
    return $true
}

function Test-ApprovalId {
    param([string]$Id)
    if ([string]::IsNullOrWhiteSpace($Id)) { return $false }
    if ($Id -notmatch '^[A-Za-z0-9_-]+$') { return $false }
    if ($Id -match '\.\.') { return $false }
    return $true
}

function Get-StateDir {
    param([string]$Id)
    $dir = [System.IO.Path]::GetFullPath((Join-Path $RuntimeBudgetRoot $Id))
    $rootFull = [System.IO.Path]::GetFullPath($RuntimeBudgetRoot)
    if (-not $dir.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        Exit-Guard $EXIT_INVALID 'PATH-ESCAPE'
    }
    return $dir
}

function Read-JsonFile {
    param([string]$Path, [bool]$Required = $false)
    if (-not (Test-Path -LiteralPath $Path)) {
        if ($Required) { Exit-Guard $EXIT_CORRUPT ('MISSING:' + (Split-Path -Leaf $Path)) }
        return $null
    }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { throw 'EMPTY' }
        $obj = $raw | ConvertFrom-Json
        if ($null -eq $obj) { throw 'NULL' }
        return $obj
    } catch {
        Exit-Guard $EXIT_CORRUPT ('CORRUPT-JSON:' + (Split-Path -Leaf $Path))
    }
}

function Write-JsonAtomic {
    param([string]$Path, $Obj)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = Join-Path $dir ('.' + [guid]::NewGuid().ToString('N') + '.tmp')
    $bak = Join-Path $dir ('.' + [guid]::NewGuid().ToString('N') + '.bak')
    try {
        $json = $Obj | ConvertTo-Json -Depth 30
        [System.IO.File]::WriteAllText($tmp, $json, $Utf8Bom)
        $check = Get-Content -LiteralPath $tmp -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $check) { throw 'INVALID-JSON' }
        if (Test-Path -LiteralPath $Path) {
            [System.IO.File]::Replace($tmp, $Path, $bak)
            try { if (Test-Path -LiteralPath $bak) { Remove-Item -LiteralPath $bak -Force } } catch { }
        } else {
            [System.IO.File]::Move($tmp, $Path)
        }
    } catch {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
        if (Test-Path -LiteralPath $bak) { Remove-Item -LiteralPath $bak -Force }
        throw
    }
}

function Write-Event {
    param([string]$StateDir, [string]$ActionName, [string]$Detail = '')
    $log = Join-Path $StateDir 'events.jsonl'
    $ev = [ordered]@{ ts = (Get-Date).ToString('o'); action = $ActionName; detail = $Detail }
    try {
        [System.IO.File]::AppendAllText($log, (($ev | ConvertTo-Json -Compress -Depth 10) + "`r`n"), $Utf8NoBom)
    } catch { }
}

function Get-LineageValidationFailure {
    param($State)
    if (-not ($State.PSObject.Properties.Name -contains 'lineage') -or $null -eq $State.lineage) { return '' }
    $ln = $State.lineage
    if ([string]$ln.relationship -ne 'successor') { return 'RELATIONSHIP-INVALID' }
    if (-not (Test-TaskId ([string]$ln.parent_task_id))) { return 'PARENT-TASK-ID-INVALID' }
    if ([string]::IsNullOrWhiteSpace([string]$ln.continuation_reason)) { return 'CONTINUATION-REASON-MISSING' }
    $parentDir = Get-StateDir ([string]$ln.parent_task_id)
    $parentStatePath = Join-Path $parentDir 'state.json'
    $parentCheckpointPath = Join-Path $parentDir 'checkpoint.json'
    if (-not (Test-Path -LiteralPath $parentStatePath -PathType Leaf)) { return 'PARENT-STATE-MISSING' }
    if (-not (Test-Path -LiteralPath $parentCheckpointPath -PathType Leaf)) { return 'PARENT-CHECKPOINT-MISSING' }
    if ([System.IO.Path]::GetFullPath([string]$ln.parent_checkpoint) -ne [System.IO.Path]::GetFullPath($parentCheckpointPath)) { return 'PARENT-CHECKPOINT-PATH-MISMATCH' }
    if ((Get-FileSha256 $parentStatePath) -ne [string]$ln.parent_state_sha256) { return 'PARENT-STATE-HASH-MISMATCH' }
    if ((Get-FileSha256 $parentCheckpointPath) -ne [string]$ln.parent_checkpoint_sha256) { return 'PARENT-CHECKPOINT-HASH-MISMATCH' }
    try { $parent = Get-Content -Raw -Encoding UTF8 -LiteralPath $parentStatePath | ConvertFrom-Json } catch { return 'PARENT-STATE-CORRUPT' }
    if ([string]$parent.status -notin @('AUDIT_RECONCILED','CLOSED')) { return 'PARENT-NOT-TERMINAL' }
    if ($null -eq $parent.audit -or -not [bool]$parent.audit.reconciled -or [bool]$parent.audit.audit_gap_detected) { return 'PARENT-AUDIT-INVALID' }
    if ((Get-OpenActionCount $parent) -ne 0) { return 'PARENT-OPEN-ACTIONS' }
    foreach ($refName in @('inherited_context','inherited_router')) {
        $ref = $ln.$refName
        if ($null -eq $ref -or -not (Test-Path -LiteralPath ([string]$ref.path) -PathType Leaf)) { return ($refName.ToUpperInvariant() + '-MISSING') }
        if ((Get-FileSha256 ([string]$ref.path)) -ne [string]$ref.sha256) { return ($refName.ToUpperInvariant() + '-HASH-MISMATCH') }
    }
    foreach ($ev in @($ln.inherited_discovery_evidence)) {
        if (-not (Test-Path -LiteralPath ([string]$ev.path) -PathType Leaf)) { return 'DISCOVERY-EVIDENCE-MISSING' }
        if ((Get-FileSha256 ([string]$ev.path)) -ne [string]$ev.sha256) { return 'DISCOVERY-EVIDENCE-HASH-MISMATCH' }
    }
    $lineagePath = Join-Path (Get-StateDir ([string]$State.task_id)) 'lineage.json'
    if (-not (Test-Path -LiteralPath $lineagePath -PathType Leaf)) { return 'LINEAGE-FILE-MISSING' }
    try { $disk = Get-Content -Raw -Encoding UTF8 -LiteralPath $lineagePath | ConvertFrom-Json } catch { return 'LINEAGE-FILE-CORRUPT' }
    if ([string]$disk.parent_task_id -ne [string]$ln.parent_task_id -or [string]$disk.parent_checkpoint_sha256 -ne [string]$ln.parent_checkpoint_sha256) { return 'LINEAGE-FILE-MISMATCH' }
    return ''
}

function Get-ExistingSuccessorId {
    param([string]$ParentId)
    if (-not (Test-Path -LiteralPath $RuntimeBudgetRoot -PathType Container)) { return '' }
    foreach ($dir in @(Get-ChildItem -LiteralPath $RuntimeBudgetRoot -Directory -ErrorAction SilentlyContinue)) {
        if ($dir.Name -eq $ParentId) { continue }
        $lineagePath = Join-Path $dir.FullName 'lineage.json'
        if (-not (Test-Path -LiteralPath $lineagePath -PathType Leaf)) { continue }
        try { $lineage = Get-Content -Raw -Encoding UTF8 -LiteralPath $lineagePath | ConvertFrom-Json } catch { continue }
        if ([string]$lineage.parent_task_id -eq $ParentId -and [string]$lineage.relationship -eq 'successor') {
            return [string]$lineage.successor_task_id
        }
    }
    return ''
}

function Write-TaskEvent {
    param([string]$StateDir, [string]$ActionName, [string]$Detail = '', [string]$InstanceId = '')
    $log = Join-Path $StateDir 'task-events.jsonl'
    $ev = [ordered]@{ ts = (Get-Date).ToString('o'); action = $ActionName; detail = $Detail; budget_instance_id = $InstanceId }
    try {
        [System.IO.File]::AppendAllText($log, (($ev | ConvertTo-Json -Compress -Depth 10) + "`r`n"), $Utf8NoBom)
    } catch { }
}

function New-BudgetInstanceId {
    param([string]$Id, [int]$Sequence)
    return ($Id + '-BUDGET-' + $Sequence.ToString('D3'))
}

function Copy-JsonObject {
    param($Value)
    if ($null -eq $Value) { return $null }
    return (($Value | ConvertTo-Json -Depth 30) | ConvertFrom-Json)
}

function New-InstanceUsage {
    param($State, [double]$ElapsedMinutes = -1)
    Ensure-V12Counters $State
    $elapsed = if ($ElapsedMinutes -ge 0) { $ElapsedMinutes } else { Get-ElapsedMinutes $State }
    $input = $State.counters.input_tokens
    $output = $State.counters.output_tokens
    $cached = $State.counters.cached_input_tokens
    $total = $null
    if ($null -ne $input -or $null -ne $output) {
        $total = $(if ($null -ne $input) { [long]$input } else { 0 }) + $(if ($null -ne $output) { [long]$output } else { 0 })
    }
    return [ordered]@{
        minutes = [math]::Round([double]$elapsed, 4)
        input_tokens = $input
        output_tokens = $output
        cached_tokens = $cached
        total_tokens = $total
        actual_cost = $State.counters.cost_cny
        estimated_cost = $null
        tool_actions = Get-Counter $State 'tool_action_count'
        cycles = Get-Counter $State 'logical_cycle_count'
        batch_subactions = Get-Counter $State 'batch_subaction_count'
    }
}

function Get-InstanceStatus {
    param($State, $ExistingRecord = $null)
    if ($State.status -eq 'STOP_REQUIRED') { return 'HARD_LIMIT' }
    if ($State.status -eq 'CLOSED') { return 'STOPPED' }
    if ($State.status -eq 'AUDIT_RECONCILED' -and $null -ne $ExistingRecord -and [string]$ExistingRecord.status -eq 'HARD_LIMIT') { return 'HARD_LIMIT' }
    return 'ACTIVE'
}

function New-BudgetInstanceRecord {
    param($State, [int]$Sequence, [string]$InstanceId, [string]$ContinuationFrom = '', [string]$ContinuationReasonValue = '', [string]$AuthorizedByValue = '', [string]$AuthorizationTime = '')
    $status = Get-InstanceStatus $State
    $finished = if ($status -in @('HARD_LIMIT','STOPPED')) { [string]$State.updated_at } else { $null }
    return [ordered]@{
        budget_instance_id = $InstanceId
        task_id = [string]$State.task_id
        sequence = $Sequence
        continuation_from = if ($ContinuationFrom) { $ContinuationFrom } else { $null }
        continuation_reason = if ($ContinuationReasonValue) { $ContinuationReasonValue } else { $null }
        authorized_by = if ($AuthorizedByValue) { $AuthorizedByValue } else { $null }
        authorization_timestamp = if ($AuthorizationTime) { $AuthorizationTime } else { $null }
        provider = $State.provider
        model = $State.model
        created_at = [string]$State.started_at
        started_at = [string]$State.started_at
        finished_at = $finished
        limits = Copy-JsonObject $State.thresholds
        usage = New-InstanceUsage $State
        status = $status
        stop_reason = if ($status -eq 'HARD_LIMIT') { $State.last_block_reason } else { $null }
    }
}

function Ensure-V123BudgetInstances {
    param($State)
    Ensure-V12Counters $State
    if (-not ($State.PSObject.Properties.Name -contains 'budget_guard_version')) { $State | Add-Member -NotePropertyName 'budget_guard_version' -NotePropertyValue $BudgetGuardVersion -Force }
    $State.budget_guard_version = $BudgetGuardVersion
    if (-not ($State.PSObject.Properties.Name -contains 'budget_instance_sequence')) { $State | Add-Member -NotePropertyName 'budget_instance_sequence' -NotePropertyValue 1 -Force }
    if (-not ($State.PSObject.Properties.Name -contains 'current_budget_instance_id')) {
        $State | Add-Member -NotePropertyName 'current_budget_instance_id' -NotePropertyValue (New-BudgetInstanceId $State.task_id ([int]$State.budget_instance_sequence)) -Force
    }
    if (-not ($State.PSObject.Properties.Name -contains 'budget_instances')) {
        $rec = New-BudgetInstanceRecord -State $State -Sequence ([int]$State.budget_instance_sequence) -InstanceId ([string]$State.current_budget_instance_id)
        $State | Add-Member -NotePropertyName 'budget_instances' -NotePropertyValue @([pscustomobject]$rec) -Force
    }
    if (-not ($State.PSObject.Properties.Name -contains 'task_totals')) { $State | Add-Member -NotePropertyName 'task_totals' -NotePropertyValue $null -Force }
    if (-not ($State.PSObject.Properties.Name -contains 'provider_model_history')) { $State | Add-Member -NotePropertyName 'provider_model_history' -NotePropertyValue @() -Force }
}

function Update-TaskTotals {
    param($State)
    $instances = @($State.budget_instances)
    [double]$minutes = 0
    [long]$actions = 0
    [long]$cycles = 0
    [long]$batch = 0
    [long]$tokenSum = 0
    [double]$costSum = 0
    $hasTokens = $false
    $hasCost = $false
    $history = @()
    foreach ($instance in $instances) {
        if ($null -ne $instance.usage) {
            if ($null -ne $instance.usage.minutes) { $minutes += [double]$instance.usage.minutes }
            if ($null -ne $instance.usage.tool_actions) { $actions += [long]$instance.usage.tool_actions }
            if ($null -ne $instance.usage.cycles) { $cycles += [long]$instance.usage.cycles }
            if ($null -ne $instance.usage.batch_subactions) { $batch += [long]$instance.usage.batch_subactions }
            if ($null -ne $instance.usage.total_tokens) { $tokenSum += [long]$instance.usage.total_tokens; $hasTokens = $true }
            if ($null -ne $instance.usage.actual_cost) { $costSum += [double]$instance.usage.actual_cost; $hasCost = $true }
        }
        $history += [pscustomobject][ordered]@{ sequence = [int]$instance.sequence; budget_instance_id = [string]$instance.budget_instance_id; provider = $instance.provider; model = $instance.model; started_at = $instance.started_at }
    }
    $State.task_totals = [pscustomobject][ordered]@{
        budget_instance_count = $instances.Count
        total_tokens = if ($hasTokens) { $tokenSum } else { $null }
        total_cost = if ($hasCost) { [math]::Round($costSum, 4) } else { $null }
        total_tool_actions = $actions
        total_cycles = $cycles
        total_batch_subactions = $batch
        total_elapsed_minutes = [math]::Round($minutes, 4)
    }
    $State.provider_model_history = @($history)
}

function Update-CurrentBudgetInstance {
    param($State)
    Ensure-V123BudgetInstances $State
    $instances = @($State.budget_instances)
    for ($i = 0; $i -lt $instances.Count; $i++) {
        if ([string]$instances[$i].budget_instance_id -ne [string]$State.current_budget_instance_id) { continue }
        $existingStatus = [string]$instances[$i].status
        $status = Get-InstanceStatus -State $State -ExistingRecord $instances[$i]
        $instances[$i].provider = $State.provider
        $instances[$i].model = $State.model
        $instances[$i].limits = Copy-JsonObject $State.thresholds
        $instances[$i].usage = [pscustomobject](New-InstanceUsage $State)
        $instances[$i].status = $status
        if ($status -eq 'HARD_LIMIT') {
            if (-not $instances[$i].finished_at) { $instances[$i].finished_at = [string]$State.updated_at }
            $instances[$i].stop_reason = $State.last_block_reason
        } elseif ($status -eq 'STOPPED') {
            if (-not $instances[$i].finished_at) { $instances[$i].finished_at = [string]$State.updated_at }
        } elseif ($existingStatus -ne 'HARD_LIMIT') {
            $instances[$i].finished_at = $null
            $instances[$i].stop_reason = $null
        }
        break
    }
    $State.budget_instances = @($instances)
    Update-TaskTotals $State
}

function New-Profile {
    param([string]$Risk, [string]$ApprovedJson)
    $profiles = Read-JsonFile -Path $ProfilePath -Required $true
    if ($null -eq $profiles.profiles) { Exit-Guard $EXIT_CORRUPT 'NO-PROFILES' }
    $p = $profiles.profiles.$Risk
    if ($Risk -eq 'L4') {
        if ($null -eq $p -or $p.requires_owner_approval) {
            if ([string]::IsNullOrWhiteSpace($ApprovedJson)) { return $null }
            if (-not (Test-Path -LiteralPath $ApprovedJson)) { Exit-Guard $EXIT_INVALID 'APPROVED-BUDGET-FILE-MISSING' }
            $approved = Read-JsonFile -Path $ApprovedJson -Required $true
            if ($null -eq $approved.soft_tool_cycles -and $null -eq $approved.hard_tool_cycles) {
                Exit-Guard $EXIT_INVALID 'APPROVED-BUDGET-EMPTY'
            }
            return $approved
        }
    }
    if ($null -eq $p) { Exit-Guard $EXIT_INVALID ('UNKNOWN-RISK-LEVEL:' + $Risk) }
    return $p
}

function New-OverrideThresholds {
    param($ProfileObj, [hashtable]$Overrides)
    $eff = [ordered]@{
        soft_tool_cycles = if ($Overrides.ContainsKey('soft_tool_cycles')) { [int]$Overrides['soft_tool_cycles'] } else { $ProfileObj.soft_tool_cycles }
        hard_tool_cycles = if ($Overrides.ContainsKey('hard_tool_cycles')) { [int]$Overrides['hard_tool_cycles'] } else { $ProfileObj.hard_tool_cycles }
        soft_minutes = if ($Overrides.ContainsKey('soft_minutes')) { [int]$Overrides['soft_minutes'] } else { $ProfileObj.soft_minutes }
        hard_minutes = if ($Overrides.ContainsKey('hard_minutes')) { [int]$Overrides['hard_minutes'] } else { $ProfileObj.hard_minutes }
        max_same_command_failures = $ProfileObj.max_same_command_failures
        max_same_strategy_failures = $ProfileObj.max_same_strategy_failures
        max_unchanged_file_reads = $ProfileObj.max_unchanged_file_reads
        soft_input_tokens = if ($Overrides.ContainsKey('soft_input_tokens')) { [int]$Overrides['soft_input_tokens'] } else { $ProfileObj.soft_input_tokens }
        hard_input_tokens = if ($Overrides.ContainsKey('hard_input_tokens')) { [int]$Overrides['hard_input_tokens'] } else { $ProfileObj.hard_input_tokens }
        soft_output_tokens = if ($Overrides.ContainsKey('soft_output_tokens')) { [int]$Overrides['soft_output_tokens'] } else { $ProfileObj.soft_output_tokens }
        hard_output_tokens = if ($Overrides.ContainsKey('hard_output_tokens')) { [int]$Overrides['hard_output_tokens'] } else { $ProfileObj.hard_output_tokens }
        soft_cost_cny = if ($Overrides.ContainsKey('soft_cost_cny')) { [double]$Overrides['soft_cost_cny'] } else { $ProfileObj.soft_cost_cny }
        hard_cost_cny = if ($Overrides.ContainsKey('hard_cost_cny')) { [double]$Overrides['hard_cost_cny'] } else { $ProfileObj.hard_cost_cny }
        soft_tool_actions = if ($Overrides.ContainsKey('soft_tool_actions')) { [int]$Overrides['soft_tool_actions'] } else { $ProfileObj.soft_tool_actions }
        hard_tool_actions = if ($Overrides.ContainsKey('hard_tool_actions')) { [int]$Overrides['hard_tool_actions'] } else { $ProfileObj.hard_tool_actions }
        soft_batch_subactions = if ($Overrides.ContainsKey('soft_batch_subactions')) { [int]$Overrides['soft_batch_subactions'] } else { $ProfileObj.soft_batch_subactions }
        hard_batch_subactions = if ($Overrides.ContainsKey('hard_batch_subactions')) { [int]$Overrides['hard_batch_subactions'] } else { $ProfileObj.hard_batch_subactions }
    }
    return $eff
}

function New-EmptyState {
    param([string]$Id, [string]$Risk, [string]$Proj, [string]$Prov, [string]$Mod, $ProfileObj, [string]$Status,
          [string]$BudgetSource = 'profile',
          [string]$ApprovalSource = '',
          [string]$ApprovalId = '',
          [string]$ApprovedAt = '',
          [string]$DefaultProfile = '',
          [int]$BootstrapActionCount = 0,
          [string]$BootstrapActionType = '',
          [string]$BootstrapStartedAt = '',
          [bool]$BootstrapExempt = $false,
          [string]$BootstrapReason = '')
    $now = (Get-Date).ToString('o')
    $state = [ordered]@{
        schema_version = 1
        task_id = $Id
        project_path = $Proj
        risk_level = $Risk
        provider = $Prov
        model = $Mod
        profile_name = $Risk
        budget_source = $BudgetSource
        approval_source = if ($ApprovalSource) { $ApprovalSource } else { $null }
        approval_id = if ($ApprovalId) { $ApprovalId } else { $null }
        approved_at = if ($ApprovedAt) { $ApprovedAt } else { $null }
        default_profile = if ($DefaultProfile) { $DefaultProfile } else { $Risk }
        bootstrap_action_count = $BootstrapActionCount
        bootstrap_action_type = if ($BootstrapActionType) { $BootstrapActionType } else { $null }
        bootstrap_started_at = if ($BootstrapStartedAt) { $BootstrapStartedAt } else { $null }
        bootstrap_exempt_from_begin_end = [bool]$BootstrapExempt
        bootstrap_reason = if ($BootstrapReason) { $BootstrapReason } else { $null }
        effective_thresholds = [ordered]@{
            soft_tool_cycles = $ProfileObj.soft_tool_cycles
            hard_tool_cycles = $ProfileObj.hard_tool_cycles
            soft_minutes = $ProfileObj.soft_minutes
            hard_minutes = $ProfileObj.hard_minutes
            max_same_command_failures = $ProfileObj.max_same_command_failures
            max_same_strategy_failures = $ProfileObj.max_same_strategy_failures
            max_unchanged_file_reads = $ProfileObj.max_unchanged_file_reads
            soft_input_tokens = $ProfileObj.soft_input_tokens
            hard_input_tokens = $ProfileObj.hard_input_tokens
            soft_output_tokens = $ProfileObj.soft_output_tokens
            hard_output_tokens = $ProfileObj.hard_output_tokens
            soft_cost_cny = $ProfileObj.soft_cost_cny
            hard_cost_cny = $ProfileObj.hard_cost_cny
            soft_tool_actions = $ProfileObj.soft_tool_actions
            hard_tool_actions = $ProfileObj.hard_tool_actions
            soft_batch_subactions = $ProfileObj.soft_batch_subactions
            hard_batch_subactions = $ProfileObj.hard_batch_subactions
        }
        status = $Status
        started_at = $now
        updated_at = $now
        counters = [ordered]@{
            tool_cycles = 0
            logical_cycle_count = 0
            tool_action_count = 0
            batch_subaction_count = 0
            failed_action_count = 0
            cancelled_action_count = 0
            blocked_action_count = 0
            input_tokens = $null
            output_tokens = $null
            cached_input_tokens = $null
            cost_cny = $null
            usage_source = 'unavailable'
        }
        thresholds = [ordered]@{
            soft_tool_cycles = $ProfileObj.soft_tool_cycles
            hard_tool_cycles = $ProfileObj.hard_tool_cycles
            soft_minutes = $ProfileObj.soft_minutes
            hard_minutes = $ProfileObj.hard_minutes
            max_same_command_failures = $ProfileObj.max_same_command_failures
            max_same_strategy_failures = $ProfileObj.max_same_strategy_failures
            max_unchanged_file_reads = $ProfileObj.max_unchanged_file_reads
            soft_input_tokens = $ProfileObj.soft_input_tokens
            hard_input_tokens = $ProfileObj.hard_input_tokens
            soft_output_tokens = $ProfileObj.soft_output_tokens
            hard_output_tokens = $ProfileObj.hard_output_tokens
            soft_cost_cny = $ProfileObj.soft_cost_cny
            hard_cost_cny = $ProfileObj.hard_cost_cny
            soft_tool_actions = $ProfileObj.soft_tool_actions
            hard_tool_actions = $ProfileObj.hard_tool_actions
            soft_batch_subactions = $ProfileObj.soft_batch_subactions
            hard_batch_subactions = $ProfileObj.hard_batch_subactions
        }
        command_records = @()
        strategy_records = @()
        read_records = @()
        actions = @()
        batch_records = @()
        audit = [ordered]@{
            reconciled = $false
            audit_gap_detected = $false
            last_reconcile_at = $null
            reconcile_id = $null
            reconcile_source = $null
        }
        guard_runtime = $null
        last_block_reason = $null
        last_warning = $null
        last_checkpoint = $null
        closed = $null
    }
    return $state
}

function Save-State {
    param([string]$StateDir, $State)
    try {
        $State.updated_at = (Get-Date).ToString('o')
        Ensure-V123BudgetInstances $State
        Update-CurrentBudgetInstance $State
        Write-JsonAtomic -Path (Join-Path $StateDir 'state.json') -Obj $State
    } catch {
        Exit-Guard $EXIT_CORRUPT 'STATE-WRITE-FAILED'
    }
}

function Load-State {
    param([string]$StateDir, [string]$Id)
    $path = Join-Path $StateDir 'state.json'
    if (-not (Test-Path -LiteralPath $path)) { Exit-Guard $EXIT_INVALID 'NO-STATE' }
    $s = Read-JsonFile -Path $path -Required $true
    if ($s.task_id -ne $Id) { Exit-Guard $EXIT_CORRUPT 'TASK-ID-MISMATCH' }
    return $s
}

function Assert-Running {
    param($State)
    if ($State.status -eq 'CLOSED') { Exit-Guard $EXIT_INVALID 'TASK-CLOSED' }
    if ($State.status -eq 'NEEDS_OWNER_APPROVAL') { Exit-Guard $EXIT_INVALID 'TASK-NOT-STARTED' }
    if ($TerminalStatuses -contains $State.status) { Exit-Guard $EXIT_INVALID ('TASK-BLOCKED:' + $State.status) }
}

function Get-ElapsedMinutes {
    param($State)
    $start = [datetime]::Parse($State.started_at)
    return ((Get-Date) - $start).TotalMinutes
}

function Get-Percent {
    param($Used, $Limit)
    if ($null -eq $Used -or $null -eq $Limit -or $Limit -le 0) { return 0 }
    $v = [math]::Floor([double]$Used * 100 / [double]$Limit)
    if ($v -gt 999) { $v = 999 }
    return [int]$v
}

function Write-CheckpointFile {
    param(
        [string]$StateDir,
        $State,
        [string]$Reason = 'checkpoint',
        [string]$Goal = '',
        [string]$Completed = '',
        [string]$Incomplete = '',
        [string]$NextStep = '',
        [string]$Blocker = '',
        [string]$RecModel = '',
        [string]$SummaryFile = ''
    )
    $elapsed = Get-ElapsedMinutes $State
    $t = $State.thresholds
    $softP = [math]::Max((Get-Percent $State.counters.tool_cycles $t.soft_tool_cycles), (Get-Percent $elapsed $t.soft_minutes))
    $hardP = [math]::Max((Get-Percent $State.counters.tool_cycles $t.hard_tool_cycles), (Get-Percent $elapsed $t.hard_minutes))
    if ($null -ne $t.soft_input_tokens) { $softP = [math]::Max($softP, (Get-Percent $State.counters.input_tokens $t.soft_input_tokens)) }
    if ($null -ne $t.hard_input_tokens) { $hardP = [math]::Max($hardP, (Get-Percent $State.counters.input_tokens $t.hard_input_tokens)) }
    if ($null -ne $t.soft_cost_cny) { $softP = [math]::Max($softP, (Get-Percent $State.counters.cost_cny $t.soft_cost_cny)) }
    if ($null -ne $t.hard_cost_cny) { $hardP = [math]::Max($hardP, (Get-Percent $State.counters.cost_cny $t.hard_cost_cny)) }
    $continue = 'yes'
    if ($TerminalStatuses -contains $State.status) { $continue = 'no' }
    if ($State.status -eq 'NEEDS_OWNER_APPROVAL') { $continue = 'no' }
    $cp = [ordered]@{
        task_id = $State.task_id
        generated_at = (Get-Date).ToString('o')
        reason = $Reason
        current_goal = $Goal
        completed = $Completed
        incomplete = $Incomplete
        recent_blocker = $Blocker
        next_step = $NextStep
        budget_usage = [ordered]@{
            tool_cycles = $State.counters.tool_cycles
            elapsed_minutes = [math]::Round($elapsed, 1)
            soft_limit_percent = $softP
            hard_limit_percent = $hardP
            input_tokens = $State.counters.input_tokens
            output_tokens = $State.counters.output_tokens
            cached_input_tokens = $State.counters.cached_input_tokens
            cost_cny = $State.counters.cost_cny
            usage_source = $State.counters.usage_source
        }
        recommend_continue = $continue
        recommend_model = $RecModel
        summary_file = $SummaryFile
    }
    try {
        Write-JsonAtomic -Path (Join-Path $StateDir 'checkpoint.json') -Obj $cp
        $State.last_checkpoint = [ordered]@{ generated_at = $cp.generated_at; reason = $Reason; recommend_continue = $continue }
        Save-State -StateDir $StateDir -State $State
    } catch {
        Exit-Guard $EXIT_CORRUPT 'CHECKPOINT-WRITE-FAILED'
    }
}

function Invoke-Check {
    param([string]$StateDir, $State)
    $t = $State.thresholds

    # 重复命令/方案/读取阻塞优先于软硬上限
    $block = ''
    foreach ($c in $State.command_records) { if ($c.blocked) { $block = 'BLOCKED_REPEAT_COMMAND'; break } }
    if (-not $block) {
        foreach ($st in $State.strategy_records) { if ($st.blocked) { $block = 'BLOCKED_REPEAT_STRATEGY'; break } }
    }
    if (-not $block) {
        foreach ($r in $State.read_records) { if ($r.blocked) { $block = 'BLOCKED_REPEATED_READ'; break } }
    }
    if ($block) {
        $State.status = $block
        $State.last_block_reason = $block
        Write-CheckpointFile -StateDir $StateDir -State $State -Reason $block -Blocker $block
        Write-Event -StateDir $StateDir -ActionName 'Check' -Detail $block
        Exit-Guard $EXIT_HARD $block
    }
    # V1.2.4：Runtime Path Contract 固定为 root directory + explicit entrypoint。
    # Check 不再拼接或猜测入口路径；不同完整性层级保留独立审计原因。
    if ($State.guard_runtime) {
        $runtimeFailure = Get-RuntimeIntegrityFailure $State.guard_runtime
        if ($runtimeFailure) { Set-RuntimeIntegrityBlock -StateDir $StateDir -State $State -Reason $runtimeFailure }
    }
    if ($State.status -eq 'CLOSED') { Exit-Guard $EXIT_INVALID 'TASK-CLOSED' }
    if ($TerminalStatuses -contains $State.status) { Exit-Guard $EXIT_HARD ('ALREADY-' + $State.status) }

    $elapsed = Get-ElapsedMinutes $State
    $soft = $false
    $hard = $false
    $softReason = ''
    $hardReason = ''

    if ($null -ne $t.hard_tool_cycles -and $State.counters.tool_cycles -ge $t.hard_tool_cycles) {
        $hard = $true; $hardReason = 'tool_cycles=' + $State.counters.tool_cycles
    } elseif ($null -ne $t.soft_tool_cycles -and $State.counters.tool_cycles -ge $t.soft_tool_cycles) {
        $soft = $true; $softReason = 'tool_cycles=' + $State.counters.tool_cycles
    }
    if ($null -ne $t.hard_minutes -and $elapsed -ge $t.hard_minutes) {
        $hard = $true; $hardReason = 'minutes=' + [math]::Round($elapsed, 1)
    } elseif (-not $soft -and $null -ne $t.soft_minutes -and $elapsed -ge $t.soft_minutes) {
        $soft = $true; $softReason = 'minutes=' + [math]::Round($elapsed, 1)
    }
    if ($null -ne $t.hard_input_tokens -and $null -ne $State.counters.input_tokens -and $State.counters.input_tokens -ge $t.hard_input_tokens) {
        $hard = $true; $hardReason = 'input_tokens=' + $State.counters.input_tokens
    } elseif (-not $soft -and $null -ne $t.soft_input_tokens -and $null -ne $State.counters.input_tokens -and $State.counters.input_tokens -ge $t.soft_input_tokens) {
        $soft = $true; $softReason = 'input_tokens=' + $State.counters.input_tokens
    }
    if ($null -ne $t.hard_output_tokens -and $null -ne $State.counters.output_tokens -and $State.counters.output_tokens -ge $t.hard_output_tokens) {
        $hard = $true; $hardReason = 'output_tokens=' + $State.counters.output_tokens
    } elseif (-not $soft -and $null -ne $t.soft_output_tokens -and $null -ne $State.counters.output_tokens -and $State.counters.output_tokens -ge $t.soft_output_tokens) {
        $soft = $true; $softReason = 'output_tokens=' + $State.counters.output_tokens
    }
    if ($null -ne $t.hard_cost_cny -and $null -ne $State.counters.cost_cny -and $State.counters.cost_cny -ge $t.hard_cost_cny) {
        $hard = $true; $hardReason = 'cost_cny=' + $State.counters.cost_cny
    } elseif (-not $soft -and $null -ne $t.soft_cost_cny -and $null -ne $State.counters.cost_cny -and $State.counters.cost_cny -ge $t.soft_cost_cny) {
        $soft = $true; $softReason = 'cost_cny=' + $State.counters.cost_cny
    }
    # V1.2 可选动作安全阈值（null 不启用）
    $toolActions = Get-Counter $State 'tool_action_count'
    $batchSubs = Get-Counter $State 'batch_subaction_count'
    if ($null -ne $t.hard_tool_actions -and $toolActions -ge [long]$t.hard_tool_actions) {
        $hard = $true; $hardReason = 'tool_actions=' + $toolActions
    } elseif (-not $soft -and $null -ne $t.soft_tool_actions -and $toolActions -ge [long]$t.soft_tool_actions) {
        $soft = $true; $softReason = 'tool_actions=' + $toolActions
    }
    if ($null -ne $t.hard_batch_subactions -and $batchSubs -ge [long]$t.hard_batch_subactions) {
        $hard = $true; $hardReason = 'batch_subactions=' + $batchSubs
    } elseif (-not $soft -and $null -ne $t.soft_batch_subactions -and $batchSubs -ge [long]$t.soft_batch_subactions) {
        $soft = $true; $softReason = 'batch_subactions=' + $batchSubs
    }

    if ($hard) {
        $State.status = 'STOP_REQUIRED'
        $State.last_block_reason = 'HARD_LIMIT:' + $hardReason
        Write-CheckpointFile -StateDir $StateDir -State $State -Reason 'HARD_LIMIT' -Blocker $hardReason
        $stop = [ordered]@{
            task_id = $State.task_id
            status = 'STOP_REQUIRED'
            stopped_at = (Get-Date).ToString('o')
            reason = $State.last_block_reason
            tool_cycles = $State.counters.tool_cycles
            elapsed_minutes = [math]::Round($elapsed, 1)
            hard_thresholds = $t
            provider = $State.provider
            model = $State.model
        }
        try { Write-JsonAtomic -Path (Join-Path $StateDir 'STOP_REQUIRED.json') -Obj $stop } catch {
            Exit-Guard $EXIT_CORRUPT 'STOP-FILE-WRITE-FAILED'
        }
        Write-Event -StateDir $StateDir -ActionName 'Check' -Detail $State.last_block_reason
        Ensure-V123BudgetInstances $State
        Write-Event -StateDir $StateDir -ActionName 'BUDGET_INSTANCE_STOPPED' -Detail ($State.current_budget_instance_id + '|' + $State.last_block_reason)
        Write-TaskEvent -StateDir $StateDir -ActionName 'BUDGET_INSTANCE_STOPPED' -Detail $State.last_block_reason -InstanceId $State.current_budget_instance_id
        Exit-Guard $EXIT_HARD $State.last_block_reason
    }
    if ($soft) {
        $State.status = 'SOFT_LIMIT_REACHED'
        $State.last_block_reason = 'SOFT_LIMIT:' + $softReason
        Write-CheckpointFile -StateDir $StateDir -State $State -Reason 'SOFT_LIMIT' -Blocker $softReason
        Write-Event -StateDir $StateDir -ActionName 'Check' -Detail $State.last_block_reason
        Exit-Guard $EXIT_SOFT $State.last_block_reason
    }

    Save-State -StateDir $StateDir -State $State
    return $EXIT_OK
}

function Get-Fingerprint {
    param([string]$Fp, [string]$Cmd)
    if ($Fp) {
        if ($Fp -notmatch '^[A-Fa-f0-9]{64}$') { Exit-Guard $EXIT_INVALID 'INVALID-FINGERPRINT' }
        return $Fp.ToLowerInvariant()
    }
    if ($Cmd) {
        $norm = (($Cmd -replace '\s+', ' ') -replace '^\s+|\s+$', '')
        $sha = [System.Security.Cryptography.SHA256]::Create()
        return ([System.BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($norm)))).Replace('-', '').ToLowerInvariant()
    }
    Exit-Guard $EXIT_INVALID 'NO-COMMAND-OR-FINGERPRINT'
}

# ============================================================
# V1.2 动作计量帮助函数
# ============================================================
function Get-Sha256 {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    return ([System.BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text)))).Replace('-', '').ToLowerInvariant()
}

function Get-FileSha256 {
    param([string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        return ([System.BitConverter]::ToString($sha.ComputeHash($fs))).Replace('-', '').ToLowerInvariant()
    } finally { $fs.Dispose() }
}

function Get-RuntimePackageHash {
    param([string]$RuntimeRoot, $Manifest = $null)
    $packageFiles = @('budget-guard.ps1', 'budget-state.schema.json', 'invoke-guarded-action.ps1')
    if ($null -ne $Manifest -and $Manifest.PSObject.Properties.Name -contains 'lifecycle_bridge_sha256' -and $Manifest.lifecycle_bridge_sha256) {
        $packageFiles += 'invoke-budget-guard-lifecycle.ps1'
    }
    $packageFiles += 'budget-profiles.json'
    $lines = @()
    foreach ($name in $packageFiles) {
        $path = Join-Path $RuntimeRoot $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return '' }
        $lines += ($name + '=' + (Get-FileSha256 $path))
    }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $bytes = [System.Text.Encoding]::UTF8.GetBytes((@($lines | Sort-Object) -join "`n"))
    return ([System.BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant()
}

function Resolve-RuntimeRegistration {
    param(
        [string]$RuntimeVersion,
        [string]$RuntimePath,
        [string]$EntrypointPath = '',
        [string]$ExpectedEntrypointHash = ''
    )
    if ([string]::IsNullOrWhiteSpace($RuntimeVersion)) { Exit-Guard $EXIT_INVALID 'NO-RUNTIME-VERSION' }
    if ([string]::IsNullOrWhiteSpace($RuntimePath)) { Exit-Guard $EXIT_INVALID 'NO-RUNTIME-PATH' }

    $candidate = [System.IO.Path]::GetFullPath($RuntimePath)
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
        if ((Split-Path -Leaf $candidate) -ne 'budget-guard.ps1') { Exit-Guard $EXIT_INVALID 'RUNTIME-PATH-AMBIGUOUS' }
        $runtimeRoot = [System.IO.Path]::GetFullPath((Split-Path -Parent $candidate))
        $entrypoint = $candidate
    } elseif (Test-Path -LiteralPath $candidate -PathType Container) {
        $runtimeRoot = $candidate
        $entrypoint = [System.IO.Path]::GetFullPath((Join-Path $runtimeRoot 'budget-guard.ps1'))
    } else {
        Exit-Guard $EXIT_INVALID 'RUNTIME-PATH-NOT-FOUND'
    }

    if ($EntrypointPath) {
        $explicitEntrypoint = [System.IO.Path]::GetFullPath($EntrypointPath)
        if ($explicitEntrypoint -ne $entrypoint) { Exit-Guard $EXIT_INVALID 'RUNTIME-ENTRYPOINT-PATH-MISMATCH' }
    }
    if (-not (Test-Path -LiteralPath $entrypoint -PathType Leaf)) { Exit-Guard $EXIT_INVALID 'RUNTIME-ENTRYPOINT-MISSING' }

    $manifestPath = [System.IO.Path]::GetFullPath((Join-Path $runtimeRoot 'runtime-manifest.json'))
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { Exit-Guard $EXIT_INVALID 'RUNTIME-MANIFEST-MISSING' }
    $manifest = Read-JsonFile -Path $manifestPath -Required $true
    if ([string]$manifest.runtime_version -ne $RuntimeVersion -or [string]$manifest.budget_guard_version -ne $RuntimeVersion) {
        Exit-Guard $EXIT_INVALID 'RUNTIME-VERSION-MISMATCH'
    }

    $entrypointHash = Get-FileSha256 $entrypoint
    if ($ExpectedEntrypointHash -and $ExpectedEntrypointHash -notmatch '^[a-fA-F0-9]{64}$') { Exit-Guard $EXIT_INVALID 'INVALID-RUNTIME-HASH' }
    if ($ExpectedEntrypointHash -and $entrypointHash -ne $ExpectedEntrypointHash.ToLowerInvariant()) { Exit-Guard $EXIT_INVALID 'RUNTIME-ENTRYPOINT-HASH-ARG-MISMATCH' }
    if ([string]$manifest.budget_guard_sha256 -ne $entrypointHash) { Exit-Guard $EXIT_INVALID 'RUNTIME-MANIFEST-ENTRYPOINT-MISMATCH' }

    $packageHash = Get-RuntimePackageHash -RuntimeRoot $runtimeRoot -Manifest $manifest
    if (-not $packageHash -or $packageHash -ne [string]$manifest.package_hash) { Exit-Guard $EXIT_INVALID 'RUNTIME-PACKAGE-MISMATCH' }

    return [pscustomobject][ordered]@{
        version = $RuntimeVersion
        path = $runtimeRoot
        entrypoint_path = $entrypoint
        hash = $entrypointHash
        manifest_path = $manifestPath
        manifest_hash = Get-FileSha256 $manifestPath
        package_hash = $packageHash
    }
}

function Get-RuntimeIntegrityFailure {
    param($RuntimeMetadata)
    if ($null -eq $RuntimeMetadata) { return '' }
    foreach ($field in @('version', 'path', 'entrypoint_path', 'hash', 'manifest_path', 'manifest_hash', 'package_hash')) {
        if (-not ($RuntimeMetadata.PSObject.Properties.Name -contains $field) -or [string]::IsNullOrWhiteSpace([string]$RuntimeMetadata.$field)) {
            return 'RUNTIME_METADATA_MIGRATION_REQUIRED'
        }
    }

    $runtimeRoot = [System.IO.Path]::GetFullPath([string]$RuntimeMetadata.path)
    $entrypoint = [System.IO.Path]::GetFullPath([string]$RuntimeMetadata.entrypoint_path)
    $manifestPath = [System.IO.Path]::GetFullPath([string]$RuntimeMetadata.manifest_path)
    if (-not (Test-Path -LiteralPath $runtimeRoot -PathType Container)) { return 'RUNTIME_ROOT_MISSING' }
    if ((Split-Path -Leaf $entrypoint) -ne 'budget-guard.ps1' -or [System.IO.Path]::GetFullPath((Split-Path -Parent $entrypoint)) -ne $runtimeRoot) { return 'RUNTIME_ENTRYPOINT_PATH_INVALID' }
    if (-not (Test-Path -LiteralPath $entrypoint -PathType Leaf)) { return 'RUNTIME_ENTRYPOINT_MISSING' }
    if ((Get-FileSha256 $entrypoint) -ne [string]$RuntimeMetadata.hash) { return 'RUNTIME_ENTRYPOINT_HASH_MISMATCH' }
    if ($manifestPath -ne [System.IO.Path]::GetFullPath((Join-Path $runtimeRoot 'runtime-manifest.json'))) { return 'RUNTIME_MANIFEST_PATH_INVALID' }
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { return 'RUNTIME_MANIFEST_MISSING' }
    if ((Get-FileSha256 $manifestPath) -ne [string]$RuntimeMetadata.manifest_hash) { return 'RUNTIME_MANIFEST_MISMATCH' }
    try { $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return 'RUNTIME_MANIFEST_MISMATCH' }
    if ([string]$manifest.runtime_version -ne [string]$RuntimeMetadata.version -or [string]$manifest.budget_guard_version -ne [string]$RuntimeMetadata.version) { return 'RUNTIME_MANIFEST_MISMATCH' }
    if ([string]$manifest.budget_guard_sha256 -ne [string]$RuntimeMetadata.hash) { return 'RUNTIME_MANIFEST_MISMATCH' }
    if ([string]$manifest.package_hash -ne [string]$RuntimeMetadata.package_hash) { return 'RUNTIME_MANIFEST_MISMATCH' }
    $actualPackageHash = Get-RuntimePackageHash -RuntimeRoot $runtimeRoot -Manifest $manifest
    if (-not $actualPackageHash -or $actualPackageHash -ne [string]$RuntimeMetadata.package_hash) { return 'RUNTIME_PACKAGE_MISMATCH' }
    return ''
}

function Set-RuntimeIntegrityBlock {
    param([string]$StateDir, $State, [string]$Reason)
    $State.status = 'BLOCKED_RUNTIME_TAMPERED'
    $State.last_block_reason = $Reason
    Write-CheckpointFile -StateDir $StateDir -State $State -Reason $Reason -Blocker $Reason
    Write-Event -StateDir $StateDir -ActionName 'Check' -Detail ('BLOCKED_RUNTIME_TAMPERED:' + $Reason)
    Exit-Guard $EXIT_HARD ('BLOCKED_RUNTIME_TAMPERED:' + $Reason)
}

function Get-SanitizedSummary {
    param([string]$Text, [int]$MaxLen = 200)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $t = ($Text -replace '[\r\n]+', ' ').Trim()
    if ($t.Length -gt $MaxLen) { $t = $t.Substring(0, $MaxLen) }
    return $t
}

function Test-ActionId {
    param([string]$Id)
    if ([string]::IsNullOrWhiteSpace($Id)) { return $false }
    if ($Id -notmatch '^[A-Za-z0-9_-]+$') { return $false }
    if ($Id -match '\.\.') { return $false }
    return $true
}

function Get-Counter {
    param($State, [string]$Field)
    $v = $State.counters.$Field
    if ($null -eq $v) { return 0 }
    return [long]$v
}

function Get-OpenActionCount {
    param($State)
    $n = 0
    foreach ($a in @($State.actions)) {
        if ([string]$a.status -eq 'started') { $n++ }
    }
    return $n
}

function Get-EndedActionCount {
    param($State)
    $n = 0
    foreach ($a in @($State.actions)) {
        if ([string]$a.status -eq 'ended') { $n++ }
    }
    return $n
}

function Set-StateWarning {
    param($State, [string]$Value)
    if (-not ($State.PSObject.Properties.Name -contains 'last_warning')) {
        $State | Add-Member -NotePropertyName 'last_warning' -NotePropertyValue $null -Force
    }
    $State.last_warning = if ($Value) { $Value } else { $null }
}

function Ensure-V12Bootstrap {
    param($State, [string]$StateDir = '')
    if ($State.PSObject.Properties.Name -contains 'bootstrap_action_count') { return }
    # 只对由 Start 引导的任务物化 bootstrap 字段（首事件为 BOOTSTRAP_STARTED，
    # 或修正前任务的 Start/BUDGET_INITIALIZED 事件）；这是 Start 真实引导事实的物化，
    # 不是补录动作，也不可被外部动作伪造。
    $firstAction = ''
    $firstDetail = ''
    if ($StateDir -and (Test-Path -LiteralPath (Join-Path $StateDir 'events.jsonl'))) {
        foreach ($line in (Get-Content -LiteralPath (Join-Path $StateDir 'events.jsonl') -Encoding UTF8)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try { $ev = $line | ConvertFrom-Json } catch { continue }
            $firstAction = [string]$ev.action
            $firstDetail = [string]$ev.detail
            break
        }
    }
    $bootstrapped = $false
    if ($firstAction -eq 'BOOTSTRAP_STARTED') { $bootstrapped = $true }
    elseif ($firstAction -eq 'Start' -and $firstDetail -match 'BUDGET_INITIALIZED') { $bootstrapped = $true }
    if ($bootstrapped) {
        $State | Add-Member -NotePropertyName 'bootstrap_action_count' -NotePropertyValue 1 -Force
        $State | Add-Member -NotePropertyName 'bootstrap_action_type' -NotePropertyValue 'budget-guard-start' -Force
        $State | Add-Member -NotePropertyName 'bootstrap_started_at' -NotePropertyValue ([string]$State.started_at) -Force
        $State | Add-Member -NotePropertyName 'bootstrap_exempt_from_begin_end' -NotePropertyValue $true -Force
        $State | Add-Member -NotePropertyName 'bootstrap_reason' -NotePropertyValue 'task-state-does-not-exist-before-start' -Force
    }
}

function Ensure-V12Counters {
    param($State)
    foreach ($f in @('logical_cycle_count', 'tool_action_count', 'batch_subaction_count', 'failed_action_count', 'cancelled_action_count', 'blocked_action_count')) {
        if (-not ($State.counters.PSObject.Properties.Name -contains $f)) {
            $State.counters | Add-Member -NotePropertyName $f -NotePropertyValue 0 -Force
        }
    }
    if (-not ($State.PSObject.Properties.Name -contains 'actions')) {
        $State | Add-Member -NotePropertyName 'actions' -NotePropertyValue @() -Force
    }
    if (-not ($State.PSObject.Properties.Name -contains 'batch_records')) {
        $State | Add-Member -NotePropertyName 'batch_records' -NotePropertyValue @() -Force
    }
    if (-not ($State.PSObject.Properties.Name -contains 'audit')) {
        $State | Add-Member -NotePropertyName 'audit' -NotePropertyValue ([pscustomobject]@{ reconciled = $false; audit_gap_detected = $false; last_reconcile_at = $null; reconcile_id = $null; reconcile_source = $null }) -Force
    }
}

function Count-Events {
    param([string]$StateDir, [string]$ActionName)
    $p = if ($ActionName -eq 'BOOTSTRAP_STARTED' -and (Test-Path -LiteralPath (Join-Path $StateDir 'task-events.jsonl'))) { Join-Path $StateDir 'task-events.jsonl' } else { Join-Path $StateDir 'events.jsonl' }
    $n = 0
    if (Test-Path -LiteralPath $p) {
        foreach ($line in (Get-Content -LiteralPath $p -Encoding UTF8)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try { $ev = $line | ConvertFrom-Json } catch { continue }
            if ([string]$ev.action -eq $ActionName) { $n++ }
        }
    }
    return $n
}

if (-not $Action) { Exit-Guard $EXIT_INVALID 'INVALID-ACTION' }
if (-not (Test-TaskId $TaskId)) { Exit-Guard $EXIT_INVALID 'INVALID-TASKID' }

$StateDir = Get-StateDir $TaskId

switch ($Action) {
    'ProbeRuntimeWrite' {
        $probeRoot = Join-Path $RuntimeBudgetRoot '.permission-probes'
        $probePath = Join-Path $probeRoot ('probe-' + [guid]::NewGuid().ToString('N') + '.tmp')
        try {
            if (-not (Test-Path -LiteralPath $probeRoot)) { New-Item -ItemType Directory -Path $probeRoot -Force | Out-Null }
            [System.IO.File]::WriteAllText($probePath, 'probe', $Utf8NoBom)
            if ((Get-Content -Raw -Encoding UTF8 -LiteralPath $probePath) -ne 'probe') { throw 'PROBE-READBACK-FAILED' }
            Remove-Item -LiteralPath $probePath -Force
            Write-Output ('OK|ProbeRuntimeWrite|' + $RuntimeBudgetRoot)
            exit $EXIT_OK
        } catch {
            if (Test-Path -LiteralPath $probePath) { Remove-Item -LiteralPath $probePath -Force -ErrorAction SilentlyContinue }
            Exit-Guard $EXIT_CORRUPT 'RUNTIME-WRITE-PROBE-FAILED'
        }
    }
    'Start' {
        if (-not $RiskLevel) { Exit-Guard $EXIT_INVALID 'NO-RISK-LEVEL' }
        if (-not $ProjectPath) { Exit-Guard $EXIT_INVALID 'NO-PROJECT-PATH' }
        if (-not (Test-Path -LiteralPath $ProjectPath)) { Exit-Guard $EXIT_INVALID 'PROJECT-PATH-NOT-FOUND' }
        $profile = New-Profile -Risk $RiskLevel -ApprovedJson $ApprovedBudgetJson
        # --- V1.1：老板批准的任务级预算覆盖（仅 owner + 非空 ApprovalId 生效） ---
        $overrideValues = @($SoftToolCycles, $HardToolCycles, $SoftMinutes, $HardMinutes, $SoftInputTokens, $HardInputTokens, $SoftOutputTokens, $HardOutputTokens, $SoftCostCny, $HardCostCny, $SoftToolActions, $HardToolActions, $SoftBatchSubActions, $HardBatchSubActions) | Where-Object { $_ -ne -1 }
        $overrideProvided = (@($overrideValues).Count -gt 0)
        $approvalRequested = (-not [string]::IsNullOrWhiteSpace($BudgetApprovalSource)) -or (-not [string]::IsNullOrWhiteSpace($BudgetApprovalId))
        $budgetSource = 'profile'
        $approvalSource = ''
        $approvalId = ''
        $approvedAt = ''
        if ($approvalRequested) {
            if ($RiskLevel -eq 'L4') { Exit-Guard $EXIT_INVALID 'L4-OVERRIDE-NOT-SUPPORTED' }
            if (-not $overrideProvided) { Exit-Guard $EXIT_INVALID 'OVERRIDE-VALUES-REQUIRED' }
            if ($BudgetApprovalSource -ne 'owner') { Exit-Guard $EXIT_INVALID 'APPROVAL-SOURCE-MUST-BE-OWNER' }
            if (-not (Test-ApprovalId $BudgetApprovalId)) { Exit-Guard $EXIT_INVALID 'INVALID-APPROVAL-ID' }
            $over = @{}
            if ($SoftToolCycles -ne -1) { $over['soft_tool_cycles'] = $SoftToolCycles }
            if ($HardToolCycles -ne -1) { $over['hard_tool_cycles'] = $HardToolCycles }
            if ($SoftMinutes -ne -1) { $over['soft_minutes'] = $SoftMinutes }
            if ($HardMinutes -ne -1) { $over['hard_minutes'] = $HardMinutes }
            if ($SoftInputTokens -ne -1) { $over['soft_input_tokens'] = $SoftInputTokens }
            if ($HardInputTokens -ne -1) { $over['hard_input_tokens'] = $HardInputTokens }
            if ($SoftOutputTokens -ne -1) { $over['soft_output_tokens'] = $SoftOutputTokens }
            if ($HardOutputTokens -ne -1) { $over['hard_output_tokens'] = $HardOutputTokens }
            if ($SoftCostCny -ne -1) { $over['soft_cost_cny'] = $SoftCostCny }
            if ($HardCostCny -ne -1) { $over['hard_cost_cny'] = $HardCostCny }
            if ($SoftToolActions -ne -1) { $over['soft_tool_actions'] = $SoftToolActions }
            if ($HardToolActions -ne -1) { $over['hard_tool_actions'] = $HardToolActions }
            if ($SoftBatchSubActions -ne -1) { $over['soft_batch_subactions'] = $SoftBatchSubActions }
            if ($HardBatchSubActions -ne -1) { $over['hard_batch_subactions'] = $HardBatchSubActions }
            # 安全上限：超出即拒绝，不自动截断
            if ($over.ContainsKey('soft_tool_cycles') -and ($over['soft_tool_cycles'] -lt 1 -or $over['soft_tool_cycles'] -gt 200)) { Exit-Guard $EXIT_INVALID 'OVERRIDE-SOFT-CYCLES-OUT-OF-RANGE' }
            if ($over.ContainsKey('hard_tool_cycles') -and ($over['hard_tool_cycles'] -lt 1 -or $over['hard_tool_cycles'] -gt 300)) { Exit-Guard $EXIT_INVALID 'OVERRIDE-HARD-CYCLES-OUT-OF-RANGE' }
            if ($over.ContainsKey('soft_minutes') -and ($over['soft_minutes'] -lt 1 -or $over['soft_minutes'] -gt 480)) { Exit-Guard $EXIT_INVALID 'OVERRIDE-SOFT-MINUTES-OUT-OF-RANGE' }
            if ($over.ContainsKey('hard_minutes') -and ($over['hard_minutes'] -lt 1 -or $over['hard_minutes'] -gt 720)) { Exit-Guard $EXIT_INVALID 'OVERRIDE-HARD-MINUTES-OUT-OF-RANGE' }
            foreach ($k in @('soft_tool_actions','hard_tool_actions','soft_batch_subactions','hard_batch_subactions')) {
                if ($over.ContainsKey($k) -and ($over[$k] -lt 1 -or $over[$k] -gt 1000)) { Exit-Guard $EXIT_INVALID ('OVERRIDE-OUT-OF-RANGE:' + $k) }
            }
            if ($over.ContainsKey('soft_tool_actions') -and $over.ContainsKey('hard_tool_actions') -and $over['hard_tool_actions'] -le $over['soft_tool_actions']) { Exit-Guard $EXIT_INVALID 'OVERRIDE-HARD-ACTIONS-MUST-EXCEED-SOFT' }
            if ($over.ContainsKey('soft_batch_subactions') -and $over.ContainsKey('hard_batch_subactions') -and $over['hard_batch_subactions'] -le $over['soft_batch_subactions']) { Exit-Guard $EXIT_INVALID 'OVERRIDE-HARD-BATCH-MUST-EXCEED-SOFT' }
            foreach ($k in @('soft_input_tokens','hard_input_tokens','soft_output_tokens','hard_output_tokens')) {
                if ($over.ContainsKey($k) -and $over[$k] -lt 0) { Exit-Guard $EXIT_INVALID ('OVERRIDE-NEGATIVE:' + $k) }
            }
            foreach ($k in @('soft_cost_cny','hard_cost_cny')) {
                if ($over.ContainsKey($k) -and $over[$k] -lt 0) { Exit-Guard $EXIT_INVALID ('OVERRIDE-NEGATIVE:' + $k) }
            }
            $eff = New-OverrideThresholds -ProfileObj $profile -Overrides $over
            if ([int]$eff.soft_tool_cycles -ge [int]$eff.hard_tool_cycles) { Exit-Guard $EXIT_INVALID 'HARD-CYCLES-MUST-EXCEED-SOFT' }
            if ([int]$eff.soft_minutes -ge [int]$eff.hard_minutes) { Exit-Guard $EXIT_INVALID 'HARD-MINUTES-MUST-EXCEED-SOFT' }
            $profile = $eff
            $budgetSource = 'owner-approved-override'
            $approvalSource = 'owner'
            $approvalId = $BudgetApprovalId
            $approvedAt = (Get-Date).ToString('o')
        } elseif ($overrideProvided) {
            Exit-Guard $EXIT_INVALID 'OVERRIDE-REQUIRES-OWNER-APPROVAL'
        }
        $prov = if ($Provider) { $Provider } elseif ($env:GUI_BUDGET_PROVIDER) { $env:GUI_BUDGET_PROVIDER } else { '' }
        $mod = if ($Model) { $Model } elseif ($env:GUI_BUDGET_MODEL) { $env:GUI_BUDGET_MODEL } else { '' }

        $statePath = Join-Path $StateDir 'state.json'
        if (Test-Path -LiteralPath $statePath) {
            $existing = Read-JsonFile -Path $statePath -Required $true
            if ($existing.status -ne 'NEEDS_OWNER_APPROVAL') { Exit-Guard $EXIT_INVALID 'ALREADY-EXISTS' }
        }

        if ($RiskLevel -eq 'L4' -and $null -eq $profile) {
            if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
            $l4Profile = [ordered]@{
                soft_tool_cycles = $null; hard_tool_cycles = $null
                soft_minutes = $null; hard_minutes = $null
                max_same_command_failures = 2; max_same_strategy_failures = 2; max_unchanged_file_reads = 2
                soft_input_tokens = $null; hard_input_tokens = $null
                soft_output_tokens = $null; hard_output_tokens = $null
                soft_cost_cny = $null; hard_cost_cny = $null
            }
            $st = New-EmptyState -Id $TaskId -Risk $RiskLevel -Proj $ProjectPath -Prov $prov -Mod $mod -ProfileObj $l4Profile -Status 'NEEDS_OWNER_APPROVAL'
            Write-Event -StateDir $StateDir -ActionName 'Start' -Detail 'L4-NEEDS-OWNER-APPROVAL'
            Save-State -StateDir $StateDir -State $st
            Exit-Guard $EXIT_INVALID 'L4-NEEDS-OWNER-APPROVAL'
        }

        if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
        $st = New-EmptyState -Id $TaskId -Risk $RiskLevel -Proj $ProjectPath -Prov $prov -Mod $mod -ProfileObj $profile -Status 'ACTIVE' -BudgetSource $budgetSource -ApprovalSource $approvalSource -ApprovalId $approvalId -ApprovedAt $approvedAt -BootstrapActionCount 1 -BootstrapActionType 'budget-guard-start' -BootstrapStartedAt (Get-Date).ToString('o') -BootstrapExempt $true -BootstrapReason 'task-state-does-not-exist-before-start'
        $runtimeArgsProvided = (-not [string]::IsNullOrWhiteSpace($GuardRuntimeVersion)) -or (-not [string]::IsNullOrWhiteSpace($GuardRuntimePath)) -or (-not [string]::IsNullOrWhiteSpace($GuardRuntimeEntrypointPath)) -or (-not [string]::IsNullOrWhiteSpace($GuardRuntimeHash))
        if ($runtimeArgsProvided) {
            $st.guard_runtime = Resolve-RuntimeRegistration -RuntimeVersion $GuardRuntimeVersion -RuntimePath $GuardRuntimePath -EntrypointPath $GuardRuntimeEntrypointPath -ExpectedEntrypointHash $GuardRuntimeHash
        }
        Write-Event -StateDir $StateDir -ActionName 'BOOTSTRAP_STARTED' -Detail 'bootstrap=1|type=budget-guard-start'
        Write-Event -StateDir $StateDir -ActionName 'Start' -Detail ('BUDGET_INITIALIZED:' + $RiskLevel + ':' + $budgetSource)
        Ensure-V123BudgetInstances $st
        Write-TaskEvent -StateDir $StateDir -ActionName 'BOOTSTRAP_STARTED' -Detail 'bootstrap=1|type=budget-guard-start' -InstanceId $st.current_budget_instance_id
        Write-Event -StateDir $StateDir -ActionName 'BUDGET_INSTANCE_CREATED' -Detail $st.current_budget_instance_id
        Write-Event -StateDir $StateDir -ActionName 'BUDGET_INSTANCE_STARTED' -Detail $st.current_budget_instance_id
        Write-TaskEvent -StateDir $StateDir -ActionName 'BUDGET_INSTANCE_CREATED' -Detail 'sequence=1' -InstanceId $st.current_budget_instance_id
        Write-TaskEvent -StateDir $StateDir -ActionName 'BUDGET_INSTANCE_STARTED' -Detail 'sequence=1' -InstanceId $st.current_budget_instance_id
        Save-State -StateDir $StateDir -State $st
        Write-Output 'OK|Start'
        exit $EXIT_OK
    }
    'StartSuccessor' {
        if (-not (Test-TaskId $ParentTaskId)) { Exit-Guard $EXIT_INVALID 'INVALID-PARENT-TASK-ID' }
        if ($ParentTaskId -eq $TaskId) { Exit-Guard $EXIT_INVALID 'SUCCESSOR-MUST-HAVE-NEW-TASK-ID' }
        if ([string]::IsNullOrWhiteSpace($ContinuationReason)) { Exit-Guard $EXIT_INVALID 'SUCCESSOR-REASON-REQUIRED' }
        if ($ContinuationApprovalSource -ne 'owner' -or -not (Test-ApprovalId $ContinuationApprovalId)) { Exit-Guard $EXIT_INVALID 'SUCCESSOR-REQUIRES-OWNER' }
        if ([string]::IsNullOrWhiteSpace($AuthorizedBy) -or [string]::IsNullOrWhiteSpace($AuthorizationTimestamp)) { Exit-Guard $EXIT_INVALID 'SUCCESSOR-AUTHORIZATION-REQUIRED' }
        try { $authTs = [datetimeoffset]::Parse($AuthorizationTimestamp).ToString('o') } catch { Exit-Guard $EXIT_INVALID 'INVALID-AUTHORIZATION-TIMESTAMP' }
        if (-not ($NoSecurityIncident -and $NoDataDamage -and $NoGitConflict -and $NoIrreversibleMigrationRisk)) { Exit-Guard $EXIT_INVALID 'SUCCESSOR-SAFETY-ATTESTATION-REQUIRED' }
        if ([string]::IsNullOrWhiteSpace($ProjectPath) -or -not (Test-Path -LiteralPath $ProjectPath -PathType Container)) { Exit-Guard $EXIT_INVALID 'SUCCESSOR-PROJECT-PATH-MISSING' }
        if (Test-Path -LiteralPath (Join-Path $StateDir 'state.json')) { Exit-Guard $EXIT_INVALID 'ALREADY-EXISTS' }

        $parentDir = Get-StateDir $ParentTaskId
        $parentStatePath = Join-Path $parentDir 'state.json'
        if (-not (Test-Path -LiteralPath $parentStatePath -PathType Leaf)) { Exit-Guard $EXIT_INVALID 'PARENT-STATE-MISSING' }
        $parent = Read-JsonFile -Path $parentStatePath -Required $true
        if ([string]$parent.status -notin @('AUDIT_RECONCILED','CLOSED')) { Exit-Guard $EXIT_INVALID ('PARENT-NOT-TERMINAL:' + $parent.status) }
        if ($null -eq $parent.audit -or -not [bool]$parent.audit.reconciled -or [bool]$parent.audit.audit_gap_detected) { Exit-Guard $EXIT_INVALID 'PARENT-AUDIT-INVALID' }
        if ((Get-OpenActionCount $parent) -ne 0) { Exit-Guard $EXIT_INVALID 'PARENT-OPEN-ACTIONS' }
        $existingSuccessor = Get-ExistingSuccessorId $ParentTaskId
        if ($existingSuccessor) { Exit-Guard $EXIT_INVALID ('PARENT-ALREADY-HAS-SUCCESSOR:' + $existingSuccessor) }
        $canonicalCheckpoint = Join-Path $parentDir 'checkpoint.json'
        if (-not (Test-Path -LiteralPath $canonicalCheckpoint -PathType Leaf)) { Exit-Guard $EXIT_INVALID 'PARENT-CHECKPOINT-MISSING' }
        if ($ParentCheckpoint -and [System.IO.Path]::GetFullPath($ParentCheckpoint) -ne [System.IO.Path]::GetFullPath($canonicalCheckpoint)) { Exit-Guard $EXIT_INVALID 'PARENT-CHECKPOINT-MUST-BE-CANONICAL' }

        $ctxId = if ($InheritedContextTaskId) { $InheritedContextTaskId } else { $ParentTaskId }
        $routerId = if ($InheritedRouterTaskId) { $InheritedRouterTaskId } else { $ParentTaskId }
        if (-not (Test-TaskId $ctxId) -or -not (Test-TaskId $routerId)) { Exit-Guard $EXIT_INVALID 'INVALID-INHERITED-TASK-ID' }
        $contextPlan = Join-Path (Join-Path (Join-Path $ExecutorRoot 'runtime\context') $ctxId) 'context-plan.json'
        $routerDecision = Join-Path (Join-Path (Join-Path $ExecutorRoot 'runtime\router') $routerId) 'route-decision.json'
        if (-not (Test-Path -LiteralPath $contextPlan -PathType Leaf)) { Exit-Guard $EXIT_INVALID 'INHERITED-CONTEXT-MISSING' }
        if (-not (Test-Path -LiteralPath $routerDecision -PathType Leaf)) { Exit-Guard $EXIT_INVALID 'INHERITED-ROUTER-MISSING' }
        $evidence = New-Object System.Collections.Generic.List[object]
        foreach ($evPathRaw in @($InheritedEvidencePaths)) {
            $evPath = [System.IO.Path]::GetFullPath($evPathRaw)
            if (-not (Test-Path -LiteralPath $evPath -PathType Leaf)) { Exit-Guard $EXIT_INVALID 'DISCOVERY-EVIDENCE-MISSING' }
            if ([System.IO.Path]::GetExtension($evPath).ToLowerInvariant() -notin @('.md','.json','.yaml','.yml')) { Exit-Guard $EXIT_INVALID 'DISCOVERY-EVIDENCE-TYPE-REFUSED' }
            $evidence.Add([pscustomobject][ordered]@{ path = $evPath; sha256 = (Get-FileSha256 $evPath); bytes = (Get-Item -LiteralPath $evPath).Length })
        }
        if ($evidence.Count -eq 0) { Exit-Guard $EXIT_INVALID 'DISCOVERY-EVIDENCE-REQUIRED' }

        $risk = if ($RiskLevel) { $RiskLevel } else { [string]$parent.risk_level }
        $profile = New-Profile -Risk $risk -ApprovedJson $ApprovedBudgetJson
        if ($null -eq $profile) { Exit-Guard $EXIT_INVALID 'SUCCESSOR-PROFILE-REQUIRES-APPROVAL' }
        $now = (Get-Date).ToString('o')
        $st = New-EmptyState -Id $TaskId -Risk $risk -Proj ([System.IO.Path]::GetFullPath($ProjectPath)) -Prov $(if ($Provider) { $Provider } else { [string]$parent.provider }) -Mod $(if ($Model) { $Model } else { [string]$parent.model }) -ProfileObj $profile -Status 'ACTIVE' -BootstrapActionCount 1 -BootstrapActionType 'budget-guard-start-successor' -BootstrapStartedAt $now -BootstrapExempt $true -BootstrapReason 'successor-task-created-from-terminal-parent'
        $lineage = [ordered]@{
            schema_version = 1
            relationship = 'successor'
            successor_task_id = $TaskId
            successor_project_path = [System.IO.Path]::GetFullPath($ProjectPath)
            parent_task_id = $ParentTaskId
            parent_status = [string]$parent.status
            parent_state_path = [System.IO.Path]::GetFullPath($parentStatePath)
            parent_state_sha256 = Get-FileSha256 $parentStatePath
            parent_checkpoint = [System.IO.Path]::GetFullPath($canonicalCheckpoint)
            parent_checkpoint_sha256 = Get-FileSha256 $canonicalCheckpoint
            continuation_reason = Get-SanitizedSummary $ContinuationReason 200
            authorized_by = Get-SanitizedSummary $AuthorizedBy 100
            authorization_timestamp = $authTs
            approval_id = $ContinuationApprovalId
            inherited_context = [ordered]@{ task_id = $ctxId; path = [System.IO.Path]::GetFullPath($contextPlan); sha256 = Get-FileSha256 $contextPlan }
            inherited_router = [ordered]@{ task_id = $routerId; path = [System.IO.Path]::GetFullPath($routerDecision); sha256 = Get-FileSha256 $routerDecision }
            inherited_discovery_evidence = [object[]]$evidence
            parent_usage_snapshot = [ordered]@{ tool_actions = Get-Counter $parent 'tool_action_count'; logical_cycles = Get-Counter $parent 'logical_cycle_count'; batch_subactions = Get-Counter $parent 'batch_subaction_count' }
            created_at = $now
        }
        $st.lineage = [pscustomobject]$lineage
        $runtimeArgsProvided = (-not [string]::IsNullOrWhiteSpace($GuardRuntimeVersion)) -or (-not [string]::IsNullOrWhiteSpace($GuardRuntimePath)) -or (-not [string]::IsNullOrWhiteSpace($GuardRuntimeEntrypointPath)) -or (-not [string]::IsNullOrWhiteSpace($GuardRuntimeHash))
        if ($runtimeArgsProvided) { $st.guard_runtime = Resolve-RuntimeRegistration -RuntimeVersion $GuardRuntimeVersion -RuntimePath $GuardRuntimePath -EntrypointPath $GuardRuntimeEntrypointPath -ExpectedEntrypointHash $GuardRuntimeHash }
        if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
        Write-JsonAtomic -Path (Join-Path $StateDir 'lineage.json') -Obj ([pscustomobject]$lineage)
        Write-Event -StateDir $StateDir -ActionName 'BOOTSTRAP_STARTED' -Detail 'bootstrap=1|type=budget-guard-start-successor'
        Write-Event -StateDir $StateDir -ActionName 'SUCCESSOR_CREATED' -Detail ($ParentTaskId + '|' + $ContinuationApprovalId)
        Ensure-V123BudgetInstances $st
        Write-TaskEvent -StateDir $StateDir -ActionName 'SUCCESSOR_CREATED' -Detail ('parent=' + $ParentTaskId) -InstanceId $st.current_budget_instance_id
        Save-State -StateDir $StateDir -State $st
        $initialCheckpoint = [ordered]@{ task_id = $TaskId; generated_at = $now; reason = 'SUCCESSOR_INITIALIZED'; parent_task_id = $ParentTaskId; parent_checkpoint = [System.IO.Path]::GetFullPath($canonicalCheckpoint); continuation_reason = $lineage.continuation_reason; budget_usage = [ordered]@{ tool_cycles = 0; tool_actions = 0; batch_subactions = 0 }; recommend_continue = 'yes' }
        Write-JsonAtomic -Path (Join-Path $StateDir 'checkpoint.json') -Obj ([pscustomobject]$initialCheckpoint)
        Write-Output ('OK|StartSuccessor|' + $TaskId + '|parent=' + $ParentTaskId)
        exit $EXIT_OK
    }
    'Resume' {
        $state = Load-State -StateDir $StateDir -Id $TaskId
        if ($state.status -eq 'CLOSED') { Exit-Guard $EXIT_INVALID 'CLOSED-CANNOT-RESUME' }
        if ($state.status -eq 'NEEDS_OWNER_APPROVAL') { Exit-Guard $EXIT_INVALID 'CANNOT-RESUME-NOT-STARTED' }
        if ($TerminalStatuses -contains $state.status) { Exit-Guard $EXIT_INVALID ('CANNOT-RESUME:' + $state.status) }
        if ($state.guard_runtime) {
            $resumeRuntimeFailure = Get-RuntimeIntegrityFailure $state.guard_runtime
            if ($resumeRuntimeFailure) { Exit-Guard $EXIT_INVALID ('RESUME-RUNTIME-INTEGRITY:' + $resumeRuntimeFailure) }
        }
        Save-State -StateDir $StateDir -State $state
        Write-Output ('OK|Resume|cycles=' + $state.counters.tool_cycles)
        exit $EXIT_OK
    }
    'ContinueBudget' {
        $state = Load-State -StateDir $StateDir -Id $TaskId
        Ensure-V123BudgetInstances $state
        if ($state.status -eq 'CLOSED') { Exit-Guard $EXIT_INVALID 'CLOSED-CANNOT-CONTINUE' }
        $stopPath = Join-Path $StateDir 'STOP_REQUIRED.json'
        if (-not (Test-Path -LiteralPath $stopPath)) { Exit-Guard $EXIT_INVALID 'NO-HARD-LIMIT-STOP' }
        $stop = Read-JsonFile -Path $stopPath -Required $true
        if ([string]$stop.status -ne 'STOP_REQUIRED' -or [string]$stop.reason -notmatch '^HARD_LIMIT:') { Exit-Guard $EXIT_INVALID 'NON-BUDGET-STOP-CANNOT-CONTINUE' }
        if ($state.status -notin @('STOP_REQUIRED','AUDIT_RECONCILED')) { Exit-Guard $EXIT_INVALID ('INVALID-CONTINUATION-STATE:' + $state.status) }
        if ($null -eq $state.audit -or -not [bool]$state.audit.reconciled -or [bool]$state.audit.audit_gap_detected) { Exit-Guard $EXIT_INVALID 'RECONCILE-REQUIRED' }
        if ((Get-OpenActionCount $state) -ne 0) { Exit-Guard $EXIT_INVALID 'OPEN-ACTIONS-CANNOT-CONTINUE' }
        if ($ContinuationApprovalSource -ne 'owner') { Exit-Guard $EXIT_INVALID 'CONTINUATION-REQUIRES-OWNER' }
        if (-not (Test-ApprovalId $ContinuationApprovalId)) { Exit-Guard $EXIT_INVALID 'INVALID-CONTINUATION-APPROVAL-ID' }
        if ([string]::IsNullOrWhiteSpace($AuthorizedBy)) { Exit-Guard $EXIT_INVALID 'AUTHORIZED-BY-REQUIRED' }
        if ([string]::IsNullOrWhiteSpace($AuthorizationTimestamp)) { Exit-Guard $EXIT_INVALID 'AUTHORIZATION-TIMESTAMP-REQUIRED' }
        try { $authTs = [datetimeoffset]::Parse($AuthorizationTimestamp).ToString('o') } catch { Exit-Guard $EXIT_INVALID 'INVALID-AUTHORIZATION-TIMESTAMP' }
        if (-not ($NoSecurityIncident -and $NoDataDamage -and $NoGitConflict -and $NoIrreversibleMigrationRisk)) { Exit-Guard $EXIT_INVALID 'CONTINUATION-SAFETY-ATTESTATION-REQUIRED' }
        $stopReason = [string]$stop.reason
        $derivedReason = if ($stopReason -match '^HARD_LIMIT:minutes=') { 'minutes' } elseif ($stopReason -match '^HARD_LIMIT:(input_tokens|output_tokens)=') { 'tokens' } elseif ($stopReason -match '^HARD_LIMIT:cost_cny=') { 'cost' } elseif ($stopReason -match '^HARD_LIMIT:tool_actions=') { 'tool_actions' } elseif ($stopReason -match '^HARD_LIMIT:tool_cycles=') { 'cycles' } else { '' }
        if (-not $derivedReason) { Exit-Guard $EXIT_INVALID 'UNKNOWN-STOP-REASON' }
        if ($ContinuationReason -notin @('minutes','tokens','cost','tool_actions','cycles') -or $ContinuationReason -ne $derivedReason) { Exit-Guard $EXIT_INVALID ('CONTINUATION-REASON-MISMATCH:' + $derivedReason) }
        $runtimeArgsProvided = (-not [string]::IsNullOrWhiteSpace($GuardRuntimeVersion)) -or (-not [string]::IsNullOrWhiteSpace($GuardRuntimePath)) -or (-not [string]::IsNullOrWhiteSpace($GuardRuntimeEntrypointPath)) -or (-not [string]::IsNullOrWhiteSpace($GuardRuntimeHash))
        $nextRuntimeMetadata = $null
        if ($runtimeArgsProvided) {
            $nextRuntimeMetadata = Resolve-RuntimeRegistration -RuntimeVersion $GuardRuntimeVersion -RuntimePath $GuardRuntimePath -EntrypointPath $GuardRuntimeEntrypointPath -ExpectedEntrypointHash $GuardRuntimeHash
        } elseif ($state.guard_runtime) {
            $continuationRuntimeFailure = Get-RuntimeIntegrityFailure $state.guard_runtime
            if ($continuationRuntimeFailure) { Exit-Guard $EXIT_INVALID ('CONTINUATION-RUNTIME-INTEGRITY:' + $continuationRuntimeFailure) }
        }

        $previousId = [string]$state.current_budget_instance_id
        $previousSequence = [int]$state.budget_instance_sequence
        $archiveDir = Join-Path $StateDir 'budget-instances'
        if (-not (Test-Path -LiteralPath $archiveDir)) { New-Item -ItemType Directory -Path $archiveDir -Force | Out-Null }
        $snapshotPath = Join-Path $archiveDir ($previousId + '.state.json')
        if (Test-Path -LiteralPath $snapshotPath) { Exit-Guard $EXIT_INVALID 'INSTANCE-SNAPSHOT-EXISTS' }
        $currentRecord = @($state.budget_instances) | Where-Object { [string]$_.budget_instance_id -eq $previousId } | Select-Object -First 1
        if ($null -eq $currentRecord) { Exit-Guard $EXIT_CORRUPT 'CURRENT-INSTANCE-MISSING' }
        $currentRecord.status = 'HARD_LIMIT'
        $currentRecord.finished_at = if ($stop.stopped_at) { [string]$stop.stopped_at } else { [string]$state.updated_at }
        $currentRecord.stop_reason = $stopReason
        $state.status = 'STOP_REQUIRED'
        $state.last_block_reason = $stopReason
        Update-CurrentBudgetInstance $state
        Write-JsonAtomic -Path $snapshotPath -Obj $state

        $eventsPath = Join-Path $StateDir 'events.jsonl'
        $taskEventsPath = Join-Path $StateDir 'task-events.jsonl'
        if (-not (Test-Path -LiteralPath $taskEventsPath) -and (Test-Path -LiteralPath $eventsPath)) { [System.IO.File]::Copy($eventsPath, $taskEventsPath, $false) }
        Write-TaskEvent -StateDir $StateDir -ActionName 'BUDGET_INSTANCE_STOPPED' -Detail $stopReason -InstanceId $previousId
        Write-TaskEvent -StateDir $StateDir -ActionName 'BUDGET_CONTINUATION_REQUESTED' -Detail ($ContinuationApprovalId + '|' + $ContinuationReason) -InstanceId $previousId
        Write-TaskEvent -StateDir $StateDir -ActionName 'BUDGET_CONTINUATION_AUTHORIZED' -Detail ((Get-SanitizedSummary $AuthorizedBy 100) + '|' + $authTs) -InstanceId $previousId
        if (Test-Path -LiteralPath $eventsPath) { Move-Item -LiteralPath $eventsPath -Destination (Join-Path $archiveDir ($previousId + '.events.jsonl')) }
        Move-Item -LiteralPath $stopPath -Destination (Join-Path $archiveDir ($previousId + '.STOP_REQUIRED.json'))
        $checkpointPath = Join-Path $StateDir 'checkpoint.json'
        if (Test-Path -LiteralPath $checkpointPath) { Move-Item -LiteralPath $checkpointPath -Destination (Join-Path $archiveDir ($previousId + '.checkpoint.json')) }

        $newSequence = $previousSequence + 1
        $newId = New-BudgetInstanceId $TaskId $newSequence
        $now = (Get-Date).ToString('o')
        $state.budget_instance_sequence = $newSequence
        $state.current_budget_instance_id = $newId
        $state.provider = if ($Provider) { $Provider } else { $state.provider }
        $state.model = if ($Model) { $Model } else { $state.model }
        $state.started_at = $now
        $state.updated_at = $now
        $state.status = 'ACTIVE'
        $state.counters = [pscustomobject][ordered]@{ tool_cycles = 0; logical_cycle_count = 0; tool_action_count = 0; batch_subaction_count = 0; failed_action_count = 0; cancelled_action_count = 0; blocked_action_count = 0; input_tokens = $null; output_tokens = $null; cached_input_tokens = $null; cost_cny = $null; usage_source = 'unavailable' }
        $state.command_records = @()
        $state.strategy_records = @()
        $state.read_records = @()
        $state.actions = @()
        $state.batch_records = @()
        $state.audit = [pscustomobject][ordered]@{ reconciled = $false; audit_gap_detected = $false; last_reconcile_at = $null; reconcile_id = $null; reconcile_source = $null }
        $state.last_block_reason = $null
        $state.last_warning = $null
        $state.last_checkpoint = $null
        $state.closed = $null
        if ($null -ne $nextRuntimeMetadata) { $state.guard_runtime = $nextRuntimeMetadata }
        $newRecord = New-BudgetInstanceRecord -State $state -Sequence $newSequence -InstanceId $newId -ContinuationFrom $previousId -ContinuationReasonValue $ContinuationReason -AuthorizedByValue (Get-SanitizedSummary $AuthorizedBy 100) -AuthorizationTime $authTs
        $state.budget_instances = @(@($state.budget_instances) + [pscustomobject]$newRecord)
        Write-Event -StateDir $StateDir -ActionName 'BUDGET_INSTANCE_CREATED' -Detail ($newId + '|from=' + $previousId)
        Write-Event -StateDir $StateDir -ActionName 'BUDGET_INSTANCE_STARTED' -Detail ($newId + '|provider=' + $state.provider + '|model=' + $state.model)
        Write-TaskEvent -StateDir $StateDir -ActionName 'BUDGET_INSTANCE_CREATED' -Detail ('sequence=' + $newSequence + '|from=' + $previousId) -InstanceId $newId
        Write-TaskEvent -StateDir $StateDir -ActionName 'BUDGET_INSTANCE_STARTED' -Detail ('provider=' + $state.provider + '|model=' + $state.model) -InstanceId $newId
        Save-State -StateDir $StateDir -State $state
        $index = [ordered]@{ task_id = $TaskId; current_budget_instance_id = $newId; budget_instances = $state.budget_instances; task_totals = $state.task_totals; provider_model_history = $state.provider_model_history; updated_at = (Get-Date).ToString('o') }
        Write-JsonAtomic -Path (Join-Path $archiveDir 'index.json') -Obj ([pscustomobject]$index)
        Write-Output ('OK|ContinueBudget|' + $newId + '|from=' + $previousId)
        exit $EXIT_OK
    }
    'RecordCycle' {
        $state = Load-State -StateDir $StateDir -Id $TaskId
        Assert-Running $state
        Ensure-V12Counters $state
        $state.counters.tool_cycles = [int]$state.counters.tool_cycles + 1
        $lc = Get-Counter $state 'logical_cycle_count'
        $state.counters.logical_cycle_count = $lc + 1
        Write-Event -StateDir $StateDir -ActionName 'RecordCycle' -Detail ('cycle=' + $state.counters.logical_cycle_count)
        Save-State -StateDir $StateDir -State $state
        Invoke-Check -StateDir $StateDir -State $state
        Write-Output ('OK|RecordCycle|' + $state.counters.logical_cycle_count)
        exit $EXIT_OK
    }
    'RecordCommand' {
        $state = Load-State -StateDir $StateDir -Id $TaskId
        Assert-Running $state
        $fp = Get-Fingerprint -Fp $CommandFingerprint -Cmd $Command
        $existing = $null
        foreach ($c in $state.command_records) { if ($c.fingerprint -eq $fp) { $existing = $c; break } }
        if ($null -ne $existing -and $existing.blocked) { Exit-Guard $EXIT_INVALID 'COMMAND-BLOCKED' }
        $maxFails = $state.thresholds.max_same_command_failures
        if ($null -eq $maxFails) { $maxFails = 2 }
        $blocked = $false
        if ($null -ne $existing) {
            $failCount = [int]$existing.consecutive_failures
            if ($Succeeded) { $failCount = 0 } else { $failCount = $failCount + 1 }
            if ($failCount -ge [int]$maxFails) { $blocked = $true }
            $existing.consecutive_failures = $failCount
            $existing.last_exit_code = $CmdExitCode
            $existing.last_at = (Get-Date).ToString('o')
            $existing.succeeded = [bool]$Succeeded
            $existing.blocked = $blocked
        } else {
            $failCount = if ($Succeeded) { 0 } else { 1 }
            $blocked = ($failCount -ge [int]$maxFails)
            $state.command_records = @($state.command_records) + [ordered]@{
                fingerprint = $fp
                consecutive_failures = $failCount
                last_exit_code = $CmdExitCode
                last_at = (Get-Date).ToString('o')
                succeeded = [bool]$Succeeded
                blocked = $blocked
            }
        }
        Write-Event -StateDir $StateDir -ActionName 'RecordCommand' -Detail ('fp=' + $fp.Substring(0, 12))
        Save-State -StateDir $StateDir -State $state
        if ($blocked) { Invoke-Check -StateDir $StateDir -State $state }
        Write-Output ('OK|RecordCommand|' + $fp.Substring(0, 12))
        exit $EXIT_OK
    }
    'RecordStrategy' {
        $state = Load-State -StateDir $StateDir -Id $TaskId
        Assert-Running $state
        if ([string]::IsNullOrWhiteSpace($StrategyId)) { Exit-Guard $EXIT_INVALID 'NO-STRATEGY-ID' }
        if ($StrategyId -notmatch '^[A-Za-z0-9_.-]+$') { Exit-Guard $EXIT_INVALID 'INVALID-STRATEGY-ID' }
        $existing = $null
        foreach ($st in $state.strategy_records) { if ($st.strategy_id -eq $StrategyId) { $existing = $st; break } }
        if ($null -ne $existing -and $existing.blocked) { Exit-Guard $EXIT_INVALID 'STRATEGY-BLOCKED' }
        $maxFails = $state.thresholds.max_same_strategy_failures
        if ($null -eq $maxFails) { $maxFails = 2 }
        $blocked = $false
        if ($null -ne $existing) {
            $failCount = [int]$existing.consecutive_failures
            if ($StrategySucceeded) { $failCount = 0 } else { $failCount = $failCount + 1 }
            if ($failCount -ge [int]$maxFails) { $blocked = $true }
            $existing.consecutive_failures = $failCount
            $existing.last_at = (Get-Date).ToString('o')
            $existing.succeeded = [bool]$StrategySucceeded
            $existing.blocked = $blocked
        } else {
            $failCount = if ($StrategySucceeded) { 0 } else { 1 }
            $blocked = ($failCount -ge [int]$maxFails)
            $state.strategy_records = @($state.strategy_records) + [ordered]@{
                strategy_id = $StrategyId
                consecutive_failures = $failCount
                last_at = (Get-Date).ToString('o')
                succeeded = [bool]$StrategySucceeded
                blocked = $blocked
            }
        }
        Write-Event -StateDir $StateDir -ActionName 'RecordStrategy' -Detail ('strategy=' + $StrategyId)
        Save-State -StateDir $StateDir -State $state
        if ($blocked) { Invoke-Check -StateDir $StateDir -State $state }
        Write-Output ('OK|RecordStrategy|' + $StrategyId)
        exit $EXIT_OK
    }
    'RecordRead' {
        $state = Load-State -StateDir $StateDir -Id $TaskId
        Assert-Running $state
        if ([string]::IsNullOrWhiteSpace($FilePath)) { Exit-Guard $EXIT_INVALID 'NO-FILE-PATH' }
        $full = [System.IO.Path]::GetFullPath($FilePath)
        $hash = $ContentSha256
        if ($hash) {
            if ($hash -notmatch '^[A-Fa-f0-9]{64}$') { Exit-Guard $EXIT_INVALID 'INVALID-CONTENT-HASH' }
            $hash = $hash.ToLowerInvariant()
        } else {
            if (-not (Test-Path -LiteralPath $full)) { Exit-Guard $EXIT_INVALID 'FILE-NOT-FOUND' }
            $sha = [System.Security.Cryptography.SHA256]::Create()
            $fs = [System.IO.File]::OpenRead($full)
            try { $hash = ([System.BitConverter]::ToString($sha.ComputeHash($fs))).Replace('-', '').ToLowerInvariant() } finally { $fs.Dispose() }
        }
        $rec = $null
        foreach ($r in $state.read_records) { if ($r.path -eq $full) { $rec = $r; break } }
        $maxReads = $state.thresholds.max_unchanged_file_reads
        if ($null -eq $maxReads) { $maxReads = 2 }
        $blocked = $false
        if ($null -ne $rec) {
            if ($rec.sha256 -eq $hash) {
                $rec.count = [int]$rec.count + 1
                $rec.unchanged = $true
            } else {
                $rec.count = 1
                $rec.sha256 = $hash
                $rec.unchanged = $false
            }
            $rec.last_at = (Get-Date).ToString('o')
            if ($rec.count -gt [int]$maxReads) { $blocked = $true; $rec.blocked = $true }
        } else {
            $state.read_records = @($state.read_records) + [ordered]@{
                path = $full
                sha256 = $hash
                count = 1
                unchanged = $false
                blocked = $false
                last_at = (Get-Date).ToString('o')
            }
        }
        Write-Event -StateDir $StateDir -ActionName 'RecordRead' -Detail 'recorded'
        Save-State -StateDir $StateDir -State $state
        if ($blocked) { Invoke-Check -StateDir $StateDir -State $state }
        Write-Output 'OK|RecordRead'
        exit $EXIT_OK
    }
    'RecordUsage' {
        $state = Load-State -StateDir $StateDir -Id $TaskId
        Assert-Running $state
        $hasData = ($InputTokens -ge 0) -or ($OutputTokens -ge 0) -or ($CachedInputTokens -ge 0) -or ($CostCny -ge 0)
        if (-not $hasData) {
            $state.counters.usage_source = if ($UsageSource) { $UsageSource } else { 'unavailable' }
            Write-Event -StateDir $StateDir -ActionName 'RecordUsage' -Detail 'no-external-data'
        } else {
            if (-not $UsageSource) { Exit-Guard $EXIT_INVALID 'USAGE-SOURCE-REQUIRED' }
            if ($InputTokens -ge 0) {
                $state.counters.input_tokens = if ($null -eq $state.counters.input_tokens) { $InputTokens } else { $state.counters.input_tokens + $InputTokens }
            }
            if ($OutputTokens -ge 0) {
                $state.counters.output_tokens = if ($null -eq $state.counters.output_tokens) { $OutputTokens } else { $state.counters.output_tokens + $OutputTokens }
            }
            if ($CachedInputTokens -ge 0) {
                $state.counters.cached_input_tokens = if ($null -eq $state.counters.cached_input_tokens) { $CachedInputTokens } else { $state.counters.cached_input_tokens + $CachedInputTokens }
            }
            if ($CostCny -ge 0) {
                $state.counters.cost_cny = if ($null -eq $state.counters.cost_cny) { $CostCny } else { [math]::Round([double]$state.counters.cost_cny + $CostCny, 4) }
            }
            $state.counters.usage_source = $UsageSource
            Write-Event -StateDir $StateDir -ActionName 'RecordUsage' -Detail 'recorded'
        }
        Save-State -StateDir $StateDir -State $state
        Write-Output 'OK|RecordUsage'
        exit $EXIT_OK
    }
    'RegisterRuntime' {
        $state = Load-State -StateDir $StateDir -Id $TaskId
        Assert-Running $state
        if (-not ($state.PSObject.Properties.Name -contains 'guard_runtime')) {
            $state | Add-Member -NotePropertyName 'guard_runtime' -NotePropertyValue $null -Force
        }
        $state.guard_runtime = Resolve-RuntimeRegistration -RuntimeVersion $GuardRuntimeVersion -RuntimePath $GuardRuntimePath -EntrypointPath $GuardRuntimeEntrypointPath -ExpectedEntrypointHash $GuardRuntimeHash
        Save-State -StateDir $StateDir -State $state
        Write-Event -StateDir $StateDir -ActionName 'RUNTIME_REGISTERED' -Detail ($GuardRuntimeVersion + '|' + ([string]$state.guard_runtime.hash).Substring(0, 12))
        Write-Output ('OK|RegisterRuntime|' + $GuardRuntimeVersion)
        exit $EXIT_OK
    }
    'MigrateRuntimeContract' {
        $state = Load-State -StateDir $StateDir -Id $TaskId
        if ($null -eq $state.guard_runtime) { Exit-Guard $EXIT_INVALID 'NO-RUNTIME-METADATA' }
        if ($state.guard_runtime.PSObject.Properties.Name -contains 'entrypoint_path') {
            $existingFailure = Get-RuntimeIntegrityFailure $state.guard_runtime
            if ($existingFailure) { Exit-Guard $EXIT_INVALID ('RUNTIME-MIGRATION-UNSAFE:' + $existingFailure) }
            Write-Output ('OK|MigrateRuntimeContract|ALREADY-COMPLIANT|' + $TaskId)
            exit $EXIT_OK
        }

        $oldPath = [System.IO.Path]::GetFullPath([string]$state.guard_runtime.path)
        $oldStatus = [string]$state.status
        $migrated = Resolve-RuntimeRegistration -RuntimeVersion ([string]$state.guard_runtime.version) -RuntimePath $oldPath -ExpectedEntrypointHash ([string]$state.guard_runtime.hash)
        if (-not ($state.PSObject.Properties.Name -contains 'runtime_migrations')) { $state | Add-Member -NotePropertyName 'runtime_migrations' -NotePropertyValue @() -Force }
        $migration = [pscustomobject][ordered]@{
            event = 'RUNTIME_PATH_CONTRACT_MIGRATED'
            old_path = $oldPath
            new_runtime_root = [string]$migrated.path
            new_entrypoint_path = [string]$migrated.entrypoint_path
            runtime_version = [string]$migrated.version
            migrated_at = (Get-Date).ToString('o')
            migration_reason = 'legacy-path-contract-safely-verified'
            previous_status = $oldStatus
        }
        $state.runtime_migrations = @(@($state.runtime_migrations) + $migration)
        $state.guard_runtime = $migrated
        if ($oldStatus -eq 'BLOCKED_RUNTIME_TAMPERED') {
            $state.status = 'ACTIVE'
            $state.last_block_reason = $null
        }
        Save-State -StateDir $StateDir -State $state
        Write-Event -StateDir $StateDir -ActionName 'RUNTIME_PATH_CONTRACT_MIGRATED' -Detail ($oldPath + '|' + $migrated.path + '|' + $migrated.entrypoint_path + '|' + $migrated.version)
        Write-Output ('OK|MigrateRuntimeContract|' + $TaskId + '|' + $migrated.path)
        exit $EXIT_OK
    }
    'BeginAction' {
        $state = Load-State -StateDir $StateDir -Id $TaskId
        Assert-Running $state
        Ensure-V12Counters $state
        if (-not (Test-ActionId $ActionId)) { Exit-Guard $EXIT_INVALID 'INVALID-ACTION-ID' }
        if ($ValidActionTypes -notcontains $ActionType) { Exit-Guard $EXIT_INVALID ('INVALID-ACTION-TYPE:' + $ActionType) }
        if ([string]::IsNullOrWhiteSpace($Description)) { Exit-Guard $EXIT_INVALID 'NO-DESCRIPTION' }
        $dup = @($state.actions) | Where-Object { $_.action_id -eq $ActionId } | Select-Object -First 1
        if ($null -ne $dup) { Exit-Guard $EXIT_INVALID 'ACTION-ALREADY-STARTED' }
        $expected = if ($ExpectedSubActionCount -ge 0) { $ExpectedSubActionCount } else { 0 }
        $paths = New-Object System.Collections.Generic.List[string]
        foreach ($rp in @($RelatedPaths)) {
            if ([string]::IsNullOrWhiteSpace($rp)) { continue }
            $paths.Add((Get-SanitizedSummary $rp 200))
            if ($paths.Count -ge 20) { break }
        }
        $rec = [ordered]@{
            action_id = $ActionId
            action_type = $ActionType
            description_fingerprint = (Get-Sha256 $Description)
            description_summary = (Get-SanitizedSummary $Description 200)
            expected_subaction_count = $expected
            related_paths = @($paths)
            status = 'started'
            outcome = $null
            exit_code = $null
            actual_subaction_count = 0
            result_summary = $null
            started_at = (Get-Date).ToString('o')
            ended_at = $null
        }
        $state.actions = @(@($state.actions) + ([pscustomobject]$rec))
        Save-State -StateDir $StateDir -State $state
        Write-Event -StateDir $StateDir -ActionName 'ACTION_STARTED' -Detail ($ActionId + '|' + $ActionType)
        Write-Output ('OK|BeginAction|' + $ActionId)
        exit $EXIT_OK
    }
    'EndAction' {
        $state = Load-State -StateDir $StateDir -Id $TaskId
        Assert-Running $state
        Ensure-V12Counters $state
        if (-not (Test-ActionId $ActionId)) { Exit-Guard $EXIT_INVALID 'INVALID-ACTION-ID' }
        if ($ValidActionOutcomes -notcontains $Outcome) { Exit-Guard $EXIT_INVALID ('INVALID-OUTCOME:' + $Outcome) }
        $idx = -1
        $arr = @($state.actions)
        for ($i = 0; $i -lt $arr.Count; $i++) {
            if ([string]$arr[$i].action_id -eq $ActionId -and [string]$arr[$i].status -eq 'started') { $idx = $i; break }
        }
        if ($idx -lt 0) { Exit-Guard $EXIT_INVALID 'ACTION-NOT-FOUND-OR-CLOSED' }
        $actual = if ($ActualSubActionCount -ge 0) { $ActualSubActionCount } else { 0 }
        $arr[$idx].status = 'ended'
        $arr[$idx].outcome = $Outcome
        $arr[$idx].exit_code = if ($ExitCode -ge 0) { $ExitCode } else { $null }
        $arr[$idx].actual_subaction_count = $actual
        $arr[$idx].result_summary = Get-SanitizedSummary $ResultSummary 200
        $arr[$idx].ended_at = (Get-Date).ToString('o')
        $state.actions = @($arr)
        # V1.2 收口：只有真实执行（succeeded/failed）的动作计入 ToolActionCount；
        # cancelled/blocked 表示执行前取消或被门禁阻止，不计入工具动作与批处理子动作。
        if ($Outcome -in @('succeeded', 'failed')) {
            $ta = Get-Counter $state 'tool_action_count'
            $state.counters.tool_action_count = $ta + 1
            $bs = Get-Counter $state 'batch_subaction_count'
            $state.counters.batch_subaction_count = $bs + $actual
        } elseif ($Outcome -eq 'cancelled') {
            $cc = Get-Counter $state 'cancelled_action_count'
            $state.counters.cancelled_action_count = $cc + 1
        } elseif ($Outcome -eq 'blocked') {
            $bc = Get-Counter $state 'blocked_action_count'
            $state.counters.blocked_action_count = $bc + 1
        }
        if ($Outcome -eq 'failed') {
            $fa = Get-Counter $state 'failed_action_count'
            $state.counters.failed_action_count = $fa + 1
        }
        Save-State -StateDir $StateDir -State $state
        Write-Event -StateDir $StateDir -ActionName 'ACTION_ENDED' -Detail ($ActionId + '|' + $Outcome + '|actions=' + $state.counters.tool_action_count + '|batch=' + $state.counters.batch_subaction_count)
        $code = Invoke-Check -StateDir $StateDir -State $state
        Write-Output ('OK|EndAction|' + $ActionId + '|' + $Outcome)
        exit $code
    }
    'RecordBatch' {
        $state = Load-State -StateDir $StateDir -Id $TaskId
        Assert-Running $state
        Ensure-V12Counters $state
        if (-not (Test-ActionId $ActionId)) { Exit-Guard $EXIT_INVALID 'INVALID-ACTION-ID' }
        if ($ValidBatchTypes -notcontains $BatchType) { Exit-Guard $EXIT_INVALID ('INVALID-BATCH-TYPE:' + $BatchType) }
        if ($RequestedCount -lt 0 -or $CompletedCount -lt 0 -or $FailedCount -lt 0) { Exit-Guard $EXIT_INVALID 'INVALID-BATCH-COUNTS' }
        $action = @($state.actions) | Where-Object { $_.action_id -eq $ActionId } | Select-Object -First 1
        if ($null -eq $action) { Exit-Guard $EXIT_INVALID 'ACTION-NOT-FOUND' }
        $mismatch = (($CompletedCount + $FailedCount) -ne $RequestedCount)
        $rec = [ordered]@{
            action_id = $ActionId
            batch_type = $BatchType
            requested_count = $RequestedCount
            completed_count = $CompletedCount
            failed_count = $FailedCount
            item_manifest_path = (Get-SanitizedSummary $ItemManifestPath 200)
            count_mismatch = $mismatch
            recorded_at = (Get-Date).ToString('o')
        }
        $state.batch_records = @(@($state.batch_records) + ([pscustomobject]$rec))
        if ($mismatch) {
            Set-StateWarning -State $state -Value ('BATCH_COUNT_MISMATCH:' + $ActionId)
            Write-Event -StateDir $StateDir -ActionName 'BATCH_COUNT_MISMATCH' -Detail ($ActionId + '|req=' + $RequestedCount + '|done=' + ($CompletedCount + $FailedCount))
        } else {
            Set-StateWarning -State $state -Value ''
            Write-Event -StateDir $StateDir -ActionName 'BATCH_RECORDED' -Detail ($ActionId + '|req=' + $RequestedCount + '|done=' + ($CompletedCount + $FailedCount) + '|failed=' + $FailedCount)
        }
        Save-State -StateDir $StateDir -State $state
        if ($mismatch) {
            Write-Output ('BATCH|BATCH_COUNT_MISMATCH|' + $ActionId)
            exit $EXIT_INVALID
        }
        Write-Output ('OK|RecordBatch|' + $ActionId)
        exit $EXIT_OK
    }
    'Reconcile' {
        $state = Load-State -StateDir $StateDir -Id $TaskId
        Ensure-V12Counters $state
        if ($null -eq $state.audit) {
            $state.audit = [pscustomobject]@{ reconciled = $false; audit_gap_detected = $false; last_reconcile_at = $null; reconcile_id = $null; reconcile_source = $null }
        }
        if (-not (Test-ActionId $ReconcileId)) { Exit-Guard $EXIT_INVALID 'INVALID-RECONCILE-ID' }
        if ([string]::IsNullOrWhiteSpace($ReconcileSource)) { Exit-Guard $EXIT_INVALID 'NO-RECONCILE-SOURCE' }
        if ($DeclaredToolActions -lt 0 -or $DeclaredLogicalCycles -lt 0 -or $DeclaredBatchSubActions -lt 0) { Exit-Guard $EXIT_INVALID 'INVALID-DECLARED-COUNTS' }
        if ([string]$state.status -eq 'AUDIT_RECONCILED') {
            if (-not [bool]$state.audit.reconciled -or [bool]$state.audit.audit_gap_detected -or (Get-OpenActionCount $state) -ne 0) { Exit-Guard $EXIT_INVALID 'TERMINAL-AUDIT-INVALID' }
            $lineageFailure = Get-LineageValidationFailure $state
            if ($lineageFailure) { Exit-Guard $EXIT_AUDIT_GAP ('LINEAGE-' + $lineageFailure) }
            $toolActions = Get-Counter $state 'tool_action_count'
            $logical = Get-Counter $state 'logical_cycle_count'
            $batchSubs = Get-Counter $state 'batch_subaction_count'
            if ($DeclaredToolActions -ne $toolActions -or $DeclaredLogicalCycles -ne $logical -or $DeclaredBatchSubActions -ne $batchSubs) { Exit-Guard $EXIT_INVALID 'TERMINAL-RECONCILE-COUNTS-IMMUTABLE' }
            Write-Output ('OK|Reconcile|' + $TaskId + '|actions=' + $toolActions + '|cycles=' + $logical + '|batch=' + $batchSubs + '|idempotent=True')
            exit $EXIT_OK
        }
        $gaps = New-Object System.Collections.Generic.List[string]
        Ensure-V12Bootstrap $state $StateDir
        $bsCount = if ($state.PSObject.Properties.Name -contains 'bootstrap_action_count') { [int]$state.bootstrap_action_count } else { 0 }
        $bsType = if ($state.PSObject.Properties.Name -contains 'bootstrap_action_type') { [string]$state.bootstrap_action_type } else { '' }
        if ($bsCount -ne 1) { $gaps.Add('BOOTSTRAP-COUNT=' + $bsCount) }
        if ($bsType -notin @('budget-guard-start','budget-guard-start-successor')) { $gaps.Add('BOOTSTRAP-TYPE=' + $bsType) }
        if ($DeclaredPreInitActionCount -ge 0) {
            if ($DeclaredPreInitActionCount -ne 1) { $gaps.Add('DECLARED-PREINIT=' + $DeclaredPreInitActionCount) }
            if ($DeclaredPreInitActionCount -ne $bsCount) { $gaps.Add('PREINIT-UNREGISTERED=' + ($DeclaredPreInitActionCount - $bsCount)) }
        }
        $open = Get-OpenActionCount $state
        $ended = Get-EndedActionCount $state
        $evStarted = Count-Events -StateDir $StateDir -ActionName 'ACTION_STARTED'
        $evEnded = Count-Events -StateDir $StateDir -ActionName 'ACTION_ENDED'
        $evBatch = Count-Events -StateDir $StateDir -ActionName 'BATCH_RECORDED'
        $toolActions = Get-Counter $state 'tool_action_count'
        $logical = Get-Counter $state 'logical_cycle_count'
        $batchSubs = Get-Counter $state 'batch_subaction_count'
        $executedRec = @($state.actions | Where-Object { $_.status -eq 'ended' -and $_.outcome -in @('succeeded', 'failed') }).Count
        $cancelledRec = @($state.actions | Where-Object { $_.status -eq 'ended' -and $_.outcome -eq 'cancelled' }).Count
        $blockedRec = @($state.actions | Where-Object { $_.status -eq 'ended' -and $_.outcome -eq 'blocked' }).Count
        $cancelledCtr = Get-Counter $state 'cancelled_action_count'
        $blockedCtr = Get-Counter $state 'blocked_action_count'
        if ($open -gt 0) { $gaps.Add('OPEN-ACTIONS=' + $open) }
        if ($evStarted -ne ($open + $ended)) { $gaps.Add('EVENT-STARTED-MISMATCH') }
        if ($evEnded -ne $ended) { $gaps.Add('EVENT-ENDED-MISMATCH') }
        if (@($state.batch_records).Count -ne $evBatch) { $gaps.Add('BATCH-RECORD-MISMATCH') }
        if ($DeclaredToolActions -gt $toolActions) { $gaps.Add('DECLARED-TOOL-ACTIONS-EXCEED') }
        if ($DeclaredLogicalCycles -gt $logical) { $gaps.Add('DECLARED-LOGICAL-CYCLES-EXCEED') }
        if ($DeclaredBatchSubActions -gt $batchSubs) { $gaps.Add('DECLARED-BATCH-SUBACTIONS-EXCEED') }
        if ($DeclaredToolActions -lt $toolActions) { $gaps.Add('COUNTER-REGRESSION-TOOL-ACTIONS') }
        if ($DeclaredLogicalCycles -lt $logical) { $gaps.Add('COUNTER-REGRESSION-LOGICAL-CYCLES') }
        if ($DeclaredBatchSubActions -lt $batchSubs) { $gaps.Add('COUNTER-REGRESSION-BATCH-SUBACTIONS') }
        if ($executedRec -gt 0 -and $toolActions -eq 0) { $gaps.Add('EXECUTED-ACTIONS-ZERO-WITH-EVENTS') }
        if ($executedRec -ne $toolActions) { $gaps.Add('EXECUTED-ACTION-COUNT-MISMATCH=' + $executedRec + '/' + $toolActions) }
        if ($cancelledRec -ne $cancelledCtr) { $gaps.Add('CANCELLED-COUNT-MISMATCH=' + $cancelledRec + '/' + $cancelledCtr) }
        if ($blockedRec -ne $blockedCtr) { $gaps.Add('BLOCKED-COUNT-MISMATCH=' + $blockedRec + '/' + $blockedCtr) }
        $lineageFailure = Get-LineageValidationFailure $state
        if ($lineageFailure) { $gaps.Add('LINEAGE-' + $lineageFailure) }
        if ($gaps.Count -gt 0) {
            $state.status = 'AUDIT_GAP_DETECTED'
            $state.audit.reconciled = $false
            $state.audit.audit_gap_detected = $true
            $state.audit.last_reconcile_at = (Get-Date).ToString('o')
            $state.audit.reconcile_id = $ReconcileId
            $state.audit.reconcile_source = $ReconcileSource
            Save-State -StateDir $StateDir -State $state
            $gapJson = [ordered]@{
                task_id = $TaskId
                detected_at = (Get-Date).ToString('o')
                reconcile_id = $ReconcileId
                reconcile_source = $ReconcileSource
                gaps = @($gaps)
                declared = [ordered]@{ tool_actions = $DeclaredToolActions; logical_cycles = $DeclaredLogicalCycles; batch_subactions = $DeclaredBatchSubActions }
                counters = [ordered]@{ tool_actions = $toolActions; logical_cycles = $logical; batch_subactions = $batchSubs; cancelled_actions = $cancelledCtr; blocked_actions = $blockedCtr; open_actions = $open }
                bootstrap = [ordered]@{ action_count = $bsCount; action_type = $bsType; declared_preinit = $DeclaredPreInitActionCount; preinit_unregistered = $(if ($DeclaredPreInitActionCount -ge 0) { [math]::Max(0, $DeclaredPreInitActionCount - $bsCount) } else { -1 }) }
            }
            Write-JsonAtomic -Path (Join-Path $StateDir 'audit-gap.json') -Obj ([pscustomobject]$gapJson)
            Write-Event -StateDir $StateDir -ActionName 'AUDIT_GAP_DETECTED' -Detail (($gaps -join ';'))
            Write-CheckpointFile -StateDir $StateDir -State $state -Reason 'audit-gap' -Blocker ($gaps -join ';')
            Write-Output ('RECONCILE|AUDIT_GAP_DETECTED|' + $TaskId + '|' + ($gaps -join ';'))
            exit $EXIT_AUDIT_GAP
        }
        $state.status = 'AUDIT_RECONCILED'
        $state.audit.reconciled = $true
        $state.audit.audit_gap_detected = $false
        $state.audit.last_reconcile_at = (Get-Date).ToString('o')
        $state.audit.reconcile_id = $ReconcileId
        $state.audit.reconcile_source = $ReconcileSource
        Set-StateWarning -State $state -Value ''
        Save-State -StateDir $StateDir -State $state
        Write-Event -StateDir $StateDir -ActionName 'RECONCILE_SUCCEEDED' -Detail ($ReconcileId + '|actions=' + $toolActions + '|cycles=' + $logical + '|batch=' + $batchSubs)
        Write-Output ('OK|Reconcile|' + $TaskId + '|actions=' + $toolActions + '|cycles=' + $logical + '|batch=' + $batchSubs)
        exit $EXIT_OK
    }
    'AuditStatus' {
        $state = Load-State -StateDir $StateDir -Id $TaskId
        Ensure-V12Counters $state
        Ensure-V12Bootstrap $state $StateDir
        $bsCount = if ($state.PSObject.Properties.Name -contains 'bootstrap_action_count') { [int]$state.bootstrap_action_count } else { 0 }
        $bsType = if ($state.PSObject.Properties.Name -contains 'bootstrap_action_type') { [string]$state.bootstrap_action_type } else { '' }
        $bsValid = ($bsCount -eq 1 -and $bsType -in @('budget-guard-start','budget-guard-start-successor'))
        $preInitUnreg = if ($bsValid) { 0 } else { 1 }
        $open = Get-OpenActionCount $state
        $failed = Get-Counter $state 'failed_action_count'
        $toolActions = Get-Counter $state 'tool_action_count'
        $logical = Get-Counter $state 'logical_cycle_count'
        $batchSubs = Get-Counter $state 'batch_subaction_count'
        $cancelled = Get-Counter $state 'cancelled_action_count'
        $blocked = Get-Counter $state 'blocked_action_count'
        $reconciled = if ($null -ne $state.audit) { [bool]$state.audit.reconciled } else { $false }
        $gap = if ($null -ne $state.audit) { [bool]$state.audit.audit_gap_detected } else { $false }
        $lastRec = if ($null -ne $state.audit -and $state.audit.last_reconcile_at) { [string]$state.audit.last_reconcile_at } else { 'none' }
        $elapsed = Get-ElapsedMinutes $state
        $t = $state.thresholds
        $logicalP = Get-Percent $logical $t.hard_tool_cycles
        $timeP = Get-Percent $elapsed $t.hard_minutes
        $actionP = if ($null -ne $t.hard_tool_actions) { Get-Percent $toolActions $t.hard_tool_actions } else { -1 }
        $batchP = if ($null -ne $t.hard_batch_subactions) { Get-Percent $batchSubs $t.hard_batch_subactions } else { -1 }
        $eff = $logicalP
        if ($timeP -gt $eff) { $eff = $timeP }
        if ($actionP -ge 0 -and $actionP -gt $eff) { $eff = $actionP }
        if ($batchP -ge 0 -and $batchP -gt $eff) { $eff = $batchP }
        Write-Output ('TaskId=' + $state.task_id)
        Write-Output ('Status=' + $state.status)
        Write-Output ('LogicalCycleCount=' + $logical)
        Write-Output ('ToolActionCount=' + $toolActions)
        Write-Output ('BatchSubActionCount=' + $batchSubs)
        Write-Output ('OpenActionCount=' + $open)
        Write-Output ('FailedActionCount=' + $failed)
        Write-Output ('CancelledActionCount=' + $cancelled)
        Write-Output ('BlockedActionCount=' + $blocked)
        Write-Output ('BootstrapActionCount=' + $bsCount)
        Write-Output ('BootstrapActionType=' + $bsType)
        Write-Output ('BootstrapValid=' + $bsValid)
        Write-Output ('PreInitUnregisteredActionCount=' + $preInitUnreg)
        Write-Output ('Reconciled=' + $reconciled)
        Write-Output ('AuditGapDetected=' + $gap)
        Write-Output ('LastReconcileAt=' + $lastRec)
        Write-Output ('EffectiveBudgetPercentage=' + $eff)
        $isSuccessor = ($state.PSObject.Properties.Name -contains 'lineage' -and $null -ne $state.lineage)
        $lineageFailure = if ($isSuccessor) { Get-LineageValidationFailure $state } else { '' }
        Write-Output ('IsSuccessor=' + $isSuccessor)
        Write-Output ('ParentTaskId=' + $(if ($isSuccessor) { [string]$state.lineage.parent_task_id } else { 'none' }))
        Write-Output ('ParentCheckpoint=' + $(if ($isSuccessor) { [string]$state.lineage.parent_checkpoint } else { 'none' }))
        Write-Output ('ContinuationReason=' + $(if ($isSuccessor) { [string]$state.lineage.continuation_reason } else { 'none' }))
        Write-Output ('LineageValid=' + $(if ($isSuccessor) { -not [bool]$lineageFailure } else { $true }))
        Write-Output ('LineageFailure=' + $(if ($lineageFailure) { $lineageFailure } else { 'none' }))
        exit $EXIT_OK
    }
    'Check' {
        $state = Load-State -StateDir $StateDir -Id $TaskId
        Assert-Running $state
        $code = Invoke-Check -StateDir $StateDir -State $state
        Write-Output ('OK|Check|' + $state.status)
        exit $code
    }
    'Status' {
        $state = Load-State -StateDir $StateDir -Id $TaskId
        Ensure-V12Counters $state
        $elapsed = Get-ElapsedMinutes $state
        $t = $state.thresholds
        $logical = Get-Counter $state 'logical_cycle_count'
        $toolActions = Get-Counter $state 'tool_action_count'
        $batchSubs = Get-Counter $state 'batch_subaction_count'
        $cycleP = Get-Percent $logical $t.hard_tool_cycles
        $timeP = Get-Percent $elapsed $t.hard_minutes
        $actionP = if ($null -ne $t.hard_tool_actions) { Get-Percent $toolActions $t.hard_tool_actions } else { -1 }
        $batchP = if ($null -ne $t.hard_batch_subactions) { Get-Percent $batchSubs $t.hard_batch_subactions } else { -1 }
        $tokenP = -1
        if ($null -ne $t.hard_input_tokens -and $null -ne $state.counters.input_tokens) { $tokenP = Get-Percent $state.counters.input_tokens $t.hard_input_tokens }
        $costP = -1
        if ($null -ne $t.hard_cost_cny -and $null -ne $state.counters.cost_cny) { $costP = Get-Percent $state.counters.cost_cny $t.hard_cost_cny }
        $effP = $cycleP
        if ($timeP -gt $effP) { $effP = $timeP }
        if ($actionP -ge 0 -and $actionP -gt $effP) { $effP = $actionP }
        if ($batchP -ge 0 -and $batchP -gt $effP) { $effP = $batchP }
        if ($tokenP -ge 0 -and $tokenP -gt $effP) { $effP = $tokenP }
        if ($costP -ge 0 -and $costP -gt $effP) { $effP = $costP }
        $usageAvail = if ($state.counters.usage_source -and $state.counters.usage_source -ne 'unavailable') { 'available' } else { 'unavailable' }
        Write-Output ('TaskId=' + $state.task_id)
        Write-Output ('RiskLevel=' + $state.risk_level)
        Write-Output ('Provider=' + $state.provider)
        Write-Output ('Model=' + $state.model)
        Write-Output ('Status=' + $state.status)
        Write-Output ('ToolCycles=' + $logical)
        Write-Output ('LogicalCycleCount=' + $logical)
        Write-Output ('ToolActionCount=' + $toolActions)
        Write-Output ('BatchSubActionCount=' + $batchSubs)
        Write-Output ('ElapsedMinutes=' + [math]::Round($elapsed, 1))
        Write-Output ('ToolCyclePercentage=' + $cycleP)
        Write-Output ('LogicalCyclePercentage=' + $cycleP)
        Write-Output ('ToolActionPercentage=' + $(if ($actionP -ge 0) { $actionP } else { 'unavailable' }))
        Write-Output ('BatchSubActionPercentage=' + $(if ($batchP -ge 0) { $batchP } else { 'unavailable' }))
        Write-Output ('TimePercentage=' + $timeP)
        Write-Output ('TokenPercentage=' + $(if ($tokenP -ge 0) { $tokenP } else { 'unavailable' }))
        Write-Output ('CostPercentage=' + $(if ($costP -ge 0) { $costP } else { 'unavailable' }))
        Write-Output ('EffectiveBudgetPercentage=' + $effP)
        $block = if ($state.last_block_reason) { $state.last_block_reason } else { 'none' }
        Write-Output ('LastBlockReason=' + $block)
        $rtv = if ($state.guard_runtime -and $state.guard_runtime.version) { [string]$state.guard_runtime.version } else { 'none' }
        $rtp = if ($state.guard_runtime -and $state.guard_runtime.path) { [string]$state.guard_runtime.path } else { 'none' }
        $rte = if ($state.guard_runtime -and $state.guard_runtime.entrypoint_path) { [string]$state.guard_runtime.entrypoint_path } else { 'none' }
        $rth = if ($state.guard_runtime -and $state.guard_runtime.hash) { [string]$state.guard_runtime.hash } else { 'none' }
        $rtm = if ($state.guard_runtime -and $state.guard_runtime.manifest_path) { [string]$state.guard_runtime.manifest_path } else { 'none' }
        $rtmh = if ($state.guard_runtime -and $state.guard_runtime.manifest_hash) { [string]$state.guard_runtime.manifest_hash } else { 'none' }
        $rtph = if ($state.guard_runtime -and $state.guard_runtime.package_hash) { [string]$state.guard_runtime.package_hash } else { 'none' }
        Write-Output ('GuardRuntimeVersion=' + $rtv)
        Write-Output ('GuardRuntimePath=' + $rtp)
        Write-Output ('GuardRuntimeEntrypointPath=' + $rte)
        Write-Output ('GuardRuntimeHash=' + $rth)
        Write-Output ('GuardRuntimeManifestPath=' + $rtm)
        Write-Output ('GuardRuntimeManifestHash=' + $rtmh)
        Write-Output ('GuardRuntimePackageHash=' + $rtph)
        Write-Output ('UsageDataAvailability=' + $usageAvail)
        $bs = if ($state.PSObject.Properties.Name -contains 'budget_source') { $state.budget_source } else { 'profile' }
        $aid = if ($state.PSObject.Properties.Name -contains 'approval_id') { $state.approval_id } else { '' }
        Write-Output ('BudgetSource=' + $bs)
        Write-Output ('ApprovalId=' + $aid)
        Write-Output ('EffectiveSoftToolCycles=' + $state.thresholds.soft_tool_cycles)
        Write-Output ('EffectiveHardToolCycles=' + $state.thresholds.hard_tool_cycles)
        Write-Output ('EffectiveSoftMinutes=' + $state.thresholds.soft_minutes)
        Write-Output ('EffectiveHardMinutes=' + $state.thresholds.hard_minutes)
        Ensure-V123BudgetInstances $state
        Update-CurrentBudgetInstance $state
        Write-Output ('CurrentBudgetInstanceId=' + $state.current_budget_instance_id)
        Write-Output ('BudgetInstanceSequence=' + $state.budget_instance_sequence)
        Write-Output ('BudgetInstanceCount=' + $state.task_totals.budget_instance_count)
        Write-Output ('TaskTotalTokens=' + $(if ($null -ne $state.task_totals.total_tokens) { $state.task_totals.total_tokens } else { 'unavailable' }))
        Write-Output ('TaskTotalCost=' + $(if ($null -ne $state.task_totals.total_cost) { $state.task_totals.total_cost } else { 'unavailable' }))
        Write-Output ('TaskTotalToolActions=' + $state.task_totals.total_tool_actions)
        Write-Output ('TaskTotalCycles=' + $state.task_totals.total_cycles)
        Write-Output ('TaskTotalElapsedMinutes=' + $state.task_totals.total_elapsed_minutes)
        $isSuccessor = ($state.PSObject.Properties.Name -contains 'lineage' -and $null -ne $state.lineage)
        Write-Output ('IsSuccessor=' + $isSuccessor)
        Write-Output ('ParentTaskId=' + $(if ($isSuccessor) { [string]$state.lineage.parent_task_id } else { 'none' }))
        exit $EXIT_OK
    }
    'Checkpoint' {
        $state = Load-State -StateDir $StateDir -Id $TaskId
        Assert-Running $state
        $sf = ''
        if ($SummaryFilePath) {
            if (-not (Test-Path -LiteralPath $SummaryFilePath)) { Exit-Guard $EXIT_INVALID 'SUMMARY-FILE-NOT-FOUND' }
            $sf = [System.IO.Path]::GetFullPath($SummaryFilePath)
        }
        Write-CheckpointFile -StateDir $StateDir -State $state -Reason 'manual' -Goal $Goal -Completed $Completed -Incomplete $Incomplete -NextStep $NextStep -Blocker $Blocker -RecModel $RecommendModel -SummaryFile $sf
        Write-Output 'OK|Checkpoint'
        exit $EXIT_OK
    }
    'Close' {
        $state = Load-State -StateDir $StateDir -Id $TaskId
        if ($state.status -eq 'CLOSED') { Exit-Guard $EXIT_INVALID 'ALREADY-CLOSED' }
        $existingSuccessor = Get-ExistingSuccessorId $TaskId
        if ($existingSuccessor) { Exit-Guard $EXIT_INVALID ('PARENT-HAS-SUCCESSOR:' + $existingSuccessor) }
        $validOutcomes = @('COMPLETED', 'BLOCKED', 'FAILED', 'ROLLED_BACK')
        if ($validOutcomes -notcontains $Outcome) { Exit-Guard $EXIT_INVALID 'INVALID-OUTCOME' }
        if (-not $Summary -and -not $SummaryFilePath) { Exit-Guard $EXIT_INVALID 'SUMMARY-REQUIRED' }
        if ($Outcome -eq 'COMPLETED') {
            $open = Get-OpenActionCount $state
            $reconciled = if ($null -ne $state.audit) { [bool]$state.audit.reconciled } else { $false }
            $gap = if ($null -ne $state.audit) { [bool]$state.audit.audit_gap_detected } else { $false }
            if (($null -eq $state.audit) -or (-not $reconciled) -or $gap -or $open -gt 0 -or $state.status -eq 'AUDIT_GAP_DETECTED' -or $state.status -eq 'STOP_REQUIRED') {
                Exit-Guard $EXIT_RECONCILE_REQUIRED 'AUDIT-RECONCILIATION-REQUIRED'
            }
        }
        $sf = ''
        if ($SummaryFilePath) {
            if (-not (Test-Path -LiteralPath $SummaryFilePath)) { Exit-Guard $EXIT_INVALID 'SUMMARY-FILE-NOT-FOUND' }
            $sf = [System.IO.Path]::GetFullPath($SummaryFilePath)
        }
        $state.status = 'CLOSED'
        $state.closed = [ordered]@{
            outcome = $Outcome
            summary = $Summary
            summary_file = $sf
            closed_at = (Get-Date).ToString('o')
        }
        Write-Event -StateDir $StateDir -ActionName 'Close' -Detail $Outcome
        Save-State -StateDir $StateDir -State $state
        Write-Output 'OK|Close'
        exit $EXIT_OK
    }
    default {
        Exit-Guard $EXIT_INVALID ('UNKNOWN-ACTION:' + $Action)
    }
}
