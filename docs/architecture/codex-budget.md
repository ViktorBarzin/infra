# Codex budget

Codex on the devvm, in the CLI and in T3, signs in with one ChatGPT Plus login: the **Shared Codex account**. It is Anca's account, and wizard and emo use it too. The Codex budget records how much of the account is used, so people can see it and plan around it. It does not gate Codex: since 2026-12-27 Viktor manages the account by hand.

The parts:

- A reader: `codex-budget-read.timer` runs `homelab codex budget read` as wizard every 30 minutes. It takes a **Reading** of both **Usage windows** from OpenAI and appends it to the state directory.
- A view: `homelab codex budget` prints the latest Reading, after a fresh one when the last is over 2 minutes old.
- `codex-shared-perms.path`, a root unit that keeps the sign-in file readable by the whole `codex-shared` group.

Terms in bold are from `GLOSSARY.md`, "Anca's shared Codex account". The behaviour is specified in `specs/001-codex-budget/spec.md`, and the requirement IDs below are from that file.

## Background

The account has two **Usage windows**: one of 5 hours and one of 7 days. Each has a percent used and a reset time, and the total includes Anca's use on her laptop. When one devvm user uses up a window, nobody can use the account until it resets.

From 2026-12-12 to 2026-12-27 a managed `UserPromptSubmit` hook gated every non-Owner Codex prompt against a Reserve kept for Anca, with a Yield, Overrides and an away switch. Viktor removed it on 2026-12-27 and manages the account by hand. The Readings stay: they show the usage and feed the burndown in `specs/001-codex-budget`.

```mermaid
flowchart LR
  T["codex-budget-read.timer<br/>every 30 min, as wizard"] -->|"GET wham/usage"| O["OpenAI usage endpoint"]
  T --> S[("/var/lib/codex-budget<br/>readings, stops")]
  V["homelab codex budget"] -->|"Reading over 2 min old"| O
  V --> S
```

## Parts

| Part | Runs as | Trigger | Does |
|---|---|---|---|
| `codex-budget-read.service` and `.timer` | wizard, group `codex-shared` | every 30 min, `RandomizedDelaySec=60` | `homelab codex budget read`: takes a Reading, files one Forgejo issue per unfiled Stop, trims records older than 12 weeks |
| `homelab codex budget` | the user who runs it | by hand | Takes a Reading if the last one is over 2 minutes old, then prints both windows |
| `/var/lib/codex-budget` | root:codex-shared, mode 2770 | | The state directory |
| `codex-shared-perms.path` and `.service` | root | `/opt/codex-shared/auth.json` changes | Puts group `codex-shared` and mode 0660 back on `auth.json` and `auth.json.lock` (signin.group-readable) |

The units are in `playbooks/files/devvm/` and are declared in `playbooks/devvm.yml`. The code is `cli/cmd_codex_budget.go` and the `cli/codex_budget_*.go` files.

### The state directory

Each file holds one JSON object per line. Files are created with mode 0660, and every append holds a `flock`. `CODEX_BUDGET_DIR` points the CLI at another directory, for tests.

| File | One line is |
|---|---|
| `readings.jsonl` | A Reading: time, OS user who took it, each window's percent used, length and reset time, and whether a limit is reached |
| `stops.jsonl` | A Stop: time, user, HTTP status, issue number, and when an admin cleared it |

The view tells the windows apart by `limit_window_seconds`: a day or longer is the weekly window, shorter is the 5h window. It does not use the response's primary and secondary positions, because from July to August 2026 the account had only the weekly window.

### The usage request

The Reader and the view make the same request that Codex makes for `/status`: `GET https://chatgpt.com/backend-api/wham/usage`, with the access token and account ID from `/opt/codex-shared/auth.json`. They only read that file. They never renew the sign-in (reading.no-sign-in-renewal). If the access token has expired, they skip the Reading. Codex renews the token when a session on the shared sign-in next calls OpenAI. The HTTP timeout is 3 seconds. A failed request holds back the next one for 2 minutes.

At most 48 timed Readings a day are made, plus at most one for each 2 minutes of view use (outcome.reading-budget). The Reader runs only on 10.0.10.10. On any other box its `ExecCondition` skips it, so a drill VM made from the same disk does not spend requests on the account.

## The sign-in file

Every user's `~/.codex/auth.json` is a link to `/opt/codex-shared/auth.json` (see `docs/runbooks/devvm-credentials.md`). Codex 0.177.3 saves a renewed token by writing a temp file with mode 0600 and renaming it over the target of the link. After that, the user whose session renewed the token owns the file, and the rest of the group cannot read it. Codex also opens `/opt/codex-shared/auth.json.lock` read-write on every save and creates it with mode 0600, so a lock file owned by one user blocks every other user's renewal.

`codex-shared-perms.path` watches `auth.json`. Its service sets group `codex-shared` and mode 0660 on both files, and changes nothing when they are already right. A `chmod` to the same mode still triggers the path unit, so an unconditional fix would loop. `stage_shared_auth` in `scripts/t3-provision-users.sh` writes the file only when it is missing, so it does not cover this case.

## Operating it

| Task | Command |
|---|---|
| See the usage | `homelab codex budget` prints each window with its percent used and reset time, the age of the last Reading, any refresh failure and any Stop. `--json` prints the same as JSON |
| Take a Reading now | `sudo systemctl start codex-budget-read`, then `homelab codex budget` |
| Clear a Stop (admins) | `homelab codex budget --clear-stop` |
| Check the sign-in file | `stat -c '%U:%G %a' /opt/codex-shared/auth.json /opt/codex-shared/auth.json.lock` prints `<user>:codex-shared 660` for both |
| Check no budget hook is left | `grep -c 'codex budget' /etc/codex/hooks.json` prints `0` |

### After a Stop

A 401, 403 or 429 from the usage endpoint writes a Stop. After that, no part of the budget makes a request until an admin clears it (reading.stop-on-refusal). Codex itself keeps working. The next Reader run files one issue on Forgejo `viktor/infra` with the label `broken` and records its number in the Stop. It uses wizard's Forgejo token from `~/.git-credentials`, the same route as the `file-issue` skill.

To recover:

1. Read the status code in the issue. A 401 or 403 usually means the sign-in is no longer valid. A 429 means OpenAI is limiting requests.
2. For a 401 or 403, check the sign-in: `jq -r .last_refresh /opt/codex-shared/auth.json` prints when Codex last renewed it, and `codex exec 'reply ok'` shows whether it still works. If it is no longer valid, the account needs a new sign-in, and that needs Anca.
3. For a 429, wait at least an hour.
4. Run `homelab codex budget --clear-stop`, then `sudo systemctl start codex-budget-read`. Check that `homelab codex budget` shows a fresh Reading.
5. Close the issue.

### After the sign-in expires

The access token lives for a limited time. When nobody uses the shared sign-in for longer than that, every Reading is skipped.

To recover:

1. Check the expiry: `homelab codex budget` prints a `Last refresh:` line that says the shared sign-in expired, and when.
2. Renew it with one Codex prompt on the shared sign-in: `codex exec 'reply ok'`. Codex renews the token when it calls OpenAI.
3. Run `sudo systemctl start codex-budget-read`. Check that `homelab codex budget` shows a fresh Reading.

If step 2 fails with a sign-in error, the refresh token is no longer valid. The account then needs a new sign-in, and that needs Anca.

## Failure modes

The Loki alert `CodexBudgetReadingsStale` (warning) fires when `codex-budget-read.service` logs neither a successful Reading nor an expired-sign-in skip for 2 hours. That covers a stopped timer and a Stop. An expired sign-in does not fire it: the sign-in expires only while nobody uses Codex, and Codex renews it on next use.

| What fails | What an operator sees | Effect |
|---|---|---|
| The Reader timer stops | `homelab codex budget` takes its own Reading; the history has gaps | The burndown has missing points |
| A Reading fails once | The view shows the failure reason | The next timer run tries again |
| The access token has expired | `codex budget read` prints "skipped: the shared sign-in expired" and exits 0, so systemd shows no failure | No Readings until someone uses Codex; no alert. See "After the sign-in expires" |
| 401, 403 or 429 | A Stop, an issue labelled `broken`, and "Readings stopped after HTTP ..." in the view | No Readings until an admin clears the Stop |
| `auth.json` or its lock is 0600 again | `stat` shows mode 600. Codex for other users says it is not signed in, or fails to save a renewed token | `codex-shared-perms.path` is not running. Run `systemctl status codex-shared-perms.path` |

## After a devvm rebuild

The playbook recreates the state directory, the four units and the wrapper. The next daily `t3-provision-users` run (04:30, or a manual `sudo systemctl start t3-provision-users.service`) has `stage_shared_auth` write `auth.json` back from Vault. No step is manual.

The state directory has no backup of its own. A box built fresh from `stacks/devvm` starts with no Readings. A box restored from the weekly vzdump image of VM 102 keeps the files as they were at that image.

A drill box must not read the account. The Reader's `ExecCondition` skips it on any address other than 10.0.10.10, and `docs/runbooks/devvm-drill.md` lists it with the other units a drill turns off.

## Offboarding

The state directory is group-owned and has nothing per user. Removing a user from `codex-shared` (`docs/runbooks/offboard-user.md`) also stops their views from writing there.
