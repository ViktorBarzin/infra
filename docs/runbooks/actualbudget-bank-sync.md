# Runbook — Actual Budget bank sync

Covers the nightly GoCardless import for both Actual Budget instances: how it
works, how to tell whether it is genuinely working, and how to diagnose the
failure modes we have actually seen.

## The two syncs are different things

Actual Budget has two independent syncs. Conflating them costs a lot of time.

1. **Bank sync** — GoCardless → actual-server, driven by the
   `bank-sync-<user>` CronJob (`0 0 * * *`, namespace `actualbudget`) hitting
   `POST /banksync` on `jhonderson/actual-http-api`. It syncs only accounts that
   are open and on-budget (`closed == false && offbudget == false`). This
   runbook is about that one.
2. **File sync** — browser ↔ actual-server CRDT. The web error "Syncing has
   been reset on this cloud file…" belongs here, not to bank sync. Click
   **Revert** to re-download the authoritative server copy; never "upload this
   file to be the latest version", which pushes a stale browser copy over good
   server data.

## Layout

| Piece | Where |
|---|---|
| CronJobs | `bank-sync-viktor`, `bank-sync-anca` (ns `actualbudget`) |
| Terraform | `stacks/actualbudget/factory/main.tf` (the CronJob is an inline `/bin/sh` heredoc) |
| Servers | `actualbudget-{viktor,anca}` — `actualbudget/actual-server` |
| API | `actualbudget-http-api-{viktor,anca}` — `jhonderson/actual-http-api`, svc `budget-http-api-<user>:80` → port 5007 |
| Metrics | Pushgateway job `bank-sync-<user>` |
| Credentials | `API_KEY` comes from the Secret `budget-<user>-api-key`, which ESO copies from Vault `secret/generated/actualbudget/<user>/api-key` (`modules/vault/generated_secret`); the http-api Deployment reads the same Secret. `SYNC_ID` comes from the ESO-rendered Secret `budget-<user>-credentials`, and the GoCardless API credential arrives as the `CREDENTIALS` env var from the ESO-managed `actualbudget-secrets`, so none of them is readable from the spec |

Both images are pinned in Terraform (`actual_server_tag`, `actual_http_api_tag`
locals) and Renovate bumps them through the CI rails; Keel managed them
(`keel.sh/policy=minor`) until 2026-10-10. The pins must not lag the version a
budget file was migrated to; see the comment block in
`stacks/actualbudget/main.tf`.

## Reading the budget file directly

The http-api pod holds a decrypted SQLite copy of the budget, which is the
fastest way to answer "did the import actually do the right thing".

```sh
POD=$(kubectl get pod -n actualbudget -l app=actualbudget-http-api-viktor -o name | head -1)
kubectl exec -n actualbudget ${POD#pod/} -- ls /data          # find the budget dir
kubectl exec -n actualbudget ${POD#pod/} -- node -e '
  const D = require("/usr/src/app/node_modules/better-sqlite3");   // NOT /app/...
  const db = new D("/data/<budget-dir>/db.sqlite", {readonly: true});
  console.log(db.prepare("select name, account_sync_source, bank_sync_status from accounts where tombstone = 0").all());'
```

Use bound parameters (`?`). Double quotes inside SQL are parsed as identifiers
and will error.

Useful tables: `accounts` (`account_sync_source`, `last_sync`,
`bank_sync_status`), `transactions` (`financial_id`, `acct`, `raw_synced_data`),
`rules`, and `messages_crdt` — whose `timestamp` is
`<ISO8601>-<counter>-<16-hex client id>`, so writes can be attributed to a
client and counted per day.

## Green metrics do not mean the import is correct

The CronJob's success test is the HTTP status of the `/banksync` POST. That
asserts the request succeeded, not that the right rows landed. Two independent
things to check:

- **Is it importing at all?** `BankSyncStale` / `BankSyncAccountStale` cover
  this (48h / 72h thresholds).
- **Is it importing correctly?** `bank_sync_excess_imported_rows` counts live
  transaction rows beyond one per `imported_id`. Steady growth means the import
  is creating duplicates. `BankSyncDuplicateImports` alerts on >20 new excess
  rows in 24h.

`bank_sync_duration_seconds` is the third signal — a normal run is 30–95s.

## Failure mode: nightly re-import loop (2026-08-16)

**Symptom.** Every metric green, transactions visibly importing, but duplicate
rows accumulate every night and some transactions never appear where the user
expects them.

**Mechanism.** A user-defined Actual rule with a `set account` action fires at
import time and moves the freshly-imported row into a different account. Actual's
bank-sync dedupe is scoped to the account being synced:

```sql
SELECT * FROM v_transactions WHERE imported_id = ? AND account = ?   -- account = the sync target
```

The moved copy is therefore invisible to the next night's lookup, a new row is
inserted, the rule moves it again, and the loop repeats for as long as the
transaction stays inside GoCardless's 89-day window (hard-coded in
`@actual-app/core`, `sync.ts` — there is no configuration knob, and
`syncAccount`'s `customStartingDate` is unreachable through this API).

**Diagnosis.**

```sh
# rules that will break dedupe
kubectl exec -n actualbudget <http-api-pod> -- node -e '
  const D = require("/usr/src/app/node_modules/better-sqlite3");
  const db = new D("/data/<dir>/db.sqlite", {readonly: true});
  db.prepare("select id, actions from rules where tombstone = 0").all().forEach(r => {
    const a = JSON.parse(r.actions);
    if (a.some(x => x.field === "acct")) console.log(r.id, r.actions);
  });'
```

```sh
# duplicate load, live
homelab metrics query 'bank_sync_excess_imported_rows'
```

**Fix.** Remove the `set account` action. A rule whose only action is
`set account` has to be deleted outright — Actual rejects an actionless rule.
Via the API (no encryption header, see below):

```sh
DELETE /v1/budgets/{syncId}/rules/{ruleId}
PATCH  /v1/budgets/{syncId}/rules/{ruleId}   # body {"rule": {...,"actions":[...]}} to drop just the action
```

To exclude a transaction from the budget without moving it, use a category or
payee marker plus a report filter. Any `set account` action recreates the loop.

**Cleanup.** Existing duplicates are identified by `financial_id` groups with
more than one live row. Keep the copy whose `acct` is the GoCardless-linked
account that supplied it — `raw_synced_data.account` carries the true source —
and tombstone the rest via `DELETE /v1/budgets/{syncId}/transactions/batch`
with `{"transactionIds": [...]}`. Do the cleanup **after** the rules are fixed;
a keep-rule that is not account-aware will leave the surviving copy outside the
sync target and restart the loop.

## Failure mode: Monzo pots copy the main account (2026-10-14)

**Symptom.** `BankSyncDuplicateImports` on `bank-sync-anca`. Every duplicated
`financial_id` sits in the Monzo main account and in each linked Monzo pot, so
the excess is the main account's 89-day window times the number of pots.

**Mechanism.** Monzo exposes each pot as its own GoCardless account. Until
about 2026-10-14 a pot's transactions endpoint returned nothing. Since then it
returns the Monzo main account's transactions, and Actual's dedupe is scoped to
the account being synced, so each pot gets its own copy every night. No Actual
rule or double link is involved.

**Fix in place.** The pots are unlinked, and the factory variable
`bank_sync_skip_accounts` (set on `module "anca"` in
`stacks/actualbudget/main.tf`) lists their Actual account ids. The CronJob logs
`SKIP account=<name>` for each and never calls `/banksync` on them, so a
re-link in the web UI, which keeps the account id, cannot restart the copying.
A pot linked into a brand-new Actual account is not covered: add its id to the
list. A pot's balance in Actual is then kept by hand.

**Unlinking without touching GoCardless.** The web UI's "Unlink account", and
the API's internal `account-unlink`, call the server's `/remove-account` when
no other account shares the bank link, which deletes the requisition at
GoCardless. To clear only the budget side, `PATCH
/v1/budgets/{syncId}/accounts/{id}` with `{"account": {"account_id": null,
"bank": null, "balance_current": null, "balance_available": null,
"balance_limit": null, "account_sync_source": null, "bank_sync_status": null}}`.

**Cleanup.** Delete the pot rows whose `imported_id` also exists in the main
account with `DELETE /v1/budgets/{syncId}/transactions/batch`, keeping each
pot's own rows. The http-api deletes one row at a time: 848 rows took about 7
minutes at one full CPU. Node's `fetch` gives up after 5 minutes while the
server carries on, so use a client without a timeout and read the result back
rather than retrying the call.

## Failure mode: the encryption header makes every request slow

`actual-http-api` branches on the mere presence of the
`budget-encryption-password` header: with it, every request takes the
`downloadBudget()` path — a full re-download, decrypt and ~20 MB backup zip —
instead of the cheap `loadBudget()` + `sync()`. Measured 2026-08-16 on a ~118 MB
budget file: 110,000 ms (timed out) with the header vs 108 ms without.

Neither budget file is end-to-end encrypted (`encrypt_keyid` is null in the
server's `account.sqlite`), so the header buys nothing here and the CronJob no
longer sends it. wealth's Actual Budget connector calls this API without it
too. Restore the header if E2E encryption is ever enabled.

The server login password reaches the http-api Deployment as
`ACTUAL_SERVER_PASSWORD`, from the Secret `budget-<user>-credentials`.

## Failure mode: a run that never finishes

Before 2026-08-16 neither curl in the CronJob had a timeout and the job had no
`active_deadline_seconds`. With `concurrency_policy = "Replace"`, a run wedged on
a slow budget load sat `Running` until the next day's schedule replaced it —
losing a day's sync while the Pushgateway still showed the previous run's
success. Both curls now carry `--max-time` and the job has a 1800s deadline;
`BankSyncSlow` fires at 300s.

## Accounts that report OK but never reach GoCardless

An account with `account_sync_source IS NULL` has no bank link. The http-api
skips it (`if (acct.bankId && acct.account_id)`), returns 200, and the CronJob
records a success. Viktor has four such accounts (dormant manual ledgers), which
is why `bank_sync_success{job="bank-sync-viktor"}` is pinned at 1. Check
`account_sync_source` before concluding an account is syncing.

## Failure mode: the institution disappears from the picker (2026-09-17)

On 2026-09-17 American Express was missing from Actual's bank-link menu, which
reads like Actual having dropped support for the bank. The change was on the
GoCardless side. Their status page opened an incident at 11:03 UTC, "American
Express temporarily disabled", covering `AMERICAN_EXPRESS_AESUGB21` and
`AMERICAN_EXPRESS_AESUDEF1`, and resolved it on 2026-09-18 at 16:39 UTC.

While an institution is disabled it is absent from `/institutions/?country=gb`
altogether, `GET /institutions/{id}/` returns 404, and the data endpoints return
503 `Institution ... is not operational`. Actual renders whatever the list
returns, so the bank is simply not offered. The existing GoCardless account
objects survive, so nothing needs recreating once it comes back.

Check the API and the status page before looking at Actual:

```sh
# 404 here while other institutions return 200 means this one is disabled
curl -H "Authorization: Bearer $TOKEN" \
  https://bankaccountdata.gocardless.com/api/v2/institutions/AMERICAN_EXPRESS_AESUGB21/
# then https://status.accountdata.gocardless.com
```

Viktor's instance met this on top of an unrelated consent expiry, and the two
are worth telling apart because only one of them is actionable. His Amex consent
had lapsed on 2026-09-12, five days before the outage, so the re-link he went
looking for was needed either way. The error distinguishes them: 503 `not
operational` while the institution was disabled, then 401 `EUA ... has expired`
once it returned. He re-linked on 2026-09-24 and that night's run backfilled the
gap, 8 transactions across 09-13 to 09-23.

## Consent expiry, and the alert that watches it

A GoCardless end-user agreement lasts `access_valid_for_days`, 90 days for every
institution here. Past that the nightly import keeps returning HTTP 200 at the
`/banksync` layer while GoCardless returns nothing, so the job looks healthy and
no transaction arrives. Renewing needs the account holder's own bank login and
MFA. Since 2026-12-11 new links get 730-day consents that a job reconfirms
every 90 days (next section), so a bank login is needed once every two years.
Consents linked before then stay at 90 days until their next re-link.

Anca's history is the worked example. Her consents expired around 2026-07-18 and
the job wrote nothing for seven consecutive nights, 07-18 to 07-24. She
re-authorised all four banks on 2026-07-25 at 11:43, and the 07-26 run backfilled
the whole gap from GoCardless's 90-day window, which is why the transaction dates
show no hole. `BankSyncStale` reported it 48h in; nothing had warned beforehand.

`bank_sync_consent_expiry_timestamp{institution}` is pushed nightly by the same
CronJob for 90-day consents, and by `bank-reconfirm-<user>` for 730-day ones
(with an `action` label). Three alerts read it: `BankSyncConsentExpiring`
(warning; 14 days before a re-link, 10 days before a reconfirmation),
`BankSyncConsentExpired` past zero (critical), and `BankSyncConsentCheckFailing`
when the check itself could not run (info).

Two things about how the requisition is chosen, both of which cost a false alarm
if you change them:

- Only requisitions holding an account this budget actually syncs count. Viktor
  has a `BARCLAYS_BUSINESS_BUKBGB22` requisition that has sat at status `LN`
  since 2023-06-24 with an agreement that expired long ago, and no Barclays
  account in the budget. Without the in-use filter it alerts forever.
- Per institution the newest match wins. Re-authorising mints a new requisition
  and the superseded one can stay `LN` indefinitely; anca has two `LN` MONZO
  requisitions, from 2025-05-14 and 2026-07-25.

The check uses only GoCardless management endpoints (`/token/new/`,
`/requisitions/`, `/agreements/enduser/{id}/`). It never touches
`/accounts/{id}/transactions/`, which is rate-limited to 4 calls per account per
day and which the import itself already spends.

Reading it by hand:

```sh
homelab metrics query 'bank_sync_consent_expiry_timestamp'
homelab metrics query '(bank_sync_consent_expiry_timestamp - time()) / 86400'   # days left
```

One caveat on that value once `BankSyncConsentExpired` is firing: it stops being
meaningful. At expiry the newest requisition flips to status `EX`, so the
newest-in-use rule falls back to an older `LN` one and the timestamp can move
backwards. Viktor's Amex read 2026-09-12 up to that date and 2025-10-22 from
2026-09-13. The alert itself stayed correct, firing `BankSyncConsentExpiring`
2026-09-08 to 09-12 and `BankSyncConsentExpired` from 09-13, matching the first
failed nightly run to the day. For the real date read the newest requisition's
agreement rather than the metric.

The 90 days is Actual's ceiling rather than the banks'. Amex, Monzo and Revolut
each advertise `max_access_valid_for_days_reconfirmation: 730` and list
`reconfirmation_of_consent` in `supported_features`, and GoCardless accepted a
730-day agreement for all three when the request carried `reconfirmation: true`
(tested 2026-09-24; the same request without that field is rejected with
`access_valid_for_days must be > 0 and <= 90`). Upstream Actual requests
`institution.max_access_valid_for_days` and has no reconfirmation support, so it
always gets 90; actualbudget/actual#9006 was closed as "needs votes". Our
servers are patched at start, see the next section.

Note that `GET /institutions/?country=gb` returns a trimmed record with no
`supported_features` key, so a capability check against the list reports nothing
for every bank. Only `GET /institutions/{id}/` carries it.

The GoCardless API credential lives in each Actual server's own
`account.sqlite` `secrets` table (`gocardless_secretId`, `gocardless_secretKey`),
set through the web UI, and each instance has its OWN GoCardless account. Vault
`secret/actualbudget` carries a copy per user as `gocardless_secret_id` /
`gocardless_secret_key`, reaching the CronJob as the `CREDENTIALS` env var from
the ESO-managed Secret rather than being interpolated into the spec. Rotating the
credential in the UI means updating Vault too, and forgetting shows up as
`BankSyncConsentCheckFailing` rather than as silence.

## Consent reconfirmation (730-day consents)

GoCardless lets a UK consent last up to 730 days when its agreement sets
`reconfirmation: true`. The holder must still reconfirm it every 90 days on a
GoCardless page, with no bank login. The page works from 14 days before each
90-day deadline until 14 days after it; a link from
`POST /agreements/enduser/{id}/reconfirm/` is valid for 24 hours. Past the
grace, or at day 730, only a new bank link renews it. Rules:
https://bankaccountdata.zendesk.com/hc/en-gb/articles/20808205335452

| Part | What it does |
|---|---|
| `factory/reconfirm/patch-actual.sh` | Runs as the actual-server command. Edits the bundle so a new link asks for `max_access_valid_for_days_reconfirmation` and sends `reconfirmation: true`, then starts the server. Logs `reconfirmation patch: applied` or `ANCHORS NOT FOUND`. |
| `bank-reconfirm-<user>` CronJob, 06:00 | `factory/reconfirm/reconfirm.py`. For each institution's newest `LN` requisition with a reconfirmable agreement, it computes the next deadline. Inside the window it creates a reconfirmation link, opens it in Chromium and presses "Reconfirm", then checks the API. Pushes `bank_sync_consent_expiry_timestamp{institution,action}` and `bank_reconfirm_success`. |
| bank-sync consent check | Skips reconfirmable agreements. Pushes `bank_sync_consent_not_reconfirmable` for a consent linked on or after 2026-12-11 without the flag. |

Alerts: `BankReconfirmFailing` (warning) when a run fails;
`BankSyncConsentNotReconfirmable` (info) when the patch stopped applying, which
usually means an actual-server upgrade changed the bundle. Fix the `sed`
anchors in `patch-actual.sh` against the new bundle, then re-link the consent.

When a run fails, its log holds the page text and the reconfirmation link:

```sh
kubectl -n actualbudget get jobs | grep bank-reconfirm
kubectl -n actualbudget logs job/<job>      # "NOT reconfirmed. Open this link by hand ..."
```

Open the link in any browser before its `url_valid_to` and press Reconfirm. If
the link has expired, run the job again, which mints a new one:
`kubectl -n actualbudget create job --from=cronjob/bank-reconfirm-<user> bank-reconfirm-<user>-manual`.
If the page text shows a new layout, adjust `BUTTONS` in `reconfirm.py`. The
deadline arithmetic has unit tests: `cd stacks/actualbudget/factory/reconfirm && python3 -m unittest`.

## Changing a server password

Each instance has one server password, stored as a bcrypt hash in
`/data/server-files/account.sqlite` on its PVC. Vault keeps the plain value in
`secret/actualbudget#credentials` (`.<user>.password`). The ExternalSecret
`budget-<user>-credentials` picks it out, with `.<user>.sync_id`, and the http-api
reads it as `ACTUAL_SERVER_PASSWORD` (ADR-0046: no value passes through Terraform). A copy of Viktor's is in
`secret/payslip-ingest#actualbudget_encryption_password`.

1. Write the new value into Vault with `vault kv patch -cas=<version>`. Keep the GoCardless keys and `sync_id` as they are.
2. Change it on the server through its own API, from a port-forward to `svc/budget-<user>`: `POST /account/login` with `{"loginMethod":"password","password":"<old>"}` returns a token; then `POST /account/change-password` with header `X-ACTUAL-TOKEN: <token>` and body `{"password":"<new>","currentPassword":"<old>"}`. The server then ends every password session, so each browser and phone signs in again.
3. Force-sync `externalsecret/budget-<user>-credentials` (`kubectl -n actualbudget annotate externalsecret budget-<user>-credentials force-sync=$(date +%s) --overwrite`), then restart the http-api: `kubectl -n actualbudget rollout restart deploy/actualbudget-http-api-<user>`. No Terraform apply is needed.
4. Check: login with the new password returns `ok`, with the old one `400`, and `GET /v1/budgets/<syncId>/accounts` on the http-api returns 200.

A disabled instance (`enabled = false`, today `emo`) has no server Pod. Run a
short-lived Pod of the same `actualbudget/actual-server` image with the
instance's PVC mounted at `/data`, port-forward to it, do step 2, and delete
the Pod.

## Backups

The actual-server PVCs (`actualbudget-{viktor,anca}-data-encrypted`) are covered
by the host-level 3-2-1 system — `lvm-pvc-snapshot` (nightly, 3-day
retention) and `daily-backup` (nightly, 4-week file-level history), both steps
of the host's nightly-chain; neither
is in the skip-list. There is no in-cluster snapshot mechanism (no Velero, no
VolumeSnapshots). Before any destructive data operation, take a point-in-time
copy anyway — the scheduled cadence can be up to a day stale:

```sh
kubectl cp actualbudget/<http-api-pod>:/data/<budget-dir>/db.sqlite ./<user>-preclean.sqlite
```

The `backups/` directory inside the http-api pod is on the container's ephemeral
layer (the Deployment declares no volume) and does not survive a restart.
