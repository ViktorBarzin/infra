# Codex budget

Codex on the devvm, in the CLI and in T3, signs in with one ChatGPT Plus login: the **Shared Codex account**. It is Anca's account, so she is the **Owner**. Every other devvm user is a **Borrower**: wizard and emo today, and any new user by default. The Codex budget lets Borrowers use the account up to a limit that moves with the live usage, so that Anca always has capacity when she needs it.

The parts:

- A reader: `codex-budget-read.timer` runs `homelab codex budget read` as wizard every 30 minutes. It takes a **Reading** of both **Usage windows** from OpenAI and appends it to the state directory.
- Two managed Codex hooks in `/etc/codex/hooks.json`, the system layer. Before each prompt, `homelab codex budget gate` decides whether the prompt may run. When a turn ends, `homelab codex budget turn-end` records it.
- One pure decision in the CLI. It reads the stored Readings, turns, Overrides, Stops and Owner switches, and returns "open" or "closed: reason until time".
- `codex-shared-perms.path`, a root unit that keeps the sign-in file readable by the whole `codex-shared` group.

Terms in bold are from `GLOSSARY.md`, "Borrowing Anca's Codex account". The behaviour is specified in `specs/001-codex-budget/spec.md`, and the requirement IDs below are from that file.

## Background

Before the budget, any devvm user could run Codex on the account until OpenAI refused it. The account has two **Usage windows**: one of 5 hours and one of 7 days. Each has a percent used and a reset time, and the total includes Anca's use on her laptop. When Borrowers used up a window, Anca could not use her own account until it reset.

Anca uses the account rarely, so most of it was idle. The budget lets Borrowers use that idle part and keeps a **Reserve** for her.

## The rules

| Term | Rule |
|---|---|
| **Reserve** | The part of a window kept free for the Owner. 5h window: 30% at all times. Weekly window: falls in a straight line from the starting Reserve at the start of the window to 10% at reset. |
| Starting Reserve | 50% until there are 28 days of Readings. After that, the Owner's highest attributed use in a complete week plus 10 points, at least 20% and at most 90%. |
| **Allowance** | 100 minus the Reserve. All Borrowers share one Allowance. |
| **Yield** | A rise of at least 1 point between two Readings, with no Borrower turn in that span or in the 5 minutes before it, is the Owner's use. Borrowers then may not start a turn until the 5h window in the later Reading resets. |
| **Override** | `homelab codex budget --override [D]` lets Borrowers past the Allowance for D: 2 hours by default, 4 hours at most. The Ceiling and any Yield still apply. |
| **Ceiling** | 90% weekly or 80% 5h. Borrowers stop there even during an Override. |
| **Owner away** | Set on Anca's word with `homelab codex budget --owner-away`. Each window's Reserve becomes 100 minus its Ceiling, so Borrowers may use up to 90% weekly and 80% 5h. The Yield, a Stop and a stale Reading still refuse. `--owner-back` restores the rules above. With no switch on record, the Owner is present. |

Example: with the weekly window 58% used and 6 days to reset, the weekly Reserve is 10 + 40 × 6/7, about 44%. The Allowance is about 56%, so a Borrower prompt is refused. In the last hour of a quiet week the Reserve is close to 10%, so Borrowers may use up to 89% of the week.

The gate checks the rules in this order, and the first one that matches closes the gate:

1. A **Stop** is not cleared, or no Reading is under 30 minutes old.
2. OpenAI reports a limit as reached.
3. A window is at or over the Ceiling.
4. A Yield is in force.
5. A window is at or over the Allowance. An active Override skips this rule.
6. Otherwise the gate is open.

The gate tells the windows apart by `limit_window_seconds`: 18,000 is the 5h window and 604,800 is the weekly window. It does not use the response's primary and secondary positions, because from July to August 2026 the account had only the weekly window. When the response has only one window, the gate skips the 5h rules, and a Yield lasts 5 hours from the Reading that showed the rise.

```mermaid
flowchart LR
  T["codex-budget-read.timer<br/>every 30 min, as wizard"] -->|"GET wham/usage"| O["OpenAI usage endpoint"]
  T --> S[("/var/lib/codex-budget<br/>readings, turns,<br/>overrides, stops")]
  P["Borrower prompt<br/>Codex CLI or T3"] --> G["UserPromptSubmit hook<br/>homelab codex budget gate"]
  G -->|"Reading over 2 min old"| O
  G --> S
  G -->|"{} or continue:false"| P
  E["Stop and SubagentStop hooks<br/>homelab codex budget turn-end"] --> S
  V["homelab codex budget"] --> S
```

## Parts

| Part | Runs as | Trigger | Does |
|---|---|---|---|
| `codex-budget-read.service` and `.timer` | wizard, group `codex-shared` | every 30 min, `RandomizedDelaySec=60` | `homelab codex budget read`: takes a Reading, files one Forgejo issue per unfiled Stop, trims records older than 12 weeks |
| `UserPromptSubmit` hook | the user who sent the prompt | each prompt | `homelab codex budget gate`: returns at once for the Owner; for a Borrower, takes a Reading if the last one is over 2 minutes old, records the turn start and prints the verdict |
| `Stop` and `SubagentStop` hooks | the user who sent the prompt | each turn or subagent end | `homelab codex budget turn-end`: records the end |
| `/var/lib/codex-budget` | root:codex-shared, mode 2770 | | The state directory. Every hook writes here as its own user |
| `codex-shared-perms.path` and `.service` | root | `/opt/codex-shared/auth.json` changes | Puts group `codex-shared` and mode 0660 back on `auth.json` and `auth.json.lock` (signin.group-readable) |

The units are in `playbooks/files/devvm/` and are declared in `playbooks/devvm.yml`. The hooks are entries of `scripts/workstation/agent-hooks/hooks.json`, the one hook list of Claude Code, Pi and Codex (`docs/architecture/multi-tenancy.md`, "Agent hooks"). `agent-hooks/render.py` renders them into `agent-hooks/rendered/codex-hooks.json`, committed, and the playbook installs it as `/etc/codex/hooks.json` after it creates the state directory; `/etc/codex/requirements.toml` holds the org policy and pins `[features] hooks = true`, so a user cannot turn the hooks off. With `devvm_managed_dropins: false` the hooks are `[[hooks.*]]` tables in `requirements.toml` instead. The same gate and turn-end also run in Pi, from the agent-hooks Pi extension, for sessions on the `openai-codex` provider; Pi has no turn id, so the extension makes one per run and hands it to both. A pi-subagents child on `openai-codex` is gated too, also under a Claude parent: its turn-end runs on SubagentStop (a foreground child loads `pi-subagent-extension.js` from the user's `subagents.defaultSubagentOnlyExtensions`). A refused Pi prompt shows the reason as a notice and as a message in the transcript. The code is `cli/cmd_codex_budget.go` and the `cli/codex_budget_*.go` files.

### The state directory

Each file holds one JSON object per line. Files are created with mode 0660, and every append holds a `flock`. `CODEX_BUDGET_DIR` points the CLI at another directory, for tests.

| File | One line is |
|---|---|
| `readings.jsonl` | A Reading: time, OS user who took it, each window's percent used, length and reset time, and whether a limit is reached |
| `turns.jsonl` | A Borrower turn event: time, user, session and turn ID, `start` or `end` |
| `overrides.jsonl` | An Override: who set it, when, and until when |
| `stops.jsonl` | A Stop: time, user, HTTP status, issue number, and when an admin cleared it |
| `owner.jsonl` | An Owner switch: time, user, and whether the Owner is away |

The Yield and the learned Reserve have no file. The decision derives them from the Readings and turns each time.

### The usage request

The Reader and the gate make the same request that Codex makes for `/status`: `GET https://chatgpt.com/backend-api/wham/usage`, with the access token and account ID from `/opt/codex-shared/auth.json`. They only read that file. They never renew the sign-in (reading.no-sign-in-renewal). If the access token has expired, they skip the Reading. Codex renews the token when a session on the shared sign-in next calls OpenAI. For 30 minutes the gate still lets Borrower prompts through on the last Reading, and those prompts renew the token. After that the gate refuses Borrower prompts before Codex calls OpenAI. Then only the Owner's own use or the admin step in "After the sign-in expires" renews it. The HTTP timeout is 3 seconds, so the gate answers within 2 seconds in normal operation (outcome.gate-fast).

At most 48 timed Readings a day are made, plus at most one for each 2 minutes of Borrower activity (outcome.reading-budget). The Reader runs only on 10.0.10.10. On any other box its `ExecCondition` skips it, so a drill VM made from the same disk does not spend requests on the account.

## The Owner and the hooks

The Owner's devvm user is `ancamilea`. The gate prints `{}` for her before it reads any file or makes any request (gate.owner-exempt). Her use on the devvm and on her laptop shows only as rises in the account total.

The hooks are managed hooks. A user's own Codex config cannot turn them off one by one. `[features] hooks = true` is pinned in the same file, because Codex drops every hook, managed ones too, when a user turns that feature off. They run in the Codex CLI and in T3's `codex app-server`, because T3 starts Codex through the same wrapper and reads the same system layer.

The two sides fail in opposite directions:

- Both hooks have `onFailure = "continue"`. If the `homelab` binary is missing, crashes or times out, Codex runs the prompt. So a fault in the budget never blocks the Owner.
- The gate itself fails closed for Borrowers. On any internal error, such as an unreadable state file, it prints the refusal form with the reason. It always exits 0.

A refusal is `{"continue": false, "stopReason": "Codex budget: ..."}`. T3 shows the reason only for this form. The reason names the rule, the window, its percent used, the limit and when the gate opens again (gate.explains-refusal).

A turn that has started always finishes (gate.every-prompt). Codex does not run the Stop hook when a user interrupts a turn, so a turn without an end record counts as running for at most 2 hours after its start.

## The sign-in file

Every user's `~/.codex/auth.json` is a link to `/opt/codex-shared/auth.json` (see `docs/runbooks/devvm-credentials.md`). Codex 0.177.3 saves a renewed token by writing a temp file with mode 0600 and renaming it over the target of the link. After that, the user whose session renewed the token owns the file, and the rest of the group cannot read it. Codex also opens `/opt/codex-shared/auth.json.lock` read-write on every save and creates it with mode 0600, so a lock file owned by one user blocks every other user's renewal.

`codex-shared-perms.path` watches `auth.json`. Its service sets group `codex-shared` and mode 0660 on both files, and changes nothing when they are already right. A `chmod` to the same mode still triggers the path unit, so an unconditional fix would loop. `stage_shared_auth` in `scripts/t3-provision-users.sh` writes the file only when it is missing, so it does not cover this case.

## Operating it

| Task | Command |
|---|---|
| See the budget | `homelab codex budget` prints each window with its percent used, Reserve, Allowance and reset time, the age of the last Reading, any Yield or Override with its end, and the verdict. `--json` prints the same as JSON |
| Go past the Allowance | `homelab codex budget --override 2h`. The limit is 4h, and a longer value exits 2. The record keeps who set it, when and for how long |
| Take a Reading now | `sudo systemctl start codex-budget-read`, then `homelab codex budget` |
| Clear a Stop (admins) | `homelab codex budget --clear-stop` |
| Anca away or back (admins, or Anca herself) | `homelab codex budget --owner-away` or `--owner-back`. The latest switch wins and is kept whatever its age |
| Check the sign-in file | `stat -c '%U:%G %a' /opt/codex-shared/auth.json /opt/codex-shared/auth.json.lock` prints `<user>:codex-shared 660` for both |
| Check the hooks | `grep -c 'homelab codex budget' /etc/codex/hooks.json` prints `3` (`requirements.toml` in the inline mode) (the gate, and turn-end on Stop and on SubagentStop). After a Borrower's next prompt, `tail -n 1 /var/lib/codex-budget/turns.jsonl` shows a `start` for that user. Do not run the gate by hand as the Owner for this check: it prints `{}` before it reads anything, so it passes when no hook is installed |

Verdict lines look like this:

```text
open
closed: weekly over Allowance until ~Thu 17 Dec 14:00
closed: Yield to Anca until 15:42
closed: no fresh reading (stop: 429 at 12:03, issue #312)
```

### After a Stop

A 401, 403 or 429 from the usage endpoint writes a Stop. After that, no part of the budget makes a request until an admin clears it (reading.stop-on-refusal), and Borrowers are refused with "no fresh reading". The next Reader run files one issue on Forgejo `viktor/infra` with the label `broken` and records its number in the Stop. It uses wizard's Forgejo token from `~/.git-credentials`, the same route as the `file-issue` skill.

To recover:

1. Read the status code in the issue. A 401 or 403 usually means the sign-in is no longer valid. A 429 means OpenAI is limiting requests.
2. For a 401 or 403, check the sign-in: `jq -r .last_refresh /opt/codex-shared/auth.json` prints when Codex last renewed it. A prompt to Codex as a Borrower does not help here, because the gate refuses it while the Stop is in force. If the sign-in is no longer valid, the account needs a new sign-in, and that needs the Owner.
3. For a 429, wait at least an hour.
4. Run `homelab codex budget --clear-stop`, then `sudo systemctl start codex-budget-read`. Check that `homelab codex budget` shows a fresh Reading.
5. Close the issue.

### After the sign-in expires

The access token lives for a limited time. When nobody uses the shared sign-in for longer than that, every Reading is skipped. Once the last Reading is over 30 minutes old, Borrowers are refused. Their prompts cannot renew the token then, because the gate refuses them before Codex calls OpenAI.

To recover:

1. Check the expiry: `homelab codex budget` prints a `Last refresh:` line that says the shared sign-in expired, and when.
2. Renew the sign-in with one Owner prompt, which the gate does not hold: `sudo -iu ancamilea codex exec 'reply ok'`. Codex renews the token when it calls OpenAI.
3. Run `sudo systemctl start codex-budget-read`. Check that `homelab codex budget` shows a fresh Reading.

If step 2 fails with a sign-in error, the refresh token is no longer valid. The account then needs a new sign-in, and that needs the Owner.

## Failure modes

The Loki alert `CodexBudgetReadingsStale` (warning) fires when `codex-budget-read.service` logs no successful Reading for 2 hours. That covers a stopped timer, an expired sign-in and a Stop.

| What fails | What an operator sees | Effect |
|---|---|---|
| The Reader timer stops | `homelab codex budget` shows a Reading age over 30 min while no Borrower works | The gate still takes a Reading before a Borrower prompt when the last one is over 2 min old. Without Borrower prompts, rises go unseen and no Yield starts |
| A Reading fails once | The table shows the failure reason | The gate uses the last Reading while it is under 30 min old, then refuses Borrowers (gate.stale-reading) |
| The access token has expired | `codex budget read` prints "skipped: the shared sign-in expired" and exits 0, so systemd shows no failure. Borrowers are refused with "no fresh reading" | Borrowers stay refused until the Owner uses Codex or an admin renews the sign-in. See "After the sign-in expires" |
| 401, 403 or 429 | A Stop, an issue labelled `broken`, and "closed: no fresh reading (stop: ...)" | Borrowers refused until an admin clears the Stop |
| `auth.json` or its lock is 0600 again | `stat` shows mode 600. Codex for other users says it is not signed in, or fails to save a renewed token | `codex-shared-perms.path` is not running. Run `systemctl status codex-shared-perms.path` |
| The `homelab` binary is broken | Prompts run for everyone, with no turn records | `onFailure = "continue"` lets every prompt through. Borrowers are not gated until the binary is fixed |
| The state directory is not writable | Borrower prompts refused with the error | The gate fails closed for Borrowers. The Owner is not affected |

## After a devvm rebuild

The playbook recreates the state directory, the four units, the wrapper and, after the directory, the hooks in `/etc/codex/hooks.json`: without the directory the gate has nowhere to keep records and would refuse every Borrower prompt. The next daily `t3-provision-users` run (04:30, or a manual `sudo systemctl start t3-provision-users.service`) has `stage_shared_auth` write `auth.json` back from Vault. No step is manual. Check them with the "Check the hooks" row above.

The state directory has no backup of its own. A box built fresh from `stacks/devvm` starts with no Readings, so the starting weekly Reserve is 50% again until 28 days of Readings exist. A box restored from the weekly vzdump image of VM 102 keeps the files as they were at that image.

A drill box must not read the account. The Reader's `ExecCondition` skips it on any address other than 10.0.10.10, and `docs/runbooks/devvm-drill.md` lists it with the other units a drill turns off.

## Offboarding

The state directory is group-owned and has nothing per user. Removing a user from `codex-shared` (`docs/runbooks/offboard-user.md`) also stops their hooks from writing there. Their old turn records age out after 12 weeks.
