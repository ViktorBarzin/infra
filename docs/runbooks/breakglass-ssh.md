# Runbook: Break-glass SSH

Cold-survivable, brute-force-proof SSH onto the home LAN for when the Kubernetes
cluster and its remote-access tunnels (Headscale, cloudflared) are down but the
**Proxmox host + edge router are up**. Redesigned 2026-06-11 — the previous
port-knock design is decommissioned (see "History" below).

## Model (as built)

```
phone or laptop (anywhere) ── WireGuard UDP 51830 ──▶ Sofia Flint 192.168.1.1 (bgwg)
                                                        │ zone bgwg → lan only
                                                        ▼
                                              Proxmox host 192.168.1.127
                                                sshd :52222 (key-only, break-glass key ONLY)
                                                sshd :22    (root's LAN-admin keys)
                                                → full LAN via ssh -J / ssh -D
```

- **No public SSH.** The Flint's public `tcp/52222` forward was closed on
  2026-12-23 (step 7 of `docs/plans/2026-12-15-sofia-network-simplification.md`).
  The way in is the break-glass WireGuard on the Flint (below). WireGuard answers
  nothing without a valid peer key, so a scan sees a closed port.
- **Key-only** on `:52222`. It trusts **only** the keys in
  `/root/.ssh/authorized_keys.breakglass`, separate from root's normal
  LAN-admin keys, so they are independently revocable. That file holds the
  laptop and phone key below and, since 2026-12-26, the two keys of the OCI
  break-glass host (`from="192.168.1.1"`, placed by `playbooks/pve-host.yml`
  tag `breakglass-host`; `docs/runbooks/breakglass-host.md`).
- **Second way in:** the break-glass host, a Claude Code and T3 server in
  Frankfurt that reaches this LAN over Viktor's tailscale.com tailnet through
  the Flint's subnet route. It needs no WireGuard client on the phone, only
  the Tailscale app: `docs/runbooks/breakglass-host.md`.
- **Rate limit and fail2ban** on the Proxmox host stay; they apply to sources
  outside `192.168.1.0/24` and `10.0.0.0/8`, which bgwg peers (`172.31.254.0/24`) are.
- **No dependency on the cluster or OPNsense**: the Flint ends the tunnel and
  the Proxmox host is on its LAN.
- **A login alerts.** PVE sees the peer's tunnel address (`172.31.254.x`), which
  is outside the `PVEsshLoginFromUnexpectedIP` allowlist, so every break-glass
  login posts that critical alert to `#alerts`. That is intended.

## Secrets (Vault `secret/viktor`)

| Key | Use |
|---|---|
| `breakglass_ssh_pubkey` | authorized on the host (`authorized_keys.breakglass`) |
| `breakglass_ssh_privkey` | the private key (also on your laptop at `~/.ssh/breakglass_ed25519`, and in Vaultwarden as "breakglass ssh key", whose offline cache keeps it reachable when the cluster is down) |

The key has **no passphrase** (so it works in a true cold event without anything
to recall). Treat the private key as the sole credential — guard the laptop copy.

> Leftover: `breakglass_knock_sequence` is dead (knock decommissioned). It is
> inert; remove it when you have a Vault token with the `patch` capability
> (`vault kv patch` / merge-patch — the everyday token lacks it).

## Connect

Bring up the break-glass WireGuard first (below). Then, with this client
`~/.ssh/config`:

```
Host breakglass
    HostName 192.168.1.127                # over the bgwg tunnel
    Port 52222
    User root
    IdentityFile ~/.ssh/breakglass_ed25519
    IdentitiesOnly yes
```

```bash
ssh breakglass                              # shell on the Proxmox host
ssh -J breakglass root@10.0.20.1            # jump to OPNsense (or any LAN host)
ssh -D 1080 breakglass                      # SOCKS5 → reach any internal IP
```

## Break-glass WireGuard on the Flint

The way in since 2026-12-23, when the public `:52222` forward closed. Built
2026-12-15. The Flint ends the tunnel itself, so it works with OPNsense and the
cluster down.

| | |
|---|---|
| Endpoint | `vpn.viktorbarzin.me:51830` (UDP; Cloudflare DNS-only record of the WAN address 176.12.22.76) |
| Flint side | interface `bgwg`, 172.31.254.1/24, firewall zone `bgwg` (input accept, forward to `lan` only), rule `Allow-Breakglass-WG`; all declared in `scripts/sofia-flint/provision.sh`. Not GL's `wireguard_server`, which owns 51820 and which GL's UI rewrites |
| Reaches | the Flint (`ssh root@192.168.1.1`) and its `lan` zone: the Proxmox host's SSH on 22 and 52222, the NAS. Not the networks behind OPNsense: since ADR-0049 its IPv4 WAN rules admit the home LAN `192.168.1.0/24` only. No masquerade: LAN hosts send replies to their default route, the Flint |
| Peers | `phone` 172.31.254.2 (`BREAKGLASS_PEERS` in `provision.sh`) |
| Secrets | Vault `secret/viktor`: `sofia_breakglass_wg_flint_private_key`, `sofia_breakglass_wg_flint_public_key`, `sofia_breakglass_wg_<peer>_private_key`, `sofia_breakglass_wg_<peer>_public_key`, `sofia_breakglass_wg_phone_config` (the full client config). Vaultwarden item `sofia-breakglass-wg` holds the phone config in its password field, so its offline cache has it when the cluster is down |

The phone's client config routes only 192.168.1.0/24 and 172.31.254.1 through the
tunnel and sets no DNS: use the addresses in the cheat sheet below. To import it,
make a QR code on the devvm and scan it in the WireGuard app:
`vault kv get -field=sofia_breakglass_wg_phone_config secret/viktor | qrencode -t ansiutf8`.

**Add a peer:** `wg genkey | tee k | wg pubkey`, store both halves as
`sofia_breakglass_wg_<name>_private_key` and `_public_key` with `vault kv patch`
(from `@file`, never on the command line), add `<name> 172.31.254.<n>` to
`BREAKGLASS_PEERS`, run `provision.sh`. A peer no longer listed is removed.

**Check:** `ssh root@192.168.1.1 wg show bgwg` (latest handshake per peer). To
test from outside without the phone, add a temporary peer live with
`wg set bgwg peer <pub> allowed-ips 172.31.254.250/32`, bring up a matching
interface on mx2 (`docs/runbooks/external-vantages.md`) with routes for
192.168.1.127/32 and 192.168.1.1/32 only (mx2's own `wg0` carries 10.0.20.1),
connect to `192.168.1.127:52222`, then remove the peer with
`wg set bgwg peer <pub> remove`.

## Reaching your terminal sessions when the lobby is down

`terminal.viktorbarzin.me` needs Traefik, Authentik and MetalLB. All three are in
the cluster, so an ingress outage takes the lobby with it. The tmux sessions
themselves are not in the cluster: they run on the devvm and survive it.

```bash
ssh -J breakglass wizard@10.0.10.10     # cold path, cluster down
ssh wizard@10.0.10.10                   # from the LAN or either WireGuard tunnel
tmux ls                                 # the same sessions the lobby lists
tmux attach -t <name>
```

One thing to know before you need it: the lobby and SSH share a single tmux
server on `/tmp/tmux-1000/default`, so an attach here lands you in the same pane
the browser shows, with the same scrollback and the same running agent. Detach
with `C-b d` rather than killing the pane.

These paths look equivalent and are not:

| path | terminates | survives a cluster outage |
|---|---|---|
| break-glass WireGuard `:51830` → Proxmox `:52222` → devvm | Flint, then Proxmox host | yes, while OPNsense is up for the devvm hop |
| WireGuard `:51821` (site-to-site, OPNsense) | OPNsense | yes |

The in-cluster roaming WireGuard on `:51820` was retired on 2026-12-15; a
client still configured against it reaches nothing.

### What is deliberately not a break-glass path

Until 2026-09-11 the devvm's lobby ports answered anyone who could reach them.
The five HTTP services (7683-7688) and ttyd (7681) take an identity from the
`X-Authentik-Username` header, they bind every interface because Traefik runs
off-host, and the box had no packet filter, so a single curl from the LAN or
either tunnel was a shell as any mapped user, with nothing in Authentik to show
for it. Verified against the live box, then closed:

- The five HTTP services demand `X-TL-Proxy-Secret`, which only Traefik sends
  (`tl-proxy-secret` middleware in `stacks/terminal`, secret in Vault at
  `secret/terminal-lobby`).
- ttyd takes one identity header and has nowhere to check a second, so the
  nftables table in `playbooks/devvm.yml` restricts 7681 to the Traefik node
  addresses and loopback.

Both halves read the same Vault key, so rotating it means writing that key and
re-running both. Apply the stack **before** the playbook: the box must not start
demanding a header the proxy has not started sending.

An unauthenticated port is not a break-glass path, because it helps whoever
finds it more than it helps you. The break-glass is this runbook: a key you hold,
on a port that depends on nothing in the cluster.

## Cold-event IP cheat sheet (cluster DNS is down)

| Host | IP |
|---|---|
| Proxmox host | `192.168.1.127` |
| OPNsense (edge firewall) | `10.0.20.1`, `10.0.10.1` (WAN `172.31.255.2` on the transit link to the Flint since 2026-12-16); GUI `https://10.0.10.1:8443` |
| k8s API | `10.0.20.100` |
| Synology NAS | `192.168.1.13` (reach via `ssh -J breakglass`) |
| devvm (terminal lobby, tmux sessions) | `10.0.10.10` |
| edge router | `192.168.1.1` |

## Deploy / re-provision the host config

Source of truth lives in `infra/scripts/`. To (re)deploy:

```bash
# 1. break-glass key authorized for the exposed port
PUB="$(vault kv get -field=breakglass_ssh_pubkey secret/viktor)"
ssh root@192.168.1.127 "printf '%s\n' '$PUB' > /root/.ssh/authorized_keys.breakglass && chmod 600 /root/.ssh/authorized_keys.breakglass"
# ...which drops the break-glass host's keys; put them back:
ansible-playbook -i playbooks/inventory.ini playbooks/pve-host.yml --tags breakglass-host

# 2. sshd drop-in (dual-port, Match-isolated) — validate before reload (anti-lockout)
scp scripts/sshd-10-breakglass.conf root@192.168.1.127:/etc/ssh/sshd_config.d/10-breakglass.conf
ssh root@192.168.1.127 'sshd -t && systemctl reload ssh'

# 3. firewall (rate-limit) + boot unit
scp scripts/breakglass-firewall.sh root@192.168.1.127:/usr/local/sbin/breakglass-firewall.sh
ssh root@192.168.1.127 'chmod 0755 /usr/local/sbin/breakglass-firewall.sh && systemctl enable --now breakglass-firewall.service'

# 4. fail2ban jail
scp scripts/fail2ban-breakglass-sshd.local root@192.168.1.127:/etc/fail2ban/jail.d/breakglass-sshd.local
ssh root@192.168.1.127 'systemctl restart fail2ban && fail2ban-client status sshd'
```

The `breakglass-firewall.service` unit (oneshot, `RemainAfterExit=yes`,
`Before=network-online`-ish ordering) is a manual host unit — recreate it if the
host is rebuilt:

```ini
[Unit]
Description=Break-glass base firewall (key-only SSH on :52222)
After=network-pre.target
Wants=network-pre.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/breakglass-firewall.sh
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
```

## Edge-router forward (closed 2026-12-23)

The Flint has no forward to the Proxmox host. The public `tcp/52222` rule
(`breakglass_ssh_52222` in GL's page Security > Port Forwarding) was deleted in
step 7 of `docs/plans/2026-12-15-sofia-network-simplification.md`, and
`scripts/sofia-flint/provision.sh` now warns if a forward to the home LAN
appears, since none is in `nat_port_forwards.yml`. Do not add it back: use the
break-glass WireGuard. Router password: Vault `secret/viktor` key
`flint_sofia_root_password`, Vaultwarden item `flint-sofia`.

## Rotate / revoke

- **Revoke instantly:** remove the line from `/root/.ssh/authorized_keys.breakglass`.
  Leave the `breakglass-host->...` lines unless you mean to cut off the break-glass
  host too (its own revocation: `docs/runbooks/breakglass-host.md`).
  The same public key is also in `/root/.ssh/authorized_keys` for LAN logins; remove it there too.
- **Rotate the key:** `ssh-keygen -t ed25519 -a 100 -f ~/.ssh/breakglass_ed25519`,
  `vault kv patch secret/viktor breakglass_ssh_privkey=@... breakglass_ssh_pubkey=...`,
  redeploy step 1 above. Add the new key next to the old one, test `ssh -p 52222` with it over the bgwg tunnel,
  then remove the old line from both authorized_keys files. Update the Vaultwarden item
  (`homelab vault put "breakglass ssh key" --update --from-kv 'secret/viktor#breakglass_ssh_privkey'`)
  and the laptop copy.
- **Router reset:** the next `provision.sh` run (CI, hourly) puts bgwg and its peers back.

## History

- **2026-05-30:** original design — key-only SSH on `:52222` gated behind a
  **UDP port-knock** (knockd). Decommissioned 2026-06-11: the knock added no real
  security (the SSH key already makes the port brute-force-proof) and its only
  benefit — hiding the port — came at the cost of a **circular dependency**: the
  knock sequence lived only in in-cluster Vault, unreachable in the exact
  cold/away scenario break-glass exists for. That caused a real lockout. The
  knockd package + config + the legacy Synology SSH forward (ext 3333 → .13:22)
  were removed.
- **2026-12-23:** the public `:52222` forward closed. Break-glass goes over the
  Flint's WireGuard `bgwg` (UDP 51830), built 2026-12-15 (ADR-0049, step 7 of
  `docs/plans/2026-12-15-sofia-network-simplification.md`).
