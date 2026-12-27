# Implementation Plan: Codex budget

**Branch**: `wizard/codex-budget` | **Date**: 2026-12-12 | **Spec**: [spec.md](./spec.md)

**Input**: Feature specification from `specs/001-codex-budget/spec.md`

## Summary

A gate stops **Borrower** prompts that would eat into the **Owner**'s **Reserve** on the **Shared Codex account**. Three parts:

1. A timer takes a **Reading** from OpenAI's usage endpoint every 30 minutes and appends it to a shared state directory.
2. A machine-wide Codex `UserPromptSubmit` hook asks `homelab codex budget gate` before each prompt. A `Stop` hook records when a turn ends.
3. One pure function decides "open" or "closed: reason until time" from the stored **Readings**, **Borrower turns** and **Overrides**. The **Yield** and the learned **Reserve** are derived from that history at decision time, so they need no state of their own.

## Technical Context

**Language/Version**: Go 1.26 (the `homelab` CLI in `cli/`)

**Primary Dependencies**: Go standard library only

**Storage**: JSON-lines files in `/var/lib/codex-budget/` (root:codex-shared, mode 2770): `readings.jsonl`, `turns.jsonl`, `overrides.jsonl`, `stops.jsonl`, `owner.jsonl`. Appends are under `flock`.

**Testing**: `cd cli && go test ./...`. The decision function is tested from recorded **Readings**, and the endpoint client against saved responses. No live call is made in tests.

**Target Platform**: the devvm (Ubuntu, systemd). Codex 0.177.3, both as the CLI and as T3's `codex app-server`.

**Project Type**: CLI verb, plus devvm config (systemd units and Codex requirements)

**Performance Goals**: The gate decides in under 2 s, with a fresh **Reading** (outcome.gate-fast).

**Constraints**:
- Never renew the sign-in (reading.no-sign-in-renewal).
- Make no further call after a 401, 403 or 429 (reading.stop-on-refusal).
- The hook stops a prompt with `{"continue":false,"stopReason":...}`, because T3 shows only a "stopped" hook result to the user.

**Scale/Scope**: 3 devvm users. About 48 timed **Readings** a day. About 4,000 **Readings** in 12 weeks.

## Constitution Check

| Principle | How this plan meets it |
|---|---|
| devvm changes go through Ansible | The systemd units and the state directory are declared in `playbooks/devvm.yml`. The hooks go into `/etc/codex/hooks.json`, rendered from `scripts/workstation/agent-hooks/hooks.json` and installed by the playbook; `requirements.toml` pins `features.hooks` (2026-12-19; until then `sync_codex_requirements` in `scripts/t3-provision-users.sh` wrote them into `requirements.toml`). |
| No secrets or third-party personal facts in commits | No token values are committed. Anca's email is removed from `stacks/openclaw/main.tf`. |
| Docs change with the system | Covered by `docs/architecture/codex-budget.md`, `cli/README.md`, `docs/agents/homelab-cli.md`, and the devvm credential runbook. |
| Test first | The decision function and the reader get tests first, named after the FR and SC IDs. |

The plan passes the gate both before and after design.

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
├── cmd_codex_budget.go          # verbs: codex budget [--override D | --clear-stop | --json], read, gate, turn-end
├── codex_budget_decide.go       # pure: Decide(history, now, cfg) -> Verdict; reserve curve; Yield; learned Reserve
├── codex_budget_decide_test.go  # acceptance scenarios by FR/SC ID
├── codex_budget_store.go        # JSONL append/read under flock, retention trim at 12 weeks
├── codex_budget_store_test.go
├── codex_budget_usage.go        # GET wham/usage; parse; stop on 401/403/429
├── codex_budget_usage_test.go   # saved responses in testdata/
└── testdata/codex_budget/       # recorded usage responses, scrubbed of ids
playbooks/devvm.yml              # /var/lib/codex-budget, codex-budget-read.{service,timer}, auth.json perms fix
playbooks/files/devvm/           # codex-budget-read.service, .timer; codex-shared-perms.{path,service}
scripts/workstation/agent-hooks/ # hooks.json entries; render.py writes rendered/codex-hooks.json
docs/architecture/codex-budget.md
stacks/openclaw/main.tf          # drop the account email from a comment
```

**Structure decision**: The code goes into the existing `homelab` CLI. The CLI is already on every user's PATH, and an hourly provisioner job rebuilds it from master. A separate binary would need its own build and deploy path.

## Design

| Part | Runs as | Trigger | Does |
|---|---|---|---|
| `codex budget read` | wizard (systemd unit `User=wizard`) | timer every 30 min | Takes a **Reading** and appends it. Files a Forgejo issue for any unfiled **Stop**, using wizard's Forgejo token. |
| `codex budget gate` | the prompting user | `UserPromptSubmit` hook, `timeout=10`, `onFailure="continue"` | The **Owner** passes at once. A crashed or missing gate lets the prompt run, so it never blocks the **Owner**; the gate itself refuses **Borrowers** on any internal error. Otherwise it takes a **Reading** if the last one is more than 2 min old, records the turn start, and prints the verdict JSON. |
| `codex budget turn-end` | the prompting user | `Stop` and `SubagentStop` hooks, `timeout=10`, `onFailure="continue"` | Records the turn or subagent end. |
| `codex budget` | anyone | by hand | Prints the budget table. `--override 2h` writes an **Override**, `--clear-stop` clears a **Stop** (admins only), and `--owner-away` / `--owner-back` switch the **Owner** away or back (admins or the **Owner**). |
| `codex-shared-perms.path` | root | auth.json changes | Restores `chmod 0660`, group `codex-shared` on `auth.json` and `auth.json.lock` (signin.group-readable). |

The **Yield** test (yield.owner-activity) runs over consecutive **Readings** inside the current 5h window. A rise counts unless a **Borrower turn** overlaps the span from 5 minutes before the earlier **Reading** to the later one. A turn that has no end record counts as running for at most 2 hours.

### Weekly pace proposal for approval

The five-hour window can run out while much of the week remains. A Borrower needs to see both limits before deciding whether to bring useful work forward.

1. Keep `/usage-limits` for current figures. Add a repo skill named `codex-pace` to the existing skill directory and expose it through T3's skill menu. Render the chart in the thread with the built-in HTML tools. No service, scheduled agent or T3 patch is needed.
2. Derive the snapshot from the same history and verdict as `homelab codex budget --json`. Keep calculations in the budget code. Include only the current and preceding windows in the skill input. Use the existing reading schedule and freshness rules.
3. Keep the weekly line fixed. Recalculate the suggestion from today's Allowance using the [snapshot formula](data-model.md). Show the five-hour figure in its own units.
4. Extend the existing refusal formatter without changing gate order. Test each story 7 example first with stored fixtures and a fixed clock. Verify open and closed paths against the [contract](contracts/cli.md).

The proposal adds no stored state or credentials. Existing infrastructure and test rules still apply.

### Automatic Astra selection proposal for approval

Viktor wants another model family to challenge hard decisions without switching his main thread. A separate launch check protects later work when usage runs ahead.

1. Use Viktor's personal agent instructions to qualify the question and choose a standalone review or council seat. Use the existing T3 delegate interface. Keep other users' defaults and the installed council skill intact.
2. Before dispatch, require the [automatic check](contracts/cli.md) to return open. Compute it from the ordinary verdict and the [Pace block](data-model.md). Refuse automatic dispatch on errors. Keep the existing Codex prompt hook for ordinary access.
3. Give each reviewer the question and evidence independently. Use two Opus reviewers and one Astra when eligible, otherwise three Opus. Verify findings after the round. Check again before assigning Astra a separate implementation task. The main agent continues immediately if blocked.
4. Reuse the eligibility calculation in the chart. Test the selection rules with recorded dispatches and a fixed clock before changing personal instructions.

## Complexity Tracking

None.
