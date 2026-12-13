#============================================================
#  context-selector.ps1
#  Gui 共享全局 AI 执行总管 · Context Selector V1.0
#
#  兼容 Windows PowerShell 5.1；脚本 UTF-8 BOM；无第三方模块；
#  无网络；不保存完整聊天、完整指令、API Key 或文件正文。
#
#  动作：
#    Initialize | InitializeAndBuildPlan | BuildPlan | Expand | RecordRead | Status | Close
#
#  退出码：
#    0  正常
#    30 配置或状态损坏（JSON/YAML 无法解析等）
#    40 输入无效（TaskId/路径/参数错误、Budget Guard 不存在等）
#    50 超档位上限（LIMIT_EXCEEDED，不静默截断）
#    51 索引无覆盖（NEEDS_CONTEXT_INDEX_UPDATE，禁止全仓扫描补救）
#    52 阻断（Budget Guard STOP_REQUIRED/重复阻塞，或任务已 BLOCKED）
#    53 已有 ACTIVE Context 任务（不覆盖）
#    54 未 Initialize（缺少 context-request.json / context-status.json）
#    55 已关闭（禁止继续 Expand / RecordRead）
#
#  V1 如实限制：
#    - 只生成计划，不自动读取选中文件正文；
#    - content_hash 在 RecordRead 时填充；
#    - 不实现向量搜索 / Embedding / 知识图谱 / 大模型二次分类 /
#      全仓语义索引 / 自动联网 / 自动模型切换。
#============================================================
param(
    [string]$Action = '',
    [string]$TaskId = '',
    [string]$ProjectPath = '',
    [string]$RiskLevel = '',
    [string]$ContextProfile = '',
    [string]$TaskSummary = '',
    [string[]]$TaskTags = @(),
    [string[]]$TargetModules = @(),
    [string[]]$ExplicitPaths = @(),
    [string[]]$ForbiddenPaths = @(),
    [string]$Provider = '',
    [string]$Model = '',
    [string]$BudgetTaskId = '',
    [string]$ExecutorRoot = '',
    [string]$ExpansionReason = '',
    [string[]]$RequestedPaths = @(),
    [string]$FilePath = '',
    [string]$ContentSha256 = '',
    [string]$ReadMode = '',
    [string]$Source = '',
    [long]$BytesRead = -1,
    [string]$Outcome = '',
    [string]$Summary = ''
)

$ErrorActionPreference = 'Stop'

$EXIT_OK = 0
$EXIT_CORRUPT = 30
$EXIT_INVALID = 40
$EXIT_LIMIT = 50
$EXIT_NEEDS_INDEX = 51
$EXIT_BLOCKED = 52
$EXIT_ACTIVE = 53
$EXIT_NOT_INIT = 54
$EXIT_CLOSED = 55

$Utf8Bom = New-Object System.Text.UTF8Encoding($true)
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$TerminalStatuses = @('CLOSED', 'BLOCKED', 'FAILED', 'ROLLED_BACK')
$ValidReadModes = @('full', 'targeted', 'metadata-only')
$ValidRiskLevels = @('L1', 'L2', 'L3', 'L3_STAGE', 'INFRA', 'L4')
$ValidOutcomes = @('COMPLETED', 'BLOCKED', 'FAILED', 'ROLLED_BACK')
$PowerShellExe = (Get-Command powershell.exe -ErrorAction SilentlyContinue).Source
if (-not $PowerShellExe) { $PowerShellExe = 'powershell.exe' }

# -File 模式调用时，多值参数以逗号分隔的单个参数传入；此处统一拆分并去除空项。
$TaskTags = @($TaskTags | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
$TargetModules = @($TargetModules | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
$ExplicitPaths = @($ExplicitPaths | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
$ForbiddenPaths = @($ForbiddenPaths | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
$RequestedPaths = @($RequestedPaths | ForEach-Object { $_ -split ',' } | Where-Object { $_ })

$ScriptsDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Definition }
$SkillDir = Split-Path -Parent $ScriptsDir
if (-not $ExecutorRoot) {
    $ExecutorRoot = [System.IO.Path]::GetFullPath((Split-Path -Parent (Split-Path -Parent $SkillDir)))
}
$ExecutorRoot = [System.IO.Path]::GetFullPath($ExecutorRoot)
$RuntimeContextRoot = Join-Path $ExecutorRoot 'runtime\context'
$RuntimeBudgetRoot = Join-Path $ExecutorRoot 'runtime\budget'
$ProfilesPath = Join-Path $SkillDir 'context-profiles.json'
$BudgetGuardScript = Join-Path $ExecutorRoot 'skills\budget-guard\scripts\budget-guard.ps1'
$ExecutorManifestPath = Join-Path $ExecutorRoot 'EXECUTOR_MANIFEST.yaml'
$VersionPath = Join-Path $ExecutorRoot 'VERSION'

function Exit-Selector {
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

function Get-ContextDir {
    param([string]$Id)
    $dir = [System.IO.Path]::GetFullPath((Join-Path $RuntimeContextRoot $Id))
    $rootFull = [System.IO.Path]::GetFullPath($RuntimeContextRoot)
    if (-not $dir.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        Exit-Selector $EXIT_INVALID 'PATH-ESCAPE'
    }
    return $dir
}

function Read-JsonFile {
    param([string]$Path, [bool]$Required = $false)
    if (-not (Test-Path -LiteralPath $Path)) {
        if ($Required) { Exit-Selector $EXIT_CORRUPT ('MISSING:' + (Split-Path -Leaf $Path)) }
        return $null
    }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { throw 'EMPTY' }
        $obj = $raw | ConvertFrom-Json
        if ($null -eq $obj) { throw 'NULL' }
        return $obj
    } catch {
        Exit-Selector $EXIT_CORRUPT ('CORRUPT-JSON:' + (Split-Path -Leaf $Path))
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
    param([string]$ContextDir, [string]$ActionName, [string]$Detail = '')
    $log = Join-Path $ContextDir 'context-events.jsonl'
    $ev = [ordered]@{ ts = (Get-Date).ToString('o'); action = $ActionName; detail = $Detail }
    try {
        [System.IO.File]::AppendAllText($log, (($ev | ConvertTo-Json -Compress -Depth 10) + "`r`n"), $Utf8NoBom)
    } catch { }
}

function ConvertFrom-MiniYaml {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $entries = New-Object System.Collections.Generic.List[object]
    foreach ($l in ($Text -split "`r?`n")) {
        if ([string]::IsNullOrWhiteSpace($l)) { continue }
        $trimmed = $l.TrimStart(' ')
        if ($trimmed.StartsWith('#')) { continue }
        if ($trimmed -match "`t") { throw 'TAB-INDENT-NOT-ALLOWED' }
        $indent = $l.Length - $l.TrimStart(' ').Length
        $entries.Add([pscustomobject]@{ indent = $indent; text = $trimmed })
    }
    function Convert-YamlScalar {
        param([string]$S)
        $S = $S.Trim()
        if ($S -eq '') { return $null }
        if ($S.StartsWith('[') -and $S.EndsWith(']')) {
            $inner = $S.Substring(1, $S.Length - 2)
            if ([string]::IsNullOrWhiteSpace($inner)) { return @() }
            $arr = @()
            foreach ($part in ($inner -split ',')) {
                $arr += Convert-YamlScalar ($part.Trim())
            }
            return $arr
        }
        if ($S.Length -ge 2 -and (($S.StartsWith('"') -and $S.EndsWith('"')) -or ($S.StartsWith("'") -and $S.EndsWith("'")))) {
            return $S.Substring(1, $S.Length - 2)
        }
        if ($S -match '^-?\d+$') { return [int]$S }
        if ($S -ieq 'true') { return $true }
        if ($S -ieq 'false') { return $false }
        if ($S -ieq 'null') { return $null }
        return $S
    }
    function Read-YamlNode {
        param([int]$Pos, [int]$Indent)
        if ($Pos -ge $entries.Count) { return @{ value = $null; next = $Pos } }
        $e = $entries[$Pos]
        if ($e.indent -ne $Indent) { return @{ value = $null; next = $Pos } }
        if ($e.text.StartsWith('- ')) {
            $list = New-Object System.Collections.ArrayList
            $cur = $Pos
            while ($cur -lt $entries.Count -and $entries[$cur].indent -eq $Indent -and $entries[$cur].text.StartsWith('- ')) {
                $itemText = $entries[$cur].text.Substring(2)
                if ($itemText -match '^([A-Za-z0-9_.\-]+):(.*)$') {
                    $item = [ordered]@{}
                    $key = $Matches[1]; $val = $Matches[2].Trim()
                    if ([string]::IsNullOrWhiteSpace($val)) {
                        $r = Read-YamlNode ($cur + 1) ($Indent + 2)
                        $item[$key] = $r.value
                        $cur = $r.next
                    } else {
                        $item[$key] = Convert-YamlScalar $val
                        $cur++
                    }
                    while ($cur -lt $entries.Count -and $entries[$cur].indent -gt $Indent -and -not $entries[$cur].text.StartsWith('- ')) {
                        if ($entries[$cur].text -match '^([A-Za-z0-9_.\-]+):(.*)$') {
                            $k2 = $Matches[1]; $v2 = $Matches[2].Trim()
                            if ([string]::IsNullOrWhiteSpace($v2)) {
                                $r = Read-YamlNode ($cur + 1) ($entries[$cur].indent + 2)
                                $item[$k2] = $r.value
                                $cur = $r.next
                            } else {
                                $item[$k2] = Convert-YamlScalar $v2
                                $cur++
                            }
                        } else { throw ('BAD-YAML-LINE: ' + $entries[$cur].text) }
                    }
                    $null = $list.Add([pscustomobject]$item)
                } else {
                    $null = $list.Add((Convert-YamlScalar $itemText))
                    $cur++
                }
            }
            return @{ value = @($list); next = $cur }
        }
        if ($e.text -match '^([A-Za-z0-9_.\-]+):(.*)$') {
            $map = [ordered]@{}
            $key = $Matches[1]; $val = $Matches[2].Trim()
            if ([string]::IsNullOrWhiteSpace($val)) {
                $r = Read-YamlNode ($Pos + 1) ($Indent + 2)
                $map[$key] = $r.value
                $cur = $r.next
            } else {
                $map[$key] = Convert-YamlScalar $val
                $cur = $Pos + 1
            }
            while ($cur -lt $entries.Count -and $entries[$cur].indent -eq $Indent -and $entries[$cur].text -match '^([A-Za-z0-9_.\-]+):(.*)$') {
                $k2 = $Matches[1]; $v2 = $Matches[2].Trim()
                if ([string]::IsNullOrWhiteSpace($v2)) {
                    $r = Read-YamlNode ($cur + 1) ($Indent + 2)
                    $map[$k2] = $r.value
                    $cur = $r.next
                } else {
                    $map[$k2] = Convert-YamlScalar $v2
                    $cur++
                }
            }
            return @{ value = [pscustomobject]$map; next = $cur }
        }
        throw ('UNSUPPORTED-YAML-LINE: ' + $e.text)
    }
    $r = Read-YamlNode 0 0
    return $r.value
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

function Get-ContextStatus {
    param([string]$ContextDir)
    $p = Join-Path $ContextDir 'context-status.json'
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    return (Read-JsonFile -Path $p -Required $true)
}

function Save-ContextStatus {
    param([string]$ContextDir, $Status)
    $Status.updated_at = (Get-Date).ToString('o')
    Write-JsonAtomic -Path (Join-Path $ContextDir 'context-status.json') -Obj $Status
}

function Assert-NotClosed {
    param($Status)
    if ($null -eq $Status) { Exit-Selector $EXIT_NOT_INIT 'NOT-INITIALIZED' }
    if ($Status.status -eq 'CLOSED') { Exit-Selector $EXIT_CLOSED 'TASK-CLOSED' }
    if ($Status.status -eq 'BLOCKED') { Exit-Selector $EXIT_BLOCKED 'TASK-BLOCKED' }
    if ($TerminalStatuses -contains $Status.status) { Exit-Selector $EXIT_CLOSED ('TASK-' + $Status.status) }
}

function Get-BudgetStatus {
    param([string]$BudgetTaskId)
    if (-not (Test-TaskId $BudgetTaskId)) { Exit-Selector $EXIT_INVALID 'INVALID-BUDGET-TASK-ID' }
    $p = Join-Path $RuntimeBudgetRoot (Join-Path $BudgetTaskId 'state.json')
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    $s = Read-JsonFile -Path $p -Required $true
    return $s
}

function Invoke-BudgetGuard {
    param([string[]]$GuardArgs)
    $out = & $PowerShellExe -NoProfile -ExecutionPolicy Bypass -File $BudgetGuardScript @GuardArgs 2>&1
    $code = $LASTEXITCODE
    if ($null -eq $code) { $code = 0 }
    return [pscustomobject]@{ Code = [int]$code; Out = ($out -join "`n") }
}

function Get-FileHashSha256 {
    param([string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        return ([System.BitConverter]::ToString($sha.ComputeHash($fs))).Replace('-', '').ToLowerInvariant()
    } finally { $fs.Dispose() }
}

function New-FileEntry {
    param(
        [string]$Rel,
        [string]$Root,
        [string]$Category,
        [string]$ModuleId,
        [string]$Reason,
        [int]$Rank,
        [bool]$ComputeHash = $false,
        [string]$ForcedReadMode = ''
    )
    $abs = Join-Path $Root $Rel
    $size = 0
    $hash = $null
    if (Test-Path -LiteralPath $abs) {
        $fi = Get-Item -LiteralPath $abs -Force
        $size = [long]$fi.Length
        if ($ComputeHash) { $hash = Get-FileHashSha256 $abs }
    }
    $mode = $ForcedReadMode
    if (-not $mode) { $mode = if ($size -gt 65536) { 'targeted' } else { 'full' } }
    return [pscustomobject][ordered]@{
        relative_path = $Rel
        absolute_path = $abs
        category = $Category
        module_id = $ModuleId
        selection_reason = $Reason
        size_bytes = $size
        content_hash = $hash
        risk_flag = $false
        read_mode = $mode
        selection_rank = $Rank
    }
}

function Get-Profile {
    param([string]$ProfileName, [string]$Risk)
    $profiles = Read-JsonFile -Path $ProfilesPath -Required $true
    $mapping = $profiles.risk_default_mapping
    $pname = $ProfileName
    if (-not $pname) {
        $pname = $mapping.$Risk
        if (-not $pname) { Exit-Selector $EXIT_INVALID 'UNKNOWN-RISK-LEVEL' }
    }
    $p = $profiles.profiles.$pname
    if ($null -eq $p) { Exit-Selector $EXIT_INVALID ('UNKNOWN-PROFILE:' + $pname) }
    return [pscustomobject]@{
        name = $pname
        max_files = [int]$p.max_files
        max_total_bytes = [long]$p.max_total_bytes
        default_layers = @($p.default_layers)
        requires_owner_review = [bool]$p.requires_owner_or_strong_model_review
    }
}

function Get-ContextIndex {
    param([string]$ProjectRoot, [System.Collections.Generic.List[string]]$Warnings)
    $indexPath = Join-Path $ProjectRoot '.gui-executor\CONTEXT_INDEX.yaml'
    if (-not (Test-Path -LiteralPath $indexPath)) { Exit-Selector $EXIT_INVALID 'CONTEXT-INDEX-MISSING' }
    $raw = Get-Content -LiteralPath $indexPath -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($raw)) { Exit-Selector $EXIT_CORRUPT 'CONTEXT-INDEX-EMPTY' }
    try {
        $obj = ConvertFrom-MiniYaml $raw
    } catch {
        Exit-Selector $EXIT_CORRUPT ('CONTEXT-INDEX-PARSE-FAILED:' + $_.Exception.Message)
    }
    if ($null -eq $obj -or $null -eq $obj.modules) { Exit-Selector $EXIT_CORRUPT 'CONTEXT-INDEX-STRUCTURE-INVALID' }
    if ([string]$obj.schema_version -ne '1') { Exit-Selector $EXIT_CORRUPT 'CONTEXT-INDEX-SCHEMA-UNSUPPORTED' }
    $modules = @()
    foreach ($m in $obj.modules) {
        if ([string]::IsNullOrWhiteSpace($m.module_id)) { Exit-Selector $EXIT_CORRUPT 'CONTEXT-INDEX-MODULE-ID-MISSING' }
        $mFiles = @{}
        foreach ($cat in @('source_files', 'test_files', 'document_files', 'config_files')) {
            $list = @()
            if ($m.$cat) { foreach ($f in @($m.$cat)) { if ($f) { $list += [string]$f } } }
            $mFiles[$cat] = $list
        }
        $dep = @()
        if ($m.depends_on) { foreach ($d in @($m.depends_on)) { if ($d) { $dep += [string]$d } } }
        $tags = @()
        if ($m.tags) { foreach ($t in @($m.tags)) { if ($t) { $tags += ([string]$t).ToLowerInvariant() } } }
        $keywords = @()
        if ($m.keywords) { foreach ($k in @($m.keywords)) { if ($k) { $keywords += ([string]$k).ToLowerInvariant() } } }
        $riskAreas = @()
        if ($m.risk_areas) { foreach ($r in @($m.risk_areas)) { if ($r) { $riskAreas += [string]$r } } }
        $modules += [pscustomobject]@{
            module_id = [string]$m.module_id
            name = if ($m.name) { [string]$m.name } else { '' }
            description = if ($m.description) { [string]$m.description } else { '' }
            tags = $tags
            keywords = $keywords
            source_files = $mFiles['source_files']
            test_files = $mFiles['test_files']
            document_files = $mFiles['document_files']
            config_files = $mFiles['config_files']
            depends_on = $dep
            risk_areas = $riskAreas
            last_updated = if ($m.last_updated) { [string]$m.last_updated } else { '' }
        }
    }
    function Parse-PathEntry {
        param($Entry, [string]$Kind)
        if ($null -eq $Entry -or [string]::IsNullOrWhiteSpace($Entry.path)) { return $null }
        try {
            $rel = Resolve-ProjectRelativePath -ProjectRoot $ProjectRoot -InputPath ([string]$Entry.path) -MustExist $false
        } catch {
            $Warnings.Add(('CONTEXT_INDEX:' + $Kind + ' 非法路径被忽略: ' + [string]$Entry.path + ' (' + $_.Exception.Message + ')'))
            return $null
        }
        $tags = @()
        if ($Entry.tags) { foreach ($t in @($Entry.tags)) { if ($t) { $tags += ([string]$t).ToLowerInvariant() } } }
        return [pscustomobject]@{
            path = $rel
            purpose = if ($Entry.purpose) { [string]$Entry.purpose } else { '' }
            tags = $tags
            reason = if ($Entry.reason) { [string]$Entry.reason } else { '' }
            required_risk_level = if ($Entry.required_risk_level) { ([string]$Entry.required_risk_level).ToUpperInvariant() } else { '' }
        }
    }
    $shared = @()
    if ($obj.shared_files) { foreach ($e in $obj.shared_files) { $p = Parse-PathEntry $e 'shared_files'; if ($p) { $shared += $p } } }
    $exclusions = @()
    if ($obj.exclusions) { foreach ($e in $obj.exclusions) { $p = Parse-PathEntry $e 'exclusions'; if ($p) { $exclusions += $p } } }
    $highRisk = @()
    if ($obj.high_risk_paths) { foreach ($e in $obj.high_risk_paths) { $p = Parse-PathEntry $e 'high_risk_paths'; if ($p) { $highRisk += $p } } }
    return [pscustomobject]@{
        schema_version = 1
        project_root = if ($obj.project_root) { [string]$obj.project_root } else { '.' }
        modules = $modules
        shared_files = $shared
        exclusions = $exclusions
        high_risk_paths = $highRisk
    }
}

function Test-PathBlocked {
    param([string]$Rel, $Exclusions, $Forbidden)
    foreach ($x in $Exclusions) {
        if ($Rel -ieq $x.path) { return 'EXCLUDED' }
        if ($Rel.StartsWith($x.path + '\', [System.StringComparison]::OrdinalIgnoreCase)) { return 'EXCLUDED' }
    }
    foreach ($f in $Forbidden) {
        if ($Rel -ieq $f) { return 'FORBIDDEN' }
        if ($Rel.StartsWith($f + '\', [System.StringComparison]::OrdinalIgnoreCase)) { return 'FORBIDDEN' }
    }
    return ''
}

function Get-HighRiskMatch {
    param([string]$Rel, $HighRisk)
    foreach ($h in $HighRisk) {
        if ($Rel -ieq $h.path) { return $h }
        if ($Rel.StartsWith($h.path + '\', [System.StringComparison]::OrdinalIgnoreCase)) { return $h }
    }
    return $null
}

function Get-ExecutorVersion {
    if (Test-Path -LiteralPath $VersionPath) {
        $v = (Get-Content -LiteralPath $VersionPath -Raw -Encoding UTF8).Trim()
        if ($v) { return $v }
    }
    return 'unknown'
}

function New-RequestObject {
    param(
        [string]$Id, [string]$ProjectRoot, [string]$Risk, [string]$ProfileName,
        [string]$Summary, [string[]]$Tags, [string[]]$Modules, [string[]]$Explicit,
        [string[]]$Forbidden, [string]$Prov, [string]$Mod, [string]$BudgetId
    )
    $tagsNorm = @()
    foreach ($t in $Tags) { if (-not [string]::IsNullOrWhiteSpace($t)) { $tagsNorm += $t.Trim().ToLowerInvariant() } }
    $modsNorm = @()
    foreach ($m in $Modules) { if (-not [string]::IsNullOrWhiteSpace($m)) { $modsNorm += $m.Trim().ToLowerInvariant() } }
    $explicitNorm = @()
    foreach ($e in $Explicit) {
        if (-not [string]::IsNullOrWhiteSpace($e)) {
            $explicitNorm += (Resolve-ProjectRelativePath -ProjectRoot $ProjectRoot -InputPath $e.Trim() -MustExist $true)
        }
    }
    $forbiddenNorm = @()
    foreach ($f in $Forbidden) {
        if (-not [string]::IsNullOrWhiteSpace($f)) {
            $forbiddenNorm += (Resolve-ProjectRelativePath -ProjectRoot $ProjectRoot -InputPath $f.Trim() -MustExist $false)
        }
    }
    return [pscustomobject][ordered]@{
        schema_version = 1
        task_id = $Id
        project_path = $ProjectRoot
        risk_level = $Risk
        context_profile = $ProfileName
        task_summary = $Summary
        task_tags = $tagsNorm
        target_modules = $modsNorm
        explicit_paths = $explicitNorm
        forbidden_paths = $forbiddenNorm
        provider = $Prov
        model = $Mod
        budget_task_id = $BudgetId
        created_at = (Get-Date).ToString('o')
    }
}

function Get-Request {
    param([string]$ContextDir)
    $p = Join-Path $ContextDir 'context-request.json'
    if (-not (Test-Path -LiteralPath $p)) { Exit-Selector $EXIT_NOT_INIT 'REQUEST-MISSING' }
    return (Read-JsonFile -Path $p -Required $true)
}

function New-StatusObject {
    param([string]$Id, [string]$ProjectRoot, [string]$Risk, [string]$ProfileName, [string]$BudgetId, [string]$Prov, [string]$Mod)
    return [pscustomobject][ordered]@{
        schema_version = 1
        task_id = $Id
        project_root = $ProjectRoot
        risk_level = $Risk
        context_profile = $ProfileName
        provider = $Prov
        model = $Mod
        budget_task_id = $BudgetId
        status = 'INITIALIZED'
        created_at = (Get-Date).ToString('o')
        updated_at = (Get-Date).ToString('o')
        closed = $null
        last_warning = $null
        selected_layers = @()
        selected_file_count = 0
        estimated_bytes = 0
        expansion_count = 0
        read_file_count = 0
        missing_information = @()
        requires_owner_review = $false
        plan_file = $null
        read_records = @()
    }
}

function Build-Plan {
    param([string]$Id, [string]$ContextDir, $Request, $Status)
    $root = [System.IO.Path]::GetFullPath($Request.project_path)
    # 与 Budget Guard 联动：BuildPlan 前必须确认预算任务存在且非终止状态（STOP_REQUIRED / 重复阻塞 / CLOSED 均拒绝）
    $budgetState = Get-BudgetStatus -BudgetTaskId ([string]$Request.budget_task_id)
    if ($null -eq $budgetState) { Exit-Selector $EXIT_INVALID 'BUDGET-GUARD-MISSING' }
    $terminalBudget = @('STOP_REQUIRED', 'BLOCKED_REPEAT_COMMAND', 'BLOCKED_REPEAT_STRATEGY', 'BLOCKED_REPEATED_READ', 'CLOSED', 'NEEDS_OWNER_APPROVAL')
    if ($terminalBudget -contains [string]$budgetState.status) { Exit-Selector $EXIT_BLOCKED ('BUDGET-GUARD-BLOCKED:' + $budgetState.status) }
    $warnings = New-Object System.Collections.Generic.List[string]
    $index = Get-ContextIndex -ProjectRoot $root -Warnings $warnings
    $profile = Get-Profile -ProfileName ([string]$Request.context_profile) -Risk ([string]$Request.risk_level)
    $Status.context_profile = $profile.name
    $selectedLayers = @($profile.default_layers)
    $layer2Enabled = $selectedLayers -contains 'LAYER-2'
    $layer3Enabled = $selectedLayers -contains 'LAYER-3'
    $risk = ([string]$Request.risk_level).ToUpperInvariant()
    $selected = New-Object System.Collections.ArrayList
    $rejected = New-Object System.Collections.ArrayList
    $highRiskMatches = New-Object System.Collections.ArrayList
    $seen = @{}
    $forbidden = @($Request.forbidden_paths)

    # ---- LAYER-1：最小项目记忆（始终选择）----
    foreach ($f in @('PROJECT_MANIFEST.yaml', 'CURRENT_STATE.md', 'NEXT_STEPS.md', 'CONTEXT_INDEX.yaml')) {
        $rel = '.gui-executor/' + $f
        $abs = Join-Path $root $rel
        if (Test-Path -LiteralPath $abs) {
            $entry = New-FileEntry -Rel $rel -Root $root -Category 'project-memory' -ModuleId $null -Reason 'LAYER-1 最小项目记忆（始终选择）' -Rank 1 -ComputeHash $true -ForcedReadMode 'full'
            $null = $selected.Add($entry)
            $seen[$rel.ToLowerInvariant()] = $true
        } else {
            $warnings.Add('LAYER-1 文件缺失（不自动创建）: ' + $rel)
        }
    }

    # ---- LAYER-2：任务相关项目记忆 ----
    $layer2Files = @(
        @{ rel = '.gui-executor/DECISIONS.md'; tag = 'decision' },
        @{ rel = '.gui-executor/RISKS.md'; tag = 'risk' },
        @{ rel = '.gui-executor/HANDOFF.md'; tag = 'handoff' },
        @{ rel = '.gui-executor/ACCEPTANCE.md'; tag = 'acceptance' }
    )
    $explicitSet = @{}
    foreach ($e in @($Request.explicit_paths)) { $explicitSet[$e.ToLowerInvariant()] = $true }
    foreach ($lf in $layer2Files) {
        $abs = Join-Path $root $lf.rel
        if (-not (Test-Path -LiteralPath $abs)) { continue }
        $needed = $explicitSet.ContainsKey($lf.rel.ToLowerInvariant())
        if (-not $needed -and $layer2Enabled) {
            foreach ($t in @($Request.task_tags)) { if ($t -eq $lf.tag) { $needed = $true; break } }
        }
        if ($needed) {
            $entry = New-FileEntry -Rel $lf.rel -Root $root -Category 'project-memory' -ModuleId $null -Reason ('LAYER-2 任务相关项目记忆（' + $lf.tag + '）') -Rank 2 -ComputeHash $true -ForcedReadMode 'full'
            $null = $selected.Add($entry)
            $seen[$lf.rel.ToLowerInvariant()] = $true
        }
    }
    $taskDirs = @()
    foreach ($td in @($Request.task_id, $Request.budget_task_id)) {
        if ($td -and -not ($taskDirs -contains $td)) { $taskDirs += [string]$td }
    }
    $tasksBase = Join-Path $root '.gui-executor\tasks'
    if (Test-Path -LiteralPath $tasksBase) {
        foreach ($td in (Get-ChildItem -LiteralPath $tasksBase -Directory -Force -ErrorAction SilentlyContinue)) {
            if ($taskDirs -contains $td.Name) {
                foreach ($tf in @('TASK_SPEC.md', 'PLAN.md', 'RESULT.md')) {
                    $rel = '.gui-executor/tasks/' + $td.Name + '/' + $tf
                    $abs = Join-Path $root $rel
                    if (Test-Path -LiteralPath $abs) {
                        $entry = New-FileEntry -Rel $rel -Root $root -Category 'project-memory' -ModuleId $null -Reason 'LAYER-2 任务目录文档（相关任务）' -Rank 2 -ComputeHash $true -ForcedReadMode 'full'
                        $null = $selected.Add($entry)
                        $seen[$rel.ToLowerInvariant()] = $true
                    }
                }
            }
        }
    }

    # ---- LAYER-3：相关源代码与测试（仅 EXTENDED / HIGH_RISK 且索引覆盖）----
    $moduleRank = @{}
    $matchedAnyModule = $false
    if ($layer3Enabled) {
        foreach ($t in @($Request.target_modules)) {
            foreach ($m in $index.modules) {
                if ($m.module_id.ToLowerInvariant() -eq $t -and -not $moduleRank.ContainsKey($m.module_id.ToLowerInvariant())) {
                    $moduleRank[$m.module_id.ToLowerInvariant()] = 2
                    $matchedAnyModule = $true
                }
            }
        }
        foreach ($t in @($Request.task_tags)) {
            foreach ($m in $index.modules) {
                if (-not $moduleRank.ContainsKey($m.module_id.ToLowerInvariant()) -and $m.tags -contains $t) {
                    $moduleRank[$m.module_id.ToLowerInvariant()] = 3
                    $matchedAnyModule = $true
                }
            }
        }
        foreach ($t in @($Request.task_tags)) {
            foreach ($m in $index.modules) {
                if (-not $moduleRank.ContainsKey($m.module_id.ToLowerInvariant()) -and $m.keywords -contains $t) {
                    $moduleRank[$m.module_id.ToLowerInvariant()] = 4
                    $matchedAnyModule = $true
                }
            }
        }
        # depends_on 一层依赖：仅从 target_modules 锚点展开；标签/关键词命中的模块不级联拉取依赖，
        # 避免“依赖的依赖”进入最小上下文。
        foreach ($t in @($Request.target_modules)) {
            $mod = $index.modules | Where-Object { $_.module_id.ToLowerInvariant() -eq $t } | Select-Object -First 1
            if ($null -eq $mod) { continue }
            foreach ($d in $mod.depends_on) {
                $dKey = $d.ToLowerInvariant()
                if (-not $moduleRank.ContainsKey($dKey)) { $moduleRank[$dKey] = 5 }
            }
        }
    }

    $hasTaskMatch = (@($Request.explicit_paths).Count -gt 0) -or (@($Request.target_modules).Count -gt 0) -or $matchedAnyModule
    if (-not $hasTaskMatch) {
        $missingInfo = New-Object System.Collections.ArrayList
        foreach ($t in @($Request.task_tags)) { $null = $missingInfo.Add('tag 无索引覆盖: ' + $t) }
        foreach ($t in @($Request.target_modules)) { $null = $missingInfo.Add('target_module 无索引覆盖: ' + $t) }
        if ($missingInfo.Count -eq 0) { $null = $missingInfo.Add('任务未命中任何模块，且无显式路径') }
        $plan = [pscustomobject][ordered]@{
            task_id = $Id
            project_root = $root
            profile = $profile.name
            risk_level = $risk
            selected_layers = $selectedLayers
            selected_files = @($selected)
            rejected_files = @($rejected)
            warnings = @($warnings)
            high_risk_matches = @($highRiskMatches)
            total_file_count = @($selected).Count
            estimated_total_bytes = [long](@($selected) | Measure-Object -Property size_bytes -Sum).Sum
            rationale = @('NEEDS_CONTEXT_INDEX_UPDATE：索引未覆盖当前任务，禁止全仓扫描补救；请更新 .gui-executor\CONTEXT_INDEX.yaml 后重试')
            missing_information = @($missingInfo)
            requires_expansion = $false
            status = 'NEEDS_CONTEXT_INDEX_UPDATE'
            requires_owner_review = $profile.requires_owner_review
            system_info = [ordered]@{
                executor_manifest = $ExecutorManifestPath
                executor_version = (Get-ExecutorVersion)
                provider = [string]$Request.provider
                model = [string]$Request.model
                task_id = $Id
                risk_level = $risk
                budget_task_id = [string]$Request.budget_task_id
                budget_status = $null
            }
            created_at = (Get-Date).ToString('o')
        }
        $Status.status = 'NEEDS_CONTEXT_INDEX_UPDATE'
        $Status.missing_information = @($missingInfo)
        $Status.selected_layers = $selectedLayers
        $Status.selected_file_count = @($selected).Count
        $Status.estimated_bytes = [long](@($selected) | Measure-Object -Property size_bytes -Sum).Sum
        $Status.plan_file = 'context-plan.json'
        Save-ContextStatus -ContextDir $ContextDir -Status $Status
        Write-JsonAtomic -Path (Join-Path $ContextDir 'context-plan.json') -Obj $plan
        Write-Event -ContextDir $ContextDir -ActionName 'BuildPlan' -Detail 'NEEDS_CONTEXT_INDEX_UPDATE'
        Write-Output ('PLAN|NEEDS_CONTEXT_INDEX_UPDATE|' + $Id)
        exit $EXIT_NEEDS_INDEX
    }

    $categoryOrder = @{ 'project-memory' = 0; 'explicit' = 1; 'shared' = 2; 'source' = 3; 'test' = 4; 'document' = 5; 'config' = 6 }
    $moduleById = @{}
    foreach ($m in $index.modules) { $moduleById[$m.module_id.ToLowerInvariant()] = $m }

    # explicit_paths：优先选择（仍必须通过安全验证；已在 Initialize 规范化）
    foreach ($e in @($Request.explicit_paths)) {
        $key = $e.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $block = Test-PathBlocked -Rel $e -Exclusions $index.exclusions -Forbidden $forbidden
        if ($block) {
            $null = $rejected.Add([pscustomobject]@{ relative_path = $e; reason = $block })
            continue
        }
        $hr = Get-HighRiskMatch -Rel $e -HighRisk $index.high_risk_paths
        if ($null -ne $hr -and $hr.required_risk_level) {
            $reqLevel = [int]([string]$hr.required_risk_level).Substring(1)
            $curLevel = [int]$risk.Substring(1)
            if ($curLevel -lt $reqLevel) {
                $null = $rejected.Add([pscustomobject]@{ relative_path = $e; reason = ('HIGH_RISK_REQUIRES_' + $hr.required_risk_level) })
                $null = $highRiskMatches.Add([pscustomobject]@{ relative_path = $e; required_risk_level = $hr.required_risk_level; selected = $false; reason = ('当前风险等级 ' + $risk + ' 低于要求 ' + $hr.required_risk_level) })
                continue
            }
        }
        $cat = 'explicit'
        $mid = $null
        $mrank = 1
        foreach ($m in $index.modules) {
            foreach ($cc in @('source_files', 'test_files', 'document_files', 'config_files')) {
                foreach ($mf in $m.$cc) {
                    if ($mf.ToLowerInvariant() -eq $key) {
                        $cat = $cc.Replace('_files', '')
                        $mid = $m.module_id
                        break
                    }
                }
                if ($mid) { break }
            }
            if ($mid) { break }
        }
        if ($mid) { $mrank = 1 }
        $entry = New-FileEntry -Rel $e -Root $root -Category $cat -ModuleId $mid -Reason 'explicit_paths 显式指定（优先级 1）' -Rank $mrank
        if ($null -ne $hr) {
            $entry.risk_flag = $true
            $null = $highRiskMatches.Add([pscustomobject]@{ relative_path = $e; required_risk_level = $hr.required_risk_level; selected = $true; reason = '显式选择高风险路径，已标记' })
        }
        $null = $selected.Add($entry)
        $seen[$key] = $true
    }

    # 选中模块的文件（按优先级 source→test→document→config）
    if ($layer3Enabled) {
        foreach ($mid in @($moduleRank.Keys)) {
            $rank = [int]$moduleRank[$mid]
            $mod = $moduleById[$mid]
            if ($null -eq $mod) { continue }
            $files = New-Object System.Collections.ArrayList
            foreach ($f in $mod.source_files) { $null = $files.Add([pscustomobject]@{ rel = $f; cat = 'source'; order = 3 }) }
            foreach ($f in $mod.test_files) { $null = $files.Add([pscustomobject]@{ rel = $f; cat = 'test'; order = 4 }) }
            foreach ($f in $mod.document_files) { $null = $files.Add([pscustomobject]@{ rel = $f; cat = 'document'; order = 5 }) }
            foreach ($f in $mod.config_files) { $null = $files.Add([pscustomobject]@{ rel = $f; cat = 'config'; order = 6 }) }
            foreach ($f in $files) {
                $rel = $f.rel
                $key = $rel.ToLowerInvariant()
                if ($seen.ContainsKey($key)) { continue }
                try {
                    $rel = Resolve-ProjectRelativePath -ProjectRoot $root -InputPath $rel -MustExist $false
                } catch {
                    $warnings.Add(('模块 ' + $mod.module_id + ' 非法路径被忽略: ' + $rel))
                    continue
                }
                $key = $rel.ToLowerInvariant()
                if ($seen.ContainsKey($key)) { continue }
                $block = Test-PathBlocked -Rel $rel -Exclusions $index.exclusions -Forbidden $forbidden
                if ($block) {
                    $null = $rejected.Add([pscustomobject]@{ relative_path = $rel; reason = $block })
                    continue
                }
                $hr = Get-HighRiskMatch -Rel $rel -HighRisk $index.high_risk_paths
                if ($null -ne $hr -and $hr.required_risk_level) {
                    $reqLevel = [int]([string]$hr.required_risk_level).Substring(1)
                    $curLevel = [int]$risk.Substring(1)
                    if ($curLevel -lt $reqLevel) {
                        $null = $rejected.Add([pscustomobject]@{ relative_path = $rel; reason = ('HIGH_RISK_REQUIRES_' + $hr.required_risk_level) })
                        $null = $highRiskMatches.Add([pscustomobject]@{ relative_path = $rel; required_risk_level = $hr.required_risk_level; selected = $false; reason = ('当前风险等级 ' + $risk + ' 低于要求 ' + $hr.required_risk_level) })
                        continue
                    }
                }
                $abs = Join-Path $root $rel
                if (-not (Test-Path -LiteralPath $abs)) {
                    $warnings.Add('模块文件不存在（不自动创建）: ' + $rel)
                    continue
                }
                $reason = '模块 ' + $mod.module_id + ' 匹配（rank ' + $rank + '）: ' + $f.cat
                $entry = New-FileEntry -Rel $rel -Root $root -Category $f.cat -ModuleId $mod.module_id -Reason $reason -Rank $f.order
                if ($null -ne $hr) {
                    $entry.risk_flag = $true
                    $null = $highRiskMatches.Add([pscustomobject]@{ relative_path = $rel; required_risk_level = $hr.required_risk_level; selected = $true; reason = '高风险路径被选择，已标记' })
                }
                $null = $selected.Add($entry)
                $seen[$key] = $true
            }
        }
        # shared_files
        foreach ($s in $index.shared_files) {
            $key = $s.path.ToLowerInvariant()
            if ($seen.ContainsKey($key)) { continue }
            $abs = Join-Path $root $s.path
            if (-not (Test-Path -LiteralPath $abs)) {
                $warnings.Add('shared_files 文件不存在（不自动创建）: ' + $s.path)
                continue
            }
            $entry = New-FileEntry -Rel $s.path -Root $root -Category 'shared' -ModuleId $null -Reason 'shared_files 共享文件（优先级 6）' -Rank 6
            $null = $selected.Add($entry)
            $seen[$key] = $true
        }
    }

    # ---- 稳定排序与总量 ----
    $finalList = @($selected) | Sort-Object @{ Expression = { $_.selection_rank } }, @{ Expression = { $categoryOrder[$_.category] } }, @{ Expression = { $_.relative_path } }
    $totalFiles = @($finalList).Count
    $totalBytes = [long](@($finalList) | Measure-Object -Property size_bytes -Sum).Sum
    $missingInfo = New-Object System.Collections.ArrayList
    foreach ($t in @($Request.target_modules)) {
        if (-not $moduleRank.ContainsKey($t)) { $null = $missingInfo.Add('target_module 未匹配: ' + $t) }
    }
    if ($layer3Enabled) {
        foreach ($t in @($Request.task_tags)) {
            $tagHit = $false
            foreach ($m in $index.modules) {
                if ($m.tags -contains $t -or $m.keywords -contains $t) { $tagHit = $true; break }
            }
            if (-not $tagHit) { $null = $missingInfo.Add('tag 未匹配: ' + $t) }
        }
    }

    $rationale = New-Object System.Collections.ArrayList
    $null = $rationale.Add('profile=' + $profile.name + '（risk=' + $risk + '，max_files=' + $profile.max_files + '，max_bytes=' + $profile.max_total_bytes + '）')
    $null = $rationale.Add('selected_layers=' + ($selectedLayers -join ','))
    foreach ($mid in @($moduleRank.Keys)) { $null = $rationale.Add('module 命中: ' + $mid + ' (rank ' + $moduleRank[$mid] + ')') }
    if (@($Request.explicit_paths).Count -gt 0) { $null = $rationale.Add('explicit_paths=' + (@($Request.explicit_paths) -join ',')) }
    if (@($Request.forbidden_paths).Count -gt 0) { $null = $rationale.Add('forbidden_paths=' + (@($Request.forbidden_paths) -join ',')) }
    if ($index.exclusions.Count -gt 0) { $null = $rationale.Add('exclusions 生效=' + (@($index.exclusions | ForEach-Object { $_.path }) -join ',')) }

    $budgetState = Get-BudgetStatus -BudgetTaskId ([string]$Request.budget_task_id)
    $budgetStatus = if ($budgetState) { [string]$budgetState.status } else { 'missing' }
    $systemInfo = [ordered]@{
        executor_manifest = $ExecutorManifestPath
        executor_version = (Get-ExecutorVersion)
        provider = [string]$Request.provider
        model = [string]$Request.model
        task_id = $Id
        risk_level = $risk
        budget_task_id = [string]$Request.budget_task_id
        budget_status = $budgetStatus
    }

    $plan = [pscustomobject][ordered]@{
        task_id = $Id
        project_root = $root
        profile = $profile.name
        risk_level = $risk
        selected_layers = $selectedLayers
        selected_files = @($finalList)
        rejected_files = @($rejected)
        warnings = @($warnings)
        high_risk_matches = @($highRiskMatches)
        total_file_count = $totalFiles
        estimated_total_bytes = $totalBytes
        rationale = @($rationale)
        missing_information = @($missingInfo)
        requires_expansion = (@($missingInfo).Count -gt 0)
        status = 'CONTEXT_SELECTED'
        requires_owner_review = $profile.requires_owner_review
        system_info = $systemInfo
        created_at = (Get-Date).ToString('o')
    }

    if ($totalFiles -gt $profile.max_files -or $totalBytes -gt $profile.max_total_bytes) {
        $plan.status = 'LIMIT_EXCEEDED'
        $Status.status = 'LIMIT_EXCEEDED'
        $Status.last_warning = ('LIMIT_EXCEEDED: files=' + $totalFiles + '/' + $profile.max_files + ' bytes=' + $totalBytes + '/' + $profile.max_total_bytes + '；建议减少范围或申请扩展')
        Save-ContextStatus -ContextDir $ContextDir -Status $Status
        Write-JsonAtomic -Path (Join-Path $ContextDir 'context-plan.json') -Obj $plan
        Write-Event -ContextDir $ContextDir -ActionName 'BuildPlan' -Detail 'LIMIT_EXCEEDED'
        Write-Output ('PLAN|LIMIT_EXCEEDED|' + $Id + '|files=' + $totalFiles + '/' + $profile.max_files + '|bytes=' + $totalBytes + '/' + $profile.max_total_bytes)
        exit $EXIT_LIMIT
    }

    $Status.status = 'PLAN_READY'
    $Status.selected_layers = $selectedLayers
    $Status.selected_file_count = $totalFiles
    $Status.estimated_bytes = $totalBytes
    $Status.missing_information = @($missingInfo)
    $Status.requires_owner_review = $profile.requires_owner_review
    $Status.plan_file = 'context-plan.json'
    $Status.last_warning = if ($warnings.Count -gt 0) { ($warnings -join '; ') } else { $null }
    Save-ContextStatus -ContextDir $ContextDir -Status $Status
    Write-JsonAtomic -Path (Join-Path $ContextDir 'context-plan.json') -Obj $plan
    Write-Event -ContextDir $ContextDir -ActionName 'BuildPlan' -Detail ('CONTEXT_SELECTED:' + $totalFiles + ' files')
    Write-Output ('PLAN|CONTEXT_SELECTED|' + $Id + '|files=' + $totalFiles + '|bytes=' + $totalBytes)
    exit $EXIT_OK
}

# ============================================================
# 动作分发
# ============================================================
if (-not $Action) { Exit-Selector $EXIT_INVALID 'INVALID-ACTION' }
if (-not (Test-TaskId $TaskId)) { Exit-Selector $EXIT_INVALID 'INVALID-TASKID' }
$ContextDir = Get-ContextDir $TaskId
$BuildPlanAfterInitialize = $Action -eq 'InitializeAndBuildPlan'
if ($BuildPlanAfterInitialize) { $Action = 'Initialize' }

switch ($Action) {
    'Initialize' {
        if (-not $RiskLevel) { Exit-Selector $EXIT_INVALID 'NO-RISK-LEVEL' }
        $RiskLevel = $RiskLevel.ToUpperInvariant()
        if ($ValidRiskLevels -notcontains $RiskLevel) { Exit-Selector $EXIT_INVALID 'UNKNOWN-RISK-LEVEL' }
        if ($ContextProfile) {
            $ContextProfile = $ContextProfile.ToUpperInvariant()
            $knownProfiles = @('MINIMAL', 'STANDARD', 'EXTENDED', 'HIGH_RISK')
            if ($knownProfiles -notcontains $ContextProfile) { Exit-Selector $EXIT_INVALID 'UNKNOWN-PROFILE' }
        }
        if (-not $ProjectPath) { Exit-Selector $EXIT_INVALID 'NO-PROJECT-PATH' }
        if (-not (Test-Path -LiteralPath $ProjectPath)) { Exit-Selector $EXIT_INVALID 'PROJECT-PATH-NOT-FOUND' }
        $ProjectPath = [System.IO.Path]::GetFullPath($ProjectPath)
        if (-not (Test-Path -LiteralPath (Join-Path $ProjectPath '.gui-executor'))) { Exit-Selector $EXIT_INVALID 'GUI-EXECUTOR-DIR-MISSING' }
        if (-not (Test-Path -LiteralPath (Join-Path $ProjectPath '.gui-executor\CONTEXT_INDEX.yaml'))) { Exit-Selector $EXIT_INVALID 'CONTEXT-INDEX-MISSING' }
        if (-not $BudgetTaskId) { Exit-Selector $EXIT_INVALID 'NO-BUDGET-TASK-ID' }
        $budgetState = Get-BudgetStatus -BudgetTaskId $BudgetTaskId
        if ($null -eq $budgetState) { Exit-Selector $EXIT_INVALID 'BUDGET-GUARD-MISSING' }
        $terminalBudget = @('STOP_REQUIRED', 'BLOCKED_REPEAT_COMMAND', 'BLOCKED_REPEAT_STRATEGY', 'BLOCKED_REPEATED_READ', 'CLOSED', 'NEEDS_OWNER_APPROVAL')
        if ($terminalBudget -contains [string]$budgetState.status) { Exit-Selector $EXIT_BLOCKED ('BUDGET-GUARD-BLOCKED:' + $budgetState.status) }
        if ($TaskSummary.Length -gt 2000) { Exit-Selector $EXIT_INVALID 'TASK-SUMMARY-TOO-LONG' }
        if (@($TaskTags).Count -gt 20) { Exit-Selector $EXIT_INVALID 'TASK-TAGS-TOO-MANY' }
        if (@($TargetModules).Count -gt 20) { Exit-Selector $EXIT_INVALID 'TARGET-MODULES-TOO-MANY' }
        if (@($ExplicitPaths).Count -gt 30) { Exit-Selector $EXIT_INVALID 'EXPLICIT-PATHS-TOO-MANY' }
        if (@($ForbiddenPaths).Count -gt 30) { Exit-Selector $EXIT_INVALID 'FORBIDDEN-PATHS-TOO-MANY' }
        $existing = Get-ContextStatus $ContextDir
        if ($null -ne $existing -and $TerminalStatuses -notcontains $existing.status) {
            Exit-Selector $EXIT_ACTIVE ('ALREADY-ACTIVE:' + $existing.status)
        }
        try {
            $req = New-RequestObject -Id $TaskId -ProjectRoot $ProjectPath -Risk $RiskLevel -ProfileName $ContextProfile -Summary $TaskSummary -Tags $TaskTags -Modules $TargetModules -Explicit $ExplicitPaths -Forbidden $ForbiddenPaths -Prov $Provider -Mod $Model -BudgetId $BudgetTaskId
        } catch {
            Exit-Selector $EXIT_INVALID ('PATH-VALIDATION-FAILED:' + $_.Exception.Message)
        }
        if (-not (Test-Path -LiteralPath $ContextDir)) { New-Item -ItemType Directory -Path $ContextDir -Force | Out-Null }
        $status = New-StatusObject -Id $TaskId -ProjectRoot $ProjectPath -Risk $RiskLevel -ProfileName $ContextProfile -BudgetId $BudgetTaskId -Prov $Provider -Mod $Model
        Write-JsonAtomic -Path (Join-Path $ContextDir 'context-request.json') -Obj $req
        Save-ContextStatus -ContextDir $ContextDir -Status $status
        Write-Event -ContextDir $ContextDir -ActionName 'Initialize' -Detail ('CONTEXT_INITIALIZED:' + $RiskLevel)
        if ($BuildPlanAfterInitialize) {
            Build-Plan -Id $TaskId -ContextDir $ContextDir -Request $req -Status $status
        }
        Write-Output ('OK|Initialize|' + $TaskId)
        exit $EXIT_OK
    }

    'BuildPlan' {
        $status = Get-ContextStatus $ContextDir
        if ($null -eq $status) { Exit-Selector $EXIT_NOT_INIT 'NOT-INITIALIZED' }
        Assert-NotClosed $status
        $req = Get-Request $ContextDir
        Build-Plan -Id $TaskId -ContextDir $ContextDir -Request $req -Status $status
    }

    'Expand' {
        $status = Get-ContextStatus $ContextDir
        if ($null -eq $status) { Exit-Selector $EXIT_NOT_INIT 'NOT-INITIALIZED' }
        Assert-NotClosed $status
        $planPath = Join-Path $ContextDir 'context-plan.json'
        if (-not (Test-Path -LiteralPath $planPath)) { Exit-Selector $EXIT_NOT_INIT 'PLAN-MISSING' }
        $plan = Read-JsonFile -Path $planPath -Required $true
        if ([string]::IsNullOrWhiteSpace($ExpansionReason)) { Exit-Selector $EXIT_INVALID 'EXPANSION-REASON-REQUIRED' }
        if (@($RequestedPaths).Count -eq 0) { Exit-Selector $EXIT_INVALID 'REQUESTED-PATHS-REQUIRED' }
        $req = Get-Request $ContextDir
        $root = [System.IO.Path]::GetFullPath([string]$plan.project_root)
        $budgetCheck = Invoke-BudgetGuard @('-Action', 'Check', '-TaskId', ([string]$req.budget_task_id))
        if ($budgetCheck.Code -ne 0) {
            Exit-Selector $EXIT_BLOCKED ('BUDGET-GUARD-BLOCKED:' + $budgetCheck.Code)
        }
        $index = Get-ContextIndex -ProjectRoot $root -Warnings (New-Object System.Collections.Generic.List[string])
        $profile = Get-Profile -ProfileName ([string]$plan.profile) -Risk ([string]$plan.risk_level)
        $forbidden = @($req.forbidden_paths)
        $existingPaths = @{}
        foreach ($f in @($plan.selected_files)) { $existingPaths[([string]$f.relative_path).ToLowerInvariant()] = $true }
        $approved = New-Object System.Collections.ArrayList
        $rejectedExp = New-Object System.Collections.ArrayList
        $newBytes = [long]0
        $newFiles = 0
        foreach ($p in $RequestedPaths) {
            try {
                $rel = Resolve-ProjectRelativePath -ProjectRoot $root -InputPath $p -MustExist $true
            } catch {
                $null = $rejectedExp.Add([pscustomobject]@{ relative_path = $p; reason = $_.Exception.Message })
                continue
            }
            $key = $rel.ToLowerInvariant()
            if ($existingPaths.ContainsKey($key)) {
                $null = $rejectedExp.Add([pscustomobject]@{ relative_path = $rel; reason = 'DUPLICATE' })
                continue
            }
            $block = Test-PathBlocked -Rel $rel -Exclusions $index.exclusions -Forbidden $forbidden
            if ($block) {
                $null = $rejectedExp.Add([pscustomobject]@{ relative_path = $rel; reason = $block })
                continue
            }
            $hr = Get-HighRiskMatch -Rel $rel -HighRisk $index.high_risk_paths
            if ($null -ne $hr -and $hr.required_risk_level) {
                $reqLevel = [int]([string]$hr.required_risk_level).Substring(1)
                $curLevel = [int]([string]$plan.risk_level).Substring(1)
                if ($curLevel -lt $reqLevel) {
                    $null = $rejectedExp.Add([pscustomobject]@{ relative_path = $rel; reason = ('HIGH_RISK_REQUIRES_' + $hr.required_risk_level) })
                    continue
                }
            }
            $entry = New-FileEntry -Rel $rel -Root $root -Category 'expanded' -ModuleId $null -Reason ('受控扩展: ' + $ExpansionReason) -Rank 1
            if ($null -ne $hr) { $entry.risk_flag = $true }
            $null = $approved.Add($entry)
            $newBytes += [long]$entry.size_bytes
            $newFiles++
        }
        if (([int]$plan.total_file_count + $newFiles) -gt [int]$profile.max_files -or ([long]$plan.estimated_total_bytes + $newBytes) -gt [long]$profile.max_total_bytes) {
            $expId = 'expansion-' + ('{0:D3}' -f ([int]$status.expansion_count + 1)) + '.json'
            $exp = [pscustomobject][ordered]@{
                expansion_id = $expId
                reason = $ExpansionReason
                requested_paths = @($RequestedPaths)
                approved_paths = @()
                rejected_paths = @($RequestedPaths)
                added_file_count = 0
                estimated_bytes = 0
                budget_status = $budgetCheck.Out
                requested_at = (Get-Date).ToString('o')
                outcome = 'LIMIT_EXCEEDED'
            }
            Write-JsonAtomic -Path (Join-Path $ContextDir $expId) -Obj $exp
            $Status = Get-ContextStatus $ContextDir
            $Status.last_warning = 'EXPAND LIMIT_EXCEEDED：建议减少范围或申请扩展'
            Save-ContextStatus -ContextDir $ContextDir -Status $Status
            Write-Event -ContextDir $ContextDir -ActionName 'Expand' -Detail 'LIMIT_EXCEEDED'
            Write-Output ('EXPAND|LIMIT_EXCEEDED|' + $TaskId)
            exit $EXIT_LIMIT
        }
        $expId = 'expansion-' + ('{0:D3}' -f ([int]$status.expansion_count + 1)) + '.json'
        $budgetStatusOut = if ($budgetCheck.Code -eq 0) { 'OK' } else { 'BLOCKED' }
        $exp = [pscustomobject][ordered]@{
            expansion_id = $expId
            reason = $ExpansionReason
            requested_paths = @($RequestedPaths)
            approved_paths = @($approved | ForEach-Object { $_.relative_path })
            rejected_paths = @($rejectedExp)
            added_file_count = $newFiles
            estimated_bytes = $newBytes
            budget_status = $budgetStatusOut
            requested_at = (Get-Date).ToString('o')
            outcome = 'APPROVED'
        }
        Write-JsonAtomic -Path (Join-Path $ContextDir $expId) -Obj $exp
        $newSelected = @($plan.selected_files) + @($approved)
        $plan.selected_files = $newSelected
        $plan.total_file_count = @($newSelected).Count
        $plan.estimated_total_bytes = [long](@($newSelected) | Measure-Object -Property size_bytes -Sum).Sum
        $plan.rationale = @($plan.rationale) + @('Expand: ' + $ExpansionReason)
        $plan.status = 'EXPANDED'
        $plan.created_at = (Get-Date).ToString('o')
        Write-JsonAtomic -Path $planPath -Obj $plan
        $Status = Get-ContextStatus $ContextDir
        $Status.status = 'EXPANDED'
        $Status.expansion_count = [int]$status.expansion_count + 1
        $Status.selected_file_count = @($newSelected).Count
        $Status.estimated_bytes = [long](@($newSelected) | Measure-Object -Property size_bytes -Sum).Sum
        Save-ContextStatus -ContextDir $ContextDir -Status $Status
        Write-Event -ContextDir $ContextDir -ActionName 'Expand' -Detail ($expId + ': +' + $newFiles + ' files')
        Write-Output ('EXPAND|OK|' + $TaskId + '|added=' + $newFiles)
        exit $EXIT_OK
    }

    'RecordRead' {
        $status = Get-ContextStatus $ContextDir
        if ($null -eq $status) { Exit-Selector $EXIT_NOT_INIT 'NOT-INITIALIZED' }
        Assert-NotClosed $status
        if (-not $FilePath) { Exit-Selector $EXIT_INVALID 'NO-FILE-PATH' }
        $rm = $ReadMode
        if (-not $rm) { $rm = 'full' }
        if ($ValidReadModes -notcontains $rm) { Exit-Selector $EXIT_INVALID 'INVALID-READ-MODE' }
        $root = [System.IO.Path]::GetFullPath([string]$status.project_root)
        try {
            $rel = Resolve-ProjectRelativePath -ProjectRoot $root -InputPath $FilePath -MustExist $true
        } catch {
            Exit-Selector $EXIT_INVALID ('PATH-VALIDATION-FAILED:' + $_.Exception.Message)
        }
        $abs = Join-Path $root $rel
        $hash = $ContentSha256
        if ($hash) {
            if ($hash -notmatch '^[A-Fa-f0-9]{64}$') { Exit-Selector $EXIT_INVALID 'INVALID-CONTENT-HASH' }
            $hash = $hash.ToLowerInvariant()
        } else {
            $hash = Get-FileHashSha256 $abs
        }
        $size = (Get-Item -LiteralPath $abs -Force).Length
        if ($BytesRead -ge 0) { $size = $BytesRead }
        # 复用提示：未变化且已完整读取
        $reuse = $false
        foreach ($r in @($status.read_records)) {
            if ($r.relative_path -ieq $rel -and $r.content_hash -eq $hash -and $r.read_mode -eq 'full') { $reuse = $true; break }
        }
        $bg = Invoke-BudgetGuard @('-Action', 'RecordRead', '-TaskId', ([string]$status.budget_task_id), '-FilePath', $abs, '-ContentSha256', $hash)
        if ($bg.Code -eq 20) {
            $Status = Get-ContextStatus $ContextDir
            $Status.status = 'BLOCKED'
            $Status.last_warning = 'BLOCKED_REPEATED_READ：未变化文件重复全文读取被 Budget Guard 阻断'
            Save-ContextStatus -ContextDir $ContextDir -Status $Status
            Write-Event -ContextDir $ContextDir -ActionName 'RecordRead' -Detail 'BLOCKED_REPEATED_READ'
            Write-Output ('READ|BLOCKED|' + $TaskId)
            exit $EXIT_BLOCKED
        }
        if ($bg.Code -ne 0 -and $bg.Code -ne 10) {
            Exit-Selector $EXIT_INVALID ('BUDGET-GUARD-ERROR:' + $bg.Code)
        }
        $rec = [pscustomobject][ordered]@{
            relative_path = $rel
            content_hash = $hash
            read_mode = $rm
            bytes_read = $size
            read_at = (Get-Date).ToString('o')
            source = if ($Source) { $Source } else { 'executor' }
        }
        $records = @($status.read_records) + $rec
        if ($records.Count -gt 1000) { $records = $records | Select-Object -Last 1000 }
        $Status = Get-ContextStatus $ContextDir
        $Status.read_records = $records
        $Status.read_file_count = $records.Count
        $Status.last_warning = if ($reuse) { 'REUSE-HINT：文件未变化且已完整读取，优先复用' } else { $null }
        if ($bg.Code -eq 10) { $Status.last_warning = 'SOFT_LIMIT_REACHED：Budget Guard 软上限已触发' }
        Save-ContextStatus -ContextDir $ContextDir -Status $Status
        Write-Event -ContextDir $ContextDir -ActionName 'RecordRead' -Detail ($rel + '|' + $rm)
        Write-Output ('READ|OK|' + $TaskId + '|' + $rel + '|' + $rm)
        exit $EXIT_OK
    }

    'Status' {
        $status = Get-ContextStatus $ContextDir
        if ($null -eq $status) { Exit-Selector $EXIT_NOT_INIT 'NOT-INITIALIZED' }
        $plan = $null
        $planPath = Join-Path $ContextDir 'context-plan.json'
        if (Test-Path -LiteralPath $planPath) { $plan = Read-JsonFile -Path $planPath -Required $true }
        $budgetState = Get-BudgetStatus -BudgetTaskId ([string]$status.budget_task_id)
        $budgetStatus = if ($budgetState) { [string]$budgetState.status } else { 'missing' }
        $layers = if ($status.selected_layers) { @($status.selected_layers) -join ',' } else { '' }
        Write-Output ('TaskId=' + $status.task_id)
        Write-Output ('Status=' + $status.status)
        Write-Output ('Profile=' + $status.context_profile)
        Write-Output ('SelectedLayers=' + $layers)
        Write-Output ('SelectedFiles=' + $status.selected_file_count)
        Write-Output ('EstimatedBytes=' + $status.estimated_bytes)
        Write-Output ('ReadFiles=' + $status.read_file_count)
        Write-Output ('ExpansionCount=' + $status.expansion_count)
        $missing = if ($status.missing_information) { @($status.missing_information) -join ';' } else { '' }
        Write-Output ('MissingInformation=' + $missing)
        Write-Output ('BudgetStatus=' + $budgetStatus)
        Write-Output ('LastWarning=' + $(if ($status.last_warning) { [string]$status.last_warning } else { 'none' }))
        Write-Output ('RequiresOwnerReview=' + [bool]$status.requires_owner_review)
        if ($status.closed) { Write-Output ('ClosedAt=' + $status.closed.closed_at) }
        if ($plan) { Write-Output ('PlanStatus=' + $plan.status) }
        exit $EXIT_OK
    }

    'Close' {
        $status = Get-ContextStatus $ContextDir
        if ($null -eq $status) { Exit-Selector $EXIT_NOT_INIT 'NOT-INITIALIZED' }
        if ($status.status -eq 'CLOSED') { Exit-Selector $EXIT_INVALID 'ALREADY-CLOSED' }
        if ($ValidOutcomes -notcontains $Outcome) { Exit-Selector $EXIT_INVALID 'INVALID-OUTCOME' }
        if ([string]::IsNullOrWhiteSpace($Summary)) { Exit-Selector $EXIT_INVALID 'SUMMARY-REQUIRED' }
        $Status = Get-ContextStatus $ContextDir
        $Status.status = 'CLOSED'
        $Status.closed = [ordered]@{
            outcome = $Outcome
            summary = $Summary
            closed_at = (Get-Date).ToString('o')
        }
        Save-ContextStatus -ContextDir $ContextDir -Status $Status
        Write-Event -ContextDir $ContextDir -ActionName 'Close' -Detail $Outcome
        Write-Output ('OK|Close|' + $TaskId)
        exit $EXIT_OK
    }

    default {
        Exit-Selector $EXIT_INVALID ('UNKNOWN-ACTION:' + $Action)
    }
}
