# Restore the Claude session store

The `claude-sessions` ClickHouse (ADR-0039) is backed up nightly by the `clickhouse-backup` CronJob to `/srv/nfs/claude-sessions-backup/` on the PVE host, which the pod and the job mount at `/backups`. Each backup holds the databases `claude`, `langfuse` and `netsec`, raw `netsec` tables included (ADR-0063), and is a directory:

- `full-<yyyymmdd-hhmmss>`: a complete copy. Taken on Sundays, when no full exists, when the newest full is 7 days old or more, or with `FORCE_FULL=1`. It starts a chain.
- `incr-<yyyymmdd-hhmmss>`: what changed since the backup before it, its base. A restore reads back through the chain to the full by itself, so every backup in between must still exist. Retention deletes a whole chain once its newest backup is 35 days old, and never a backup that a kept one depends on.
- `keep-<name>`: a copy kept by hand, such as the one taken before a migration. Retention never touches it; delete it by hand when it is no longer needed.

The files a full shares with the full before it are hard links, so `du` of one directory overstates what it adds; `du -sh` of the whole folder counts each file once.

Backups taken before 2026-12-26 hold `claude.lines` as a table and only the `netsec` rollups. To use one, see "A backup from before 2026-12-26".

## Check what you have

```sh
kubectl -n claude-sessions exec deploy/clickhouse -- ls -1 /backups
# the base of a backup (none for a full)
kubectl -n claude-sessions exec deploy/clickhouse -- bash -c "grep -o '<base_backup>[^<]*' /backups/<name>/.backup"
```

A directory with no `.backup` file inside is a backup that was interrupted; it cannot be restored, the job never uses it as a base, and the job deletes it after 2 days. Pick the newest directory that has one.

## Check a backup on a throwaway server (safe check)

Restore into a scratch pod, not beside the live data. On the live server, `RESTORE DATABASE claude AS claude_restore` works, but the copy's view `claude_restore.lines` reads its images as `images_dict`, which may read only `claude.images`, so it cannot return lines with images; and the copy doubles the data on the live volume.

The pod below runs the same image with the stack's `config.xml` and `users.xml`, the backup share read-only, and an `emptyDir` for data. Its user passwords are throwaway values; only `default` is used.

```sh
kubectl create -f - <<'YAML'
apiVersion: v1
kind: Pod
metadata: {name: ch-restore-test, namespace: claude-sessions}
spec:
  restartPolicy: Never
  priorityClassName: tier-4-aux
  containers:
    - name: clickhouse
      image: clickhouse/clickhouse-server:26.11.22.26
      env:
        - {name: CLICKHOUSE_PASSWORD, value: scratch}
        - {name: CLAUDE_SESSIONS_INGEST_PASSWORD, value: unused}
        - {name: CLAUDE_SESSIONS_READER_PASSWORD, value: unused}
        - {name: NETSEC_WRITER_PASSWORD, value: unused}
        - {name: NETSEC_READER_PASSWORD, value: unused}
        - {name: NETSEC_ALERTS_PASSWORD, value: unused}
        - {name: POOL_WRITER_PASSWORD, value: unused}
        - {name: GRAFANA_READER_PASSWORD, value: unused}
        - {name: LANGFUSE_PASSWORD, value: unused}
        - {name: WIFI_REGISTRY_AUTH, value: unused}
      resources: {requests: {cpu: 250m, memory: 512Mi}, limits: {memory: 6Gi}}
      volumeMounts:
        - {name: data, mountPath: /var/lib/clickhouse}
        - {name: config, mountPath: /etc/clickhouse-server/config.d/claude.xml, subPath: config.xml}
        - {name: config, mountPath: /etc/clickhouse-server/users.d/zz-claude-users.xml, subPath: users.xml}
        - {name: backups, mountPath: /backups, readOnly: true}
  volumes:
    - {name: data, emptyDir: {sizeLimit: 40Gi}}
    - {name: config, configMap: {name: clickhouse-config}}
    - {name: backups, persistentVolumeClaim: {claimName: claude-sessions-backup-host, readOnly: true}}
YAML
# the server takes about 90 s to start: it checks the read-only backup disk
c() { kubectl -n claude-sessions exec ch-restore-test -- clickhouse-client --password scratch -q "$1"; }
c "CREATE DATABASE netsec"; c "CREATE DATABASE claude"   # RESTORE TABLE needs its database
c "RESTORE DATABASE langfuse FROM Disk('backups', '<name>')"
c "RESTORE TABLE netsec.technitium FROM Disk('backups', '<name>')"
c "RESTORE TABLE claude.lines_store PARTITIONS '2026-12-14', TABLE claude.images PARTITIONS '2026-12-14' FROM Disk('backups', '<name>')"
# compare with the live server, then
kubectl -n claude-sessions delete pod ch-restore-test
```

**Restore a piece at a time.** A restore copies at 20 to 36 MB/s, and neither `max_backup_bandwidth` nor the server's `max_local_write_bandwidth_for_server` slows the copy. The backup share and the node disks are on the Proxmox host's sdc, and so is etcd: on 2026-12-26 a restore of all three databases (about 26 GiB) took etcd's WAL fsync p99 from under 1 s to 6.5 s in one try and 7.4 s in another, each within 8 minutes. A piece is a database or table of up to about 600 MB, or one partition of a larger one (`PARTITIONS`). Before each piece, wait until `histogram_quantile(0.99, sum(rate(etcd_disk_wal_fsync_duration_seconds_bucket[3m])) by (le))` in Prometheus is under 1.2 s.

The namespace quota (3 GiB of memory requests) leaves 512 MiB beside the live server and a running backup Job. A backup from before 2026-12-26 holds no `langfuse`, and it saved the `netsec` rollups one table at a time without their database, so `CREATE DATABASE netsec` must come first there too. It is small (3.4 GiB for `full-20261122-000318`) and restores in 4 minutes with `RESTORE DATABASE claude, DATABASE netsec`.

To compare a restored copy with live, pick a cutoff before the backup started and count the rows below it on both servers: `ingested_at` for the `claude` tables, `ts` for raw `netsec`, `hour` with `FINAL` for the rollups. Then hash a sample on both: `sum(sipHash64(raw))` of one week of `lines_store`, `sum(sipHash64(data))` of the same week of `images`, `sum(cityHash64(*))` of one day of each raw `netsec` table. `FINAL` counts of `files`, `home_files` and `home_lines` can differ, because a row replaced after the backup carries a newer `mtime` or `ingested_at`; so can a rollup hour that was rebuilt after the backup.

## Replace the live database

1. Stop ingest so nothing writes during the swap: `sudo systemctl stop claude-sessions-ingest.timer` on the devvm.
2. As `default` in the pod (`kubectl -n claude-sessions exec -it deploy/clickhouse -- bash`, then `clickhouse-client --password "$CLICKHOUSE_PASSWORD"`): `DROP DATABASE claude SYNC`, then `RESTORE DATABASE claude FROM Disk('backups', '<name>')`. The users in `files/users.xml` (`images_dict` above all) must exist before the restore, which they do on any pod of this stack.
3. The ingester's state file now points past lines the restored database does not have. Rebuild it from what the database holds, so the next run sends exactly the missing lines. Do NOT simply delete the state file: a re-send from offset 0 splits batches differently from the original 15-minute runs, the dedup tokens do not match, and every line would be stored twice.

   ```sh
   # on the devvm, as root. length(raw) needs the whole line, so this reads
   # raw through the view, which puts every image back: a few minutes.
   kubectl -n claude-sessions exec deploy/clickhouse -- bash -c \
     'clickhouse-client --password "$CLICKHOUSE_PASSWORD" -q "SELECT file, max(byte_offset + length(raw) + 1) AS next FROM claude.lines GROUP BY file FORMAT JSONEachRow"' \
     > /root/claude-offsets.json
   python3 -I - <<'PY'
   import json, os
   files = {}
   for line in open('/root/claude-offsets.json'):
       r = json.loads(line)
       try:
           st = os.stat(r['file'], follow_symlinks=False)
       except FileNotFoundError:
           continue
       # size -1 marks the file part-done, so the next run reads on from "offset"
       files[r['file']] = {"inode": st.st_ino, "size": -1, "mtime_ns": st.st_mtime_ns, "offset": int(r['next'])}
   json.dump({"files": files}, open('/var/lib/claude-sessions-ingest/state.json', 'w'))
   PY
   # The journal holds offsets from the old state; a new state.json without
   # journal_gen would replay journal 0 over the rebuilt offsets.
   rm -f /var/lib/claude-sessions-ingest/state.json.journal.*
   ```

   Side files (`claude.files`) are replaced by path, so re-sending them is harmless; they are absent from the rebuilt state and get sent again. The same holds for `claude.home_files`, `claude.home_lines`, `claude.pi_lines` and `claude.codex_lines`: all are `ReplacingMergeTree` keyed by path (and offset), so their files are sent again in full and the duplicates merge away. A re-sent `.jsonl` file gets a new generation, restore reads only the newest one, and `pi_sessions` and `codex_sessions` count a repeated line once. `pi_blocks` and `codex_blocks` are plain MergeTree and keep both copies, told apart by `generation`.
4. Start the timer again: `sudo systemctl start claude-sessions-ingest.timer`. Lines written after the backup are recovered as long as the local transcripts still hold them (kept 180 days).

## Restore a user's ~/.claude, ~/.codex and ~/.pi/agent

After a devvm rebuild, `homelab claude-sessions restore` writes a user's agent
state back from the store: transcripts and subagent transcripts, tool results,
prompt history, plans, tasks, teams, todos, file-history, workflows, Codex
sessions, Pi sessions with their subagent runs, forks and artifacts, Pi
settings, trust and extension state, the settings files and a reduced
`~/.claude.json` (project trust, user-scope MCP servers, the onboarding
flags). Codex rollouts come back from `codex_lines` and Pi sessions from
`pi_lines`. Pi's credential files (`auth.json`, `mcp-auth.json`,
`models.json`, `models-store.json`, `mcp.json`, `web-search.json`) and its package caches
(`npm/`, `git/`) are not in the store: provisioning makes the links again and
Pi reinstalls its packages at start. Files that already exist are kept unless
`--force`. Credentials are not in the store; they come from Vault. Admins only
(it uses `/etc/claude-sessions/reader.env`).

```sh
# your own home, as yourself
homelab claude-sessions restore --user wizard --to "$HOME"
# another user's home: build the tar as an admin, extract it as that user, so
# root never writes into a directory the user controls
homelab claude-sessions restore --user emo --tar - | sudo runuser -u emo -- tar -x --skip-old-files -C /home/emo
# one session only, into a scratch HOME, to look at it (Claude, Pi or Codex;
# Pi subagent-artifacts are named by run id and come back only with a full restore)
homelab claude-sessions restore --user wizard --session <uuid> --to /var/tmp/x
# only ~/.claude.json and the Codex config, then their MCP secrets from Vault
homelab claude-sessions restore --user wizard --path .claude.json --path .codex/config.toml --to /var/tmp/x
homelab claude-sessions mcp-secrets fill --user wizard --home /var/tmp/x
```

On a rebuilt devvm this runs by itself: `t3-provision-users.sh` step 4a calls
`homelab claude-sessions restore --user <name> --rebuild` as root for every
account with a home under `/home`. Step 5 starts a user's T3 serve only once their
marker exists, and logs `t3-serve held for <user>` until then. A user
outside the roster (ancamilea since she was parked) gets no account on a
rebuilt box, so nothing is restored for her until her roster row comes back. It restores each user once,
records the restored files in the ingest state as already sent, and leaves
`/var/lib/claude-sessions-ingest/restored/<user>`; the ingest leaves a user
alone until that marker exists. Check it after the first provisioning run:

```sh
sudo ls /var/lib/claude-sessions-ingest/restored/     # one file per user
sudo journalctl -u t3-provision-users --since today | grep 'restore --rebuild'
journalctl -u claude-sessions-ingest -n 3 | grep users_waiting_for_restore=0
```

Checked on the live devvm on 2026-11-11: the first pass with this step logged
`outcome=already ingesting` for emo and wizard, and the ingest wrote the
marker for ancamilea itself. A rebuild of ancamilea into a scratch home with
`--home` and `--state` wrote 202 files, all 201 that still exist on her live
home byte-identical, seeded 202 state entries, and the ingest that followed
had nothing to send (`files_changed=0`).

Order matters for a manual restore into a home on a rebuilt box. Run it before
the user first starts claude, codex or pi there, and before the ingest takes the
user on. Otherwise the new box's short `history.jsonl` is kept by
`--skip-old-files`, and once ingested it becomes the newest copy in the store.
`--rebuild` keeps that order for you. To restore a user again on purpose,
remove their marker and the state entries under their home with the timer
stopped.

Only the devvm at 10.0.10.10 ingests. A drill VM restores from the store but
never writes to it: `playbooks/devvm.yml` section 8d keeps `ingest.env` and the
timer off there, and the unit's `ExecCondition` skips any run on another
address. A drill built before that gate did write once (2026-11-11, see
`claude-session-store.md`); if rows ever come from a box that is not the live
one, find them by `ingested_at` against the live ingest's journal and delete
them with `ALTER TABLE ... DELETE` as `default`: transcript lines from
`claude.lines_store` and `claude.blocks`, since the view `claude.lines` has no
rows of its own. Images only those lines used stay in `claude.images`, which
does no harm.

A settings file whose secrets were redacted at ingest comes back under its real
name without the redacted keys; the command lists them. Provisioning step 5d
then fills the memory and pages keys from Vault into `~/.config/agents/keys.env`
(`install_agent_keys`, admin Vault token only), and step 4a2 the MCP server secrets of `~/.claude.json` and
`~/.codex/config.toml` from `secret/workstation/<user>/mcp`
(`homelab claude-sessions mcp-secrets fill`, admin token only, once per user
and box; a restored entry that no longer matches the Vault copy, or one Vault
keeps that the file lacks, is named in a `WARN` line, fill it by hand). Step
4a3 installs the home-local programs the restored MCP config starts (uv,
`workspace-mcp` as a pinned uv tool, the phpipam venv). Those secrets reach
Vault only through `mcp-secrets capture`, run by an admin after adding or
rotating an MCP server; the ingest logs a `WARN` and the alert
`ClaudeSessionsMCPSecretsUncaptured` fires when a live entry changed since the
last capture, and `ClaudeSessionsMCPSecretsUnfilled` fires when an entry the
capture recorded is missing from the files or still redacted, such as a
rebuild where fill never ran or named an entry to fill by hand
([devvm-credentials.md](devvm-credentials.md), "MCP server secrets"). Any other
secret in a settings file has to be added again by hand. Environment flags without a secret, such as
`DISABLE_AUTOUPDATER`, are kept. If the real file is already there, `--to`
writes the stored copy beside it as `<name>.from-store` to merge by hand, and
`--rebuild` merges a JSON file itself. Files over 32 MiB were stored without
content and are counted as `omitted`.

If `ClaudeSessionsUserWaitingForRestore` fires, a user's restore keeps failing
and the ingest is skipping them: read the WARN line in
`journalctl -u t3-provision-users`, fix the cause (usually ClickHouse or
`/etc/claude-sessions/reader.env`), and the next daily pass restores them, or run `sudo systemctl start t3-provision-users.service` at once.

Tested on 2026-11-11: one of wizard's sessions (1,248 lines and two subagents)
came back byte for byte, and `claude --resume` in a temporary HOME listed it.
A line file with lines missing from the store is written without them and named
in a `WARN ... bytes missing` line.

## Adding the Pi and Codex tables to a live store (2026-12-20)

ADR-0051 adds `pi_lines`, `pi_blocks`, `pi_blocks_mv`, `pi_sessions`,
`codex_lines`, `codex_blocks`, `codex_blocks_mv`, `codex_sessions` and
`all_sessions`, and moves the Codex rollout rows from `home_lines` to
`codex_lines`. A new volume gets them from `schema.sql`. A live store gets
them in the order below.

Keep the change off master until step 3 is done. Master starts two things by
itself. CI applies the stack, which restarts the pod but creates no table,
because `schema.sql` runs only on an empty volume. The next
`t3-provision-users` pass (daily at 04:30, or
`sudo systemctl start t3-provision-users.service`) builds
`/usr/local/bin/homelab` v0.70.0 from origin/master's `cli/`. If v0.70.0 runs
before the tables exist, ClickHouse answers its first Pi or Codex insert with
`UNKNOWN_TABLE` (HTTP 404). The ingest does not retry a 404, so the run stops
for every user, every hour, until the DDL is in.

1. Stop the ingest: `sudo systemctl stop claude-sessions-ingest.timer`, then
   wait until `systemctl is-active claude-sessions-ingest.service` prints
   `inactive`. The timer stays stopped until step 8.
2. Run the DDL of the nine objects from `stacks/claude-sessions/files/schema.sql`
   as `default`: `kubectl -n claude-sessions exec -it deploy/clickhouse -- bash`,
   then `clickhouse-client --password "$CLICKHOUSE_PASSWORD"`. Order:
   `pi_lines`, `pi_blocks`, `pi_blocks_mv`, `pi_sessions`, `codex_lines`,
   `codex_blocks`, `codex_blocks_mv`, `codex_sessions`, `all_sessions`.
3. Backfill, as `default`, once. First `SELECT count() FROM claude.codex_lines`
   must print `0`. Then:

   ```sql
   INSERT INTO claude.codex_lines (os_user, session_id, path, generation, byte_offset, mtime, raw, ingested_at)
   SELECT os_user,
          extract(path, '([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\\.jsonl$'),
          path, generation, byte_offset, mtime, raw, ingested_at
   FROM claude.home_lines FINAL
   WHERE match(path, '^\\.codex/(sessions/.+/|archived_sessions/)rollout-[^/]*[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\\.jsonl$')
   SETTINGS min_insert_block_size_bytes = 33554432, max_threads = 1;
   ```

   The SETTINGS line keeps the insert in 32 MB blocks. Without it, ClickHouse
   joins the 509 MiB of rows into 256 MB blocks for `codex_blocks_mv`, and the
   insert peaked at 2.8 GB in a test, close to the 3.17 GiB server limit.
   With it, the peak was 646 MB.

   Check that both counts are equal (expect about 16,500):

   ```sql
   SELECT (SELECT count() FROM claude.home_lines FINAL WHERE match(path, '^\\.codex/(sessions/.+/|archived_sessions/)rollout-[^/]*[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\\.jsonl$')),
          (SELECT count() FROM claude.codex_lines FINAL);
   ```

   The counts cannot show a second run. `codex_lines` merges the copies, but
   `codex_blocks_mv` writes every block again into `codex_blocks`, a plain
   MergeTree. If the INSERT ran twice, or stopped part way, empty both tables
   and run it again:

   ```sql
   TRUNCATE TABLE claude.codex_lines;
   TRUNCATE TABLE claude.codex_blocks;
   ```

   This recovery is for step 3 only. After step 6, `codex_lines` holds rows
   that exist nowhere else.
4. Merge the change to master. CI applies the stack with the committed
   `schema.sql` and `users.xml` (or run `homelab tf apply claude-sessions`
   from a plaintext checkout of master). This restarts the pod and gives
   `ingest` its `INSERT` grants on `pi_lines` and `codex_lines`; the tables
   from step 2 are on the volume and stay. Watch the pipeline to the end.
5. Install homelab v0.70.0: `sudo systemctl start t3-provision-users.service`,
   wait for it to finish, then `homelab version` must print `v0.70.0`.
6. Note the time, `T=$(date -u '+%F %T')`, then run the ingest once:
   `sudo systemctl start claude-sessions-ingest.service`. The summary line must
   show `pi_lines` above 0 and `file_errors=0`. Then check that the ingest went
   on with the generations the backfill copied. This must return no rows:

   ```sh
   homelab claude-sessions sql "SELECT n.path, n.generation, n.first FROM (SELECT path, generation, min(byte_offset) AS first FROM claude.codex_lines WHERE ingested_at >= '$T' GROUP BY path, generation) AS n LEFT ANTI JOIN (SELECT DISTINCT path, generation FROM claude.codex_lines WHERE ingested_at < '$T') AS o USING (path, generation) WHERE n.first > 0"
   ```

   A generation the backfill copied goes on above offset 0, and a new rollout
   starts a new generation at 0. A row here is a new generation that starts
   above 0: restore would write that rollout without its first lines. Use `T`,
   not `now() - INTERVAL 1 HOUR`: the last run of the old binary before step 1
   can fall inside that hour.
7. Delete the moved rows, as `default`:

   ```sql
   DELETE FROM claude.home_lines WHERE match(path, '^\\.codex/(sessions/.+/|archived_sessions/)rollout-[^/]*[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\\.jsonl$');
   ```

8. Start the timer again: `sudo systemctl start claude-sessions-ingest.timer`.
9. Run the rebuild drill as root, into a scratch home owned by wizard:

   ```sh
   homelab claude-sessions restore --user wizard --rebuild --home /var/tmp/drill/h --state /var/tmp/drill/state.json
   ```

   Expect `outcome=restored`, `refused=0` and `gapped=0`. One Pi main session,
   one `run-N/session.jsonl`, one artifact `.md` and one Codex rollout must be
   identical to the live files (`cmp`). None of the never-stored files may be
   there, `settings.json` must hold no `<redacted>`, and `trust.json` must be
   there. Then:

   ```sh
   homelab claude-sessions sql "SELECT 'pi' AS harness, count() FROM claude.pi_sessions UNION ALL SELECT 'codex', count() FROM claude.codex_sessions"
   homelab claude-usage --user wizard --since 2026-12-18
   ```

   The Pi cost for 2026-12-18 must match a sum by hand over the session files.

Rollback: until step 7 the rollout rows stay in `home_lines`. A rollback is a
revert commit on master, then `sudo systemctl start t3-provision-users.service`,
which builds the old binary again; reinstalling by hand does not hold, because
the next pass rebuilds from master. Codex lines that v0.70.0 stored in step 6
are in `codex_lines` only.

## Restore langfuse and netsec

Every backup since 2026-12-26 holds both databases whole, raw `netsec` tables
included; older ones hold only the `netsec` `*_hourly` rollups and no
`langfuse`. To look at one table, restore it beside the live one:

```sh
kubectl -n claude-sessions exec -it deploy/clickhouse -- bash -c \
  'clickhouse-client --password "$CLICKHOUSE_PASSWORD" -q "RESTORE TABLE netsec.technitium AS netsec.technitium_restore FROM Disk('"'"'backups'"'"', '"'"'<name>'"'"')"'
# drop it when done: DROP TABLE netsec.technitium_restore SYNC
```

To replace a whole database, stop its writers first, or what they write
during the swap is lost:

1. netsec: `kubectl -n netsec scale deploy/netsec-vector deploy/netsec-agh --replicas=0`
   and `kubectl -n netsec patch cronjob netsec-technitium -p '{"spec":{"suspend":true}}'`.
   langfuse: `kubectl -n langfuse scale deploy/langfuse-web deploy/langfuse-worker --replicas=0`.
   These are transient steps; step 3 puts back the values Terraform holds.
2. As `default` in the pod: `DROP DATABASE netsec SYNC`, then
   `RESTORE DATABASE netsec FROM Disk('backups', '<name>')`; the same for
   `langfuse`.
3. Start them again: `kubectl -n netsec scale deploy/netsec-vector deploy/netsec-agh --replicas=1`,
   `kubectl -n netsec patch cronjob netsec-technitium -p '{"spec":{"suspend":false}}'`,
   `kubectl -n langfuse scale deploy/langfuse-web deploy/langfuse-worker --replicas=1`.
   `homelab tf plan netsec` and `homelab tf plan langfuse` must then show no
   change.

`netsec-technitium` then copies the rows Technitium's Postgres log still holds
(14 days, ADR-0062) from where the restored table ends. Flows, EVE and Tetragon
events written between the backup and the restore are lost. For `langfuse`,
replay the sessions after the backup with the backfill
([session-viewer.md](session-viewer.md), "Rebuild after the viewer's data is
lost").

This was checked on 2026-12-26 on the throwaway server, a piece at a time as
above: `langfuse` whole, `netsec.technitium` and every other raw table whole
except `eve`, `tetragon` and `flows` (one day each), and every rollup, from an
incremental and its full. Rows before the cutoff and the hash of a sample day
matched live in every table.

## A backup from before 2026-12-26

Such a backup holds `claude.lines` as a table, with `blocks_mv` and the four
session views reading it (ADR-0063). Restore it as in "Replace the live
database", then split it the way it was done live on 2026-12-26, with ingest
stopped. Every statement runs as `default`; the DDL is in
`stacks/claude-sessions/files/schema.sql`.

1. `DROP VIEW claude.blocks_mv`, then
   `RENAME TABLE claude.lines TO claude.lines_old`.
2. Create `lines_in`, `lines_store`, `images`, `images_mv`, `lines_store_mv`,
   `images_dict` and the view `lines`. Leave `blocks_mv` out for now:
   `blocks` already holds the blocks of every old line, and the view would
   add them again.
3. Copy one week per INSERT, oldest first. `images_mv` skips an image already
   in `images`, but it reads `images` once per INSERT, so a week per INSERT
   keeps the repeats few; step 4 merges the rest.

   ```sql
   -- weeks: SELECT DISTINCT toMonday(ts) FROM claude.lines_old ORDER BY 1
   INSERT INTO claude.lines_in (<columns>)
   SELECT <columns> FROM claude.lines_old WHERE toMonday(ts) = '<week>'
   SETTINGS insert_deduplicate = 0, max_threads = 1, max_insert_threads = 1,
            min_insert_block_size_bytes = 8388608, min_insert_block_size_rows = 0,
            max_block_size = 256;
   ```

   `<columns>` is all 30 columns of `lines_old`, so the copy keeps the
   values computed at the first insert: `os_user, project,
   session_id, agent_id, file, byte_offset, raw, ingested_at, ts_hint, type,
   subtype, ts, has_own_ts, uuid, parent_uuid, cwd, git_branch, version,
   entrypoint, is_sidechain, is_meta, prompt_origin, is_tool_result, model,
   input_tokens, output_tokens, thinking_tokens, cache_read_tokens,
   cache_creation_tokens, duration_ms`. The small blocks keep memory low:
   on 2026-12-26 the 19 weeks of 4.77M lines took 28 minutes, and the
   largest week peaked at 1.6 GB. The new tables need about 55% of the old
   table's space while both exist; the volume grew from 45 to 68 GiB then.
4. `OPTIMIZE TABLE claude.images FINAL`, then
   `SELECT count() = uniqExact(hash) FROM claude.images` must print `1`.
5. Compare every row: for each week, join `lines_old` and the view `lines`
   on `(os_user, session_id, file, byte_offset, ingested_at)` and compare
   `sipHash128(raw)` and a `sipHash128` of the other columns. Every key must
   be on both sides with equal hashes. On 2026-12-26 all 4,768,974 rows
   matched.
6. Create `blocks_mv` from `schema.sql`, and the views `requests`,
   `sessions`, `model_costs` and `turns` with `CREATE OR REPLACE VIEW`.
7. `DROP TABLE claude.lines_old SYNC`, then start ingest again.

## Lost volume

If the PVC is gone, Terraform recreates it and the image's initdb creates an empty schema from `files/schema.sql`. Then follow "Replace the live database" above from its step 2 (`DROP DATABASE claude SYNC`, then `RESTORE DATABASE`), and "Restore langfuse and netsec". The empty schema already holds the Pi and Codex tables and the split into `lines_store` and `images`, so skip "Adding the Pi and Codex tables to a live store" and, for a backup taken since 2026-12-26, "A backup from before 2026-12-26".

## Before upgrading ClickHouse

Run the CronJob once by hand and check the new backup exists, as for rybbit (`docs/runbooks/restore-clickhouse.md`). Parts written by a newer release cannot be read by an older one.

```sh
kubectl -n claude-sessions create job --from=cronjob/clickhouse-backup backup-manual-$(date +%s)
```
