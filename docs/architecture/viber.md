# Viber

A Claude session on the devvm can read and send Viber messages as an account owner. It runs `homelab message read|send|contacts|link --via viber`. Viber has no free API for a personal account, so the owner's messages are reached by driving one linked Viber Desktop client. That client runs on a Windows machine, not in the cluster: a small compiled service, the **relay**, reads the encrypted store and sends by opening the chat and typing, then confirms the result in the store.

The behaviour is specified in `specs/003-viber/spec.md`; the requirement IDs below come from that file. The CLI↔relay seam is `specs/003-viber/contracts/relay-api.md`. Why the relay runs on Windows and how the store key is caught: ADR-0053 (ADR-0052 is its superseded Linux predecessor).

| Part | Where |
|---|---|
| CLI verbs | `cli/message_viber.go` (an HTTP client of the relay) |
| The relay, `viber-store`, `hook.js`, the deployer | repo `ViktorBarzin/viber-relay` (mirror `forgejo viktor/viber-relay`) |
| Account map (OS user → relay host, Vault token, time zone) | `cli/message_viber.go` |
| Per-account token | Vault `secret/viber/<account>` (the relay keeps only its sha256) |

Today one account: `wizard` → `192.168.1.230:8765` (VM 300), token `secret/viber/viktor`, `Europe/London`. A second account (emo) is a second relay on its own Windows user with its own token; emo's number is Viber-side blocked from new-device links for now, so that migration is deferred.

## How it works

```
devvm: homelab message ... --via viber
   |  HTTP + bearer token (from Vault), JSON
   v
viber-relay  (Windows service, runs as the account's user, VM 300)
   ├─ frida-inject + hook.js   → store key, deterministic (see below)
   ├─ viber-store.exe (Qt)     → read a copy of the encrypted store
   └─ Viber Desktop window     → send: open chat by number, paste, Enter, confirm
```

The relay serves `http://<host>:<port>` behind a bearer token (`api.token-required`). It never returns the store key, phone numbers or VM file paths. Endpoints: `GET /status`, `GET /chats`, `GET /messages`, `GET /media/<id>`, `POST /send`, `GET /link` (full table in the contract).

### Catching the store key (deterministic)

Viber opens its SEE-encrypted SQLite store by running `PRAGMA hexkey='<64 hex>'`. On Windows that call goes through Qt's `QSqlQuery::exec(const QString&)`, which `Qt6Sql.dll` exports. The relay launches Viber under `frida-inject` with `hook.js`, which reads the SQL argument and prints the key on stdout; the relay reads it into memory. The key stays in the relay's RAM — never a disk file, log, Vault or the repo (`key.stays-in-app`). It is stable across Viber restarts, so the relay captures once per process life and later reads need only a store copy, not a running Viber.

Scanning process memory for the `PRAGMA hexkey` string was tried first and was unreliable (the string is transient); the Qt hook replaced it. `Accounts.DeviceKey` in Viber's plain `config.db` is **not** the key — the DB key is hardware-derived (`DbKeyFingerprints` shows `{hw, key, version:v3}`).

### Reading

Stock SQLCipher cannot open the store. The relay opens a copy through Viber's own Qt SQLite plugin (`viber-store.exe`, which loads Viber's `qsqlite.dll`). Each read copies `viber.db` and its `-wal` to a temp dir (not `-shm`: SQLite byte-range-locks it and rebuilds it), retrying on a lock, queries the copy and deletes it. Reads never write the live store and never mark a message read (`read.no-writes`). A 1:1 chat's name is the other party, not the owner: `ContactID` 1 (the owner) is in every relation, so it is excluded, and the owner's own label (`Contact.Name`) wins over the profile name (`ClientName`). Viber's directional-isolate characters are stripped from names.

### Sending

Viber has no free send API, so the relay drives the window (`send.opens-by-number`, `send.draft-check`):

1. Start Viber if closed, and wait until it has run ~20 s — a `viber://` link in Viber's first seconds is dropped.
2. Open the 1:1 chat with `viber://chat?number=<bare digits>` (a `+`/`%2B` opens nothing).
3. Bring Viber to the front and **refuse to type unless it is frontmost**, checked before the paste and again before Enter — without this the text lands in whatever window has focus.
4. Paste the text (and attach `--file` via the clipboard) and press Enter.
5. Confirm in the store: a new outbound row with the same body in the intended chat within 30 s → `sent` with its event id; a body in a different chat → `wrong_chat`; nothing → `not_confirmed`.

**Groups are refused**: the store has no draft columns, so there is no safe way to prove the right group is open before sending. 1:1 only.

The relay needs an active, unlocked input desktop for the keystrokes. Auto sign-in (an LSA `DefaultPassword` secret + Winlogon `AutoAdminLogon`) logs the account into the console after a reboot; `tscon <id> /dest:console` reconnects a detached session.

### Lifecycle

Viber starts on demand and is quit after 30 idle minutes (`sleep.small-when-closed`); killing the frida-inject that launched it quits Viber. The relay process stays up (a `serve` scheduled task, `ONLOGON`, highest privileges). A verb on a closed Viber gets HTTP 202 `starting`; the CLI prints `waking Viber` and retries every 2 s up to 90 s. `POST /send` blocks ~55 s (settle + open + confirm), so the CLI send uses a 120 s timeout.

### Version check

The relay refuses a Viber build not in `tested_versions` (config), returning 409 `untested_version` (`build.version-check`). Viber self-updates; bump the tested list after checking a new build reads and sends.

## Operating it

| Task | Command |
|---|---|
| Read a chat | `homelab message read --via viber --to "<chat>" [--limit N]` |
| List chats | `homelab message contacts --via viber [--search q]` |
| Send text/file | `homelab message send --via viber --to "<exact chat name>" "<text>" [--file <path>]` |
| Link the account | `homelab message link --via viber` |
| Relay status | `python deploy/deploy.py status` (in the viber-relay repo), or `curl -H "Authorization: Bearer $(vault kv get -field=token secret/viber/viktor)" http://192.168.1.230:8765/status` |

### Deploy / update the relay

In the `viber-relay` repo, `python deploy/deploy.py`:
- `setup` — first time: push the release, write config (port, token sha256, time zone, tested versions), add the URL ACL and firewall rule, install auto sign-in and the serve task; the VM pulls the 100 MB `frida-inject.exe` from the devvm over HTTP.
- `update` — push the latest release build and restart serve.
- `status` — curl the relay.

A `vX.Y.Z` tag builds the release zip (relay + `viber-store` + `hook.js` + a pinned, checksum-verified `frida-inject.exe`) and publishes a GitHub release.

### Link the first time / re-link

`homelab message link --via viber` returns `already linked`, or a QR payload it renders in the terminal and saves as `qr.png`, or `no_qr` with a screenshot (`/link/window.png`) to scan. It polls up to 10 minutes and never presses a button in Viber. When the phone removes the device, reads fail `logged_out`; re-link the same way.

## Security

The token value lives in Vault (`secret/viber/<account>`); the relay keeps only its sha256 and refuses any other bearer (401). The store key never leaves the relay's memory. The relay binds the LAN; any host with the token can call it.
