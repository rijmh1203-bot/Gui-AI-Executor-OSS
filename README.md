# Gui AI Executor

<img src="docs/mark.svg" alt="Gui AI Executor terminal mark" width="72" height="72">

**Local-first execution governance for AI coding agents on Windows.**

[![Windows verification](https://github.com/rijmh1203-bot/Gui-AI-Executor-OSS/actions/workflows/windows.yml/badge.svg?branch=main)](https://github.com/rijmh1203-bot/Gui-AI-Executor-OSS/actions/workflows/windows.yml) · [MIT License](LICENSE) · [Download v0.7.0-rc.1](https://github.com/rijmh1203-bot/Gui-AI-Executor-OSS/releases/download/v0.7.0-rc.1/Gui-AI-Executor-OSS-0.7.0-rc.1.zip)

Gui AI Executor helps you bind an agent task to the intended Git checkout, inspect which safeguards the task needs, and hand off project context between sessions. It runs alongside an existing coding agent. You can run the demo offline with Windows, PowerShell 7.4 or newer, and Git for Windows.

[简体中文](README.zh-CN.md) · [Install](docs/install.md) · [Quickstart](docs/quickstart.md) · [Configuration](docs/configuration.md) · [Architecture](docs/architecture.md) · [Troubleshooting](docs/troubleshooting.md)

## Try the complete workflow

Download the ZIP and checksum from the [v0.7.0-rc.1 release](https://github.com/rijmh1203-bot/Gui-AI-Executor-OSS/releases/tag/v0.7.0-rc.1). [Verify and extract them](docs/install.md) into a writable folder. From the extracted tool folder, use PowerShell 7.

```powershell
.\gui-executor.ps1 Doctor
.\examples\run-demo.ps1 -Directory (Join-Path $env:TEMP 'gui-executor-demo')
```

The example creates a small Git repository, previews a plan for a text edit, initializes local project memory, then reads a handoff from a new PowerShell process. Choose a fresh demo directory for each run. See the [recorded terminal output](docs/demo-output.md).

## What the tool does

| Capability | Behavior in this release |
| --- | --- |
| Repository binding | Checks the intended Git root and optional expected commit. The lower-level interface also validates a linked worktree against repository identity and baseline ancestry. |
| Task planning | Classifies the task and selects capabilities. `Plan` leaves project and installation state untouched. |
| Project memory and handoff | Initializes `.gui-executor` once and reads the editable handoff document across sessions. |
| Budget and context | Initializes a local budget ledger and creates a bounded context plan for staged or full tasks. Usage and cost require explicit inputs. Agent actions must be registered by the caller. |
| Model routing and memory compression | Initializes the supplied local engines for full tasks. Routing is advisory and model identity is caller-provided. Memory promotion requires explicit evidence and an explicit call to the lower-level engine. |
| High-risk work | Stops L4 requests for human review before running capabilities or initializing memory. |
| Verification | `Verify` runs syntax and JSON checks plus an offline Windows integration suite. In a task plan, QA and handoff entries are records for the caller to fulfill. |

```mermaid
flowchart LR
  A[Task and Git root] --> B[Repository binding]
  B --> C[Bootstrap-Lite planner]
  C --> D[Capability executor]
  D -->|Plan| E[JSON preview]
  D -->|Start| F[Local state and selected capabilities]
  D -->|L4| G[Human review]
```

## Status and limits

`0.7.0-rc.1` is the first public prerelease. The tool prepares and records governance. Your coding agent still performs code changes, provider API calls and project-specific tests. The tool has no telemetry, hosted service, or credential setup. An installation's state stays under `runtime/` and project notes stay under `.gui-executor/`. Use the tool only with trusted local checkouts and configuration. The project is seeking feedback from Windows users who switch between coding sessions, repositories or worktrees.

Run `.\gui-executor.ps1 Verify` for the current machine. GitHub Actions also builds the release ZIP, installs it into a fresh path on a Windows runner and runs the verification and linked-worktree suites from that installation. The documented support target is Windows with PowerShell 7.4+ and Git for Windows. See [the verification workflow](.github/workflows/windows.yml), [the roadmap](ROADMAP.md), [release changes](CHANGELOG.md), and [project origin](PROVENANCE.md).

## Contribute

Use the GitHub issue forms for reproducible failures, feedback from actual trials, and feature requests. Follow the [contribution guide](CONTRIBUTING.md), [community rules](CODE_OF_CONDUCT.md), and [security reporting instructions](SECURITY.md).
