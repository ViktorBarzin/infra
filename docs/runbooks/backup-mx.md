# Backup MX (Oracle Always-Free relay) — runbook

Backup MX for `viktorbarzin.me` per [ADR-0019](../adr/0019-backup-mx-self-hosted-oracle-relay.md).
Design: [plan](../plans/2026-07-04-backup-mx-design.md). Built + all gates passed 2026-07-08.
Since [ADR-0020](../adr/0020-mx2-outage-failover-and-external-vantage.md) (2026-07-08) the
VM also carries the **failover tenants**: the status page, edge-unreachable alerting
and the **Maintenance window** alert. See [§ Status page / failover tenants](#status-page--failover-tenants-adr-0020).

## What it is

A disposable Postfix store-and-forward relay, `mx2.viktorbarzin.me`, on an Oracle
Cloud **Always-Free** `VM.Standard.E2.1.Micro` (Frankfurt AD-3). Published as
**MX priority 20** behind the primary (`mail.viktorbarzin.me`, pri 1). When the
homelab is unreachable, senders fall to mx2, which accepts and queues mail up to
**30 days**, then drains it to the primary on recovery. Nothing is lost for
outages ≤ 30 days.

```
sender ─MX─┬─ pri 1  mail.viktorbarzin.me → OPNsense HAProxy → mailserver pod
           └─ pri 20 mx2.viktorbarzin.me (Oracle VM)
                       │ accepts + queues (≤30d)
                       └ drains: postfix → WireGuard tunnel → 10.0.20.1:25 (HAProxy) → primary
```

- **Drain rides WireGuard, not the WAN.** mx2 is a road-warrior peer on the
  OPNsense WireGuard hub `wg0` (tunnel IP `10.3.2.10`; pfSense's `tun_wg0`
  before 2026-11-10); the drain to `10.0.20.1:25` is UDP-encapsulated to
  `:51821`, so Oracle's tenancy-wide egress-25 block never applies and no new
  WAN mail port exists. Drain TLS is `none` (redundant inside
  the encrypted tunnel; opportunistic STARTTLS to the IP literal fails the
  handshake anyway).
- **Reserved public IP** `92.5.132.215` — stable across stop/start; four controls
  key on it (DNS A, Oracle security list, scrape allowlist) or on the tunnel IP
  (the primary's drain exemption).
- **Account is free-only** (PAYG deferred — the £80 upgrade pre-auth took while
  Revolut was rejected as prepaid-class). Idle-reclamation defense = a
  load-bearing `keepalive-cpu.service` (`stress-ng --cpu-load 30`, idle sched
  priority) — since ADR-0020, gatus' real probe traffic helps defend the same
  bar. Quarterly: log into the OCI console once (30-day account-abandonment
  clause).
- **Not just mail anymore (ADR-0020, 2026-07-08)**: mx2 is also the homelab's
  external vantage. It serves `status.viktorbarzin.me` and fires edge-unreachable
  Slack alerts. Since 2026-12-21 the edge Worker no longer fetches mx2's
  `/error.html`: its outage page is inlined in the script (ADR-0020 update).
  Both pages come from the shared template `modules/error_page` (spec 009).
  **Mail keeps priority** on the 1 GB box; the tenants are capped
  (gatus `MemoryMax=128M`). Details + drill in the dedicated section below.

## Secrets (Vault — `secret/viktor` unless noted)

| Key | Use |
|-----|-----|
| `oci_api_private_key`, `oci_api_key_fingerprint`, `oci_user_ocid`, `oci_tenancy_ocid` | OCI Terraform provider + `oci` CLI |
| `backup_mx_ssh_private_key` / `_public_key` | break-glass SSH (key at `~/.ssh/backup-mx`) |
| `backup_mx_wg_private_key` / `_public_key` | WireGuard drain tunnel (pubkey is in the firewall's WireGuard peer, `playbooks/files/opnsense/wireguard.yml`) |
| `wg_psk_backup_mx`, in **`secret/opnsense`** | WireGuard preshared key of the drain tunnel. Cloud-init writes it to `wg0.conf` as `PresharedKey`, and the OPNsense playbook sets the same key on the hub peer. Change it on both ends together: `wg set wg0 peer <hub key> preshared-key <file>` on mx2, then the playbook |
| `backup_mx_headscale_preauth` | tailnet enrollment — **reusable + ephemeral**, so rebuilds need no re-mint |
| Slack webhook — in **`secret/platform`** | gatus edge-unreachable alerts (ADR-0020) — **baked into the gatus config at provision**; mx2 never reads Vault at runtime (unreachable mid-outage), so rotation = re-converge/rebuild |

## Disposability — recreate the VM from scratch

The VM is pure cattle: `stacks/backup-mx/` (OCI resources) + `cloud-init.yaml.tftpl`
(the entire machine) + Vault-held identity. **One command rebuilds it**, and the
firewall's WireGuard peer + primary exemption never need re-touching (they key on the
Vault-stable WG identity / tunnel IP):

```sh
# from a checkout with decrypted git-crypt files (head -c 9 config.tfvars is not GITCRYPT), TMPDIR off /tmp:
export TMPDIR=~/.tmp-tf
cd stacks/backup-mx
../../scripts/tg apply -replace=oci_core_instance.mx2   # ~8 min: full cloud-init re-run
```

cloud-init is idempotent and self-contained: OS-iptables ACCEPTs for
25/80/443/9100 (443 since ADR-0020, mirrored in the OCI security list),
egress-gated + retried package install (postfix/certbot/node-exporter/stress-ng/
wireguard, plus the ADR-0020 tenants nginx + gatus), **postfix debconf preseeded
+ `DEBIAN_FRONTEND=noninteractive`** (without this `apt install postfix` HANGS
on an interactive TUI and cloud-init never finishes), WireGuard up (`wg0`, key
from Vault, endpoint `vpn.viktorbarzin.me` + re-resolve timer), the
accept-and-queue Postfix config, certbot bootstrap (retries until DNS resolves;
webroot mode via nginx, SANs `mx2` + `status` since ADR-0020), the keep-alive,
and the status-page/error-page tenants. Nothing lives only on the box — any
hand-applied change is mirrored into cloud-init the same session (see
LIVE-CONVERGE vs REBUILD below).

Full teardown: `../../scripts/tg destroy` on `backup-mx`, then remove the
Cloudflare state that keys on mx2 in `stacks/cloudflared` — `backup_mx_a`,
`backup_mx_mx`, and since ADR-0020 the `status` A record (the status page dies
with the VM), and the firewall's WireGuard peer
(delete the `backup-mx (Oracle mx2, ADR-0019)` entry from
`playbooks/files/opnsense/wireguard.yml`, then run the OPNsense playbook with
`--tags wireguard`; the task prunes peers that are not in the YAML).

## The firewall side (WireGuard peer)

mx2 is a peer on the OPNsense WireGuard instance (device `wg0`, interface
`opt2`, `10.3.2.1/24`, port `51821`, pfSense's key), declared in
`playbooks/files/opnsense/wireguard.yml` as `backup-mx (Oracle mx2, ADR-0019)`
with public key `jxwL9ZmO…`, allowed IP `10.3.2.10/32` and the preshared key
from Vault `secret/opnsense` `wg_psk_backup_mx`, like the London,
Valchedrym and Mladost 3 site peers. It is part of OPNsense's `config.xml`,
which generates `/usr/local/etc/wireguard/wg0.conf`, so mx2 **survives reboots
and config restores**: no boot hook needed. Never add it in the GUI; edit the
YAML and apply:

```sh
cd ~/code/infra
ansible-playbook -i playbooks/inventory.ini playbooks/opnsense.yml -e opnsense_allow_production=true --tags wireguard --check --diff
ansible-playbook -i playbooks/inventory.ini playbooks/opnsense.yml -e opnsense_allow_production=true --tags wireguard
```

No extra firewall rule needed: `filter.yml` has an any→any pass on the
`WireGuard` interfaces. Verify:
`ssh root@10.0.10.1 'wg show wg0 peers | wc -l'` → **4** (valchedrym, london,
mx2, mladost3; checked 2026-11-10).

On pfSense (before the 2026-11-10 cutover) mx2 was a WireGuard package peer on
`tun_wg0`, added through Services > WireGuard > Peers or
`scripts/pfsense-backup-mx-wg.sh`; neither applies to OPNsense.

> **History (2026-07-18):** mx2 had been added only as a *hand/live* peer (not a
> package peer), so the pfSense reboot during the Sofia power outage regenerated
> `tun_wg0.conf` without it and broke the drain (`connect to 10.0.20.1:25:
> Connection timed out`; ~16 emails deferred on mx2 — held, not lost). Fixed by
> promoting mx2 to a proper pfSense package peer; an interim boot-recovery
> `shellcmd` workaround was added then removed once the package peer was in place.
> See the [post-mortem](../post-mortems/2026-07-18-sofia-power-outage-unclean-shutdown.md).

## Operations

- **SSH in** (break-glass, homelab-WAN-locked): `ssh -i ~/.ssh/backup-mx ubuntu@92.5.132.215`
- **Mid-outage, if the tailnet/SSH is unreachable**: OCI serial console —
  `oci compute instance-console-connection create` (works with all ports/security
  lists blocked). Serial *console-history* is a boot-only ring buffer — useless
  for live debug; use SSH.
- **Inspect the queue**: `sudo postqueue -p`  ·  **force a drain**: `sudo postqueue -f`
  (or `sudo postsuper -r ALL` to reset deferrals)
- **Cert**: ONE cert, SANs `mx2` + `status` — **webroot mode through nginx**
  since ADR-0020; certbot auto-renews (`certbot-bootstrap.timer` + the renew
  timer); port 80 stays open.
- **Verify the drain path** (from mx2): `python3 -c "import smtplib;s=smtplib.SMTP('10.0.20.1',25);print(s.ehlo(),s.mail('t@gmail.com'),s.rcpt('spam@viktorbarzin.me'));s.quit()"` → expect RCPT `250`.
- **Drain stuck with `connect to 10.0.20.1[10.0.20.1]:25: Connection timed out`**:
  mx2's WG peer is missing from the firewall's `wg0`. Diagnose on mx2:
  `sudo wg show wg0 latest-handshakes` is stale (hours) and `ping -c2 10.0.20.1`
  fails; on OPNsense (`ssh root@10.0.10.1`): `wg show wg0 peers | grep -c jxwL9Zm`
  = `0` (and check `grep -c jxwL9Zm /conf/config.xml`; if `0`, mx2 was dropped
  from the config). **Fix**: check the peer is still in
  `playbooks/files/opnsense/wireguard.yml` and re-run the playbook with
  `--tags wireguard`, then `sudo postqueue -f` on mx2. As part of `config.xml` it
  is regenerated into `wg0.conf` on every boot, so this should not recur.
- **VM hung, ports accept TCP but nothing answers** (seen 2026-09-26, 15:34 to
  16:29 UTC). SSH times out during the banner exchange, the status page never
  responds, and node-exporter and the Oracle Cloud Agent stop reporting in the
  same minute, while OCI still shows the instance `RUNNING`. The previous boot's
  journal had journald reporting memory pressure and no OOM kill, which fits the
  1 GB box thrashing without swap; the trigger was not identified. `BackupMxDown`
  stays green through this because it is a TCP connect to :25, which the kernel
  completes on its own. `StatusPageDown` and `up{job="backup-mx-node"}` are the
  signals that catch it. Recover by rebooting through the OCI API with the `oci`
  CLI already configured on the devvm (`~/.oci/config`, eu-frankfurt-1; the
  instance lives in the root compartment):
  ```sh
  TEN=$(awk -F= '/^tenancy/{print $2}' ~/.oci/config)
  ID=$(oci compute instance list --compartment-id "$TEN" --display-name mx2 --query 'data[0].id' --raw-output)
  oci compute instance action --action RESET --instance-id "$ID"
  ```
  `SOFTRESET` sends an ACPI shutdown first and waits up to 15 minutes before
  forcing the restart, and a hung guest uses all of it; `RESET` restarts at once.
  On 2026-09-26 SSH and the status page answered within a minute of OCI
  reporting `RUNNING`. Journald is persistent, so `sudo journalctl -b -1` shows
  the hung boot afterwards.

## Primary-side drain exemption

The primary permits mx2's tunnel IP `10.3.2.10` past `reject_unknown_client_hostname`
(a private IP has no PTR) via `check_client_access cidr:/tmp/docker-mailserver/backup-mx-permit.cidr`
(`10.3.2.10/32 OK`) prepended to `smtpd_sender_restrictions`
(`stacks/mailserver/modules/mailserver/main.tf` + `variables.tf`). `OK` clears
only client/helo/sender — relay is still gated by `smtpd_relay_restrictions`, so
no relay is granted (deliberately not `mynetworks`). The tunnel IP is also in
`smtpd_client_event_limit_exceptions` so a big post-outage drain isn't anvil-throttled
to ~30 msg/min (which would false-fire `BackupMxQueueStuck`).

## Filtering parity (added 2026-07-08, same-day audit)

A backup MX is a classic spam-filter bypass — spammers deliberately target the
higher-preference MX. Parity is split across the two hosts; all reputation
verdicts on mx2 are **4xx-only** (a backup MX that 5xxs manufactures the loss
it exists to prevent):

**On mx2** (`stacks/backup-mx/cloud-init.yaml.tftpl`, mirrors the primary):
- **postscreen** fronts :25 — pregreet `enforce` + Spamhaus zen DNSBL
  (`threshold 3`), with `-o soft_bounce=yes` on the postscreen service so its
  rejects are 450s, never 550s. Spamhaus resolves fine via the OCI
  per-instance resolver (verified). NOTE: the original bring-up guard
  `grep -q postscreen master.cf` matched Ubuntu's stock COMMENTED postscreen
  examples and silently skipped activation — mx2 ran bare smtpd until the
  2026-07-08 audit. The guard now matches only an active line.
- **anvil rate limits** identical to the primary (10 conn / 30 msg per 60s).
- **FCrDNS** (`reject_unknown_client_hostname`, 450) — so no-PTR clients can't
  use mx2 to dodge the primary's identical check.

**On the primary, for the drain stream** (`stacks/mailserver`):
- **rspamd `external_relay`** (`ip_map = 10.3.2.10/32`): scores drained mail
  against the ORIGINAL client IP from mx2's Received header, not the tunnel IP
  — without it rspamd treats 10.3.2.10 as `local_addrs` and skips the scan
  entirely (verified on the O5 mail: zero X-Spamd headers). Stamps the
  `BACKUP_MX_DRAIN` symbol.
- **rspamd `force_actions`**: when `BACKUP_MX_DRAIN` is present, downgrades
  reject/soft-reject to `add header` — spam is tagged and foldered, never
  5xx'd back to mx2 (a reject makes mx2 bounce, and its DSN can never leave —
  egress 25 blocked — so a false positive would be SILENT loss). A settings
  rule matching `ip = 10.3.2.10` does NOT work — external_relay rewrites the
  IP before settings match.
- **No policyd-spf**: policyd checks SPF against the CONNECTING IP, so any
  strict-SPF (`-all`) sender drained through mx2 was 550'd at RCPT. Until
  docker-mailserver 18 a user-patches.sh line added 10.3.2.10/32 to its
  `skip_addresses`; 18 disables policyd-spf by default, and the patch is gone.
  If `ENABLE_POLICYD_SPF=1` is ever set, restore that skip. SPF for drained
  mail is rspamd's job, against the original IP.
- **GTUBE exception**: rspamd handles the GTUBE test-string as a core
  pre-result that bypasses force_actions — a drained GTUBE still bounces.
  Only the literal test pattern does this; treat it as a canary.

Verify after changes: send through mx2 from an external client and check
`grep <subject> /var/log/mail/rspamd.log` on the pod shows `ip: <original>`,
`BACKUP_MX_DRAIN(0.00)`, and for a >11-score message an `add header` action
with mx2 logging `status=sent`, not `bounced`.

## Status page / failover tenants (ADR-0020)

mx2 doubles as the homelab's **external vantage**
([ADR-0020](../adr/0020-mx2-outage-failover-and-external-vantage.md), 2026-07-08;
the Mladost 3 router is a second, residential one, see
[`external-vantages.md`](external-vantages.md)):
`status.viktorbarzin.me` is a **grey-cloud A → 92.5.132.215**, so it resolves
and serves through a homelab + tunnel outage. Everything below is codified in
`stacks/backup-mx/cloud-init.yaml.tftpl` — the single source of truth for
on-box config. The edge Worker lives in
`stacks/cloudflared/modules/cloudflared/worker_failover.js` and does not
depend on mx2: tearing mx2 down leaves it working.

| Tenant | Unit(s) | What / where |
|--------|---------|--------------|
| gatus | `gatus.service` (`MemoryMax=128M`) | Status page + edge sentinels + Slack alerting. YAML config under `/etc/gatus/` (exact files: cloud-init). Probes public hostnames, plus the public IPv6 ingress by literal address; sentinel group = tunnel path (proxied host ⇔ cloudflared CONNECTED; it stops at the root's 307 to Anubis, one origin request per check) + direct path (`mail…:993` TCP) + one direct HTTPS host + IPv6 (`tcp://[2001:470:6e:43d::2]:443` and `:993`, 2026-11-02), failure-threshold 3. IPv6 is outbound only: DHCPv6 on `ens3` from `/etc/netplan/60-ipv6.yaml`, address `oci_core_ipv6.mx2`, no IPv6 ingress in the security list. Group `services` is display-only: Authentik, Immich, Nextcloud and Vault every 5 min (any answer under 500 is up, redirects not followed) plus the two mail ports; app health itself comes from the cluster (ADR-0070). Per-service alerting stays with in-cluster Alertmanager. mx2 pages ONLY for "homelab unreachable from the internet", plus group `pages` (2026-11-12): the pages.viktorbarzin.me `/assets/`, `/p/` and `/c/` paths through Cloudflare, which in-cluster probes cannot see, and group `maintenance` (2026-12-21, below). Live config change = edit `/etc/gatus/config.yaml` over SSH (backup first) and mirror it into `cloud-init.yaml.tftpl` the same day. |
| nginx | `nginx.service` | TLS for `status.viktorbarzin.me` (cert SANs `mx2`+`status`, certbot **webroot** mode) + serves its own copy of the Outage page at `/error.html`, a static file at `/var/www/failover/error.html`. The page is rendered in HCL from `modules/error_page` (the outage cause, the shared name `viktorbarzin.me`, no description) and written by cloud-init; its small print shows status 503 although nginx answers 200, and its script shows the visitor's local time. After a change to the template, write the new page to that path over SSH (no nginx reload needed) and keep cloud-init in step, as LIVE-CONVERGE below says: `metadata` is in `ignore_changes`, so an apply does not reach the live box. The edge Worker no longer fetches it (2026-12-21). Port 443 world-open (OCI seclist + OS iptables). |
| WG re-resolve | timer + oneshot pair (names: cloud-init) | Re-resolves `vpn.viktorbarzin.me` and re-sets the `wg0` peer endpoint — WireGuard resolves `Endpoint=` once, so a homelab WAN renumber would otherwise strand the drain forever. The DNS record itself is refreshed homelab-side (bead `code-dvla`); the CF token is never on mx2. |
| certbot renew | `certbot-bootstrap.timer` + stock renew timer | Webroot renewals through nginx; port 80 stays open (LE is multi-perspective, unscopeable). |

The Slack webhook is baked into the gatus config **at provision** from Vault
`secret/platform` — mx2 cannot reach Vault mid-outage, so there is no runtime
lookup; webhook rotation = re-converge (or rebuild).

### Maintenance window alert (group `maintenance`)

One gatus endpoint covers `ops.window-alert` in `specs/005-maintenance-window/spec.md`:
a **Maintenance window** left open for over 12 hours (ADR-0053).

| Field | Value |
|---|---|
| URL | `https://test-failover.viktorbarzin.me/.well-known/maintenance-window` |
| Interval | 15 min |
| Condition | `[STATUS] == 404` |
| Slack | `failure-threshold: 48`, `send-on-resolved: true` |

The outage Worker answers this path on the test-failover canary from the
maintenance marker in Workers KV: 404 when no window is open, 200 while one is,
503 when KV cannot be read. Anything but 404 counts as a failure, so a window
that `start` left half done is seen too. 48 failures at 15 min is 12 hours. The alert
lives on mx2 because Sofia's Prometheus and Alertmanager are off during a
window, and mx2 already holds the Slack webhook, so it needs no new secret.
The resolved message arrives when the window closes.

The endpoint is in `cloud-init.yaml.tftpl` and, by the SSH edit in LIVE-CONVERGE below, in the live `/etc/gatus/config.yaml`. A template change reaches the box only that way. Check with
`ssh -i ~/.ssh/backup-mx ubuntu@92.5.132.215 'sudo grep -n maintenance-window /etc/gatus/config.yaml'`.

**Quick health checks:**

```sh
curl -sS https://status.viktorbarzin.me/myip        # end-to-end: DNS → mx2 nginx TLS → app; no homelab dependency
ssh -i ~/.ssh/backup-mx ubuntu@92.5.132.215 'systemctl status gatus nginx --no-pager'
# on the box:
journalctl -u gatus -e                               # probe results + alert sends
journalctl -u nginx -e
systemctl list-timers | grep -Ei 'certbot|resolve'   # renew + WG re-resolve timers armed
```

### LIVE-CONVERGE vs REBUILD

cloud-init runs **once**, at first boot — it does NOT reconcile a running VM.
The 2026-07-08 tenants were **converged onto the live VM by hand** (SSH), with
the identical config codified into `cloud-init.yaml.tftpl` in the same change.
That mirror is the disposability invariant: **any live change MUST land in
cloud-init in the same session**, or the next rebuild silently sheds it. A
REBUILD (`tg apply -replace=oci_core_instance.mx2`, above) replays cloud-init
and reproduces mail + all ADR-0020 tenants with zero hand steps — if it
wouldn't, the cloud-init mirror has drifted and that is the bug to fix.

### Verification drill

The edge Worker is checked through two canary hosts. From the LAN or the
devvm, `*.viktorbarzin.me` resolves to Traefik through the Internal view, so
every check pins the Cloudflare edge address found through public DNS. A check
without the pin tests Traefik, not the Worker. Each check is one request to
Cloudflare; stop at the first 401, 403 or 429.

- **Outage page, any time, zero impact: `test-failover`.** A proxied CNAME to
  an all-zeros tunnel UUID, so the edge always answers 530 for it.

  ```sh
  edge=$(dig +short @1.1.1.1 test-failover.viktorbarzin.me | head -1)
  curl -si --resolve test-failover.viktorbarzin.me:443:$edge \
    https://test-failover.viktorbarzin.me/ -H 'Accept: text/html' | head -20
  ```

  Expect HTTP 503 with `x-failover: outage`, `Retry-After` and the outage
  page body. `Accept: text/html` is required: a machine client gets the raw
  530 by design.

- **Saved page, any time, zero impact: `failover-canary`** (spec 004,
  `outcome.canary-proves-serve`). A small nginx in `stacks/echo` with one
  fixed page at `/saved-canary`, behind an ingress with no forward auth, so
  its class is anonymous. The header `x-set-response-status-code: 502` makes
  the same URL answer 502; nothing else in the request changes the answer.
  The page is fixed on purpose: a canary that echoed the request could plant
  HTML as a shared **Saved page**. The Worker keys a copy on the full URL, so
  a fresh query string gives a URL with no copy.

  ```sh
  edge=$(dig +short @1.1.1.1 failover-canary.viktorbarzin.me | head -1)
  pin="--resolve failover-canary.viktorbarzin.me:443:$edge"
  url="https://failover-canary.viktorbarzin.me/saved-canary?run=$(date +%s)"
  # 1. Prime: a 200 text/html load is stored as a Saved page.
  curl -si $pin "$url" -H 'Accept: text/html' | head -5
  # 2. Fail the same URL: expect 200 and x-failover: saved.
  curl -si $pin "$url" -H 'Accept: text/html' -H 'x-set-response-status-code: 502' | head -10
  # 3. Fail a URL with no copy: expect the 502 to pass through unchanged.
  curl -si $pin "$url-fresh" -H 'Accept: text/html' -H 'x-set-response-status-code: 502' | head -5
  ```

  Run all three from the same machine, so they reach the same Cloudflare colo:
  a **Saved page** lives in one colo only. Step 3 returns the outage page
  instead when a **Maintenance window** is open. Every other path on the host
  answers 404, which is never stored.

- **Fail-open check.** Every apply of `stacks/cloudflared` runs
  `scripts/cf-worker-routes-fail-open` as a Terragrunt `after_hook`, in CI and
  locally, and a failing hook fails the apply. To check by hand without
  changing anything: `scripts/cf-worker-routes-fail-open --check`. It reads
  the routes once and exits 1 if any Worker route would answer 1027 when the
  quota runs out.

- **Full (deliberate outage, needs explicit human OK and a presence claim
  first):** scale the cloudflared deployment (`stacks/cloudflared`) to 0 for
  about 2 min. Confirm that pages loaded before show as **Saved pages**
  (`x-failover: saved`), other pages show the outage page and not a raw
  530/1033, and `status.viktorbarzin.me` stays up. Then scale back to the
  Terraform replica count (3) and confirm normal service. The gatus
  tunnel-path sentinel goes red during the drill; Slack fires only if the
  outage outlives failure-threshold 3. Inbound mail caught in the drill
  queues on mx2 and drains. That is expected, not a failure.

## VPN OCI PoP-2 (config portal, added 2026-07-13)

`mx2` doubles as **PoP-2** for the VPN config portal (`vpn.viktorbarzin.me`) — a
proxy egress via Oracle's IP that is **neither the home WAN nor Cloudflare**, the
diversification a censored-network client needs. Three transports, all egressing
through Oracle and each verified end-to-end (`curl` via the transport →
`ifconfig.me` == `92.5.132.215`):

| Transport | Listener | Binary / unit | Notes |
|---|---|---|---|
| VLESS-REALITY | `:8443/tcp` | `xray` (`v26.3.27`) / `xray.service` | `:443` is gatus/nginx (ADR-0020), so REALITY is on `:8443`. Decoy SNI `www.cloudflare.com`. |
| Shadowsocks | `:8388/tcp+udp` | same `xray` | chacha20-ietf-poly1305; same password as the portal identity. |
| dnstt DNS tunnel | `:53/udp` | `dnstt-server` / `dnstt.service` | Binds the **primary private IP** (`ens3`, OCI NATs the public IP to it — `0.0.0.0:53` collides with systemd-resolved's `127.0.0.5x` stub). Forwards to a loopback SOCKS (xray freedom). |

- **DNS delegation**: `t.viktorbarzin.me NS → mx2.viktorbarzin.me` (in-zone glue; `stacks/cloudflared`). A dnstt client resolves `<data>.t.viktorbarzin.me` through any DoH resolver → referred here.
- **Secrets** (Vault `secret/viktor`): `oci_reality_privkey` / `oci_reality_pubkey` / `oci_reality_shortid`, `oci_xray_uuid`, `oci_xray_ss_password`, `dnstt_server_privkey` / `dnstt_server_pubkey`.
- **IaC**: security-list ingress (`8443/tcp`, `8388/tcp+udp`, `53/udp`) in `stacks/backup-mx/main.tf`; provisioning in `cloud-init.yaml.tftpl` (`oci-vpn-pop-setup.sh` — installs pinned xray, builds dnstt from source, writes configs/units, opens iptables). Since `metadata` is `ignore_changes`, the running VM was configured live over break-glass SSH; the cloud-init is the rebuild recipe (see rebuild note below).
- **On REBUILD** (`scripts/tg apply -replace=oci_core_instance.mx2`): cloud-init runs `oci-vpn-pop-setup.sh` last (it installs `golang-go` to build dnstt — heavy on the 1 GB box, so a transient swapfile guards it). Verify with the drill below.

Verify the PoP live (from any host that can reach it):

```bash
# reachability
for p in 8443 8388; do nc -z -w4 92.5.132.215 $p && echo "$p ok"; done
# REALITY + SS egress (needs xray client; see the portal e2e in vpn-portal/)
# dnstt: dnstt-client -doh https://cloudflare-dns.com/dns-query \
#   -pubkey <secret/viktor:dnstt_server_pubkey> t.viktorbarzin.me 127.0.0.1:1080
# then: curl --socks5-hostname 127.0.0.1:1080 https://ifconfig.me  # -> 92.5.132.215
```

## Gotchas learned during bring-up (2026-07-08)

- **OCI egress TCP 25 is blocked tenancy-wide** — the drain works only because
  it's WireGuard-encapsulated. Inbound 25 (mail receipt) is fine.
- **OCI Ubuntu images REJECT all but 22** at the OS iptables layer regardless of
  the security list — cloud-init inserts ACCEPTs at the top.
- **postfix debconf hang** (above) — the #1 cause of a dead cloud-init.
- **SRS / postsrsd**: disabled on the PRIMARY (`ENABLE_SRS=0`) because postsrsd
  1.10 deterministically busy-loops on restart (see the mailserver.md
  troubleshooting entry). Unrelated to mx2, but the O5 scale-to-zero test is what
  exposed it. Re-enable once postsrsd is fixed.

## Gate results (2026-07-08, all PASSED)

O1 auth+capacity · O2 inbound 25 from internet (`220 mx2… ESMTP`) · O3 drain
end-to-end (RCPT 250 over the tunnel) · O4 LE cert issued · O5 failover
(mailserver scaled to 0 → external mail queued on mx2 → scaled up → drained
`status=sent`, queue empty).
