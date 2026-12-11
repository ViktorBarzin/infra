# ha-fleet

Home Assistant boxes (Dell Wyse 5070) at client sites. Clients and the
Installer reach each box at its own hostname through Cloudflare. Admins reach
it over the tailnet. A box installs and configures itself from one allow-list
entry. Design: https://pages.viktorbarzin.me/shared/2026-12-08-ha-fleet/
(`docs/plans/2026-12-08-ha-fleet-design.md`).

## Parts

| part | where | what it holds |
|---|---|---|
| boot server | Cloud App `fleet-boot` (repo `viktor/fleet-boot`), https://fleet-boot.viktorbarzin.me | allow-list, install script, one-time bundle claim, enrollment notices to Slack #alerts |
| fleet playbook | public repo `ha-fleet/fleet` | USB stick image, unattended install template, `site.yml` the boxes pull every 30 minutes |
| per-site resources | `stacks/ha-fleet` | one Cloudflare Tunnel and hostname per element of the site's `tunnels` list, private repo `ha-fleet/site-<slug>` and its deploy key, the site's HA admin login and Installer login, one login-flow rate limit per zone |
| Cloudflare token | `stacks/cloudflared` (`ha-fleet-token.tf`) | the scoped token of the first connection: Tunnel Write on the account; DNS Write, Zone WAF Write and Zone Read on `viktorbarzin.me` |
| tailnet rules | `stacks/headscale/acl.hujson` | `tag:fleet` has no outbound rule; `group:fleet-admins` and `tag:fleet-ops` reach boxes on 22 and 8123 |
| operations host | the devvm, `tag:fleet-ops` (`playbooks/devvm.yml`) | Admin and tester access to the boxes |
| provisioner | `homelab fleet` (`cli/`): add, list, status, run, tunnel, connection, remove | writes the site list and the connection slots; an admin runs it, and so does the fleet manager worker, which runs this same CLI |
| fleet manager web app | `stacks/ha-fleet-manager` (`main.tf`), namespace `ha-fleet`, https://ha-fleet.viktorbarzin.me; code Forgejo `viktor/ha-fleet-manager` | the Fleet admins' page: each Site's Stage from planned to Live, status, logins, History, How it works, and USB stick (writes the stick's files onto a FAT32 stick from Chrome or Edge, or downloads the image); writes one Request row per button, and Planned Sites to its own table. No Kubernetes rights, no Vault write |
| fleet manager worker | `stacks/ha-fleet-manager` (`worker.tf`), namespace `ha-fleet-ops`, tailnet node `ha-fleet-ops` (`tag:fleet-ops`) | runs `homelab fleet` for one Request at a time and polls every box for status; the only writer of the site list besides an admin at the devvm |
| test box | `stacks/ha-fleet-sim` | a Proxmox VM that plays a Wyse 5070 |

## Vault

| path | contents |
|---|---|
| `secret/ha-fleet/_sites` | key `sites`: JSON map slug -> serial, profile, location, timezone, `tunnels` (`[{slot, gen}]`, absent means `[{"slot":"a","gen":1}]`). Private: a site is a client's home |
| `secret/ha-fleet/_cloudflare/a`, `/b` | a Cloudflare connection each: `state` (`current`, `next` or `empty`), `domain`, `host_prefix`, `account_id`, `zone_id`, `api_token`. An empty slot carries a copy of the current slot's ids and token. Written by `homelab fleet connection save` |
| `secret/ha-fleet/_cloudflare_app` | `client_id`, `client_secret`: the private OAuth app in our account that Connect signs in with. Written by `stacks/cloudflared/ha-fleet-oauth.tf` |
| `secret/ha-fleet/_cf_signin` | one Cloudflare sign-in waiting for a domain choice: `session` (the short OAuth session token), `zones` (JSON `[{"id","name","account_id"}]`), `created_at`. Written by `homelab fleet connection connect`; used and deleted by `connection use`, or after 10 minutes |
| `secret/ha-fleet/_cf_seed` | key `api_token`: the token `stacks/cloudflared` makes for the `viktorbarzin.me` connection |
| `secret/ha-fleet/<slug>` | written by `stacks/ha-fleet`: `hostname` and `tunnel_token` of the live tunnel, `tunnel_token_<slot>` and `tunnel_id_<slot>` of each tunnel, deploy key, HA admin and Installer logins (`ha_admin_*`, `installer_*`) with their TOTP secrets; removing the site purges every version |
| `secret/ha-fleet-login/<slug>` | written by `stacks/ha-fleet`: only the two logins and `hostname`. The fleet manager web app reads this prefix and nothing else |
| `secret/ha-fleet/_boot` | the boot server's admin token, read token (`FLEET_READ_TOKEN`, GET routes only; the fleet manager web app shows enrollment events with it), bundle key and Slack webhook (#alerts; the worker posts with it too) |
| `secret/ha-fleet/_ops` | the fleet manager worker's box SSH key. Its line in each box's `authorized_keys` runs only `fleet-ops run`, `status` or `tunnel` |
| `secret/ha-fleet/_provisioner` | Headscale API key of the provisioner and the devvm |
| `secret/ha-fleet/_admins` | Admin SSH public keys put on every box |
| `secret/ha-fleet/_signing` | the fleet release signing key. Every commit on `ha-fleet/fleet` main must carry it |
| `secret/ha-fleet-manager` | the fleet manager web app's Better Auth secret and OAuth client id; outside the fleet prefix, which the worker role reads and writes |
| `secret/ha-fleet-sim` | the Proxmox root password for `stacks/ha-fleet-sim` (PVE refuses `args` from tokens); outside the fleet prefix on purpose |

## Cloudflare connections

A connection is one Cloudflare account and zone. `stacks/ha-fleet` reads two
slots, `a` and `b`, and runs one Cloudflare provider instance per slot with
that slot's API token. It does not use the Global API key: its
`terragrunt.hcl` replaces the root's generated `cloudflare_provider.tf`.

| object | key | made in |
|---|---|---|
| tunnel `ha-fleet-<slug>-<slot>` | `<slot>/<slug>` | the slot's account |
| CNAME `<host_prefix><slug>.<domain>` and tunnel config | `<slot>/<slug>` | the slot's zone |
| login rate-limit ruleset | zone ID | each zone with a fleet host, over the hosts of both slots |

The last element of a site's `tunnels` list is the live one: the site's
`hostname` follows it. A rotation bumps that element's `gen`. The stack then
writes a new secret to the same tunnel (`tunnel_secret` updates in place) and
reads the new token after the change. A move appends an element in the other
slot and drops the old element after the box switches. The plan fails when
two tunnels get the same hostname, or a tunnel names a slot without a domain.

### Connect: a client's own account

A client's domain lives in the client's own Cloudflare account. A Fleet admin
connects it from the fleet manager's Connections page, signing in once:

1. The client makes a free Cloudflare account, buys the domain there with
   Cloudflare Registrar (or adds a domain and moves its nameservers), and
   invites the admin's own Cloudflare login as an Administrator member
   (Manage Account, Members). The admin accepts the invite.
2. Sign in with Cloudflare sends the browser to
   `https://dash.cloudflare.com/oauth2/auth` with PKCE (S256). The web app
   keeps the state and verifier in its database, bound to the admin, for 10
   minutes, and queues a Connect Request with the returned code.
3. The worker runs `homelab fleet connection connect`. It swaps the code at
   `/oauth2/token` and lists the domains the session sees. It keeps the
   session and those domains in `secret/ha-fleet/_cf_signin` for 10
   minutes. A newer sign-in replaces a waiting one and ends its session.
   The session sees only the account picked at consent.
4. The Connections page shows those domains. The admin picks one, and
   optionally a host prefix (empty by default).
5. The worker runs `homelab fleet connection use <domain>`. It checks the
   zone as `connection save` does, mints a permanent account token with the
   same four permission groups as `_cf_seed`, revokes the session and
   deletes `_cf_signin`. The same zone and prefix as the current connection
   gets the new token in place. Any other zone is saved as a connection;
   every site moves to it and it is promoted. A wrong pick keeps the
   sign-in, so the admin can pick again. After 10 minutes, or when
   Cloudflare refuses the session, the admin signs in again.

The app is one private OAuth client in our own account,
`stacks/cloudflared/ha-fleet-oauth.tf`: return address
`https://ha-fleet.viktorbarzin.me/connections/callback`, `client_secret_basic`,
scopes `account-api-tokens.write argotunnel.write dns.write zone-waf.write
zone.read`. Private means only members of our account can sign in with it,
and since April 2026 Cloudflare lets such a member pick any account they
belong to at consent. The app is never made public: Cloudflare cannot make a
public client private again. The client never shares a password, and nothing
is registered in their account. The CI Vault role cannot write
`secret/ha-fleet/*`, so an apply that changes `_cloudflare_app` or `_cf_seed`
(a new client, or a bumped `data_json_wo_version`) runs from an admin's
checkout with `homelab tf apply cloudflared`; CI then plans no change.

The minted token is the only lasting credential. It does not depend on the
OAuth app: a token minted this way kept working after its app was deleted
(live test on our account, 2026-12-10). The client can revoke it in their
dashboard (Account API Tokens); connecting again mints a new one. A
connection changed with the CLI, or the app changed by Terraform, shows on the Connections page within
one status poll (10 minutes), as the worker re-reads both on every poll.

## Fleet manager

Fleet admins (Authentik group HA Fleet Admins) use the web app at
https://ha-fleet.viktorbarzin.me. Each button writes one Request to the
app's `ha_fleet` database. The worker claims one Request at a time, checks it
again with the CLI's patterns, and runs one `homelab fleet` command. Enroll
runs `homelab fleet add ... --no-vaultwarden`; Show logins reads
`secret/ha-fleet-login/<slug>` with no Request. Every 10 minutes the worker
runs `homelab fleet status --json` into the app's `site_status` table and
posts to Slack #alerts only when a Site's result, Release, online state or HA
version changed.

| | web app | worker |
|---|---|---|
| namespace | `ha-fleet` | `ha-fleet-ops` |
| Vault role | `ha-fleet-web`: read `secret/ha-fleet-login/*` | `ha-fleet-ops`: read and write `secret/ha-fleet/*` and `secret/ha-fleet-login/*`, the Tier-1 state login and the `tofu-state` transit key (`stacks/vault/ha_fleet.tf`) |
| Kubernetes rights | none (the token is for the Vault login) | its own tailscale state Secret `ha-fleet-ops-tailscale` |
| image | `ghcr.io/viktorbarzin/ha-fleet-manager`, set by the repo's Woodpecker deploy | `ghcr.io/viktorbarzin/ha-fleet-manager-worker`, pinned in `worker.tf` |

The worker pod has three parts:

- The `infra-checkout` init container clones infra from Forgejo into an
  emptyDir and unlocks it with the git-crypt key (Secret `git-crypt-key`,
  built from the applying checkout's key file, as in
  `stacks/claude-agent-service`). Before each Request the worker runs
  `git fetch origin master` and `git reset --hard origin/master` there, so an
  apply never runs stale code. A failed fetch fails the Request and runs
  nothing.
- The `worker` container logs in to Vault (Kubernetes auth, role
  `ha-fleet-ops`) once per CLI run, hands the token to the CLI as
  `VAULT_TOKEN` and revokes it after. `homelab tf apply ha-fleet` claims
  `stack:ha-fleet` on the presence board (`PRESENCE_DSN` names the beads
  Dolt server), writes its kubeconfig from the pod's service account and
  keeps providers in `/workspace/plugin-cache`. The stack's Forgejo
  provider signs in as `ha-fleet-bot`, a restricted account that is an
  Owner of the `ha-fleet` org only (`stacks/forgejo-acl`); its token is
  `secret/ha-fleet/_forgejo`. SSH to a box uses the key
  from `secret/ha-fleet/_ops` and `FLEET_SSH_PROXY=tailscale nc %h %p`.
- The `tailscale` container runs a userspace `tailscaled` with its state in
  the Secret `ha-fleet-ops-tailscale`. On its first start, or when Headscale
  no longer knows the node, it mints one single-use `tag:fleet-ops` key with
  the provisioner's Headscale API key, as `playbooks/devvm.yml` does for the
  devvm.

To roll a new worker, set `local.worker_image_tag` in
`stacks/ha-fleet-manager/worker.tf` to the 8-character commit of a build of
the app repo, and apply. The image carries the `homelab` binary built from
infra master at build time, so a change to `cli/fleet*.go` needs a new
worker build (push to the app repo, or run its `build.yml`) and that bump.
Apply `stacks/ha-fleet-manager` from a checkout whose `.git` is a directory
(the main checkout or CI): in a worktree the git-crypt key file is not at
`.git/git-crypt/keys/default`. `HAFleetWorkerDown` fires when the worker has
had no available replica for 15 minutes.

## Enrollment

1. `homelab fleet add <slug> <service-tag> --profile <profile>` writes the site, applies `stacks/ha-fleet`, mints a single-use `tag:fleet` key, builds the bundle and allow-lists the tag for 30 days.
2. The box boots the USB stick once (F12). Signed iPXE (Secure Boot stays on) sends its serial to the boot server.
3. The boot server answers the Ubuntu 24.04 netboot kernel, signed by Canonical and loaded through the distro shim, with an autoinstall data source of its own.
4. The install claims the bundle once and binds the box's own secret. A second claim is refused and reported. The install also puts iPXE first in the boot order on the internal disk.
5. `fleet-pull` applies the signed playbook and reports `ready` or `failed`.

After the claim the boot server answers "boot the local disk", so the box
never reinstalls by accident. Re-arming the entry reinstalls it.

## Constraints found in testing

- The Secure Boot iPXE build has native NIC drivers only (Realtek, Intel e1000/e1000e, a few others). It has no virtio and no SNP fallback, so a VM needs an e1000e NIC.
- iPXE prints `Verification failed: Security Policy Violation` for the kernel before it falls back to the shim. That is expected.
- The installer downloads the 4 GB live ISO into RAM: a box needs 8 GB. Casper keeps it in the initramfs root, a tmpfs capped at half the RAM, so the kernel line carries `root=/dev/ram0` to make that root a ramfs. The netboot kernel and the ISO come from the same point release.
- Subiquity re-applies the network and checks for a default route before DHCP is back, then installs offline from the ISO. The ISO has no `ansible-core`, so `install.sh` installs the box packages from the archive in late-commands, not through autoinstall `packages`.
- iPXE hands over to the local disk with `exit 1`. UEFI firmware stops at the first boot entry that returns success and shows its boot menu; a failure makes it take the next entry. `fleet-bootorder` keeps that entry Ubuntu: the order is iPXE, Ubuntu, then the rest.
- Home Assistant 2026.12 listens on port 80 and answers 8123 with a redirect. The tunnel origin, the admin proxy upstream and `ha-bootstrap` use port 80; admins still reach the box on 8123. `ha-bootstrap` follows no redirects, so a future port move fails with a clear error.
- Home Assistant 2026.12 keeps its `http` settings (trusted proxy, ip_ban) in `.storage/http` and imports `configuration.yaml`'s `http:` only at its first start, which comes before `ha-bootstrap`. `ha-bootstrap` sets them through the `http/config/configure` websocket command, waits until a request with `X-Forwarded-For` from the box passes, then sends `http/config/promote`; an unpromoted config reverts after 5 minutes. Its final proof sends that request too, because a direct login passes even when every proxied request gets HTTP 400.
- `fleet-<slug>.viktorbarzin.me` exists only in Cloudflare. The internal `viktorbarzin.me` zone does not carry it, so the name gives NXDOMAIN on the home networks and the devvm (`docs/architecture/dns.md`, superset rule). Admins use the tailnet path; to test the public path from inside, pin a public answer with `curl --resolve`.
- Cloudflare's edge routes a new fleet hostname a minute or two after its DNS record exists; until then the zone's `*.viktorbarzin.me` wildcard answers 404 from the homelab tunnel. A box runs one connector, so switching it takes the old hostname down. `homelab fleet tunnel move` therefore switches the box only once the new hostname is routed (Cloudflare answers 530, a tunnel with no connector, instead of the wildcard's 404), and removes the old tunnel only once the new hostname answers 200. The edge learns a route one node at a time, so a 530 can be followed by a 404 again; each check therefore needs three passing answers in a row. Both checks go through the edge, resolved over public DNS-over-HTTPS, and wait at most 5 minutes; on a timeout both tunnels stay. On 2026-12-09 routing took 60 to 95 seconds.
- Cloudflare's browser integrity check answers Python's default `urllib` user agent with `403 error code: 1010`. `ha-bootstrap` talks to Home Assistant directly, so only test tools that call the public URL meet it.
- The playbook runs with `force_handlers`: a run that fails in `ha_bootstrap` still reloads nginx, so the admin proxy listens on 8123 before the next run.
- `homelab fleet remove` needs the box powered off: Cloudflare refuses to delete the tunnel of a box that is still connected.
- The CI `ci` Vault role reads `secret/ha-fleet/*` and `secret/ha-fleet-login/*` but cannot write them. Sites change only through `homelab fleet`, run by an admin or by the fleet manager worker, which applies `stacks/ha-fleet` itself; a CI apply of an unchanged site list is a no-op. Both writers use check-and-set writes on `_sites` and the slot records, so a write that races another fails and is rerun.

## Testing with a simulated box

`stacks/ha-fleet-sim` makes VM 310 with an SMBIOS serial as the service tag,
the USB image as a USB stick (`bootindex=0` plays the F12 pick) and QEMU's
FTDI `usb-serial` as the RS485 adapter, on a `ringbuf` backend: QEMU attaches the device to the guest only once its backend is open, and `null` never is. Set `usb_plugged = false` to pull the
stick out. Remove the VM by deleting it from `local.boxes`; between test runs `sim1` stays there commented out.

Behind the NAT the box uses the Proxmox host's resolver, which answers `fleet-boot.viktorbarzin.me` with Traefik's internal address 10.0.20.203, so a plain run tests the boot against Traefik's certificate. To boot through Cloudflare's edge as a client site does, start the VM, stop it at once (`qm stop 310`), and run the command from `qm showcmd 310 --pretty 0` inside `unshare -m` with a bind-mounted `/etc/resolv.conf` that names public resolvers. QEMU's NAT forwards the guest's DNS to the resolver in that file. On 2026-12-09 that run went through the edge end to end: the iPXE 2.0.0 Secure Boot build accepted Cloudflare's certificate, and Traefik logged the `/ipxe`, `/nocloud`, `/api/claim` and `/api/report` requests from the `cloudflared` pods. Forgejo is a DNS-only name, so its pulls reached our WAN address through the router's NAT reflection.

A test run from an empty disk:

1. `homelab fleet add sim1 SIM5070 --profile sim-qemu --location "Proxmox test VM 310"` arms the site.
2. Uncomment `sim1` and run `homelab tf apply ha-fleet-sim`. For a later run on an existing VM, `homelab tf apply ha-fleet-sim '-replace=proxmox_virtual_environment_vm.box["sim1"]'` gives it a new disk.
3. Watch the boot server events for `SIM5070`: `installer-served`, `claimed`, `local-boot`, then `ready`. On 2026-12-09 that took 35 minutes.
4. To finish, power the VM off (`qm shutdown 310`), run `homelab fleet remove sim1 --yes`, comment `sim1` out again and apply.

The VM's LAN port is QEMU user-mode NAT, not `vmbr0`. On `vmbr0` the home DNS
answers `viktorbarzin.me` names with the in-cluster ingress, and the reply
path skips the home router, so connections from the box time out at random.
Behind the NAT the box reaches the services through the Proxmox host, and
nothing on the LAN reaches the box, as at a client site. For debugging,
`ssh -J root@192.168.1.127 -p 2310 fleet@127.0.0.1` reaches the box's SSH
once the playbook has installed the admin keys.
