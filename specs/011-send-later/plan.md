# Implementation Plan: Send later on the server

**Branch**: `wizard/send-later` | **Date**: 2026-12-28 | **Spec**: [spec.md](spec.md)

**Input**: Feature specification from `specs/011-send-later/spec.md`

## Summary

One small always-on Python service in the `mailserver` namespace watches me@'s
`Send Later` IMAP folder with IDLE, rewrites each subject to its exact send
time, sleeps until the next due message, sends it through the mail server's
submission port as me@, files a copy in Sent, and moves failures to
`Send Later/Failed`. It exposes Prometheus metrics; two alert rules cover
failures and the service being down. Everything is declared in
`stacks/mailserver` and `stacks/monitoring`.

## Technical Context

**Language/Version**: Python 3.15 (the `ghcr.io/viktorbarzin/job-runtime` image; checked 2026-12-28: `zoneinfo` loads with 598 zones, so tzdata is present)

**Primary Dependencies**: standard library only: `imaplib`, `smtplib`, `email`, `zoneinfo`, `ssl`, `http.server`, `threading`

**Storage**: none of its own. All state lives in IMAP: the folder a message is in, its subject, and two IMAP keywords (`$SendLaterSending`, `$SendLaterFailed` reason in a header on the Failed copy)

**Testing**: `unittest` for the subject parser and the scheduling decisions (pure functions, frozen clock); an IMAP/SMTP fake for the send flow; GitHub Actions workflow `send-later.yml`, path-filtered on `stacks/mailserver/modules/mailserver/send-later/**` (ADR-0002). End to end: quickstart.md against the live server

**Target Platform**: Kubernetes 1.35, namespace `mailserver`, one Deployment

**Project Type**: single long-running service plus its Terraform

**Performance Goals**: subject rewrite within 30 s of a move (`outcome.rewrite-under-30s`); send within 1 min of the due time (`outcome.on-time-devices-off`)

**Constraints**: no fixed-interval mailbox polling (`watch.event-driven`); IDLE is re-issued every 25 minutes because servers drop idle sessions after 30 (RFC 2177), which is a keepalive, not a mailbox check; at most once per message (`send.at-most-once`); 256 MiB memory limit, which caps a message at 25 MiB (sending peaks at about 7 times the message size, near 195 MiB, once the Sent copy is appended)

**Scale/Scope**: one mailbox, a handful of messages a week

## Constitution Check

| Principle | How the plan meets it |
|---|---|
| I. Declared state only | Deployment, ConfigMap, ExternalSecret and alert rules are HCL/YAML in `stacks/mailserver` and `stacks/monitoring`, applied with `scripts/tg`. The script ships as a ConfigMap from the repo, not a hand-built image |
| II. Public repo | The me@ password comes from Vault `secret/platform` `mailserver_accounts` through an ExternalSecret; the commit names only the path |
| III. Docs move with the system | `docs/architecture/mailserver.md` gets a "Send later" section, `docs/agents/monitoring.md` the new alerts, `.claude/reference/service-catalog.md` the new workload, in the same commits |
| IV. Test first | Parser and scheduler tests are written and seen failing before the code; the send flow gets a fake-server test |
| V. Budget outside calls | No outside API. Mail leaves through our own server and Brevo as any mail does |

Gate: passes. Re-checked after Phase 1: still passes.

## Design

```text
 Viktor's app ──move draft──▶ IMAP "Send Later" (me@)
                                   │ IDLE: EXISTS / EXPUNGE / FETCH
                                   ▼
                          send-later service
                 ┌─────────── on each event or wake-up ───────────┐
                 │ 1. SEARCH ALL in Send Later, FETCH subjects     │
                 │ 2. parse subject (contracts/subject-grammar.md) │
                 │ 3. new form? rewrite subject (APPEND + delete)  │
                 │ 4. unreadable / no zone / >60 min late ─▶ Failed│
                 │ 5. due? send ─▶ Sent copy ─▶ delete original    │
                 │ 6. sleep until min(next due, IDLE refresh)      │
                 └─────────────────────────────────────────────────┘
            submission :587 as me@ (STARTTLS)      metrics :9100
```

- **Connection**: IMAPS and submission go to `mail.viktorbarzin.me`, mapped by the pod's `hostAliases` to the in-cluster `mailserver` Service (stock ports 993 and 587, no PROXY). The name matches the `*.viktorbarzin.me` certificate; the Service name would not. The first build used the default in-cluster answer, `10.0.20.1` (OPNsense HAProxy), and its frontend cut every IDLE connection after 30 seconds (default client timeout), found live on 2026-12-28.
- **Rewrite**: IMAP cannot change a header in place. The service APPENDs the message with the new subject (same flags, `$SendLaterSeen` keyword) and deletes the old one. A message carrying `$SendLaterSeen` is never rewritten again, so `in 2h` keeps its first resolution.
- **At most once**: before sending, the service sets `$SendLaterSending` on the message. On start, any message already carrying that keyword is moved to Failed with "may have been sent before a restart; check Sent" instead of being sent again (`send.at-most-once`).
- **Failed**: the message is APPENDed to `Send Later/Failed` with an added `X-Send-Later-Error: <reason>` header and its original subject, then deleted from `Send Later`. Moving it back without that keyword re-arms it (`fail.rearm`); the service strips `X-Send-Later-Error` when it rewrites.
- **Sending**: parse the stored message, take envelope recipients from To, Cc and Bcc, delete the Bcc header from what goes over SMTP, strip the time prefix from Subject, add a fresh `Date` and keep `Message-ID`, then `sendmail` as me@. Headers a client writes on a draft for itself (`DRAFT_HEADERS`) are removed. The Sent copy is the message as sent plus its Bcc header, as mail clients file it, APPENDed with `\Seen`.
- **Metrics** (port 9100, `prometheus.io/scrape` annotation): `send_later_heartbeat_timestamp_seconds` (updated on every pass and on every server response during IDLE, which Dovecot sends every 2 minutes), `send_later_sent_total`, `send_later_queue_messages`, and `send_later_failed_message{subject,reason}` = 1 for each message now in `Send Later/Failed` (bounded by that folder's size, so the labels stay few). The names go on the `kubernetes-service-endpoints` keep allowlist.
- **Alerts** (new file `alert_rules/send-later.yaml`, group `Send Later`): `SendLaterFailed` fires per failed message while it sits in Failed and names its subject and reason (`fail.alerts`); it is `severity: info` because Viktor acts on it, not the alert fixer agent. `SendLaterDown` fires when the heartbeat has been absent, or older than 5 minutes, for 10 minutes (`health.alerts-when-down`); it is `warning`, so the alert fixer may repair the service. The group is switched on for Viktor's Slack #alerts on notify.viktorbarzin.me: a new rule reaches nobody until someone switches it on.

## Project Structure

### Documentation (this feature)

```text
specs/011-send-later/
├── spec.md
├── plan.md               # this file
├── research.md
├── data-model.md
├── quickstart.md
└── contracts/
    └── subject-grammar.md
```

### Source Code (repository root)

```text
stacks/mailserver/modules/mailserver/send-later/
├── send_later.py          # parser, scheduler, IMAP/SMTP loop, metrics
└── test_send_later.py     # unittest: parser, scheduler, fake-server flow
stacks/mailserver/modules/mailserver/send_later.tf   # ConfigMap, ExternalSecret, Deployment, Service-less scrape annotations
stacks/monitoring/modules/monitoring/alert_rules/send-later.yaml
stacks/monitoring/modules/monitoring/prometheus_chart_values.tpl  # keep allowlist += send_later_.+
.github/workflows/send-later.yml
docs/architecture/mailserver.md, docs/agents/monitoring.md, .claude/reference/service-catalog.md
```

**Structure Decision**: the code lives beside the stack that runs it, like `stacks/forgejo/files/cleanup.sh`, and reaches the pod as a ConfigMap, so a code change is one Terraform apply and needs no image build.

## Complexity Tracking

None. The one custom-code choice was approved by Viktor on 2026-12-28 after the research in `dot_files/thunderbird/send-later-research.md` found no maintained tool that reads a subject time.
