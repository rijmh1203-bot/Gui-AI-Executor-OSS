# Quickstart

Use a trusted project with at least one Git commit. Open PowerShell at the exact repository root. Add `.gui-executor/` and `.gui-executor-init-*/` to your project’s ignore rules if you keep memory local.

```powershell
$gui = 'C:\Tools\Gui-AI-Executor\gui-executor.ps1'
& $gui Doctor
& $gui Plan -TaskId docs-example -Summary 'Fix a text typo' -ExplicitPaths 'README.md'
& $gui Init
```

Review the planned risk level and repository binding. Work through the change with your coding agent. Write the observed result, commands, next step and remaining issues in `.gui-executor/HANDOFF.md`. Read it in the next session with `& $gui Handoff`.

For a task that spans modules, give it a new ID, a specific summary and relevant files. Confirm the preview before starting.

```powershell
$task = @{ TaskId = 'docs-stage-001'; Summary = 'Stage delivery for documentation and testing'; RiskLevel = 'L2'; ExplicitPaths = @('README.md') }
& $gui Plan @task
& $gui Start @task
```

Inspect the resulting runtime records in the tool’s `runtime` directory. Keep usage or tool-event evidence in your actual agent workflow. Use `& $gui Verify` for this tool’s checks and run your project’s tests separately.
