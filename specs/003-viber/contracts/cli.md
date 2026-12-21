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
| still starting after 60 s | 1 | `Viber is starting` |
| store will not open | 1 | `cannot open the Viber message store` |
| no account for user | 1 | `no Viber account for <user>` |
| `--limit` < 1 or > 500 | 2 | `--limit must be 1..500` |

Media files: `~/.local/share/homelab/viber/<chat>/<event id>.<ext>`, folders 700, files 600.

## link

```
homelab message link --via viber
```

Prints the QR code (UTF-8 blocks) and `saved: ~/.local/share/homelab/viber/qr.png`. Polls every 3 s for up to 10 minutes. Prints a new code when the payload changes. Ends with `linked` (exit 0), `already linked` (exit 0), `no QR code on screen; screenshot: <path>` (exit 1) or `timed out` (exit 1).

## send, contacts

Exit 2, `Viber is read-only`.
