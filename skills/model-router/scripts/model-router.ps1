#============================================================
#  model-router.ps1
#  Gui Shared AI Executor - Model Router V1.0
#  Scope: judge -> suggest -> gate -> handoff. NO auto switching.
#  V1 guarantees:
#    - objective provider/model identity from config (no self-report)
#    - deterministic decisions (same input -> same fingerprint)
#    - unknown is NOT treated as supported
#    - no config.toml writes, no Codex start/stop, no model API calls
#    - owner override recorded on disk, cannot bypass hard capabilities
#  Actions: Initialize | Evaluate | ApproveOverride | VerifyCurrentModel
#           BuildSwitchHandoff | Resume | Status | Close
#  Exit codes: 0 OK, 10 WAIT(owner decision), 30 CORRUPT, 40 INVALID,
#              50 NO_COMPATIBLE_MODEL, 52 BLOCKED, 53 ACTIVE, 54 NOT_INIT,
#              55 NOT_VERIFIED, 60 CLOSE_REFUSED
#============================================================
param(
    [string]$Action = '',
    [string]$TaskId = '',
    [string]$ProjectPath = '',
    [string]$TaskSummary = '',
    [string[]]$TaskTags = @(),
    [string]$RiskLevel = '',
    [string]$CurrentProvider = '',
    [string]$CurrentModel = '',
    [string[]]$RequiredCapabilities = @(),
    [string]$PreferredCostTier = '',
    [string]$PreferredLatencyTier = '',
    [string]$OwnerModelPreference = '',
    [string]$ContextPlanPath = '',
    [string]$BudgetTaskId = '',
    [string]$ContextTaskId = '',
    [string]$MemoryTaskId = '',
    [string[]]$ForbiddenModels = @(),
    [string]$OwnerPreapprovalId = '',
    [string]$PublishMirrorPath = '',
    [string]$GitHubRepository = '',
    [string]$RepositoryVisibility = '',
    [string]$GitBranch = '',
    [string]$PushMode = '',
    [string]$CodemagicWorkflow = '',
    [string]$ArtifactKind = '',
    [string]$SigningMode = '',
    [string]$DistributionTarget = '',
    [string]$TargetArchitecture = '',
    [string[]]$RequestedActions = @(),
    [string]$ConfigPath = '',
    [string]$RegistryPath = '',
    [string]$ProfilesPath = '',
    [string]$PreapprovalsPath = '',
    [string]$ExecutorRoot = '',
    [string]$ApprovalSource = '',
    [string]$ApprovalId = '',
    [string]$RequestedProvider = '',
    [string]$RequestedModel = '',
    [string]$Reason = '',
    [string]$Outcome = '',
    [string]$Summary = '',
    [switch]$ForceReevaluate
)
$ErrorActionPreference = 'Stop'
$EXIT_OK = 0
$EXIT_WAIT = 10
$EXIT_CORRUPT = 30
$EXIT_INVALID = 40
$EXIT_NO_COMPATIBLE = 50
$EXIT_BLOCKED = 52
$EXIT_ACTIVE = 53
$EXIT_NOT_INIT = 54
$EXIT_NOT_VERIFIED = 55
$EXIT_CLOSE_REFUSED = 60
$Utf8Bom = New-Object System.Text.UTF8Encoding($true)
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$ValidDecisions = @('CURRENT_MODEL_ACCEPTED','SWITCH_RECOMMENDED','SWITCH_REQUIRED','OWNER_APPROVAL_REQUIRED','NO_COMPATIBLE_MODEL','ROUTER_BLOCKED')
$ValidRiskLevels = @('L1','L2','L3','L4','L3_STAGE','INFRA')
$ValidOutcomes = @('COMPLETED','BLOCKED','FAILED','ROLLED_BACK')
$TerminalStatuses = @('CLOSED','ROUTER_BLOCKED','FAILED','ROLLED_BACK')
$BudgetBlockedStatuses = @('STOP_REQUIRED','BLOCKED_REPEAT_COMMAND','BLOCKED_REPEAT_STRATEGY','BLOCKED_REPEATED_READ','BLOCKED_RUNTIME_TAMPERED','CLOSED','AUDIT_GAP_DETECTED','NEEDS_OWNER_APPROVAL')
$CapabilityFieldMap = @{
    'tools'                 = 'supports_tools'
    'images'                = 'supports_images'
    'responses-api'         = 'supports_responses_api'
    'coding'                = 'coding_level'
    'reasoning'             = 'reasoning_level'
    'long-task'             = 'long_task_level'
    'instruction-following' = 'instruction_following_level'
    'low-cost'              = 'cost_tier'
    'low-latency'           = 'latency_tier'
    'context-large'         = 'context_tier'
}
function Exit-Router {
    param([int]$Code, [string]$Message = '')
    if ($Message) { Write-Output ('ROUTER|ERROR|' + $Code + '|' + $Message) }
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
function Get-RouterDir {
    param([string]$Id)
    if (-not $ExecutorRoot) { $script:ExecutorRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot "../../..")).Path }
    $root = [System.IO.Path]::GetFullPath((Join-Path $ExecutorRoot 'runtime\router'))
    $dir = [System.IO.Path]::GetFullPath((Join-Path $root $Id))
    if (-not $dir.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) {
        Exit-Router $EXIT_INVALID 'PATH-ESCAPE'
    }
    return $dir
}
function Read-JsonFile {
    param([string]$Path, [bool]$Required = $false)
    if (-not (Test-Path -LiteralPath $Path)) {
        if ($Required) { Exit-Router $EXIT_CORRUPT ('MISSING:' + (Split-Path -Leaf $Path)) }
        return $null
    }
    try {
        $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) { throw 'EMPTY' }
        $obj = $raw | ConvertFrom-Json
        if ($null -eq $obj) { throw 'NULL' }
        return $obj
    } catch {
        Exit-Router $EXIT_CORRUPT ('CORRUPT-JSON:' + (Split-Path -Leaf $Path))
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
    $log = Join-Path $StateDir 'route-events.jsonl'
    $ev = [ordered]@{ ts = (Get-Date).ToString('o'); action = $ActionName; detail = $Detail }
    try {
        [System.IO.File]::AppendAllText($log, (($ev | ConvertTo-Json -Compress -Depth 10) + "`r`n"), $Utf8NoBom)
    } catch { }
}
function Read-TextFileUtf8 {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) } catch { return $null }
}
# --- minimal YAML subset parser (scalars, nested maps, "- " list items) ---
function ConvertFrom-YamlScalar {
    param([string]$Value)
    $v = $Value.Trim()
    if ($v -eq '' -or $v -eq 'null' -or $v -eq '~') { return $null }
    if ($v -eq 'true') { return $true }
    if ($v -eq 'false') { return $false }
    if ($v.StartsWith('"') -and $v.EndsWith('"') -and $v.Length -ge 2) { return $v.Substring(1, $v.Length - 2) }
    if ($v.StartsWith('[') -and $v.EndsWith(']')) {
        $inner = $v.Substring(1, $v.Length - 2)
        if ([string]::IsNullOrWhiteSpace($inner)) { return ,@() }
        $items = @()
        foreach ($part in ($inner -split ',')) { $items += (ConvertFrom-YamlScalar $part) }
        return ,$items
    }
    return $v
}
function ConvertFrom-YamlSubset {
    param([string]$Text)
    $lines = $Text -split "`r?`n"
    $root = [ordered]@{}
    $stack = New-Object System.Collections.Stack
    $cur = $root
    $curIndent = -1
    foreach ($line in $lines) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line.TrimStart().StartsWith('#')) { continue }
        $indent = 0
        foreach ($ch in $line.ToCharArray()) { if ($ch -eq ' ') { $indent++ } else { break } }
        $content = $line.Trim()
        while ($stack.Count -gt 0 -and $indent -le $curIndent) {
            $frame = $stack.Pop()
            $cur = $frame.node
            $curIndent = $frame.indent
        }
        if ($content -match '^([^:]+):\s*(.*)$') {
            $key = $Matches[1].Trim()
            $valText = $Matches[2].Trim()
            if ($valText -eq '') {
                $child = [ordered]@{}
                if (-not $cur.Contains($key)) { $cur[$key] = $child }
                $stack.Push([pscustomobject]@{ node = $cur; indent = $curIndent })
                $cur = $child
                $curIndent = $indent
            } else {
                $cur[$key] = ConvertFrom-YamlScalar $valText
            }
        }
    }
    return $root
}
function Get-ConfigIdentity {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $provider = ''
    $model = ''
    foreach ($line in ([System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8))) {
        $t = $line.Trim()
        if ($t -match '^model_provider\s*=\s*"([^"]+)"') { $provider = $Matches[1] }
        elseif ($t -match '^model\s*=\s*"([^"]+)"') { $model = $Matches[1] }
    }
    if (-not $provider -and $model -match '^(gpt-|o[0-9])') { $provider = 'openai' }
    elseif (-not $provider -and $model -match '^deepseek') { $provider = 'deepseek' }
    if (-not $provider -and -not $model) { return $null }
    return [ordered]@{ provider = $provider; model = $model; source = 'config' }
}
function Get-StatePath {
    param([string]$StateDir)
    return (Join-Path $StateDir 'route-status.json')
}
function Load-Status {
    param([string]$StateDir)
    $p = Get-StatePath $StateDir
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    return (Read-JsonFile -Path $p -Required $true)
}
function Save-Status {
    param([string]$StateDir, $Status)
    Write-JsonAtomic -Path (Get-StatePath $StateDir) -Obj $Status
}
function New-StatusObject {
    param([string]$Id, [string]$State)
    return [ordered]@{
        task_id = $Id
        status = $State
        decision = ''
        current_provider = ''
        current_model = ''
        selected_provider = ''
        selected_model = ''
        selected_profile = ''
        required_switch = $false
        recommended_shortcut = ''
        risk_level = ''
        hard_requirements_met = $false
        owner_approval_required = $false
        route_verified = $false
        override_recorded = $false
        authorization_kind = 'STANDARD'
        owner_preapproval_id = ''
        last_warning = ''
        created_at = (Get-Date).ToString('o')
        updated_at = (Get-Date).ToString('o')
    }
}
function Get-BudgetState {
    param([string]$BudgetId)
    if (-not $BudgetId) { return $null }
    $p = Join-Path (Join-Path $ExecutorRoot 'runtime\budget') ($BudgetId + '\state.json')
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    return (Read-JsonFile -Path $p -Required $true)
}
function Get-ContextPlan {
    param([string]$PlanPath, [string]$CtxId)
    $p = $PlanPath
    if (-not $p -and $CtxId) { $p = Join-Path (Join-Path $ExecutorRoot 'runtime\context') ($CtxId + '\context-plan.json') }
    if (-not $p -or -not (Test-Path -LiteralPath $p)) { return $null }
    return (Read-JsonFile -Path $p -Required $true)
}
function Test-Capability {
    param($Model, [string]$Cap, $CapDef)
    if ($null -eq $CapDef) { return 'unknown' }
    $field = $CapDef.field
    if (-not $field -or -not $Model.PSObject.Properties.Name -contains $field) { return 'unknown' }
    $val = $Model.$field
    if ($null -eq $val -or [string]$val -eq 'unknown' -or [string]$val -eq '') { return 'unknown' }
    if ($CapDef.type -eq 'bool') {
        if ($val -is [bool]) { return $(if ($val) { 'met' } else { 'failed' }) }
        if ([string]$val -eq 'true') { return 'met' }
        return 'failed'
    }
    if ($CapDef.type -eq 'enum') {
        $req = @($CapDef.required_values)
        if ($req -contains ([string]$val)) { return 'met' }
        return 'failed'
    }
    return 'unknown'
}
function Test-HasTag {
    param([string]$Tag, [string[]]$List)
    foreach ($item in $List) {
        if ($Tag -eq $item) { return $true }
        if ($Tag.Contains($item)) { return $true }
        if ($item.Contains($Tag)) { return $true }
    }
    return $false
}
function Get-Fingerprint {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    return ([System.BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant()
}
function ConvertTo-PlainHashtable {
    param($Obj)
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [System.Management.Automation.PSCustomObject]) {
        $h = @{}
        foreach ($prop in $Obj.PSObject.Properties) { $h[$prop.Name] = ConvertTo-PlainHashtable $prop.Value }
        return $h
    }
    if ($Obj -is [System.Collections.IEnumerable] -and $Obj -isnot [string]) {
        $list = @()
        foreach ($item in $Obj) { $list += ConvertTo-PlainHashtable $item }
        return ,$list
    }
    return $Obj
}
function Load-ModelRegistry {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $text = Read-TextFileUtf8 $Path
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    return (ConvertFrom-YamlSubset $text)
}
function Load-RiskProfiles {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    return (Read-JsonFile -Path $Path -Required $true)
}
function Get-ModelByIdentity {
    param($Models, [string]$Provider, [string]$ModelId)
    foreach ($m in $Models) {
        $p = if ($m.PSObject.Properties.Name -contains 'provider') { [string]$m.provider } else { '' }
        $id = if ($m.PSObject.Properties.Name -contains 'model_id') { [string]$m.model_id } else { '' }
        if ($p -eq $Provider -and $id -eq $ModelId) { return $m }
    }
    return $null
}
function Test-ModelEnabled {
    param($Model)
    if (-not $Model.PSObject.Properties.Name -contains 'enabled') { return $false }
    $v = $Model.enabled
    if ($v -is [bool]) { return $v }
    return ([string]$v -eq 'true')
}
function Get-ModelList {
    param($Registry)
    $list = @()
    if ($null -eq $Registry -or -not $Registry.Contains('models')) { return ,$list }
    $node = $Registry['models']
    if ($null -eq $node) { return ,$list }
    $keys = @()
    if ($node -is [System.Collections.IDictionary]) { $keys = @($node.Keys) }
    elseif ($node -is [System.Management.Automation.PSCustomObject]) { $keys = @($node.PSObject.Properties.Name) }
    foreach ($key in $keys) {
        $m = $node[$key]
        $obj = [pscustomobject]@{ model_id = $key }
        if ($m -is [System.Collections.IDictionary]) {
            foreach ($entry in $m.GetEnumerator()) {
                $obj | Add-Member -NotePropertyName $entry.Key -NotePropertyValue $entry.Value -Force
            }
        } else {
            foreach ($prop in $m.PSObject.Properties) {
                $obj | Add-Member -NotePropertyName $prop.Name -NotePropertyValue $prop.Value -Force
            }
        }
        $list += [pscustomobject]$obj
    }
    return ,$list
}
function Test-IsComplexTask {
    param([string[]]$Tags, [string[]]$ComplexTags)
    foreach ($t in $Tags) {
        if (Test-HasTag -Tag $t -List $ComplexTags) { return $true }
    }
    return $false
}
function Test-ExactPath {
    param([string]$Actual, [string]$Expected)
    if ([string]::IsNullOrWhiteSpace($Actual) -or [string]::IsNullOrWhiteSpace($Expected)) { return $false }
    try {
        $a = [System.IO.Path]::GetFullPath($Actual).TrimEnd('\')
        $e = [System.IO.Path]::GetFullPath($Expected).TrimEnd('\')
        return $a.Equals($e, [System.StringComparison]::OrdinalIgnoreCase)
    } catch { return $false }
}
function Test-ExactStringSet {
    param([object[]]$Actual, [object[]]$Expected)
    $a = @($Actual | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ } | Sort-Object -Unique)
    $e = @($Expected | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ } | Sort-Object -Unique)
    if ($a.Count -ne $e.Count) { return $false }
    for ($i = 0; $i -lt $a.Count; $i++) { if ($a[$i] -cne $e[$i]) { return $false } }
    return $true
}
function Get-ScopedOwnerPreapprovalMatch {
    param($Req, $Budget, $CurrentModel, [bool]$CurrentProhibited, [bool]$CurrentForbidden, [object[]]$Unmet)
    $result = [ordered]@{ matched = $false; reason = 'NO-PREAPPROVAL-ID'; id = ''; scope_fingerprint = '' }
    if ([string]$Req.risk_level -ne 'L4' -or [string]::IsNullOrWhiteSpace([string]$Req.owner_preapproval_id)) { return [pscustomobject]$result }
    if (-not (Test-ApprovalId ([string]$Req.owner_preapproval_id))) { $result.reason = 'INVALID-PREAPPROVAL-ID'; return [pscustomobject]$result }
    $registry = Read-JsonFile -Path $PreapprovalsPath -Required $false
    if ($null -eq $registry -or -not ($registry.PSObject.Properties.Name -contains 'preapprovals')) { $result.reason = 'PREAPPROVAL-REGISTRY-MISSING'; return [pscustomobject]$result }
    $entry = @($registry.preapprovals | Where-Object { [string]$_.id -ceq [string]$Req.owner_preapproval_id } | Select-Object -First 1)
    if ($entry.Count -ne 1) { $result.reason = 'PREAPPROVAL-NOT-FOUND'; return [pscustomobject]$result }
    $entry = $entry[0]
    $result.id = [string]$entry.id
    if (-not [bool]$entry.enabled -or [string]$entry.approval_source -cne 'owner') { $result.reason = 'PREAPPROVAL-DISABLED-OR-NOT-OWNER'; return [pscustomobject]$result }
    if ($null -eq $CurrentModel -or $CurrentForbidden -or $CurrentProhibited -or @($Unmet).Count -gt 0) { $result.reason = 'MODEL-HARD-CONSTRAINT'; return [pscustomobject]$result }
    if (@($entry.allowed_providers) -notcontains [string]$Req.current_provider -or @($entry.allowed_models) -notcontains [string]$Req.current_model) { $result.reason = 'MODEL-NOT-IN-SCOPE'; return [pscustomobject]$result }
    if (-not (Test-ExactPath ([string]$Req.project_path) ([string]$entry.project_path))) { $result.reason = 'PROJECT-PATH-MISMATCH'; return [pscustomobject]$result }
    if (-not (Test-ExactPath ([string]$Req.publish_mirror_path) ([string]$entry.publish_mirror_path))) { $result.reason = 'PUBLISH-MIRROR-MISMATCH'; return [pscustomobject]$result }
    $exactFields = @('github_repository','repository_visibility','git_branch','push_mode','codemagic_workflow','artifact_kind','signing_mode','distribution_target','target_architecture')
    foreach ($field in $exactFields) { if ([string]$Req.$field -cne [string]$entry.$field) { $result.reason = ('SCOPE-MISMATCH:' + $field); return [pscustomobject]$result } }
    if (-not (Test-ExactStringSet @($Req.requested_actions) @($entry.allowed_actions))) { $result.reason = 'ACTION-SET-MISMATCH'; return [pscustomobject]$result }
    foreach ($tag in @($Req.task_tags)) { if (Test-HasTag -Tag ([string]$tag) -List @($entry.blocked_task_tags)) { $result.reason = ('BLOCKED-TASK-TAG:' + [string]$tag); return [pscustomobject]$result } }
    if ($null -eq $Budget.thresholds -or $null -eq $entry.budget) { $result.reason = 'BUDGET-THRESHOLDS-MISSING'; return [pscustomobject]$result }
    foreach ($name in @('soft_tool_cycles','hard_tool_cycles','soft_minutes','hard_minutes')) { if ([long]$Budget.thresholds.$name -ne [long]$entry.budget.$name) { $result.reason = ('BUDGET-MISMATCH:' + $name); return [pscustomobject]$result } }
    $result.matched = $true
    $result.reason = 'OWNER_PREAPPROVED_L4_SCOPE'
    $result.scope_fingerprint = Get-Fingerprint ($entry | ConvertTo-Json -Compress -Depth 20)
    return [pscustomobject]$result
}
# --- request / decision builders ---
function New-RouteRequestObject {
    param([string]$Id, [string]$Proj, [string]$Summary, [string[]]$Tags, [string]$Risk,
          [string]$CurProvider, [string]$CurModel, [string[]]$Caps,
          [string]$CostTier, [string]$LatencyTier, [string]$OwnerPref,
          [string]$PlanPath, [string]$BudgetId, [string]$CtxId, [string]$MemId,
          [string[]]$Forbidden, [string]$PreapprovalId, [string]$MirrorPath,
          [string]$Repo, [string]$Visibility, [string]$Branch, [string]$Push,
          [string]$Workflow, [string]$Artifact, [string]$Signing,
          [string]$Distribution, [string]$Architecture, [string[]]$Actions)
    return [ordered]@{
        task_id = $Id
        project_path = $Proj
        task_summary = $Summary
        task_tags = @($Tags)
        risk_level = $Risk
        current_provider = $CurProvider
        current_model = $CurModel
        required_capabilities = @($Caps)
        preferred_cost_tier = $CostTier
        preferred_latency_tier = $LatencyTier
        owner_model_preference = $OwnerPref
        context_plan_path = $PlanPath
        budget_task_id = $BudgetId
        context_task_id = $CtxId
        memory_task_id = $MemId
        forbidden_models = @($Forbidden)
        owner_preapproval_id = $PreapprovalId
        publish_mirror_path = $MirrorPath
        github_repository = $Repo
        repository_visibility = $Visibility
        git_branch = $Branch
        push_mode = $Push
        codemagic_workflow = $Workflow
        artifact_kind = $Artifact
        signing_mode = $Signing
        distribution_target = $Distribution
        target_architecture = $Architecture
        requested_actions = @($Actions)
        created_at = (Get-Date).ToString('o')
    }
}
function Invoke-EvaluateCore {
    param($Req, $OverrideTarget)
    $errors = @()
    # 1. Budget Guard status
    $budget = Get-BudgetState -BudgetId $Req.budget_task_id
    if ($null -eq $budget) {
        return [ordered]@{ decision = 'ROUTER_BLOCKED'; current_model_accepted = $false; hard_requirements_met = $false;
            unmet_requirements = @('budget'); risk_reasons = @('BUDGET-STATE-MISSING'); capability_reasons = @();
            cost_reason = ''; latency_reason = ''; confidence = 'high'; warning = 'BUDGET-STATE-MISSING' }
    }
    if ($BudgetBlockedStatuses -contains ([string]$budget.status)) {
        return [ordered]@{ decision = 'ROUTER_BLOCKED'; current_model_accepted = $false; hard_requirements_met = $false;
            unmet_requirements = @('budget'); risk_reasons = @('BUDGET-BLOCKED:' + $budget.status); capability_reasons = @();
            cost_reason = ''; latency_reason = ''; confidence = 'high'; warning = 'BUDGET-BLOCKED' }
    }
    # 2. Context plan
    $plan = Get-ContextPlan -PlanPath $Req.context_plan_path -CtxId $Req.context_task_id
    if ($null -eq $plan) {
        return [ordered]@{ decision = 'ROUTER_BLOCKED'; current_model_accepted = $false; hard_requirements_met = $false;
            unmet_requirements = @('context-plan'); risk_reasons = @('CONTEXT-PLAN-MISSING'); capability_reasons = @();
            cost_reason = ''; latency_reason = ''; confidence = 'high'; warning = 'CONTEXT-PLAN-MISSING' }
    }
    $highRiskMatches = @()
    if ($plan.PSObject.Properties.Name -contains 'high_risk_matches') { $highRiskMatches = @($plan.high_risk_matches) }
    # 3. Registry + profiles
    $registry = Load-ModelRegistry -Path $RegistryPath
    if ($null -eq $registry -or (Get-ModelList $registry).Count -eq 0) {
        return [ordered]@{ decision = 'ROUTER_BLOCKED'; current_model_accepted = $false; hard_requirements_met = $false;
            unmet_requirements = @('registry'); risk_reasons = @('REGISTRY-INVALID'); capability_reasons = @();
            cost_reason = ''; latency_reason = ''; confidence = 'high'; warning = 'REGISTRY-INVALID' }
    }
    $profiles = Load-RiskProfiles -Path $ProfilesPath
    if ($null -eq $profiles -or -not $profiles.PSObject.Properties.Name -contains 'risk_profiles') {
        return [ordered]@{ decision = 'ROUTER_BLOCKED'; current_model_accepted = $false; hard_requirements_met = $false;
            unmet_requirements = @('profiles'); risk_reasons = @('PROFILES-INVALID'); capability_reasons = @();
            cost_reason = ''; latency_reason = ''; confidence = 'high'; warning = 'PROFILES-INVALID' }
    }
    $risk = [string]$Req.risk_level
    $riskProfile = $profiles.risk_profiles.$risk
    if ($null -eq $riskProfile) {
        return [ordered]@{ decision = 'ROUTER_BLOCKED'; current_model_accepted = $false; hard_requirements_met = $false;
            unmet_requirements = @('risk-profile'); risk_reasons = @('UNKNOWN-RISK-PROFILE:' + $risk); capability_reasons = @();
            cost_reason = ''; latency_reason = ''; confidence = 'high'; warning = 'UNKNOWN-RISK' }
    }
    # 4. Models
    $allModels = Get-ModelList $registry
    $models = @()
    foreach ($m in $allModels) { if (Test-ModelEnabled $m) { $models += $m } }
    if ($models.Count -eq 0) {
        return [ordered]@{ decision = 'NO_COMPATIBLE_MODEL'; current_model_accepted = $false; hard_requirements_met = $false;
            unmet_requirements = @('enabled-model'); risk_reasons = @('NO-ENABLED-MODEL'); capability_reasons = @();
            cost_reason = ''; latency_reason = ''; confidence = 'high'; warning = 'NO-ENABLED-MODEL' }
    }
    $caps = @($Req.required_capabilities)
    $tags = @($Req.task_tags)
    $forbidden = @($Req.forbidden_models)
    $capDefs = $profiles.capability_definitions
    $complexTags = @($riskProfile.complex_tags)
    $isComplex = Test-IsComplexTask -Tags $tags -ComplexTags $complexTags
    $highRiskHit = ($highRiskMatches.Count -gt 0)
    $effectiveRisk = $risk
    if ($highRiskHit -and ($risk -eq 'L1' -or $risk -eq 'L2')) { $effectiveRisk = 'L3' }
    # owner override target
    $overrideModel = $null
    if ($OverrideTarget) {
        $overrideModel = Get-ModelByIdentity -Models $models -Provider $OverrideTarget.provider -ModelId $OverrideTarget.model
    }
    $capabilityReasons = @()
    $unmet = @()
    $riskReasons = @()
    $selected = $null
    $currentModelObj = Get-ModelByIdentity -Models $models -Provider $Req.current_provider -ModelId $Req.current_model
    $currentEligible = $false
    $currentPending = $false
    $currentProhibited = $false
    $currentForbidden = $false
    $alternateEligible = @()
    $alternatePending = @()
    $anyFailed = $false
    foreach ($m in $models) {
        $id = [string]$m.model_id
        $prov = [string]$m.provider
        $isCurrent = ($id -eq [string]$Req.current_model -and $prov -eq [string]$Req.current_provider)
        # forbidden
        $forbiddenHit = $false
        foreach ($f in $forbidden) {
            if ($f -eq $id -or $f -eq $prov -or $f -eq ($prov + ':' + $id)) { $forbiddenHit = $true }
        }
        # prohibited tags
        $prohibitedHit = $false
        if ($m.PSObject.Properties.Name -contains 'prohibited_task_tags') {
            foreach ($t in $tags) {
                $list = @($m.prohibited_task_tags)
                if (Test-HasTag -Tag $t -List $list) { $prohibitedHit = $true; break }
            }
        }
        # restricted risk
        $restrictedHit = $false
        if ($m.PSObject.Properties.Name -contains 'restricted_risk_levels') {
            if (@($m.restricted_risk_levels) -contains $effectiveRisk) { $restrictedHit = $true }
        }
        # capabilities
        $capStates = @{}
        $mMet = $true
        $mPending = $false
        $mFailed = $false
        foreach ($c in $caps) {
            $def = $null
            if ($capDefs.PSObject.Properties.Name -contains $c) { $def = $capDefs.$c }
            $state = Test-Capability -Model $m -Cap $c -CapDef $def
            $capStates[$c] = $state
            if ($state -eq 'failed') { $mFailed = $true; $mMet = $false }
            elseif ($state -eq 'unknown') { $mPending = $true; $mMet = $false }
        }
        if ($mFailed) { $anyFailed = $true }
        $mEligible = ($mMet -and -not $forbiddenHit -and -not $prohibitedHit -and -not $restrictedHit)
        if ($isCurrent) {
            $currentProhibited = $prohibitedHit
            $currentForbidden = $forbiddenHit
            $currentEligible = $mEligible
            $currentPending = $mPending
            $currentModelObj = $m
            if (-not $mMet) {
                foreach ($c in $caps) { if ($capStates[$c] -eq 'failed') { $unmet += $c } }
                if ($unmet.Count -eq 0) { foreach ($c in $caps) { if ($capStates[$c] -eq 'unknown') { $unmet += ($c + '(unknown)') } } }
            }
            if ($prohibitedHit) { $riskReasons += 'CURRENT-PROHIBITED-TAG' }
            if ($restrictedHit) { $riskReasons += ('CURRENT-RESTRICTED-RISK:' + $effectiveRisk) }
            if ($forbiddenHit) { $riskReasons += 'CURRENT-FORBIDDEN-MODEL' }
        } else {
            if ($mEligible) { $alternateEligible += $m }
            elseif ($mPending -and -not $forbiddenHit -and -not $prohibitedHit -and -not $restrictedHit) { $alternatePending += $m }
        }
    }
    # decision
    $decision = ''
    $warning = ''
    $requiredSwitch = $false
    $ownerApproval = $false
    $recommendedShortcut = ''
    $selectedProvider = ''
    $selectedModel = ''
    $selectedProfile = ''
    $hardMet = $false
    $costReason = ''
    $latencyReason = ''
    $confidence = 'high'
    $overrideEffective = $false
    $authorizationKind = 'STANDARD'
    $ownerPreapprovalId = ''
    $scopeFingerprint = ''
    $ownerPrefWarning = ''
    # owner preference (non-authoritative)
    if ($Req.owner_model_preference) {
        $pref = [string]$Req.owner_model_preference
        $prefOk = $false
        foreach ($m in $models) {
            $id = [string]$m.model_id; $prov = [string]$m.provider
            if ($pref -eq $id -or $pref -eq $prov -or $pref -eq ($prov + ':' + $id)) { $prefOk = $true; break }
        }
        if (-not $prefOk) { $ownerPrefWarning = 'OWNER-PREFERENCE-NOT-IN-REGISTRY' }
    }
    $scopedPreapproval = $null
    if ($effectiveRisk -eq 'L4') { $scopedPreapproval = Get-ScopedOwnerPreapprovalMatch -Req $Req -Budget $budget -CurrentModel $currentModelObj -CurrentProhibited $currentProhibited -CurrentForbidden $currentForbidden -Unmet $unmet }
    if ($effectiveRisk -eq 'L4' -and $scopedPreapproval -and $scopedPreapproval.matched) {
        $decision = 'CURRENT_MODEL_ACCEPTED'
        $hardMet = $true
        $selectedProvider = [string]$Req.current_provider
        $selectedModel = [string]$Req.current_model
        $selectedProfile = [string]$currentModelObj.profile
        if ($currentModelObj.PSObject.Properties.Name -contains 'desktop_shortcut') { $recommendedShortcut = [string]$currentModelObj.desktop_shortcut }
        $authorizationKind = 'OWNER_PREAPPROVED_L4_SCOPE'
        $ownerPreapprovalId = [string]$scopedPreapproval.id
        $scopeFingerprint = [string]$scopedPreapproval.scope_fingerprint
        $riskReasons += 'OWNER_PREAPPROVED_L4_SCOPE'
        $capabilityReasons += 'scoped-owner-preapproval-exact-match'
    } elseif ($effectiveRisk -eq 'L4') {
        $ownerApproval = $true
        $decision = 'OWNER_APPROVAL_REQUIRED'
        $recommendedProvider = [string]$riskProfile.recommended_provider
        $recommendedProfile = [string]$riskProfile.recommended_profile
        foreach ($m in $models) {
            if ([string]$m.profile -eq $recommendedProfile -or [string]$m.provider -eq $recommendedProvider) {
                $selectedProvider = [string]$m.provider
                $selectedModel = [string]$m.model_id
                $selectedProfile = [string]$m.profile
                if ($m.PSObject.Properties.Name -contains 'desktop_shortcut') { $recommendedShortcut = [string]$m.desktop_shortcut }
                break
            }
        }
        $riskReasons += 'L4-OWNER-APPROVAL-REQUIRED'
        $hardMet = ($unmet.Count -eq 0)
        $capabilityReasons += 'L4-approval-gate-applies-even-with-capable-model'
        if ($scopedPreapproval -and [string]$Req.owner_preapproval_id) { $warning = ('OWNER-PREAPPROVAL-NOT-MATCHED:' + [string]$scopedPreapproval.reason) }
        if ($OverrideTarget) {
            $overrideEffective = $true
            $warning = 'L4-OVERRIDE-RECORDED-NEXT-APPROVAL-STAGE-ONLY'
            if ($overrideModel) {
                $selectedProvider = [string]$overrideModel.provider
                $selectedModel = [string]$overrideModel.model_id
                $selectedProfile = [string]$overrideModel.profile
                if ($overrideModel.PSObject.Properties.Name -contains 'desktop_shortcut') { $recommendedShortcut = [string]$overrideModel.desktop_shortcut }
            }
        }
    } elseif ($currentEligible) {
        $hardMet = ($unmet.Count -eq 0)
        $selectedProvider = [string]$Req.current_provider
        $selectedModel = [string]$Req.current_model
        if ($currentModelObj.PSObject.Properties.Name -contains 'profile') { $selectedProfile = [string]$currentModelObj.profile }
        if ($currentModelObj.PSObject.Properties.Name -contains 'desktop_shortcut') { $recommendedShortcut = [string]$currentModelObj.desktop_shortcut }
        if ($OverrideTarget -and $overrideModel) {
            if ([string]$overrideModel.model_id -ne [string]$Req.current_model) {
                $overrideEffective = $true
                $decision = 'SWITCH_REQUIRED'
                $requiredSwitch = $true
                $selectedProvider = [string]$overrideModel.provider
                $selectedModel = [string]$overrideModel.model_id
                $selectedProfile = [string]$overrideModel.profile
                if ($overrideModel.PSObject.Properties.Name -contains 'desktop_shortcut') { $recommendedShortcut = [string]$overrideModel.desktop_shortcut }
                $riskReasons += 'OWNER-OVERRIDE-TARGETS-DIFFERENT-MODEL'
            } else {
                $overrideEffective = $true
                $decision = 'CURRENT_MODEL_ACCEPTED'
                $riskReasons += 'OWNER-OVERRIDE-APPROVED-CURRENT-MODEL'
            }
        } elseif ($effectiveRisk -in @('L3','L3_STAGE','INFRA') -and $isComplex -and $riskProfile.gpt_preferred_for_complex -and [string]$Req.current_provider -ne 'openai') {
            $decision = 'SWITCH_RECOMMENDED'
            $recommendedShortcut = ''
            foreach ($m in $models) {
                if ([string]$m.provider -eq 'openai' -and [string]$m.profile -eq 'gpt-codex') {
                    $selectedProvider = [string]$m.provider
                    $selectedModel = [string]$m.model_id
                    $selectedProfile = [string]$m.profile
                    if ($m.PSObject.Properties.Name -contains 'desktop_shortcut') { $recommendedShortcut = [string]$m.desktop_shortcut }
                    break
                }
            }
            $riskReasons += 'L3-COMPLEX-PREFER-GPT'
            $costReason = 'current-deepseek-cost-ok-but-policy-prefers-gpt-for-complex'
        } elseif ($effectiveRisk -in @('L3','L3_STAGE','INFRA') -and $riskProfile.gpt_preferred_for_complex -and [string]$Req.current_provider -eq 'openai') {
            $decision = 'CURRENT_MODEL_ACCEPTED'
            $riskReasons += 'L3-COMPLEX-GPT-RUNNING'
        } else {
            $decision = 'CURRENT_MODEL_ACCEPTED'
            if ($effectiveRisk -in @('L1','L2')) { $riskReasons += ('L' + $effectiveRisk.Substring(1) + '-CURRENT-MODEL-ACCEPTED') }
            else { $riskReasons += ($effectiveRisk + '-CURRENT-MODEL-ACCEPTED') }
        }
    } else {
        $hardMet = ($unmet.Count -eq 0)
        $capabilityReasons += 'CURRENT-MODEL-NOT-ELIGIBLE'
        if ($OverrideTarget -and $overrideModel) {
            # check override target hard capability
            $ovMet = $true
            $ovFail = @()
            foreach ($c in $caps) {
                $def = $null
                if ($capDefs.PSObject.Properties.Name -contains $c) { $def = $capDefs.$c }
                $state = Test-Capability -Model $overrideModel -Cap $c -CapDef $def
                if ($state -eq 'failed' -or $state -eq 'unknown') { $ovMet = $false; $ovFail += $c }
            }
            $ovForbidden = $false
            foreach ($f in $forbidden) { if ($f -eq ([string]$overrideModel.model_id) -or $f -eq ([string]$overrideModel.provider)) { $ovForbidden = $true } }
            if ($ovMet -and -not $ovForbidden) {
                $overrideEffective = $true
                $decision = 'SWITCH_REQUIRED'
                $requiredSwitch = $true
                $selectedProvider = [string]$overrideModel.provider
                $selectedModel = [string]$overrideModel.model_id
                $selectedProfile = [string]$overrideModel.profile
                if ($overrideModel.PSObject.Properties.Name -contains 'desktop_shortcut') { $recommendedShortcut = [string]$overrideModel.desktop_shortcut }
                $riskReasons += 'OWNER-OVERRIDE-SELECTED-ALTERNATE'
            } else {
                $warning = 'OVERRIDE-CANNOT-BYPASS-HARD-CONSTRAINTS:' + ($ovFail -join ',')
            }
        }
        if (-not $decision) {
            if ($alternateEligible.Count -gt 0) {
                $decision = 'SWITCH_REQUIRED'
                $requiredSwitch = $true
                $m = $alternateEligible[0]
                $selectedProvider = [string]$m.provider
                $selectedModel = [string]$m.model_id
                $selectedProfile = [string]$m.profile
                if ($m.PSObject.Properties.Name -contains 'desktop_shortcut') { $recommendedShortcut = [string]$m.desktop_shortcut }
                $riskReasons += 'CURRENT-NOT-ELIGIBLE-SWITCH-REQUIRED'
            } elseif ($alternatePending.Count -gt 0 -or $currentPending) {
                $decision = 'OWNER_APPROVAL_REQUIRED'
                $ownerApproval = $true
                $riskReasons += 'CAPABILITY-INFO-INSUFFICIENT'
                $capabilityReasons += 'unknown-capability-cannot-be-treated-as-supported'
            } elseif ($anyFailed) {
                $decision = 'NO_COMPATIBLE_MODEL'
                $riskReasons += 'NO-MODEL-MEETS-HARD-CAPABILITIES'
            } else {
                $decision = 'NO_COMPATIBLE_MODEL'
                $riskReasons += 'NO-COMPATIBLE-MODEL'
            }
        }
    }
    if ($ownerPrefWarning) { $warning = ($warning + '|' + $ownerPrefWarning).TrimStart('|') }
    $conf = 'high'
    if ($currentPending) { $conf = 'medium' }
    $normalized = ($Req | ConvertTo-Json -Compress -Depth 10) + '|' + $decision + '|' + $selectedProvider + '|' + $selectedModel + '|' + ($unmet -join ',') + '|' + ($riskReasons -join ',') + '|' + ($capabilityReasons -join ',')
    $fp = Get-Fingerprint $normalized
    $decisionObj = [ordered]@{
        decision = $decision
        current_model_accepted = ($decision -eq 'CURRENT_MODEL_ACCEPTED')
        selected_provider = $selectedProvider
        selected_model = $selectedModel
        selected_profile = $selectedProfile
        required_switch = $requiredSwitch
        recommended_shortcut = $recommendedShortcut
        hard_requirements_met = $hardMet
        unmet_requirements = @($unmet)
        risk_reasons = @($riskReasons)
        capability_reasons = @($capabilityReasons)
        cost_reason = $costReason
        latency_reason = $latencyReason
        confidence = $conf
        registry_version = $(if ($registry.Contains('schema_version')) { [string]$registry['schema_version'] } else { '1.0' })
        owner_override_applied = $overrideEffective
        authorization_kind = $authorizationKind
        owner_preapproval_id = $ownerPreapprovalId
        scope_fingerprint = $scopeFingerprint
        high_risk_boost = $highRiskHit
        effective_risk_level = $effectiveRisk
        warning = $warning
        decision_fingerprint = $fp
        created_at = (Get-Date).ToString('o')
    }
    return $decisionObj
}
function Invoke-Initialize {
    if (-not (Test-TaskId $TaskId)) { Exit-Router $EXIT_INVALID 'INVALID-TASKID' }
    if (-not $ProjectPath -or -not (Test-Path -LiteralPath $ProjectPath)) { Exit-Router $EXIT_INVALID 'PROJECT-PATH-NOT-FOUND' }
    if (-not $RiskLevel -or $ValidRiskLevels -notcontains $RiskLevel) { Exit-Router $EXIT_INVALID 'UNKNOWN-RISK-LEVEL' }
    if (-not $CurrentProvider -or -not $CurrentModel) { Exit-Router $EXIT_INVALID 'CURRENT-MODEL-IDENTITY-REQUIRED' }
    if ($TaskSummary.Length -gt 2000) { Exit-Router $EXIT_INVALID 'TASK-SUMMARY-TOO-LONG' }
    if (@($TaskTags).Count -gt 20) { Exit-Router $EXIT_INVALID 'TOO-MANY-TASK-TAGS' }
    if (@($RequiredCapabilities).Count -gt 20) { Exit-Router $EXIT_INVALID 'TOO-MANY-CAPABILITIES' }
    if (@($ForbiddenModels).Count -gt 10) { Exit-Router $EXIT_INVALID 'TOO-MANY-FORBIDDEN-MODELS' }
    if (@($RequestedActions).Count -gt 20) { Exit-Router $EXIT_INVALID 'TOO-MANY-REQUESTED-ACTIONS' }
    if ($OwnerPreapprovalId -and -not (Test-ApprovalId $OwnerPreapprovalId)) { Exit-Router $EXIT_INVALID 'INVALID-PREAPPROVAL-ID' }
    if (-not $BudgetTaskId) { Exit-Router $EXIT_INVALID 'BUDGET-TASKID-REQUIRED' }
    $budget = Get-BudgetState -BudgetId $BudgetTaskId
    if ($null -eq $budget) { Exit-Router $EXIT_INVALID 'BUDGET-TASK-MISSING' }
    if ($BudgetBlockedStatuses -contains ([string]$budget.status)) { Exit-Router $EXIT_INVALID ('BUDGET-BLOCKED:' + $budget.status) }
    $plan = Get-ContextPlan -PlanPath $ContextPlanPath -CtxId $ContextTaskId
    if ($null -eq $plan) { Exit-Router $EXIT_INVALID 'CONTEXT-PLAN-MISSING' }
    $registry = Load-ModelRegistry -Path $RegistryPath
    if ($null -eq $registry -or (Get-ModelList $registry).Count -eq 0) { Exit-Router $EXIT_INVALID 'REGISTRY-INVALID' }
    $profiles = Load-RiskProfiles -Path $ProfilesPath
    if ($null -eq $profiles -or -not $profiles.PSObject.Properties.Name -contains 'risk_profiles') { Exit-Router $EXIT_INVALID 'PROFILES-INVALID' }
    $dir = Get-RouterDir $TaskId
    $existing = Load-Status $dir
    if ($null -ne $existing -and $TerminalStatuses -notcontains ([string]$existing.status)) { Exit-Router $EXIT_ACTIVE 'ACTIVE-TASK-EXISTS' }
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $req = New-RouteRequestObject -Id $TaskId -Proj $ProjectPath -Summary $TaskSummary -Tags $TaskTags -Risk $RiskLevel `
        -CurProvider $CurrentProvider -CurModel $CurrentModel -Caps $RequiredCapabilities `
        -CostTier $PreferredCostTier -LatencyTier $PreferredLatencyTier -OwnerPref $OwnerModelPreference `
        -PlanPath $ContextPlanPath -BudgetId $BudgetTaskId -CtxId $ContextTaskId -MemId $MemoryTaskId -Forbidden $ForbiddenModels `
        -PreapprovalId $OwnerPreapprovalId -MirrorPath $PublishMirrorPath -Repo $GitHubRepository -Visibility $RepositoryVisibility `
        -Branch $GitBranch -Push $PushMode -Workflow $CodemagicWorkflow -Artifact $ArtifactKind -Signing $SigningMode `
        -Distribution $DistributionTarget -Architecture $TargetArchitecture -Actions $RequestedActions
    Write-JsonAtomic -Path (Join-Path $dir 'route-request.json') -Obj $req
    $st = New-StatusObject -Id $TaskId -State 'ROUTE_INITIALIZED'
    $st.risk_level = $RiskLevel
    $st.current_provider = $CurrentProvider
    $st.current_model = $CurrentModel
    $st.owner_approval_required = ($RiskLevel -eq 'L4')
    Save-Status -StateDir $dir -Status $st
    Write-Event -StateDir $dir -ActionName 'Initialize' -Detail ('ROUTE_INITIALIZED:' + $TaskId)
    Write-Output ('OK|Initialize|' + $TaskId)
    exit $EXIT_OK
}
function Invoke-Evaluate {
    if (-not (Test-TaskId $TaskId)) { Exit-Router $EXIT_INVALID 'INVALID-TASKID' }
    $dir = Get-RouterDir $TaskId
    $reqPath = Join-Path $dir 'route-request.json'
    $st = Load-Status $dir
    if ($null -eq $st -or -not (Test-Path -LiteralPath $reqPath)) { Exit-Router $EXIT_NOT_INIT 'NOT-INITIALIZED' }
    if ($TerminalStatuses -contains ([string]$st.status)) { Exit-Router $EXIT_INVALID ('CLOSED-CANNOT-EVALUATE:' + $st.status) }
    $req = Read-JsonFile -Path $reqPath -Required $true
    $decPath = Join-Path $dir 'route-decision.json'
    if ((Test-Path -LiteralPath $decPath) -and -not $ForceReevaluate) {
        $existing = Read-JsonFile -Path $decPath -Required $true
        if ($existing.decision) {
            Write-Output ('DECISION|' + $existing.decision + '|existing|' + $existing.decision_fingerprint)
            Write-Output ('STATUS|' + $st.status)
            exit $EXIT_OK
        }
    }
    $dec = Invoke-EvaluateCore -Req $req -OverrideTarget $null
    $override = $null
    $ovPath = Join-Path $dir 'owner-override.json'
    if (Test-Path -LiteralPath $ovPath) { $override = Read-JsonFile -Path $ovPath -Required $true }
    if ($override) {
        $target = [ordered]@{ provider = [string]$override.requested_provider; model = [string]$override.requested_model }
        $dec = Invoke-EvaluateCore -Req $req -OverrideTarget $target
    }
    Write-JsonAtomic -Path $decPath -Obj $dec
    $st.status = 'ROUTE_EVALUATED'
    $st.decision = [string]$dec.decision
    $st.current_provider = [string]$req.current_provider
    $st.current_model = [string]$req.current_model
    $st.selected_provider = [string]$dec.selected_provider
    $st.selected_model = [string]$dec.selected_model
    $st.selected_profile = [string]$dec.selected_profile
    $st.required_switch = [bool]$dec.required_switch
    $st.recommended_shortcut = [string]$dec.recommended_shortcut
    $st.hard_requirements_met = [bool]$dec.hard_requirements_met
    $st.owner_approval_required = [bool]($dec.decision -eq 'OWNER_APPROVAL_REQUIRED')
    $st.authorization_kind = [string]$dec.authorization_kind
    $st.owner_preapproval_id = [string]$dec.owner_preapproval_id
    $st.last_warning = [string]$dec.warning
    $st.updated_at = (Get-Date).ToString('o')
    if ($override) { $st.override_recorded = $true }
    Save-Status -StateDir $dir -Status $st
    Write-Event -StateDir $dir -ActionName 'Evaluate' -Detail ('ROUTE_EVALUATED:' + $dec.decision)
    Write-Output ('DECISION|' + $dec.decision + '|' + $dec.selected_provider + '|' + $dec.selected_model + '|' + $dec.decision_fingerprint)
    Write-Output ('STATUS|' + $st.status)
    exit $EXIT_OK
}
function Invoke-ApproveOverride {
    if (-not (Test-TaskId $TaskId)) { Exit-Router $EXIT_INVALID 'INVALID-TASKID' }
    if ($ApprovalSource -ne 'owner') { Exit-Router $EXIT_INVALID 'APPROVAL-SOURCE-MUST-BE-OWNER' }
    if (-not (Test-ApprovalId $ApprovalId)) { Exit-Router $EXIT_INVALID 'INVALID-APPROVAL-ID' }
    if (-not $RequestedProvider -or -not $RequestedModel) { Exit-Router $EXIT_INVALID 'REQUESTED-MODEL-REQUIRED' }
    $dir = Get-RouterDir $TaskId
    $st = Load-Status $dir
    if ($null -eq $st) { Exit-Router $EXIT_NOT_INIT 'NOT-INITIALIZED' }
    $ov = [ordered]@{
        task_id = $TaskId
        approval_source = 'owner'
        approval_id = $ApprovalId
        requested_provider = $RequestedProvider
        requested_model = $RequestedModel
        reason = $Reason
        created_at = (Get-Date).ToString('o')
    }
    Write-JsonAtomic -Path (Join-Path $dir 'owner-override.json') -Obj $ov
    Write-Event -StateDir $dir -ActionName 'ApproveOverride' -Detail ('OWNER-OVERRIDE-RECORDED:' + $ApprovalId)
    Write-Output ('OK|ApproveOverride|' + $ApprovalId)
    exit $EXIT_OK
}
function Invoke-VerifyCurrentModel {
    if (-not (Test-TaskId $TaskId)) { Exit-Router $EXIT_INVALID 'INVALID-TASKID' }
    $dir = Get-RouterDir $TaskId
    $st = Load-Status $dir
    $decPath = Join-Path $dir 'route-decision.json'
    if ($null -eq $st -or -not (Test-Path -LiteralPath $decPath)) { Exit-Router $EXIT_NOT_INIT 'NOT-INITIALIZED' }
    $dec = Read-JsonFile -Path $decPath -Required $true
    $identity = Get-ConfigIdentity -Path $ConfigPath
    if (-not $identity) { Exit-Router $EXIT_BLOCKED 'PROVIDER-DETECTION-FAILED' }
    $prov = [string]$identity.provider
    $mod = [string]$identity.model
    $requiredIsRuntimeSelected = ([string]$dec.selected_model -eq 'runtime-selected')
    $match = ($prov -eq [string]$dec.selected_provider -and $mod -eq [string]$dec.selected_model)
    if (-not $match -and $requiredIsRuntimeSelected -and $prov -eq [string]$dec.selected_provider) { $match = $true }
    if ($match) {
        $st.status = 'ROUTE_VERIFIED'
        $st.route_verified = $true
        $st.current_provider = $prov
        $st.current_model = $mod
        $st.last_warning = ''
        $st.updated_at = (Get-Date).ToString('o')
        Save-Status -StateDir $dir -Status $st
        Write-Event -StateDir $dir -ActionName 'VerifyCurrentModel' -Detail 'ROUTE_VERIFIED'
        Write-Output ('OK|VerifyCurrentModel|verified|' + $prov + '|' + $mod)
        exit $EXIT_OK
    }
    $st.route_verified = $false
    $st.last_warning = ('MODEL-MISMATCH:current=' + $prov + ':' + $mod + ' required=' + $dec.selected_provider + ':' + $dec.selected_model)
    $st.updated_at = (Get-Date).ToString('o')
    Save-Status -StateDir $dir -Status $st
    Write-Event -StateDir $dir -ActionName 'VerifyCurrentModel' -Detail 'MODEL-MISMATCH'
    Write-Output ('FAIL|VerifyCurrentModel|mismatch|' + $prov + '|' + $mod)
    exit $EXIT_NOT_VERIFIED
}
function Invoke-BuildSwitchHandoff {
    if (-not (Test-TaskId $TaskId)) { Exit-Router $EXIT_INVALID 'INVALID-TASKID' }
    $dir = Get-RouterDir $TaskId
    $st = Load-Status $dir
    $decPath = Join-Path $dir 'route-decision.json'
    if ($null -eq $st -or -not (Test-Path -LiteralPath $decPath)) { Exit-Router $EXIT_NOT_INIT 'NOT-INITIALIZED' }
    $dec = Read-JsonFile -Path $decPath -Required $true
    $req = Read-JsonFile -Path (Join-Path $dir 'route-request.json') -Required $true
    $allow = ($dec.decision -eq 'SWITCH_REQUIRED')
    if (-not $allow -and $dec.decision -eq 'SWITCH_RECOMMENDED') {
        $ovPath = Join-Path $dir 'owner-override.json'
        if (Test-Path -LiteralPath $ovPath) { $allow = $true }
    }
    if (-not $allow) { Exit-Router $EXIT_INVALID 'SWITCH-HANDOFF-NOT-ALLOWED' }
    $selectedFiles = @()
    $plan = Get-ContextPlan -PlanPath $req.context_plan_path -CtxId $req.context_task_id
    if ($plan -and $plan.PSObject.Properties.Name -contains 'selected_files') {
        foreach ($f in @($plan.selected_files)) {
            if ($f.PSObject.Properties.Name -contains 'relative_path') { $selectedFiles += [string]$f.relative_path }
        }
    }
    $ho = [ordered]@{
        task_id = $TaskId
        project_path = [string]$req.project_path
        task_summary = [string]$req.task_summary
        risk_level = [string]$req.risk_level
        current_provider = [string]$req.current_provider
        required_provider = [string]$dec.selected_provider
        required_model = [string]$dec.selected_model
        required_profile = [string]$dec.selected_profile
        recommended_shortcut = [string]$dec.recommended_shortcut
        budget_task_id = [string]$req.budget_task_id
        context_task_id = [string]$req.context_task_id
        context_plan_path = [string]$req.context_plan_path
        selected_files = @($selectedFiles)
        next_action = 'owner-starts-required-desktop-shortcut-then-new-model-runs-VerifyCurrentModel'
        verification_required = $true
        created_at = (Get-Date).ToString('o')
    }
    Write-JsonAtomic -Path (Join-Path $dir 'model-switch-handoff.json') -Obj $ho
    $st.status = 'HANDOFF_READY'
    $st.updated_at = (Get-Date).ToString('o')
    Save-Status -StateDir $dir -Status $st
    Write-Event -StateDir $dir -ActionName 'BuildSwitchHandoff' -Detail 'HANDOFF_READY'
    Write-Output ('OK|BuildSwitchHandoff|' + $dec.selected_provider + ':' + $dec.selected_model)
    exit $EXIT_OK
}
function Invoke-Resume {
    if (-not (Test-TaskId $TaskId)) { Exit-Router $EXIT_INVALID 'INVALID-TASKID' }
    $dir = Get-RouterDir $TaskId
    $st = Load-Status $dir
    $decPath = Join-Path $dir 'route-decision.json'
    if ($null -eq $st -or -not (Test-Path -LiteralPath $decPath)) { Exit-Router $EXIT_NOT_INIT 'NOT-INITIALIZED' }
    if ($TerminalStatuses -contains ([string]$st.status)) { Exit-Router $EXIT_INVALID ('CLOSED-CANNOT-RESUME:' + $st.status) }
    $dec = Read-JsonFile -Path $decPath -Required $true
    Write-Output ('RESUME|' + $st.task_id + '|' + $st.status + '|' + $dec.decision + '|' + $dec.decision_fingerprint)
    exit $EXIT_OK
}
function Invoke-Status {
    if (-not (Test-TaskId $TaskId)) { Exit-Router $EXIT_INVALID 'INVALID-TASKID' }
    $dir = Get-RouterDir $TaskId
    $st = Load-Status $dir
    if ($null -eq $st) { Exit-Router $EXIT_NOT_INIT 'NOT-INITIALIZED' }
    $decPath = Join-Path $dir 'route-decision.json'
    $dec = $null
    if (Test-Path -LiteralPath $decPath) { $dec = Read-JsonFile -Path $decPath -Required $true }
    Write-Output ('TaskId=' + $st.task_id)
    Write-Output ('Decision=' + $(if ($dec) { $dec.decision } else { '' }))
    Write-Output ('CurrentProvider=' + $st.current_provider)
    Write-Output ('CurrentModel=' + $st.current_model)
    Write-Output ('SelectedProvider=' + $st.selected_provider)
    Write-Output ('SelectedModel=' + $st.selected_model)
    Write-Output ('RequiredSwitch=' + $st.required_switch)
    Write-Output ('RecommendedShortcut=' + $st.recommended_shortcut)
    Write-Output ('RiskLevel=' + $st.risk_level)
    Write-Output ('HardRequirementsMet=' + $st.hard_requirements_met)
    Write-Output ('OwnerApprovalRequired=' + $st.owner_approval_required)
    Write-Output ('AuthorizationKind=' + $st.authorization_kind)
    Write-Output ('OwnerPreapprovalId=' + $st.owner_preapproval_id)
    Write-Output ('RouteVerified=' + $st.route_verified)
    Write-Output ('LastWarning=' + $st.last_warning)
    exit $EXIT_OK
}
function Invoke-Close {
    if (-not (Test-TaskId $TaskId)) { Exit-Router $EXIT_INVALID 'INVALID-TASKID' }
    $dir = Get-RouterDir $TaskId
    $st = Load-Status $dir
    $decPath = Join-Path $dir 'route-decision.json'
    if ($null -eq $st -or -not (Test-Path -LiteralPath $decPath)) { Exit-Router $EXIT_NOT_INIT 'NOT-INITIALIZED' }
    $dec = Read-JsonFile -Path $decPath -Required $true
    $allowed = $false
    if ($Outcome -eq 'COMPLETED') {
        if ($dec.decision -eq 'CURRENT_MODEL_ACCEPTED' -and $st.route_verified) { $allowed = $true }
        elseif (($dec.decision -eq 'SWITCH_REQUIRED' -or $dec.decision -eq 'SWITCH_RECOMMENDED') -and $st.route_verified) { $allowed = $true }
        elseif ($dec.decision -eq 'OWNER_APPROVAL_REQUIRED' -and $st.override_recorded -and $st.route_verified) { $allowed = $true }
    }
    if (-not $allowed) { Exit-Router $EXIT_CLOSE_REFUSED 'CLOSE-REFUSED-NOT-VERIFIED-OR-NOT-ACCEPTED' }
    $st.status = 'CLOSED'
    $st.updated_at = (Get-Date).ToString('o')
    Save-Status -StateDir $dir -Status $st
    Write-Event -StateDir $dir -ActionName 'Close' -Detail ('CLOSED:' + $Outcome)
    Write-Output ('OK|Close|' + $Outcome)
    exit $EXIT_OK
}
if (-not $Action) { Exit-Router $EXIT_INVALID 'INVALID-ACTION' }
if (-not (Test-TaskId $TaskId)) { Exit-Router $EXIT_INVALID 'INVALID-TASKID' }
if (-not $ExecutorRoot) { $ExecutorRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot "../../..")).Path }
$ExecutorRoot = [System.IO.Path]::GetFullPath($ExecutorRoot)
if (-not $RegistryPath) { $RegistryPath = Join-Path $ExecutorRoot 'registry\models.yaml' }
if (-not $ProfilesPath) { $ProfilesPath = Join-Path $ExecutorRoot 'skills\model-router\routing-profiles.json' }
if (-not $PreapprovalsPath) { $PreapprovalsPath = Join-Path $ExecutorRoot 'skills\model-router\scoped-owner-preapprovals.json' }
if (-not $ConfigPath) { $ConfigPath = Join-Path $ExecutorRoot 'config\route-identity.toml' }
if (-not $ContextPlanPath -and $ContextTaskId) { $ContextPlanPath = Join-Path (Join-Path $ExecutorRoot 'runtime\context') ($ContextTaskId + '\context-plan.json') }
$TaskTags = @($TaskTags | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
$RequiredCapabilities = @($RequiredCapabilities | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
$ForbiddenModels = @($ForbiddenModels | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
$RequestedActions = @($RequestedActions | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
switch ($Action) {
    'Initialize' { Invoke-Initialize }
    'Evaluate' { Invoke-Evaluate }
    'ApproveOverride' { Invoke-ApproveOverride }
    'VerifyCurrentModel' { Invoke-VerifyCurrentModel }
    'BuildSwitchHandoff' { Invoke-BuildSwitchHandoff }
    'Resume' { Invoke-Resume }
    'Status' { Invoke-Status }
    'Close' { Invoke-Close }
    default { Exit-Router $EXIT_INVALID ('UNKNOWN-ACTION:' + $Action) }
}
