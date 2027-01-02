# ha-fleet

Home Assistant boxes (Dell Wyse 5070) at client sites. Clients and the
Installer reach each box at its own hostname through Cloudflare. Admins reach
it over the tailnet. A box installs and configures itself from one allow-list
entry. Design: https://pages.viktorbarzin.me/shared/2026-12-08-ha-fleet/.

## Parts

| part | where | what it holds |
|---|---|---|
| boot server | Cloud App `fleet-boot` (repo `viktor/fleet-boot`), https://fleet-boot.viktorbarzin.me | allow-list, install script, one-time bundle claim, enrollment notices to Slack #alerts |
| fleet playbook | public repo `ha-fleet/fleet` | USB stick image, unattended install template, `site.yml` the boxes pull every 30 minutes |
| per-site resources | `stacks/ha-fleet` | one Cloudflare Tunnel and hostname per element of the site's `tunnels` list, in the account and zone that element names, private repo `ha-fleet/site-<slug>` with its `site.yml` and its deploy key, the site's HA admin login and Installer login, its backup key, reset token and backup store login, one login-flow rate limit per zone |
| backup store | `stacks/ha-fleet-backups`, namespace `ha-fleet-backups`, https://ha-fleet-backups.viktorbarzin.me (DNS-only); Garage bucket `ha-fleet-backups` from `stacks/garage` | every Site's weekly and pre-Reset Home Assistant backups and the golden backup, 10 GiB for all Sites; one WebDAV login per Site (see "Backups") |
| GitHub copies | private repos `ViktorBarzin/<name>` on GitHub, one per fleet repo; Forgejo push mirrors made by `homelab fleet mirror` | an off-site copy of every commit of `ha-fleet/fleet`, `viktor/fleet-boot` and every `ha-fleet/site-<slug>` (see "GitHub copies") |
| Reset | the Box (`fleet-reset`, `fleet-reset-listen`, `fleet-ops reset` in `ha-fleet/fleet`), `homelab fleet reset`, the fleet manager's Reset button | wipes a Box's Home Assistant and provisions it again (see "Reset") |
| golden backup | `golden/` in the backup store, `secret/ha-fleet/_golden`; saved with `homelab fleet golden save` | the Home Assistant every provisioning starts from (see "Golden base") |
| Cloudflare token | `stacks/cloudflared` (`ha-fleet-token.tf`) | the fleet's one token: a user token of Viktor's Cloudflare login with Tunnel Write on every account, and DNS Write, Zone WAF Write and Zone Read on every zone |
| tailnet rules | `stacks/headscale/acl.hujson` | `tag:fleet` has no outbound rule; `group:fleet-admins` and `tag:fleet-ops` reach boxes on 22 and 8123 |
| operations host | the devvm, `tag:fleet-ops` (`playbooks/devvm.yml`) | Admin and tester access to the boxes. Every devvm user shares its kernel `tailscale0`, so a box answers on its tailnet address (`headscale nodes list`, node `fleet-<slug>`). Fleet admins Viktor and emo; emo's Vault access is `ha-fleet-ops` inside `projects-emo` (`stacks/vault/main.tf`) |
| provisioner | `homelab fleet` (`cli/`): add, list, status, run, tunnel rotate, domain, exempt, mirror, rename, remove | writes the site list and the fleet default domain; an admin runs it, and so does the fleet manager worker, which runs this same CLI |
| fleet manager web app | `stacks/ha-fleet-manager` (`main.tf`), namespace `ha-fleet`, https://ha-fleet.viktorbarzin.me; code Forgejo `viktor/ha-fleet-manager` | the Fleet admins' page: each Site's Stage from planned to Live, status, logins, History, How it works, and USB stick (writes the stick's files onto a FAT32 stick from Chrome or Edge, or downloads the image); writes one Request row per button, and Planned Sites to its own table. No Kubernetes rights, no Vault write |
| fleet manager worker | `stacks/ha-fleet-manager` (`worker.tf`), namespace `ha-fleet-ops`, tailnet node `ha-fleet-ops` (`tag:fleet-ops`) | runs `homelab fleet` for one Request at a time and polls every box for status; the only writer of the site list besides an admin at the devvm |
| test box | `stacks/ha-fleet-sim` | a Proxmox VM that plays a Wyse 5070 |

## Vault

| path | contents |
|---|---|
| `secret/ha-fleet/_sites` | key `sites`: JSON map slug -> serial, profile, location, timezone, `own_domain` (`{domain, host_prefix, account_id, zone_id}`, absent when the box follows the fleet default) `tunnels` (`[{gen, rotation, domain, host_prefix, account_id, zone_id}]`, never empty) and `exempt` (sources the guard never blocks, absent when none; see "Box history and the guard"), and during a rename `renaming_to` or `renamed_from` (see "Renaming a Site"). Private: a site is a client's home |
| `secret/ha-fleet/_domain` | the fleet default: `domain`, `host_prefix`, `account_id`, `zone_id`. Written by `homelab fleet domain default`; absent means no default, and `fleet add` then needs `--domain` |
| `secret/ha-fleet/_cf_seed` | key `api_token`: the fleet's one Cloudflare token, made by `stacks/cloudflared`. `stacks/ha-fleet` and every `homelab fleet` Cloudflare call use it; `homelab fleet domain list` shows the zones it sees |
| `secret/ha-fleet/<slug>` | written by `stacks/ha-fleet`: `hostname` and `tunnel_token` of the live tunnel, `tunnel_token_<gen>` and `tunnel_id_<gen>` of each tunnel, deploy key, HA admin and Installer logins (`ha_admin_*`, `installer_*`) with their TOTP secrets (unused for now: the fleet's Home Assistant has no 2FA since 2026-12-12, and `homelab fleet add` puts no TOTP in Vaultwarden), the Box's console login (`console_username` `fleet`, `console_password`) and its bcrypt hash `console_password_hash` for the bundle, `backup_key` (the Site's backup encryption key), `reset_token` (Home Assistant's token for a Reset), and the Site's store login `store_username` and `store_password`; removing the site purges every version |
| `secret/ha-fleet/_recovery/<slug>` | the Site's Recovery keys, one per Service tag it has had: `{"<SERVICE TAG>": "<key>"}`. Made by `homelab fleet` (see "Recovery key"), outside `secret/ha-fleet/<slug>` because every apply rewrites that. `fleet remove` destroys every version. The fleet manager web app reads it for the Box page's reveal |
| `secret/ha-fleet-login/<slug>` | written by `stacks/ha-fleet`: only the HA admin, Installer and console logins, `backup_key`, `store_username`, `store_password` and `hostname`; no reset token. The fleet manager web app reads this prefix and nothing else |
| `secret/ha-fleet-backups` | the backup store's `url` (`https://ha-fleet-backups.viktorbarzin.me`, no path), `master` (every Site's store password comes from it) and `admin_password` (login `admin` at `/all/`). Written once by `stacks/ha-fleet-backups`, write-only; outside `secret/ha-fleet/` so CI can apply that stack. Read by `stacks/ha-fleet`, the CLI and the worker (role `ha-fleet-ops`); the web role cannot read it |
| `secret/ha-fleet/_golden` | the current golden backup: `sha256`, `key`, `owner_username`, `owner_password`, `saved_at`, `saved_by`. Written by `homelab fleet golden save` with the caller's own token, after the upload |
| `secret/ha-fleet/_boot` | the boot server's admin token, read token (`FLEET_READ_TOKEN`, GET routes only; the fleet manager web app shows enrollment events with it), bundle key and Slack webhook (#alerts; the worker posts with it too) |
| `secret/ha-fleet/_ops` | the fleet manager worker's box SSH key. Its line in each box's `authorized_keys` runs only `fleet-ops run`, `status`, `tunnel`, `history`, `reset` or `rename` |
| `secret/ha-fleet/_provisioner` | Headscale API key of the provisioner and the devvm |
| `secret/ha-fleet/_admins` | Admin SSH public keys put on every box |
| `secret/ha-fleet/_github` | key `token`: the fleet's own fine-grained GitHub token (All repositories; Administration, Repository creation and Contents write; no expiry). Written once by an admin; read by `homelab fleet mirror`, `add`, `rename` and `remove`, also in the worker through `ha-fleet-ops`. Forgejo keeps a copy as each push mirror's password. Used for nothing else |
| `secret/ha-fleet/_signing` | the fleet release signing key. Every commit on `ha-fleet/fleet` main must carry it |
| `secret/ha-fleet-manager` | the fleet manager web app's Better Auth secret and OAuth client id, and `installer_page_token`, the bearer token of `/api/installer/sites` (see "Installer page"); outside the fleet prefix, which the worker role reads and writes |
| `secret/ha-fleet-sim` | the Proxmox root password for `stacks/ha-fleet-sim` (PVE refuses `args` from tokens); outside the fleet prefix on purpose |

## Domains

A box's hostname is `<host_prefix><slug>.<domain>`. The fleet default
(`secret/ha-fleet/_domain`) gives the domain and prefix of every box without
its own; a box's own choice is `own_domain` in its site entry. The prefix is
optional and empty by default. Only a zone with Cloudflare status `active`
can be picked.

| change | command | boxes that move |
|---|---|---|
| the fleet default | `homelab fleet domain default <domain> [--host-prefix P]` | every box that follows the default |
| one box's own domain | `homelab fleet domain set <slug> <domain> [--host-prefix P]` | that box |
| a box back to the default | `homelab fleet domain set <slug> --default` | that box, when its hostname changes |
| a new box | `homelab fleet add ... [--domain D [--host-prefix P]]` | none; without `--domain` it follows the default |

`stacks/ha-fleet` runs one Cloudflare provider with the fleet's token from
`_cf_seed`. It does not use the Global API key: its `terragrunt.hcl` replaces
the root's generated `cloudflare_provider.tf`. Each tunnel element records
the account and zone it lives in, so a box keeps its old name until a move
switches it.

| object | key | made in |
|---|---|---|
| tunnel `ha-fleet-<slug>-<gen>` | `<slug>/<gen>` | the element's account |
| CNAME `<host_prefix><slug>.<domain>` and tunnel config | `<slug>/<gen>` | the element's zone |
| login rate-limit ruleset | zone ID | each zone with a fleet host, over the hosts of every tunnel in it (Free allows one rate-limit rule per zone) |

The last element of a site's `tunnels` list is the live one: the site's
`hostname` follows it. A rotation bumps that element's `rotation`. The stack
then writes a new secret to the same tunnel (`tunnel_secret` updates in
place) and reads the new token after the change. A move appends an element
with the next `gen` in the new place, applies, switches the box, then drops
the old element and applies again; a failed move keeps the old tunnel, and
the same command again finishes it. A move back to a place an older element
is still in makes that element live again. The plan fails when two tunnels
get the same hostname, or a tunnel lacks a domain or a 32-hex account or
zone id.

### A client's domain

A client's domain lives in the client's own Cloudflare account. The fleet
reaches it with one token: a user token of Viktor's Cloudflare login over
all the accounts that login belongs to. It holds Tunnel Write, DNS Write,
Zone WAF Write and Zone Read. It holds no billing, membership or account
settings rights.

1. The client makes a free Cloudflare account and adds or buys the domain
   there.
2. The client invites Viktor's Cloudflare login to that account as an
   Administrator member. Viktor accepts the invite.
3. The domain now shows in the fleet manager's domain list
   (`homelab fleet domain list --json`). It shows as `pending` until its
   nameservers point at Cloudflare, and as `active` after.
4. A Fleet admin picks an active domain, and optionally a host prefix (empty
   by default), as the fleet default or for one box.
5. The worker runs `homelab fleet domain default <domain>` or
   `homelab fleet domain set <slug> <domain>`. The CLI refuses a zone whose
   rate-limit rules are not the fleet's, writes the choice and moves the
   boxes it applies to. The same domain and prefix again changes nothing.

Cloudflare does not decide who may change the fleet's domain: the token
reaches every account of Viktor's login. That decision is the HA Fleet
Admins group of the fleet manager. The CI Vault role cannot write
`secret/ha-fleet/*`, so an apply that changes `_cf_seed` (a new token, or a
bumped `data_json_wo_version`) runs from an admin's checkout with
`homelab tf apply cloudflared`; CI then plans no change. The fleet manager
reads the default and each box's domain from `homelab fleet domain list
--json` and `homelab fleet status --json` (`domain`, `host_prefix`,
`follows_default`).

## Renaming a Site

`homelab fleet rename <old> <new>` gives a Site a new slug end to end. The
Site keeps its domain and host prefix, so its address changes from
`<prefix><old>.<domain>` to `<prefix><new>.<domain>`. The address is down for
a minute or two. Home Assistant on the Box is not touched. The fleet
manager's Rename card queues the same command as a Request.

The site list carries the progress, so the same command again finishes a
rename that stopped. Each step checks whether it is already done and skips
itself.

| # | step | done when |
|---|---|---|
| 1 | find the Box as `fleet-<old>` or `fleet-<new>`, run `fleet-ops status`, and send `fleet-ops rename` an empty request | status answers, and rename refuses the empty request with "nothing changed" |
| 2 | write `renaming_to: <new>` into the old entry, and `store_id: <old>` when it has none (check-and-set), so the backup store login and folder stay as they are; copy `secret/ha-fleet/_recovery/<old>` to `.../<new>` (check-and-set) and read it back | the mark is set, the new path holds every old key |
| 3 | `fleet-ops rename` with the new slug, hostname and repo URL, and the old repo URL as `site_repo_ssh_prev` | the verb prints the new slug |
| 4 | rename the Headscale node to `fleet-<new>`, delete offline `fleet-<old>` nodes an earlier install left | given name `fleet-<new>`, no other `fleet-<old>` node |
| 5 | under the `stack:ha-fleet` presence claim, `homelab tf state ha-fleet mv` every address keyed `<old>` or `<old>/<gen>` to the new key, and `state rm` the old `gitea_repository_file` | `state list` has no old address |
| 6 | write the entry under `<new>` with `renamed_from: <old>` and no mark (check-and-set) | the list holds `<new>`, not `<old>` |
| 7 | `homelab tf apply ha-fleet`: renames the repo, the tunnel, the DNS name and the ingress in place, writes `secret/ha-fleet/<new>` and `secret/ha-fleet-login/<new>` before it purges the old paths, and makes `site.yml` again under the new key | apply exits 0 |
| 8 | `PATCH /api/admin/entries/<serial>` on the boot server, which keeps the entry's state; an entry that is armed and unclaimed also gets a new bundle, as a tunnel rotation gives it, since the stored one names the old slug, hostname and repo | the entry's slug is `<new>`, and an armed entry has a bundle for `<new>` |
| 9 | wait for `https://<prefix><new>.<domain>/manifest.json` to answer 200, or 502 from the Box's cloudflared, three times in a row, 3 minutes at most | 200 or 502 three times |
| 10 | check the Forgejo repo `site-<new>` exists, then `fleet-ops rename` again without the old repo URL | the verb prints the new slug |
| 11 | destroy `.../_recovery/<old>` once `.../<new>` reads back, and drop `renamed_from` | the old path is absent and the field is gone |

After step 11 the Site repo's GitHub copy follows, outside the numbered
steps (see "GitHub copies"); a failure there is a warning, and the rename
still succeeds.

When the list already holds `<new>` with `renamed_from: <old>`, steps 2 to 6
count as done. When it holds `<new>` without `renamed_from`, `<old>` is
gone, and the boot server's newest `renamed` event of the Box is
`<old> -> <new>`, every step is done: the command prints
`<old>: already renamed to <new>; every step is done` and exits 0 with no
change. So the fleet manager's Finish button and a worker that stopped after
step 11 both end in a finished rename. The presence claim holds from step 5
through step 7 and is released on every exit.

- **The mark stops other applies.** Between steps 5 and 6 the state holds
  the new keys and the list the old ones; a plan then would destroy the
  repo, the tunnel and the logins. While any entry has `renaming_to`, every
  `homelab fleet` verb that writes the list or applies refuses with
  `a rename of <old> to <new> is unfinished; finish it with homelab fleet rename <old> <new>`.
  A precondition on `forgejo_organization.ha_fleet` fails every plan with
  the same message, so CI and `homelab tf apply ha-fleet` stop too.
  `state mv` evaluates no precondition, so step 5 still runs.
- **The old slug stays taken until step 11.** After step 6 other changes
  run again. A change that brings `<old>` back into the list while an entry
  has `renamed_from: <old>` is refused, by the CLI and by a second
  precondition on `forgejo_organization.ha_fleet`: a new Box's Recovery key
  at `_recovery/<old>` would stop step 11. `homelab fleet rename` refuses,
  before any change, a rename to `<old>` and a rename of `<new>`, with
  `a rename of <old> to <new> is unfinished; finish it with homelab fleet rename <old> <new> first`.
- **A Box that is offline stops every run at step 1**, a rename that
  started too. Step 7 renames the repo, and Forgejo SSH has no redirect, so
  a Box that missed step 3 could no longer fetch its Site config. While the
  mark is set, every other apply in the fleet waits for the Box to come back.
- **Status names a rename that stopped.** `homelab fleet status --json`
  gives each Site's `renaming_to` and `renamed_from` while they are set.
  Step 11 drops `renamed_from` in the same run, so a finished rename shows
  neither.
- **Start a rename from the fleet manager.** The fleet manager moves a
  Site's history (Box status and events, Requests, reveals, planned data,
  the photo) only for a rename Request it queued. A rename run with
  `homelab fleet rename` at the devvm renames the fleet but not the
  fleet manager's rows: its next status poll drops the old slug's Box
  status and events, and the old slug's Requests and photo stay under the
  old slug. Use the Site page's Rename card unless the fleet manager is
  down.
- **The Box has the verb before the mark.** A Box on a Release from before
  `fleet-ops rename` answers the step 1 probe with its forced command's
  list of verbs. The rename then stops at step 1 with nothing changed and
  says to wait for the Box's next good apply config. Without the probe it
  would stop at step 3 with the mark set, and every apply in the fleet
  would wait for that Box.
- **Home Assistant may be down.** The rename does not touch Home
  Assistant. A Box whose Home Assistant does not answer gives 502 from its
  own cloudflared, which only a tunnel that routes the new name gives
  (Cloudflare answers 530 with no connector, the Box's catch-all 404 with
  no ingress rule), so step 9 accepts it and the rename finishes.
- **A refusal says "nothing changed".** Every refusal before step 1,
  including a Vault read that fails, ends with `; nothing changed`; a
  failure at step 1 also changes nothing.
- **The Box keeps fetching.** Forgejo's SSH has no redirect after a repo
  rename. The Box's `site.yml` fetches from `site_repo_ssh` and falls back
  to `site_repo_ssh_prev`, so it fetches before, during and after the
  rename, and after a stop at any step.
- **Status still finds the Box.** After step 3 the Box joins as
  `fleet-<new>` while the list still holds `<old>`. While the mark is set,
  the CLI matches a site's nodes by `fleet-<old>` and `fleet-<new>`.
- **No `moved` block.** A `moved` block holds literal keys and would put a
  slug into this public repo. The state moves run from the CLI instead.
- **The deploy key keeps its title.** Its title is `Box deploy key` for
  every Site: a title change replaces the key destroy-first.

Refused before any change: a new slug that breaks the slug pattern or equals
the old one; a new slug already in the list, unless its `renamed_from` is
`<old>`; an old entry marked for another new slug, or another marked entry;
a Site with more than one tunnel (an unfinished domain move); a Box that
does not answer. A failure prints
`<old>: failed at step <n> (<name>): <reason>` and
`run the same command again to finish`, and exits 1.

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
| Vault role | `ha-fleet-web`: read `secret/ha-fleet-login/*` and `secret/ha-fleet/_recovery/*` | `ha-fleet-ops`: read and write `secret/ha-fleet/*` and `secret/ha-fleet-login/*`, read `secret/ha-fleet-backups`, the Tier-1 state login and the `tofu-state` transit key (`stacks/vault/ha_fleet.tf`) |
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
`stacks/ha-fleet-manager/worker.tf` to the tag of a worker build,
`<app sha8>-<infra sha8>`, and apply. The image carries the `homelab` binary built from
infra master at build time, so a change to `cli/fleet*.go` needs a new
worker build (push to the app repo, or run its `build.yml`) and that bump.
In a pod (`KUBERNETES_SERVICE_HOST` set) the CLI calls Forgejo and the
Headscale API through their in-cluster Services (`cmd_fleet.go`,
`fleetRealEnv`), so the 10-minute status poll does not go through Traefik;
the Vault `headscale_url` given to Boxes stays public.
Apply `stacks/ha-fleet-manager` from a checkout whose `.git` is a directory
(the main checkout or CI): in a worktree the git-crypt key file is not at
`.git/git-crypt/keys/default`. `HAFleetWorkerDown` fires when the worker has
had no available replica for 15 minutes.

### Installer page

The Installer sees every Site on a read-only page on his own web site, not
on ours. It shows each Site's Location, one of four words (Works,
Installing with its step, Offline, Needs a look), since when, and a link to
its Home Assistant, in Bulgarian or English. The page's server fetches
`GET /api/installer/sites` from the fleet manager with a bearer token, Vault
`secret/ha-fleet-manager` `installer_page_token`, which the web app gets as
`INSTALLER_PAGE_TOKEN` (`app_secret_env` in `stacks/ha-fleet-manager`).
The answer has no Service tag, login or log. On the Installer's hosting the
token sits in a config file outside the docroot, and the page's folder
takes a password over HTTPS only. Its host, paths and password are client
facts, so they are in memory (`homelab memory recall "Installer page"`) and
Viktor's Vault, not here. The page's code, with the rest of that web site,
is in a private Forgejo repo of Viktor's, also named in memory. To change the token, write a new value to Vault,
let the ExternalSecret sync (1 hour, or annotate it to force), and put the
same value in the hosting's config file.

## Enrollment

1. `homelab fleet add <slug> <service-tag> --profile <profile>` writes the site, applies `stacks/ha-fleet`, mints a single-use `tag:fleet` key, builds the bundle, makes the Box's Recovery key if it has none, and allow-lists the tag for 30 days.
2. The box boots the USB stick once (F12). Signed iPXE (Secure Boot stays on) sends its serial to the boot server.
3. The boot server answers the Ubuntu 24.04 netboot kernel, signed by Canonical and loaded through the distro shim, with an autoinstall data source of its own.
4. The install claims the bundle once and binds the box's own secret. A second claim is refused and reported. The install also puts iPXE first in the boot order on the internal disk.
5. `fleet-pull` applies the signed playbook and reports `ready` or `failed`.

After the claim the boot server answers "boot the local disk", so the box
never reinstalls by accident. Re-arming the entry reinstalls it. The
reinstalled box joins the VPN as a new Headscale node; `homelab fleet status`,
which the worker runs every 10 minutes, deletes the old node once the new one
is online.

### Updates

A Box keeps its host up to date by itself. The playbook's `updates` role
sets unattended-upgrades to install every update, not only security
updates: Ubuntu's `-security` and `-updates` pockets, the HWE kernel,
Tailscale and cloudflared. It runs from 03:00 site time, removes unused
kernels, and reboots at 04:00 when an update needs it. The Home Assistant VM
shuts down cleanly with the host (libvirt-guests) and starts again at boot
(`virsh autostart`). Home Assistant OS inside the VM does not update this
way.

### Progress and failure causes

The box page in the fleet manager shows an install progress bar. Each phase
starts at a real report from the box; the bar moves with time inside a
phase, against its usual length (`src/lib/progress.ts` in the app).

| phase | signal (boot server event) |
|---|---|
| download of the installer into RAM | none: the initramfs cannot report, so the bar is an estimate from `installer-served` |
| live system started | `installer-started`, at the first NoCloud `meta-data` fetch |
| preparing, partitioning, installing Ubuntu, installing packages, finishing | `install-stage`, from the autoinstall `reporting:` webhook to `POST /api/progress/<install token>`; the boot server stores a stage only when it moves on |
| restart, first boot from the disk | `claimed`, `local-boot` |
| each role of the first configuration | `configuring <role>`, from the `fleet_progress` callback in ha-fleet/fleet, while the box has no `last-result` yet |
| end | `ready`, `failed`, `install-failed` |

A failure carries its cause. `fleet-pull` sends the failing task and the last
60 lines of the run's log with `failed`, and reports again when another task
fails. A failure before any task is the fetch of the playbook; its first line
also says what the repository's host resolves to and how many of three TCP
connections to it opened, so a network fault reads as one. The installer's error command sends the end of the late commands'
output and of `subiquity-server-debug.log`, without the install token. The
boot server keeps up to 8000 characters; the box page shows them under the
failed step, and Slack gets the first line.

## Getting into a Box

| path | needs | set by |
|---|---|---|
| SSH as `fleet` with an Admin key | the box on the LAN or the tailnet | the base role's first tasks, before any package install, so a Run that fails later still leaves them |
| console as `fleet` with the console password | a keyboard and screen on the box | the base role, from the bundle's `console_password_hash`; Show logins and the site's Vaultwarden item show the password. SSH never takes it |
| GRUB `init=/bin/bash` | a keyboard and screen | nothing: the fallback when neither of the above landed |

The bundle holds only the bcrypt hash of the console password. A Box claims
its bundle once, so a Box armed before the console login (2026-12-11) gets
it only when it is re-armed and reinstalled.

## Disk encryption and the Seal

The install encrypts the root disk with LUKS2 when the Box has a TPM 2.0
(`install/fleet-disk` in ha-fleet/fleet); a Box without one installs
unencrypted. The Seal is a TPM2 token bound to PCR 4, 7, 8 and 9, so the TPM
opens the disk at boot only while the Boot chain is unchanged. A dracut
initrd opens it and then extends PCR 15, so the running system cannot unseal
the key again. Why this design: ha-fleet/fleet
`docs/adr/0001-boot-chain-seal.md`. `install/box/fleet-seal` does the work:

| moment | result |
|---|---|
| install | slots for the maintenance key (`/etc/ha-fleet/luks.key`) and a one-boot token; after the claim, the Box fetches its Recovery key once (`POST /api/recovery-key` with its Box secret) and drops the temporary install passphrase |
| a package writes /boot | the apt hooks add a one-boot token bound to PCR 15 at zero, and drop it again if the boot files and boot order did not change |
| 03:00-05:00 site time | unattended-upgrades, then a reboot when one is due |
| boot after a planned change | the token opens the disk; the Box reseals, reboots once in the window, and deletes the token when the Seal alone opens the disk |
| boot after any other change | the Box is Locked: the initrd posts `POST /api/locked` with its Service tag and waits at the prompt. After a Recovery it reseals at once and reports `unlocked` with the PCRs that changed |

GRUB reads a fixed `grub.cfg` (no recordfail, no grubenv), so a power cut
does not change PCR 8 or 9. `fleet-seal` names each kernel by version and
moves `grub.cfg` to a new kernel only once dracut has written its initrd, so
a power cut during the night's kernel install leaves the Box on the previous
kernel with its PCRs unchanged. While two kernels are installed, a second
entry boots the previous one when the newest one's files are missing or
empty: a Fallback boot (`fleet.boot=fallback`, Box event `fallback_boot`),
which the one-boot token opens and which otherwise stops at Locked. The
token stays while `dpkg --audit` lists an unfinished package, and a reboot
waits, with a `needs_person` event, while `/boot/vmlinuz` or
`/boot/initrd.img` is missing or empty. A truncated but non-empty initrd is
not caught (ha-fleet/fleet ADR 0001). The initrd has no shell: the kernel line carries
`rd.shell=0 rd.emergency=reboot`. `secureboot-db.service` is masked, since a
db update changes PCR 7. `fleet-ops status` reports `secure_boot`,
`encrypted` and `sealed`; the fleet manager warns when one is false.

## Recovery key

A Box with a TPM 2.0 encrypts its root disk, and the TPM unlocks it while
the Boot chain is unchanged. When the TPM refuses, a person types the Box's
Recovery key on site. The key has systemd-cryptenroll's format: 32 random
bytes as 64 modhex letters (`cbdefghijklnrtuv`), in 8 groups of 8 joined by
dashes.

| step | who | what |
|---|---|---|
| make | `homelab fleet`, in every path that arms a Box (`add`, a domain move, `tunnel rotate`) | reads `secret/ha-fleet/_recovery/<slug>`; when the Service tag has no key, makes one with `crypto/rand` and writes the map back with check-and-set. It never replaces a stored key, and it never prints one |
| hand over | the boot server | gets the key in the entry upsert as `recovery_key`, next to the bundle and never inside it; keeps it sealed until the Box fetches it once during the install |
| reveal | the fleet manager | shows the key of the Box's current Service tag to a Fleet admin on the Box page, and records the reveal |
| move | `homelab fleet rename` | copies the path to the new slug with check-and-set, and destroys the old path once the new one reads back |
| remove | `homelab fleet remove` | destroys every version of the path, after the stack apply |

## Box history and the guard

A Box records each failure it handles as an event in its journal, with the
fleet's own message ID. The guard on `br0` blocks a Site network device
that floods or scans the Box or Home Assistant.

| part | where | what |
|---|---|---|
| events | the Box's journal | one entry per event: `FLEET_EVENT=<kind>`, a plain `MESSAGE`, `FLEET_*` fields, and `FLEET_CLOCK=unset` when the clock was not set yet |
| `fleet-ops history` | the Box | reads a cursor on stdin, as `tunnel` reads its token: a cursor holds `;`, which a login shell would split. Prints the events after it, oldest first, at most 500, and the cursor of the last; `gap` when journald no longer has the cursor |
| `fleet-ops status` | the Box | `blocked`: each source the guard blocks now, its MAC, tier, port (strict only) and end time |
| `homelab fleet status` | the CLI | after `status`, asks `history` with the cursor from `--history-cursor <slug>=<cursor>`, in the same 20 s. Each row gets `blocked`, `events`, `history_cursor` and `history_gap` |
| the worker | the fleet manager | passes each Site's stored cursor, and stores the new events and cursor |

A Box on a Release from before `history` refuses the verb. Its row keeps
its status, has no events, and keeps the cursor the caller passed, so the
next poll asks again from the same place. The same holds when the call
runs out of time or prints something the CLI cannot check.

An exempt source is never blocked. It is an IPv4 address, or an IPv6 /64,
as the guard counts sources.

| step | who | what |
|---|---|---|
| set | `homelab fleet exempt <slug> <address or /64> [--remove]`, or the fleet manager's `exempt` Request | adds or removes the source in the site's `exempt` in `_sites` with check-and-set, then applies `stacks/ha-fleet` |
| write | `stacks/ha-fleet` | writes `site.yml` in `ha-fleet/site-<slug>` with `fleet_guard_exempt` (an empty list when none), as `ha-fleet-bot` through the `go-gitea/gitea` provider. The content is sensitive in plans: an IPv6 /64 can be the client's public prefix |
| apply | the Box | reads `fleet_guard_exempt` from the site repo at its next Run, within 30 minutes; a fetch that fails keeps the last copy in `/var/lib/ha-fleet/site` |

The guard is a `bridge` table on frames toward the HA VM, with
`nf_conntrack_bridge` and no `br_netfilter`; the Box's own SSH is in the
`inet` table. Only completed handshakes and HA's refusals count, so a
spoofed SYN flood cannot get a real device blocked. Why HA keeps its own
address instead of NAT: ha-fleet/fleet ADR 0002.

| tier | ports | blocked when one source makes | block |
|---|---|---|---|
| strict | the Box's SSH 22 on the Site network; HA 22222, 4357 | more than 5 completed connections a minute to the port | that port, 1 hour |
| general | every other HA port | more than 60 completed connections a minute, burst 120 | HA, 10 minutes |
| scan | every HA port | more than 20 refused connections a minute | HA, 10 minutes |

Never blocked: exempt sources, the Site router, replies to HA's own
connections, UDP, ICMPv6, multicast and broadcast. On the Site network the
Box answers only SSH and Tailscale UDP.

### What a Box does when something fails

Plan and reasons: `docs/plans/2026-12-12-ha-fleet-resilience.md`, and for
the watch `docs/plans/2026-12-14-ha-fleet-box-watch.md`.

One program, `fleet-watch`, checks the Box every minute from a timer. It
makes a Repair only for a fault it can prove is on the Box's own side, so a
Box never restarts or reboots because our servers, the Site router or the
internet are down. Its state is `/var/lib/ha-fleet/watch.json`; it logs only
state changes and Repairs. Every Repair waits during a hold, the first 20
minutes of uptime and 03:00-05:00. `fleet-watch hold <minutes>` on the Box
holds every Repair, `fleet-watch hold 0` ends the hold; a hold ends at boot.

| failure | the Box | event |
|---|---|---|
| power cut | comes back by itself when the Installer set BIOS AC Recovery to Power On and POST Behavior to Continue on Warnings (the fleet manager's stick page lists both) | `power_cut`, with the last heartbeat; told apart from `crash` (a pstore record) and `reboot` (the clean-shutdown marker) |
| kernel panic or lockup | reboots 10 s later (`kernel.panic`, `softlockup_panic`, `hardlockup_panic`); softdog, fed by systemd, catches a hung PID 1. The Wyse has no hardware watchdog | `crash` |
| power cut during a kernel install | boots the previous kernel (see "Disk encryption and the Seal") | `fallback_boot` |
| cable moved | `fleet-link` renews the Box's and HA's addresses | `cable_out`, `cable_in` |
| internet down | HA runs on; Runs retry, events wait in the journal | `link_lost`, `link_back` with the hop that failed: `site`, `internet` or `fleet` |
| slow line | one TCP handshake to the fleet a minute, a full HTTPS check every 15 minutes, about 1 MB a day | `slow_line` above a 500 ms hourly median |
| Site DNS fails | systemd-resolved asks 1.1.1.1 and 9.9.9.9 in parallel with the Site's servers | none |
| HA page silent 15 min | `fleet-watch`: restarts HA Core, then the VM, in the transient unit `fleet-watch-ha`; skips Supervisor jobs; backoff 1 h, 4 h, 24 h; stops after 2 VM restarts | `ha_restarted`, `vm_restarted`, `needs_person` |
| HA VM stopped | `fleet-watch` starts it, unless a Run or a Reset holds the Run lock | `vm_started` |
| Tunnel process hung | `fleet-watch` asks cloudflared's ready page on `127.0.0.1:20241`; no answer twice in a row restarts `cloudflared-fleet` at once, again after 10 min and 1 h, then every 4 h. Never reboots for it. A ready page that answers without a connection (Cloudflare or the line is down) gets no Repair | `tunnel_lost`, `tunnel_restarted`, `tunnel_back` |
| Admin link process hung | the same for `tailscaled`, through its LocalAPI socket. Running but not connected to Headscale gets no Repair | `admin_link_lost`, `admin_link_restarted`, `admin_link_back` |
| network port stuck | the cable is in, but no packet arrives for 5 minutes or the kernel reports a transmit timeout: `fleet-watch` takes the port down and up, and `fleet-link` takes that as no cable move. Still stuck 15 minutes later: a Repair reboot, unless a Run, a Reset, dpkg, unattended-upgrades or the Seal (`fleet-seal may-reboot`) refuses it. At most one Repair reboot in 6 h of uptime and 2 in all; a 24 h healthy port restores the budget | `port_stuck`, `port_reset`, `repair_held`, `repair_reboot`, `port_back`, `needs_person` |
| HAOS hangs | the VM's i6300esb watchdog resets it (HAOS feeds it every 300 s) | `vm_watchdog` |
| the host reboots | HAOS has no ACPI power button and ignores an ACPI shutdown, so the VM has the QEMU guest agent channel: `virsh shutdown` and libvirt-guests reach HAOS through the agent, and it shuts down cleanly (21 s on ha1) instead of being killed after 120 s | none |

A `needs_person` event posts to the fleet's Slack channel once, when the
worker first stores it. A Box that goes offline gets the fleet manager's
offline alert, so the watch writes nothing for that.

Line promise: installs need 50 Mbit/s; daily operation needs 10 Mbit/s down
and 2 up. The Box's own downloads have no cap and stay in the night window.

## Backups

Every Sunday at 02:00 site time each Box's Home Assistant makes a full,
encrypted backup and sends it to the backup store. A person restores any of
the Site's backups from Home Assistant's own Backups page. Spec: fleet
manager repo `specs/002-ha-reset-backups/`.

| part | where | what |
|---|---|---|
| bucket | Garage app bucket `ha-fleet-backups` (`stacks/garage`, `local.app_buckets`) | 10 GiB for all Sites together. A write past it fails, and WebDAV answers 405 |
| front | `stacks/ha-fleet-backups`: one pod, three `rclone serve webdav` containers (`files/serve.sh`) in the python image, with rclone's binary copied from the rclone image | each container serves one path with `--baseurl`, `--auth-proxy files/fleet_auth.py` and `--dir-cache-time 5s` |
| address | https://ha-fleet-backups.viktorbarzin.me, DNS-only (A and AAAA to the WAN address, as Forgejo) | Cloudflare's proxy refuses a request body over 100 MB. Inside the cluster the name resolves to Traefik's internal address, so the worker reaches it there |

| path | login | reaches |
|---|---|---|
| `/sites/` | `site-<id>-v<N>` | `sites/<id>/`, read and write |
| `/golden/` | any valid Site login | `golden/`, read only |
| `/all/` | `admin` | the whole bucket, read and write |

`<id>` is the Site's store id: the slug it was added with, kept in the site
entry's `store_id` (`homelab fleet add` writes it; absent means the slug). A
rename keeps it, so the Site's Home Assistant backup location, its folder and
its old backups keep working. A Site's store password is the lowercase hex
sha256 of `<master>:<id>:<N>`. `master` is in `secret/ha-fleet-backups`; `N`
is the site entry's `store_login_version`, 1 when absent. `stacks/ha-fleet`
computes the same login into `secret/ha-fleet/<slug>` and
`secret/ha-fleet-login/<slug>`, and `fleet_auth.py` checks it, so a new Site
needs no step in the store. `fleet_auth.py` refuses the `<id>:<N>` pairs
in `local.revoked_logins` and refuses `admin` outside `/all/`.

To replace one Site's leaked login:

1. Raise the Site's `store_login_version` in `_sites` by one.
2. Add `"<id>:<old N>"` to `local.revoked_logins` in `stacks/ha-fleet-backups`.
3. Apply `stacks/ha-fleet-backups`, then `stacks/ha-fleet`.
4. Give the Site's Home Assistant the new login in its WebDAV integration
   (reconfigure it with the values in Show logins), or Reset the Box.

Never raise `secrets_version` in `stacks/ha-fleet-backups`: it writes a new
`master`, which changes every Site's store password, and every provisioned
Home Assistant then needs its new login. `url` is in the same write.

On a Box, `ha-bootstrap` sets the backups at provisioning
(`backup.set-at-provisioning`):

- one `webdav` backup location with URL `<url>/sites/`, the Site login and
  `backup_path` `/`;
- automatic backups to that location only: Home Assistant with its
  database, every add-on, and the folders `share`, `ssl` and `addons/local`
  (`media` stays out, for size), encrypted with the Site's `backup_key`;
- retention 4 and a weekly schedule, Sundays at 02:00, after Home Assistant's time
  zone is set to the Site's (`provision.site-time-zone`).

Each backup is two files in the Site's folder, as Home Assistant's webdav
agent writes them: `<name>_<YYYY-MM-DD_HH.MM_SSffffff>.tar` (spaces become
`_`) and the same name with `.metadata.json`. A weekly backup has
`extra_metadata.with_automatic_settings` true; a pre-Reset backup is named
`Pre-Reset <UTC time>` and has it false; one a person makes by hand has it
false and any other name.

Every 10 minutes the worker lists `/all/sites/` and `/all/golden/` with the
admin login (`HA_FLEET_BACKUPS_URL`, `HA_FLEET_BACKUPS_ADMIN_PASSWORD`,
`HA_FLEET_BACKUPS_QUOTA_BYTES` in `worker.tf`):

- it keeps the 4 newest weekly backups of each Site, whichever Home
  Assistant instance made them, and deletes the older ones, both files
  (`backup.keeps-four`). Home Assistant's own retention counts only its
  current instance, so after a Reset it would leave the old ones;
- it deletes pre-Reset backups after 30 days (`backup.pre-reset-30d`) and
  never deletes a backup made by hand;
- it writes the sizes and the newest backup of each Site to `backup_status`,
  which the web app's `/metrics` exports.

| alert | fires when | series |
|---|---|---|
| `HAFleetBackupStoreNearFull` | the store is past 80% of its quota for 30 minutes; the summary names how full | `ha_fleet_backup_store_bytes`, `ha_fleet_backup_store_quota_bytes` |
| `HAFleetSiteBackupStale` | a Site's newest backup, else its last provisioning time, else the first poll that saw its Home Assistant, is over 8 days old for 30 minutes; names the Site | `ha_fleet_site_backup_newest_seconds{site}` |
| `HAFleetBackupStatusStale` | the worker's last read of the store is over an hour old, or no web pod exported it for an hour, for 15 minutes (a Prometheus restart empties the head and would otherwise fire it once) | `ha_fleet_backup_status_read_seconds` |
| `HAFleetBackupUploadRefused` | a PUT to the store's `/sites/` router was answered other than 2xx in the last hour, at once with no `for`; fleet-wide, since Traefik's count names no Site. It also catches a refusal that starts a new Traefik series, which `increase()` misses (a series with no sample in the hour before the last hour), and waits 65 minutes after a Prometheus restart. The description gives the access log query for the address and the `cscli` command | `traefik_router_requests_total{router=~"ha-fleet-backups-.*-sites@kubernetes",method="PUT"}` |
| `HAFleetConfigExportStale` | a provisioned Site's newest `last-export` commit, else its provisioning time, is over 48 hours old for 30 minutes; names the Site | `ha_fleet_site_config_export_seconds{site}` |
| `HAFleetRepoMirrorBroken` | a fleet repo's last push to its GitHub copy with no error is over 24 hours old for 30 minutes, or the repo has had no copy since its series appeared 24 hours ago; names the repo | `ha_fleet_repo_mirror_ok_seconds{repo}` |

The rules are in `stacks/monitoring` (`alert_rules/ha-fleet-manager.yaml`,
group "HA fleet manager"); `tests/ha-fleet-alerts.test.sh` tests them. The store
has no Uptime Kuma monitor: `/` has no route and every path answers 401
without a login, so `HAFleetBackupStatusStale` is its health signal.

Who hears them: `stacks/notify` sends each alert to the people whose
settings on https://notify.viktorbarzin.me choose the alert or its rule
group (`subs.targets_for_alert`). Those settings are Authentik user
attributes (key `notify`), not code in this repo, so no apply sets them.
`alert.reaches-viktor` holds only while Viktor's settings choose Slack for the
group, `groups: {"HA fleet manager": [slack]}` (the group "HA fleet manager"
on the settings page). Then every rule in the group, a rule added later too,
reaches his Slack. A warning that nobody chose reaches nobody: the `#alerts`
fallback for unrouted alerts covers only critical and security ones
(`stacks/notify/files/adapter.py`). Until 2026-12-24 his settings chose no
HA fleet group, so HA fleet warnings reached no one and the
`HAFleetSiteBackupStale` that fired on 2026-12-21 went unseen. Since
2026-12-24 they choose Slack for the group. Before you
count on an HA fleet alert, open the settings page and check the group.
`tests/ha-fleet-backups.test.sh` runs `fleet_auth.py` and the three fronts
against Garage in docker.

Limits:

- One upload must finish within an hour, Traefik's websecure
  `readTimeout`: about 900 MB at the 2 Mbit/s uplink the fleet promises.
- Every Site's upload starts at 02:00 and they overlap. The sites front
  holds about 15 MiB per upload, with one 5 MiB part in flight
  (`fleet_auth.py`), so its 512Mi limit (`local.front_memory_mib`) holds
  about 30 at once. A larger fleet raises it.
- rclone keeps one lock per path for every login, so two Sites that PUT
  the same file name at once get 423 Locked. Home Assistant's names carry
  the time to the microsecond, so they do not meet.
- A PUT under a folder that does not exist answers 409, so a client makes
  the folder with MKCOL first. Home Assistant writes to the Site folder's
  root, which needs none.
- PROPFIND hrefs carry the path, as in `/all/sites/sim1/<file>`, and are
  percent-encoded except `:`.
- `/sites/` and `/golden/` keep Traefik's default rate limit: 10 requests
  a second per client, bursts of 50. `/all/` has none, because the worker's
  store read sends about 9 requests per Site in a row.
- Each GiB in Garage costs about 4 to 5 GiB on the host through the nightly
  copy (`docs/runbooks/garage.md`, "Storage cost").
- A Box provisioned before backups existed, such as ha1, has no backup
  settings. A Fleet admin Resets it to get them. Home Assistant's backup
  settings page cannot take the Site's backup key, and a key Home Assistant
  makes itself is not in Vault, so no later restore could read those
  backups. Such a Box has a series from the first status poll that saw its
  Home Assistant, so `HAFleetSiteBackupStale` fires for it about 8 days
  after that poll until it is Reset.

Apply order for a fresh store:

1. `stacks/vault`, by an admin: CI's policy may then write
   `secret/ha-fleet-backups`, and `ha-fleet-ops` may read it.
2. `stacks/garage`: the bucket and `secret/garage-apps/ha-fleet-backups`.
3. `stacks/ha-fleet-backups`: `secret/ha-fleet-backups` and the store.
4. `stacks/ha-fleet`, by an admin: every Site's backup key, reset token and
   store login. CI cannot write `secret/ha-fleet/*`. Until this step,
   `homelab fleet` fails on a missing Vault key; applied before step 3, the
   stack's plan fails to read `secret/ha-fleet-backups`.
5. `stacks/ha-fleet-manager`: the worker's store env and a worker image with
   the new CLI.

### GitHub copies

Every fleet repo has a private copy of the same name on Viktor's GitHub
account, `ViktorBarzin/<name>`, so the Site config history, the playbook
and the boot server's code outlive a loss of Forgejo or of the homelab
(spec 002, User Story 6). The copies are `ha-fleet/fleet`,
`viktor/fleet-boot` and every `ha-fleet/site-<slug>`. Each is a Forgejo
push mirror to `https://github.com/ViktorBarzin/<name>.git` with login
`ViktorBarzin`, interval `8h0m0s` and `sync_on_commit`, so Forgejo pushes
on every commit and every 8 hours. The full Site backups do not go there: one
is about 97 MB and GitHub refuses files over 100 MB.

`homelab fleet mirror <slug>`, or `--all` for every fleet repo, makes and
fixes them. For each repo it:

1. makes the GitHub repo private, or creates it private when it is missing;
2. replaces a push mirror whose last push failed or that names another
   copy, and leaves one with no error alone;
3. adds the push mirror when there is none and starts its first push.

A second run changes nothing and prints `mirror: ok, nothing changed`.
`--check [--json]` only reads Forgejo: per repo the copy, `last_update`,
`last_error` and, for Site repos, the newest export. The worker runs
`homelab fleet mirror --all --check --json` with each status poll and
writes the answer to the fleet manager's `repo_status` table, which the
web app exports as `ha_fleet_repo_mirror_ok_seconds{repo}` and
`ha_fleet_site_config_export_seconds{site}`.

- **The token.** Vault `secret/ha-fleet/_github` `token` is the fleet's
  own fine-grained token, used for nothing else. The CLI reads it from
  Vault and sends it only in request headers and as the push mirror's
  password, never in argv. A revoked token makes every push fail:
  `HAFleetRepoMirrorBroken` fires 24 hours later; write a new token to the
  same path and run `homelab fleet mirror --all`. Forgejo keeps every
  commit meanwhile, and the next push carries them.
- **The boot server.** Forgejo lets only a repo admin read or create push
  mirrors. `viktor/fleet-boot` sits outside the `ha-fleet` org, so
  `stacks/forgejo-acl` makes ha-fleet-bot an admin collaborator of that one
  repo.
- **Add.** `homelab fleet add` makes the copy after the apply. When GitHub
  refuses or does not answer, the add still succeeds and prints
  `warning: mirror missing (<reason>); run homelab fleet mirror <slug>`.
- **Rename.** After step 11 of "Renaming a Site", the copy
  `ViktorBarzin/site-<old>` is renamed to `site-<new>` and its push mirror
  replaced, since a mirror that names the old address breaks once a new
  repo takes that name. A failure there is a warning that
  `homelab fleet mirror <new>` finishes.
- **Remove.** `homelab fleet remove` archives the copy and keeps it, with
  the Site's config history. A failure there is a warning. The mirror
  step refuses an archived copy, so a new Site with an old slug needs that
  copy renamed or deleted on GitHub first.

The nightly config export writes the UTC time of the run to `last-export`
at the Site repo's root (`fleet-config-export` in `ha-fleet/fleet`), so
every night makes one commit even when nothing else changed. The newest
commit that touched `last-export` is the export time;
commits from `stacks/ha-fleet` to `site.yml` do not count.
`HAFleetConfigExportStale` fires when it is over 48 hours old.

The export writes `REDACTED` in place of every password, secret, token,
API key and webhook id in `.storage/core.config_entries`, so neither copy
holds an integration login (spec 002, config.redacts-secrets). GitGuardian
scans the GitHub copies; it flagged the MQTT and backup store passwords and
the companion app's tokens there on 2026-12-24, before this. Values
exported before 2026-12-25 stay in both repos' private history.

## Reset

A Reset wipes a Box's Home Assistant and provisions it again from the
golden backup, or from a fresh Home Assistant when none is saved. The Site's
logins and hostname stay.

| started by | how |
|---|---|
| a Fleet admin | the Site page's Reset button, after typing the slug, queues Request `reset`. The worker runs `homelab fleet reset <slug>`, which sends `{"reset_token", "backup"}` on stdin to `sudo -n /usr/local/sbin/fleet-ops reset` on the Box. A Request for an offline Box stays queued until the Box is online |
| a Home Assistant admin | the admin-only "Fleet" dashboard's Reset button calls `rest_command.ha_fleet_reset`, which posts the Site's reset token to `fleet-reset-listen` on `192.168.100.1:8124`, reachable only from the Home Assistant VM |

On the Box, `fleet-reset.service`:

1. takes the Run lock `/run/fleet-pull.lock`, so no Run is in progress, and
   stops a Home Assistant Repair of `fleet-watch` that may still run
   (`fleet-watch-ha`); `fleet-watch` leaves the VM alone while the Reset runs;
2. asks Home Assistant for a full backup to the store named
   `Pre-Reset <UTC time>`, encrypted with the Site's key, and waits at most
   15 minutes for its `.metadata.json` to show in the store;
3. destroys the VM and deletes its disk, the provisioned mark and the old
   host keys;
4. runs the playbook under the held lock, which makes a new disk and
   provisions it.

A second Reset while one runs is refused with `reset already running`.
The steps reach the fleet manager as Box events with the next status poll:

| event | when |
|---|---|
| `reset_started` | the Reset holds the lock; `by` is `fleet-manager` or `home-assistant` |
| `reset_backup` / `reset_no_backup` | the pre-Reset backup is in the store, or was not made, with the reason |
| `reset_wiped` | the VM disk is deleted |
| `provisioned` / `provision_failed` | `ha-bootstrap` wrote the mark, with `golden_sha256` when a golden backup was used, or failed with the reason |
| `golden_skipped` | provisioning did not use the golden backup, with the reason |
| `config_export_failed` | the nightly config export failed, with the reason |

A Box on a Release from before Reset refuses the verb, and the Request fails
with that message.

## Golden base

The golden backup is the Home Assistant every provisioning starts from.
A Fleet admin sets one Home Assistant up by hand, makes an encrypted backup
of it, downloads it with its key, and on the devvm runs
`homelab fleet golden save <file>`. The command asks for the key and the
owner login on the terminal, or reads them as JSON on stdin, and:

1. refuses a file without `backup.json`;
2. makes `golden/` with MKCOL and uploads `golden/<sha256>.tar` with the
   admin login;
3. writes `golden/current.json`: `sha256`, `key`, `owner_username`,
   `owner_password`, `made_at`, `saved_at`, `saved_by`;
4. writes the same fields, without `made_at`, to `secret/ha-fleet/_golden`.

Old golden files stay, so a Box in the middle of provisioning still finds
its own. Boxes already provisioned do not change. The fleet manager's
`/base` page shows the current golden backup from the worker's poll.

At provisioning, `ha-bootstrap` onboards the Site admin first, so Home
Assistant is never open to onboarding. It then reads `golden/current.json`
with the Site login, checks the file's sha256, uploads it to Home Assistant
and restores it with the golden key. After the restore it deletes every
user but the owner, renames the owner to the Site admin, sets the Site's
password, revokes every refresh token, and sets the Site's own values on top
(logins, country, time zone, reverse proxy and ban settings, backups, reset
token). A golden backup that cannot be restored leaves the fresh Home
Assistant, with a `golden_skipped` event that says why, and is deleted from
the local backups.

`current.json` holds the golden key and owner login and every valid Site
login reads it. They open only the golden backup, which every Box restores
anyway, and provisioning renames the owner and revokes its tokens.

## Constraints found in testing

- The Secure Boot iPXE build has native NIC drivers only (Realtek, Intel e1000/e1000e, a few others). It has no virtio and no SNP fallback, so a VM needs an e1000e NIC.
- iPXE prints `Verification failed: Security Policy Violation` for the kernel before it falls back to the shim. That is expected.
- The installer downloads the 4 GB live ISO into RAM: a box needs 8 GB. Casper keeps it in the initramfs root, a tmpfs capped at half the RAM, so the kernel line carries `root=/dev/ram0` to make that root a ramfs. The netboot kernel and the ISO come from the same point release.
- Subiquity re-applies the network and checks for a default route before DHCP is back, then installs offline from the ISO. The ISO has no `ansible-core`, so `install.sh` installs the box packages from the archive in late-commands, not through autoinstall `packages`.
- iPXE hands over to the local disk with `exit 1`. UEFI firmware stops at the first boot entry that returns success and shows its boot menu; a failure makes it take the next entry. `fleet-bootorder` keeps that entry Ubuntu: the order is iPXE, Ubuntu, then the rest.
- Home Assistant 2026.12 listens on port 80 and answers 8123 with a redirect. The tunnel origin, the admin proxy upstream and `ha-bootstrap` use port 80; admins still reach the box on 8123. `ha-bootstrap` follows no redirects, so a future port move fails with a clear error.
- `ha-bootstrap` changes Home Assistant only until provisioning is complete (Viktor, 2026-12-12). A complete run writes `/var/lib/ha-fleet/ha-provisioned`; while that file exists, a run does not contact Home Assistant, so a person's settings stay. Admins change Home Assistant by hand. A Reset and the nightly config export are the only things that reach a provisioned Home Assistant (see "Backups" and "Reset"). The VM itself still follows the playbook. The haos role deletes the file when it makes a new VM disk, because anyone who opens a new Home Assistant's page could onboard it; deleting the file by hand also provisions again.
- Home Assistant 2026.12 keeps its `http` settings (trusted proxy, ip_ban) in `.storage/http` and imports `configuration.yaml`'s `http:` only at its first start, which comes before `ha-bootstrap`. `ha-bootstrap` sets them through the `http/config/configure` websocket command, waits until a request with `X-Forwarded-For` from the box passes, then sends `http/config/promote`; an unpromoted config reverts after 5 minutes. Its final proof sends that request too, because a direct login passes even when every proxied request gets HTTP 400.
- The Supervisor runs a job of its own on Core, such as its first start of a fresh Core, for some seconds after Core answers as running, and it refuses a restore or a restart of Core in that time ("Another job is running for job group home_assistant_core"). Home Assistant does not ask again: `http/config/configure` left the proxy settings pending on every run, and the first golden Reset on sim2 came back as a fresh Home Assistant. `ha-bootstrap` therefore waits, up to 15 minutes, until `ha jobs info` lists no running `home_assistant_core*` job before the golden restore and before `http/config/configure`; if the proxy is still not trusted 5 minutes later, it restarts Core itself.
- `fleet-<slug>.viktorbarzin.me` exists only in Cloudflare. The internal `viktorbarzin.me` zone does not carry it, so the name gives NXDOMAIN on the home networks and the devvm (`docs/architecture/dns.md`, superset rule). Admins use the tailnet path; to test the public path from inside, pin a public answer with `curl --resolve`.
- Cloudflare's edge routes a new fleet hostname a minute or two after its DNS record exists; until then the zone's `*.viktorbarzin.me` wildcard answers 404 from the homelab tunnel. A box runs one connector, so switching it takes the old hostname down. A move therefore switches the box only once the new hostname is routed (Cloudflare answers 530, a tunnel with no connector, instead of the wildcard's 404), and removes the old tunnel only once the new hostname answers 200. The edge learns a route one node at a time, so a 530 can be followed by a 404 again; each check therefore needs three passing answers in a row. Both checks go through the edge, resolved over public DNS-over-HTTPS, and wait at most 5 minutes; on a timeout both tunnels stay. On 2026-12-09 routing took 60 to 95 seconds.
- Cloudflare's browser integrity check answers Python's default `urllib` user agent with `403 error code: 1010`. `ha-bootstrap` talks to Home Assistant directly, so only test tools that call the public URL meet it.
- The playbook runs with `force_handlers`: a run that fails in `ha_bootstrap` still reloads nginx, so the admin proxy listens on 8123 before the next run.
- Ubuntu 24.04's systemd 255 does not extend PCR 15 for `tpm2-measure-pcr` in crypttab without a measured UKI, so the Seal's own initrd unit extends it.
- LUKS gives a new keyslot the lowest free number, not the next one. Until ha-fleet/fleet a65afe2 the Reseal kept the token with the highest slot, so it could wipe its own new token and keep the old Seal; the planned-change proof boot still passed, because the one-boot token opened the disk. The next unplanned boot was Locked with `PCR unknown` (a Box's power cut test, 2026-12-14). Now the Seal counts as holding only when the token's `tpm2-policy-hash` equals the PolicyPCR digest of this boot's PCR 4, 7, 8 and 9 with PCR 15 at zero, which is what the TPM checks. systemd 255 says `Failed to unseal secret using TPM2: Operation not permitted` when that digest differs.
- A hostonly dracut initrd carries only the root disk's drivers; the Seal's dracut module adds the wired NIC drivers so the Locked report gets out.
- OVMF with Secure Boot keys refuses QEMU's `-kernel` boot. A lab install from `-kernel` runs with keyless OVMF vars; enroll the Microsoft keys afterwards (`virt-fw-vars --enroll-microsoft`).
- A reinstall leaves the earlier install's `ha-fleet iPXE` entry in the firmware, pointing at an ESP that is gone. The firmware skips a dead entry, so iPXE silently left the boot chain of ha1. The install deletes old fleet entries, and `fleet-bootorder` picks the entry on the ESP the Box runs from. On an encrypted Box the bootorder role arms the Seal before it changes the order, since a new order changes PCR 4.
- A cable moved to another network is invisible to DHCP on both sides: the Home Assistant VM's port keeps `br0` up, and the VM's own link never goes down. `fleet-link` (network role) watches the Ethernet port and, on each replug, restarts `br0`'s DHCP and takes the VM's link down for 10 s. On 2026-12-12 ha1 had both new addresses 12 s after the cable went in.
- HAOS imports the CONFIG disk at every boot and replaces all its NetworkManager connections with the disk's. The disk therefore carries the LAN connection (`fleet-lan`) as well as `fleet-int`; network changes made in Home Assistant's settings last until the VM restarts. The haos role copies a new image over the old file, since a running VM keeps reading the file it opened, and pushes the connections to a running VM over the HAOS host shell.
- `homelab fleet remove` needs the box powered off: Cloudflare refuses to delete the tunnel of a box that is still connected.
- The CI `ci` Vault role reads `secret/ha-fleet/*` and `secret/ha-fleet-login/*` but cannot write them. Sites change only through `homelab fleet`, run by an admin or by the fleet manager worker, which applies `stacks/ha-fleet` itself; a CI apply of an unchanged site list is a no-op. Both writers use check-and-set writes on `_sites` and `_domain`, so a write that races another fails and is rerun.
- CrowdSec bans by address, and a Site's Box, Home Assistant and phones share one public address. A Box's `fleet-report` retries 3 times, so a report whose detail tripped the CRS shell rule 932160 made 4 blocks in seconds and the appsec-native scenario banned the whole Site for 4h (since 2027-01-02 shell-rule blocks no longer ban); Home Assistant's backup to `ha-fleet-backups` then failed with "No connection" (2026-12-20). `fleet-boot.viktorbarzin.me/api/report` is excluded from the CRS detection rules in `viktor/crs-setup` (`stacks/crowdsec`). So is `ha-fleet-backups.viktorbarzin.me/sites/`: CRS 403'd every backup upload, a PUT of the encrypted tar, from 2026-12-22 to 2026-12-24, while the Site's PROPFINDs passed, so Home Assistant showed a failed backup and the store kept the 2026-12-13 one. A Site that suddenly gets `403 Forbidden` from our hosts: `cscli alerts list --ip <address>` on the CrowdSec LAPI pod. Since 2026-12-24 `HAFleetBackupUploadRefused` fires within the hour of such a refusal (see "Backups").

## Testing with a simulated box

`stacks/ha-fleet-sim` makes VM 310 with an SMBIOS serial as the service tag,
the USB image as a USB stick (`bootindex=0` plays the F12 pick) and QEMU's
FTDI `usb-serial` as the RS485 adapter, on a `ringbuf` backend: QEMU attaches the device to the guest only once its backend is open, and `null` never is. Set `usb_plugged = false` to pull the
stick out. Remove the VM by deleting it from `local.boxes`; between test runs `sim1` stays there commented out.

Behind the NAT the box uses the Proxmox host's resolver, which answers `fleet-boot.viktorbarzin.me` with Traefik's internal address 10.0.20.203, so a plain run tests the boot against Traefik's certificate. To boot through Cloudflare's edge as a client site does, start the VM, stop it at once (`qm stop 310`), and run the command from `qm showcmd 310 --pretty 0` inside `unshare -m` with a bind-mounted `/etc/resolv.conf` that names public resolvers. QEMU's NAT forwards the guest's DNS to the resolver in that file. On 2026-12-09 that run went through the edge end to end: the iPXE 2.0.0 Secure Boot build accepted Cloudflare's certificate, and Traefik logged the `/ipxe`, `/nocloud`, `/api/claim` and `/api/report` requests from the `cloudflared` pods. Forgejo is a DNS-only name, so its pulls reached our WAN address through the router's NAT reflection.

The VM has a TPM 2.0 (`tpm_state`) and Microsoft's Secure Boot keys, so its
install encrypts the disk as a Wyse 5070 does. The `sim-qemu` profile puts
the console on the serial port, so `qm terminal 310` shows the Recovery key
prompt of a Locked sim.

A test run from an empty disk:

1. `homelab fleet add sim1 SIM5070 --profile sim-qemu --location "Proxmox test VM 310"` arms the site.
2. Uncomment `sim1` and run `homelab tf apply ha-fleet-sim`. For a later run on an existing VM, `homelab tf apply ha-fleet-sim '-replace=proxmox_virtual_environment_vm.box["sim1"]'` gives it a new disk.
3. Watch the boot server events for `SIM5070`: `installer-served`, `claimed`, `local-boot`, then `ready`. On 2026-12-09 that took 35 minutes.
4. To finish, power the VM off (`qm shutdown 310`), run `homelab fleet remove sim1 --yes`, comment `sim1` out again and apply.

The VM's LAN port is QEMU user-mode NAT, not `vmbr0`. Behind the NAT the box
reaches the services through the Proxmox host, and nothing on the LAN reaches
the box, as at a client site.

A real Box on the home LAN gets the in-cluster ingress from the home DNS for
`viktorbarzin.me` names. Until 2026-12-11 OPNsense sent the replies back
through the home router, which dropped them, so every connection from a home
device to the cluster timed out. ha1's first install failed that way. The
OPNsense rule "Home network to the internal VLANs, replies straight back" now
covers all of 192.168.1.0/24 (`docs/architecture/networking.md`). For debugging,
`ssh -J root@192.168.1.127 -p 2310 fleet@127.0.0.1` reaches the box's SSH
once the playbook has installed the admin keys.
