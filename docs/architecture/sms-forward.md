# SMS forward

Agents read the texts that arrive on Viktor's iPhone, so they can finish a login that sends its 2FA code by SMS without him reading it off the phone.

## Flow

```
iPhone: Shortcuts automation "When I get a message" (Run Immediately)
   -> runs shortcut "SMS to lab" with the message as input
   -> POST https://ntfy.viktorbarzin.me/sms?auth=<phone token>
        header X-Title: sender, body: the text
ntfy (stacks/ntfy): topic sms, message cache in Postgres, 12h
   -> homelab sms wait | recent   (reader token from Vault)
```

Scope is **every** text, by Viktor's choice on 2026-12-22, not only texts that look like a code. iMessages trigger the same automation, so they arrive too.

## Pieces

| piece | where |
|---|---|
| ntfy users | `sms-phone`: write-only on `sms`. `sms-reader`: read-only on `sms`. Created with `ntfy user add` and `ntfy access` in the pod, like `fixer`; they live in ntfy's Postgres tables, not in Terraform. |
| tokens | Vault `secret/sms-forward`: `phone_token`, `reader_token`, `topic`, `url`. |
| shortcut | `scripts/sms-forward-shortcut.py` builds it with the phone token baked in, signs it on the Mac (`shortcuts sign` is macOS-only) and saves it to iCloud Drive as `SMS to lab.shortcut`. It is never served from a URL, because it holds the token. |
| reader | `homelab sms wait [--from X] [--timeout 3m] [--lookback 2m]` prints the code on line 1. `homelab sms recent [--since 1h]` lists texts. Source `cli/cmd_sms.go`. |

The shortcut puts the token in the URL and the sender in the only header because of two format limits found in book-search (`tools/build_shortcut.py`): a variable inside a text string arrives empty, and only the first header's variable resolves.

## Setup on the phone (once)

1. Open `SMS to lab.shortcut` from Files > iCloud Drive, then tap Add Shortcut.
2. Shortcuts > Automation > + > Message. Leave Sender and Message Contains as they are, choose Run Immediately, then Next.
3. Add the action Run Shortcut, pick `SMS to lab`, and set its input to Shortcut Input. Done.

iOS cannot install an automation from a file, so step 2 and 3 are manual.

## Checks

- `homelab sms recent --since 12h` shows what reached ntfy.
- Nothing arrives: open the automation on the phone and confirm Run Immediately is on; run `SMS to lab` by hand from the Shortcuts app, which posts its input text.
- 403 from ntfy: the token was revoked or rotated. `ntfy token list sms-phone` in the pod; rotate by adding a token, updating Vault, then rerunning the script and reinstalling.
