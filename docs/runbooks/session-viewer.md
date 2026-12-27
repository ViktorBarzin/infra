# Session viewer: setup, users, backfill and upgrades

How to run the **Session viewer** (Langfuse at `https://langfuse.viktorbarzin.me`). How it works: [docs/architecture/session-viewer.md](../architecture/session-viewer.md). Spec: `specs/006-session-viewer/spec.md`. Checks after each step: `specs/006-session-viewer/quickstart.md`.

Vault writes below read secret values from stdin (`key=-`), so they never appear in a process list on the shared devvm.

## Set up from nothing

Do these in order. Steps 1 to 6 are also the path after a total loss of the namespace.

1. **ClickHouse user and memory**: `homelab tf apply claude-sessions`. The ClickHouse pod restarts once (Recreate); the hourly ingest retries for up to 20 minutes, so nothing is lost.
2. **Create the empty database** as `default`. Langfuse cannot create it: its user has grants on `langfuse.*` only.

   ```sh
   kubectl -n claude-sessions exec deploy/clickhouse -- bash -c \
     'clickhouse-client --password "$CLICKHOUSE_PASSWORD" -q "CREATE DATABASE IF NOT EXISTS langfuse"'
   ```

   Check the user's fence (store.shared-server): the first command must succeed, the second must be refused with `ACCESS_DENIED`.

   ```sh
   kubectl -n claude-sessions exec deploy/clickhouse -- bash -c \
     'clickhouse-client --user langfuse --password "$LANGFUSE_PASSWORD" -q "CREATE TABLE langfuse.probe (x UInt8) ENGINE = Memory; DROP TABLE langfuse.probe"'
   kubectl -n claude-sessions exec deploy/clickhouse -- bash -c \
     'clickhouse-client --user langfuse --password "$LANGFUSE_PASSWORD" -q "SELECT count() FROM claude.lines"'
   ```

3. **Postgres, Vault role, bucket**: `homelab tf apply dbaas`, `homelab tf apply vault`, `homelab tf apply garage`.
4. **Langfuse**: `homelab tf apply langfuse`. The first start runs every Postgres and ClickHouse migration before the web pod listens; the release waits up to 15 minutes. Follow it with `kubectl -n langfuse logs deploy/langfuse-web -f`.
5. **Forward auth and the alert**: `homelab tf apply authentik` (the `langfuse.viktorbarzin.me` row in `forward-auth-apps.json`), `homelab tf apply monitoring` (`LangfuseDown`).
6. **Sign in** at `https://langfuse.viktorbarzin.me` as Viktor. Authentik asks first, then Langfuse shows one Authentik button and no password form. The organisation `wizard` with project `Sessions` is already there (headless init).
7. **Organisations and keys**: the next three sections.
8. **In-cluster agents**: `homelab tf apply claude-agent-service`, then [Agents keys](#agents-keys).
9. **devvm**: `ansible-playbook -i playbooks/inventory.ini playbooks/devvm.yml --check --diff`, read the diff, then run it without `--check`. It installs uv 0.11.19, the Claude plugin checkout at commit `b1619f99` and the Python environment it runs on (`/opt/langfuse/claude-hook-env`), the hook wrapper `/usr/local/libexec/langfuse/claude-hook`, the Codex plugin, the managed Claude Code hooks (`/etc/claude-code/managed-settings.d/50-agent-hooks.json`) and the Codex hook (`/etc/codex/hooks.json`). Nothing sends yet: no user has a key file.
10. **Per-user keys**: land this change on master first. Only a `/usr/local/bin/homelab` built from it keeps the `langfuse.json` key files out of the hourly home ingest (`cli/claude_sessions_home.go`); an older binary would copy them into the **Session store**. The provisioner's step 0b builds it, but a failed build only logs a warning and the run goes on. So first run `sudo systemctl start t3-provision-users.service` (no Vault token, so no keys), check that `homelab --version` ends in the new source hash and that the log has no `skip homelab CLI rebuild` or `build failed` line. Then do the admin run ([Switch a user](#switch-a-user-on-or-off)).
11. **Backfill**: [Backfill the last 30 days](#backfill-the-last-30-days).

## Store wizard's keys

The headless init made wizard's project keys from Vault `secret/generated/langfuse/init-keys`. The devvm provisioner reads every organisation's keys from `secret/langfuse`, so copy them there once. The first write to `secret/langfuse` must be `put`, which creates the path; every later write is `patch`, which keeps the other keys.

```sh
vault kv get -field=public_key secret/generated/langfuse/init-keys | vault kv put secret/langfuse public_key_wizard=-
vault kv get -field=secret_key secret/generated/langfuse/init-keys | vault kv patch secret/langfuse secret_key_wizard=-
```

## Create the organisations

Signed in as Viktor, for each row below: open the organisation menu at the top left, choose **New Organization**, enter the name, then create the project(s) it asks for. In each project, open **Settings**, **API Keys**, **Create new API keys**. Langfuse shows the secret key once: store both keys straight away.

| Organisation | Project | Vault keys in `secret/langfuse` | Used by |
|---|---|---|---|
| `emo` | `Sessions` | `public_key_emo`, `secret_key_emo` | emo's devvm sessions |
| `ivanpetrov` | `Sessions` | `public_key_ivanpetrov`, `secret_key_ivanpetrov` | Ivan's devvm sessions |
| `Agents` | `claude-agent-service` | `public_key_agents`, `secret_key_agents` | the main pod, its fixer and alert fixer |
| `Agents` | `claude-agent-untrusted` | `public_key_agents_untrusted`, `secret_key_agents_untrusted` | `claude-agent-restricted` and `claude-agent-error-runner` |

Store each pair, pasting the key at the prompt (`read -rs` does not echo it):

```sh
read -rs pk; printf '%s' "$pk" | vault kv patch secret/langfuse public_key_emo=-
read -rs sk; printf '%s' "$sk" | vault kv patch secret/langfuse secret_key_emo=-
unset pk sk
```

A devvm user's organisation is named after their OS user, and its keys after the OS user with `-` replaced by `_`: that is the name the provisioner reads.

## Invite emo and Ivan

In the `emo` organisation open **Settings**, **Members**, **Add new member**. Enter the email of emo's Authentik account (Authentik admin, **Directory**, **Users**, `emil.barzin`) and role **Member**. Do the same in `ivanpetrov` for Ivan's Authentik account (`vanka7aflamee`). No mail is sent: there is no SMTP. The invitation becomes a membership when they first sign in with Authentik, because Langfuse matches the email. If they signed in before the invitation, the same form adds their existing account.

Viktor, as creator, is already a member of every organisation he made. Nobody else is added to another person's organisation (access.org-per-person). Check it with `homelab browser as emo` on `https://langfuse.viktorbarzin.me`: only `emo` is listed (outcome.private).

A person who signs in without an invitation gets an account in no organisation. They can make an empty organisation of their own; they see nothing else.

## Switch a user on or off

On: set `session_viewer: true` on the user's row in `scripts/workstation/roster.yaml`, make sure their keys are in `secret/langfuse`, and run the provisioner with an admin Vault token:

```sh
sudo VAULT_ADDR=https://vault.viktorbarzin.me bash -c 'VAULT_TOKEN="$(cat "/home/$SUDO_USER/.vault-token")" exec t3-provision-users'
```

The log says `session viewer ON -> <user>` and `pi package ... installed for <user>`. `waits for keys` means `secret/langfuse` lacks the pair. The helper writes `~/.claude/langfuse.json`, `~/.codex/langfuse.json` and `~/.pi/agent/langfuse.json`, each 0600 and owned by the user, and puts only `CLAUDE_CODE_SESSIONEND_HOOKS_TIMEOUT_MS=5000` in `~/.claude/settings.json` `env`. Keys never go in `settings.json`: Claude Code exports that `env` into every command an agent runs. The managed hook reads the key file at every turn end, so Claude Code sessions follow on their next turn; pi and Codex sessions send from their next start.

Off: set `session_viewer: false` and run the provisioner; the scheduled 04:30 run is enough, because removal needs no Vault token. It removes only the files and the `settings.json` entry it wrote, recognised by the intake URL, and the pi package. Sessions already sent stay in the viewer.

## Agents keys

The claude-agent-service pods read their keys at start, and the ExternalSecrets `claude-agent-langfuse` and `claude-agent-langfuse-untrusted` sync within an hour of the keys landing in Vault. Once both Secrets exist (`kubectl -n claude-agent get secret claude-agent-langfuse claude-agent-langfuse-untrusted`), restart the three Deployments when no job is running (`kubectl -n claude-agent get pods` and the fixer's log):

```sh
kubectl -n claude-agent rollout restart deployment/claude-agent-service deployment/claude-agent-restricted deployment/claude-agent-error-runner
```

Then run one job and check that it appears in the Agents organisation (sources.agents).

## Backfill the last 30 days

`scripts/session-viewer/backfill.py` asks the **Session store** which Claude Code sessions (`claude.lines`) and main Codex threads (`claude.codex_lines`) had activity in the window, and replays each transcript through the same plugin, as its owner, under the ingest's read limit (`IOReadIOPSMax` 60 on the root LV, `Nice=15`). It never lists a folder. A transcript deleted from disk since the store took it is written back from the store under `~/.cache/langfuse-backfill`, as its owner, and replayed from there (`transcript deleted from disk; restored from the session store`). The hourly ingest does not ship `~/.cache`. A rerun finds the copies and the plugins' records of them, so it skips those sessions. The copies from the first 30-day run were deleted on 2026-12-27 to free 6.9 GB, so a rerun over a window that includes those sessions sends them to Langfuse again. It skips users whose own Langfuse settings are not written yet (`skip <user>: no Langfuse settings for <tool>`), so switch users on first. It skips a Codex thread whose rollout is not in a dated `~/.codex/sessions/YYYY/MM/DD` folder, such as one in `archived_sessions`, and logs `is not in a dated ~/.codex/sessions folder`: the plugin would walk three folders up from the rollout, which is `/home`. A Claude Code replay runs the same plugin on the same Python environment as the managed hook, from the hook wrapper's own code. Three settings differ from the live hook, because a large session otherwise lost spans the plugin had already marked sent: a replay may run for an hour, its span queue holds a whole session (`OTEL_BSP_MAX_QUEUE_SIZE`, default 2048), and each batch has 60 s to export (`LANGFUSE_TIMEOUT`, 3 s live). pi has no backfill: its plugin traces live sessions only.

From a checkout of this repo, in a tmux or lobby pane, because it runs for a long time:

```sh
sudo scripts/session-viewer/backfill.py --dry-run          # counts per tool and user, and the preflight calls it will make
sudo scripts/session-viewer/backfill.py                    # default --days 30; --user NAME narrows, repeatable
sudo scripts/session-viewer/backfill.py --check            # replays nothing; compares the viewer with the store
```

Before it sends, it makes one health call per Langfuse address and one authenticated call per key pair, and stops at the first answer that is not 200. After the replays it makes one count request per session to the viewer and compares each session's traces with its turns in the **Session store**. It names each session that is `missing from the viewer` or `short by N`; for a Claude Code session the line ends with its `plugin state key`.

| Exit | Meaning |
|---|---|
| 0 | done, no session missing |
| 1 | stopped: a health call, a key check or a count request got a 401, 403, 429 or another answer that is not 200; fix the cause before a rerun |
| 3 | some replays failed, each named in the log with `replay exited <code>` |
| 4 | at least one session is missing from the viewer, after a replay run or with `--check`; exit 3 wins when replays failed too |

A second run does not send a turn twice: the Claude plugin's state (`~/.claude/state/langfuse_state.json`) and the Codex sidecars (`<rollout>.jsonl.langfuse`) record what was handed on (backfill.no-duplicates). The same records mean a second run does not fill a gap either. The Claude plugin forgets a session 30 days after it last recorded it, so a later run with `--days` beyond that window sends those sessions again; delete their traces in the viewer first. The Claude plugin marks turns as sent before its flush, which it caps at 5 s, so a dropped flush loses those turns until they are resent by hand.

On exit 4, or `short by` lines:

1. Wait some minutes for ingestion to catch up, then run `--check` again with the same `--days` and `--user`. Act only on what it still names.
2. `short by 1` is usually not a loss. The store's count is an upper bound: a prompt with no reply, a `[Request interrupted by user]` marker and turns a fork copied from another session make no trace. `missing` is a failure.
3. To resend one Claude Code session: delete its traces in the viewer (the session's page in its organisation), then remove the printed state key from the owner's state file, and run the backfill again with `--user <owner>`:

   ```sh
   u=emo; key=<plugin state key>; home="$(getent passwd "$u" | cut -d: -f6)"
   sudo -u "$u" flock "$home/.claude/state/langfuse_state.lock" python3 -c 'import json, os, sys; p, k = sys.argv[1:]; d = json.load(open(p)); d.pop(k, None); json.dump(d, open(p + ".edit", "w")); os.replace(p + ".edit", p)' \
     "$home/.claude/state/langfuse_state.json" "$key"
   ```

   The file is one JSON object keyed by state key. The plugin holds `langfuse_state.lock` while it reads and rewrites it, so the edit takes the same lock.

   Moving the whole file aside instead resends every session of that user, adding a second copy of every observation to each trace still in the viewer, which the count check cannot see ([Rebuild](#rebuild-after-the-viewers-data-is-lost)).
4. To resend one Codex thread: delete its traces in the viewer, remove `<rollout>.jsonl.langfuse` beside the rollout as the owner, and run the backfill again with `--user <owner>`.

Compare the counts (outcome.complete-30-days, within 2%):

```sh
homelab claude-sessions sql "SELECT os_user, uniqExact(session_id) FROM claude.lines WHERE ts >= now() - INTERVAL 30 DAY AND agent_id = '' GROUP BY os_user"
homelab claude-sessions sql "SELECT os_user, count() FROM (SELECT os_user, session_id FROM claude.codex_lines WHERE ts >= now() - INTERVAL 30 DAY GROUP BY os_user, session_id HAVING max(parent_session) = '') GROUP BY os_user"
```

against the **Sessions** list of each organisation over the same 30 days.

## Rebuild after the viewer's data is lost

The viewer's ClickHouse data is in the claude-sessions backup since 2026-12-26 (store.backed-up). Restore `langfuse` from it first ([restore-claude-sessions.md](restore-claude-sessions.md), "Restore langfuse and netsec"), then replay only the days after that backup with the steps below. Users, organisations and keys are in Postgres and survive.

1. If the `langfuse` database is gone, create it again ([step 2](#set-up-from-nothing)), then restart the web pod so its migrations make the tables: `kubectl -n langfuse rollout restart deployment/langfuse-web`.
2. The plugins' own records still say every session was sent, so a replay would send nothing. For each user, as the user, move the Claude record aside and remove the Codex sidecars of the window. Both are named, not searched for:

   ```sh
   u=emo; home="$(getent passwd "$u" | cut -d: -f6)"
   sudo -u "$u" mv "$home/.claude/state/langfuse_state.json" "$home/.claude/state/langfuse_state.json.before-rebuild"
   homelab claude-sessions sql "SELECT DISTINCT path FROM claude.codex_lines WHERE os_user = '$u' AND ts >= now() - INTERVAL 30 DAY FORMAT TSVRaw" \
     | while IFS= read -r p; do sudo -u "$u" rm -f -- "$home/$p.langfuse"; done
   ```

   Trace IDs are derived from the session id and the turn's user-row uuid and span IDs are random, so a resend adds a second copy of each observation to the same trace; this is safe only because the viewer's traces are gone. A live session that ends a turn now sends its whole transcript once and records it in the new state file, so the backfill then skips it.
3. Run the backfill with the window you need (`--days`). It covers transcripts still on disk; Claude Code keeps them 30 days. pi sessions and in-cluster agent sessions cannot be rebuilt.

## Upgrade

- **Langfuse**: one tag for web and worker, `local.langfuse_tag` in `stacks/langfuse/main.tf`; the chart version is `helm_release.langfuse.version`. Every upgrade runs its Postgres and ClickHouse migrations at the web pod's start, as the `langfuse` ClickHouse user, on the server the **Session store** and netsec share. Before a bump:
  - Read the release notes between the two versions for ClickHouse migrations, new required settings and a changed minimum ClickHouse version.
  - Compare Langfuse's ClickHouse user-permissions list (self-hosting docs, "ClickHouse", "User permissions") with the `langfuse` user's grants in `stacks/claude-sessions/files/users.xml`. A migration that needs a grant the user lacks fails, and the web pod never becomes ready. Add the grant there first, limited to `langfuse.*`.
  - Apply outside 00:00 to 01:00 UTC, when the claude-sessions backup and the Postgres dump run.
  - Migrations only go forward. Helm rolls the release back after 15 minutes without a ready pod, but a migration already applied stays, and an older image may not start on it. Postgres can be restored from the nightly dump; ClickHouse is rebuilt as above.
  - The Renovate rails verify each bump with `stacks/langfuse/verify.sh`. Until 2026-12-27 the stack had none, so every bump failed closed and was reverted, and the revert left the old web pod crash-looping on the newer ClickHouse migrations (4.105.0, 4.106.0). Keep that script passing: a revert is the costly path here.
  - After a rolled-back bump (the Renovate rails revert the tag on a failed verify, and the old image's web pod then fails to start with `no migration found for version <N>` at its next start), undo the newer ClickHouse migrations instead of rebuilding: read `packages/shared/clickhouse/migrations/canonical/<N>_*.down.sql` at the newer tag on GitHub. Run it against the `langfuse` database (`kubectl -n claude-sessions exec deploy/clickhouse -- clickhouse-client`), then `ALTER TABLE langfuse.schema_migrations DELETE WHERE version = <N> SETTINGS mutations_sync = 1`, and restart the web pod. Undo only additive migrations this way (new views, indexes, columns no older code depends on). Also check `kubectl -n langfuse get secret -l owner=helm -L status`: a revision left `pending-upgrade` blocks every apply, and the last `deployed` revision may hold the newer tag, which Helm's atomic rollback goes back to if an upgrade fails (infra#327).
- **ClickHouse** (`stacks/claude-sessions`): the server version is Langfuse's too. Check Langfuse's supported versions before a bump, then open a trace in the viewer after it.
- **Recorders**: the Claude plugin is pinned in two places. On the devvm: `devvm_langfuse_claude_plugin_tag` and `_commit` in `playbooks/devvm.yml`, with the environment it runs on, `devvm_langfuse_claude_hook_langfuse_version` (the release the plugin's `langfuse>=4.7,<5` resolves to) and `_packages_date` (the day after the commit); a new version builds a new environment beside the old one. In the cluster: `local.langfuse_plugin_commit`, `_commit_date`, `_hook_sha256` (of `hooks/langfuse_hook.py` at the commit) and `langfuse_sdk_version` in `stacks/claude-agent-service/langfuse.tf`. Bump them together. Both run the plugin through `scripts/session-viewer/claude_hook_runner.py`: after a bump, run `python3 -m pytest -q scripts/session-viewer/test_claude_hook_runner.py` and load the new plugin with it (`/opt/langfuse/claude-hook-env/bin/python -I -c 'import sys; sys.path.insert(0, "scripts/session-viewer"); import claude_hook_runner as r; print(r.without_history(r.load("<plugin>/hooks/langfuse_hook.py")))'` prints `None`). A plugin that renamed its override points records nothing until the runner follows. The devvm's uv is `devvm_uv_version` and its `_sha256`. The Codex plugin is `devvm_langfuse_codex_plugin_version` and its `_sha512` (the hex of the npm registry's integrity value), and pi's is `PI_LANGFUSE_PACKAGE` in `scripts/t3-provision-users.sh`. Each runs unattended in every user's sessions: read the diff before a bump.
- **Never** bump `wo_version` of `module.app_secrets` in `stacks/langfuse/main.tf` or `local.init_keys_version`: a new salt or encryption key breaks every API key and every encrypted column, and new init keys leave the copies in `secret/langfuse` stale.
