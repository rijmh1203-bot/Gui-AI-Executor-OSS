# Troubleshooting and FAQ

| Symptom | What to check |
| --- | --- |
| `Doctor` is nonzero | Use PowerShell 7.4+, verify that Git for Windows is on PATH, and extract all files together into a writable folder. |
| `REPOSITORY_BINDING_MISMATCH` | Run from the exact Git root, confirm the first commit exists, check any expected HEAD and remove alternate Git directory variables from this process if appropriate. |
| Invalid configuration | Compare the file with `config/executor.example.json`. Use only `schema_version`, `provider`, and `model`. |
| `TASK_ID_ALREADY_STARTED` | Use a new ID for a new staged task. Keep the previous runtime records for evidence. |
| `OWNER_ACTION_REQUIRED` | Review the request and risk as the maintainer. The candidate leaves these tasks stopped. |
| PowerShell policy blocks scripts | Follow your organization’s approved execution policy and trusted download process. |
| Memory already exists | `Init` keeps existing contents. Review existing files before asking a second agent to use the handoff. |
| A component failed after starting | Preserve the `runtime` records, then check effective risk, project memory and the failing component before using a fresh task ID. |

**Do I need an API key?** The demo, planner and local governance need no model account or API key.

**Can I use this on a different operating system?** The candidate targets Windows. Its checkout handling and verification currently rely on Windows behavior.

**Do I need a separate server?** No. Installations run from local files and use local project and runtime directories.
