#============================================================
#  memory-compressor.ps1
#  Gui 共享全局 AI 执行总管 · Memory Compressor V1.0
#
#  兼容 Windows PowerShell 5.1；脚本 UTF-8 BOM；无第三方模块；
#  无网络；不保存完整聊天、大型工具输出与模型思考过程。
#
#  动作：
#    Initialize | AddCandidate | BuildDraft | ValidateDraft
#    BuildPromotionPlan | Promote | Resume | Status | Close
#
#  退出码：
#    0  正常 / VALID
#    10 Budget Guard 软上限
#    20 Budget Guard 硬上限 / 阻断
#    30 配置或状态损坏
#    40 输入无效
#    50 LIMIT_EXCEEDED
#    51 CONFLICT_REQUIRES_OWNER
#    52 NEEDS_OWNER_APPROVAL
#    53 STALE_TARGET_REBUILD_PLAN
#    54 ALREADY-ACTIVE
#    55 NOT-INITIALIZED
#    56 CLOSED
#    57 INVALID_DRAFT
#    58 NO_PLAN
#    59 PLAN_HASH_MISMATCH
#============================================================
param(
    [string]$Action = '',
    [string]$TaskId = '',
    [string]$ProjectPath = '',
    [string]$RiskLevel = '',
    [string]$MemoryProfile = '',
    [string]$BudgetTaskId = '',
    [string]$ContextTaskId = '',
    [string]$TaskSummary = '',
    [string]$MemoryId = '',
    [string]$Type = '',
    [string]$Statement = '',
    [string]$Confidence = '',
    [string]$TargetFile = '',
    [string]$CandidateStatus = '',
    [string]$EvidenceJson = '',
    [string]$EvidenceFile = '',
    [string]$OwnerApprovalId = '',
    [string]$SourceTaskId = '',
    [string]$ConflictWith = '',
    [string]$CandidatesFile = '',
    [string]$Outcome = '',
    [string]$Summary = '',
    [string]$ExecutorRoot = ''
)

$ErrorActionPreference = 'Stop'

$EXIT_OK = 0
$EXIT_SOFT = 10
$EXIT_HARD = 20
$EXIT_CORRUPT = 30
$EXIT_INVALID = 40
$EXIT_LIMIT = 50
$EXIT_CONFLICT = 51
$EXIT_APPROVAL = 52
$EXIT_STALE = 53
$EXIT_ACTIVE = 54
$EXIT_NOT_INIT = 55
$EXIT_CLOSED = 56
$EXIT_INVALID_DRAFT = 57
$EXIT_NO_PLAN = 58
$EXIT_PLAN_HASH = 59

$Utf8Bom = New-Object System.Text.UTF8Encoding($true)
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$TerminalStatuses = @('CLOSED')
$ValidRiskLevels = @('L1', 'L2', 'L3', 'L4', 'L3_STAGE', 'INFRA')
$ValidOutcomes = @('COMPLETED', 'BLOCKED', 'FAILED', 'ROLLED_BACK')
$PowerShellExe = (Get-Command powershell.exe -ErrorAction SilentlyContinue).Source
if (-not $PowerShellExe) { $PowerShellExe = 'powershell.exe' }

$ScriptsDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Definition }
$SkillDir = Split-Path -Parent $ScriptsDir
if (-not $ExecutorRoot) {
    $ExecutorRoot = [System.IO.Path]::GetFullPath((Split-Path -Parent (Split-Path -Parent $SkillDir)))
}
$ExecutorRoot = [System.IO.Path]::GetFullPath($ExecutorRoot)
$RuntimeMemoryRoot = Join-Path $ExecutorRoot 'runtime\memory'
$RuntimeBudgetRoot = Join-Path $ExecutorRoot 'runtime\budget'
$RuntimeContextRoot = Join-Path $ExecutorRoot 'runtime\context'
$ProfilesPath = Join-Path $SkillDir 'memory-profiles.json'
$ManagedStart = '<!-- GUI-EXECUTOR:MANAGED-START -->'
$ManagedEnd = '<!-- GUI-EXECUTOR:MANAGED-END -->'

function Exit-Mem {
    param([int]$Code, [string]$Message = '')
    if ($Message) { Write-Output ('ERROR|' + $Code + '|' + $Message) }
    exit $Code
}

function Test-TaskId {
    param([string]$Id)
    if ([string]::IsNullOrWhiteSpace($Id)) { return $false }
    if ($Id -notmatch '^[A-Za-z0-9_-]+$') { return $false }
    if ($Id -match '\.\.') { return $false }
    if ($Id -match '[\\/]') { return $false }
    return $true
}

function Test-ApprovalId {
    param([string]$Id)
    if ([string]::IsNullOrWhiteSpace($Id)) { return $false }
    if ($Id -notmatch '^[A-Za-z0-9_-]+$') { return $false }
    if ($Id -match '\.\.') { return $false }
    return $true
}

function Get-StatusDir {
    param([string]$Id)
    $dir = [System.IO.Path]::GetFullPath((Join-Path $RuntimeMemoryRoot $Id))
    $rootFull = [System.IO.Path]::GetFullPath($RuntimeMemoryRoot)
    if (-not $dir.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        Exit-Mem $EXIT_INVALID 'PATH-ESCAPE'
    }
    return $dir
}

function Resolve-ProjectRelativePath {
    param([string]$ProjectRoot, [string]$InputPath, [bool]$MustExist = $true)
    if ([string]::IsNullOrWhiteSpace($InputPath)) { throw 'EMPTY-PATH' }
    if ($InputPath -match '[?*]') { throw 'WILDCARD-NOT-ALLOWED' }
    if ($InputPath -match '\.\.') { throw 'PARENT-PATH-NOT-ALLOWED' }
    if ([System.IO.Path]::IsPathRooted($InputPath)) { throw 'ABSOLUTE-PATH-NOT-ALLOWED' }
    if ($InputPath -match '^[A-Za-z]:') { throw 'DRIVE-PATH-NOT-ALLOWED' }
    $rootFull = [System.IO.Path]::GetFullPath($ProjectRoot).TrimEnd('\')
    $combined = [System.IO.Path]::GetFullPath((Join-Path $rootFull $InputPath))
    if (-not $combined.StartsWith($rootFull + '\', [System.StringComparison]::OrdinalIgnoreCase)) { throw 'PROJECT-BOUNDARY-ESCAPE' }
    $relRaw = $combined.Substring($rootFull.Length + 1)
    $current = $rootFull
    foreach ($p in ($relRaw -split '\\')) {
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        $current = Join-Path $current $p
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { throw 'REPARSE-POINT-NOT-ALLOWED' }
        } elseif ($MustExist) {
            throw 'PATH-NOT-FOUND'
        }
    }
    return $relRaw.Replace('\', '/')
}

function Read-JsonFile {
    param([string]$Path, [bool]$Required = $true)
    if (-not (Test-Path -LiteralPath $Path)) {
        if ($Required) { Exit-Mem $EXIT_CORRUPT ('MISSING:' + $Path) }
        return $null
    }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { throw 'EMPTY-JSON' }
        return ($raw | ConvertFrom-Json)
    } catch {
        Exit-Mem $EXIT_CORRUPT ('JSON-PARSE-FAILED:' + (Split-Path -Leaf $Path) + '|' + $_.Exception.Message)
    }
}

function Write-JsonAtomic {
    param([string]$Path, $Obj)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = $Path + '.tmp'
    $json = $Obj | ConvertTo-Json -Depth 20
    [System.IO.File]::WriteAllText($tmp, $json, $Utf8NoBom)
    $verify = Get-Content -LiteralPath $tmp -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $verify) { Exit-Mem $EXIT_CORRUPT 'ATOMIC-WRITE-VERIFY-FAILED' }
    [System.IO.File]::WriteAllText($Path, $json, $Utf8NoBom)
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
}

function Get-FileHashSha256 {
    param([string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        return ([System.BitConverter]::ToString($sha.ComputeHash($fs))).Replace('-', '').ToLowerInvariant()
    } finally { $fs.Dispose() }
}

function Get-Sha256Hex {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    return ([System.BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant()
}

function Normalize-Statement {
    param([string]$Text)
    $t = $Text.Trim()
    $t = [regex]::Replace($t, '\s+', ' ')
    return $t
}

function Get-Status {
    param([string]$TaskId)
    $dir = Get-StatusDir $TaskId
    $p = Join-Path $dir 'memory-status.json'
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    return (Read-JsonFile -Path $p -Required $true)
}

function Save-Status {
    param([string]$TaskId, $Status)
    $dir = Get-StatusDir $TaskId
    $Status.updated_at = (Get-Date).ToString('o')
    Write-JsonAtomic -Path (Join-Path $dir 'memory-status.json') -Obj $Status
}

function Write-Event {
    param([string]$TaskId, [string]$ActionName, [string]$Detail = '')
    $dir = Get-StatusDir $TaskId
    $p = Join-Path $dir 'memory-events.jsonl'
    $ev = [ordered]@{
        at = (Get-Date).ToString('o')
        action = $ActionName
        detail = $Detail
    }
    $line = ($ev | ConvertTo-Json -Compress -Depth 10)
    [System.IO.File]::AppendAllText($p, $line + [Environment]::NewLine, $Utf8NoBom)
}

function Get-Profile {
    param([string]$Risk, [string]$ProfileOverride)
    $profiles = Read-JsonFile -Path $ProfilesPath -Required $true
    $pname = $ProfileOverride
    if (-not $pname) {
        $pname = $profiles.risk_default_mapping.$Risk
        if (-not $pname) { Exit-Mem $EXIT_INVALID 'UNKNOWN-RISK-LEVEL' }
    }
    $p = $profiles.profiles.$pname
    if ($null -eq $p) { Exit-Mem $EXIT_INVALID ('UNKNOWN-PROFILE:' + $pname) }
    return [pscustomobject]@{
        name = $pname
        max_candidates = [int]$p.max_candidates
        max_promoted_items = [int]$p.max_promoted_items
        max_statement_chars = [int]$p.max_statement_chars
        max_total_added_lines = [int]$p.max_total_added_lines
        requires_owner_approval = [bool]$p.requires_owner_approval
        allowed_types = @($profiles.allowed_types)
        confidence_levels = @($profiles.confidence_levels)
        evidence_types = @($profiles.evidence_source_types)
        target_mapping = $profiles.target_mapping
    }
}

function Get-BudgetState {
    param([string]$BudgetTaskId)
    if (-not (Test-TaskId $BudgetTaskId)) { Exit-Mem $EXIT_INVALID 'INVALID-BUDGET-TASK-ID' }
    $p = Join-Path $RuntimeBudgetRoot (Join-Path $BudgetTaskId 'state.json')
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    return (Read-JsonFile -Path $p -Required $true)
}

function Get-ReadRecords {
    param([string]$ContextTaskId)
    if (-not (Test-TaskId $ContextTaskId)) { Exit-Mem $EXIT_INVALID 'INVALID-CONTEXT-TASK-ID' }
    $p = Join-Path $RuntimeContextRoot (Join-Path $ContextTaskId 'context-status.json')
    if (-not (Test-Path -LiteralPath $p)) { return @() }
    $s = Read-JsonFile -Path $p -Required $true
    return @($s.read_records)
}

function Invoke-BudgetGuard {
    param([string[]]$GuardArgs)
    $bgScript = Join-Path $ExecutorRoot 'skills\budget-guard\scripts\budget-guard.ps1'
    $out = & $PowerShellExe -NoProfile -ExecutionPolicy Bypass -File $bgScript @GuardArgs 2>&1
    $code = $LASTEXITCODE
    if ($null -eq $code) { $code = 0 }
    return [pscustomobject]@{ Code = [int]$code; Out = ($out -join "`n") }
}

function Test-Evidence {
    param($E, [string]$ProjectRoot, [string]$ExecutorRoot, $ReadRecords, $EvidenceTypes)
    if ($null -eq $E) { return @{ ok = $false; reason = 'NO-EVIDENCE-OBJECT' } }
    $st = [string]$E.source_type
    if ($EvidenceTypes -notcontains $st) { return @{ ok = $false; reason = 'UNKNOWN-SOURCE-TYPE' } }
    if ([string]::IsNullOrWhiteSpace([string]$E.reference)) { return @{ ok = $false; reason = 'NO-REFERENCE' } }
    if ([string]::IsNullOrWhiteSpace([string]$E.observed_at)) { return @{ ok = $false; reason = 'NO-OBSERVED-AT' } }
    $hash = if ($E.content_hash) { ([string]$E.content_hash).ToLowerInvariant() } else { '' }
    if ($hash -and $hash -notmatch '^[a-f0-9]{64}$') { return @{ ok = $false; reason = 'INVALID-HASH' } }
    $rel = if ($E.relative_path) { ([string]$E.relative_path).Replace('\', '/') } else { '' }
    if ($st -eq 'owner-approval') {
        if (-not (Test-ApprovalId ([string]$E.reference))) { return @{ ok = $false; reason = 'INVALID-APPROVAL-ID' } }
        return @{ ok = $true; reason = '' }
    }
    if ($st -eq 'git') {
        $ref = [string]$E.reference
        if ($ref -ne 'working-tree' -and $ref -notmatch '^[A-Fa-f0-9]{7,40}$') { return @{ ok = $false; reason = 'INVALID-GIT-REF' } }
        return @{ ok = $true; reason = '' }
    }
    if (-not $rel) { return @{ ok = $false; reason = 'NO-RELATIVE-PATH' } }
    if ($st -eq 'task-result' -and $rel -notmatch '^(runtime/memory/|\.gui-executor/tasks/)') { return @{ ok = $false; reason = 'INVALID-TASK-RESULT-PATH' } }
    if ($st -eq 'test-report' -and $rel -notmatch '^(tests/|runtime/reports/)') { return @{ ok = $false; reason = 'INVALID-TEST-REPORT-PATH' } }
    $abs = $null
    try {
        $projRel = Resolve-ProjectRelativePath -ProjectRoot $ProjectRoot -InputPath $rel -MustExist $false
        $abs = Join-Path $ProjectRoot $projRel
    } catch {
        try {
            $execRel = Resolve-ProjectRelativePath -ProjectRoot $ExecutorRoot -InputPath $rel -MustExist $false
            $abs = Join-Path $ExecutorRoot $execRel
        } catch {
            return @{ ok = $false; reason = 'PATH-INVALID' }
        }
    }
    if (-not (Test-Path -LiteralPath $abs)) { return @{ ok = $false; reason = 'FILE-MISSING' } }
    if ($hash) {
        $cur = Get-FileHashSha256 $abs
        if ($cur -ne $hash) { return @{ ok = $false; reason = 'HASH-MISMATCH' } }
    }
    if ($st -in @('record-read', 'context-plan', 'project-memory')) {
        $norm = $rel.ToLowerInvariant()
        $found = $false
        foreach ($r in @($ReadRecords)) {
            if (([string]$r.relative_path).Replace('\', '/').ToLowerInvariant() -eq $norm) { $found = $true; break }
        }
        if (-not $found) { return @{ ok = $false; reason = 'NOT-RECORD-READ' } }
    }
    return @{ ok = $true; reason = '' }
}

function Normalize-TargetFile {
    param([string]$TargetInput, [string]$ProjectRoot)
    if ([string]::IsNullOrWhiteSpace($TargetInput)) { throw 'EMPTY-TARGET-FILE' }
    $t = $TargetInput.Trim().Replace('/', '\')
    if ($t -match '^\.gui-executor\\(.+)$') { $t = $Matches[1] }
    if ($t -match '^([A-Za-z0-9_\-]+)\.md$') {
        $t = '.gui-executor\' + $t
    } elseif ($t -match '^tasks\\(.+)$') {
        $t = '.gui-executor\' + $t
    } elseif ($t -notmatch '^\.gui-executor\\.+\.md$') {
        throw 'UNSUPPORTED-TARGET-FILE'
    }
    $rel = Resolve-ProjectRelativePath -ProjectRoot $ProjectRoot -InputPath $t -MustExist $false
    return $rel.Replace('\', '/')
}

function Get-TargetLeaf {
    param([string]$Rel)
    $parts = $Rel -split '/'
    return $parts[$parts.Count - 1]
}

function New-Fingerprint {
    param([string]$Type, [string]$Statement, [string]$TargetFile, [string]$SourceTaskId)
    $norm = ($Type + '|' + $Statement + '|' + $TargetFile + '|' + $SourceTaskId)
    return (Get-Sha256Hex $norm)
}

function Get-Candidates {
    param([string]$TaskId)
    $dir = Get-StatusDir $TaskId
    $p = Join-Path $dir 'memory-candidates.jsonl'
    $list = New-Object System.Collections.ArrayList
    if (-not (Test-Path -LiteralPath $p)) { return ,$list }
    foreach ($line in (Get-Content -LiteralPath $p -Encoding UTF8)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $null = $list.Add(($line | ConvertFrom-Json)) } catch { Exit-Mem $EXIT_CORRUPT 'CANDIDATES-JSONL-CORRUPT' }
    }
    return ,$list
}

function Write-Candidates {
    param([string]$TaskId, $Candidates)
    $dir = Get-StatusDir $TaskId
    $p = Join-Path $dir 'memory-candidates.jsonl'
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($c in @($Candidates)) {
        $lines.Add(($c | ConvertTo-Json -Compress -Depth 20))
    }
    [System.IO.File]::WriteAllLines($p, $lines, $Utf8NoBom)
}

function Test-Similar {
    param([string]$A, [string]$B)
    if ([string]::IsNullOrWhiteSpace($A) -or [string]::IsNullOrWhiteSpace($B)) { return $false }
    if ($A -eq $B) { return $false }
    $sa = $A.ToLowerInvariant(); $sb = $B.ToLowerInvariant()
    $bigrams = @{}
    if ($sa.Length -lt 6 -or $sb.Length -lt 6) { return $false }
    for ($i = 0; $i -lt $sa.Length - 1; $i++) { $k = $sa.Substring($i, 2); $bigrams[$k] = $true }
    $inter = 0; $union = $bigrams.Count
    for ($i = 0; $i -lt $sb.Length - 1; $i++) {
        $k = $sb.Substring($i, 2)
        if ($bigrams.ContainsKey($k)) { $inter++ } else { $union++ }
    }
    if ($union -eq 0) { return $false }
    return (($inter / $union) -ge 0.8)
}

function Test-ConflictPolarity {
    param([string]$A, [string]$B)
    $neg = '(不|否|禁止|无法|没有|未|拒绝|取消|not|no|never)'
    $aNeg = [bool]($A -match $neg)
    $bNeg = [bool]($B -match $neg)
    return ($aNeg -xor $bNeg)
}

function Get-EvidenceRefs {
    param($Evidence)
    $refs = New-Object System.Collections.Generic.List[string]
    foreach ($e in @($Evidence)) {
        $st = [string]$e.source_type
        if ($st -eq 'owner-approval') { $refs.Add('approval:' + [string]$e.reference) }
        elseif ($st -eq 'git') { $refs.Add('git:' + ([string]$e.reference).Substring(0, [Math]::Min(8, ([string]$e.reference).Length))) }
        elseif ($e.relative_path) {
            $leaf = Split-Path -Leaf ([string]$e.relative_path)
            $h = if ($e.content_hash) { ([string]$e.content_hash).Substring(0, 8) } else { 'no-hash' }
            $refs.Add($st + ':' + $leaf + '@' + $h)
        } else { $refs.Add($st) }
    }
    return (($refs | Select-Object -Unique) -join ';')
}

function Format-PromotedLine {
    param($Item)
    $refs = Get-EvidenceRefs -Evidence $Item.evidence
    $line = '- [' + [string]$Item.type + '] ' + [string]$Item.statement + '（证据: ' + $refs + '；置信: ' + [string]$Item.confidence + '；来源: ' + [string]$Item.source_task_id + '）'
    return $line
}

function Get-ManagedBlockContent {
    param([string]$Raw, [string]$MarkerStart, [string]$MarkerEnd)
    $si = $Raw.IndexOf($MarkerStart)
    $ei = $Raw.IndexOf($MarkerEnd)
    if ($si -lt 0 -or $ei -lt 0 -or $ei -lt $si) { return $null }
    $start = $si + $MarkerStart.Length
    $inner = $Raw.Substring($start, $ei - $start)
    return [pscustomobject]@{ start = $si; end = $ei + $MarkerEnd.Length; inner = $inner }
}

function Add-LinesToManagedFile {
    param([string]$Raw, [string[]]$Lines)
    $block = Get-ManagedBlockContent -Raw $Raw -MarkerStart $ManagedStart -MarkerEnd $ManagedEnd
    if ($null -ne $block) {
        $inner = $block.inner.TrimEnd("`r", "`n", ' ', "`t")
        $sep = if ($inner) { "`r`n" } else { '' }
        $newInner = $inner + $sep + ($Lines -join "`r`n") + "`r`n"
        return $Raw.Substring(0, $block.start) + $ManagedStart + "`r`n" + $newInner + $ManagedEnd + "`r`n" + $Raw.Substring($block.end)
    }
    $blockText = "`r`n" + $ManagedStart + "`r`n## GUI Executor 自动管理区块（勿手动编辑）`r`n" + ($Lines -join "`r`n") + "`r`n" + $ManagedEnd + "`r`n"
    $rawTrimmed = $Raw.TrimEnd("`r", "`n")
    return $rawTrimmed + $blockText
}

function Test-StatementExistsInFile {
    param([string]$AbsPath, [string]$Statement)
    if (-not (Test-Path -LiteralPath $AbsPath)) { return $false }
    $raw = Get-Content -LiteralPath $AbsPath -Raw -Encoding UTF8
    return $raw.Contains($Statement)
}

function Assert-NotClosed {
    param($Status)
    if ($null -eq $Status) { Exit-Mem $EXIT_NOT_INIT 'NOT-INITIALIZED' }
    if ($Status.status -eq 'CLOSED') { Exit-Mem $EXIT_CLOSED 'TASK-CLOSED' }
}

function Assert-NotTerminalBudget {
    param($BudgetState)
    $terminal = @('STOP_REQUIRED', 'BLOCKED_REPEAT_COMMAND', 'BLOCKED_REPEAT_STRATEGY', 'BLOCKED_REPEATED_READ', 'AUDIT_GAP_DETECTED', 'CLOSED', 'NEEDS_OWNER_APPROVAL')
    if ($null -eq $BudgetState) { Exit-Mem $EXIT_INVALID 'BUDGET-GUARD-MISSING' }
    if ($terminal -contains [string]$BudgetState.status) { Exit-Mem $EXIT_HARD ('BUDGET-GUARD-BLOCKED:' + $BudgetState.status) }
}

# ============================================================
# 动作分发
# ============================================================
if (-not $Action) { Exit-Mem $EXIT_INVALID 'INVALID-ACTION' }
if (-not (Test-TaskId $TaskId)) { Exit-Mem $EXIT_INVALID 'INVALID-TASKID' }
$StatusDir = Get-StatusDir $TaskId

switch ($Action) {

    'Initialize' {
        if (-not $RiskLevel) { Exit-Mem $EXIT_INVALID 'NO-RISK-LEVEL' }
        $RiskLevel = $RiskLevel.ToUpperInvariant()
        if ($ValidRiskLevels -notcontains $RiskLevel) { Exit-Mem $EXIT_INVALID 'UNKNOWN-RISK-LEVEL' }
        if ($MemoryProfile) {
            $MemoryProfile = $MemoryProfile.ToUpperInvariant()
            $knownProfiles = @('COMPACT', 'STANDARD', 'EXTENDED')
            if ($knownProfiles -notcontains $MemoryProfile) { Exit-Mem $EXIT_INVALID 'UNKNOWN-PROFILE' }
        }
        if (-not $ProjectPath) { Exit-Mem $EXIT_INVALID 'NO-PROJECT-PATH' }
        if (-not (Test-Path -LiteralPath $ProjectPath)) { Exit-Mem $EXIT_INVALID 'PROJECT-PATH-NOT-FOUND' }
        $ProjectPath = [System.IO.Path]::GetFullPath($ProjectPath)
        if (-not (Test-Path -LiteralPath (Join-Path $ProjectPath '.gui-executor'))) { Exit-Mem $EXIT_INVALID 'GUI-EXECUTOR-DIR-MISSING' }
        if (-not $BudgetTaskId) { Exit-Mem $EXIT_INVALID 'NO-BUDGET-TASK-ID' }
        $budgetState = Get-BudgetState -BudgetTaskId $BudgetTaskId
        Assert-NotTerminalBudget $budgetState
        if (-not $ContextTaskId) { Exit-Mem $EXIT_INVALID 'NO-CONTEXT-TASK-ID' }
        if (-not (Test-TaskId $ContextTaskId)) { Exit-Mem $EXIT_INVALID 'INVALID-CONTEXT-TASK-ID' }
        $ctxPlan = Join-Path $RuntimeContextRoot (Join-Path $ContextTaskId 'context-plan.json')
        if (-not (Test-Path -LiteralPath $ctxPlan)) { Exit-Mem $EXIT_INVALID 'CONTEXT-PLAN-MISSING' }
        if ($TaskSummary.Length -gt 500) { Exit-Mem $EXIT_INVALID 'TASK-SUMMARY-TOO-LONG' }
        $profile = Get-Profile -Risk $RiskLevel -ProfileOverride $MemoryProfile
        $existing = Get-Status $TaskId
        if ($null -ne $existing -and $TerminalStatuses -notcontains [string]$existing.status) {
            Exit-Mem $EXIT_ACTIVE ('ALREADY-ACTIVE:' + $existing.status)
        }
        if (-not (Test-Path -LiteralPath $StatusDir)) { New-Item -ItemType Directory -Path $StatusDir -Force | Out-Null }
        $now = (Get-Date).ToString('o')
        $req = [ordered]@{
            task_id = $TaskId
            project_path = $ProjectPath
            risk_level = $RiskLevel
            memory_profile = $profile.name
            budget_task_id = $BudgetTaskId
            context_task_id = $ContextTaskId
            task_summary = $TaskSummary
            owner_approval_required = $profile.requires_owner_approval
            created_at = $now
        }
        Write-JsonAtomic -Path (Join-Path $StatusDir 'memory-request.json') -Obj ([pscustomobject]$req)
        $st = [ordered]@{
            task_id = $TaskId
            project_path = $ProjectPath
            risk_level = $RiskLevel
            memory_profile = $profile.name
            budget_task_id = $BudgetTaskId
            context_task_id = $ContextTaskId
            status = 'ACTIVE'
            candidate_count = 0
            accepted_count = 0
            rejected_count = 0
            conflict_count = 0
            approval_required_count = 0
            planned_file_count = 0
            promoted_count = 0
            budget_status = [string]$budgetState.status
            last_warning = $null
            plan_hash = $null
            started_at = $now
            updated_at = $now
            closed_at = $null
            outcome = $null
        }
        Write-JsonAtomic -Path (Join-Path $StatusDir 'memory-status.json') -Obj ([pscustomobject]$st)
        Write-Event -TaskId $TaskId -ActionName 'Initialize' -Detail ('MEMORY_INITIALIZED:' + $RiskLevel + '|' + $profile.name)
        Write-Output ('OK|Initialize|' + $TaskId + '|profile=' + $profile.name)
        exit $EXIT_OK
    }

    'AddCandidate' {
        $st = Get-Status $TaskId
        Assert-NotClosed $st
        $profile = Get-Profile -Risk ([string]$st.risk_level) -ProfileOverride ([string]$st.memory_profile)
        $budgetState = Get-BudgetState -BudgetTaskId ([string]$st.budget_task_id)
        Assert-NotTerminalBudget $budgetState
        $ProjectRoot = [System.IO.Path]::GetFullPath([string]$st.project_path)
        $readRecords = Get-ReadRecords -ContextTaskId ([string]$st.context_task_id)
        $existingCandidates = Get-Candidates $TaskId
        $inputs = New-Object System.Collections.ArrayList
        if ($CandidatesFile) {
            if (-not (Test-Path -LiteralPath $CandidatesFile)) { Exit-Mem $EXIT_INVALID 'CANDIDATES-FILE-MISSING' }
            $raw = Get-Content -LiteralPath $CandidatesFile -Raw -Encoding UTF8
            try {
                $parsed = $raw | ConvertFrom-Json
                if ($parsed -is [System.Array]) { foreach ($x in $parsed) { $null = $inputs.Add($x) } }
                else { $null = $inputs.Add($parsed) }
            } catch { Exit-Mem $EXIT_INVALID 'CANDIDATES-FILE-PARSE-FAILED' }
        } else {
            if (-not $Type) { Exit-Mem $EXIT_INVALID 'NO-TYPE' }
            $one = [pscustomobject]@{
                memory_id = $MemoryId
                type = $Type
                statement = $Statement
                confidence = $Confidence
                target_file = $TargetFile
                owner_approval_id = $OwnerApprovalId
                source_task_id = if ($SourceTaskId) { $SourceTaskId } else { $TaskId }
                conflict_with = $ConflictWith
                evidence_json = $EvidenceJson
                evidence_file = $EvidenceFile
            }
            $null = $inputs.Add($one)
        }
        $added = 0; $merged = 0; $rejected = 0; $conflictMarked = 0
        foreach ($inp in $inputs) {
            if (@($existingCandidates).Count -ge [int]$profile.max_candidates) {
                $st.last_warning = 'LIMIT_EXCEEDED:max_candidates'
                Save-Status $TaskId $st
                Write-Event -TaskId $TaskId -ActionName 'AddCandidate' -Detail 'LIMIT_EXCEEDED'
                Exit-Mem $EXIT_LIMIT 'LIMIT_EXCEEDED:max_candidates'
            }
            $type = ([string]$inp.type).Trim().ToUpperInvariant()
            if ($profile.allowed_types -notcontains $type) { Exit-Mem $EXIT_INVALID ('UNKNOWN-TYPE:' + $type) }
            $stmt = Normalize-Statement ([string]$inp.statement)
            if (-not $stmt) { Exit-Mem $EXIT_INVALID 'NO-STATEMENT' }
            if ($stmt.Length -gt [int]$profile.max_statement_chars) { Exit-Mem $EXIT_INVALID 'STATEMENT-TOO-LONG' }
            if ($stmt -match '[\r\n]') { Exit-Mem $EXIT_INVALID 'STATEMENT-MULTILINE-NOT-ALLOWED' }
            if ($stmt -match '(?i)(思考过程|思维过程|internal (thinking|thought))') { Exit-Mem $EXIT_INVALID 'THINKING-PROCESS-NOT-ALLOWED' }
            $conf = ([string]$inp.confidence).Trim().ToLowerInvariant()
            if ($profile.confidence_levels -notcontains $conf) { Exit-Mem $EXIT_INVALID 'UNKNOWN-CONFIDENCE' }
            if (-not $inp.target_file) { Exit-Mem $EXIT_INVALID 'NO-TARGET-FILE' }
            try { $targetRel = Normalize-TargetFile -TargetInput ([string]$inp.target_file) -ProjectRoot $ProjectRoot } catch { Exit-Mem $EXIT_INVALID ('TARGET-FILE-INVALID:' + $_.Exception.Message) }
            $leaf = Get-TargetLeaf $targetRel
            $allowedTargets = @($profile.target_mapping.$type)
            $isResult = $leaf -eq 'RESULT.md' -and $targetRel -match '^\.gui-executor/tasks/'
            if ($allowedTargets -notcontains $leaf -and -not $isResult) { Exit-Mem $EXIT_INVALID ('TARGET-FILE-NOT-ALLOWED:' + $type + '->' + $leaf) }
            $sourceTaskId = if ([string]$inp.source_task_id) { [string]$inp.source_task_id } else { $TaskId }
            if (-not (Test-TaskId $sourceTaskId)) { Exit-Mem $EXIT_INVALID 'INVALID-SOURCE-TASK-ID' }
            $evidences = New-Object System.Collections.ArrayList
            if ($inp.evidence_json) {
                try {
                    $parsedEv = ([string]$inp.evidence_json) | ConvertFrom-Json
                    foreach ($e in @($parsedEv)) { $null = $evidences.Add($e) }
                } catch { Exit-Mem $EXIT_INVALID 'EVIDENCE-JSON-PARSE-FAILED' }
            }
            if ($inp.evidence_file) {
                $ef = [string]$inp.evidence_file
                $efAbs = $null
                try { $efAbs = Join-Path $ProjectRoot (Resolve-ProjectRelativePath -ProjectRoot $ProjectRoot -InputPath $ef -MustExist $true) } catch {
                    try { $efAbs = Join-Path $ExecutorRoot (Resolve-ProjectRelativePath -ProjectRoot $ExecutorRoot -InputPath $ef -MustExist $true) } catch { Exit-Mem $EXIT_INVALID 'EVIDENCE-FILE-NOT-FOUND' }
                }
                $rawEv = Get-Content -LiteralPath $efAbs -Raw -Encoding UTF8
                try {
                    $parsedEv2 = $rawEv | ConvertFrom-Json
                    foreach ($e in @($parsedEv2)) { $null = $evidences.Add($e) }
                } catch { Exit-Mem $EXIT_INVALID 'EVIDENCE-FILE-PARSE-FAILED' }
            }
            if ($inp.evidence) {
                foreach ($e in @($inp.evidence)) { $null = $evidences.Add($e) }
            }
            $ownerApprovalId = [string]$inp.owner_approval_id
            if ($ownerApprovalId) {
                if (-not (Test-ApprovalId $ownerApprovalId)) { Exit-Mem $EXIT_INVALID 'INVALID-OWNER-APPROVAL-ID' }
                $exists = $false
                foreach ($e in @($evidences)) { if ([string]$e.source_type -eq 'owner-approval' -and [string]$e.reference -eq $ownerApprovalId) { $exists = $true; break } }
                if (-not $exists) {
                    $null = $evidences.Add([pscustomobject]@{ source_type = 'owner-approval'; relative_path = ''; content_hash = ''; reference = $ownerApprovalId; observed_at = (Get-Date).ToString('o') })
                }
            }
            if (@($evidences).Count -eq 0) {
                $rejected++
                $st.rejected_count = $rejected
                Save-Status $TaskId $st
                Write-Event -TaskId $TaskId -ActionName 'AddCandidate' -Detail 'REJECTED-NO-EVIDENCE'
                Exit-Mem $EXIT_INVALID 'NO-EVIDENCE-REJECTED'
            }
            $validEvidence = New-Object System.Collections.ArrayList
            foreach ($e in @($evidences)) {
                $r = Test-Evidence -E $e -ProjectRoot $ProjectRoot -ExecutorRoot $ExecutorRoot -ReadRecords $readRecords -EvidenceTypes $profile.evidence_types
                if (-not $r.ok) {
                    $rejected++
                    $st.rejected_count = $rejected
                    Save-Status $TaskId $st
                    Write-Event -TaskId $TaskId -ActionName 'AddCandidate' -Detail ('REJECTED-INVALID-EVIDENCE:' + $r.reason)
                    Exit-Mem $EXIT_INVALID ('INVALID-EVIDENCE:' + $r.reason)
                }
                $null = $validEvidence.Add($e)
            }
            if ($type -eq 'FACT' -and $conf -notin @('verified', 'high')) {
                Exit-Mem $EXIT_INVALID 'FACT-CONFIDENCE-MUST-BE-VERIFIED-OR-HIGH'
            }
            if ($type -eq 'INFERENCE' -and $conf -eq 'low') { Exit-Mem $EXIT_INVALID 'INFERENCE-LOW-CONFIDENCE-REJECTED' }
            $decisionApproved = $false
            if ($type -eq 'DECISION') {
                if ($ownerApprovalId) { $decisionApproved = $true }
                else {
                    foreach ($e in @($validEvidence)) {
                        if ([string]$e.source_type -eq 'owner-approval' -and (Test-ApprovalId ([string]$e.reference))) { $decisionApproved = $true; break }
                        if ([string]$e.source_type -in @('record-read', 'project-memory') -and [string]$e.relative_path -match '(?i)DECISIONS\.md$') { $decisionApproved = $true; break }
                    }
                }
            }
            $memoryId = [string]$inp.memory_id
            if (-not $memoryId) { $memoryId = ('M-' + $TaskId + '-' + (1000 + @($existingCandidates).Count + $added)) }
            if (-not (Test-TaskId $memoryId)) { Exit-Mem $EXIT_INVALID 'INVALID-MEMORY-ID' }
            $fp = New-Fingerprint -Type $type -Statement $stmt -TargetFile $targetRel -SourceTaskId $sourceTaskId
            $now = (Get-Date).ToString('o')
            $srcFiles = @($validEvidence | Where-Object { $_.relative_path } | ForEach-Object { ([string]$_.relative_path).Replace('\', '/') } | Select-Object -Unique)
            $srcHashes = @($validEvidence | Where-Object { $_.content_hash } | ForEach-Object { ([string]$_.content_hash).ToLowerInvariant() } | Select-Object -Unique)
            $approvalRequired = ($type -eq 'DECISION' -and -not $decisionApproved) -or ($profile.requires_owner_approval)
            $cand = [ordered]@{
                memory_id = $memoryId
                type = $type
                statement = $stmt
                status = 'pending'
                confidence = $conf
                evidence = @($validEvidence)
                source_task_id = $sourceTaskId
                source_files = $srcFiles
                source_hashes = $srcHashes
                target_file = $targetRel
                dedup_fingerprint = $fp
                owner_approval_required = [bool]$approvalRequired
                owner_approval_id = if ($ownerApprovalId) { $ownerApprovalId } else { $null }
                conflict_with = @()
                reject_reason = $null
                created_at = $now
                updated_at = $now
            }
            $dup = $null
            foreach ($c in @($existingCandidates)) { if ([string]$c.dedup_fingerprint -eq $fp) { $dup = $c; break } }
            if ($null -ne $dup) {
                $mergedEv = @($dup.evidence)
                foreach ($e in @($validEvidence)) {
                    $already = $false
                    foreach ($ex in $mergedEv) {
                        if ([string]$ex.source_type -eq [string]$e.source_type -and [string]$ex.reference -eq [string]$e.reference -and [string]$ex.relative_path -eq [string]$e.relative_path) { $already = $true; break }
                    }
                    if (-not $already) { $mergedEv += $e }
                }
                $dup.evidence = @($mergedEv)
                $dup.source_files = @($mergedEv | Where-Object { $_.relative_path } | ForEach-Object { ([string]$_.relative_path).Replace('\', '/') } | Select-Object -Unique)
                $dup.source_hashes = @($mergedEv | Where-Object { $_.content_hash } | ForEach-Object { ([string]$_.content_hash).ToLowerInvariant() } | Select-Object -Unique)
                $dup.updated_at = (Get-Date).ToString('o')
                Write-Candidates $TaskId $existingCandidates
                $merged++
                Write-Event -TaskId $TaskId -ActionName 'AddCandidate' -Detail ('MERGED:' + $fp)
                continue
            }
            if ($ConflictWith) {
                $matched = $false
                foreach ($c in @($existingCandidates)) {
                    if ([string]$c.memory_id -eq $ConflictWith) {
                        $matched = $true
                        $cw = @($c.conflict_with) + @($memoryId)
                        $c.conflict_with = @($cw | Select-Object -Unique)
                        $c.status = 'conflict'
                        $c.updated_at = (Get-Date).ToString('o')
                    }
                }
                if (-not $matched) { Exit-Mem $EXIT_INVALID 'CONFLICT-WITH-NOT-FOUND' }
                $cand.conflict_with = @($ConflictWith)
                $cand.status = 'conflict'
                $conflictMarked++
            } else {
                foreach ($c in @($existingCandidates)) {
                    if ([string]$c.type -eq $type -and [string]$c.target_file -eq $targetRel -and [string]$c.source_task_id -eq $sourceTaskId -and [string]$c.status -ne 'conflict') {
                        if ((Test-Similar -A ([string]$c.statement) -B $stmt) -and (Test-ConflictPolarity -A ([string]$c.statement) -B $stmt)) {
                            $cw = @($c.conflict_with) + @($memoryId)
                            $c.conflict_with = @($cw | Select-Object -Unique)
                            $c.status = 'conflict'
                            $c.updated_at = (Get-Date).ToString('o')
                            $cand.conflict_with = @([string]$c.memory_id)
                            $cand.status = 'conflict'
                            $conflictMarked++
                            break
                        }
                    }
                }
            }
            $null = $existingCandidates.Add([pscustomobject]$cand)
            Write-Candidates $TaskId $existingCandidates
            $added++
            Write-Event -TaskId $TaskId -ActionName 'AddCandidate' -Detail ('ACCEPTED:' + $type + '|' + $memoryId)
        }
        $st.candidate_count = @($existingCandidates).Count
        $st.accepted_count = [Math]::Max(0, @($existingCandidates | Where-Object { $_.status -notmatch '^rejected' }).Count)
        $st.rejected_count = $st.rejected_count + $rejected
        $st.conflict_count = @($existingCandidates | Where-Object { $_.status -eq 'conflict' }).Count
        Save-Status $TaskId $st
        Write-Output ('OK|AddCandidate|' + $TaskId + '|added=' + $added + '|merged=' + $merged + '|conflict=' + $conflictMarked)
        exit $EXIT_OK
    }

    'BuildDraft' {
        $st = Get-Status $TaskId
        Assert-NotClosed $st
        $profile = Get-Profile -Risk ([string]$st.risk_level) -ProfileOverride ([string]$st.memory_profile)
        $ProjectRoot = [System.IO.Path]::GetFullPath([string]$st.project_path)
        $readRecords = Get-ReadRecords -ContextTaskId ([string]$st.context_task_id)
        $cands = Get-Candidates $TaskId
        $items = New-Object System.Collections.ArrayList
        $seenFp = @{}
        foreach ($c in @($cands)) {
            $item = [ordered]@{
                memory_id = [string]$c.memory_id
                type = [string]$c.type
                statement = [string]$c.statement
                confidence = [string]$c.confidence
                evidence = @($c.evidence)
                source_task_id = [string]$c.source_task_id
                target_file = [string]$c.target_file
                dedup_fingerprint = [string]$c.dedup_fingerprint
                owner_approval_required = [bool]$c.owner_approval_required
                owner_approval_id = if ($c.owner_approval_id) { [string]$c.owner_approval_id } else { $null }
                conflict_with = @($c.conflict_with)
                draft_status = 'draft-ready'
                reject_reason = $null
                created_at = [string]$c.created_at
                updated_at = [string]$c.updated_at
            }
            $evidenceOk = $true
            foreach ($e in @($c.evidence)) {
                $r = Test-Evidence -E $e -ProjectRoot $ProjectRoot -ExecutorRoot $ExecutorRoot -ReadRecords $readRecords -EvidenceTypes $profile.evidence_types
                if (-not $r.ok) { $evidenceOk = $false; $item.reject_reason = 'invalid-evidence:' + $r.reason; break }
            }
            if (-not $evidenceOk) { $item.draft_status = 'rejected-no-evidence' }
            elseif ([string]$c.confidence -eq 'low') { $item.draft_status = 'rejected-low-confidence'; $item.reject_reason = 'low-confidence-not-promoted' }
            elseif (@($c.conflict_with).Count -gt 0) { $item.draft_status = 'conflict' }
            elseif ([bool]$c.owner_approval_required) { $item.draft_status = 'needs-owner-approval' }
            if ($seenFp.ContainsKey([string]$c.dedup_fingerprint)) { $item.draft_status = 'duplicate'; $item.reject_reason = 'duplicate-fingerprint' }
            else { $seenFp[[string]$c.dedup_fingerprint] = $true }
            $null = $items.Add([pscustomobject]$item)
        }
        $draft = [ordered]@{
            task_id = $TaskId
            project_path = [string]$st.project_path
            risk_level = [string]$st.risk_level
            memory_profile = [string]$st.memory_profile
            budget_task_id = [string]$st.budget_task_id
            context_task_id = [string]$st.context_task_id
            draft_items = @($items)
            candidate_count = @($items).Count
            accepted_count = @($items | Where-Object { $_.draft_status -notmatch '^rejected|^duplicate|^conflict|^needs-owner' }).Count
            rejected_count = @($items | Where-Object { $_.draft_status -match '^rejected' }).Count
            conflict_count = @($items | Where-Object { $_.draft_status -eq 'conflict' }).Count
            approval_required_count = @($items | Where-Object { $_.draft_status -eq 'needs-owner-approval' }).Count
            created_at = (Get-Date).ToString('o')
            updated_at = (Get-Date).ToString('o')
        }
        Write-JsonAtomic -Path (Join-Path $StatusDir 'memory-draft.json') -Obj ([pscustomobject]$draft)
        $st.candidate_count = $draft.candidate_count
        $st.accepted_count = $draft.accepted_count
        $st.rejected_count = $draft.rejected_count
        $st.conflict_count = $draft.conflict_count
        $st.approval_required_count = $draft.approval_required_count
        $st.status = 'MEMORY_DRAFTED'
        Save-Status $TaskId $st
        Write-Event -TaskId $TaskId -ActionName 'BuildDraft' -Detail ('DRAFT:' + $draft.candidate_count + '|' + $draft.accepted_count)
        Write-Output ('OK|BuildDraft|' + $TaskId + '|candidates=' + $draft.candidate_count + '|accepted=' + $draft.accepted_count + '|rejected=' + $draft.rejected_count + '|conflict=' + $draft.conflict_count + '|approval=' + $draft.approval_required_count)
        exit $EXIT_OK
    }

    'ValidateDraft' {
        $st = Get-Status $TaskId
        Assert-NotClosed $st
        $draftPath = Join-Path $StatusDir 'memory-draft.json'
        if (-not (Test-Path -LiteralPath $draftPath)) { Exit-Mem $EXIT_NOT_INIT 'DRAFT-MISSING' }
        $draft = Read-JsonFile -Path $draftPath -Required $true
        $profile = Get-Profile -Risk ([string]$st.risk_level) -ProfileOverride ([string]$st.memory_profile)
        $ProjectRoot = [System.IO.Path]::GetFullPath([string]$st.project_path)
        $readRecords = Get-ReadRecords -ContextTaskId ([string]$st.context_task_id)
        $budgetState = Get-BudgetState -BudgetTaskId ([string]$st.budget_task_id)
        Assert-NotTerminalBudget $budgetState
        $conflicts = @($draft.draft_items | Where-Object { $_.draft_status -eq 'conflict' })
        $needsApproval = @($draft.draft_items | Where-Object { $_.draft_status -eq 'needs-owner-approval' })
        $invalid = New-Object System.Collections.ArrayList
        $seenFp = @{}
        foreach ($item in @($draft.draft_items)) {
            $fp = [string]$item.dedup_fingerprint
            if ($seenFp.ContainsKey($fp)) { $null = $invalid.Add('DUPLICATE:' + [string]$item.memory_id) }
            else { $seenFp[$fp] = $true }
            if ($item.draft_status -eq 'draft-ready') {
                if ([string]$item.type -eq 'FACT' -and [string]$item.confidence -notin @('verified', 'high')) { $null = $invalid.Add('FACT-CONFIDENCE:' + [string]$item.memory_id) }
                if (@($item.evidence).Count -eq 0) { $null = $invalid.Add('NO-EVIDENCE:' + [string]$item.memory_id) }
                foreach ($e in @($item.evidence)) {
                    $r = Test-Evidence -E $e -ProjectRoot $ProjectRoot -ExecutorRoot $ExecutorRoot -ReadRecords $readRecords -EvidenceTypes $profile.evidence_types
                    if (-not $r.ok) { $null = $invalid.Add('EVIDENCE:' + [string]$item.memory_id + ':' + $r.reason); break }
                }
            }
        }
        $st.budget_status = [string]$budgetState.status
        if (@($conflicts).Count -gt 0) {
            $st.status = 'CONFLICT_REQUIRES_OWNER'
            Save-Status $TaskId $st
            Write-Event -TaskId $TaskId -ActionName 'ValidateDraft' -Detail 'CONFLICT_REQUIRES_OWNER'
            Write-Output ('VALIDATE|CONFLICT_REQUIRES_OWNER|' + $TaskId + '|' + @($conflicts).Count)
            exit $EXIT_CONFLICT
        }
        if (@($needsApproval).Count -gt 0) {
            $st.status = 'NEEDS_OWNER_APPROVAL'
            Save-Status $TaskId $st
            Write-Event -TaskId $TaskId -ActionName 'ValidateDraft' -Detail 'NEEDS_OWNER_APPROVAL'
            Write-Output ('VALIDATE|NEEDS_OWNER_APPROVAL|' + $TaskId + '|' + @($needsApproval).Count)
            exit $EXIT_APPROVAL
        }
        if (@($invalid).Count -gt 0) {
            $st.status = 'INVALID'
            Save-Status $TaskId $st
            Write-Event -TaskId $TaskId -ActionName 'ValidateDraft' -Detail ('INVALID:' + (@($invalid) -join ';'))
            Write-Output ('VALIDATE|INVALID|' + $TaskId + '|' + (@($invalid) -join ';'))
            exit $EXIT_INVALID_DRAFT
        }
        $st.status = 'MEMORY_VALIDATED'
        Save-Status $TaskId $st
        Write-Event -TaskId $TaskId -ActionName 'ValidateDraft' -Detail 'VALID'
        Write-Output ('VALIDATE|VALID|' + $TaskId)
        exit $EXIT_OK
    }

    'BuildPromotionPlan' {
        $st = Get-Status $TaskId
        Assert-NotClosed $st
        $draftPath = Join-Path $StatusDir 'memory-draft.json'
        if (-not (Test-Path -LiteralPath $draftPath)) { Exit-Mem $EXIT_NOT_INIT 'DRAFT-MISSING' }
        $draft = Read-JsonFile -Path $draftPath -Required $true
        $profile = Get-Profile -Risk ([string]$st.risk_level) -ProfileOverride ([string]$st.memory_profile)
        $ProjectRoot = [System.IO.Path]::GetFullPath([string]$st.project_path)
        $planned = New-Object System.Collections.ArrayList
        $skipped = New-Object System.Collections.ArrayList
        $conflicts = @($draft.draft_items | Where-Object { $_.draft_status -eq 'conflict' })
        $approvalItems = @($draft.draft_items | Where-Object { $_.draft_status -eq 'needs-owner-approval' })
        foreach ($item in @($draft.draft_items)) {
            if ($item.draft_status -eq 'conflict') { continue }
            if ($item.draft_status -eq 'needs-owner-approval') { continue }
            if ($item.draft_status -match '^rejected|^duplicate') { $null = $skipped.Add([pscustomobject]@{ memory_id = [string]$item.memory_id; reason = [string]$item.reject_reason }); continue }
            if ([string]$item.type -eq 'INFERENCE') { $null = $skipped.Add([pscustomobject]@{ memory_id = [string]$item.memory_id; reason = 'inference-not-auto-promoted' }); continue }
            $absTarget = Join-Path $ProjectRoot ([string]$item.target_file)
            $existsInFile = Test-StatementExistsInFile -AbsPath $absTarget -Statement ([string]$item.statement)
            if ($existsInFile) { $null = $skipped.Add([pscustomobject]@{ memory_id = [string]$item.memory_id; reason = 'already-exists-in-target' }); continue }
            $approvalId = if ($item.owner_approval_id) { [string]$item.owner_approval_id } else { $null }
            if (-not $approvalId) {
                foreach ($e in @($item.evidence)) {
                    if ([string]$e.source_type -eq 'owner-approval' -and (Test-ApprovalId ([string]$e.reference))) { $approvalId = [string]$e.reference; break }
                }
            }
            $null = $planned.Add([pscustomobject]@{
                memory_id = [string]$item.memory_id
                type = [string]$item.type
                statement = [string]$item.statement
                confidence = [string]$item.confidence
                source_task_id = [string]$item.source_task_id
                target_file = [string]$item.target_file
                evidence = @($item.evidence)
                evidence_refs = (Get-EvidenceRefs -Evidence @($item.evidence))
                owner_approval_id = $approvalId
                estimated_lines = 1
            })
        }
        $totalLines = @($planned | Measure-Object -Property estimated_lines -Sum).Sum
        if (@($planned).Count -gt [int]$profile.max_promoted_items -or $totalLines -gt [int]$profile.max_total_added_lines) {
            $st.status = 'LIMIT_EXCEEDED'
            $st.last_warning = 'LIMIT_EXCEEDED:max_promoted_items_or_lines'
            Save-Status $TaskId $st
            Write-Event -TaskId $TaskId -ActionName 'BuildPromotionPlan' -Detail 'LIMIT_EXCEEDED'
            Exit-Mem $EXIT_LIMIT 'LIMIT_EXCEEDED'
        }
        $files = New-Object System.Collections.ArrayList
        $fileSet = @{}
        foreach ($u in @($planned)) {
            $rel = [string]$u.target_file
            if ($fileSet.ContainsKey($rel)) { continue }
            $fileSet[$rel] = $true
            $abs = Join-Path $ProjectRoot $rel
            $hash = $null
            if (Test-Path -LiteralPath $abs) { $hash = Get-FileHashSha256 $abs }
            $null = $files.Add([pscustomobject]@{ relative_path = $rel; absolute_path = $abs; plan_content_hash = $hash })
        }
        $plan = [ordered]@{
            task_id = $TaskId
            profile = [string]$st.memory_profile
            planned_updates = @($planned)
            skipped_items = @($skipped)
            conflicts = @($conflicts | ForEach-Object { [pscustomobject]@{ memory_id = [string]$_.memory_id; type = [string]$_.type; target_file = [string]$_.target_file } })
            approval_required = @($approvalItems | ForEach-Object { [pscustomobject]@{ memory_id = [string]$_.memory_id; type = [string]$_.type; target_file = [string]$_.target_file } })
            files_to_modify = @($files)
            backup_required = $true
            estimated_added_lines = $totalLines
            plan_hash = ''
            created_at = (Get-Date).ToString('o')
        }
        $hashClone = ($plan | ConvertTo-Json -Depth 20 | ConvertFrom-Json)
        $hashClone.plan_hash = ''
        $hashClone.created_at = ''
        $canonical = $hashClone | ConvertTo-Json -Depth 20 -Compress
        $plan.plan_hash = Get-Sha256Hex $canonical
        Write-JsonAtomic -Path (Join-Path $StatusDir 'promotion-plan.json') -Obj ([pscustomobject]$plan)
        $st.planned_file_count = @($files).Count
        $st.plan_hash = $plan.plan_hash
        $st.status = 'PLAN_READY'
        Save-Status $TaskId $st
        Write-Event -TaskId $TaskId -ActionName 'BuildPromotionPlan' -Detail ('PLAN:' + @($planned).Count + '|' + @($files).Count + '|' + $plan.plan_hash)
        Write-Output ('OK|BuildPromotionPlan|' + $TaskId + '|planned=' + @($planned).Count + '|files=' + @($files).Count + '|lines=' + $totalLines + '|hash=' + $plan.plan_hash)
        exit $EXIT_OK
    }

    'Promote' {
        $st = Get-Status $TaskId
        Assert-NotClosed $st
        $planPath = Join-Path $StatusDir 'promotion-plan.json'
        if (-not (Test-Path -LiteralPath $planPath)) { Exit-Mem $EXIT_NO_PLAN 'NO-PROMOTION-PLAN' }
        $plan = Read-JsonFile -Path $planPath -Required $true
        $planClone = ($plan | ConvertTo-Json -Depth 20 | ConvertFrom-Json)
        $planClone.plan_hash = ''
        $planClone.created_at = ''
        $canonical = $planClone | ConvertTo-Json -Depth 20 -Compress
        $recomputed = Get-Sha256Hex $canonical
        if ($recomputed -ne [string]$plan.plan_hash) { Exit-Mem $EXIT_PLAN_HASH 'PLAN-HASH-MISMATCH' }
        $budgetState = Get-BudgetState -BudgetTaskId ([string]$st.budget_task_id)
        Assert-NotTerminalBudget $budgetState
        $bg = Invoke-BudgetGuard @('-Action', 'Check', '-TaskId', ([string]$st.budget_task_id))
        if ($bg.Code -eq 20) { Exit-Mem $EXIT_HARD ('BUDGET-GUARD-BLOCKED:' + $bg.Out) }
        if ($bg.Code -ne 0 -and $bg.Code -ne 10) { Exit-Mem $EXIT_INVALID ('BUDGET-GUARD-ERROR:' + $bg.Code) }
        $ProjectRoot = [System.IO.Path]::GetFullPath([string]$st.project_path)
        foreach ($f in @($plan.files_to_modify)) {
            $abs = [string]$f.absolute_path
            $cur = if (Test-Path -LiteralPath $abs) { Get-FileHashSha256 $abs } else { $null }
            if ($cur -ne [string]$f.plan_content_hash) {
                $st.status = 'STALE_TARGET_REBUILD_PLAN'
                Save-Status $TaskId $st
                Write-Event -TaskId $TaskId -ActionName 'Promote' -Detail ('STALE:' + [string]$f.relative_path)
                Exit-Mem $EXIT_STALE 'STALE_TARGET_REBUILD_PLAN'
            }
        }
        $backupDir = Join-Path $StatusDir ('backups\' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
        New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
        $perFile = New-Object System.Collections.ArrayList
        $promotedItems = New-Object System.Collections.ArrayList
        $skippedPromote = New-Object System.Collections.ArrayList
        foreach ($f in @($plan.files_to_modify)) {
            $abs = [string]$f.absolute_path
            $rel = [string]$f.relative_path
            $before = $null
            if (Test-Path -LiteralPath $abs) {
                $before = Get-FileHashSha256 $abs
                Copy-Item -LiteralPath $abs -Destination (Join-Path $backupDir ((Split-Path -Leaf $abs) + '.bak')) -Force
            }
            $raw = if (Test-Path -LiteralPath $abs) { Get-Content -LiteralPath $abs -Raw -Encoding UTF8 } else { '' }
            $newLines = New-Object System.Collections.Generic.List[string]
            foreach ($u in @($plan.planned_updates)) {
                if ([string]$u.target_file -ne $rel) { continue }
                if ([string]$u.type -eq 'DECISION' -and -not $u.owner_approval_id) { $null = $skippedPromote.Add([pscustomobject]@{ memory_id = [string]$u.memory_id; reason = 'decision-needs-owner-approval' }); continue }
                $line = Format-PromotedLine -Item $u
                if ($raw.Contains([string]$u.statement)) { $null = $skippedPromote.Add([pscustomobject]@{ memory_id = [string]$u.memory_id; reason = 'already-exists-in-target' }); continue }
                $newLines.Add($line)
                $null = $promotedItems.Add([pscustomobject]@{
                    memory_id = [string]$u.memory_id
                    type = [string]$u.type
                    target_file = $rel
                    evidence_refs = [string]$u.evidence_refs
                    owner_approval_id = if ($u.owner_approval_id) { [string]$u.owner_approval_id } else { $null }
                })
            }
            $after = $before
            if ($newLines.Count -gt 0) {
                $newContent = Add-LinesToManagedFile -Raw $raw -Lines @($newLines)
                $tmp = $abs + '.tmp'
                [System.IO.File]::WriteAllText($tmp, $newContent, $Utf8NoBom)
                $v = Get-Content -LiteralPath $tmp -Raw -Encoding UTF8
                if ([string]::IsNullOrWhiteSpace($v)) { Remove-Item -LiteralPath $tmp -Force; Exit-Mem $EXIT_CORRUPT 'PROMOTION-WRITE-VERIFY-FAILED' }
                [System.IO.File]::WriteAllText($abs, $newContent, $Utf8NoBom)
                Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
                $after = Get-FileHashSha256 $abs
            }
            $null = $perFile.Add([pscustomobject]@{
                relative_path = $rel
                before_hash = $before
                after_hash = $after
                backup_path = (Join-Path $backupDir ((Split-Path -Leaf $abs) + '.bak'))
                operation = if ($newLines.Count -gt 0) { 'managed-block-update' } else { 'no-change' }
            })
        }
        $result = [ordered]@{
            task_id = $TaskId
            plan_hash = [string]$plan.plan_hash
            promoted_items = @($promotedItems)
            skipped_items = @($skippedPromote)
            files = @($perFile)
            backup_dir = $backupDir
            created_at = (Get-Date).ToString('o')
        }
        Write-JsonAtomic -Path (Join-Path $StatusDir 'promotion-result.json') -Obj ([pscustomobject]$result)
        $st.promoted_count = @($promotedItems).Count
        $st.status = 'MEMORY_PROMOTED'
        Save-Status $TaskId $st
        Write-Event -TaskId $TaskId -ActionName 'Promote' -Detail ('PROMOTED:' + @($promotedItems).Count + '|files=' + @($perFile).Count)
        $bg2 = Invoke-BudgetGuard @('-Action', 'RecordCycle', '-TaskId', ([string]$st.budget_task_id))
        $bg3 = Invoke-BudgetGuard @('-Action', 'Check', '-TaskId', ([string]$st.budget_task_id))
        $st.budget_status = if ($bg3.Code -eq 0) { 'ACTIVE' } elseif ($bg3.Code -eq 10) { 'SOFT_LIMIT_REACHED' } elseif ($bg3.Code -eq 20) { 'STOP_REQUIRED' } else { 'ERROR' }
        Save-Status $TaskId $st
        Write-Output ('OK|Promote|' + $TaskId + '|promoted=' + @($promotedItems).Count + '|files=' + @($perFile).Count)
        exit $EXIT_OK
    }

    'Resume' {
        $st = Get-Status $TaskId
        if ($null -eq $st) { Exit-Mem $EXIT_NOT_INIT 'NOT-INITIALIZED' }
        $budgetState = Get-BudgetState -BudgetTaskId ([string]$st.budget_task_id)
        $st.budget_status = if ($budgetState) { [string]$budgetState.status } else { 'missing' }
        Save-Status $TaskId $st
        Write-Output ('OK|Resume|' + $TaskId + '|status=' + $st.status + '|candidates=' + $st.candidate_count + '|plan=' + $(if ($st.plan_hash) { 'present' } else { 'none' }))
        exit $EXIT_OK
    }

    'Status' {
        $st = Get-Status $TaskId
        if ($null -eq $st) { Exit-Mem $EXIT_NOT_INIT 'NOT-INITIALIZED' }
        $budgetState = Get-BudgetState -BudgetTaskId ([string]$st.budget_task_id)
        $budgetStatus = if ($budgetState) { [string]$budgetState.status } else { 'missing' }
        Write-Output ('TaskId=' + $st.task_id)
        Write-Output ('Status=' + $st.status)
        Write-Output ('CandidateCount=' + $st.candidate_count)
        Write-Output ('AcceptedCount=' + $st.accepted_count)
        Write-Output ('RejectedCount=' + $st.rejected_count)
        Write-Output ('ConflictCount=' + $st.conflict_count)
        Write-Output ('ApprovalRequiredCount=' + $st.approval_required_count)
        Write-Output ('PlannedFileCount=' + $st.planned_file_count)
        Write-Output ('PromotedCount=' + $st.promoted_count)
        Write-Output ('BudgetStatus=' + $budgetStatus)
        Write-Output ('LastWarning=' + $(if ($st.last_warning) { $st.last_warning } else { 'none' }))
        exit $EXIT_OK
    }

    'Close' {
        $st = Get-Status $TaskId
        Assert-NotClosed $st
        if (-not $Outcome) { Exit-Mem $EXIT_INVALID 'NO-OUTCOME' }
        $Outcome = $Outcome.ToUpperInvariant()
        if ($ValidOutcomes -notcontains $Outcome) { Exit-Mem $EXIT_INVALID 'UNKNOWN-OUTCOME' }
        $st.status = 'CLOSED'
        $st.outcome = $Outcome
        $st.closed_at = (Get-Date).ToString('o')
        Save-Status $TaskId $st
        Write-Event -TaskId $TaskId -ActionName 'Close' -Detail ('CLOSED:' + $Outcome)
        Write-Output ('OK|Close|' + $TaskId + '|' + $Outcome)
        exit $EXIT_OK
    }

    default {
        Exit-Mem $EXIT_INVALID 'UNKNOWN-ACTION'
    }
}
