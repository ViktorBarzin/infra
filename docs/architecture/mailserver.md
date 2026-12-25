# Mail Server Architecture

Last updated: 2026-12-07 (rspamd files brand-impersonation mail in Junk, trusts a DMARC-checked sender list, checks URIBL against links only and keeps E2E probes out of Bayes; the Proxmox host relays its mail through the submission port. Previously 2026-12-06: rspamd signs with the RSA-3072 DKIM selector `mail2026b`; the selectors `mail` (RSA-2048) and `mail2026` (RSA-3072, used for a few hours on 2026-12-06) stay published until 2026-12-13. Previously 2026-11-10: OPNsense replaced pfSense as the edge firewall on the same addresses; HAProxy and the mail NAT moved with it. Previously 2026-04-19, code-yiu Phase 6: MetalLB LB retired; traffic enters via the firewall's HAProxy with PROXY v2)

## Overview

Self-hosted email for `viktorbarzin.me` using docker-mailserver 18.0.1 on Kubernetes. Inbound mail arrives directly via MX record to the home IP on port 25. Outbound mail relays through Brevo EU (`smtp-relay.brevo.com:587` — migrated from Mailgun on 2026-04-12; SPF record cut over on 2026-04-18). Roundcubemail provides webmail access. CrowdSec protects SMTP/IMAP from brute-force attacks using real client IPs: pfSense HAProxy injects the PROXY v2 header on each backend connection so the mailserver pod sees the true source IP despite kube-proxy SNAT. See [`runbooks/mailserver-opnsense-haproxy.md`](../runbooks/mailserver-opnsense-haproxy.md) for ops details.

## Architecture Diagram

Two independent paths into the mailserver pod:

- **External** (MX traffic, webmail clients over WAN): Internet → OPNsense → HAProxy → NodePort → **alt container ports** (2525/4465/5587/10993) that **require** PROXY v2 framing.
- **Intra-cluster** (Roundcube, E2E probe): same pod, **stock container ports** (25/465/587/993), **no** PROXY framing.

One Deployment, one pod, two sets of Postfix `master.cf` services + Dovecot `inet_listener` blocks, two Kubernetes Services (`mailserver` ClusterIP + `mailserver-proxy` NodePort).

```mermaid
flowchart TB
    %% External ingress path
    SENDER[Sending MTA<br/>arbitrary public IP] -->|MX lookup + SMTP<br/>:25| MX[mail.viktorbarzin.me<br/>A 176.12.22.76]
    SENDER -.->|primary unreachable →<br/>MX pri 20| MX2[mx2.viktorbarzin.me<br/>Oracle Always-Free<br/>92.5.132.215<br/>queue ≤30d — ADR-0019]
    MX2 -.->|drain: SMTP in WireGuard<br/>10.3.2.10 → 10.0.20.1:25<br/>UDP :51821| HAP
    MX --> FL[Sofia Flint<br/>port forward] --> PF[OPNsense WAN<br/>vtnet0 172.31.255.2]
    PF -->|NAT rdr<br/>WAN:25/465/587/993<br/>→ 10.0.20.1:same| HAP
    HAP[OPNsense HAProxy<br/>4 TCP frontends on 10.0.20.1<br/>send-proxy-v2 to backends]
    HAP -->|round-robin<br/>tcp-check inter 120s| KN{k8s worker<br/>node1..6}
    KN -->|NodePort 30125-30128<br/>ETP: Cluster → kube-proxy SNAT| PODEXT

    %% Internal ingress path
    RC[Roundcubemail pod] -->|SMTP :587 + IMAP :993<br/>no PROXY| SVC[Service mailserver<br/>ClusterIP 10.103.108.x<br/>25/465/587/993]
    PROBE[email-roundtrip-monitor<br/>CronJob every 20m] -->|IMAP :993<br/>no PROXY| SVC
    SVC -->|kube-proxy routes| PODINT

    %% The pod — two listener sets, one process tree
    subgraph POD["mailserver pod (docker-mailserver 18.0.1)"]
        direction LR
        PODEXT[Alt ports<br/>2525 / 4465 / 5587 / 10993<br/><b>PROXY v2 REQUIRED</b><br/>smtpd_upstream_proxy_protocol=haproxy<br/>haproxy = yes]
        PODINT[Stock ports<br/>25 / 465 / 587 / 993<br/>PROXY-free]
        PODEXT --> POSTFIX
        PODINT --> POSTFIX
        POSTFIX[Postfix<br/>postscreen + smtpd + cleanup + queue]
        POSTFIX --> RSPAMD[Rspamd<br/>spam + DKIM + DMARC]
        RSPAMD --> DOVECOT[Dovecot IMAP<br/>LMTP deliver]
        DOVECOT --> MAILBOX[(Maildir storage<br/>mailserver-data-encrypted PVC<br/>proxmox-lvm-encrypted LUKS2)]
    end

    %% Outbound
    POSTFIX -->|queued mail<br/>SASL + TLS| BREVO[Brevo EU Relay<br/>smtp-relay.brevo.com:587<br/>300/day free tier]
    BREVO --> RECIPIENT[External Recipient]

    %% Webmail HTTP path
    USER[User browser] -->|HTTPS| CF[Cloudflare proxy<br/>mail.viktorbarzin.me]
    CF --> TUNNEL[Cloudflared tunnel<br/>OPNsense → Traefik]
    TUNNEL --> TRAEFIK[Traefik Ingress<br/>Authentik-protected]
    TRAEFIK --> RC

    %% Security
    POSTFIX -.->|log stream<br/>real client IPs from PROXY v2| CSAGENT[CrowdSec Agent<br/>postfix + dovecot parsers]
    CSAGENT -.-> CSLAPI[CrowdSec LAPI]
    CSLAPI -.->|bouncer decisions<br/>ban external IPs| PF

    %% Monitoring
    PROBE -.->|Brevo HTTP API<br/>triggers external delivery| MX
    PROBE -.->|Push on roundtrip success| PUSH[Pushgateway + Uptime Kuma]

    classDef extPath fill:#ffedd5,stroke:#ea580c,stroke-width:2px
    classDef intPath fill:#dbeafe,stroke:#2563eb,stroke-width:2px
    classDef pod fill:#dcfce7,stroke:#15803d
    classDef sec fill:#fee2e2,stroke:#dc2626
    class SENDER,MX,PF,HAP,KN,PODEXT extPath
    class RC,PROBE,SVC,PODINT intPath
    class POSTFIX,RSPAMD,DOVECOT,MAILBOX pod
    class CSAGENT,CSLAPI sec
```

### PROXY v2 sequence (external SMTP roundtrip)

Illustrates the wire-level sequence of a Brevo probe email arriving at our MX. Same sequence applies to any external sender.

```mermaid
sequenceDiagram
    autonumber
    participant C as External MTA<br/>(e.g. Brevo 77.32.148.26)
    participant PF as OPNsense WAN<br/>172.31.255.2:25
    participant HAP as OPNsense HAProxy<br/>10.0.20.1:25
    participant N as k8s-node:30125<br/>ETP: Cluster
    participant P as Postfix postscreen<br/>pod:2525

    C->>PF: TCP SYN dst=176.12.22.76:25, the Flint forwards to 172.31.255.2:25
    PF->>HAP: NAT rdr rewrites dst → 10.0.20.1:25
    HAP->>N: TCP connect (src=10.0.20.1, dst=k8s-node:30125)
    Note over HAP,N: HAProxy opens a NEW TCP flow<br/>to the backend k8s node.
    HAP->>N: PROXY v2 header<br/>(source=77.32.148.26, dest=10.0.20.1)
    N->>P: kube-proxy SNAT src=k8s-node IP<br/>forwards PROXY header + payload to pod
    P->>P: Parse PROXY v2 header<br/>smtpd_client_addr := 77.32.148.26<br/>(despite kube-proxy SNAT on the wire)
    P-->>C: SMTP banner 220 mail.viktorbarzin.me
    C-->>P: EHLO / MAIL FROM / RCPT TO / DATA
    Note over P,C: Real client IP logged in maillog,<br/>fed to CrowdSec postfix parser.
    P->>P: → smtpd → Rspamd → Dovecot → mailbox
```


## Components

| Component | Version | Location | Purpose |
|-----------|---------|----------|---------|
| docker-mailserver | 18.0.1 | `mailserver` namespace | Postfix MTA + Dovecot IMAP + Rspamd (single container) |
| Roundcubemail | 1.6.13-apache | `mailserver` namespace | Webmail UI (MySQL-backed) |
| Rspamd | Built into docker-mailserver | — | Spam filtering, DKIM signing, DMARC verification |
| OPNsense HAProxy | 3.2.26 (plugin os-haproxy 5.1) | OPNsense VM 100, `playbooks/files/opnsense/haproxy.yml` | TCP reverse proxy injecting PROXY v2 for external mail |
| Brevo EU (ex-Sendinblue) | SaaS | — | Outbound SMTP relay (300/day free) |

Dovecot exporter was retired in code-1ik (2026-04-19) — `viktorbarzin/dovecot_exporter` speaks the pre-2.3 `old_stats` FIFO protocol which docker-mailserver 15.0.0's Dovecot 2.3.19 no longer emits.

## Port mapping

The mailserver pod exposes **8 TCP listeners**: 4 stock + 4 alt. Two Kubernetes Services front them depending on whether the client can inject PROXY v2.

| Mail protocol | Service port | K8s Service | Container port | NodePort | PROXY v2? | Who uses this path |
|---|---|---|---|---|---|---|
| SMTP (plain + STARTTLS) | 25  | `mailserver` ClusterIP | 25    | —     | ❌ stock | Intra-cluster only (not used — internal clients send via 587) |
| SMTPS (implicit TLS) | 465 | `mailserver` ClusterIP | 465   | —     | ❌ stock | Intra-cluster (Roundcube rarely uses this) |
| Submission (STARTTLS) | 587 | `mailserver` ClusterIP | 587   | —     | ❌ stock | **Roundcube pod** → mailserver.svc:587 |
| IMAPS | 993 | `mailserver` ClusterIP | 993   | —     | ❌ stock | **Roundcube pod** + E2E probe → mailserver.svc:993 |
| SMTP | 25  | `mailserver-proxy` NodePort | 2525  | 30125 | ✅ required | External MX traffic via OPNsense HAProxy |
| SMTPS | 465 | `mailserver-proxy` NodePort | 4465  | 30126 | ✅ required | External SMTPS submission |
| Submission | 587 | `mailserver-proxy` NodePort | 5587  | 30127 | ✅ required | External STARTTLS submission (mail clients over WAN) |
| IMAPS | 993 | `mailserver-proxy` NodePort | 10993 | 30128 | ✅ required | External IMAPS (mail clients over WAN) |

The alt listeners are set up by:
- **Postfix**: `user-patches.sh` (shipped via ConfigMap `mailserver-user-patches`) appends 3 entries to `master.cf` with `-o postscreen_upstream_proxy_protocol=haproxy` (for 2525) or `-o smtpd_upstream_proxy_protocol=haproxy` (for 4465/5587).
- **Dovecot**: `dovecot.cf` ConfigMap adds a second `inet_listener` inside `service imap-login` with `haproxy = yes`, plus `haproxy_trusted_networks = 10.0.20.0/24` to allow PROXY headers from the k8s node subnet (post kube-proxy SNAT the source IP is always a node IP).

## Mail Flow

### Inbound
```
Internet → MX: mail.viktorbarzin.me (priority 1)
         → A record: 176.12.22.76 (non-proxied Cloudflare DNS-only)
         → OPNsense NAT rdr: WAN:{25,465,587,993} → 10.0.20.1:{same}
         → OPNsense HAProxy (TCP mode, send-proxy-v2 on backend)
         → k8s-node:{30125..30128} NodePort (mailserver-proxy, ETP: Cluster)
         → kube-proxy → pod alt listener (2525/4465/5587/10993)
         → Postfix postscreen / smtpd / Dovecot parses PROXY v2 header
         → Rspamd (spam + DKIM + DMARC) → Dovecot → mailbox
```

**Backup MX (since 2026-07-08, ADR-0019):** `mx2.viktorbarzin.me` (MX pri 20) —
a Postfix store-and-forward relay on an Oracle Always-Free VM (reserved IP
`92.5.132.215`, Frankfurt AD-3). When the primary is unreachable, senders fall
to mx2, which accepts everything for the domain (catch-all semantics, no
reputation 5xx) and queues up to **30 days**, then drains to the primary over a
WireGuard tunnel (`10.3.2.10 → 10.0.20.1:25`, i.e. straight into the HAProxy
frontend above — UDP-encapsulated, so Oracle's egress-25 block doesn't apply
and no extra WAN port exists). The primary permits the PTR-less tunnel IP via
`check_client_access cidr:/tmp/docker-mailserver/backup-mx-permit.cidr`
prepended to `smtpd_sender_restrictions`, and exempts it from anvil limits so
large drains aren't throttled. **Filtering parity (2026-07-08):** mx2 runs
postscreen (pregreet + Spamhaus defer, 4xx-only via `soft_bounce`) + the
primary's anvil limits + FCrDNS; drained mail is scored by the primary's
rspamd against the ORIGINAL sender IP (`external_relay` ip_map), with the
action ladder capped at add_header (`force_actions` on the `BACKUP_MX_DRAIN`
symbol — a 5xx to the drain would make mx2 bounce into a void, i.e. silent
loss). policyd-spf, which would 550 strict-SPF senders at the tunnel IP,
is off by default since docker-mailserver 18, so SPF is rspamd's job alone. Sender MTAs' own 1–5 day retry (RFC 5321) remains the
fallback beneath that. Full as-built + recreate + parity details:
[`runbooks/backup-mx.md`](../runbooks/backup-mx.md).

### Outbound
```
Postfix → relayhost [smtp-relay.brevo.com]:587 (SASL auth + TLS required)
        → Brevo handles IP reputation, deliverability, bounce processing
        → 300 emails/day free tier (migrated from Mailgun 100/day on 2026-04-12)
```

### Webmail
```
https://mail.viktorbarzin.me → Traefik → Roundcubemail
  IMAP: ssl://mailserver:993 (internal K8s service)
  SMTP: tls://mailserver:587 (internal K8s service)
  DB: MySQL (mysql.dbaas.svc.cluster.local)
```

### Paperless ingest mailbox (docs@)

`docs@viktorbarzin.me` is a dedicated real mailbox (explicit self-alias in
`extra/aliases.txt` so the `@domain → spam@` catch-all doesn't shadow it) that
paperless-ngx polls over IMAP; family members forward document emails to it
and the sender maps 1:1 to a paperless account. A per-user Dovecot sieve
(`docs-at-viktorbarzin.me.dovecot.sieve` in the `mailserver.config` ConfigMap,
mounted as `/tmp/docker-mailserver/docs@viktorbarzin.me.dovecot.sieve`)
discards mail from non-allowlisted senders at delivery. Full flow, sender map,
and add-a-sender procedure: [`runbooks/paperless-mail-ingest.md`](../runbooks/paperless-mail-ingest.md).

Since 2026-10-09 paperless-ngx also reads the `INBOX` of `me@viktorbarzin.me`
directly (mail account 1, rule 20). It imports PDF and Office attachments and
marks each processed message with the IMAP keyword `paperless`. Viktor's and
Emo's Gmail are polled the same way. See
[ADR-0029](../adr/0029-paperless-polls-mailboxes-directly.md).

### Proxmox host mail

The Proxmox host (192.168.1.127) sends notifications (the default matcher's `mail-to-root` sendmail target: vzdump reports, alerts) and cron mail through its local Postfix. Since 2026-12-07 that Postfix relays to `[mail.viktorbarzin.me]:587` with TLS (`smtp_tls_security_level = secure`) and the `info@viktorbarzin.me` login, so the mail arrives authenticated and rspamd does not score it. `sender_canonical_maps` rewrites every envelope sender to `info@`, because `SPOOF_PROTECTION` lets `info@` send only as itself. Before this, the host delivered straight to the MX as `pve.local`, failed SPF and DMARC for `info@viktorbarzin.me`, scored 12-13 and was filed in Junk. Managed by `playbooks/pve-host.yml` (tag `mail-relay`), which reads the password from Vault `secret/platform` → `mailserver_accounts` at run time. Rotating the `info@` password needs a re-run of that tag. Check: `pvesh create /cluster/notifications/targets/mail-to-root/test` on the host; the mail log shows `client=proxmox.viktorbarzin.lan[192.168.1.127], sasl_method=LOGIN, sasl_username=info@viktorbarzin.me` and the mail lands in me@'s INBOX.

### Mail filters (me@)

Since 2026-11-10 `me@viktorbarzin.me` has its own per-user sieve
(`extra/me-at-viktorbarzin.me.dovecot.sieve`, same ConfigMap-plus-`sub_path`
mount as docs@). It files the Synology NAS_Barzini's "The UPS device connected
to NAS_Barzini ..." emails straight into `Archive`, marked read, so a UPS
transfer of a few seconds does not notify. Since 2026-12-10 it also files
Renovate's Forgejo mail into `Archive` as read: anything sent by
`renovate-bot` (PRs, comments, dashboard issues on every repo) and the
"Renovate rails reverted" issue threads, about 9 a day. A mail whose body
@-mentions `viktor` still reaches the INBOX. Real outages arrive from
Alertmanager's `UPSOnBatteryEmail` through the notify pipe, at the email
address its subscriber set on notify.viktorbarzin.me, after 1 minute on
battery, then every 10 minutes. Emil's copy of the NAS mail goes to his Gmail
and is not filtered. docker-mailserver copies the file to `~/.dovecot.sieve`
at pod start, so a change needs the pod restart that Reloader does on a
ConfigMap change. How this file interacts with filters made in Roundcube's
filter editor for me@ has not been tested; keep me@'s rules in this file.

## DNS Records

All managed in Terraform at `stacks/cloudflared/modules/cloudflared/cloudflare.tf`.

| Type | Name | Value | Purpose |
|------|------|-------|---------|
| MX | `viktorbarzin.me` | `mail.viktorbarzin.me` (pri 1) | Inbound mail routing |
| MX | `viktorbarzin.me` | `mx2.viktorbarzin.me` (pri 20) | Backup MX (ADR-0019, since 2026-07-08) — senders fall to it when the primary is unreachable |
| A | `mx2.viktorbarzin.me` | `92.5.132.215` (non-proxied) | Backup MX — OCI reserved public IP (stable across VM stop/start) |
| A | `mail.viktorbarzin.me` | `176.12.22.76` (non-proxied) | Mail server IP |
| AAAA | `mail.viktorbarzin.me` | `2001:470:5a7f:20::203` | IPv6: Traefik's VIP (webmail); OPNsense forwards the mail ports on it to `mailserver-v6` `::204` (cluster dual-stack, 2026-11-03) |
| TXT (SPF) | `viktorbarzin.me` | `v=spf1 include:spf.brevo.com ~all` | Authorize Brevo for outbound (soft-fail during cutover; was `include:mailgun.org -all` until 2026-04-18 Brevo migration) |
| TXT (DKIM) | `mail2026b._domainkey` | RSA 3072-bit key, three 255-character strings | Rspamd self-hosted DKIM signing since 2026-12-06 |
| TXT (DKIM) | `mail2026._domainkey` | RSA 3072-bit key | Retired rspamd selector. It signed for a few hours on 2026-12-06. Its private key reached the public repo history under the old classical age keys, so `mail2026b` replaced it the same day. It stays published until 2026-12-13; then delete `cloudflare_dns_record.mail2026_domainkey_rspamd`, its `add_txt` line in the Technitium sync CronJob, the record in the Technitium zone, and the Vault field `secret/platform#mailserver_dkim_key_2026` |
| TXT (DKIM) | `mail._domainkey` | RSA 2048-bit key | Retired rspamd selector. It stays published until 2026-12-13 so mail signed before the switch still verifies; then delete `cloudflare_dns_record.mail_domainkey_rspamd`, its `add_txt` line in the Technitium sync CronJob, the record in the Technitium zone, and the `viktorbarzin.me-mail.key` Secret entry |
| TXT (DKIM) | `cf2024-1._domainkey` | RSA 2048-bit key | Cloudflare Email Routing key, managed and read-only in Cloudflare. Email Routing is enabled but reports `misconfigured`, because the MX records point at our own servers, so it receives and signs nothing |
| CNAME (DKIM) | `brevo1._domainkey` | b1.viktorbarzin-me.dkim.brevo.com | Brevo outbound DKIM (delegated) |
| CNAME (DKIM) | `brevo2._domainkey` | b2.viktorbarzin-me.dkim.brevo.com | Brevo outbound DKIM (delegated) |
| TXT | `viktorbarzin.me` | `brevo-code:a6ef1dd9...` | Brevo domain verification |
| TXT (DMARC) | `_dmarc` | `p=quarantine; pct=100; sp=quarantine; adkim=r; aspf=r` | DMARC enforcement. The record asks for no reports (no `rua`/`ruf`) since 2026-12-21: Google's daily aggregate reports were noise. Add `rua=mailto:dmarc@viktorbarzin.me` back to debug delivery |
| TXT (MTA-STS) | `_mta-sts` | `v=STSv1; id=20261031` | Points senders at the MTA-STS policy (served by the `mta-sts` Worker) |

### Known Limitation: PTR Mismatch

Reverse DNS for `176.12.22.76` returns `176-12-22-76.pon.spectrumnet.bg.` (ISP-assigned) instead of `mail.viktorbarzin.me`. This is ISP-controlled and cannot be changed on a residential connection. Most modern providers (Gmail, Outlook) rely on SPF/DKIM/DMARC rather than PTR, so impact is minimal.

## Security

### CrowdSec Integration
- **Collections**: `crowdsecurity/postfix` + `crowdsecurity/dovecot` (installed)
- **Log acquisition**: CrowdSec agents parse mailserver pod logs for brute-force patterns
- **Real client IPs**: OPNsense HAProxy injects PROXY v2 header on each backend connection; Postfix (`postscreen_upstream_proxy_protocol=haproxy` / `smtpd_upstream_proxy_protocol=haproxy` on alt ports) + Dovecot (`haproxy = yes` on alt IMAPS listener) parse it to recover the true source IP despite kube-proxy SNAT. Replaces the pre-2026-04-19 MetalLB `10.0.20.202` ETP:Local scheme (see code-yiu)
- **Decisions**: CrowdSec bans/challenges attackers via firewall bouncer rules

### Fail2ban Disabled (CrowdSec is the Policy)

docker-mailserver ships Fail2ban, but it is explicitly disabled here: `ENABLE_FAIL2BAN = "0"` at [`stacks/mailserver/modules/mailserver/main.tf:68`](../../stacks/mailserver/modules/mailserver/main.tf). CrowdSec is the cluster-wide bouncer for SSH, HTTP, and SMTP/IMAP brute-force defence — it already parses the `postfix` and `dovecot` log streams via the collections listed above and applies decisions at the LB/firewall layer. Enabling Fail2ban in-pod would create a duplicate response path (two systems racing to ban the same IP from different enforcement points), add iptables churn inside the container, and fragment the audit trail across two decision stores. Decision (2026-04-18): keep it disabled; CrowdSec owns this policy.

### Rspamd
- Spam filtering with phishing detection and Oletools
- DKIM signing (selector `mail2026b`, RSA-3072, since 2026-12-06; selector `mail`, RSA-2048, before that, and `mail2026` for a few hours on 2026-12-06). Brevo relays all outbound mail and, with its tracking on, rewrites every body to HTML, so Gmail reports this signature as `body hash did not verify`. DMARC passes on Brevo's own `brevo1`/`brevo2` signatures (RSA-2048, keys held by Brevo). Check the signature on a local copy instead: `rspamc symbols < <message file>` shows `R_DKIM_ALLOW (viktorbarzin.me:s=mail2026b)`. To test signing without sending mail, run in the `docker-mailserver` container: `rspamc --mime -u me@viktorbarzin.me < test.eml > signed.eml`, then `rspamc symbols < signed.eml`
- DMARC verification on inbound mail
- Auto-learns from Junk folder movements (`RSPAMD_LEARN=1`)
- DNS through an `unbound` sidecar (loopback `127.0.0.1:5335`, cluster DNS as fallback), set in `override.d/options.inc`. DNS blocklists (Spamhaus, URIBL, DNSWL, SURBL) refuse queries forwarded through public resolvers, and both CoreDNS and OPNsense forward to public resolvers (CoreDNS to 8.8.8.8/1.1.1.1, OPNsense's Unbound to Cloudflare over DNS-over-TLS). Before 2026-10-31 Spamhaus answered `127.255.255.254` and rspamd switched those lists off. Check: `rspamc stat` scans should show `RBL_*`/`URIBL_*` hits and no `*_BLOCKED*` symbols.
- State in the shared Redis, db 5, as the ACL user `mailserver` (`override.d/redis.conf`, mounted from the `mailserver-rspamd-redis` Secret that ESO renders from `secret/redis/users`; `mailserver` is on the redis stack's client allowlist): Bayes, scan history, replies. Bayes autolearns from clear verdicts (`override.d/classifier-bayes.conf`) and from Junk moves, and starts scoring after 200 spam and 200 ham learns.
- Greylisting, neural and reputation stay off (docker-mailserver defaults)
- Mail scoring 6 or more (`add_header`) is filed in the recipient's `Junk` folder; 11 or more is rejected at SMTP. The local rules below are in `modules/mailserver/main.tf` (ConfigMap `mailserver.config`) and `extra/rspamd/`.

#### Local rspamd rules

| Rule | What it does | Files |
|---|---|---|
| `BRAND_DISPLAY_SPOOF` (+10) | The From display name names a brand (`brand_names.map`, e.g. "Aws Web Service", "Meta for Business") and the From domain is not one the brands send from (`brand_domains.map`). These mails pass SPF, DKIM and DMARC for their own throwaway domain and scored about -3 before the rule. `force_actions` caps a hit at `add_header`, so it always lands in Junk and is never rejected. | `multimap.conf`, `composites.conf`, `force_actions.conf` (override.d), `extra/rspamd/brand_*.map` |
| Trusted senders (-7) | rspamd's stock `WHITELIST_DMARC` rule. A domain in `trusted_senders.map` earns -7 only when the mail passes DMARC for it, so a forged From earns nothing. It holds real senders that content heuristics pushed into Junk (`URL_OBFUSCATED_TEXT` and `URL_VERY_LONG` score 9 each). | `extra/rspamd/trusted_senders.map`, mounted at `/etc/rspamd/local.d/maps.d/dmarc_whitelist.inc.local` |
| `URIBL_LINKS` | Replaces the stock `URIBL_MULTI`, minus its HELO, rDNS and envelope-sender checks. multi.uribl.com lists Brevo's sending hostname `sender-sib.com`, so every Brevo-sent mail, the E2E probes included, got `URIBL_BLACK` +7.5. Links, emails, DKIM and Reply-To domains in the mail are still checked. | `rbl.conf`, mounted at `/etc/rspamd/local.d/rbl.conf` |
| `E2E_PROBE_NO_BAYES` | A settings rule that sets `no_stat` on mail to `smoke-test@`, so the E2E probe (72 a day) is never learned as ham. | `settings.conf` (override.d) |

No maintained open-source rule set covers brand impersonation by display name (checked 2026-12-07): KAM.cf's brand rules also need a freemail sender or a SpamAssassin-only plugin, rspamd's `SPOOF_DISPLAY_NAME` needs an address inside the display name, and rspamd's own brand check is a paid Console feature.

docker-mailserver copies only `/tmp/docker-mailserver/rspamd/override.d/*` into `/etc/rspamd/override.d`. A file in `override.d` replaces the whole section it names, and a file in `local.d` appends to lists, so a change to a stock rule is either a new rule plus `enabled = false` on the old one (as `URIBL_LINKS` does) or a file mounted straight into `/etc/rspamd/local.d`. Check a change with `rspamadm configtest` and `rspamadm configdump <module>` inside the container before applying.

Operating the lists (apply the mailserver stack after an edit; Reloader restarts the pod):
- Real brand mail in Junk with `BRAND_DISPLAY_SPOOF` in its `X-Spamd-Result`: add the sender's domain to `brand_domains.map`. Leave consumer mailbox domains such as gmail.com and outlook.com out: anyone can name a mailbox there "Microsoft Support".
- A phish naming a brand not on the list: add the brand to `brand_names.map`.
- A real sender that keeps landing in Junk and passes DMARC: add its registrable domain to `trusted_senders.map`.
- Spam in the inbox: move it to Junk. That trains Bayes (`RSPAMD_LEARN=1`); Bayes scores only after 200 spam learns, and had 12 on 2026-12-07.
- SRS **disabled** (2026-07-08, permanent): postsrsd 1.10 deterministically
  busy-loops on restart, 451-ing all mail; see Troubleshooting. Externally-
  forwarding aliases forward with the original envelope sender.

### Postfix Rate Limiting
```
smtpd_client_connection_rate_limit = 10  # per minute per client
smtpd_client_message_rate_limit = 30     # per minute per client
anvil_rate_time_unit = 60s
```

### TLS
- Wildcard Let's Encrypt cert (`*.viktorbarzin.me`, ECDSA P-384 key) for SMTP STARTTLS and IMAPS
- Renewed via Woodpecker CI cron pipeline (DNS-01 challenge via Cloudflare)
- The cert and key reach the pod as `subPath` mounts of `tls-secret`, which the kubelet does not refresh. The Deployment carries `secret.reloader.stakater.com/reload = tls-secret`, so Reloader restarts it when the weekly renewal updates the Secret. Before 2026-12-06 it kept the cert from its last restart
- MTA-STS policy at `https://mta-sts.viktorbarzin.me/.well-known/mta-sts.txt`, served by the `mta-sts` Cloudflare Worker (`stacks/cloudflared/modules/cloudflared/mta_sts.tf`). Mode `testing` since 2026-10-31, listing `mail` and `mx2`, `max_age` 1 day. In testing mode senders still deliver if TLS fails; `enforce` would make them refuse. Before switching to `enforce`, add an expiry alert for mx2's cert (the wildcard cert on `mail` already has `TLSCertExpiringSoon`). Any policy change needs a new `id` in the `_mta-sts` record.
- No TLS-RPT record: the `_smtp._tls` reporting record was removed on 2026-10-31 because the daily reports were all clean

## Monitoring

### E2E Roundtrip Probe
CronJob `email-roundtrip-monitor` (every 20 min, `*/20 * * * *`):
1. Sends test email via **Brevo HTTP API** to `smoke-test@viktorbarzin.me` (Brevo delivers it to our MX over the public internet, exercising the full external-ingress path).
2. Email hits WAN → OPNsense HAProxy → k8s-node:30125 → pod :2525 postscreen (PROXY v2) → Postfix → catch-all delivers to `spam@` mailbox.
3. Verifies delivery via IMAP — connects to `mailserver.mailserver.svc.cluster.local:993` (intra-cluster path, no PROXY), searches by UUID marker.
4. Deletes test email, pushes metrics to Pushgateway + Uptime Kuma.

Push secrets (`BREVO_API_KEY`, `EMAIL_MONITOR_IMAP_PASSWORD`) come from ExternalSecret `mailserver-probe-secrets` (synced from Vault `secret/viktor` + `secret/platform.mailserver_accounts`) — see code-39v.

### Prometheus Alerts
| Alert | Threshold | Severity |
|-------|-----------|----------|
| MailServerDown | No replicas for 5m | warning |
| EmailRoundtripFailing | Probe failing for 30m | warning |
| EmailRoundtripStale | No success in >80m (60m threshold + for:20m) | warning |
| EmailRoundtripNeverRun | Metric absent for 40m | warning |
| BackupMxDown | mx2:25 blackbox TCP probe down 15m | warning |
| BackupMxQueueStuck | mx2 deferred queue >0 for 2h WHILE primary up (drain broken; outage backlog deliberately doesn't fire) | warning |

Backup-MX scrape jobs (2026-07-08): `backup-mx-smtp` (blackbox `tcp_connect` →
`92.5.132.215:25`) and `backup-mx-node` (node_exporter + `postfix_queue_size`
textfile on `:9100`, reachable only from the homelab WAN /32 per the OCI
security list). Note: since mx2 exists, a *transient* primary blip can route
the roundtrip probe's mail via mx2 — it then arrives minutes late through the
drain, so `EmailRoundtripFailing` can mean "delayed via backup MX", not lost.

### Uptime Kuma Monitors
- TCP SMTP on `176.12.22.76:25` — full external path (DNS → WAN → OPNsense HAProxy → mailserver)
- TCP `mailserver.svc:{587,993}` — intra-cluster ClusterIP path
- TCP `10.0.20.1:{25,993}`: OPNsense HAProxy health (post code-yiu Phase 6)
- E2E Push monitor (receives push from `email-roundtrip-monitor` probe)

### Dovecot exporter — retired
`viktorbarzin/dovecot_exporter` was removed in code-1ik (2026-04-19). It spoke the pre-2.3 `old_stats` FIFO protocol; Dovecot 2.3.19 (docker-mailserver 15.0.0) no longer emits that, so the scrape only ever returned `dovecot_up{scope="user"} 0`. If Dovecot metrics become valuable, reach for a 2.3+ compatible exporter (e.g. `jtackaberry/dovecot_exporter`) and re-add the scrape + alerts. The previously-created `mailserver-metrics` ClusterIP Service was also removed.

## Terraform

| Stack | Path | Resources |
|-------|------|-----------|
| Mailserver | `stacks/mailserver/` | Namespace, deployment, service, CronJob, PVCs |
| DNS | `stacks/cloudflared/modules/cloudflared/cloudflare.tf` | MX, SPF, DKIM, DMARC, MTA-STS records |
| MTA-STS policy | `stacks/cloudflared/modules/cloudflared/mta_sts.tf` | `mta-sts` Worker + route serving the policy file |
| Monitoring | `stacks/monitoring/` | Prometheus alert rules |
| CrowdSec | `stacks/crowdsec/` | Collections, log acquisition (already configured) |

### Secrets (Vault)
| Path | Key | Purpose |
|------|-----|---------|
| `secret/platform` | `mailserver_accounts` | User credentials (JSON) |
| `secret/platform` | `mailserver_aliases` | Postfix virtual aliases |
| `secret/platform` | `mailserver_dkim_key_2026b` | DKIM private key for selector `mail2026b` (RSA-3072, plain PEM) |
| `secret/platform` | `mailserver_dkim_key_2026` | Private key of the retired selector `mail2026`. Nothing reads it; delete it on 2026-12-13 |
| `secret/platform` | `mailserver_opendkim_key` | DKIM private key for the retired selector `mail` (RSA-2048, JSON-encoded PEM) |
| `secret/platform` | `mailserver_sasl_passwd` | Brevo relay credentials (`[smtp-relay.brevo.com]:587 <login>:<key>`) |
| `secret/viktor` | `brevo_api_key` | Brevo API key — used by BOTH outbound SMTP SASL (postfix) AND the E2E roundtrip probe (sends external test mail via Brevo HTTP) |
| `secret/viktor` | `mailgun_api_key` | Historical; no longer used by the probe post code-n5l/Phase-5 work. Kept for reference. |
| `secret/platform` | `mailserver_roundcubemail_db_password` | Roundcube's MySQL password |
| `secret/generated/mailserver/roundcube-des-key` | `des_key` | Roundcube's session key, generated by the stack (`modules/vault/generated_secret`) |

The stack reads none of these into Terraform (ADR-0046). ExternalSecrets in the `mailserver` namespace copy them into Secrets: `mailserver-accounts` (`postfix-accounts.cf`, bcrypt hashes rendered by ESO), `mailserver-postfix` (`postfix-virtual.cf`, `sasl_passwd`), `mailserver.opendkim.key` (both DKIM keys), `roundcubemail-db` and `roundcube-des-key`. `mailserver-accounts` renders only when its ExternalSecret changes (`refreshPolicy: OnChange`), because bcrypt uses a new salt on every render. `mailserver-postfix` follows Vault within an hour. Both carry `reloader.stakater.com/match`, so a change restarts the mailserver.

### Changing a mailbox password
1. Write the new value into `secret/platform#mailserver_accounts` with `vault kv patch -cas=<version>`.
2. Update the copies. `secret/affine`, `secret/grampsweb` and `secret/resume` each hold their own older subset of the map in `mailserver_accounts` (13 of 18 accounts on 2026-12-06; the apps read only `info@`). Change only the keys a copy already has. `me@` is also in `secret/recruiter-responder` (`imap_me_pass`, `smtp_password`) and in paperless-ngx mail account 1, which keeps the password in its own database (update it with `manage.py shell`). `spam@` is also in `secret/tripit`. Find other copies by value: walk Vault KV and the cluster Secrets and compare in memory.
3. Raise `local.mailserver_accounts_version` in `stacks/mailserver/modules/mailserver/main.tf` by one and apply `stacks/mailserver`. ESO renders `postfix-accounts.cf` again into Secret `mailserver-accounts`, and Reloader restarts the mailserver.
4. Check: SMTP AUTH on `mail.viktorbarzin.me:587` with the new password succeeds and the old one gets `535`.

Device mailboxes: `alarm-valchedrym@` is for the Paradox IP150 module at Valchedrym (web UI `http://192.168.0.10`, page "Email Configuration", which has a Test button; login needs the panel user code and the module password). `r730-idrac@` is not stored in the iDRAC: iDRAC8 firmware 2.84 has only `SMTPServerIPAddress` and `SMTPPort` in `iDRAC.RemoteHosts`, no SMTP authentication.

## Storage

| PVC | Size | Storage Class | Purpose |
|-----|------|---------------|---------|
| `mailserver-data-encrypted` | 2Gi (auto-resize 5Gi) | `proxmox-lvm-encrypted` (LUKS2) | Maildir + Postfix queue + state + logs |
| `roundcubemail-html-encrypted` | 1Gi | `proxmox-lvm-encrypted` | Roundcube PHP code + user session data |
| `roundcubemail-enigma-encrypted` | 1Gi | `proxmox-lvm-encrypted` | Roundcube Enigma (PGP) user keys |
| `mailserver-backup-host` (RWX) | 10Gi | `nfs-truenas` (historical SC name, Proxmox host NFS) — still to move to `nfs-pve`; held back because the share is ~51G | `mailserver-backup` CronJob destination (`/srv/nfs/mailserver-backup/<YYYY-WW>/`) |
| `roundcube-backup-host` (RWX) | 10Gi | `nfs-pve` (Proxmox host NFS; moved from `nfs-truenas` on 2026-09-01) | `roundcube-backup` CronJob destination |

**Backup**: daily `mailserver-backup` + `roundcube-backup` CronJobs rsync data PVCs to NFS. NFS directory is picked up by the PVE host's inotify-driven `/usr/local/bin/offsite-sync-backup` which pushes to Synology (weekly). See [Storage & Backup Architecture](storage.md) for the 3-2-1 flow.

## Decisions & Rationale

### Backup MX (SUPERSEDED "No Backup MX" 2026-07-08 — ADR-0019)
- **Now HAS a backup MX**: `mx2.viktorbarzin.me` (MX pri 20), a Postfix
  store-and-forward relay on an Oracle Always-Free VM, queuing ≤30 days and
  draining to the primary over a WireGuard tunnel (`10.3.2.10 → 10.0.20.1:25`).
  As-built + recreate procedure: [`runbooks/backup-mx.md`](../runbooks/backup-mx.md);
  decision + alternatives (ForwardEmail/CF Email Routing/Dynu/Rollernet all
  rejected): [ADR-0019](../adr/0019-backup-mx-self-hosted-oracle-relay.md).
- **Historical (pre-2026-07-08)**: direct MX only; outages relied on sender-MTA
  retry (1–5 days). ForwardEmail (2026-04-12) abandoned (anti-spoofing rejected
  forwarded mail); CF Email Routing can't store-and-forward.

### Brevo for Outbound (migrated from Mailgun 2026-04-12)
- **Decision**: All outbound relays through Brevo EU (ex-Sendinblue). 300 emails/day free tier (3x Mailgun's 100/day).
- **Why migrated**: Mailgun's 100/day limit was too tight — the E2E probe uses ~72/day, leaving only 28 for real mail.
- **DKIM**: Brevo uses delegated DKIM via CNAME (`brevo1._domainkey`, `brevo2._domainkey`). Mailgun's `s1._domainkey` record is gone from DNS.
- **Tradeoff**: Dependency on Brevo SaaS for outbound.

### Rspamd over SpamAssassin/OpenDKIM
- **Decision**: Rspamd replaces both SpamAssassin and OpenDKIM in a single component
- **Tradeoff**: Higher memory usage (~150-200MB) but simpler stack

### Client-IP Preservation (OPNsense HAProxy + PROXY v2)
- **Current (2026-04-19, bd code-yiu; on OPNsense since 2026-11-10)**: OPNsense HAProxy listens on `10.0.20.1:{25,465,587,993}`, forwards to k8s NodePort 30125-30128 with `send-proxy-v2` on each backend connection. The mailserver pod exposes parallel listeners (2525/4465/5587/10993) that REQUIRE the PROXY v2 header, while the stock ports 25/465/587/993 stay PROXY-free for intra-cluster traffic (Roundcube, probe). The mailserver Service is ClusterIP-only; ETP is no longer a concern for external traffic.
- **Historical (2026-04-12 → 2026-04-19)**: Dedicated MetalLB IP `10.0.20.202` with `externalTrafficPolicy: Local` — required pod/speaker colocation; kube-proxy preserved client IP only when pod was on the same node as the advertising speaker.
- **Why switched**: ETP:Local made the mailserver's single replica drop inbound mail silently during pod reschedule (30-60s GARP flip). HAProxy with `send-proxy-v2` lets the pod reschedule to any node and recover IP-preservation through the header.
- **Tradeoff**: the firewall runs HAProxy, set up on pfSense and carried over to OPNsense (one more service in the firewall's responsibility); alt container ports + extra Service are ~80 lines of Terraform. The win is HA without IP-preservation compromise.
- **Runbook**: [`runbooks/mailserver-opnsense-haproxy.md`](../runbooks/mailserver-opnsense-haproxy.md); OPNsense operations, including a HAProxy start gotcha after the cutover, in [`runbooks/opnsense.md`](../runbooks/opnsense.md).

## Troubleshooting

### All mail tempfailing with `451 4.3.0 queue file write error` (postsrsd spin)

Seen 2026-07-03 right after a pod restart. Signature in `/var/log/mail/mail.log`:
`postfix/cleanup: warning: tcp:localhost:10001 lookup error` +
`sender_canonical_maps map lookup problem ... message not accepted, try again later`.
Cause: **postsrsd** (SRS daemon, `sender_canonical_maps = tcp:localhost:10001`)
came up spinning at 100% CPU without binding 10001/10002 — supervisor shows it
`RUNNING` but `ss -ltn | grep 1000` is empty and its log is empty. Postfix then
tempfails every message (inbound AND submission); senders retry so nothing is
lost, and the roundtrip probe alerts within the hour.
Fix (2026-07-03): `supervisorctl restart postsrsd`; if it spun again,
`kubectl -n mailserver delete pod` for a full re-init healed it.
**UPDATE 2026-07-08 — that remedy NO LONGER heals it, and SRS is now DISABLED.**
An ADR-0019 backup-mx O5 pod restart re-triggered the spin, but this time
postsrsd busy-loops at ~100% CPU without binding on EVERY fresh start —
verified independent of invocation, explicit args, secret regeneration, and
pod re-create (it spins as root before dropping privs, i.e. stuck in early
init). With `sender_canonical_maps = tcp:localhost:10001` that 451-defers ALL
mail on any restart — a latent SEV. Resolved by setting **`ENABLE_SRS = "0"`**
(`stacks/mailserver/modules/mailserver/main.tf`), which stops postsrsd and
unsets the canonical maps, so mail is durable across restarts. Cost: SPF-safe
envelope rewriting for the ~3 externally-forwarding aliases (they now forward
with the original envelope sender, which may fail SPF at the destination).
**DECISION 2026-07-08 (Viktor): SRS stays OFF permanently** — the only real
fix is postsrsd 2.x, which is socketmap-only and has no official container
image, so it would mean building `ghcr.io/viktorbarzin/postsrsd` + running it
as a sidecar; not worth that for ~3 aliases. postsrsd 1.10 is left unused; do
NOT flip `ENABLE_SRS` back to 1 (it re-arms the 451-all-mail spin). Root cause
of the 1.10 spin still unpinned.

### Inbound mail not arriving
1. **DNS/MX**: `dig MX viktorbarzin.me +short` → should show `mail.viktorbarzin.me`
2. **WAN reachability**: `nc -zw5 mail.viktorbarzin.me 25` from outside
3. **OPNsense NAT**: verify WAN:{25,465,587,993} rdr to `10.0.20.1` (HAProxy VIP). `ssh root@10.0.10.1 'pfctl -sn' | grep '10.0.20.1'`
4. **HAProxy health**: `ssh root@10.0.10.1 "echo 'show servers state' | nc -U /var/run/haproxy.socket"`: at least one backend in `srv_op_state=2` (UP) per pool. OPNsense has no `socat`.
5. **Container listener**: `kubectl exec -n mailserver -c docker-mailserver deployment/mailserver -- ss -ltn | grep -E ':(25|2525|465|4465|587|5587|993|10993)\b'` — 8 lines expected
6. **Postfix queue + delivery**: `kubectl logs -n mailserver deploy/mailserver -c docker-mailserver | grep -E 'from=|reject|smtpd-proxy'`
7. **CrowdSec decisions**: `kubectl exec -n crowdsec deploy/crowdsec-lapi -- cscli decisions list`

### Outbound mail failing
1. Check Brevo relay: `kubectl logs -n mailserver deploy/mailserver -c docker-mailserver | grep relay` — should show `relay=smtp-relay.brevo.com`
2. Check SASL credentials: `vault kv get -field=mailserver_sasl_passwd secret/platform` — should show `[smtp-relay.brevo.com]:587`
3. Check Brevo dashboard for delivery status
4. SASL auth failure → verify SMTP key (xsmtpsib-...) and login (a7e778001@smtp-brevo.com)

### E2E roundtrip probe failing
1. Check CronJob: `kubectl get cronjob -n mailserver email-roundtrip-monitor`
2. Check job logs: `kubectl logs -n mailserver -l job-name --tail=20`
3. Check Mailgun rate limit (HTTP 429 errors mean too many API calls)
4. Check IMAP login: verify `spam@viktorbarzin.me` password in Vault (`secret/platform` → `mailserver_accounts`)

### Spam in the inbox, or real mail in Junk
1. Read the message's `X-Spamd-Result` header: the score and the symbols behind it.
2. Real mail in Junk with `BRAND_DISPLAY_SPOOF`: add the domain to `extra/rspamd/brand_domains.map`. Real mail in Junk for other reasons, passing DMARC: add it to `extra/rspamd/trusted_senders.map`. See "Local rspamd rules" above.
3. Rescan a stored copy with the live rules: `rspamc -i <client IP from the Received header> -r <recipient> <message file>`. Old mail rescans higher than it was delivered (`DATE_IN_PAST`, senders' rotated DKIM keys), so compare symbols, not totals.

### Spam/brute-force attacks
1. Check CrowdSec decisions: `kubectl exec -n crowdsec deploy/crowdsec-lapi -- cscli decisions list`
2. Check Postfix logs for auth failures: `kubectl logs -n mailserver deploy/mailserver -c docker-mailserver | grep 'authentication failed'`
3. Verify real client IPs in logs (not 10.0.20.x node IPs)

## Related

- [Backup MX runbook](../runbooks/backup-mx.md) — mx2 as-built, one-command recreate, drain ops (ADR-0019)
- [Monitoring Architecture](monitoring.md) — alert definitions, Uptime Kuma
- [Networking Architecture](networking.md) — MetalLB, OPNsense NAT, Cloudflare DNS
- [VPN Architecture](vpn.md) — the WireGuard fabric the backup-MX drain rides
- [Security Architecture](security.md) — CrowdSec deployment
- [Secrets Management](secrets.md) — Vault paths for mail credentials
- [Mailserver Hardening Plan](../plans/2026-02-23-mailserver-hardening-plan.md) — historical
