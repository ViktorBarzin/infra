# Paperless-ngx Mail Ingest (docs@viktorbarzin.me)

Last updated: 2026-10-09

Two paths feed Paperless from email:

- **Mailbox poll** (since 2026-10-09, ADR-0029): Paperless reads each person's
  own mailbox and takes PDF and Office attachments without anyone forwarding.
  See [Mailbox poll](#mailbox-poll) below.
- **Manual forward** to `docs@`: the rest of this page.

## Mailbox poll

| Rule | Mail account | Folder | Owner |
|---|---|---|---|
| 18 `auto: Emo (Gmail All Mail)` | 4, `emil.barzin@gmail.com` (imap.gmail.com) | `[Gmail]/All Mail` | emo (id 7) |
| 19 `auto: Viktor (Gmail All Mail)` | 5, `vbarzin@gmail.com` (imap.gmail.com) | `[Gmail]/All Mail` | root (id 3) |
| 20 `auto: Viktor (me@ INBOX)` | 1, `me@viktorbarzin.me` | `INBOX` | root (id 3) |
| 51 `auto: Anca (Gmail All Mail)` | 37, `ancaelena98@gmail.com` (imap.gmail.com) | `[Gmail]/Toate mesajele` | anca (id 4) |

Anca's Gmail is set to Romanian, so its All Mail folder has a localized name.
For any new Gmail account, find the folder carrying the `\All` flag in the IMAP
`LIST` output rather than assuming `[Gmail]/All Mail`.

Rule 51's first pass finished on 2026-10-13; its 439 historical documents carry
`email-backfill` (5260), and the tag is no longer on the rule.

Shared settings: `attachment_type=2` (inline parts included),
`filter_attachment_filename_include=*.pdf,*.doc,*.docx,*.xls,*.xlsx,*.odt,*.ods`,
`maximum_age=0`, consumption scope attachments only, action TAG with parameter
`paperless` (a Gmail label on Gmail, an IMAP keyword on `me@`), title from
subject, tags `email-ingest` (4689) plus `email-backfill` (5227) until the
first pass drains. Like the forward rules, this is DB state, not Terraform.

- **Credentials:** the Gmail app passwords live in the Paperless DB. Their
  sources are Vault `secret/recruiter-responder` `gmail_imap_pass` (Viktor's,
  shared with recruiter-responder), Vault `secret/paperless-ngx`
  `anca_gmail_app_password` (Anca's), and Emo's Vaultwarden item
  `accounts.google.com (emil.barzin@gmail.com)`, custom field
  `claude app password` (read as emo: `sudo -u emo -i homelab vault get
  59a3cb8b-0667-4e47-847e-f29a5e323813 --all`). If an app password is revoked,
  update the mail account's password in Paperless (Mail → Accounts).
- **First pass:** every message in the folder is downloaded once (about 4.7 GB
  for Viktor's All Mail, 4.3 GB for Emo's, measured 2026-10-09). Every message
  gets a `ProcessedMail` row, consumed or not, so later polls only look at new
  UIDs. Google documents a 2,500 MB/day IMAP download limit for Workspace; if
  Gmail suspends IMAP, the poll errors and retries every 10 minutes.
- **Backfill (done 2026-10-10 03:45 UTC):** tag 5227 has been removed from
  rules 18-20, so new mail gets only `email-ingest`. As of 2026-10-12 tag 5227
  no longer exists in Paperless, so the 2026-10-09/10 batch can only be
  selected as `email-ingest` documents added on those two days. For a new
  mailbox, create an `email-backfill` tag, put it on that rule for the first
  pass, and take it off once the pass drains.
- **Task workers for a big first pass:** Paperless runs one celery worker by
  default (`PAPERLESS_TASK_WORKERS` unset), and a long mail run holds it, so
  queued consume tasks wait until the crawl ends. For a large new mailbox, set
  `PAPERLESS_TASK_WORKERS=2` in `stacks/paperless-ngx/main.tf` for the
  duration and remove it after. 3 workers were OOMKilled twice at the 8Gi limit
  on 2026-10-10 (peak 7.4 GB). With more than one worker, two identical
  attachments consumed seconds apart can both pass duplicate rejection; after
  the pass, look for same-owner pairs (`duplicate_documents` on
  `/api/documents/<id>/`) and trash the newer copy.
- **30-minute limit:** `process_mail_accounts` has a Celery hard time limit of
  1800 s, so a first pass over a large mailbox is stopped part way and resumed
  by the next scheduled run. That is expected.
- **Restarts during a crawl:** a pod or container restart wipes
  `/tmp/paperless/paperless-mail-*`. Queued consume tasks then fail with
  `File not found` and record FAILED `ProcessedMail` rows that are never
  retried. Delete those rows (`POST /api/processed_mail/bulk_delete/` with
  `{"mail_ids": [...]}`) so the next poll re-reads the messages. The old pod's
  mail lock also stays in Redis for up to 30 minutes, and runs log
  `already running; skipping` until it expires.
- **Duplicates:** `PAPERLESS_CONSUMER_DELETE_DUPLICATES=true`
  (stacks/paperless-ngx) rejects any file whose checksum matches an existing
  document, any owner, including documents in the trash. The same file in both
  mailboxes lands with whichever is read first. A rejected attachment records a
  FAILED `ProcessedMail` row and is not retried.
- **Noise:** if marketing or T&C PDFs pile up, add
  `filter_attachment_filename_exclude` patterns using the filenames actually
  seen.
- **Pause one person:** disable that person's rule. Deleting the mail account
  also drops its stored password.

## Manual forward to docs@

Forward any email with document attachments to **`docs@viktorbarzin.me`** and
paperless-ngx ingests the attachments, owned by the paperless account mapped
from the **sender** (From) address. Built entirely from existing parts: a
docker-mailserver mailbox + Dovecot sieve, and paperless-ngx's native mail
consumer (the same machinery as the `utility:` rules).

## Flow

```
family member forwards email ──> MX ──> docker-mailserver
    │  postfix virtual: docs@ has an explicit self-alias (extra/aliases.txt),
    │  so the @domain catch-all (→ spam@, swept by TripIt) does NOT apply
    ▼
Dovecot LMTP delivery to docs@
    │  per-user sieve (docs@viktorbarzin.me.dovecot.sieve): sender NOT in
    │  allowlist → discard (decision 2026-07-03: unmatched = ignore & delete)
    ▼
docs@ INBOX ── paperless-ngx mail task (every 10 min, PAPERLESS_EMAIL_TASK_CRON
    │          default) applies mail rules in order: filter_from = <sender>
    │          → consume attachments (ALL parts incl. inline — see design
    │          notes: Apple Mail marks real PDFs inline), owner = mapped user,
    │          tag = email-ingest, title = mail subject
    ▼
consumed mail is MOVED to the "Processed" IMAP folder (audit trail);
INBOX stays empty in steady state
```

## Sender → paperless account map (as built)

| Sender (From)            | Paperless user | Rule            |
|--------------------------|----------------|-----------------|
| me@viktorbarzin.me       | root (id 3)    | forward: Viktor (me@) |
| vbarzin@gmail.com        | root (id 3)    | forward: Viktor (gmail) |
| viktorbarzin@meta.com    | root (id 3)    | forward: Viktor (meta) |
| ancaelena98@gmail.com    | anca (id 4)    | forward: Anca   |
| emil.barzin@gmail.com    | emo (id 7)     | forward: Emo    |

The map lives in **two places by design** — keep them in sync:

1. **Delivery gate (infra, Terraform):**
   `stacks/mailserver/modules/mailserver/extra/docs-at-viktorbarzin.me.dovecot.sieve`
   — senders not listed here are discarded at delivery (spam control + the
   "ignore and delete unmatched" behaviour; paperless cannot express
   "delete without ingesting", so this must happen before the mailbox).
2. **Owner map (paperless DB, via API/UI):** one mail rule per sender on the
   `docs@viktorbarzin.me` mail account. DB-state like workflows — NOT
   Terraform.

## Add a family member / sender

1. Add the address to the sieve allowlist file above; commit; apply the
   `mailserver` stack (normal apply is enough — the sieve CM key is not under
   `ignore_changes`; Reloader restarts the pod).
2. Clone an existing `forward:` mail rule in the paperless admin UI
   (Mail → Rules) or via API, changing `filter_from` and the rule **owner**
   (documents are owned by the rule owner — `assign_owner_from_rule=true`).
   Keep: action = Move to `Processed`, attachment type = **process all files
   including inline** (`attachment_type=2` — NOT attachments-only, see design
   notes), consumption scope = attachments only, tag `email-ingest`, order
   after the existing rules.

## Operations

- **Trigger a fetch immediately** (instead of waiting ≤10 min):
  `kubectl -n paperless-ngx exec deploy/paperless-ngx -c paperless-ngx -- s6-setuidgid paperless python3 manage.py mail_fetcher`
  The `s6-setuidgid paperless` is **required**: `kubectl exec` runs as root, and a
  root-run fetcher downloads attachments root-owned into the scratch dir, which
  the celery consumer (uid 1000) then can't read — `PermissionError` on
  `/tmp/paperless/paperless-mail-*/...`, consume task FAILURE (hit during the
  2026-07-03 build E2E). The mail correctly stays in INBOX for retry (the move
  action is a chord callback on successful consumption). Recover: `rm -rf
  /tmp/paperless/paperless-mail-*` (as root) and let the next scheduled fetch
  re-process.
- **Mailbox credentials:** Vault `secret/platform` → `mailserver_accounts`
  JSON, key `docs@viktorbarzin.me` (also used by the paperless mail account).
- **Inspect the mailbox:**
  `python3 -c` IMAP to `mailserver.mailserver.svc.cluster.local:993` (in-cluster,
  from a pod) or `mail.viktorbarzin.me:993` (externally / devvm).
- **Paperless-side logs:** `kubectl -n paperless-ngx logs deploy/paperless-ngx | grep -i mail`
  (also Loki, ns `paperless-ngx`). Rule/account state: `GET /api/mail_rules/`,
  `GET /api/mail_accounts/` with the admin token
  (k8s secret `paperless-ngx-secrets`, field `api_token`).
- **Account/mailbox provisioning:** adding/rotating anything in
  `mailserver_accounts` needs `local.mailserver_accounts_version` raised by
  one in `stacks/mailserver/modules/mailserver/main.tf`, then an apply: ESO
  renders `postfix-accounts.cf` only when its ExternalSecret changes
  (bcrypt uses a new salt on every render), and Reloader restarts the pod.

## Design notes / caveats

- **Why not the catch-all?** Mail to unknown `@viktorbarzin.me` addresses
  lands in `spam@`. TripIt's `tripit-mail-listener` watches that mailbox with
  IMAP IDLE and reconciles mail addressed to `plans@` immediately; the same
  pod repeats the read-only sweep hourly as a repair path (tripit ADR-0081; the
  `ingest-plans` CronJob did until 2026-12-28). Mail from linked senders is LLM-parsed and gets an ack/failure
  reply. `docs@` being a real mailbox bypasses that path entirely; TripIt, the
  `smoke-test@` roundtrip probe, and `dmarc@` are untouched.
- **Spoofing:** the sender match is on the From header. Rspamd verifies
  SPF/DKIM/DMARC on inbound mail, but gmail.com publishes `p=none`, so a
  crafted spoof could ingest documents into a family member's account. Accepted
  risk (worst case: unwanted documents appear, visible + deletable in
  paperless).
- **Not PDF-only:** any attachment type paperless supports is consumed
  (PDF, images, Office via the existing tika+gotenberg pipeline).
- **Inline attachments ARE processed (`attachment_type=2`, flipped
  2026-07-03):** the rules originally used attachments-only (1) to skip
  signature logos, but the very first real forward (Apple Mail, Viktor's
  client) attached the invoice PDF with `Content-Disposition: inline` —
  paperless matched the rule, consumed nothing, and recorded
  `PROCESSED_WO_CONSUMPTION` (which, like any ProcessedMail row, blocks that
  UID from ever being re-processed — delete the row via `manage.py shell` to
  retry). Trade-off: signature/inline images in forwards may be ingested as
  junk docs (tagged `email-ingest`, easy to spot). If that gets noisy, add
  `filter_attachment_filename_exclude` patterns to the rules using the
  actually-observed junk filenames — do NOT flip back to attachments-only.
- **No dedicated alerting** (deliberate, 2026-07-03): mail-task errors surface
  in paperless logs; the mailserver inbound path is covered by
  the mailserver Loop's `email-roundtrip` task. Revisit if forwards start silently failing.
- **Workflows:** the global `payslip-webhook` + `claude-mcp-readers
  auto-permission` workflows fire for mail-ingested docs like any other
  consumption source (verified pre-build; payslip receiver does its own
  filtering).

## Rollback

Mailbox poll: delete rules 18-20 and 51 and mail accounts 4, 5 and 37. Documents already
consumed stay. The original `email-backfill` tag was removed on 2026-10-12;
select the historical batch as `email-ingest` documents added on 2026-10-09
and 2026-10-10.

Manual forward:

1. Disable/delete the 5 `forward:` mail rules + the `docs@` mail account
   (paperless admin UI or API).
2. Revert the infra commit (aliases.txt entry, sieve file, CM key + mount).
3. Remove `docs@viktorbarzin.me` from Vault `mailserver_accounts`, then apply
   with the version bump above. Mail to docs@ then falls back to the
   catch-all (spam@) like any unknown address.
