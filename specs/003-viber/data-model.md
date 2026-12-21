# Data model: Viber messaging

The relay owns no data. Reads query a copy of Viber's store taken at each call; sends go through Viber's window.

## Account (CLI map, `cli/message_viber.go`)

| Field | Example | Rule |
|---|---|---|
| OS user | `wizard` | key of the map |
| host | `192.168.1.230` | VM 300 |
| port | `8765` | one per account |
| token | Vault `secret/viber/viktor` key `token` | the caller must be able to read it |
| time zone | `Europe/London` | used for printed times |

Viber state: `closed` → `starting` → `ready` → `closed` after 30 idle minutes.

Link state: `qr` → `linked`; `linked` → `logged_out` when the phone removes the device; `no_qr` when Viber shows anything else.

## Relay config (`%LOCALAPPDATA%\viber-relay\config.json`, written by deploy)

`{"port":8765,"token_sha256":"<hex>","time_zone":"Europe/London","tested_versions":["29.9.2"]}`

## Store tables used (Viber's schema)

- `ChatInfo(ChatID, Name, TimeStamp)`: a chat. `Name` is empty for 1:1 chats.
- `ChatRelation(ChatID, ContactID)`: members.
- `Contact(ContactID, Name, ClientName, Number)`: people. `Number` is used only to open a 1:1 chat and is never returned.
- `Events(EventID, TimeStamp, Direction, ChatID, ContactID, MessageType, Body, PayloadPath, Duration, Info)`: messages.
- Draft location: found in the spike (R12).

## Validation

- `--limit` is 1 to 500 (read.last-n-oldest-first).
- A chat name matches case-insensitively; an exact match wins; two or more partial matches are an error (read.chat-by-name, read.ambiguous-chat). Send needs an exact match (send.exact-chat).
- A file is at most 200 MB and must exist on the devvm (send.text-and-files).
