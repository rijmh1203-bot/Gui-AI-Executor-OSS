# Changelog

## 0.7.0-rc.1

- Prepared a portable Windows package based on the existing Gui AI Executor core. Added `Doctor`, `Init`, `Plan`, `Start`, `Handoff` and `Verify` commands.
- Made the planner read-only and fixed the dependency failure for micro tasks with unverified model identity.
- Stopped L4 tasks before capabilities run, validated required component inputs before project memory initialization, and prevented duplicate budgeted task startup in one installation.
- Added project memory initialization through a staged copy, removed local installation defaults, and added a provider-neutral offline example.
- Added bilingual documentation, issue forms, and a Windows CI workflow that verifies a fresh installation from the release ZIP.
- Published the reviewed code under the MIT License.

Earlier internal versions are described in [the project origin note](PROVENANCE.md).
