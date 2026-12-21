# Data model: Viber messaging

The helper owns no data. Reads query a copy of Viber's store taken at each call; sends go through Viber's window.

## Account (CLI map, `cli/message_viber.go`)

| Field | Example | Rule |
|---|---|---|
| OS user | `wizard` | key of the map |
| namespace | `viber` | the user must hold `pods/exec` there |
| pod | `viber-viktor-0` | StatefulSet pod, stable name |
| time zone | `Europe/London` | used for printed times |

Pod state: `asleep` (0 replicas) → `waking` → `awake` → `asleep` after 30 idle minutes.

Link state: `starting` → `qr` → `linked`; `linked` → `logged_out` when the phone removes the device; `qr` → `no_qr` when Viber shows anything else.

## Store tables used (Viber's schema)

- `ChatInfo(ChatID, Name, TimeStamp)`: a chat. `Name` is empty for 1:1 chats.
- `ChatRelation(ChatID, ContactID)`: members.
- `Contact(ContactID, Name, ClientName)`: people. `Number` is never printed.
- `Events(EventID, TimeStamp, Direction, ChatID, ContactID, MessageType, Body, PayloadPath, Duration, Info)`: messages.

## Reader output (JSON lines, pod → CLI)

`chats`: `{"chat_id":12,"name":"Notes","last":1766312083000}`

`read`: `{"id":482,"ts":1766312083000,"chat":"Notes","sender":"me","dir":"out","kind":"text","text":"...","forwarded":true,"media":null}`

`media` when present: `{"kind":"photo","path":"/data/.ViberPC/<n>/...","downloaded":true,"name":"IMG_1.jpg","duration":0}`. `path` is a path inside the pod; the CLI copies the file out.

`send` (stdin: JSON `{"chat_id":12,"text":"..."}`): `{"result":"sent","event_id":483}` or `{"result":"wrong_chat","open":"<title>"}` or `{"result":"not_confirmed"}`.

`status`: `{"newest_event":482,"state":"qr","qr":"viber://auth?..."}`, `{"state":"linked"}`, `{"state":"no_qr","screenshot":"/run/viber/screen.png"}` or `{"state":"starting"}`.

## Validation

- `--limit` is 1 to 500 (read.last-n-oldest-first).
- A chat name matches case-insensitively; an exact match wins; two or more partial matches are an error (read.chat-by-name, read.ambiguous-chat).
