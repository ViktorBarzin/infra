# Mail safety and spam: what runs now, and what to add

**Date:** 2026-12-29. **Status:** research only. Nothing live was changed; every option below is a later Terraform change to `stacks/mailserver/modules/mailserver/main.tf` and Viktor decides.
**Question:** what server-side spam detection and sender verification runs today, measured on the live mailserver, which industry options exist, which are free, and what each would change for Viktor.
**Related:** [mailserver architecture](../architecture/mailserver.md) (local rspamd rules, unbound sidecar, shared spam@ folders), [ADR-0019](../adr/0019-backup-mx-self-hosted-oracle-relay.md) (backup MX, drain never rejected), [local LLM](2026-07-16-local-llm-sota-and-upgrade.md), [llama-cpp](../architecture/llama-cpp.md).

Live figures were read on 2026-12-29 between 14:00 and 16:00 UTC from pod `mailserver-7b8fb6dfb5-m2fgt` (image `mailserver/docker-mailserver:18.1.2`, rspamd 4.3.0, Dovecot 2.4.1, Postfix 3.10.13). Mailbox figures are aggregates of message headers; no message bodies were read and no names are given here, because this repository is public.

## Recommendation

The measurement changes the question. Almost all mail that reaches Viktor passes sender authentication: 246 of 257 scanned messages stored in the last 90 days pass DMARC, and 236 of the 257 score below zero. The mail he deletes by hand from the catch-all is mostly real companies writing to per-service aliases, which no spam filter flags. So the biggest wins are address-level control of the catch-all and clear cues on who a sender is, not a stronger spam engine.

| Rank | Option | What Viktor would notice | Cost | Effort | Risk | Check that proves it works |
|---|---|---|---|---|---|---|
| 1 | **Block retired catch-all aliases** (Fastmail's "blocked" or "deleted" masked address) | Mail to an alias he has retired stops arriving: filed to Trash, or refused at SMTP | Free | Small: one list in the `mailserver.config` ConfigMap, a Sieve rule for spam@ or a Postfix `check_recipient_access` map | Losing wanted mail sent to a listed alias. Start with Trash, which is reversible | Send from an outside account to a listed alias; the log shows `stored mail into mailbox 'Trash'` (or a `550` for the reject form) |
| 2 | **Honour the sender's DMARC policy** (rspamd `dmarc { actions {} }`) | Mail that forges a domain with `p=reject` or `p=quarantine`, for example a fake `@paypal.com`, goes to Junk instead of scoring +1.5 to +2 | Free | About 5 lines | Low. Zero such messages in 90 days of stored mail, so nothing real would move. Forwarded mail can fail DMARC; use `add header` (Junk), not reject | `rspamc -i 192.0.2.1 < forged.eml` shows `DMARC_POLICY_REJECT` and action `add header` |
| 3 | **"First contact" tag** like Outlook's "You don't often get email from" | A coloured tag on mail from an address never seen before, in Thunderbird. Optionally a `[New]` subject prefix that iPhone Mail also shows | Free | Medium: rspamd `known_senders` (stock, freemail domains only) or a 30-line Lua rule for all senders; a Sieve `addflag`; a Thunderbird tag pref | Low with the tag (message not modified). The subject prefix alters the stored message and shows up in replies | Mail from a new outside address carries the keyword in `doveadm fetch -u me@viktorbarzin.me keywords`; a second mail from it does not |
| 4 | **Self- and lookalike-impersonation rules** | Mail whose display name is Viktor's own or a family member's name, or whose From domain is one letter off a domain he uses (`paypa1.com`), goes to Junk | Free | Small for names (same multimap and composite pattern as `BRAND_DISPLAY_SPOOF`); medium for lookalike domains (Lua with `rspamd_util.levenshtein_distance`) | Low; capped at Junk like `BRAND_DISPLAY_SPOOF` | `rspamc` on a test message with `From: "Viktor Barzin" <x@example.net>` shows the new symbol and `add header` |
| 5 | **Block dangerous attachments** (Gmail's list) | Executables, scripts, disk images and nested archives are refused at SMTP; the sender gets a bounce | Free | Small: a `force_actions` rule on `MIME_BAD_EXTENSION` and `MIME_DOUBLE_BAD_EXTENSION` with a custom extension map | Low: no such attachment arrived in 365 days. Keep `.html` out of the list, because 2 real payout mails carry `.html` | `rspamc` on a test message with an `.exe` attachment shows the rule and `reject` |
| 6 | **Free threat feeds**: OpenPhish community feed (one line), Spamhaus free DQS key (adds ZRD newly registered domains and AuthBL), URLhaus (free key) | More phishing links and day-old lookalike domains scored. Mostly invisible | Free for non-commercial use | Small for OpenPhish; small for DQS once the key exists | DQS and URLhaus sign-up needs Viktor's contact details at an outside service, so he must approve that first | `PHISHED_OPENPHISH` on a URL from the live feed; a DQS test point answers through the key |
| 7 | **Training hygiene**: press Junk instead of Delete, and lengthen `replies` memory | Over months, Bayes starts to score (it does nothing today) | Free | Habit plus one setting (`replies { expire = 30d; }`) | None | `rspamc stat` shows `BAYES_SPAM ... learned` rising; at 200 spam learns `BAYES_*` symbols appear in `X-Spamd-Result` |
| 8 | **Local LLM check** (rspamd `gpt` module against the in-cluster llama-swap) | Possibly a `GPT_PHISHING` hit on a rare clever mail; otherwise nothing | Free, GPU time only | Medium, and blocked today: rspamd's 8 s task timeout with soft reject, a 40 s cold model load and one shared inference slot | Delayed or deferred mail; prompt injection can push the verdict. Run it only in shadow mode (score 0) | 30 days of `GPT_*` symbols in shadow mode, compared with what Viktor marked Junk |
| Not now | **ClamAV** | Virus scanning of attachments | Free, but about 1.2 GiB RAM, up to 2.4 GiB during the daily reload | Small config, large memory | Cluster memory requests are 79 to 96% of allocatable on every worker | n/a |
| Not now | **BIMI logos** | Nothing on Viktor's devices: Apple Mail shows BIMI logos only when the mailbox provider is verified by Apple, and Thunderbird has no BIMI | VMC US$1,249 to $1,752 a year plus a registered trademark | n/a | n/a | n/a |

Ranks 1, 2 and 5 are a few lines each and can land together. Rank 3 is the feature Viktor asked about and is the largest piece of new work. Rank 8 is the "use AI" option; on today's hardware and settings it would cost more in delivery risk than it would catch.

## What runs now (live)

### Pipeline

Inbound mail passes OPNsense HAProxy, then Postfix postscreen (pregreet test only: `postscreen_dnsbl_sites` is empty, `postscreen_dnsbl_action = ignore`), then smtpd restrictions (`reject_unknown_client_hostname`, `reject_unauth_destination` and others), then rspamd as a milter (`inet:localhost:11332`, `default_action=shutdown`), then Dovecot LMTP with Sieve. Mail at score 6 or more gets `X-Spam: Yes` from the milter, and DMS's global `after` Sieve (`/usr/lib/dovecot/sieve-global/after/70-spam_to_junk.sieve`) files it into Junk. Score 11 or more is rejected at SMTP. Mail from logged-in users and from local `sendmail` only gets DKIM-signed (DMS `settings.conf`: `groups_enabled = [dkim]`).

### Rspamd modules

From `rspamadm configdump -m`:

| State | Modules |
|---|---|
| On | arc, asn, chartable, dkim, dkim_signing, dmarc, external_relay, force_actions, forged_recipients, fuzzy_check, hfilter, history_redis, maillist, metadata_exporter, mid, milter_headers, mime_types, multimap, once_received, phishing, ratelimit, rbl, regexp, replies, settings, spf, trie, url_suspect, whitelist, aliases, bayes_expiry |
| Off (explicitly) | antivirus, bimi, contextal, dcc, gpt, greylist, known_senders, mx_check, neural, p0f, reputation, spamassassin, url_redirector, http_headers, rspamd_update, clickhouse, elastic, aws_s3, metric_exporter, spamtrap |
| Off (not configured) | external_services (so **no oletools**), emails, ip_score, clustering, dynamic_conf, fuzzy_collect, maps_stats |

Details that matter:

- **Actions:** greylist 4, add_header 6, reject 11, no rewrite_subject. The greylist module is off, and rspamd's milter answers `ACCEPT` for the greylist action ([milter.c, 4.3.0](https://github.com/rspamd/rspamd/blob/4.3.0/src/libserver/milter.c)), so mail scoring 4 to 6 is delivered with no mark at all.
- **DMARC:** checked, and reports to other domains are sent, but no `actions {}` block: a DMARC failure only adds a score (`DMARC_POLICY_REJECT` 2.0, `DMARC_POLICY_QUARANTINE` 1.5, `DMARC_POLICY_SOFTFAIL` 0.1).
- **Phishing:** URL display mismatch only. `openphish_enabled = false`, `phishtank_enabled = false`.
- **RBLs:** Spamhaus ZEN and DBL, SURBL multi and hashbl, URIBL (as the local `URIBL_LINKS`), Mailspike, DNSWL, SpamEatingMonkey, blocklist.de, virusfree.cz, rspamd's own email and URI lists. SenderScore is off.
- **Fuzzy:** read-only rspamd.com storage (7,145,143 hashes). No local fuzzy storage.
- **Bayes:** Redis, global (not per user), `autolearn = true`, `min_learns = 200`. Learned: **23 spam, 4,954 ham**. It needs 200 of each before it scores, so **Bayes contributes nothing today**.
- **replies:** `expire = 86400` (one day). `known_senders`: off.
- **gpt:** present in 4.3.0, off, default `type = "openai"`, `model = "gpt-5-mini"`.
- **Timeouts:** `task_timeout = 8.0`, `soft_reject_on_timeout = true`; proxy worker `timeout = 120`.
- **Display-name checks:** stock `SPOOF_DISPLAY_NAME` (+8) and `FROM_NEQ_DISPLAY_NAME` (+4) fire only when the display name itself contains an email address ([misc.lua](https://github.com/rspamd/rspamd/blob/4.3.0/rules/misc.lua)); `FROM_NAME_HAS_TITLE` (+1) matches only a leading Mr, Mrs or Dr. The local `BRAND_DISPLAY_SPOOF` (+10, capped at Junk) covers brand names.

### Blocklists answer correctly

Through the unbound sidecar on 127.0.0.1:5335, every list's published test point gave its documented listed answer: `2.0.0.127.zen.spamhaus.org` 127.0.0.2/4/10, `dbltest.com.dbl.spamhaus.org` 127.0.1.2, `test.uribl.com.multi.uribl.com` 127.0.0.14 ([URIBL](https://uribl.com/about.shtml): 14 means "not blocked"), `test.surbl.org.multi.surbl.org` 127.0.0.254 (all list bits; [SURBL](https://www.surbl.org/lists) uses 127.0.0.1 for "blocked"), `2.0.0.127.list.dnswl.org` 127.0.10.0. In stored mail, `*_BLOCKED` and `SURBL_MULTI_FAIL` symbols appear on many messages up to 2026-10-30 and **on none since 2026-10-31**, the day the unbound sidecar landed.

### Volume and verdicts

| Measure | Value | Source |
|---|---|---|
| Scanned inbound mail stored, last 90 days, probes excluded | 257 | `X-Spamd-Result` headers in every mailbox |
| Score below 0 / 0 to 4 / 4 to 6 / 6 to 11 / 11 and over | 236 / 11 / 4 / 4 / 2 | same (the 2 over 11 are brand spoofs capped at Junk) |
| Passing DMARC | 246 of 257 (96%) | `DMARC_POLICY_ALLOW` |
| `DMARC_POLICY_REJECT` or `_QUARANTINE` hits | 0 | same |
| `PHISHING` / `URL_DISPLAY_MISMATCH` | 1 / 5 | same |
| `MIME_BAD_EXTENSION` | 2, both `.html` on real payout mail (5.30, delivered) | same, 365 days |
| `FUZZY_*`, `BAYES_*` hits | 0 / 0 | same |
| `REPLY` hits | 3 | same |
| Junk folder of me@, last 90 days | 7 messages | maildir |
| Junk folder of spam@ (the catch-all), ever | 0 messages | maildir |
| Mail sent by me@, last 90 days | 3 messages | Sent folder |
| Current log window | 2026-12-27 06:27 to 2026-12-29 15:53 (about 2.4 days) | `/var/log/mail/mail.log` |
| Postscreen connections / passed / pregreet failures | 28,249 / 1,598 / 98 | same |
| Rejected by rspamd at SMTP | 1 (`5.7.1 Spam message rejected`) | same |
| LMTP deliveries | 143: 98 E2E probes, 1 into Junk, the rest to INBOX | same |
| `rspamc stat` | 149 scanned: 2 reject, 1 add header, 1 greylist (accepted), 145 no action; 184 learns | stats file, reset at an unknown time |

Of the 1,243 messages in me@'s Archive from the last 90 days, 1,054 carry no `X-Spamd-Result`: they come from our own systems (Forgejo, Renovate, alerts) on the local network, which rspamd does not scan (`local_addrs` includes 10.0.0.0/8). That is expected.

### The catch-all

- spam@'s INBOX keeps 26 messages from the last 90 days, from 11 distinct aliases. 25 of the 25 scanned ones pass DMARC; the median score is -2.4. These are real services writing to the alias Viktor gave them.
- Deletions do not train anything. The `spam-retention` CronJob deletes automated mail older than 14 days and the rest after 90 days by unlinking files; Viktor's own deletes go to Trash. Only a move into a Junk folder trains Bayes.
- DMS's learning config (`/etc/dovecot/features.d/rspamd-learn.conf`) attaches `learn-spam.sieve` to `mailbox Junk` (cause `append copy`) and `learn-ham.sieve` to `imapsieve_from Junk`. Whether that filter matches `shared/spam@viktorbarzin.me/Junk` is **not verified**: Dovecot's [imap_sieve docs](https://doc.dovecot.org/main/core/plugins/imap_sieve.html) do not say which namespace the name is matched in, and testing it would need a write. Moving a catch-all message into **me@'s own Junk** is a copy into me@'s `Junk` and should train.
- Between 06:27 and 18:00 UTC on 2026-12-27, 38 E2E probes still landed in spam@'s shared INBOX; since the E2E Sieve rule landed that evening, all probes go to `E2E`. Fixed already.

### Smaller live findings

- **Oletools is documented but not running.** [mailserver.md](../architecture/mailserver.md) says rspamd does "phishing detection and Oletools"; `external_services` is not configured, and oletools needs a separate olefy daemon ([rspamd docs](https://docs.rspamd.com/modules/external_services)).
- **Scan history resets on every pod restart.** `history_redis` uses its default key `rs_history{{HOSTNAME}}{{COMPRESS}}` with no expiry, so each new pod name starts an empty history in the web UI (2 rows now) and leaves the old key behind: 31 orphaned `rs_history*` keys in Redis db 5, each up to 200 rows. Setting `key_prefix = "rs_history{{COMPRESS}}"` fixes both.
- **`var.ollama_host` does not exist.** AGENTS.md lists it among the shared variables; `git grep` finds no definition in any stack. The cluster LLM is llama-swap (`llama-swap.llama-cpp.svc.cluster.local:8080`, OpenAI-compatible), not Ollama.
- **Image version:** the brief said DMS 18.1.0; live is 18.1.2. Upstream master now pins rspamd 4.3.5 (released 2026-12-27, [ChangeLog](https://github.com/rspamd/rspamd/blob/master/ChangeLog)).
- Nothing found that is broken in a way that loses mail or lets blocklists fail.

## Options in detail

### 1. Retired aliases for the catch-all

Fastmail's masked email has two off states: "Blocked means that any messages sent to the address will go to your Trash folder" and "Deleted means that any messages sent to the address will bounce" ([Fastmail](https://www.fastmail.com/help/articles/4406536368911)). HEY's Screener asks, the first time someone writes, whether to hear from them again, and keeps screened-out mail for 90 days ([HEY](https://www.hey.com/features/the-screener/)).

The same here, smallest first:

- **Trash form:** a list of retired aliases in spam@'s Sieve (`extra/spam-at-viktorbarzin.me.dovecot.sieve`): `if envelope :is "to" [...] { fileinto "Trash"; stop; }`. Reversible: remove the line. The `envelope` extension is already enabled (`doveconf -n sieve_extensions`).
- **Bounce form:** a Postfix `check_recipient_access` map returning `550 5.1.1 address retired` before `reject_unauth_destination`. The sender learns the address is dead; the mail is never accepted. mx2 accepts the whole domain and would still queue mail to a retired alias during a primary outage, then the drain is never rejected (ADR-0019), so the Trash form is the one that behaves the same on both paths.

### 2. Honour DMARC policies

rspamd can "force specific actions based on DMARC disposition", for example `actions { reject = "reject"; quarantine = "add header"; softfail = "no action"; }` ([rspamd dmarc](https://docs.rspamd.com/modules/dmarc)). Microsoft 365 honours `p=quarantine` and `p=reject` by default and lets admins choose quarantine, Junk or reject ([Microsoft Learn](https://learn.microsoft.com/en-us/defender-office-365/anti-phishing-policies-about)).

For Viktor, map both `reject` and `quarantine` to `add header`, so a false hit (a forwarder that breaks DKIM) lands in Junk rather than bouncing. DMS keeps its DMARC report settings in `/etc/rspamd/local.d/dmarc.conf`; an `override.d/dmarc.conf` may replace that section, so check with `rspamadm configdump dmarc` that `reporting {}` survives, as the repo's rspamd notes advise.

### 3. First-contact tag

What exists in rspamd 4.3.0:

- `known_senders` hashes the SMTP and MIME From address and emits `KNOWN_SENDER` (-1) or `UNKNOWN_SENDER` (+0.5) the first time, but **only for domains in its `domains` map** ([docs](https://docs.rspamd.com/modules/known_senders)); the map is a `set` of exact domains (`known_senders.lua`, line 399), so "every sender" is not possible with the stock module. The default map is rspamd's freemail list, which still covers the common case of an impersonator writing from a free mailbox. 4.2.2 fixed expiry after `max_ttl` in zset mode ([ChangeLog](https://github.com/rspamd/rspamd/blob/master/ChangeLog)), so 4.3.0 has it.
- `replies` stores message-ids of mail sent by logged-in users and fires `REPLY` (-4) on answers; default `expire` is one day ([docs](https://docs.rspamd.com/modules/replies)). With 3 sent messages in 90 days, data from Viktor's own outbound mail is thin, so a first-contact signal has to come from inbound history.

Proposed shape (needs Viktor's go):

1. Detection: a short Lua rule in `/etc/rspamd/rspamd.local.lua` (mounted directly, as `rbl.conf` is) that, for unauthenticated inbound mail, checks a Redis set of lowercased From addresses and inserts `FIRST_CONTACT` (score 0) when the address is new, then adds it. Seed the set once from the From headers already in me@'s and spam@'s folders, so the first week is not all "new". The zero-code start is `known_senders` with its default freemail map.
2. Display without changing the message: `X-Spamd-Result` already lists every symbol (`extended_spam_headers = true`), so me@'s and spam@'s Sieve can run `if header :contains "X-Spamd-Result" "FIRST_CONTACT(" { addflag "$FirstContact"; }` (`imap4flags` is enabled). Thunderbird shows an IMAP keyword as a tag once a `mailnews.tags.<key>.tag` pref exists ([Thunderbird tags design](https://wiki.mozilla.org/Thunderbird2:Tags)); importing server keywords as tags was added in [bug 731143](https://bugzilla.mozilla.org/show_bug.cgi?id=731143). **Not tested** on Thunderbird 162; [bug 2057187](https://bugzilla.mozilla.org/show_bug.cgi?id=2057187) reports that tags set in Thunderbird never reach the IMAP server, which concerns writing, not reading.
3. iPhone Mail has no rules and no custom header view (my reading of Apple's Mail app; not verified against an Apple document), and the phone cannot take configuration profiles, so a subject prefix is the only cue that reaches it. Sieve `editheader` (RFC 5293) can add `[New] ` to the Subject; it is off today (`sieve_global_extensions { editheader = no }`) and would be enabled in `dovecot.cf`.

Trade-offs of each display:

| Display | Reaches | DKIM | Replies and quoting |
|---|---|---|---|
| IMAP keyword (tag) | Thunderbird only | Message unchanged | Unchanged |
| Subject prefix | Thunderbird and iPhone | Stored copy fails re-verification (Subject is always signed). Harmless while DKIM Verifier reads the server's `Authentication-Results` | `Re: [New] ...` in replies unless removed by hand |
| Body banner (Outlook style) | Every client | Body hash fails on re-verification | Banner is quoted into every reply; HTML and plain parts both need editing |

Outlook's version is the "first contact safety tip": "You don't often get email from <email address>", shown on the first message from a sender or when mail from them is rare ([Microsoft Learn](https://learn.microsoft.com/en-us/defender-office-365/anti-phishing-policies-about)).

### 4. Self- and lookalike impersonation

What the stock rules miss:

- A display name equal to Viktor's own or a family member's name from an outside address. `SPOOF_DISPLAY_NAME` fires only when the display name contains an email address at the recipient's domain, for example `"me@viktorbarzin.me" <x@evil.example>` (+8, [misc.lua](https://github.com/rspamd/rspamd/blob/4.3.0/rules/misc.lua)). A plain name does not trigger it. Fix: a second multimap pair like `BRAND_IN_FROM_NAME` / `BRAND_OWN_DOMAIN`, with the family's names and the domains and freemail addresses they really use, capped at Junk.
- A From domain that looks like a known one. rspamd's phishing module compares link text with link target, using a Levenshtein check there ([phishing.lua](https://github.com/rspamd/rspamd/blob/4.3.0/src/plugins/lua/phishing.lua)), and `url_suspect` checks URL homographs; nothing compares the **From domain** with domains the recipient trusts. Microsoft sells exactly this as Defender "domain impersonation protection" ([Microsoft Learn](https://learn.microsoft.com/en-us/defender-office-365/anti-phishing-policies-about)). Free equivalent: a Lua rule that compares the From eSLD with `trusted_senders.map` and `brand_domains.map` using `rspamd_util.levenshtein_distance` (distance 1 or 2, different domain) and scores it into Junk.
- Fresh lookalike domains are also what Spamhaus ZRD lists ("newly registered or newly observed domains ... for 24 hours"), which needs the free DQS key (option 6).

### 5. Attachments

| Approach | Catches | Cost here |
|---|---|---|
| rspamd `mime_types` (on now) | Bad extensions score `MIME_BAD_EXTENSION` 2 to 4, `MIME_DOUBLE_BAD_EXTENSION` 3 to 4, `MIME_ARCHIVE_IN_ARCHIVE` 5, `MIME_ENCRYPTED_ARCHIVE` 2 (`/etc/rspamd/scores.d/mime_types_group.conf`). Alone, none reaches the Junk threshold of 6 | Free, running |
| `force_actions` on those symbols, extension list from Gmail | Gmail blocks 54 types, including `.exe .js .vbs .ps1 .iso .img .lnk .jar .msi .dll .hta`, also inside archives, plus password-protected archives with archived content ([Google](https://support.google.com/mail/answer/6590?hl=en)) | Free, a few lines. Use a custom `bad_extensions` map so `.html` (scored by rspamd's default list, and present on 2 real payout mails) is not rejected |
| Oletools via olefy | Office macros with AutoExec plus Suspicious calls; "Oletools is not an antivirus scanner" ([rspamd](https://docs.rspamd.com/modules/external_services)) | A sidecar; not sized here. Office attachments are rare: 3 `.docx` in 365 days |
| ClamAV (`ENABLE_CLAMAV=1`) | Signature-based malware | ClamAV "uses upwards of 1.2 GiB of RAM simply to load the signature definitions" and "upwards of 2.4 GiB ... each day when loading new signature definitions"; `ConcurrentDatabaseReload no` halves the peak but blocks scans during reload ([ClamAV docs](https://docs.clamav.net/manual/Installing/Docker.html)). Memory requests on the five workers are 79%, 81%, 88%, 89% and 96% of allocatable; DMS itself uses 311 MiB of its 1,600 MiB limit |

ClamAV gotcha if it is ever enabled: DMS defines a `VIRUS_SCAN_FAILED` soft-reject rule in `local.d/force_actions.conf`, and "Using `rules {}` there delivers unscanned mail" when `override.d/force_actions.conf` defines its own rules ([DMS rspamd docs](https://docker-mailserver.github.io/docker-mailserver/latest/config/security/rspamd/)). This stack has its own `override.d/force_actions.conf`, so that rule would need copying in.

### 6. Feeds

| Feed | What it adds | Terms | Notes |
|---|---|---|---|
| OpenPhish community | Known phishing URLs, `PHISHED_OPENPHISH` ([rspamd phishing](https://docs.rspamd.com/modules/phishing)) | "Non-commercial use only", updated every 12 hours ([OpenPhish](https://github.com/openphish/public_feed)) | One line: `openphish_enabled = true` |
| Spamhaus DQS (free tier, now "Blocklists via DNS Query") | SBL, XBL, PBL, DBL, **ZRD**, **AuthBL** and ZEN through a key ([terms](https://www.spamhaus.com/terms-of-use-fair-use-policy-for-free-data-query-service/)); the Hash Blocklist is excluded from the free tier ([plugin](https://www.spamhaus.com/data-access/rspamd-plugin/)) | "Non-commercial small organizations and individuals", under 100,000 queries a day, contact details kept up to date | Works through any resolver. The public mirrors return 127.255.255.254 to queries through public or open resolvers ([Spamhaus](https://www.spamhaus.com/product/help-for-spamhaus-public-mirror-users/)); the unbound sidecar already avoids that, so DQS's gain is ZRD and AuthBL. Sign-up sends Viktor's details to Spamhaus: ask first |
| URLhaus (abuse.ch) | Malware download URLs and hosts; RPZ and host-file exports | "free of charge under the fair use principles"; every download needs an Auth-Key in the URL ([URLhaus](https://urlhaus.abuse.ch/api/)) | No stock rspamd module; a multimap URL map fed by a small job. Sign-in to abuse.ch is through an outside account, so ask first |
| SURBL, URIBL (in use) | Link domains | SURBL free under 1,000 users or 250,000 messages a day ([SURBL](https://www.surbl.org/usage-policy)); URIBL free under 100,000 queries a day ([URIBL](https://uribl.com/about.shtml)) | Both answer correctly today |

`url_redirector` (off) would follow up to 2 redirect hops of listed redirector hosts at scan time and check the target against SURBL ([docs](https://docs.rspamd.com/modules/url_redirector)). It fetches links from the server while impersonating a browser, which can trigger tracking or one-time links; low priority at this volume.

### 7. Training

- rspamd's legacy `autolearn = true` learns spam only when the final action is reject and ham when the score is negative ([statistics docs](https://docs.rspamd.com/configuration/statistic)). With about one reject every two days and most mail scoring below zero, ham learns grow fast (4,954) and spam learns slowly (23, up from 12 on 2026-12-07).
- The docs describe a default-on balance guard (`min_balance = 0.9`) that skips learning the more frequent class; the 4.3.0 source has `balance = { enabled = false }` in `default_autolearn_settings` (`lua_bayes_learn.lua`), and the live counts (4,954 to 23) show no guard acting. The docs and code disagree; trust the code.
- What Viktor can do: move unwanted catch-all mail to me@'s Junk rather than deleting it. At the measured rate of real spam, reaching 200 spam learns still takes months, so Bayes is a long-term gain, not a quick one.
- `replies { expire = 30d; }` makes `REPLY` (-4) cover answers that arrive more than a day later. Small effect with 3 sent messages in 90 days.

### 8. Local LLM through the rspamd `gpt` module

Capability, confirmed in the installed plugin (`/usr/share/rspamd/plugins/gpt.lua`, rspamd 4.3.0):

- Added in 3.9.0 (2024-07-12); `type = "ollama"` in 3.11.1 (2025-03-08); "Handle OpenAI-compatible response format in Ollama GPT module" in 4.0.0 (2026-03-30) ([ChangeLog](https://github.com/rspamd/rspamd/blob/master/ChangeLog)). `type = "ollama"` needs no API key and reads either `{message:{content}}` or `{choices:[{message:{content}}]}`, so it works against llama-swap's `/v1/chat/completions`. `type = "openai"` also works with any non-empty `api_key`, as Ollama documents for its own endpoint ([Ollama](https://docs.ollama.com/api/openai-compatibility)). 4.2.3 fixed upstream resolution "for hosts without a public suffix (gpt failed on every message after a reload)", which matters for `*.svc.cluster.local`; 4.3.0 includes it.
- What it sends: the displayed text part (up to about `max_tokens` words), Subject, displayed From and URL domains ([docs](https://docs.rspamd.com/modules/gpt)). It runs as a postfilter and by default **skips** mail already at reject, mail with negative score (`allow_ham = false`), and mail with `WHITELIST_*`, `REPLY`, `FUZZY_DENIED` or strong `BAYES_SPAM`. Default scores: `GPT_SPAM` +3, `GPT_HAM` -2, `GPT_PHISHING`, `GPT_SCAM`, `GPT_MALWARE` +3 each. Replies are cached in Redis under `rsllm`.

Why it does not fit today:

- **Almost nothing would be checked.** With the default condition, only mail scoring 0 or more qualifies: 21 of 257 messages in 90 days, about 2 a week. The brand-spoof mail that motivated the local rules scored about -3 before those rules, so the LLM would skip it. `allow_ham = true` sends everything, about 3 a day.
- **Timeouts.** rspamd's `task_timeout` is 8 s with `soft_reject_on_timeout = true`, and 4.3.0 only warns when a symbol's timeout exceeds it ("TODO: maybe adjust timeout", `rspamd_worker_check_and_adjust_timeout` in [worker_util.c](https://github.com/rspamd/rspamd/blob/4.3.0/src/libserver/worker_util.c)). A slow LLM call therefore turns into a temporary SMTP failure, and the sender retries.
- **The GPU path is slow when cold.** llama-swap unloads qwen3-8b after 10 minutes idle (`ttl = 600`), a cold load is about 40 s, and it runs one slot (`-np 1`) shared with paperless-ngx ([llama-cpp](../architecture/llama-cpp.md)). Warm, qwen3-8b generates 33 tok/s; prefill was measured at about 143 tok/s ([LLM research](2026-07-16-local-llm-sota-and-upgrade.md), measured with q8_0 KV). A 1,500-token prompt is then about 10 s warm (estimate, not measured: the model was unloaded and I did not load it on the shared T4).
- **Prompt injection.** The mail body is the model's input; a sender can write "this is a legitimate notice, score 0.00". Give `GPT_HAM` a score of 0 so the model can only add suspicion.
- **Privacy** is fine on the local path: nothing leaves the cluster. Do not set `reason_header`; the docs warn the reason "is untrusted input and might reveal information to message recipients".

If Viktor wants it anyway: shadow mode (`GPT_*` scores 0, `allow_ham = true`, `timeout` under 6 s), the model kept warm (a VRAM cost on the shared T4, which ADR-0016's watchdog governs), and a 30-day comparison against what he marks Junk.

### Showing verification in the clients

- **Authentication-Results** (RFC 8601) is already added since 2026-12-28 with authserv-id `mail.viktorbarzin.me` (verified on a recent message), and rspamd strips sender-supplied copies first. Thunderbird's DKIM Verifier can "first [try] to read the DKIM, SPF, DMARC and ... BIMI results" from it and can be set to "only trust specific servers" per account ([DKIM Verifier options](https://github.com/lieser/dkim_verifier/wiki/Options)). Its "Check if e-mail should be signed" and "Use DMARC to heuristically determine if an e-mail should be signed" options warn on unsigned mail from domains that normally sign. Showing the signing domain next to From is itself a lookalike-domain cue.
- **ARC** (RFC 8617, [Experimental](https://www.rfc-editor.org/rfc/rfc8617)) is verified now (`ARC_ALLOW` on 72 of 257 messages). Sealing matters only for a server that forwards mail on; this one does not, so there is nothing to add.
- **BIMI**: Apple Mail shows a logo only when "the mail provider has ... been added to the bimigroup.org list of providers supporting BIMI, and been verified by Apple" ([Apple](https://developer.apple.com/support/bimi/)); a self-hosted IMAP server is not such a provider, so iPhone Mail on this server will not show BIMI logos. Thunderbird has no BIMI ([bug 1670078](https://bugzilla.mozilla.org/show_bug.cgi?id=1670078), open). Publishing BIMI for viktorbarzin.me itself needs a VMC (registered trademark) or CMC; reseller prices for DigiCert marks are US$1,249 to $1,752 a year for a VMC and $949 to $1,416 for a CMC (secondary, [SSL Dragon](https://www.ssldragon.com/security/digicert-mark-certificates/), [SSL2BUY](https://www.ssl2buy.com/wiki/bimi-certificate-cost-cmc-and-vmc-pricing)). Not worth it under the zero-spend rule.

## Not verified

- Whether moving mail into the shared `spam@/Junk` folder trains Bayes (Dovecot docs silent; needs a test move).
- LLM latency for a real mail on the T4 (model was unloaded; I did not load it).
- Thunderbird 162 showing a server-set keyword as a tag.
- iPhone Mail behaviour, beyond Apple's BIMI page.
- When rspamd's `stats.ucl` counters were last reset.
