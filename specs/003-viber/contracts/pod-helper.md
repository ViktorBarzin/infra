# Contract: pod ↔ CLI

The CLI talks to the pod only through `kubectl exec -n <ns> <pod> -c viber -- viber-helper <subcommand>`. Everything below is fixed; the image, the stack and the CLI build against it.

## Names (account `viktor`)

| Thing | Value |
|---|---|
| Namespace | `viber` |
| StatefulSet / pod | `viber-viktor` / `viber-viktor-0` |
| Container | `viber` |
| Labels | `app=viber`, `viber-account=viktor` |
| ServiceAccount | `viber-viktor` |
| Role / RoleBinding | `viber-viktor-self`: `get, patch` on `statefulsets` and `statefulsets/scale`, `resourceNames = ["viber-viktor"]` |
| Volume claim template | `data`, 5 Gi, `proxmox-lvm-encrypted`, mounted at `/data` |

## Environment in the container

| Variable | Value |
|---|---|
| `HOME` | `/data` |
| `TZ` | account time zone (`Europe/London`) |
| `VIBER_DEB_URL` | `https://download.cdn.viber.com/cdn/desktop/Linux/viber.deb` |
| `VIBER_DEB_SHA256` | `74024c7f1becba6f0d838641eb94289b3cdc4e840b4cb583a6f4ec5e95825bcb` |
| `VIBER_VERSION` | `29.7.0.15` |
| `VIBER_STATEFULSET` | `viber-viktor` |
| `POD_NAMESPACE` | downward API `metadata.namespace` |
| `VIBER_IDLE_MINUTES` | `30` |

## Paths

| Path | What | Medium |
|---|---|---|
| `/data/.ViberPC/<number>/viber.db` | Viber's store; its presence means linked | encrypted PVC |
| `/data/viber-pkg/<version>/` | unpacked `.deb` (`dpkg -x`), Viber at `opt/viber/Viber` | encrypted PVC |
| `/run/viber/key` | captured `PRAGMA hexkey` buffer, mode 600 | emptyDir Memory |
| `/run/viber/last-call` | mtime = last helper call | emptyDir Memory |
| `/run/viber/send.lock` | `flock` for sends | emptyDir Memory |
| `/run/viber/tmp/` | per-call store copy, deleted after the call | emptyDir Memory |

## `viber-helper` subcommands

Every subcommand touches `/run/viber/last-call` first. JSON output is one object per line (UTF-8, `ensure_ascii=False`). Errors print one line `{"error":"<code>","message":"<text>", ...}` on stdout and exit 1. Error codes: `starting`, `not_linked`, `logged_out`, `store_unavailable`, `no_chat`, `ambiguous`, `wrong_chat`, `not_confirmed`, `not_downloaded`, `bad_request`. No output ever contains the key or a phone number.

| Subcommand | stdout |
|---|---|
| `status` | `{"state":"starting"}`, `{"state":"qr","qr":"viber://auth?...","qr_utf8":"<qrencode -t UTF8>"}`, `{"state":"no_qr"}`, `{"state":"linked","newest_event":482}`, `{"state":"logged_out"}` |
| `qr-png` | PNG bytes of the current QR payload, re-rendered with `qrencode` |
| `screenshot` | PNG bytes of the whole virtual screen |
| `chats [--search q]` | one `{"chat_id":12,"name":"Notes","last":1766312083000}` per chat, newest activity first |
| `resolve --name X [--exact]` | `{"chat_id":12,"name":"Notes"}`; or error `no_chat` / `ambiguous` with `"candidates":["..."]` (no match: all names newest first; ambiguous: the matches). Matching: case-insensitive; exact name wins; without `--exact` a unique substring match is accepted. |
| `read --chat-id N --limit L` | the last L messages, oldest first, one per line: `{"id":482,"ts":1766312083000,"sender":"me","dir":"out","kind":"text","text":"...","forwarded":false,"media":null}`. `kind`: text, photo, video, sticker, link, contact, voice, file, deleted, `type<N>`. `media`: `{"kind":"photo","downloaded":true,"name":"IMG_1.jpg","ext":"jpg","duration":0}` |
| `media --event-id N` | raw bytes of that event's downloaded file; error `not_downloaded` otherwise. Only files under `/data/.ViberPC/` are served. |
| `send` | stdin `{"chat_id":12,"text":"..."}`; stdout `{"result":"sent","event_id":483}`; errors `wrong_chat` (with `"open":"<title>"`), `not_confirmed` |

`L` is 1..500. A 1:1 chat's name is its contact's `Name`, else `ClientName`. A sender is `me` when `Direction = 1`.
