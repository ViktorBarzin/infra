# Research: Send later on the server

Background research with sources: `~/code/dot_files/thunderbird/send-later-research.md` (2026-12-28).

## No client can hand a send time to the server
- **Decision**: the send time travels in the subject, and the queue is an IMAP folder.
- **Rationale**: Thunderbird 162, Apple Mail and Roundcube 1.7.7 support neither SMTP FUTURERELEASE (RFC 4865) nor JMAP `sendAt` (RFC 8621), and Postfix does not offer FUTURERELEASE. A subject and a folder move work in all three apps.
- **Alternatives**: Stalwart (JMAP), Roundcube plugins (archived, MySQL only), neomd and spaeter (header-only input, or drop Cc and attachments). All rejected in the background research.

## Event-driven, not polling
- **Decision**: IMAP IDLE (RFC 2177) on `Send Later`, re-issued every 25 minutes, plus a timer for the next due message.
- **Rationale**: Viktor rejected a per-minute job (1,440 runs a day). The live Dovecot advertises `IDLE` (CAPABILITY checked 2026-12-28). RFC 2177 says servers may drop a client idle for 30 minutes, so the client re-issues IDLE before that; this is a keepalive, not a check of the mailbox.
- **Alternatives**: Dovecot push-notification plugin with a Lua driver: same notice, but a docker-mailserver config change and the service still needs a timer. Rejected by Viktor.

## Time zones
- **Decision**: `zoneinfo` with the image's system tzdata; city names map to the last part of an IANA name; offsets `+HH:MM`.
- **Rationale**: `ghcr.io/viktorbarzin/job-runtime:latest` runs Python 3.15.3 and loads 598 zones (checked 2026-12-28). A city that matches more than one IANA name (none among the ones Viktor uses) is a failure, "ambiguous zone".

## Code delivery
- **Decision**: one Python file mounted from a ConfigMap into the job-runtime image; tests in GitHub Actions.
- **Rationale**: the repo already runs scripts this way (the E2E mail probe uses job-runtime), and it avoids a new image and registry pipeline for about 400 lines. ADR-0002 puts the tests on GitHub Actions.

## TLS name
- **Decision**: connect to `mail.viktorbarzin.me`, mapped by `hostAliases` to the in-cluster `mailserver` Service.
- **Rationale**: the mail server serves the `*.viktorbarzin.me` certificate, which does not cover `mailserver.mailserver.svc`; Forgejo's mailer uses the same host for the same reason (`docs/runbooks/forgejo-open-signups.md`). Without the alias the name resolves to `10.0.20.1`, OPNsense HAProxy, whose frontends have no client timeout set and so cut an IDLE session after 30 seconds (seen live 2026-12-28: Dovecot logged "IDLE running ... waiting input for 30.006 secs").

## Alerting path
- **Decision**: Prometheus metrics scraped from the pod; one rules file; the group switched on for Viktor's Slack on the notify app.
- **Rationale**: `docs/agents/monitoring.md`: every Prometheus rule group is one file in `alert_rules/`; Alertmanager sends everything to the notify pipe, and a new rule reaches nobody until someone switches it on. Scraped series must be on the `kubernetes-service-endpoints` keep allowlist.

## At most once
- **Decision**: a `$SendLaterSending` keyword set before SMTP; a message found with it after a restart goes to Failed, never resent.
- **Rationale**: the only window for a double send is a crash between SMTP acceptance and deleting the original. Choosing "fail loudly" over "maybe resend" meets `send.at-most-once` and `outcome.no-double-sends`.
