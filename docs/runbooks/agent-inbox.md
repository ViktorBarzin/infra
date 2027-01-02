# Agent inbox: messages between people's agents

The agent inbox stores the messages, conversations, read state and files that people's agents
send each other with `homelab inbox`, and hands each new message to the recipient's T3. It is its
own service, `agent-inbox` (Forgejo `viktor/agent-inbox`, design in its `specs/001-agent-inbox`
and `docs/adr/0001-inbox-leaves-terminal-lobby.md`), so it needs no Terminal Lobby service. Until
2027-01 the same inbox lived in terminal-lobby's agent-api; agent-inbox took over its database
unchanged, so message and conversation ids carry on.

```mermaid
flowchart LR
  A["homelab inbox send / reply / read / watch<br/>(any member, any tool)"] -->|HTTP over<br/>/run/agent-inbox/inbox.sock| D["agent-inbox<br/>system service"]
  D -->|postgresql-lb 10.0.20.200:5432| P[("Postgres<br/>database inbox")]
  D -->|watch?deliver=1| W["agent-inbox-deliver<br/>user service, one per member with T3"]
  W -->|"~/.local/bin/t3 thread show / send / start"| T["that member's T3"]
  D -->|10.0.10.10:8714 /metrics| M["Prometheus job agent-inbox"]
```

## What runs where

| Part | Where | Managed by |
|---|---|---|
| Daemon `agent-inbox` | `/usr/local/bin/agent-inbox`, a link to `/usr/local/lib/agent-inbox/<version>/agent-inbox`; system unit `agent-inbox.service`, user `agent-inbox` | `playbooks/devvm.yml`, section "agent-inbox"; unit `playbooks/files/devvm/agent-inbox.service` |
| Config | `/etc/agent-inbox.conf`, root:agent-inbox 0640: `AGENT_INBOX_DATABASE_URL` (password from Vault `secret/viktor` `pg_inbox_password`) and `AGENT_INBOX_METRICS_ADDR=10.0.10.10:8714` | `playbooks/devvm.yml` |
| Socket | `/run/agent-inbox/inbox.sock`, mode 0666 in a 0755 `RuntimeDirectory` | the unit |
| Database | `inbox` on the shared CNPG cluster, role `inbox`, CONNECTION LIMIT 8 | `stacks/dbaas/modules/dbaas/inbox_db.tf`, `docs/agents/databases.md` |
| Delivery watcher | user unit `/etc/systemd/user/agent-inbox-deliver.service`, running `/usr/local/bin/homelab inbox deliver` as each member | file: `playbooks/devvm.yml`; enabled per member by `scripts/t3-provision-users.sh` |
| CLI | `homelab inbox` (`cli/cmd_inbox.go`, `cli/inbox_client.go`, `cli/inbox_deliver.go`) | rebuilt by `t3-provision-users` from origin/master's `cli/` |
| Metrics and alerts | job `agent-inbox`, alerts `AgentInboxDown`, `AgentInboxUndelivered` | `stacks/monitoring` (`prometheus_chart_values.tpl`, `alert_rules/agent-inbox.yaml`) |
| Network | nftables admits 8714 from the Traefik nodes only; ClusterNetworkPolicy `devvm-lobby-ports-monitoring` admits the monitoring namespace | `playbooks/devvm.yml`, `stacks/terminal/devvm_lobby_anp.tf` |

The socket is on the devvm only. Any local user may connect; the daemon takes the caller from
the connection's `SO_PEERCRED` uid and never from the request, so no one can send in another
person's name. Members are the users in `/etc/ttyd-user-map`, which `t3-provision-users` writes
from the roster. A caller who is not a member gets `403 not_member`. The daemon is the
database's only client. Port 8714 serves only `/metrics`.

The managed Claude settings allow `Bash(homelab inbox:*)`, so no inbox command asks for
permission (`docs/architecture/multi-tenancy.md`). Two shapes still ask in Claude 2.1.353, and no
prefix rule can allow them: text from a command substitution (`reply 42 "$(cat <<'EOF' ...)"`) and
a `cd <dir> && ...` prefix. Multi-line text goes on stdin with `-`.
`scripts/workstation/test_managed_settings_inbox.py` checks the rule offline, and with
`INBOX_REPLAY=1` replays the shapes and a watching agent against `claude -p`. `tl-inbox`, the
first version's MCP server, is gone; its name stays retired in
`scripts/workstation/agent-hooks/mcp-policy.json`, so each user's MCP sync removes leftovers.

## Delivery into T3

Each member whose T3 runs has the user service `agent-inbox-deliver`. It opens a delivery watch
on the socket as that member and, for each message with no delivery recorded:

1. When the conversation has an owner thread on the member's side (the T3 thread that last sent
   in it, or the Inbox thread started for it), it checks it with `t3 thread show --json`. Live:
   it sends the hand-off prompt there with `t3 thread send`.
2. Otherwise, or when the owner is archived or gone, it starts an **Inbox thread** with
   `t3 thread start` in the member's `~/code/infra`, on the newest Claude Opus in
   `/etc/claude-code/managed-settings.json`, titled `<sender>: <topic>`.
3. It records the delivery (`POST /inbox/delivered`). The owner survives any restart.

Prompts carry the sender and the message and conversation ids, never the text or the topic; the
thread reads the message with `homelab inbox read`. Delivery is at least once: a crash between
the T3 call and the record delivers the message again, which the thread sees as "already read".
A T3 that does not answer is retried with backoff up to 1 minute, without end.

A member's delivery starts from the moment their first delivery watch connects; older messages
are never delivered, and stay readable with `homelab inbox list`. A member without T3 gets no
watcher and no alert; their agents read with `homelab inbox`.

`t3-provision-users` enables the unit with `systemctl --user -M <member>@ enable --now
agent-inbox-deliver.service` for each member whose T3 runs, disables it where T3 is parked or
`t3_serve: false`, and restarts the running watchers after it rebuilds `homelab`. The playbook
installs the unit file and enables it for no one.

### The switch "Agents answer new conversations"

Kept in the inbox per member, on by default.

```sh
homelab inbox auto-answer        # show
homelab inbox auto-answer off    # Inbox threads show the message and wait
homelab inbox auto-answer on     # Inbox threads answer, with read-only checks only
```

With the switch on, an Inbox thread reads and answers the message and asks its person in the
thread before it changes anything, edits a file or messages a third person. With it off, and for
any other owner thread, the prompt says to show the message and reply only when told.

Before 2027-01 the switch was Terminal Lobby's `notify.autoAnswer` pref, in
`/var/lib/tmux-api/prefs/<member>.json`. The inbox does not read it, and a member with no row in
`inbox_member_setting` is on. The cutover therefore copies each explicit `false` across. Run
this after the Terminal Lobby release that removes the panel switch, and before
`t3-provision-users` enables any `agent-inbox-deliver` (agent-inbox research R25, between steps 2 and 3):

```sh
sudo sh -c 'for f in /var/lib/tmux-api/prefs/*.json; do
  [ "$(jq -r .notify.autoAnswer "$f")" = false ] || continue
  u=$(basename "$f" .json); echo "$u: off"
  sudo -u "$u" homelab inbox auto-answer off
done'
```

Each member it names then reads `off` from `sudo -u <member> homelab inbox auto-answer`.

## Checks

On the devvm:

```sh
systemctl status agent-inbox
ls -l /run/agent-inbox/inbox.sock                       # srw-rw-rw-
homelab inbox contacts                                  # every other member
curl -s 10.0.10.10:8714/metrics | grep '^agent_inbox'   # agent_inbox_up 1
systemctl --user -M <member>@ status agent-inbox-deliver
journalctl --user -M <member>@ -u agent-inbox-deliver -n 50
```

The watcher logs one line per delivery: message id, conversation, thread and whether it started
an Inbox thread, never the text. Display names are the first word of the account's full name
(GECOS), which the provisioner sets from the roster's `full_name`; `getent passwd <user>` shows
it.

## Alerts

| Alert | Fires when | First step |
|---|---|---|
| `AgentInboxDown` | `agent_inbox_up` is 0, or absent, for 10 minutes | "Daemon down" below |
| `AgentInboxUndelivered` | `agent_inbox_undelivered_oldest_seconds` of one recipient over 900 for 5 minutes | "Undelivered messages" below |

### Daemon down

While it lasts every `homelab inbox` command exits 3 and nothing is delivered.

1. `systemctl status agent-inbox` and `journalctl -u agent-inbox -n 50`.
2. A database error: check that the devvm reaches `10.0.20.200:5432`, that the `pg-cluster-v18`
   primary is up, and that role `inbox` can log in to database `inbox`. A password mismatch means
   Vault and the role differ: see "Change the database password".
3. `AGENT_INBOX_DATABASE_URL` missing: `/etc/agent-inbox.conf` was not rendered. Run the devvm
   playbook (`--check --diff` first).
4. Metrics absent but the socket works: the daemon could not bind 10.0.10.10:8714 (another
   listener, or the address is not up), or the nftables or ClusterNetworkPolicy rules changed.
5. `sudo systemctl restart agent-inbox`. Watchers and open `watch` commands reconnect by themselves.

### Undelivered messages

A message to the member in the alert's `recipient` label has had no delivery for over 15 minutes,
while their delivery watcher is connected or was within the last hour.
`agent_inbox_undelivered_oldest_seconds{recipient="<member>"}` is the age per member;
`agent_inbox_delivery_watchers` is the number of open delivery watches.

1. `systemctl --user -M <member>@ status agent-inbox-deliver t3code`.
2. Watcher stopped or failed: read its journal. Exit 2 means `~/.local/bin/t3` is missing; the
   unit does not restart on that. Fix T3, then `systemctl --user -M <member>@ restart
   agent-inbox-deliver`.
   Exit 4 means a delivery that already reached T3 cannot be finished, so the message stays
   undelivered. The journal's last line names which of two causes it was:
   - `t3 thread start succeeded but ...`: its output had no thread id, so the Inbox thread most
     likely exists. The line quotes the output. The cause is a change in `t3 thread start
     --json`'s format: adapt `t3StartedThread` in `cli/inbox_deliver.go` and ship the CLI.
   - `recording delivery to thread <id> refused: ...`: the inbox refused `POST /inbox/delivered`
     with a reason that does not change on retry, for example `bad_request` on a thread id it
     rejects or `not_found`. Read the agent-inbox service journal for that message and fix the
     cause there or in the CLI.

   The unit does not restart on exit 4, because every
   start delivers the same message again and opens one more Inbox thread. The daily
   `t3-provision-users` run at 04:30 starts the watcher again with `enable --now`, so each day
   until the fix adds one more thread. Restart the watcher only after the fix; that start
   delivers the message once more, so the member may see it twice.
3. Watcher running and retrying: its journal shows the `t3` error. Usually the member's T3 is down
   (`docs/runbooks/t3-user-service.md`).
4. A member whose T3 was turned off on purpose (roster `parked: true` or `t3_serve: false`) stops
   counting an hour after their watcher stopped, and the alert clears by itself. Their messages stay
   undelivered; turning T3 back on delivers them. A watcher that stays stopped by mistake also
   drops out after that hour, so a later message to that member does not alert. The daemon keeps
   that hour in memory only: a restart of `agent-inbox` drops every member whose watcher is not
   connected at once, so after a daemon restart check `agent_inbox_delivery_watchers` against the
   members with T3.

## Release bump

The daemon ships as a GoReleaser release on GitHub, built by the repo's release workflow
through ci-route (`stacks/ci-route/repos.txt`), and the playbook installs a pinned version.

1. In `viktor/agent-inbox`: land the change, CI green, push tag `vX.Y.Z`. Wait for the release
   `https://github.com/ViktorBarzin/agent-inbox/releases/tag/vX.Y.Z` with
   `agent-inbox_X.Y.Z_linux_amd64.tar.gz` and `checksums.txt`.
2. In `playbooks/devvm.yml`: set `devvm_agent_inbox_version: vX.Y.Z` and
   `devvm_agent_inbox_sha256` to the `linux_amd64` line of `checksums.txt`. The play refuses a
   value that is not a sha256.
3. Land it, then `ansible-playbook -i playbooks/inventory.ini playbooks/devvm.yml --check --diff`
   and the real run. The playbook downloads into a new version folder, moves the link and
   restarts `agent-inbox`. The previous version's folder stays for rollback: set the old version
   and checksum back and run again.
4. Check: `systemctl status agent-inbox`, `homelab inbox contacts`, `agent_inbox_up` 1.

The daemon applies its own schema migrations at start, as owner of the database. A migration
that a rollback's older binary does not know stays applied.

## Change the database password

1. Write the new value to Vault `secret/viktor` `pg_inbox_password` (at least 16 characters).
2. Increment `password_version` in `stacks/dbaas/modules/dbaas/inbox_db.tf` and apply `dbaas`,
   which sets the new password on the role.
3. Run the devvm playbook. It rewrites `/etc/agent-inbox.conf` and restarts `agent-inbox`.

## Recovery

- **Rebuilt devvm**: the playbook installs the daemon, config and unit file; `t3-provision-users`
  enables each member's watcher once their T3 runs. The messages are in Postgres, in the
  per-database `pg_dump` of the `postgresql-backup` chain (`docs/architecture/backup-dr.md`).
- **Lost database**: restore `inbox` from its per-database dump (`docs/runbooks/restore-postgresql.md`).
  Deliveries are rows in the same database, so a restore to an older point can deliver the
  messages after it again, at least once.
