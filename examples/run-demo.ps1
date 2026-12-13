[CmdletBinding()]
param([Parameter(Mandatory)][string]$Directory)

$ErrorActionPreference = 'Stop'
if (Test-Path -LiteralPath $Directory) { throw 'Choose a new directory for the demo project.' }
$project = (New-Item -ItemType Directory -Path $Directory).FullName
$cli = Join-Path (Split-Path -Parent $PSScriptRoot) 'gui-executor.ps1'
$hostExe = (Get-Process -Id $PID).Path
[IO.File]::WriteAllText((Join-Path $project '.gitignore'), ".gui-executor/`n.gui-executor-init-*/`n")
[IO.File]::WriteAllText((Join-Path $project 'note.txt'), "Example project`n")
Push-Location -LiteralPath $project
try {
    & git init -q -b main
    if ($LASTEXITCODE) { throw 'git init failed' }
    & git add -- .gitignore note.txt
    if ($LASTEXITCODE) { throw 'git add failed' }
    & git -c user.email=demo@example.invalid -c 'user.name=Local Demo' commit -qm 'Create example project'
    if ($LASTEXITCODE) { throw 'git commit failed' }
    & $hostExe -NoProfile -File $cli Plan -TaskId demo-plan -Summary 'Fix a text typo' -ExplicitPaths note.txt
    if ($LASTEXITCODE) { throw 'Plan failed' }
    & $hostExe -NoProfile -File $cli Init
    if ($LASTEXITCODE) { throw 'Init failed' }
    [IO.File]::WriteAllText((Join-Path $project '.gui-executor/HANDOFF.md'), "# Example handoff`n`nThe repository was initialized and the task plan reviewed.`n")
    & $hostExe -NoProfile -File $cli Handoff
    if ($LASTEXITCODE) { throw 'Handoff failed' }
    Write-Output 'Demo complete'
} finally { Pop-Location }
