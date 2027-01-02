# The Precision linked environment

wizard's T3 on the devvm is linked to a T3 server on the Dell Precision 5530 in London, so wizard's agents can run threads on a Linux machine of their own, with a GPU and a private desktop per session. In T3 it is the environment "Precision": a delegated task or `t3_thread_launch` with its `environmentId` runs there. wizard's T3 apps (phone, desktop) can also add it as another machine, which puts it in their "Run on" list. The laptop is off by default; `homelab precision on` wakes it and `homelab precision off` switches it off. Decision: ADR-0071. The Windows sibling is `docs/architecture/t3-windows.md`.

The Precision keeps its other roles: it is the Physical node and Opportunistic worker `dell-worker` (ADR-0045, `docs/runbooks/physical-node.md`) and the Island of a Maintenance window (`docs/architecture/maintenance-window.md`). The Linked environment runs on the same worker Ubuntu, and when the laptop is on it joins the cluster as before.

## How it fits together

```
 devvm (10.0.10.10)                Sofia cluster                   London, Dell Precision 192.168.8.20
 +--------------------+   https    +---------------------------+   site    +------------------------------------+
 | wizard's T3        | ---------> | Traefik                   | --------> | nftables inet linked_environment   |
 | environment        |  split DNS | t3-precision.viktorbarzin |  tunnel   |   :3773 from 10.0.20.0/24,         |
 | "Precision"        |            | .me                       |  (Wi-Fi)  |   10.10.0.0/16, 10.0.10.10         |
 +--------------------+            |  devvm: t3-precision-devvm|           | T3 (t3code.service) as wizard-agent|
 | wizard's T3 apps   | ---------> |  apps: native carve-outs  |           |   Claude Code -> Pool, MCP desktop |
 | browser            | Cloudflare |  browser: Authentik       |           |   Agent screens: Xvnc :101-:140 on |
 +--------------------+            | Service + Endpoints       |           |   loopback, socket proxy on node IP|
          |                        +---------------------------+           | /home/wizard-agent on State volume |
          | VNC 5911-5950, devvm only                                      +------------------------------------+
          +--------------------------------------------------------------> (same laptop)
```
| Part | Source | What |
|---|---|---|
| Route | `stacks/t3code/precision.tf`, `stacks/t3code/main.tf` | `t3-precision.viktorbarzin.me`, `dns_type = "proxied"`, Service + Endpoints to `192.168.8.20:3773`, published like each user's T3 host (`docs/architecture/t3-user-service.md`). Three routes, see "Who reaches it". It answers 502 while the laptop is off |
| Settings | `playbooks/host_vars/dell-worker.yml`, `linked_environment` | the account and uid, whose credentials, T3 port, memory limit, t3os pin, VNC ports and the allowed sources |
| Install | `playbooks/physical-node.yml` section "i. agent", tasks in `playbooks/tasks/physical-node-agent.yml` | everything below. The account and its home bind mount are in the `binds` section |
| Account | the node | `wizard-agent` (uid 1001), no sudo, groups `render` and `video` for the GPU. Linger starts its user manager at boot |
| Home | the node | `/home/wizard-agent` is a bind mount of `/var/lib/state/home-wizard-agent`, on the LUKS State volume. `user@1001.service` has `RequiresMountsFor=` on it, and `t3code.service` asserts it is a mount point. The Tether stops `user@1001.service` and unmounts the home before it closes the volume |
| T3 | the node | upstream's per-user `t3code.service`, as on the devvm (`docs/architecture/t3-user-service.md`). Our settings are in `/etc/systemd/user/t3code.service.d/40-linked-environment.conf`: all interfaces on port 3773, `MemoryMax=24G`, `TMPDIR=~/.cache/tmp` |
| Busy query | the node | `/usr/local/bin/t3-active-threads wizard-agent` lists the threads with a running turn, the query of `t3-update`'s busy gate (`scripts/t3-user-service.sh`) |
| Agent screens | the node | files from the pinned t3os release (below) |
| Firewall | the node | `linked-environment-firewall.service` loads `/etc/nftables-linked-environment.nft`, table `inet linked_environment` |

## Who reaches it

| Client | Route | Gate |
|---|---|---|
| wizard's devvm T3 (the link) | IngressRoute `t3-precision-devvm`, `ClientIP(10.0.10.10)`, priority 2000, every path | T3's link tokens. The link calls `/oauth/mcp/register`, `/oauth/mcp/decision` and a token refresh with no `Authorization` header, which the carve-outs do not match, so it keeps its own route. The devvm resolves the host to Traefik's internal address, so its requests come from `10.0.10.10`; `ClientIP` reads the TCP peer, never `X-Forwarded-For` |
| wizard's T3 apps | IngressRoutes `t3-precision-native` and `t3-precision-native-ws`: the same carve-outs as each user's host (`local.t3_native_hosts` in `main.tf`) | T3's pairing code, then its bearer or DPoP tokens |
| a browser | Ingress `t3-precision` through Authentik forward-auth | Authentik admits only wizard (users-only entry in `stacks/authentik/forward-auth-apps.json`), then T3's own sign-in. No t3-dispatch and no `tl-proxy-secret`: the secret must never reach a user's process |

T3 on the laptop needs no setting for this: it reads the host and `X-Forwarded-Proto` of each request, and its firewall already admits Traefik's nodes.

## Power

The laptop is off by default and nothing switches it off on a timer. The verbs read the `precision` block of `maintenance-apps.yaml` (`plug_entity`, `agent_user`, `t3_url`):

| Command | What it does |
|---|---|
| `homelab precision on` | switches `switch.laptop_dock` on in HA London (BIOS WakeOnAc boots the laptop), waits up to 15 minutes for node `dell-worker` to be Ready, then up to 5 minutes for `https://t3-precision.viktorbarzin.me/.well-known/t3/environment` to answer |
| `homelab precision status` | prints the plug state, node Ready, whether T3 answers and the turns running there. Changes nothing |
| `homelab precision off` | runs `systemctl poweroff` over SSH, waits until the laptop is down, switches the plug off and waits for HA to report it off. It refuses while a T3 turn runs there, when it cannot tell whether one does, and while a Maintenance window or Drill batch is open or has not finished closing |

`on` and `off` hold the presence claim `host:dell-worker`. The agent that switched the laptop on switches it off when its work is done.

Nothing switches it on by itself. When the devvm's build gate makes a heavy build or test of wizard wait, its wait notice suggests running the work here instead (`build-gate run --offload-users=wizard`, `docs/architecture/devvm-build-gate.md`); the agent decides. A boot takes about a minute, so a short wait in the queue is often quicker.

In a Maintenance window, `end`, `abort` and every Drill ending run `precision-off` as before, but skip it while a T3 turn runs on the Precision, or when they cannot tell, and say that it stays on. Its agents then run `homelab precision off`.

## Agent screens

t3os (github.com/pingdotgg/t3os, MIT) is a desktop OS for agents. Its installer erases whole disks, and this disk also holds Fedora, Windows and the State volume, so the playbook installs only the Agent screen parts of one pinned release: `t3os_version` and `t3os_sha256` in `linked_environment`. It downloads the release asset `t3os.tar.gz`, checks its sha256, unpacks it under `/opt/t3os/<version>` and copies from `stick/root`:

- `desktop_mcp.py`, the desktop MCP server, registered as `desktop` in `~/.claude.json` of `wizard-agent`, so every Claude session there, T3's threads included, has it;
- `t3os-space` and the user service `t3os-spaced.service`, which runs only for the user in `/etc/t3os/settings`;
- the slice limit `t3os-space-.slice.d/90-limit.conf` (`MemoryMax=6G` per screen), the panel, theme and fonts;
- `/etc/claude-code/managed-settings.json`: t3os's file without its `t3os update` hook. Its `BASH_ENV` and SessionStart hook give each agent's shell its own screen's `DISPLAY`.

An agent session gets its screen on its first desktop tool call: a private Xvnc display `:100+N` with VNC port `5910+N`, N from 1 to 40. `t3os-spaced` removes it 30 minutes after the session's connection closes. Agents see their screen through the MCP server's screenshot tool. Google Chrome is not installed; agents use Playwright's browser.

Sysctls from t3os, in `/etc/sysctl.d/90-linked-environment.conf`: `vm.max_map_count=1048576`, `kernel.apparmor_restrict_unprivileged_userns=0` and `kernel.apparmor_restrict_unprivileged_unconfined=0` (browser sandboxes need unprivileged user namespaces). The inotify limits are left to the node: the `sysctl-inotify` DaemonSet (`stacks/monitoring/modules/monitoring/loki.tf`) sets them higher than t3os does on every node once its kubelet runs.

The node keeps `/tmp` in memory as hardening, where t3os puts it on disk. We keep the node's choice, and T3 gives agents `TMPDIR=~/.cache/tmp` on the encrypted home.

To watch a screen from the devvm, connect a VNC client to `192.168.8.20:<5910+N>` with the password in Vault `secret/precision-agent-screens`, key `vnc_password`. Xvnc listens on loopback; `agent-screen-proxy@<port>.socket` (`systemd-socket-proxyd`) exposes ports 5911-5950 on the node address. There is no web viewer.

A new t3os release comes as a weekly Renovate pull request that moves `t3os_version` and `t3os_sha256` together (`docs/architecture/automated-upgrades.md`, "Pins outside stacks"). After the merge, run the agent section of the playbook.

## Repos

Nothing is cloned ahead of time. An agent clones the repo it needs into `~/code` of `wizard-agent` when it needs it, with the git credentials below. The devvm's `~/code` is not mirrored, so a thread started on the Precision from a T3 app starts without a project until one is cloned and added (`t3 project add --title <name> ~/code/<repo>` as `wizard-agent`). Clone over https from `forgejo.viktorbarzin.me`; the account has no ssh config for `git.viktorbarzin.me`. An infra clone is unlocked with `git-crypt unlock <keyfile>`, the key being `secret/recovery/infra-git-crypt` field `git_crypt_key_b64` (base64), written to a mode-600 temp file that is deleted after. `~/code/infra` is cloned, unlocked and added as the project "infra".

## Credentials

`wizard-agent` gets wizard's devvm credential set, restored by the playbook from Vault with the operator's admin token. No value is in the repo.

| What | From |
|---|---|
| SSH, GPG, `.gitconfig`, `.git-credentials`, `gh`, admin `.kube/config` and the rest of the files | `workstation-creds.sh restore wizard --into <staging>`, from Vault `secret/workstation/wizard/files/*` (`docs/runbooks/devvm-credentials.md`). It writes only files the home does not have yet |
| Vault token | a periodic orphan token (`-period=768h`) with the policies `scripts/vault-token-renew.sh` gives wizard, kept alive by the `vault-token-renew` user timer |
| Claude Code on the Pool | Client key `secret/agent-pool` `client_key_wizard` in `~/.config/agent-pool/client-key`, settings written by `scripts/workstation/agent_pool_client.py`, URL `https://ai.viktorbarzin.me`. No Fallback proxy on this node |
| Agent keys | wizard's entries of `secret/claude-memory` and `secret/pages-publish` `api_keys`, in `~/.config/agents/keys.env` |

## Security boundaries

- **A taken laptop.** The credentials live only on the State volume, which opens only while the laptop reaches its Tang server in Sofia (ADR-0045). The plain root holds none.
- **The T3 port.** T3 listens on all interfaces; the firewall admits port 3773 only from Traefik's nodes (`10.0.20.0/24`), the pod network (`10.10.0.0/16`) and the devvm. Through Traefik, the native carve-outs skip Authentik, as on every user's T3 host, so T3's own pairing and tokens are the gate there; the default rate limit slows token guessing. Browsers pass Authentik (wizard only) first.
- **Agent screens.** The firewall admits ports 5911-5950 only from the devvm. The VNC password guards them too, but VNC auth reads only 8 characters, so the firewall is the real boundary.
- **The account.** No sudo. It holds wizard's admin credentials, so a thread there can do what wizard's agents do on the devvm. Only wizard gets an account.
- **Admins of the node.** Anyone with root on the laptop can read the open home.

## Link again

A link lasts 30 days from its last use. To link again, mint a pairing code as `wizard-agent` on the laptop and use it as wizard on the devvm:

```sh
ssh wizard@192.168.8.20 'sudo -iu wizard-agent ~wizard-agent/.local/bin/t3 auth pairing create --ttl 5m'
~/.local/bin/t3 environment link https://t3-precision.viktorbarzin.me --pairing-code <code> --access full-access
```

It shows as "Precision" in wizard's T3 (the playbook names it, `linked_environment.name`), with full access as the Windows environments have. Unlink it in T3's Settings, Sharing & access.

## Add it to a T3 app

With the laptop on (`homelab precision on`), mint a code on the laptop and add the machine in the app:

```sh
ssh wizard@192.168.8.20 'sudo -iu wizard-agent ~wizard-agent/.local/bin/t3 auth pairing create --base-url https://t3-precision.viktorbarzin.me --ttl 15m'
```

In the app, "Add to another machine" with the URL `https://t3-precision.viktorbarzin.me` and the code, or scan the link it prints. `t3 auth session list`, run the same way, shows the app's session. Revoke it in T3's Settings, Sharing & access, Authorized clients, on the Precision.

## Troubleshooting

| Symptom | Check |
|---|---|
| `t3-precision.viktorbarzin.me` answers 502 | the laptop is off or still booting: `homelab precision status`, then `homelab precision on`. `IngressUpstreamDown` skips these routes while node `dell-worker` is not Ready, and `ServiceMostly5xx` until it has been Ready for 15 minutes (T3 answers 502 for about a minute around each boot and shutdown), so a T3 app that keeps polling the switched-off or booting laptop raises no alert |
| `on` times out on node Ready | the GRUB default and the Tang unlock (`docs/runbooks/physical-node.md`, "Offline and back") |
| Node Ready, T3 does not answer | the State volume is closed, so the home is not mounted and `user@1001.service` waits: `findmnt /home/wizard-agent`, `systemctl status user@1001.service`, then `journalctl --user -M wizard-agent@ -u t3code` |
| `off` refuses with running turns | a thread still runs there; wait for it or stop it in T3. `status` lists them |
| `off` cannot tell whether a turn runs | `t3-active-threads` failed on the laptop; run it by hand over SSH |
| An agent's desktop tool fails | `systemctl --user -M wizard-agent@ status t3os-spaced`, and the slice's memory (6G per screen) |
| No VNC connection from the devvm | `systemctl status agent-screen-proxy@<port>.socket` and `nft list table inet linked_environment` on the laptop |
| The link is down during the outage Drill | expected: the cut drops the devvm's traffic until it ends |
| The app cannot reach the Precision | the laptop is off (502), or the request fell to the browser route: in Traefik's logs a router named `t3code-t3-precision-t3-precision-viktorbarzin-me` with a `T3Code/` user agent means a carve-out did not match |
