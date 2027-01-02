# terminal-api: Terminal Lobby's public machine API

`https://terminal-api.viktorbarzin.me` exposes Terminal Lobby's HTTP APIs to programs on the
internet that cannot use a VPN or a browser login. The first caller is Meta Muse, which runs in
Meta's cloud. The browser host `terminal.viktorbarzin.me` is separate and unchanged.

This is agent-api's only way in from outside the devvm. The earlier Headscale tailnet path
(node `koda`, the devvm's `tailscaled-agent` and its `tailscale serve` of `:8710`, and the `tag:muse`
grant to `devvm-tailnet:8710` in `stacks/headscale/acl.hujson`) was retired on 2026-10-02
([design](../plans/2026-10-02-muse-homelab-integration-design.md)).

- Config: `stacks/terminal/terminal_api.tf`, plus `playbooks/devvm.yml` (agent-api bind, nftables)
- Ban scenario: `viktor/terminal-api-auth-bf` in `stacks/crowdsec`
- Alerts: `TerminalApiAuthFailure`, `TerminalApiBlockedSurge` (Slack #alerts, security lane); `AgentApiDelegationUndelivered` (event lane, see [delegations.md](delegations.md))

## How a request is checked

```mermaid
flowchart TD
  C["client"] --> E["TP-Link, OPNsense rdr (IPv4) or routed to Traefik's IPv6 VIP (IPv6)"]
  E --> B["Traefik websecure: CrowdSec bouncer"]
  B --> H["identity headers removed, no proxy secret added"]
  H --> R["per-client rate limit 5/s burst 20, 10 concurrent"]
  R --> L["Lobby service: bearer token, sha256 digest, constant-time"]
```

A valid bearer token is the only credential. The host deliberately sends no `X-TL-Proxy-Secret`
and strips `X-Authentik-Username`, `X-Forwarded-User` and `X-TL-Proxy-Secret` from requests, so
the Lobby header login path cannot succeed here. Never add the `tl-proxy-secret` middleware to
these routes: with it, a forged identity header would be accepted as that user.

Callers today: `muse` and `homelab` (the CLI, over loopback). Caller tokens also pass
session-events' auth, so `/prompt/`, `/cancel/`, `/keys/` and `/answer-text/` accept them
(checked 2026-10-21).

A token acts as the OS user its entry maps to. `muse` maps to `wizard`, which has sudo, a
cluster-admin kubeconfig and a Vault token on the devvm (Viktor's decision, 2026-10-02).

## What is exposed

| Path | Backend | Notes |
|---|---|---|
| `/v1/*` | agent-api `10.0.10.10:8710` | conversations, messages, transcripts, tasks, delegation results, and `/v1/t3/tools[/<name>]`: T3's tools as plain REST, one POST per call (Muse's way into Viktor's T3; `t3_only` in `devvm_external_agents` stops a Caller opening tmux conversations) |
| `/mcp` (exact path) | agent-api `10.0.10.10:8710` | MCP pass-through to the caller's own T3 (terminal-lobby ADR-0046); bearer token required; long-poll transport, so `t3_thread_wait` can hold up to 300 s |
| `/openapi.json` (exact path) | agent-api `10.0.10.10:8710` | the API description; served without a token, holds routes and no data |
| `/api/sessions/*` | tmux-api `:7684` (prefix stripped) | except `/metrics`, `/health`, `/push*`, `/internal/*`, which need no login |
| `/events/` `/prompt/` `/cancel/` `/earlier/` `/result/` `/pane/` `/keys/` `/commands/` `/search/` `/answer-text/` `/answer/` `/model/` | session-events `:7685` | `/keys/` and `/pane/` type into tmux panes |
| `/files/*` | file-api `:7686` | |
| `/skills`, `/skills/*` | skills-api `:7688` | |

Not exposed: ttyd (`/`, `/ws`, `/token`, an interactive shell), clipboard-upload (it parses the
upload body before checking auth), static assets, build stamps, agent-api `/health` and agent-api
`/metrics`.
Unmatched paths reach the catch-all route, which answers every path with 404, `GET /health`
included. Check a real route instead: `/openapi.json` with no token.

## Calling it

```sh
curl https://terminal-api.viktorbarzin.me/openapi.json   # no token needed
curl -H "Authorization: Bearer $TOKEN" https://terminal-api.viktorbarzin.me/v1/conversations
curl -H "Authorization: Bearer $TOKEN" https://terminal-api.viktorbarzin.me/api/sessions/whoami
```

Muse's token: `vault kv get -field=agent_api_muse_token secret/terminal-lobby`.

A client generated from `/openapi.json` takes its base URL from the document's first `servers`
entry, which is `https://terminal-api.viktorbarzin.me` (the second is loopback on the devvm). Check
it with `curl -s https://terminal-api.viktorbarzin.me/openapi.json | jq -r '.servers[0].url'`; an
older terminal-lobby build still answers `http://{host}:8710`, the retired tailnet address.

Long waits: agent-api's `?wait=N` (send-and-wait on messages, long-poll on tasks, N up to 300 s)
holds the request open. The `/v1/` route therefore uses the ServersTransport
`terminal-api-longpoll` (response-header timeout 330 s); the cluster-wide default is 30 s and
would turn every longer wait into a 504. Held requests count against the in-flight cap (10 per
client address).

## Source addresses

Any address may reach the token check. There is no source-IP allowlist, by Viktor's decision on
2026-10-07.

Muse egresses through shared networks it does not control, and its address changes on nearly every
request: Cloudflare WARP (`2a09:bac0::/29`) until 2026-10-02, Fastly (`2a04:4e41::/32`) from
2026-10-04. The allowlist that existed from 2026-10-02 to 2026-10-07 listed WARP and mx2. It
admitted every other WARP user, so it never identified Muse, and when Muse moved to Fastly it
refused every request with a 403 before the token was checked. The bearer token, about 288 bits,
is what identifies Muse.

Per-address defences still apply: the CrowdSec bouncer, the 401 ban scenario and the rate limit.
They slow a scanner that keeps one address, and cannot stop a caller that rotates through a shared
range. An address in Meta's space hits CrowdSec's static Meta ban (`meta-asn.txt` in
`stacks/crowdsec/modules/crowdsec/main.tf`); Muse's WARP and Fastly addresses are not in that list.

## Add, rotate or revoke a caller

Callers are `devvm_external_agents` in `playbooks/devvm.yml`; each token is Vault
`secret/terminal-lobby` field `agent_api_<name>_token`.

- Add: add the entry, write a token of at least 32 random URL-safe characters to Vault, run the
  playbook. Give the token to the caller out of band.
- Rotate: write a new token to Vault and run the playbook. The old token stops working when the
  tokens file is rewritten.
- Revoke now: remove the entry (or `scripts/agent-api-kill <name>`) and run the playbook.
- If the token may have leaked: revoke first, then check `homelab logs query '{namespace="traefik"} |= "terminal-api"' --since 24h`
  and the agent-api trace in Loki for what it was used for.

Three optional keys on an entry: `delegation_creator: true` lets that Caller create Delegations
(it feeds `TL_DELEGATION_CREATORS`), and `token_file` installs the plaintext token for `os_user`
at 0600, for a Caller that runs on the devvm itself. The `homelab` entry uses both: it is the
homelab CLI's own credential for `homelab delegate`, used over loopback rather than through this
endpoint.

`pin` sets `model`, `effort` and `permission_mode` on every conversation that Caller creates,
replacing what it sends (it feeds `TL_CALLER_PINS`). `inherit` means the box default:
managed-settings for model and effort, bypass for the mode. Muse's entry is
`model: inherit, effort: inherit, permission_mode: bypassPermissions`, set on 2026-10-09 because
Muse's own client sent `claude-opus-5` and `permission_mode=default` (manual mode), and that
client lives in Muse's VM. agent-api logs each override as `<caller> asked for ... pinned to ...`.

## Delegations

Muse also receives work from the homelab: `homelab delegate muse "<task>"` sends it a WhatsApp
message carrying the task and a callback address on this endpoint,
`POST /v1/delegations/{id}/result`, which Muse calls with its usual token.
`TL_AGENT_PUBLIC_URL` in `/etc/terminal-lobby.local.conf` sets the base URL written into that
message. Setup, caps, expiry and the `AgentApiDelegationUndelivered` alert:
[delegations.md](delegations.md).

## When the alerts fire

| Alert | Meaning | First checks |
|---|---|---|
| `TerminalApiAuthFailure` | a Lobby service logged `auth: invalid bearer token`: a token was presented and matched no entry | Was the token rotated without updating the caller? Route: `homelab logs query '{unit="agent-api.service"} \|= "invalid bearer"'`; source address: the 401s in the Traefik access log |
| `TerminalApiBlockedSurge` | sustained 403s: CrowdSec is refusing someone in volume | Sources in the access log; `cscli decisions list` in the crowdsec LAPI pod |

`TerminalApiAuthFailure` is a Loki-ruler rule (`loki.tf`, group "Terminal Lobby API"), not a
Prometheus one, because Traefik's 401 count includes scanners that send no token at all. Those
log `no bearer credential` and do not fire it.

A caller that gets 5 401s within about a minute (a bad token or none) is banned by CrowdSec for the default
duration. To lift a ban on a legitimate caller:
`kubectl -n crowdsec exec deploy/crowdsec-lapi -- cscli decisions delete --ip <addr>`.

## Defence in depth around the devvm ports

- devvm nftables: `7681`, `7690` (acd-demux, `stacks/ac`; until 2026-11-01 also the lobby's
  retired T3 view sidecar `tl-t3-view`), `8710` and `3773-3780` (each user's T3 server and `t3-dispatch`, behind
  `t3.viktorbarzin.me` and `t3-<user>.viktorbarzin.me`, see `stacks/t3code`) accept only the
  Traefik node addresses (every worker, 10.0.20.101-105: node1 runs Traefik when the other
  nodes are full) and loopback; the Lobby ports are dropped on IPv6. `t3-dispatch` also
  requires the lobby proxy secret (`/etc/t3-dispatch.env`).
- devvm nftables, forward hook: a port published with `docker run -p` is reachable only from the
  devvm itself. A connection DNATed into `docker0` or a `br-*` bridge from anywhere else is
  dropped. Added on 2026-10-02 after a month-old test container (`tl-live`) was found publishing
  an unauthenticated ttyd on `0.0.0.0:18099`, which every pod could open. IPv6 published ports go
  through docker-proxy on the input path and are not covered by this rule. Tests:
  `sudo bash scripts/test-devvm-lobby-nftables.sh`.
- ClusterNetworkPolicy (`policy.networking.k8s.io/v1alpha2`, tier `Admin`) `devvm-lobby-ports` (priority 10): no namespace except `traefik` may reach
  `10.0.10.10` on 3773-3780, 7681, 7683-7688, 7690 or 8710. `devvm-lobby-ports-headscale` (priority 11) lets
  `headscale` reach only 7681 (subnet-router probe), `devvm-lobby-ports-monitoring`
  (priority 12) lets `monitoring` reach only 7684 and 8710 (tmux-api and agent-api `/metrics`;
  the policy is L4, so it admits every path on 8710, where everything but `/metrics` and
  `/health` needs a bearer token), and
  `devvm-lobby-ports-t3code` (priority 13) lets `t3code` reach only 3773 (`t3-probe`'s leg on
  wizard's `t3 serve`). Each observer namespace has
  its own policy, since one shared policy lets every namespace in it reach every port any of them
  needs. Needed because Calico SNATs pod egress to the node address, which the nftables rules
  admit. The policy data is in `stacks/terminal/devvm_lobby_anp.tf`, and
  `tests/devvm-lobby-anp.test.sh` checks who reaches which port.
  These were AdminNetworkPolicies (`v1alpha1`) until 2026-10-17. Calico 3.32 stopped enforcing
  ANP/BANP, so after the 3.33 upgrade on 2026-10-12 they did nothing and every pod reached ttyd
  again (infra#123). The three leftover v1alpha1 objects were deleted on 2026-11-11 (infra#124),
  so `kubectl get anp` is empty and `kubectl get clusternetworkpolicies` is the one to read. Verify enforcement with a live probe, not just by checking that the object
  exists: from a pod in any other namespace, `wget -T5 http://10.0.10.10:7681/` must time out.

## Agent inbox

agent-api also keeps terminal-lobby's agent inbox (terminal-lobby `specs/001-agent-inbox`,
ADR-0052): messages, conversations, read state and files that people's agents send each other.
It stores them in the `inbox` database on the shared Postgres (role `inbox`,
`stacks/dbaas/modules/dbaas/inbox_db.tf`, `docs/agents/databases.md`), reached through
`postgresql-lb` 10.0.20.200:5432, and it is that database's only client. The connection string is
`TL_INBOX_DATABASE_URL` in `/etc/terminal-lobby.local.conf`, which `playbooks/devvm.yml` renders
from Vault `secret/viktor` `pg_inbox_password`. Without it agent-api serves no inbox.

People and agents use `homelab inbox` (`contacts`, `send`, `reply`, `list`, `read`, `watch`),
which talks HTTP over the Unix socket `/run/agent-api/inbox.sock`. The socket exists only when
`TL_INBOX_DATABASE_URL` is set and the database answered at start. It is on the devvm only, so it
is not reachable through `terminal-api.viktorbarzin.me`, port 8710 or nftables. It is mode `0666`
in a `0755` `RuntimeDirectory`: any local user may connect, and agent-api takes the sender from
the connection's `SO_PEERCRED` uid, never from the request. Members are the users in
`/etc/ttyd-user-map`. tmux-api delivers new messages into T3 (see "Delivery into T3" below); a
session outside T3 that wants to wait for a reply runs `homelab inbox watch` itself. The managed Claude settings allow
`Bash(homelab inbox:*)`, so no inbox command asks for permission. Two shapes still ask in Claude
2.1.353, and no prefix rule can allow them: text from a command substitution
(`reply 42 "$(cat <<'EOF' ...)"`) and a `cd <dir> && ...` prefix. Multi-line text goes on stdin
with `-`. `scripts/workstation/test_managed_settings_inbox.py` checks the rule offline, and with
`INBOX_REPLAY=1` replays the shapes and a watching agent against `claude -p`. `tl-inbox`, the first version's MCP
server, has left the package; its name stays retired in
`scripts/workstation/agent-hooks/mcp-policy.json`, so each user's MCP sync removes leftovers.

The lobby's sidebar bell shows the same inbox (terminal-lobby spec 001, User Story 8): an unread
count, the conversations, a reply box and "Pass to session". tmux-api serves it under
`/api/sessions/inbox/` and reaches the socket as the signed-in person through a child
`sudo -n -u <user> tmux-api -privop inbox-bridge`, so agent-api sees that person's uid. tmux-api also
keeps one `watch` per member open and sends a web push of kind `inbox` for each new message. The
grant comes from `/etc/sudoers.d/ttyd-users`, which `roster_engine.py` generates: each per-user
line names `/usr/local/bin/tmux-api` beside file-api, session-events and skills-api. Without that
binary in the grant the bell shows no inbox for anyone except the service user.

### Delivery into T3

A second watch per member feeds delivery (terminal-lobby spec 001, User Story 9, ADR-0056); only it resumes from `lastMessage`.
`homelab inbox send` and `reply` run inside a T3 thread record `T3CODE_THREAD_ID`, and print
`Replies come back to this thread.` instead of a watch command. For each new message tmux-api
picks one target, in this order:

1. The recipient has no T3 server: the bell only.
2. The recipient's latest message in that conversation came from a T3 thread, the Conversation
   owner: the message is queued into that thread. A thread the person started asks them before
   replying; an Answer thread answers.
3. The recipient last sent outside T3 (lobby panel, Pi, Codex, a terminal): the bell only.
4. The conversation already has an Answer thread: it goes there.
5. The other person started the conversation and the recipient's `notify.autoAnswer` pref is on
   (the default; the bell panel's "Agents answer new conversations" toggle): tmux-api opens an
   Answer thread in the recipient's `~/code/infra` on the newest Opus in
   `/etc/claude-code/managed-settings.json`. It answers and makes only read-only checks.
6. Otherwise the bell only.

An archived or deleted owner thread sends the message to the bell. Delivery sends no extra push.
The prompt names only the sender and the message and conversation ids; the thread title alone
holds the topic.

State is one file per member, `/var/lib/tmux-api/inbox-delivery/<os user>.json` (directory 0700,
file 0600; `TMUX_API_INBOX_DELIVERY_DIR` moves it): `lastMessage`, the highest message id handled,
and `threads`, each conversation id's Answer thread. After a restart the watch resumes after
`lastMessage`. With no file the watch starts from now, so the first start opens no thread for old
messages. tmux-api writes `lastMessage` before it sends, so a crash leaves a message at the bell
and never delivers it twice. A T3 that does not answer is retried for up to 1 hour, then the
message stays at the bell. A refusal from T3, or a send that may have reached T3 (a timeout, a
dropped reply), is not retried: the message stays at the bell.

Checks: `journalctl -u tmux-api | grep 'inbox delivery:'` logs each delivery (`message N to
<user>'s thread T`, `started Answer thread T`) and each fall-back to the bell with its reason. A
line `corrupt /var/lib/tmux-api/inbox-delivery/<user>.json` means tmux-api moved the file to
`<user>.json.corrupt` and started that member fresh: the watch starts from now, and a message in
a conversation whose Answer thread had not replied yet finds the same thread again through its
launch id.

Checks, on the devvm: `ls -l /run/agent-api/inbox.sock` shows `srw-rw-rw-`, and
`homelab inbox contacts` lists the other members. Each display name is the first word of the
account's full name (GECOS), which the provisioner sets from the roster's `full_name`; a member
without one shows the account name, and `getent passwd <user>` shows the field. `tl_inbox_up` on agent-api's `/metrics` is 1
while the socket serves and the last database ping succeeded; alert `TLInboxDown` fires after 10
minutes at 0. Then read `journalctl -u agent-api | grep inbox`, and check that the devvm reaches
`10.0.20.200:5432` and that role `inbox` can log in to database `inbox`.
