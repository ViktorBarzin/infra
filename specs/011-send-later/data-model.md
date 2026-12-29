# Data model: Send later on the server

All state is in me@'s mailbox. The service keeps nothing else.

## Scheduled message (folder `Send Later`)

| Field | Where it lives | Rule |
|---|---|---|
| Send time | Start of Subject | Grammar in contracts/subject-grammar.md (`time.*`, `zone.*`) |
| Rest of subject | Subject after the time | Kept as written; becomes the sent Subject (`send.strips-time`) |
| Recipients | To, Cc, Bcc headers | All receive it; Bcc header removed from what goes over SMTP and kept on the Sent copy (`send.hides-bcc`) |
| Seen by service | IMAP keyword `$SendLaterSeen` | Set on the rewritten copy; a seen message is not re-resolved (`rewrite.exact-time`) |
| Sending | IMAP keyword `$SendLaterSending` | Set just before SMTP (`send.at-most-once`) |
| Too large | IMAP keyword `$SendLaterTooLarge` | Set on a message over 25 MiB (RFC822.SIZE), which the service never fetches: the server moves it to Failed with this keyword in place of the header, and the reason reads `too large, over 25 MiB` |

## Failed message (folder `Send Later/Failed`)

| Field | Where it lives | Rule |
|---|---|---|
| Reason | Header `X-Send-Later-Error` | One of: `no time`, `unreadable time`, `missing zone`, `missing or unknown zone`, `unknown zone`, `ambiguous zone`, `more than 60 minutes late`, `too large, over 25 MiB` (as the `$SendLaterTooLarge` keyword, not the header), `refused: <server reply>`, `refused: no recipients`, `interrupted send, check Sent`, `sent, but filing in Sent failed`, `sent, but refused for: <server reply>`. A reason starting with `sent, but` means the mail already went out: do not move it back |
| Content | Unchanged otherwise | `fail.moves-to-failed` |

## States

```text
 moved in ──▶ NEW ──parse ok──▶ SCHEDULED ($SendLaterSeen, exact subject)
               │                     │ due (≤60 min late)
               │ parse error         ▼
               │                 SENDING ($SendLaterSending) ──accepted──▶ Sent copy, original deleted
               ▼                     │ refused / >60 min late / found after restart
             FAILED ◀────────────────┘
               │ Viktor fixes subject, moves back (no keywords)
               └──────────▶ NEW
```
