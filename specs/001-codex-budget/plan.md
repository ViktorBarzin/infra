# Implementation Plan: Codex budget

**Branch**: `wizard/codex-budget` | **Date**: 2026-12-12 | **Spec**: [spec.md](./spec.md)

**Input**: Feature specification from `specs/001-codex-budget/spec.md`

## Summary

Record the **Shared Codex account**'s usage and show it. Viktor manages the account by hand; nothing gates a Codex prompt. Two parts:

1. A timer takes a **Reading** from OpenAI's usage endpoint every 30 minutes and appends it to a shared state directory.
2. `homelab codex budget` prints the latest **Reading**, after a fresh one when the last is over 2 minutes old.

From 2026-12-12 to 2026-12-27 a managed Codex `UserPromptSubmit` hook also gated non-Owner prompts against a Reserve for Anca. It was removed at Viktor's request, with its turn records, Overrides and Owner switches.

## Technical Context

**Language/Version**: Go 1.26 (the `homelab` CLI in `cli/`)

**Primary Dependencies**: Go standard library only

**Storage**: JSON-lines files in `/var/lib/codex-budget/` (root:codex-shared, mode 2770): `readings.jsonl` and `stops.jsonl`. Appends are under `flock`.

**Testing**: `cd cli && go test ./...`. The view and reader are tested against a fake endpoint and saved responses. No live call is made in tests.

**Target Platform**: the devvm (Ubuntu, systemd).

**Project Type**: CLI verb, plus devvm config (systemd units)

**Constraints**:
- Never renew the sign-in (reading.no-sign-in-renewal).
- Make no further call after a 401, 403 or 429 (reading.stop-on-refusal).

**Scale/Scope**: 3 devvm users. About 48 timed **Readings** a day. About 4,000 **Readings** in 12 weeks.

## Constitution Check

| Principle | How this plan meets it |
|---|---|
| devvm changes go through Ansible | The systemd units and the state directory are declared in `playbooks/devvm.yml`. |
| No secrets or third-party personal facts in commits | No token values are committed. |
| Docs change with the system | Covered by `docs/architecture/codex-budget.md`, `cli/README.md`, `docs/agents/homelab-cli.md`, and the devvm credential runbook. |
| Test first | The reader and view have tests named after the FR and SC IDs. |

## Project Structure

### Documentation (this feature)

```text
specs/001-codex-budget/
├── spec.md
├── plan.md
├── research.md
├── data-model.md
├── quickstart.md
├── contracts/cli.md
└── checklists/requirements.md
```

### Source code

```text
cli/
├── cmd_codex_budget.go          # verbs: codex budget [--json | --clear-stop], read
├── codex_budget_reading.go      # Reading, Stop, history types; time formatting
├── codex_budget_store.go        # JSONL append/read under flock, retention trim at 12 weeks
├── codex_budget_usage.go        # GET wham/usage; parse; stop on 401/403/429
├── codex_budget_issue.go        # one Forgejo issue per Stop
└── testdata/codex_budget/       # recorded usage responses, scrubbed of ids
playbooks/devvm.yml              # /var/lib/codex-budget, codex-budget-read.{service,timer}, auth.json perms fix
playbooks/files/devvm/           # codex-budget-read.service, .timer; codex-shared-perms.{path,service}
docs/architecture/codex-budget.md
```

**Structure decision**: The code goes into the existing `homelab` CLI. The CLI is already on every user's PATH, and an hourly provisioner job rebuilds it from master.

## Design

| Part | Runs as | Trigger | Does |
|---|---|---|---|
| `codex budget read` | wizard (systemd unit `User=wizard`) | timer every 30 min | Takes a **Reading** and appends it. Files a Forgejo issue for any unfiled **Stop**, using wizard's Forgejo token. |
| `codex budget` | anyone in `codex-shared` | by hand | Prints the usage table. `--clear-stop` clears a **Stop** (admins only). |
| `codex-shared-perms.path` | root | auth.json changes | Restores `chmod 0660`, group `codex-shared` on `auth.json` and `auth.json.lock` (signin.group-readable). |

### Weekly pace proposal for approval

The five-hour window can run out while much of the week remains. A user needs to see both limits before deciding whether to bring useful work forward.

1. Keep `/usage-limits` for current figures. Add a repo skill named `codex-pace` to the existing skill directory and expose it through T3's skill menu. Render the chart in the thread with the built-in HTML tools. No service, scheduled agent or T3 patch is needed.
2. Derive the snapshot from the same history as `homelab codex budget --json`. Keep calculations in the budget code. Include only the current and preceding windows in the skill input. Use the existing reading schedule and freshness rules.
3. Keep the weekly line fixed at the 90% target. Recalculate the suggestion using the [snapshot formula](data-model.md). Show the five-hour figure in its own units.
4. Test each story 2 example first with stored fixtures and a fixed clock. Verify the limited path against the [contract](contracts/cli.md).

The proposal adds no stored state or credentials. Existing infrastructure and test rules still apply.

### Automatic Astra selection proposal for approval

Viktor wants another model family to challenge hard decisions without switching his main thread. A separate launch check protects later work when usage runs ahead.

1. Use Viktor's personal agent instructions to qualify the question and choose a standalone review or council seat. Use the existing T3 delegate interface. Keep other users' defaults and the installed council skill intact.
2. Before dispatch, require the [automatic check](contracts/cli.md) to return open. Compute it from the latest **Reading** and the [Pace block](data-model.md). Refuse automatic dispatch on errors. Explicit requests are never checked.
3. Give each reviewer the question and evidence independently. Use two Opus reviewers and one Astra when eligible, otherwise three Opus. Verify findings after the round. Check again before assigning Astra a separate implementation task. The main agent continues immediately if blocked.
4. Reuse the eligibility calculation in the chart. Test the selection rules with recorded dispatches and a fixed clock before changing personal instructions.

## Complexity Tracking

None.
