# Run with PowerShell 7.4+ on Windows. No test framework or network is required.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$cli = Join-Path $root 'gui-executor.ps1'
$hostExe = (Get-Process -Id $PID).Path
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('gui-executor-test-' + [guid]::NewGuid().ToString('N'))
$suffix = [guid]::NewGuid().ToString('N').Substring(0, 10)
$started = "stage-$suffix"
$tests = 0

function Assert-Case([bool]$Condition, [string]$Name, [string]$Detail = '') {
    if (-not $Condition) { throw "$Name failed. $Detail" }
    $script:tests++
    Write-Output "PASS $Name"
}

function Invoke-Child([string]$Script, [string[]]$Arguments) {
    $result = @(& $hostExe -NoProfile -NonInteractive -File $Script @Arguments 2>&1)
    return @{ Code = $LASTEXITCODE; Text = ($result -join "`n") }
}

function Read-Result($Result) {
    try { return $Result.Text | ConvertFrom-Json }
    catch { throw ('Expected JSON result. Actual output: ' + $Result.Text) }
}

try {
    $sources = @('scripts', 'skills', 'tests', 'examples') | ForEach-Object {
        Get-ChildItem -LiteralPath (Join-Path $root $_) -Filter '*.ps1' -File -Recurse
    }
    foreach ($file in @($sources) + @(Get-Item -LiteralPath $cli)) {
        $parseErrors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$parseErrors)
        if ($parseErrors.Count) { throw ($file.Name + ' ' + ($parseErrors.Message -join '; ')) }
    }
    Assert-Case $true "PowerShell scripts parse ($(@($sources).Count + 1))"
    $jsonFiles = @('config','skills') | ForEach-Object {
        Get-ChildItem -LiteralPath (Join-Path $root $_) -Filter '*.json' -File -Recurse
    }
    foreach ($file in $jsonFiles) { Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json | Out-Null }
    Assert-Case $true "Configuration and schema JSON parses ($(@($jsonFiles).Count))"

    [void][IO.Directory]::CreateDirectory($fixture)
    $project = Join-Path $fixture 'project with spaces 中文'
    [void][IO.Directory]::CreateDirectory($project)
    [IO.File]::WriteAllText((Join-Path $project 'note.txt'), 'Example project input')
    & git -C $project init -q -b main
    if ($LASTEXITCODE) { throw 'Fixture git init failed.' }
    & git -C $project add note.txt
    if ($LASTEXITCODE) { throw 'Fixture git add failed.' }
    & git -C $project -c user.email=fixture@example.invalid -c 'user.name=Test Fixture' commit -qm 'Add fixture'
    if ($LASTEXITCODE) { throw 'Fixture git commit failed.' }

    $doctor = Invoke-Child $cli @('Doctor')
    Assert-Case ($doctor.Code -eq 0 -and (Read-Result $doctor).git_available) 'Doctor from outside the project' $doctor.Text
    $mismatch = Invoke-Child $cli @('Init', '-ProjectPath', $project)
    Assert-Case ($mismatch.Code -eq 2 -and $mismatch.Text -match 'CURRENT_DIRECTORY_MISMATCH|Repository binding failed') 'Wrong repository refused' $mismatch.Text

    Push-Location -LiteralPath $project
    try {
        $arguments = @('-TaskId', "plan-$suffix", '-Summary', 'Fix a text typo', '-ExplicitPaths', 'note.txt')
        $plan = Invoke-Child $cli (@('Plan') + $arguments)
        $planJson = Read-Result $plan
        Assert-Case ($plan.Code -eq 0 -and $planJson.complexity_level -eq 'C0' -and $planJson.status -eq 'DRY_RUN') 'Unverified micro task can plan without dependency conflict' $plan.Text
        $memory = Join-Path $project '.gui-executor'
        Assert-Case (-not (Test-Path -LiteralPath $memory)) 'Micro plan has no project writes'
        $stageArgs = @('-TaskId', $started, '-Summary', 'Complete application architecture change', '-RiskLevel', 'L3_STAGE', '-ExplicitPaths', 'note.txt')
        $stagePlan = Invoke-Child $cli (@('Plan') + $stageArgs)
        Assert-Case ($stagePlan.Code -eq 0 -and (Read-Result $stagePlan).complexity_level -eq 'C3' -and -not (Test-Path -LiteralPath $memory)) 'C3 plan is read-only' $stagePlan.Text
        $strict = Invoke-Child $cli @('Start', '-TaskId', "strict-$suffix", '-Summary', 'Update production config')
        $strictJson = Read-Result $strict
        Assert-Case ($strict.Code -eq 10 -and $strictJson.status -eq 'OWNER_ACTION_REQUIRED' -and $strictJson.executed_capabilities.Count -eq 0 -and -not (Test-Path -LiteralPath $memory)) 'L4 stops before any capability or memory write' $strict.Text
        $bad = Join-Path $fixture 'invalid.json'
        [IO.File]::WriteAllText($bad, '{invalid')
        $badResult = Invoke-Child $cli (@('Start', '-ConfigPath', $bad) + $stageArgs)
        Assert-Case ($badResult.Code -eq 2 -and $badResult.Text -match 'schema version 1' -and -not (Test-Path -LiteralPath $memory)) 'Invalid configuration fails before state changes' $badResult.Text
        $traversal = Invoke-Child $cli @('Plan', '-TaskId', "path-$suffix", '-Summary', 'Fix text', '-ExplicitPaths', '../outside.txt')
        Assert-Case ($traversal.Code -eq 2 -and $traversal.Text -match 'traversal') 'Path traversal refused' $traversal.Text
        $stale = Invoke-Child $cli (@('Plan', '-ExpectedHead', ('0' * 40)) + $arguments)
        Assert-Case ($stale.Code -eq 2 -and $stale.Text -match 'SOURCE_HEAD_MISMATCH') 'Stale expected HEAD refused' $stale.Text
        $priorGitDir = $env:GIT_DIR
        try {
            $env:GIT_DIR = Join-Path $project '.git'
            $alternate = Invoke-Child $cli (@('Plan') + $arguments)
        } finally { $env:GIT_DIR = $priorGitDir }
        Assert-Case ($alternate.Code -eq 2 -and $alternate.Text -match 'GIT_ENVIRONMENT_OVERRIDE_PRESENT') 'Alternate Git directory refused' $alternate.Text

        $missingInputs = Join-Path $root 'scripts/bootstrap-entry.ps1'
        $missing = Invoke-Child $missingInputs (@('-ProjectPath', $project, '-ExpectedProjectRoot', $project, '-ExpectedGitRoot', $project, '-TaskSummary', 'Complete application architecture change', '-TaskId', "missing-$suffix", '-RiskLevel', 'L3_STAGE'))
        Assert-Case ($missing.Code -eq 1 -and (Read-Result $missing).failure_code -match '^CAPABILITY_INPUT_MISSING' -and -not (Test-Path -LiteralPath $memory)) 'Missing capability contract fails before memory initialization' $missing.Text
        $start = Invoke-Child $cli (@('Start', '-ConfigPath', (Join-Path $root 'config/executor.example.json')) + $stageArgs)
        $startJson = Read-Result $start
        $actual = $startJson.executed_capabilities
        Assert-Case ($start.Code -eq 0 -and $startJson.status -eq 'SUCCEEDED' -and $startJson.project_memory_initialized -and
            'budget-guard' -in $actual -and 'context-selector' -in $actual -and 'model-router' -in $actual -and 'memory-compressor' -in $actual) 'C3 executes four shared components in a Unicode space path' $start.Text
        foreach ($state in @("budget/$started/state.json", "context/$started/context-plan.json", "router/$started/route-status.json", "memory/$started/memory-status.json")) {
            Assert-Case (Test-Path -LiteralPath (Join-Path $root "runtime/$state") -PathType Leaf) "State written for $($state.Split('/')[0])"
        }
        $guard = Join-Path $root 'skills/budget-guard/scripts/budget-guard.ps1'
        $baseArgs = @('-TaskId', $started, '-ExecutorRoot', $root)
        $cycle = Invoke-Child $guard (@('-Action', 'RecordCycle') + $baseArgs)
        $state = Get-Content -LiteralPath (Join-Path $root "runtime/budget/$started/state.json") -Raw | ConvertFrom-Json
        Assert-Case ($cycle.Code -eq 0 -and $state.counters.logical_cycle_count -eq 1) 'Budget action survives a process restart' $cycle.Text
        $duplicate = Invoke-Child $cli (@('Start') + $stageArgs)
        Assert-Case ($duplicate.Code -eq 1 -and (Read-Result $duplicate).failure_code -eq 'TASK_ID_ALREADY_STARTED') 'Repeat task ID refused' $duplicate.Text
        $handoff = Join-Path $memory 'HANDOFF.md'
        [IO.File]::WriteAllText($handoff, '# Verified fixture handoff')
        $init = Invoke-Child $cli @('Init')
        Assert-Case ($init.Code -eq 0 -and [IO.File]::ReadAllText($handoff) -eq '# Verified fixture handoff') 'Repeated Init preserves edited project memory' $init.Text
        $handoffResult = Invoke-Child $cli @('Handoff')
        Assert-Case ($handoffResult.Code -eq 0 -and $handoffResult.Text -match 'Verified fixture handoff') 'Next session can read the handoff' $handoffResult.Text
    } finally { Pop-Location }

    $demo = Invoke-Child (Join-Path $root 'examples/run-demo.ps1') @('-Directory', (Join-Path $fixture 'demo copy'))
    Assert-Case ($demo.Code -eq 0 -and $demo.Text -match 'Demo complete') 'Standalone example runs end to end' $demo.Text
    Write-Output "PASS $tests verification checks"
    exit 0
} finally {
    if ($started -match '^stage-[0-9a-f]{10}$') {
        $runtime = [IO.Path]::GetFullPath((Join-Path $root 'runtime')).TrimEnd('\') + '\'
        foreach ($kind in @('budget', 'context', 'router', 'memory', 'starts')) {
            $itemName = if ($kind -eq 'starts') { "$started.started" } else { $started }
            $statePath = [IO.Path]::GetFullPath((Join-Path $runtime "$kind/$itemName"))
            if ($statePath.StartsWith($runtime, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $statePath)) {
                $item = Get-Item -LiteralPath $statePath -Force
                $parentItem = Get-Item -LiteralPath $item.PSParentPath -Force
                $runtimeItem = Get-Item -LiteralPath $runtime -Force
                if (-not (($item.Attributes -bor $parentItem.Attributes -bor $runtimeItem.Attributes) -band [IO.FileAttributes]::ReparsePoint)) {
                    Remove-Item -LiteralPath $statePath -Recurse -Force
                }
            }
        }
    }
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
    if ([IO.Path]::GetDirectoryName($fixture).TrimEnd('\') -eq $tempRoot -and (Test-Path -LiteralPath $fixture)) {
        Remove-Item -LiteralPath $fixture -Recurse -Force
    }
}
