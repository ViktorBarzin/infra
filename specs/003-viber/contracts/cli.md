# Contract: `homelab message ... --via viber`

## read

```
homelab message read --via viber --to "<chat>" [--limit N]
```

stdout, one line per message, oldest first:

```
2026-12-21 14:02  me: Напомняне за срещата
2026-12-21 14:05  Anna [fwd]: Снимки от разходката
2026-12-21 14:06  Anna: [photo] /home/wizard/.local/share/homelab/viber/Family/482.jpg
2026-12-21 14:07  Ivan: [voice 0:12 not downloaded]
2026-12-21 14:08  Ivan: [deleted]
```

| Case | Exit | stderr |
|---|---|---|
| ok | 0 | - |
| no chat matches | 1 | `no Viber chat named "<x>"; chats:` + names, newest first |
| several partial matches | 1 | `"<x>" matches several chats:` + names |
| not linked | 1 | `Viber is not linked; run homelab message link --via viber` |
| logged out | 1 | `Viber is logged out; run homelab message link --via viber` |
| still starting after 90 s | 1 | `Viber is starting` |
| untested Viber | 1 | `Viber <version> is not tested with this app` |
| relay does not answer in 10 s | 1 | `the Viber app on the VM does not answer` |
| store will not open | 1 | `cannot open the Viber message store` |
| no account for user | 1 | `no Viber account for <user>` |
| `--limit` < 1 or > 500 | 2 | `--limit must be 1..500` |

Media files: `~/.local/share/homelab/viber/<chat>/<event id>.<ext>`, folders 700, files 600.

## link

```
homelab message link --via viber
```

Prints the QR code (UTF-8 blocks) and `saved: ~/.local/share/homelab/viber/qr.png`. Polls every 3 s for up to 10 minutes. Prints a new code when the payload changes. Ends with `linked` (exit 0), `already linked` (exit 0), `no QR code on screen; picture: <path>` (exit 1) or `timed out` (exit 1).

## send

```
homelab message send --via viber --to "<exact chat name>" "<text>" [--file <path>] [--dry-run]
```

Sends at once, no prompt. Prints `sent to <chat>` (exit 0). `--dry-run` prints `to: <chat>` and the text and sends nothing. Errors, exit 1: `no chat named exactly "<x>"; close matches:` + names; `the typed text landed in another chat; nothing sent`; `not confirmed within 30 s; it may still have been sent: read the chat before sending again`; `group sends need the draft check, which this Viber does not support`; `Viber cannot open My Notes for a send (it has no number); nothing sent` (send.my-notes, before any relay call); `the Windows screen is busy (<who>); nothing sent, try again in a few minutes`; `file too large (max 200 MB)`; `no such file: <path>`. Every attempt appends a line with `via: viber` and the file name to the message audit log.

## draft

```
homelab message draft --via viber "<text>"
```

Sends nothing and calls no relay. Prints `link: viber://forward?text=<encoded text>`, the link's QR code (UTF-8 blocks), `saved: ~/.local/share/homelab/viber/draft-<sha8>.png` and one line telling the owner to open it on the phone, pick the chat, edit and send (exit 0). A text too long for a QR code prints the link and `too long for a QR code (<n> bytes); open the link on the phone` (exit 0). Errors, exit 1: `draft takes only text: ...` for `--to` or `--file`; `draft requires message text` for no text; `message draft is only for Viber` for another `--via`.

## contacts

```
homelab message contacts --via viber [--search q]
```

One chat name per line, newest activity first.

## Waking

Any verb while Viber is closed prints `waking Viber` to stderr, then waits up to 90 s for Viber to settle. On timeout: `Viber is starting`, exit 1.
