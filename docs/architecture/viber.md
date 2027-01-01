# Viber

A Claude session on the devvm can read and send Viber messages as an account owner. It runs `homelab message read|send|contacts|link --via viber`. Viber has no free API for a personal account, so the owner's messages are reached by driving one linked Viber Desktop client. That client runs on a Windows machine, not in the cluster: a small compiled service, the **relay**, reads the encrypted store and sends by opening the chat and typing, then confirms the result in the store.

The behaviour is specified in `specs/003-viber/spec.md`; the requirement IDs below come from that file. The CLI↔relay seam is `specs/003-viber/contracts/relay-api.md`. Why the relay runs on Windows and how the store key is caught: ADR-0053 (ADR-0052 is its superseded Linux predecessor).

| Part | Where |
|---|---|
| CLI verbs | `cli/message_viber.go` (an HTTP client of the relay) |
| The relay, `viber-store`, `hook.js` | repo `viber-relay`: **canonical on Forgejo `viktor/viber-relay`**, push-mirrored to GitHub `ViktorBarzin/viber-relay` |
| The deployer | `scripts/viber-relay-deploy.py` (this repo) |
| Account map (OS user → relay host, Vault token, time zone) | `cli/message_viber.go` |
| Per-account token | Vault `secret/viber/<account>` (the relay keeps only its sha256) |

The `viber-relay` repo is **canonical on Forgejo** and push-mirrors to GitHub (`sync_on_commit`, 8 h fallback), where GitHub Actions runs the Windows build (net48 + Qt 6 on `windows-latest`) and publishes the release zip. The build stays on GitHub because the cluster CI (Woodpecker) is Linux-only and cannot build the Windows relay (ADR-0002). The deployer that configures the VM is infra-side (`scripts/viber-relay-deploy.py`): it carries this homelab's hosts, Proxmox node and Vault paths, which do not belong in a generic, published bridge repo.

The relays run on the shared Windows machine at `192.168.1.230`: VM 301 (Windows Server) since 2026-12-29, when Viber moved there from VM 300 with its stores (`docs/runbooks/vm300-restore.md`, "Move Viber to a new Windows"). First account: `wizard` → `192.168.1.230:8765`, token `secret/viber/viktor`, `Europe/London`. Second account: `emo` → `192.168.1.230:8766` (Windows user `Emo`), token `secret/emo/viber` (his own Vault tree, which his OIDC identity reads), `Europe/Sofia`, relay in `C:\ProgramData\emo-viber\relay`, scheduled task `viber-relay-emo`. Linked 2026-12-22. Reads and sends: a send takes the screen lock of the account's session (`docs/architecture/t3-windows.md`, "The screen"). Windows auto sign-in covers `wizard` alone. emo is signed in on demand: when his relay refuses the connection, `homelab message` signs him in and retries, and the machine signs him out after 4 idle hours (`docs/architecture/t3-windows.md`, "Emo's session on demand"). The first read after a boot can take 2 to 4 minutes while both relays capture their keys at once. Chat names can repeat (emo has two chats named "Viki"); the CLI then refuses and lists them, and the relay API takes a `chat_id`. Viber Desktop holds only the history the phone syncs to it; without a history sync it stores only messages that arrive after the link. emo's history synced on 2026-12-23 (263 chats, store 0.6 MB to 17 MB in about 30 s). His first sync, started at the link, had failed, most likely because the relay was quitting his Viber every minute until v0.1.1. Desktop Viber then shows "Syncing history error" with **Retry**: Retry, then **Sync**, then the owner approves on the phone, which keeps Viber open. On 2026-12-23 the first retry failed in about a minute, and the second went through.

Accounts share the VM, so each relay sees and stops only the Viber and `frida-inject` processes in its own Windows session (relay v0.1.1), and the deployer stops only the account's own processes, uses the account's own task and firewall-rule name, and gives auto sign-in and the console only to the account marked `console`. Never relink or log out an account to fix a fault: killing or restarting Viber keeps the link; a new link counts against Viber's activation limit, which blocked emo's number for two days in 2026-12.

## How it works

A Claude session calls the relay over HTTP; the relay drives one linked Viber Desktop to read the store and send. Rendered diagrams: <https://pages.viktorbarzin.me/wizard/2026-12-21-viber.html>.

```excalidraw
[
  {"type": "rectangle", "id": "zone", "x": -20, "y": 0, "width": 700, "height": 320, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": -8, "y": 8, "text": "Home LAN", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "cli", "x": 0, "y": 120, "width": 220, "height": 95, "backgroundColor": "#d0bfff", "label": {"text": "devvm\nhomelab message\n--via viber", "fontSize": 15}},
  {"type": "rectangle", "id": "relay", "x": 330, "y": 50, "width": 330, "height": 245, "backgroundColor": "#b2f2bb"},
  {"type": "text", "x": 346, "y": 60, "text": "viber-relay  (Windows, VM 301)", "fontSize": 15, "strokeColor": "#2b8a3e"},
  {"type": "rectangle", "id": "key", "x": 350, "y": 92, "width": 290, "height": 48, "backgroundColor": "#d3f9d8", "label": {"text": "frida + hook.js  →  store key", "fontSize": 14}},
  {"type": "rectangle", "id": "read", "x": 350, "y": 150, "width": 290, "height": 48, "backgroundColor": "#d3f9d8", "label": {"text": "viber-store.exe  →  read store", "fontSize": 14}},
  {"type": "rectangle", "id": "send", "x": 350, "y": 208, "width": 290, "height": 48, "backgroundColor": "#d3f9d8", "label": {"text": "Viber Desktop  →  send (type)", "fontSize": 14}},
  {"type": "text", "x": 350, "y": 266, "text": "key stays in RAM, never a file", "fontSize": 13, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "phone", "x": 770, "y": 120, "width": 190, "height": 95, "backgroundColor": "#ffd8a8", "label": {"text": "your phone +\nViber servers", "fontSize": 15}},
  {"type": "arrow", "start": {"id": "cli"}, "end": {"id": "relay"}, "strokeColor": "#1971c2", "label": {"text": "HTTP + token", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "send"}, "end": {"id": "phone"}, "strokeColor": "#495057", "startArrowhead": "arrow", "label": {"text": "linked device", "fontSize": 13}}
]
```

<p class="swatches"><span style="--c:#d0bfff">our side</span> <span style="--c:#b2f2bb">the relay</span> <span style="--c:#d3f9d8">a part of it</span> <span style="--c:#ffd8a8">outside service</span></p>

The relay serves `http://<host>:<port>` behind a bearer token (`api.token-required`). It never returns the store key, phone numbers or VM file paths. Endpoints: `GET /status`, `GET /chats`, `GET /messages`, `GET /media/<id>`, `POST /send`, `GET /link` (full table in the contract).

### Catching the store key (deterministic)

Viber opens its SEE-encrypted SQLite store by running `PRAGMA hexkey='<64 hex>'`. On Windows that call goes through Qt's `QSqlQuery::exec(const QString&)`, which `Qt6Sql.dll` exports. The relay launches Viber under `frida-inject` with `hook.js`, which reads the SQL argument and prints the key on stdout; the relay reads it into memory. The key stays in the relay's RAM — never a disk file, log, Vault or the repo (`key.stays-in-app`). It is stable across Viber restarts, so the relay captures once per process life and a later restart of Viber needs no new capture. A fresh relay, such as emo's right after his sign-in, has no key yet, and a cold Viber on VM 301 can take minutes to open its store. Each call waits 120 s for the key; a launch with no key by then keeps running and the next call waits on it again. The relay starts over only when frida or Viber has exited, or after 10 minutes with no key (relay v0.1.5). Up to v0.1.4 every call killed the half-started Viber and launched it again, so on 2026-12-31 emo's relay answered `starting` for 15 minutes. Reads still need a running Viber: a closed Viber receives nothing, so its store stays as it was when Viber quit.

Scanning process memory for the `PRAGMA hexkey` string was tried first and was unreliable (the string is transient); the Qt hook replaced it. `Accounts.DeviceKey` in Viber's plain `config.db` is **not** the key — the DB key is hardware-derived (`DbKeyFingerprints` shows `{hw, key, version:v3}`). The hardware part is the Windows MachineGuid, which Viber keeps in Credential Manager as `ViberPC/PlatformUniqueId`. To move an account to a new Windows without a new link, see `docs/runbooks/vm300-restore.md`, "Move Viber to a new Windows".

### Reading

Stock SQLCipher cannot open the store. The relay opens a copy through Viber's own Qt SQLite plugin (`viber-store.exe`, which loads Viber's `qsqlite.dll`). Each read copies `viber.db` and its `-wal` to a temp dir (not `-shm`: SQLite byte-range-locks it and rebuilds it), retrying on a lock, queries the copy and deletes it. Reads never write the live store and never mark a message read (`read.no-writes`). A 1:1 chat's name is the other party, not the owner: `ContactID` 1 (the owner) is in every relation, so it is excluded, and the owner's own label (`Contact.Name`) wins over the profile name (`ClientName`). Viber's directional-isolate characters are stripped from names.

### Sending

Viber has no free send API, so the relay drives the window (`send.opens-by-number`, `send.draft-check`):

```excalidraw
[
  {"type": "rectangle", "id": "s1", "x": 0, "y": 0, "width": 175, "height": 90, "backgroundColor": "#a5d8ff", "label": {"text": "1. start Viber,\nwait ~20 s", "fontSize": 14}},
  {"type": "rectangle", "id": "s2", "x": 205, "y": 0, "width": 175, "height": 90, "backgroundColor": "#d0bfff", "label": {"text": "2. open chat by\nnumber", "fontSize": 14}},
  {"type": "rectangle", "id": "s3", "x": 410, "y": 0, "width": 175, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "3. force frontmost,\nrefuse if not", "fontSize": 14}},
  {"type": "rectangle", "id": "s4", "x": 615, "y": 0, "width": 175, "height": 90, "backgroundColor": "#d3f9d8", "label": {"text": "4. paste text\n+ Enter", "fontSize": 14}},
  {"type": "rectangle", "id": "s5", "x": 820, "y": 0, "width": 175, "height": 90, "backgroundColor": "#ffd8a8", "label": {"text": "5. confirm new\nrow in store", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "s1"}, "end": {"id": "s2"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s2"}, "end": {"id": "s3"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s3"}, "end": {"id": "s4"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s4"}, "end": {"id": "s5"}, "strokeColor": "#495057"},
  {"type": "text", "x": 820, "y": 100, "text": "→ sent / wrong_chat / not_confirmed", "fontSize": 12, "strokeColor": "#495057"},
  {"type": "text", "x": 410, "y": 100, "text": "groups refused: no draft check", "fontSize": 13, "strokeColor": "#e03131"}
]
```

1. Start Viber if closed, and wait until it has run ~20 s — a `viber://` link in Viber's first seconds is dropped.
2. Open the 1:1 chat with `viber://chat?number=<bare digits>` (a `+`/`%2B` opens nothing).
3. Bring Viber to the front and **refuse to type unless it is frontmost**, checked before the paste and again before Enter — without this the text lands in whatever window has focus.
4. Paste the text (and attach `--file` via the clipboard) and press Enter.
5. Confirm in the store: a new outbound row with the same body in the intended chat within 30 s → `sent` with its event id; a body in a different chat → `wrong_chat`; nothing → `not_confirmed`.

**Groups are refused**: the store has no draft columns, so there is no safe way to prove the right group is open before sending. 1:1 only.

**My Notes is read-only**: the relay (v0.1.3 and later) lists Viber's built-in notes chat as "My Notes", and read works. A send to it is refused: it has no number, and `viber://chat?number=` with the owner's own number opens nothing, so the text would go to whichever chat was open.

**Drafts never leave the device that typed them**: Viber Desktop keeps a draft only in its window (the store has no draft columns), and Viber's sync carries sent messages, not drafts. So a draft typed by the relay never reaches the owner's phone. When the owner wants to edit and send a prepared message themselves, `homelab message draft --via viber "<text>"` prints Viber's share link `viber://forward?text=<text>` and its QR code, with no relay call (`draft.*`). On the phone, Viber opens with the text in the message box; the owner picks the chat, edits and sends. The link cannot name a contact: Viber prefills text for a named chat only for bot accounts (`viber://pa?chatURI=...&text=`).

The relay needs an active, unlocked input desktop for the keystrokes, so from v0.1.2 a send and `/link/window.png` first take the console lock that `config.json` `screen_lock` names (`C:\ProgramData\t3-windows\console.ps1`, written by the deployer; `docs/architecture/t3-windows.md`, "The screen"). The lock can move the relay's session to the console; a busy screen answers `{"result":"screen_busy"}` after 60 s and types nothing, which the CLI reports as `the Windows screen is busy (...); nothing sent`. On Windows Server each session has its own desktop: a send in a connected session takes only that session's lock, and one in a disconnected session still moves it to the console for the send, so the relays need no devvm. Only the account's own session can make a send wait there: Emo's relay waits while Emo used his desktop in the last 30 minutes from a client of his own. Auto sign-in (an LSA `DefaultPassword` secret + Winlogon `AutoAdminLogon`) logs the account into the console after a reboot; `tscon <id> /dest:console` reconnects a detached session.

### Lifecycle

Viber starts on demand and is quit after 30 idle minutes (`sleep.small-when-closed`); killing the frida-inject that launched it quits Viber. The relay process stays up (a `serve` scheduled task, `ONLOGON`, highest privileges, restarted by Task Scheduler if it exits). It is a console program and runs under `conhost.exe --headless`, as Windows T3 does, so it has no window on the user's desktop: run bare, its console window showed in the user's session, and closing it ended the relay. A verb on a closed Viber starts it and gets HTTP 202 `starting` until Viber has caught up with what arrived while it was closed: the store has had its first write since the start, then 5 s with no write, at most 90 s (`sleep.wake-on-call`, relay v0.1.4). A woken Viber writes nothing for its first 10 to 30 s, so a plain "quiet for 5 s" check would pass on the stale store. A warm wake took 33 s on 2026-12-27. The CLI prints `waking Viber` and retries every 2 s up to 90 s. Before v0.1.4 a relay with the key cached read a closed Viber's store directly, so reads more than 30 idle minutes after the last call were stale until someone opened the window (infra#344). `POST /send` blocks ~55 s (settle + open + confirm), so the CLI send uses a 120 s timeout.

### Version check

The relay refuses a Viber build not in `tested_versions` (config), returning 409 `untested_version` (`build.version-check`). Viber self-updates; bump the tested list after checking a new build reads and sends.

## Operating it

| Task | Command |
|---|---|
| Read a chat | `homelab message read --via viber --to "<chat>" [--limit N]` |
| List chats | `homelab message contacts --via viber [--search q]` |
| Send text/file | `homelab message send --via viber --to "<exact chat name>" "<text>" [--file <path>]` |
| Link the account | `homelab message link --via viber` |
| Hand a prepared message to the phone to edit and send | `homelab message draft --via viber "<text>"` |
| Relay status | `python scripts/viber-relay-deploy.py status`, or `curl -H "Authorization: Bearer $(vault kv get -field=token secret/viber/viktor)" http://192.168.1.230:8765/status` |

### Deploy / update the relay

The VM side (config with the token sha256, time zone and tested versions, URL ACL, firewall rule, auto sign-in, the serve task) comes from `playbooks/vm300.yml`. `python scripts/viber-relay-deploy.py` (this repo) ships releases:
- `update` — push the latest release build and restart serve.
- `status` — curl the relay.

A `vX.Y.Z` tag pushed to Forgejo mirrors to GitHub, where the CI builds the release zip (relay + `viber-store` + `hook.js` + a pinned, checksum-verified `frida-inject.exe`) and publishes a GitHub release. The deployer pulls that release by tag. For the host-side manual steps (no deployer), the repo ships `INSTALL.md`.

### After a reboot

`wizard` signs in by itself, and its relay starts. emo stays signed out until something needs him: his first `homelab message ... --via viber` finds port 8766 refusing, runs `homelab vm300 signin` (an RDP sign-in from the devvm), waits for his relay to listen and makes the call again. His relay (`viber-relay-emo`) starts at his logon and starts Viber on demand. The details are in `docs/architecture/t3-windows.md`, "Emo's session on demand". The first read after a start captures the key again, which can take over 90 s; retry if the CLI reports `Viber is starting`.

### Link the first time / re-link

`homelab message link --via viber` returns `already linked`, or a QR payload it renders in the terminal and saves as `qr.png`, or `no_qr` with a screenshot (`/link/window.png`) to scan. It polls up to 10 minutes and never presses a button in Viber. When the phone removes the device, reads fail `logged_out`; re-link the same way.

## Security

The token value lives in Vault (`secret/viber/<account>`); the relay keeps only its sha256 and refuses any other bearer (401). The store key never leaves the relay's memory. The relay binds the LAN; any host with the token can call it.
