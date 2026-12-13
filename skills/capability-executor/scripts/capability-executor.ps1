[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$PlanPath,
    [string]$OutputPath = '',
    [string]$RegistryPath = '',
    [string]$ExecutorRoot = '',
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$Utf8NoBom = New-Object Text.UTF8Encoding($false)
$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Definition }
if (-not $ExecutorRoot) { $ExecutorRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $scriptDir)) }
$ExecutorRoot = [IO.Path]::GetFullPath($ExecutorRoot)
if (-not $RegistryPath) { $RegistryPath = Join-Path $ExecutorRoot 'registry\skills.yaml' }

function UtcNow { (Get-Date).ToUniversalTime().ToString('o') }
function Write-Result($Result) {
    $json = $Result | ConvertTo-Json -Depth 20
    if ($OutputPath) {
        $full = [IO.Path]::GetFullPath($OutputPath); $parent = Split-Path -Parent $full
        if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        [IO.File]::WriteAllText($full, $json, $Utf8NoBom)
    }
    Write-Output $json
}
function As-Array($Value) { if ($null -eq $Value) { return @() }; return @($Value) }
function Parse-InlineList([string]$Value) {
    $text = $Value.Trim()
    if ($text -eq '[]' -or -not $text) { return @() }
    if ($text.StartsWith('[') -and $text.EndsWith(']')) { $text = $text.Substring(1, $text.Length - 2) }
    return @($text -split ',' | ForEach-Object { $_.Trim().Trim(@([char]39,[char]34)) } | Where-Object { $_ })
}
function Read-Registry([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw 'REGISTRY_NOT_FOUND' }
    $items = @{}; $current = $null
    foreach ($line in (Get-Content -LiteralPath $Path -Encoding utf8)) {
        if ($line -match '^\s*-\s+skill_id:\s*(.+?)\s*$') {
            $id = $Matches[1].Trim().Trim(@([char]39,[char]34))
            $current = [ordered]@{ id=$id; dependencies=@(); execution_kind=$null; execution_entrypoint=$null; execution_arguments=@(); requires_project_memory=$false; owner_action_required=$false }
            $items[$id] = $current; continue
        }
        if ($null -eq $current) { continue }
        if ($line -match '^\s+dependencies:\s*(.+?)\s*$') { $current.dependencies = Parse-InlineList $Matches[1]; continue }
        if ($line -match '^\s+execution_kind:\s*(.+?)\s*$') { $current.execution_kind = $Matches[1].Trim().Trim(@([char]39,[char]34)); continue }
        if ($line -match '^\s+execution_entrypoint:\s*(.+?)\s*$') { $current.execution_entrypoint = $Matches[1].Trim().Trim(@([char]39,[char]34)); continue }
        if ($line -match '^\s+execution_arguments:\s*(.+?)\s*$') { $current.execution_arguments = Parse-InlineList $Matches[1]; continue }
        if ($line -match '^\s+requires_project_memory:\s*(true|false)\s*$') { $current.requires_project_memory = $Matches[1] -eq 'true'; continue }
        if ($line -match '^\s+owner_action_required:\s*(true|false)\s*$') { $current.owner_action_required = $Matches[1] -eq 'true'; continue }
    }
    return $items
}
function Get-Property($Object, [string]$Name, $Default=$null) {
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $Default }
    return $property.Value
}

$created = UtcNow
$result = [ordered]@{
    schema_version=1; task_id=$null; status='FAILED'; planned_capabilities=@(); executed_capabilities=@(); reused_capabilities=@(); skipped_capabilities=@()
    failed_capability=$null; project_memory_initialized=$false; state_reused=$false; action_count=0; execution_events=@(); evidence_references=@()
    owner_action_required=$false; failure_code=$null; created_at=$created; completed_at=$null
    metrics=[ordered]@{ planned_capability_count=0; executed_capability_count=0; skipped_capability_count=0; reused_capability_count=0; project_memory_initialized=$false; governance_action_count=0 }
}

try {
    if (-not (Test-Path -LiteralPath $PlanPath -PathType Leaf)) { throw 'PLAN_NOT_FOUND' }
    $plan = Get-Content -LiteralPath $PlanPath -Raw -Encoding utf8 | ConvertFrom-Json
    foreach ($required in @('schema_version','task_id','project_path','complexity_level','risk_level','selected_capabilities','skipped_capabilities')) {
        if ($null -eq $plan.PSObject.Properties[$required]) { throw ('INVALID_PLAN_MISSING_' + $required.ToUpperInvariant()) }
    }
    if ([int]$plan.schema_version -ne 1) { throw 'UNSUPPORTED_PLAN_SCHEMA' }
    if ([string]::IsNullOrWhiteSpace([string]$plan.task_id)) { throw 'INVALID_PLAN_EMPTY_TASK_ID' }
    $result.task_id = [string]$plan.task_id
    $selected = @(As-Array $plan.selected_capabilities | ForEach-Object { [string]$_ } | Where-Object { $_ } | Select-Object -Unique)
    $explicitSkipped = @(As-Array $plan.skipped_capabilities | ForEach-Object { [string]$_ })
    $result.planned_capabilities = $selected
    $result.skipped_capabilities = @($explicitSkipped | Select-Object -Unique)
    $result.metrics.planned_capability_count = $selected.Count
    $registry = Read-Registry $RegistryPath
    $ordered = New-Object Collections.ArrayList; $visiting=@{}; $visited=@{}
    function Visit([string]$Id) {
        if ($visited[$Id]) { return }
        if ($visiting[$Id]) { throw ('DEPENDENCY_CYCLE:' + $Id) }
        if (-not $registry.ContainsKey($Id)) { throw ('UNKNOWN_CAPABILITY:' + $Id) }
        $visiting[$Id] = $true
        foreach ($dep in @($registry[$Id].dependencies)) {
            if (-not $dep) { continue }
            if ($dep -eq 'bootstrap-lite') { continue }
            if ($dep -in $explicitSkipped -or $dep -notin $selected) { throw ('DEPENDENCY_CONFLICT:' + $Id + ':' + $dep) }
            Visit $dep
        }
        $visiting.Remove($Id); $visited[$Id]=$true; [void]$ordered.Add($Id)
    }
    foreach ($id in $selected) { Visit $id }

    $projectRoot = [IO.Path]::GetFullPath([string]$plan.project_path).TrimEnd('\')
    if (-not (Test-Path -LiteralPath $projectRoot -PathType Container)) { throw 'PROJECT_PATH_NOT_FOUND' }
    $reuseRequested = [bool](Get-Property $plan 'state_reused' $false)
    $reusable = @(As-Array (Get-Property $plan 'reused_capabilities' @()) | ForEach-Object { [string]$_ })
    if ($reuseRequested -and $reusable.Count -eq 0) { $reusable = @($selected | Where-Object { $_ -in @('runtime-validation','model-router','context-selector') }) }
    $result.state_reused = $reuseRequested -and $reusable.Count -gt 0
    $result.reused_capabilities = @($reusable | Where-Object { $_ -in $selected })

    $memoryNeeded = @($ordered | Where-Object { $registry[$_].requires_project_memory }).Count -gt 0
    $memoryPath = Join-Path $projectRoot '.gui-executor'
    if ($DryRun -or [string]$plan.risk_level -eq 'L4') {
        foreach ($id in $ordered) {
            $item=$registry[$id]
            $result.execution_events += [ordered]@{ capability_id=$id; event=$(if($id -in $result.reused_capabilities){'WOULD_REUSE'}else{'WOULD_EXECUTE'}); implementation=$item.execution_entrypoint; execution_kind=$item.execution_kind; dependency_order=$ordered.IndexOf($id); created_at=(UtcNow) }
            if ($item.owner_action_required) { $result.owner_action_required=$true }
        }
        if ($memoryNeeded -and -not (Test-Path -LiteralPath $memoryPath)) { $result.execution_events += [ordered]@{ capability_id='project-memory'; event='WOULD_INITIALIZE'; implementation='scripts/initialize-project.ps1'; dependency_order=-1; created_at=(UtcNow) } }
        $result.status='DRY_RUN'
    } else {
        if ($memoryNeeded -and (Test-Path -LiteralPath $memoryPath)) {
            $memoryItem = Get-Item -LiteralPath $memoryPath -Force
            $indexItem = Get-Item -LiteralPath (Join-Path $memoryPath 'CONTEXT_INDEX.yaml') -Force
            if (-not $memoryItem.PSIsContainer -or $indexItem.PSIsContainer -or
                ($memoryItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
                ($indexItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'UNSAFE_PROJECT_MEMORY_PATH' }
        }
        $capabilityInputs = Get-Property $plan 'capability_inputs' $null
        foreach ($id in $ordered) {
            $item = $registry[$id]
            if ($item.execution_kind -ne 'powershell' -or $id -in $result.reused_capabilities) { continue }
            if (-not (Test-Path -LiteralPath (Join-Path $ExecutorRoot $item.execution_entrypoint) -PathType Leaf)) {
                throw ('IMPLEMENTATION_NOT_FOUND:' + $id)
            }
            $inputNode = if ($capabilityInputs) { Get-Property $capabilityInputs $id $null } else { $null }
            foreach ($name in $item.execution_arguments) {
                if ($null -eq (Get-Property $inputNode $name $null)) { throw ('CAPABILITY_INPUT_MISSING:' + $id + ':' + $name) }
            }
        }
        if ('budget-guard' -in $ordered) {
            if ($result.task_id -notmatch '^[A-Za-z0-9_-]{1,80}$') { throw 'INVALID_TASK_ID' }
            $starts = Join-Path $ExecutorRoot 'runtime/starts'
            [void][IO.Directory]::CreateDirectory($starts)
            $reservation = Join-Path $starts ($result.task_id + '.started')
            try { $lock = [IO.File]::Open($reservation, 'CreateNew', 'Write', 'None') }
            catch [IO.IOException] {
                if ([IO.File]::Exists($reservation)) { throw 'TASK_ID_ALREADY_STARTED' }
                throw
            }
            $lock.Dispose()
        }
        if ($memoryNeeded -and -not (Test-Path -LiteralPath $memoryPath)) {
            $gitRoot = (& git -C $projectRoot rev-parse --show-toplevel 2>$null | Select-Object -First 1)
            $resolvedGitRoot = if ($gitRoot) { [IO.Path]::GetFullPath([string]$gitRoot).TrimEnd('\') } else { '' }
            if (-not $gitRoot -or -not $resolvedGitRoot.Equals($projectRoot,[StringComparison]::OrdinalIgnoreCase)) { throw ('PROJECT_MEMORY_INITIALIZATION_REFUSED:' + $resolvedGitRoot + ':' + $projectRoot) }
            & (Join-Path $ExecutorRoot 'scripts\initialize-project.ps1') -ProjectPath $projectRoot -Automatic -ExpectedProjectRoot $projectRoot | Out-Null
            if ($LASTEXITCODE -ne 0) { throw 'PROJECT_MEMORY_INITIALIZATION_FAILED' }
            $result.project_memory_initialized=$true
            $result.execution_events += [ordered]@{ capability_id='project-memory'; event='INITIALIZED'; implementation='scripts/initialize-project.ps1'; created_at=(UtcNow) }
        }
        foreach ($id in $ordered) {
            $item=$registry[$id]
            if ($id -in $result.reused_capabilities) { $result.execution_events += [ordered]@{ capability_id=$id; event='REUSED'; implementation=$item.execution_entrypoint; created_at=(UtcNow) }; continue }
            if (-not $item.execution_kind) { throw ('CAPABILITY_NOT_EXECUTABLE:' + $id) }
            if ($item.execution_kind -eq 'record') {
                $result.executed_capabilities += $id
                $result.execution_events += [ordered]@{ capability_id=$id; event='EXECUTED'; implementation='executor:record'; exit_code=0; created_at=(UtcNow) }
            } elseif ($item.execution_kind -eq 'powershell') {
                $entry = [IO.Path]::GetFullPath((Join-Path $ExecutorRoot $item.execution_entrypoint))
                if (-not (Test-Path -LiteralPath $entry -PathType Leaf)) { throw ('IMPLEMENTATION_NOT_FOUND:' + $id) }
                $invokeArgs=@(); $inputNode = if ($capabilityInputs) { Get-Property $capabilityInputs $id $null } else { $null }
                foreach ($name in @($item.execution_arguments)) {
                    $value = if ($inputNode) { Get-Property $inputNode $name $null } else { $null }
                    if ($null -eq $value) { throw ('CAPABILITY_INPUT_MISSING:' + $id + ':' + $name) }
                    $invokeArgs += ('-' + $name); $invokeArgs += [string]$value
                }
                $hostExecutable = (Get-Process -Id $PID).Path
                & $hostExecutable -NoProfile -NonInteractive -File $entry @invokeArgs | Out-Null
                $code = $LASTEXITCODE
                if ($code -ne 0) { $result.failed_capability=$id; $result.failure_code='CAPABILITY_EXECUTION_FAILED'; throw ('CAPABILITY_FAILURE:' + $id + ':' + $code) }
                $result.executed_capabilities += $id
                $result.execution_events += [ordered]@{ capability_id=$id; event='EXECUTED'; implementation=$item.execution_entrypoint; exit_code=$code; created_at=(UtcNow) }
            } else { throw ('UNKNOWN_EXECUTION_KIND:' + $id) }
            if ($item.owner_action_required) { $result.owner_action_required=$true }
        }
        $result.status='SUCCEEDED'
    }
} catch {
    $message=$_.Exception.Message
    if (-not $result.failure_code) {
        if ($message -like 'DEPENDENCY_CONFLICT:*') { $result.failure_code='DEPENDENCY_CONFLICT' }
        elseif ($message -like 'DEPENDENCY_CYCLE:*' -or $message -like 'INVALID_PLAN*' -or $message -like 'UNKNOWN_CAPABILITY:*') { $result.failure_code='PLAN_CONFLICT' }
        elseif ($message -like 'CAPABILITY_FAILURE:*') { $result.failure_code='CAPABILITY_EXECUTION_FAILED' }
        else { $result.failure_code=$message }
    }
    if ($result.failure_code -in @('PLAN_CONFLICT','DEPENDENCY_CONFLICT') -or [string](Get-Property $plan 'risk_level' '') -eq 'L4') { $result.owner_action_required=$true }
    $result.execution_events += [ordered]@{ capability_id=$result.failed_capability; event='FAILED'; failure_code=$result.failure_code; diagnostic=$message; created_at=(UtcNow) }
}
$result.action_count=@($result.executed_capabilities).Count
$result.metrics.executed_capability_count=@($result.executed_capabilities).Count
$result.metrics.skipped_capability_count=@($result.skipped_capabilities).Count
$result.metrics.reused_capability_count=@($result.reused_capabilities).Count
$result.metrics.project_memory_initialized=[bool]$result.project_memory_initialized
$result.metrics.governance_action_count=$result.action_count + $(if($result.project_memory_initialized){1}else{0})
$result.completed_at=UtcNow
Write-Result $result
if ($result.status -eq 'FAILED') { exit 1 }
exit 0
