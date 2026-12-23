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

## Decisions (Viktor, 2026-12-22)

| decision | choice |
|---|---|
| what is forwarded | every text, not only ones that look like a code. iMessages trigger the same automation, so they arrive too |
| who may read | any task of Viktor's, unattended agents included: his own sessions and the main claude-agent-service pod, whose Vault token reads `secret/*`. Not `claude-agent-restricted`, which holds none of his rights by design |
| untrusted words | anyone can text him, so `sms wait` prints the code and sender only; `sms recent` prints the words under a header naming them as data |
| retention | ntfy's default 12h, a server-wide setting |
| alerts | none: no push to Viktor per text, no alert on a quiet topic (he gets few texts) |
| token file | no copy is kept: a reinstall reruns the script, which signs a fresh one |

## Pieces

| piece | where |
|---|---|
| ntfy users | `sms-phone`: write-only on `sms`. `sms-reader`: read-only on `sms`. Created with `ntfy user add` and `ntfy access` in the pod, like `fixer`; they live in ntfy's Postgres tables, not in Terraform. |
| tokens | Vault `secret/sms-forward`: `phone_token`, `reader_token`, `topic`, `url`. |
| shortcut | `scripts/sms-forward-shortcut.py` builds it with the phone token baked in, signs it on the Mac (`shortcuts sign` is macOS-only) and has the Mac serve it on the home LAN for 20 minutes at a random path. It is never published, because it holds the token. iOS names it after the file: `SMS-to-lab`. |
| reader | `homelab sms wait [--from X] [--timeout 3m] [--lookback 2m]` prints the code, then the sender. `homelab sms recent [--since 1h]` lists texts with their words. Source `cli/cmd_sms.go`; claude-agent-service gets it through the `infra-cli` image it copies. |

The shortcut puts the token in the URL and the sender in the only header because of two format limits found in book-search (`tools/build_shortcut.py`): a variable inside a text string arrives empty, and only the first header's variable resolves.

## Setup on the phone (once)

Tested on the iOS 26.5 simulator on 2026-12-23.

1. On the devvm: `scripts/sms-forward-shortcut.py --mac viktorbarzin@<mac-lan-ip>`. Take the Mac's address from the site router's DHCP leases. The script signs the shortcut and the Mac serves it on the LAN for 20 minutes, at the URL it prints.
2. On the phone, on the same Wi-Fi: open the URL in Safari, tap Download, then Files > Downloads > `SMS-to-lab`, then Add Shortcut. If Shortcuts does not come to the front, open it: the Add Shortcut screen waits there.
3. Run `SMS-to-lab` once by hand from the Library and tap **Allow** on "Allow SMS-to-lab to connect to ntfy.viktorbarzin.me?". An automation cannot answer that prompt. The run posts an empty message, which shows as `triggered`.
4. Automation > New Automation > Message. Leave Sender as Any Sender. Message Contains > type one space > Done. Next stays disabled while both conditions are empty; a space matches nearly every text.
5. Run Immediately, then Next, then tap `SMS-to-lab` in the list. That saves the automation; there is no action to add.

iOS cannot install an automation from a file, so steps 3 to 5 are manual.

## Checks

- `homelab sms recent --since 12h` shows what reached ntfy.
- Nothing arrives: open the automation on the phone and confirm Run Immediately is on; run `SMS-to-lab` by hand from the Shortcuts app, which posts `triggered`.
- Every proxied host answers 403 `server: cloudflare` from home: CrowdSec has banned the home IP (`cscli decisions list -i <ip>` in the crowdsec LAPI pod). The phone's posts are then refused at Cloudflare and never reach the cluster logs. infra#321 tracks CalDAV sync causing this.
- 403 from ntfy: the token was revoked or rotated. `ntfy token list sms-phone` in the pod; rotate by adding a token, updating Vault, then rerunning the script and reinstalling.
