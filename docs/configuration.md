# Configuration

`Plan` and `Start` accept an optional `-ConfigPath` pointing to a JSON file. Copy the example in `config/executor.example.json`. Use schema version `1`, provider `openai` or `deepseek`, and a local model identifier. The file establishes a routing hint. It carries no API connection settings and does not authenticate to a model provider.

Supply the repository’s expected commit with `-ExpectedHead` when handing a task to another person or session. `-ExplicitPaths` accepts project-relative paths. Use `-TargetModules` to describe multi-module work and `-RequireProjectMemory` when the task requires persistent context.

Budget thresholds live in `skills/budget-guard/budget-profiles.json`. To observe an existing session, call the budget engine with its task ID and the installation root.

```powershell
& "$toolRoot\skills\budget-guard\scripts\budget-guard.ps1" -Action Status -TaskId docs-stage-001 -ExecutorRoot $toolRoot
```

Registered host actions and usage are the inputs to budget limits. Cost, currency and usage reporting follow the engine’s configured fields. This candidate does not integrate with provider billing. Model capability declarations are in `registry/models.yaml`. Unsupported or unverified capabilities should remain `unknown`.
