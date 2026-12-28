# Runbook: T3 user service (move, roll back, operate)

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

## Move users from t3-serve@ (cutover)

Run at a quiet hour; each user's restart stops their running turns, and T3 continues the threads afterwards.

1. Apply the playbook first, so the drop-ins exist. The script refuses without them.
2. Dry run, then the move. Run the move as a transient system unit, never from a shell inside a T3 thread: moving wizard restarts wizard's T3, which ends every shell and agent in it, and the build gate holds `t3 install` started from an agent's tree.

   ```sh
   presence claim devvm:t3 --purpose "T3 cutover to the user service"
   sudo t3-cutover-user-service --dry-run wizard emo ivanpetrov
   sudo systemd-run --unit=t3-cutover --collect -p TimeoutStartSec=3h t3-cutover-user-service wizard emo ivanpetrov
   journalctl -u t3-cutover -f -o cat
   ```

   Per user: preflight, a fresh `t3-backup-state <user>`, stop and disable `t3-serve@<user>`, move `~/.t3/userdata` (if it is not on `/srv/t3-data` yet) and `~/.t3/runtime` onto the T3 data volume with their fstab lines, write the port drop-in, `t3 install`, `t3 service install`, wait for the port and pair through t3-dispatch. The release installed is the one `/usr/bin/t3` runs, so the move changes no database schema; `t3-update` brings newer releases afterwards. A run cut short is finished by running it again. It records each database's newest migration in `/var/lib/t3-cutover/<user>.schema` for the rollback check.
3. When the last user is moved, the script stops `t3-migrate-idle.timer`, starts `t3-update.timer` and writes `user` to `/etc/t3-serve/service-mode`. Make that declarative the same day: set `devvm_t3_service: user` in `playbooks/devvm.yml`, land it, apply.
4. Check: `--check --diff` of the playbook is a no-op; each user's T3 opens in the browser; `homelab logs query '{job="devvm-t3"}' --since 15m` has lines.

`/usr/bin/t3`, `/usr/local/lib/t3` and the disabled `t3-serve@` units stay for 7 days as the rollback. `t3-autoupdate` stands down while `service-mode` is `user`.

## Roll back a user

```sh
sudo t3-cutover-user-service --rollback --dry-run <user>
sudo systemd-run --unit=t3-cutover --collect t3-cutover-user-service --rollback <user>
```

It refuses while the launcher is mid-update, and once the user's database has a migration newer than at cutover: the old server cannot read it. Then either stay on the user service, or restore the cutover backup with `t3-restore-state --snapshot <file> <user>` (threads since the cutover are lost) and roll back. Otherwise it runs `t3 service uninstall` as the user, removes the port drop-in, enables `t3-serve@<user>` and checks the port and pairing. The data stays on the T3 data volume. With any user back on `t3-serve@`, the script starts `t3-migrate-idle.timer` again and writes `system` to `service-mode`; set `devvm_t3_service: system` to match.

## Updates

`t3-update.timer` runs `t3-update` every 15 minutes. Read its last decision per user in the journal (`journalctl -t t3-update -n 20`). To update one user now: `sudo t3-update` (it skips busy users), or as the user `~/.local/bin/t3 update --yes`. To hold every user on their release, stop the timer: `sudo systemctl stop t3-update.timer`; the playbook starts it again on its next apply while `devvm_t3_service` is `user`.

A failed trial: the launcher restores its pre-update database copy, goes back to the old release and logs `[service-launcher] Update failed (<reason>)` (alert `T3LauncherRolledBack`). The copy stays in `~/.t3/runtime/db-backup/<id>.retained` until the next update. `t3-update` tries the same release again next run; to stop that, stop the timer and report the release upstream.

## A T3 that does not start

- `AssertPathIsMountPoint` failed: `~/.t3/userdata` is not mounted. Check `findmnt /srv/t3-data` and `findmnt ~<user>/.t3/userdata`, then `sudo mount -a` and `sudo systemctl --user -M <user>@ restart t3code`.
- The unit hit its start limit: `sudo systemctl --user -M <user>@ reset-failed t3code`, then start it.
- Read `~/.t3/userdata/logs/boot-service.log` (one named file is fine to tail).

## Provisioning

`t3-provision-users` installs the user service for a new roster user when `devvm_t3_service` is `user`: it stages the newest stable release with `t3 update`, then runs `t3 install` and `t3 service install`. For a user already on it, it rewrites the port drop-in and starts a stopped service, never restarts a running one. A user who leaves the roster gets `t3 service uninstall`; `~/.t3` is kept.
