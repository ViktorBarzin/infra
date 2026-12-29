# Runbook: T3 user service (operate, update, shrink)

How each user's T3 runs and why: `docs/architecture/t3-user-service.md`.

## Check a user's T3

```sh
sudo systemctl --user -M <user>@ status t3code          # the unit and its cgroup
sudo -u <user> ~<user>/.local/bin/t3 service status --base-dir ~<user>/.t3
jq . ~<user>/.t3/runtime/service-state.json               # activeVersion, update
homelab logs query '{job="devvm-t3", user="<user>"}' --since 1h          # server and launcher
homelab logs query '{job="devvm-journal", identifier="t3-update"}' --since 6h   # update decisions
```

`journalctl` has nothing for the server: the unit writes to `~/.t3/userdata/logs/boot-service.log`.

## Updates

`t3-update.timer` runs `t3-update` every 15 minutes. Read its last decision per user in the journal (`journalctl -t t3-update -n 20`). To update one user now: `sudo t3-update` (it skips busy users), or as the user `~/.local/bin/t3 update --yes`. To hold every user on their release, stop the timer: `sudo systemctl stop t3-update.timer`; the playbook starts it again on its next apply.

A failed trial: the launcher restores its pre-update database copy, goes back to the old release and logs `[service-launcher] Update failed (<reason>)` (alert `T3LauncherRolledBack`). The copy stays in `~/.t3/runtime/db-backup/<id>.retained` until the next update. `t3-update` tries the same release again next run; to stop that, stop the timer and report the release upstream.

## A T3 that does not start

- `AssertPathIsMountPoint` failed: `~/.t3/userdata` is not mounted. Check `findmnt /srv/t3-data` and `findmnt ~<user>/.t3/userdata`, then `sudo mount -a` and `sudo systemctl --user -M <user>@ restart t3code`.
- The unit hit its start limit: `sudo systemctl --user -M <user>@ reset-failed t3code`, then start it.
- Read `~/.t3/userdata/logs/boot-service.log` (one named file is fine to tail).

## Provisioning

`t3-provision-users` installs the user service for a new roster user: it stages the newest stable release with `npx --yes t3@latest update --yes --channel stable` (npm's `latest` dist-tag is the stable channel, and the npm launcher stages it in `~/.t3/runtime/versions`), then runs `t3 install` and `t3 service install`. For a user already on it, it rewrites the port drop-in and starts a stopped service, never restarts a running one. A user who leaves the roster gets `t3 service uninstall`; `~/.t3` is kept.

## Shrink a user's state database

Deleting threads frees no disk space by itself. From 0.1.13, the server purges a
deleted thread's rows in the background: its first compaction pass starts one
minute after startup and runs at about 10% duty, so 1,655 deleted threads took
about 9 hours on the devvm. The pass writes `~/.t3/userdata/compacted-at-v2`
when it finishes. `t3 doctor --fix` then rewrites the file with VACUUM and turns
on automatic shrinking; it estimates more than an hour for a 6 GB database on
this disk, and the server must stay stopped for the whole time.

1. Wait for `compacted-at-v2` to exist. `sudo -u <u> ~<u>/.local/bin/t3 doctor --dry-run --base-dir ~<u>/.t3` shows how much it can reclaim.
2. Take a backup: `sudo t3-backup-state <u>`.
3. Hold `/run/t3-autoupdate.lock` (`exec 9>>/run/t3-autoupdate.lock && flock 9`), so the watchdog does not restart the stopped server, and stop `t3-update.timer`.
4. Record the top-level threads with a live run (`ACTIVE_THREADS_SQL` in `/usr/local/lib/t3-user-service.sh`), stop the server with `systemctl --user -M <u>@ stop t3code`, and run `runuser -u <u> -- ~<u>/.local/bin/t3 doctor --base-dir ~<u>/.t3 --fix`.
5. Start the server, start `t3-update.timer`, release the lock, and send each recorded thread a resume message with `t3 thread send`.

Run it from a transient root unit (`systemd-run --on-calendar=...`), not from a
T3 agent: anything a T3 agent starts lives in the `t3code.service` cgroup and
dies when the server stops. A CLI newer than the running server refuses to touch
the database (`ServerOwnsDatabaseError`), so `t3 thread send` works only after
the server runs the same version.

## Nightly prune of subagent threads

`t3-prune-subagents@<u>.timer` (`scripts/t3-prune-subagents.py`) runs at 00:30
UTC as the user. It deletes that user's subagent threads that have not changed
for 7 days, the same `thread.delete` the web app sends, and T3 purges their rows
afterwards. Subagent threads were about half of the database on 2026-12-06 and
added about 250 MB a day. The parent thread keeps each subagent's result and
resumes normally; the subagent's full transcript stays in `~/.claude/projects`
and in ClickHouse (`homelab claude-sessions`). Top-level threads are never
deleted.

The job waits up to 15 minutes for `/run/t3-autoupdate.lock` and skips the
night if it stays held. It stops after 5 failed deletes in a row or after 3
hours. It is opt-in per user: the instances are listed in `playbooks/devvm.yml`
(wizard only). Check it with `journalctl -u t3-prune-subagents@<u>`; preview
with `runuser -u <u> -- t3-prune-subagents --dry-run`.
