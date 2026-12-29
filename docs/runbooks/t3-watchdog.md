# t3-watchdog: wedged T3 server auto-recovery

**What:** `t3-watchdog.timer` (minutely, devvm) probes each user's running
`t3code.service` (the T3 user service, `docs/architecture/t3-user-service.md`)
on `127.0.0.1:$T3_PORT/` (10s timeout; the port is in `/etc/t3-serve/<user>.env`).
Three consecutive failures on a unit that is `active` and up >600s restart it
through the user's manager (`systemctl --user -M <user>@ restart t3code`). There
is no backup or rollback here: T3's launcher copies the database and rolls back
its own updates. A user whose launcher has an update pending is skipped, because
a dead port is expected during the trial start. Flap cap: 3 watchdog restarts
per 30 min per user, then it stands down and logs `WATCHDOG-EXHAUSTED`.
Source: `scripts/t3-watchdog.sh`. Design and the original rationale:
`../plans/2026-07-08-t3-watchdog-design.md`.

**Alerts** (Loki, `#alerts`): `T3WatchdogRestarted` (warning: self-healed,
skim why), `T3WatchdogExhausted` (critical: that user's T3 is down and the
watchdog gave up). A failed update trial shows separately as
`T3LauncherRolledBack`.

**Inspect:**

- `journalctl -t t3-watchdog --since -2h`: every probe failure and action.
- `systemctl list-timers t3-watchdog.timer` / `systemctl status t3-watchdog.service`
- Counters/ledger: `/run/t3-watchdog/<user>.fails` + `<user>.restarts` (tmpfs,
  reset on boot, on purpose).

**On T3WatchdogExhausted:** find the cause before restarting by hand:
`journalctl -k | grep -i oom` (cgroup OOM kills in `t3code.service`),
`ls -lh /home/<user>/.t3/userdata/statev2.sqlite` (DB bloat), the running
release (`jq .activeVersion ~<user>/.t3/runtime/service-state.json`) and
`~<user>/.t3/userdata/logs/boot-service.log`. Then
`sudo systemctl --user -M <user>@ restart t3code` and watch the next probes go green.

**During maintenance:** the watchdog skips its whole sweep while someone holds
`/run/t3-autoupdate.lock`, and logs `skipping sweep: ... is held (T3 maintenance
in progress)` each minute. Hold it while a user's T3 is stopped on purpose
(moving its data, `t3 doctor --fix`), so the watchdog does not restart it:
`exec 9>>/run/t3-autoupdate.lock && flock 9`. Fail counters are not advanced
while it skips. The watchdog takes the same lock for its own sweep, and
`t3-prune-subagents` waits for it. `sudo flock -n /run/t3-autoupdate.lock true`
returns non-zero while something holds it. The path keeps the name of the
updater that first held it.

**Pause the watchdog:** `sudo systemctl disable --now t3-watchdog.timer`
(re-enable with `enable --now`). Stopping `t3-update.timer` stops version
changes, not recovery restarts: the watchdog restarts the release the launcher
already chose.

**Tune** via a drop-in (`sudo systemctl edit t3-watchdog.service`) setting
`Environment=T3_WD_FAILS_REQUIRED=… T3_WD_GRACE_SECONDS=… T3_WD_MAX_RESTARTS=…
T3_WD_WINDOW_SECONDS=… T3_WD_PROBE_TIMEOUT=…`.

**Startup grace is 600s** (was 120s until 2026-12-12). A cold T3 server for
wizard listens within seconds but answers nothing until its orchestration
recovery finishes (`V2 orchestration recovery completed`, then
`T3 Code server is ready.`), which after an unclean stop has taken up to
388s. With 120s, every watchdog restart from 2026-11-21 to 2026-12-12 hit a
slow start, not a wedge. A `T3WatchdogRestarted` whose probe line shows a
small `uptime=` is that pattern: check what restarted the unit first.

**Known limits:** probes only the HTTP listener (a server that answers 200 but
is otherwise sick won't trip it); restarts even when sessions look "active",
by design: a dead port means every session on that server is already broken.
