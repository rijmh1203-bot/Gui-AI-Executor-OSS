# Architecture

The public CLI checks its prerequisites, runs the existing repository gate and delegates task planning and startup to `scripts/bootstrap-entry.ps1`. The entry checks the declared Git binding before it writes planning output. The planner classifies scope and risk and hands off a single plan to the capability executor. Planning state is temporary. The dispatcher owns memory initialization and the execution of selected components.

| Component | Responsibility |
| --- | --- |
| Repository gate | Exact checkout and Git common-directory binding, optional branch and HEAD guards, worktree ancestry. |
| Bootstrap-Lite | Deterministic classes C0 to C3 plus independent risk escalation to L4. |
| Capability executor | Checks registry dependencies and inputs, reserves a started task ID for budgeted sessions, starts the selected local code, and emits results. |
| Budget Guard | Local action records, counters, limits, checkpoints and reconciliation for cooperating clients. |
| Context Selector | Plans relevant files from explicit paths and the project context index. It rejects disallowed path shapes. |
| Model Router | Local suitability and configuration rules. A recommendation has no automatic switching side effect. |
| Memory Compressor | Draft, review and promotion commands for structured, evidence-backed memory. The public startup only initializes it. |
| Project memory | Per-project templates and editable handoff. |

Capability entries such as development, QA and product acceptance represent workflow records. The actual software changes, build evidence and approvals belong to the caller. The public package supports humans and cooperating agents. OS permissions remain the enforcement boundary around a process that can run commands independently.
