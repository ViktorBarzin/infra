# Contract: viber-relay HTTP API

Base `http://192.168.1.230:<port>`. Every call carries `Authorization: Bearer <token>`. JSON in and out, UTF-8.

| Call | Answer |
|---|---|
| any, bad or missing token | 401 `{"error":"unauthorized"}`, nothing else runs (api.token-required) |
| any, Viber starting | 202 `{"state":"starting"}`; the client retries every 2 s for up to 90 s |
| any, untested Viber | 409 `{"error":"untested_version","version":"29.10.0"}` (build.version-check) |
| any, not linked | 409 `{"error":"not_linked"}` or `{"error":"logged_out"}` |
| `GET /status` | `{"viber":"closed"\|"starting"\|"ready","link":"linked"\|"qr"\|"no_qr"\|"logged_out","version":"29.9.2"}` |
| `GET /chats?search=q` | `[{"chat_id":12,"name":"Notes","last":1766312083000,"kind":"1:1"\|"group"\|"notes"}]`, newest first. `notes` is Viber's built-in "My Notes" chat (chats.my-notes) |
| `GET /messages?chat_id=12&limit=20` | `[{"id":482,"ts":1766312083000,"sender":"me","dir":"out","kind":"text","text":"...","forwarded":true,"media":null}]`, oldest first |
| `GET /media/482` | the file bytes, `Content-Disposition` with its name; 404 when not downloaded |
| `POST /send` (multipart: `chat_id`, `text`, optional `file`) | `{"result":"sent","event_id":483}`, `{"result":"wrong_chat"}`, `{"result":"not_confirmed"}`, `{"result":"refused","reason":"groups need the draft check"}`, `{"result":"screen_busy","reason":"<lock script output>"}` (v0.1.2, when `screen_lock` reports the screen busy; nothing typed) |
| `GET /link` | `{"link":"linked"}`, `{"link":"qr","payload":"viber://auth?..."}`, or `{"link":"no_qr"}` with `GET /link/window.png` for the picture |

`media` when present: `{"kind":"photo","downloaded":true,"name":"IMG_1.jpg","duration":0}`.

The relay never returns the key, phone numbers or file paths on the VM.
