[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateSet('Doctor', 'Init', 'Plan', 'Start', 'Handoff', 'Verify')][string]$Command,
    [string]$ProjectPath = '.',
    [ValidatePattern('^[A-Za-z0-9_-]{1,80}$')][string]$TaskId,
    [string]$Summary,
    [ValidateSet('L1','L2','L3','L3_STAGE','INFRA','L4')][string]$RiskLevel = 'L1',
    [string[]]$ExplicitPaths = @(),
    [string[]]$TargetModules = @(),
    [string]$ConfigPath,
    [string]$ExpectedHead,
    [switch]$RequireProjectMemory
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$version = (Get-Content -LiteralPath (Join-Path $root 'VERSION') -Raw).Trim()
$requiredFiles = @('EXECUTOR_MANIFEST.yaml', 'registry/skills.yaml', 'registry/models.yaml',
    'scripts/bootstrap-entry.ps1', 'templates/project-memory/CONTEXT_INDEX.yaml')
$missing = @($requiredFiles | Where-Object { -not (Test-Path -LiteralPath (Join-Path $root $_) -PathType Leaf) })
$hasGit = $null -ne (Get-Command git.exe -CommandType Application -ErrorAction SilentlyContinue)
$supportedHost = $IsWindows -and $PSVersionTable.PSVersion -ge [version]'7.4'

if ($Command -eq 'Doctor') {
    [ordered]@{
        version = $version; powershell = $PSVersionTable.PSVersion.ToString(); windows = [bool]$IsWindows
        supported_host = [bool]$supportedHost; git_available = $hasGit; missing_files = $missing
    } | ConvertTo-Json
    if (-not $supportedHost -or -not $hasGit -or $missing.Count) { exit 2 }
    exit 0
}

try {
    if (-not $supportedHost -or -not $hasGit -or $missing.Count) { throw 'Run Doctor. Windows, PowerShell 7.4+, Git and all package files are required.' }
    if ($Command -eq 'Verify') {
        & (Join-Path $root 'tests/verify.ps1')
        exit $LASTEXITCODE
    }

    $project = (Resolve-Path -LiteralPath $ProjectPath).ProviderPath
    $binding = & (Join-Path $root 'scripts/repository-binding-gate.ps1') -Stage Source `
        -ExpectedProjectRoot $project -ExpectedGitRoot $project -ExpectedSourceHead $ExpectedHead
    if ($LASTEXITCODE -ne 0) {
        $reason = ($binding | ConvertFrom-Json).reason
        throw "Repository binding failed ($reason). Run from the exact Git project root with at least one commit."
    }
    $head = ($binding | ConvertFrom-Json).source.head

    if ($Command -eq 'Init') {
        & (Join-Path $root 'scripts/initialize-project.ps1') -ProjectPath $project -Automatic -ExpectedProjectRoot $project
        exit $LASTEXITCODE
    }
    if ($Command -eq 'Handoff') {
        $memory = Get-Item -LiteralPath (Join-Path $project '.gui-executor') -Force
        $handoff = Get-Item -LiteralPath (Join-Path $memory.FullName 'HANDOFF.md') -Force
        if (-not $memory.PSIsContainer -or $handoff.PSIsContainer -or
            (($memory.Attributes -bor $handoff.Attributes) -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Invalid project memory or handoff file.'
        }
        Get-Content -LiteralPath $handoff.FullName -Raw -Encoding utf8
        exit 0
    }

    if (-not $TaskId -or [string]::IsNullOrWhiteSpace($Summary)) { throw 'Plan and Start require TaskId and Summary.' }
    foreach ($path in $ExplicitPaths) {
        if ([string]::IsNullOrWhiteSpace($path) -or $path -match '[:*?\[\],\r\n]' -or
            [IO.Path]::IsPathRooted($path) -or '..' -in ($path -split '[/\\]')) {
            throw 'ExplicitPaths must be project-relative file paths without traversal, commas or wildcard characters.'
        }
    }
    $provider = 'openai'
    $model = 'runtime-selected'
    if ($ConfigPath) {
        try { $config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable }
        catch { throw 'Config must be a readable schema version 1 JSON file.' }
        if ($config -isnot [System.Collections.IDictionary] -or $config.schema_version -ne 1 -or
            @($config.Keys | Where-Object { $_ -cnotin @('schema_version','provider','model') }).Count -ne 0 -or
            $config.provider -cnotin @('openai', 'deepseek') -or $config.model -isnot [string] -or
            $config.model -notmatch '^[A-Za-z0-9][A-Za-z0-9_.:/-]{0,119}$') {
            throw 'Config requires schema_version 1, provider openai or deepseek, and a model identifier.'
        }
        $provider = $config.provider
        $model = $config.model
    }

    $entryArguments = @{
        TaskId = $TaskId; TaskSummary = $Summary; ProjectPath = $project; RiskLevel = $RiskLevel
        ExplicitPaths = $ExplicitPaths; TargetModules = $TargetModules; CurrentProvider = $provider; CurrentModel = $model
        RequireProjectMemory = $RequireProjectMemory; BindingStage = 'Source'; ExpectedProjectRoot = $project
        ExpectedGitRoot = $project; ExpectedSourceHead = $head; ExecutorRoot = $root; DryRun = ($Command -eq 'Plan')
    }
    if ($Command -eq 'Start') {
        # A started task owns this ID in this installation. Retries use a new ID.
        $runtime = Join-Path $root 'runtime'
        foreach ($path in @($runtime, (Join-Path $runtime 'budget'), (Join-Path $runtime 'context'),
                           (Join-Path $runtime 'router'), (Join-Path $runtime 'memory'), (Join-Path $runtime 'starts'))) {
            if ((Test-Path -LiteralPath $path) -and ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw 'The installation runtime must use ordinary local directories.'
            }
        }
        $temp = [IO.Path]::GetTempFileName()
        $entryArguments.CapabilityInputsPath = $temp
        $common = @{ TaskId = $TaskId; ProjectPath = $project; ExecutorRoot = $root; RiskLevel = $RiskLevel }
        $inputs = @{
            'budget-guard' = $common + @{ Action = 'Start' }
            'context-selector' = $common + @{ Action = 'InitializeAndBuildPlan'; ExplicitPaths = ($ExplicitPaths -join ','); BudgetTaskId = $TaskId }
            'model-router' = $common + @{
                Action = 'Initialize'; CurrentProvider = $provider; CurrentModel = $model; BudgetTaskId = $TaskId; ContextTaskId = $TaskId
                ContextPlanPath = (Join-Path $runtime "context/$TaskId/context-plan.json")
            }
            'memory-compressor' = $common + @{ Action = 'Initialize'; BudgetTaskId = $TaskId; ContextTaskId = $TaskId }
        }
        try {
            $inputs | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $temp -Encoding utf8
            & (Join-Path $root 'scripts/bootstrap-entry.ps1') @entryArguments
            exit $LASTEXITCODE
        } finally { Remove-Item -LiteralPath $temp -Force }
    }
    & (Join-Path $root 'scripts/bootstrap-entry.ps1') @entryArguments
    exit $LASTEXITCODE
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 2
}
