# Homelab infrastructure constitution

## Core principles

### I. Declared state only
Cluster changes are OpenTofu code applied through `scripts/tg`. Machine-wide devvm changes are edits to `playbooks/devvm.yml`. A manual change is never the final state.

### II. Public repo
A commit holds only what a stranger may read. Credential values live in Vault, and the commit names the path. Facts about people other than Viktor stay out.

### III. Docs move with the system
Every change updates the architecture docs, runbooks and agent docs that describe it, in the same commit.

### IV. Test first
Code with testable behaviour gets its test first. OpenTofu, config and docs are exempt.

### V. Budget outside calls
Calls to someone else's API are counted before a run. A job stops at the first 401, 403 or 429 and reports it.

## Governance

`AGENTS.md` (`CLAUDE.md`) holds everything else. This file changes only when a principle of this repo changes.

**Version**: 1.0.0 | **Ratified**: 2026-12-12 | **Last Amended**: 2026-12-12
