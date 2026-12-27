# Runbook: t3 version — gated release tracker (freeze / revert / roll back)

> **Since the T3 user service (2026-12-28)** each user's T3 updates through upstream's launcher and `t3-update`, and `t3-autoupdate` stands down while `/etc/t3-serve/service-mode` is `user`: `docs/runbooks/t3-user-service.md`. This runbook covers `t3-serve@` users and the 7-day rollback window.

t3 on the devvm **auto-tracks the `latest` npm dist-tag** (Viktor, 2026-09-06;
it tracked `nightly` from 2026-06-16, and was pinned before that), via the daily
`agent-update` timer, which runs the Claude Code, codex, pi and t3 updaters in
sequence at 03:30 (pi-update also refreshes each user's pi packages, as that
user, since 2026-09-26; t3 had its own timer until 2026-09-06; the script and
`t3-autoupdate.service` are unchanged and still runnable by hand). Every bump is
GATED so a bad build self-heals instead of
repeating 2026-06-09. This reverses
the post-incident pin decision — read `2026-06-09-t3-nightly-autoupdate-auth-outage.md`
for why every guard below exists. t3 is still pre-1.0 and ships breaking changes
between builds; the gate is what makes auto-tracking safe.

## How the tracker gates each bump  (`scripts/t3-autoupdate.sh`)

0. **Update lock** — takes `/run/t3-autoupdate.lock` (flock) and holds it for the
   whole run, dry runs included, through install, canary and any rollback.
   `t3-watchdog` skips its sweeps and `t3-migrate-idle` skips its pass while it
   is held; both take it themselves too, so the tracker waits up to 30 min
   (`T3_LOCK_WAIT`) for a watchdog restart or an idle drain to finish, and a
   second tracker run gives up. Added 2026-10-19 after the 2026-09-28 freeze, when
   the watchdog restarted emo onto a half-installed 0.0.42 and both scripts rolled
   back at once.
1. **Freeze gate** — `/etc/t3-autoupdate.freeze` present (or `T3_PIN=<ver>` set) →
   hold at current, do nothing.
   **First install** (2026-11-11): on a box with no `/usr/bin/t3` and no legacy
   `npm -g` install, which is a devvm built from `stacks/devvm`, the tracker
   installs the tracked release (or `T3_PIN`) into `/usr/local/lib/t3/<ver>`,
   links `/usr/bin/t3` to it, writes last-good and exits. No gate, since no
   serve is running. `playbooks/devvm.yml` runs it once for that case. A
   `/usr/bin/t3` that exists but does not run is left alone and the run stops.
2. **Resolve + downgrade-guard** — `npm view t3@latest version`; proceed only if
   the target is strictly newer than installed (and, on the nightly track, a `-nightly.` build; the tag is
   mutable and can point backward).
3. **Pre-bump backup** — online copy (SQLite backup API, as in `t3-backup-state`) of every user's `state.sqlite` to
   `/var/backups/t3-state/<u>/state-prebump-<ver>-<ts>.sqlite` (runs AS the owner;
   never stops a serve). Rollback is then a RESTORE, not sqlite surgery.
4. **Install + health-check** — `npm i --prefix /usr/local/lib/t3/<ver> t3@<ver>`
   (staged, then renamed into place). Nothing a running serve uses changes: until
   2026-10-19 this was `npm i -g`, which rewrote the files under every running
   serve and made them answer 404 for the whole install (2026-09-28). The
   candidate is then gated from its own prefix: a throwaway serve SEEDED WITH A
   COPY of wizard's real populated database (scratch on `/var/tmp`, not the
   2 GB tmpfs `/tmp`), placed as `statev2.sqlite` when the copy has V2 tables and
   as `state.sqlite` otherwise (0.1.15 imports any `state.sqlite` as V1, so a V2
   seed under that name failed the 2026-12-08 gate), exercises the forward MIGRATION (the 2026-06-09 failure
   class) + the real mint→exchange→session-cookie pairing handshake (`t3_session` up to 0.0.x, `t3_session_<12 hex>` from 0.1.0; t3-dispatch and the gate accept both since 2026-10-20). The gate waits
   up to `T3_SMOKE_READY_TIMEOUT` (default 1200s) for the serve to answer, since a
   first start on a multi-GB DB can run a long import, and stops early if the
   serve exits or logs a migration error. It runs the serve in its own process
   group and stops the whole group afterwards: since 0.1.0 the npm launcher is a
   node wrapper around a native server and does not forward signals. Fail → the
   candidate was never activated, every user stays on the current build.
   Pass → `/usr/bin/t3` (what `t3-serve@` and `t3-mint` run) is pointed at the new
   build with one rename. Old builds stay on disk (newest 3, plus last-good, plus
   any a running process still uses), so a rollback is a symlink swap.
5. **Canary rollout** — restart IDLE instances one at a time, verifying pairing
   through the real dispatch after each (waiting up to `T3_RESTART_VERIFY_TIMEOUT`,
   default 1200s, since a first start of 0.1.0 on a 2.5 GB DB took 115s). First failure → roll back binary +
   restore that user's DB from the pre-bump backup + **self-freeze** (touch the
   freeze file) so it cannot re-flap onto bad builds. Active-agent instances are
   DEFERRED (never killed) and migrate on their next idle restart. "Active" means
   a claude/codex/opencode process anywhere in the unit's cgroup (since 0.1.0 the
   agents are not direct children of the unit's MainPID).
   No pairing attempt is made until the restarted instance answers on its own
   port, and t3-dispatch answers 503 (Retry-After) instead of minting while an
   instance is down or a mint for that user is already running. Since 0.1.0 a
   `t3 auth pairing create` against an instance that has not finished its
   first-start import starts another copy of the import; on 2026-10-20 the
   canary's retries spawned about 70 of them while wizard's 2.85 GB import ran
   (36 min, IO-starved by a nightly rsync) and filled the devvm disk.
6. **Last-good** — advanced to the new version only on full success
   (`/var/lib/t3-autoupdate/last-good`); it is the rollback target.

Detection backstop (real-user pairing failures / endpoint fallback): the dispatch
logs every outcome (`paired user=.. endpoint=.. fallback=..`, plus `mint/pairing
... failed`) → Loki alerts `T3PairingBroken` / `T3PairFallbackHigh` /
`T3AutoUpdateRolledBack` / `T3AutoUpdateRollbackFailed` / `T3AutoUpdateFrozen` →
Alertmanager → Slack.

The three `T3AutoUpdate*` rules count only lines whose Loki `unit` label is
`agent-update`, `t3-autoupdate`, `t3-migrate-idle` or `t3-watchdog` `.service`.
Inside a unit every line is logged twice: once by `logger`, which often loses
its `unit` label because it exits before journald reads its cgroup, and once
as the unit's stdout, which always has it. A run typed in a shell does not
alert, because the person running it reads its output. To get the alerts on a
manual run, start it as a unit (`systemctl start t3-autoupdate.service`,
below).

**Scratch runs.** A `T3_LINK` other than `/usr/bin/t3` is a scratch install,
and the lib (`scratch_link`) keeps it away from what the live serves run: the
version is read from `T3_LINK`, not from `t3` on PATH; a rollback never falls
back to `npm i -g`; and the canary restarts no `t3-serve@` unit. On 2026-11-11 a
first-install rehearsal on the live box with a scratch `T3_LINK` read the live
0.1.8 as its own version, "rolled back" its scratch 0.1.9, tried `npm i -g`,
and paged `T3AutoUpdateRollbackFailed` and held `T3AutoUpdateRolledBack` for a
box that was fine. To exercise the script, run `bash scripts/t3-autoupdate.test.sh`
rather than the installed script with overrides.

## Idle migrator — draining deferrals  (`scripts/t3-migrate-idle.sh`)

Step 5 DEFERS any instance with an active agent, recording `/var/lib/t3-autoupdate/deferred/<user>`: line 1 is the target version, and `since=<epoch>` is when the running serve was first deferred. A later release rewrites the target but keeps `since` while the same serve process runs. Without a drainer, a user busy at every 04:00 window never migrates and their client shows *"Client and server versions differ"* for days. `t3-migrate-idle.timer` (overnight, every 20 min 01:00–05:40) drains those markers:

- Per marker: skip + clear if the unit is gone or was already restarted *after* the deferral; otherwise restart the still-stale `t3-serve@<u>` onto the current binary **when that user is idle** — the state DB shows no in-flight v1 turn (`active_turn_id`), no top-level v2 thread with a run in `queued`/`preparing`/`starting`/`running`/`waiting`, AND ≥ `T3_MIGRATE_QUIET_SECONDS` (default 900 = 15 min) since the last thread activity — then verify pairing and clear the marker. **Fail-closed:** any query/parse doubt → skip, retry next tick.
- **Forced after a day:** a serve deferred for `T3_MIGRATE_MAX_DEFER_SECONDS` (default 86400 = 24 h; `0` turns it off) is restarted even when busy, so every instance reaches the latest stable release within about a day. Before the restart the pass records the top-level threads with a live run; after the restart verifies, each gets a message (`t3 thread send`) saying T3 restarted for the update and that it should restart whatever it had running. Subagent and delegated-task threads get no message: their parent restarts them.
- **Warm start:** `safe_restart_unit` reads the user's state DB and WAL front to back before it restarts the unit (`warm_db`, `T3_WARM_TIMEOUT`, default 900 s). On 2026-11-21 a restart on a cold 6 GB `statev2.sqlite` read the shared HDD at random for over 20 minutes, ran past `RESTART_VERIFY_TIMEOUT`, and was rolled back and frozen with nothing wrong with the build.
- It restarts via the SAME `safe_restart_unit` the daily canary uses (sourced `t3-safe-restart.sh`: backup → restart → verify → recover). The shared `/etc/t3-autoupdate.freeze` halts it too, and it skips a pass while the tracker or a watchdog sweep holds `/run/t3-autoupdate.lock`.
- **Force / preview:**
  ```bash
  sudo systemctl start t3-migrate-idle.service           # run a drain pass now (still idle-gated)
  sudo env T3_MIGRATE_MAX_DEFER_SECONDS=1 /usr/local/bin/t3-migrate-idle   # force every deferred serve now, with resume messages
  sudo env T3_DRY_RUN=1 /usr/local/bin/t3-migrate-idle   # log decisions, act on nothing
  ```
- **Rare-tail failure:** if a deferred user's forward migration fails at idle restart (already gated against a copy of their real DB at install), `safe_restart_unit` restores their DB + freezes + alerts. The binary rollback is a no-op (the build was already accepted, so other users are unaffected), but that user's serve may crashloop on the restored DB until the freeze is cleared and the build investigated (manual rollback below).

## What else may restart `t3-serve@`

Only the tracker, the idle migrator, the watchdog and a person restart a
user's T3 server. `needrestart` may not: its automatic mode restarts any
service whose processes run a deleted binary after an apt install, and a T3
server's cgroup holds the Claude sessions it runs and what they start,
including the lobby's `tl-browser`. Every terminal-lobby release replaced that
binary, so needrestart restarted `t3-serve@<user>` and ended every running T3
turn. `/etc/needrestart/conf.d/50-t3-serve.conf` (playbooks/devvm.yml) turns
that off. Check it with `sudo needrestart -b -r l`: no `t3-serve@` line should
appear, even while a stale `tl-browser` runs.

## Operations

**Freeze / revert (stop tracking right now — the fast "make it stop"):**
```bash
sudo touch /etc/t3-autoupdate.freeze     # holds at the current build; next run is a no-op + fires T3AutoUpdateFrozen
sudo rm -f /etc/t3-autoupdate.freeze     # resume tracking
```

**Pin to an exact version (instead of tracking nightly):** set `T3_PIN=<ver>` in
the unit environment (or the `scripts/t3-autoupdate.sh` default) — the tracker
enforces it and stops following nightly. Keep in sync with `setup-devvm.sh`.

**Preview the current nightly without touching anything (no global change, no restarts):**
```bash
sudo T3_DRY_RUN=1 /usr/local/bin/t3-autoupdate   # installs candidate to a temp prefix, runs the full gate, reports PASS/FAIL
```

**Force a run now (instead of waiting for 04:00):**
```bash
sudo systemctl start t3-autoupdate.service   # runs in its own cgroup, isolated from the t3-serve@ instances it manages
```

## What a bump touches (still true)

1. **Pairing API** — t3 renamed `POST /api/auth/bootstrap` → `/api/auth/browser-session`
   in 0.0.25. `t3-dispatch` is version-agnostic (`pairEndpoints` in
   `scripts/t3-dispatch/main.go` tries browser-session, falls back to bootstrap).
   If a future build renames it AGAIN, the health-check + canary fail the bump and
   self-freeze — then add the new path to `pairEndpoints`, rebuild + redeploy the
   dispatch, and clear the freeze.
2. **Schema** — 0.0.25+ migrate every `~/.t3/userdata/state.sqlite` FORWARD — a
   **one-way door**. A binary downgrade alone does NOT roll it back; you must
   restore the DB. The tracker does this automatically on a canary failure; do it
   by hand (below) if a problem surfaces *after* a successful bump.
3. **Browser sandbox profile**: T3's headless browser (`html_preview`, the
   `preview_*` tools) needs `/etc/apparmor.d/t3-chrome-headless-shell`, which the
   devvm playbook installs from `playbooks/files/devvm/t3-chrome-headless-shell.apparmor`.
   If a build changes the profile it writes (`APPARMOR_PROFILE` in its bundle) or
   the path it installs Chrome under, update that file and re-run the playbook.
   `t3 browser setup --base-dir ~/.t3`, run without sudo, says whether the host is
   ready and changes nothing.
   `t3-preview-pin.service` keeps each user's newest browser, its libraries and
   the fonts locked in page cache, because `html_preview` gives the browser a
   fixed 20 s to start and a cold start on a saturated devvm disk takes longer.
   It follows a new browser version within 5 minutes; if a build moves the
   browser out of `~/.t3/tools/chrome-headless-shell/<platform>/<version>/`,
   update `playbooks/files/devvm/t3-preview-pin` and its test
   (`bash playbooks/files/devvm/t3-preview-pin-test.sh`).
4. **Machine policy**: the devvm playbook installs `/etc/t3code/policy.json`,
   which locks `enableProviderUpdateChecks` on and `autoUpdateProviders` off for
   every T3 server, and hides models the Agent subscription does not serve yet
   through `providerModelPreferences` (the playbook comment names when to remove
   each). A server reads the file only when it starts, and `t3 policy show`
   says whether the running one loaded the current file. T3 refuses to start when it cannot decode that file, and it
   rejects keys it does not know. The gate's throwaway serve reads the same file,
   so a build that rejects it fails the gate. Then fix the policy in the
   playbook, re-run it, and clear the freeze.

## Manual rollback (problem surfaces after a bump the gate let through)

```bash
GOOD=$(cat /var/lib/t3-autoupdate/last-good)   # or the known-good version you want
sudo touch /etc/t3-autoupdate.freeze           # stop the tracker FIRST
# Point /usr/bin/t3 back at the good build (one rename). If it is no longer on
# disk under /usr/local/lib/t3/$GOOD, `sudo npm i -g "t3@$GOOD"` still works and
# puts /usr/bin/t3 back on the npm -g layout.
E=$(readlink -f "/usr/local/lib/t3/$GOOD/node_modules/.bin/t3") && \
  sudo ln -sfn "$E" /usr/bin/t3.new && sudo mv -Tf /usr/bin/t3.new /usr/bin/t3
# Restore + restart each user's serve. The wizard/admin instance: run this from
# OUTSIDE its own t3 session (stopping the serve you're running inside kills you);
# or just let it pick up $GOOD on its next natural restart.
for u in $(awk -F= '!/^[[:space:]]*#/&&NF==2{gsub(/ /,"",$2);print $2}' /etc/ttyd-user-map | sort -u); do
  bak=$(sudo ls -1t /var/backups/t3-state/$u/state-prebump-* 2>/dev/null | head -1)
  [ -n "$bak" ] || continue
  sudo systemctl stop t3-serve@$u
  sudo install -o "$u" -g "$u" -m600 "$bak" /home/$u/.t3/userdata/state.sqlite
  sudo rm -f /home/$u/.t3/userdata/state.sqlite-wal /home/$u/.t3/userdata/state.sqlite-shm
  sudo systemctl start t3-serve@$u
done
```

## Verify (any user pairs cleanly through the dispatch)

```bash
for u in vbarzin emil.barzin ancaelena98; do
  curl -sI -H "X-authentik-username: $u" http://10.0.10.10:3780/ | grep -iE 'HTTP/|set-cookie: t3_session'
done   # each must be 302 + t3_session (0.1.0 and later: t3_session_<hash>)
t3 --version
```

(The 2026-06-09 incident had no pre-bump backup, so rollback meant per-user sqlite
surgery. The tracker now takes a guaranteed pre-bump snapshot — rollback is a restore.)

## Shrink a user's state database

Deleting threads frees no disk space by itself. From 0.1.13, the serve purges a
deleted thread's rows in the background: its first compaction pass starts one
minute after startup and runs at about 10% duty, so 1,655 deleted threads took
about 9 hours on the devvm. The pass writes `~/.t3/userdata/compacted-at-v2`
when it finishes. `t3 doctor --fix` then rewrites the file with VACUUM and turns
on automatic shrinking; it estimates more than an hour for a 6 GB database on
this disk, and the serve must stay stopped for the whole time.

1. Wait for `compacted-at-v2` to exist. `t3 doctor --dry-run --base-dir /home/<u>/.t3` shows how much it can reclaim.
2. Take a backup (`backup_user` in `/usr/local/lib/t3-safe-restart.sh`).
3. Hold the update lock (`take_update_lock`), so the watchdog does not restart the stopped serve.
4. Record the active threads (`active_threads <u>`), stop `t3-serve@<u>`, and run `runuser -u <u> -- t3 doctor --base-dir /home/<u>/.t3 --fix`.
5. `warm_db <u>`, start the serve, and send each recorded thread a resume message with `t3 thread send`.

Run it from a transient root unit (`systemd-run --on-calendar=...`), not from a
T3 agent: anything a T3 agent starts lives in the `t3-serve@` cgroup and dies
when the serve stops. A CLI newer than the running serve refuses to touch the
database (`ServerOwnsDatabaseError`), so `t3 thread send` works only after the
serve runs the same version.

### Nightly prune of subagent threads  (`scripts/t3-prune-subagents.py`)

`t3-prune-subagents@<u>.timer` runs at 00:30 UTC as the user. It deletes that
user's subagent threads that have not changed for 7 days, the same
`thread.delete` the web app sends, and T3 purges their rows afterwards.
Subagent threads were about half of the database on 2026-12-06 and added about
250 MB a day. The parent thread keeps each subagent's result and resumes
normally; the subagent's full transcript stays in `~/.claude/projects` and in
ClickHouse (`homelab claude-sessions`). Top-level threads are never deleted.

The job waits up to 15 minutes for the update lock and skips the night if it
stays held. It stops after 5 failed deletes in a row or after 3 hours. It is
opt-in per user: the instances are listed in `playbooks/devvm.yml` (wizard
only). Check it with `journalctl -u t3-prune-subagents@<u>`; preview with
`runuser -u <u> -- t3-prune-subagents --dry-run`.
