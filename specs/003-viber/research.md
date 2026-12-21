# Research: Viber messaging

All findings were checked on 2026-12-21 against Viktor's linked account (Windows VM 300 desktop, Viber 29.9.2.0) and the Linux package 29.7.0.15.

## R1. Reading the message store

- **Decision**: Open `viber.db` through Viber's own Qt sqlite plugin (`/opt/viber/plugins/sqldrivers`) from a small Qt harness, after `PRAGMA hexkey='<64 hex>'`.
- **Rationale**: Stock SQLCipher 4 fails the HMAC check on page 1 for every `cipher_compatibility` 2 to 4 with the right key. The plugin applies Viber's own key transform. Through the plugin, the Linux 29.7.0.15 build opened a database written by the Windows 29.9.2.0 build: 15 tables, 482 events, 142 text messages.
- **Alternatives**: stock `sqlcipher` (fails, above); driving the UI and reading the screen (slow, fragile, and loses media).

## R2. Capturing the key

- **Decision**: An `LD_PRELOAD` shim interposes libc `memcpy`. The first buffer that holds `PRAGMA` and `hexkey` is written once to a file on a memory-backed volume (`/run/viber/key`). The shim then forwards every call unchanged.
- **Rationale**: Viber issues `PRAGMA hexkey='<hex>'` when it opens the store, and its sqlite is linked statically, so `sqlite3_key` cannot be interposed. The same `PRAGMA hexkey='<HEX64>'` string was found in the Windows client's memory as UTF-16. The memcpy method is the one the public viber-bridge project uses on Linux 29.4. viber-bridge has no license file, so this repo writes its own shim and harness and copies no code.
- **Fallback**: If the shim catches nothing on 29.7, scan `/proc/<viber pid>/mem` for the UTF-16 and ASCII forms of `PRAGMA hexkey=`, from the entrypoint (the parent of Viber). This found the key on Windows in one pass.
- **Meets**: key.memory-only.

## R3. Shipping Viber

- **Decision**: The image holds no Viber binary. On first start the entrypoint downloads the pinned `.deb` from Viber's CDN, checks its SHA-256 (`74024c7f1becba6f0d838641eb94289b3cdc4e840b4cb583a6f4ec5e95825bcb`, 29.7.0.15), unpacks it with `dpkg -x` onto the volume, and reuses it on later starts. A mismatch stops the pod.
- **Rationale**: Images built here are built in public CI from a public repo, and many ghcr packages here are public. Viber's licence does not allow redistribution, so the image must not carry it. The package is private all the same, pulled with `ghcr-credentials`. The CDN serves only the newest build; once it moves, a fresh volume fails the checksum until the pin is bumped on purpose. The Internet Archive holds older builds (29.4.0.7 was fetched from it on 2026-12-20) and is the source for a re-pin.
- **Alternatives**: a private ghcr image with a pull secret (more machinery for the same result); the linuxserver webtop image with an apt install at start, as the 2026-12-20 test pod did (installs the newest build, not a pinned one, and carries a full desktop).
- **Meets**: build.pinned-viber.

## R4. Message shape in the store

| Fact | Source |
|---|---|
| `Events.TimeStamp` is Unix milliseconds, UTC | rows match the phone |
| `Direction` 1 = sent by the owner, 0 = received | rows |
| `MessageType` 1 text, 2 photo, 3 video, 4 sticker, 9 link, 10 shared contact, 11 voice, 15 formatted text, 72 deleted for everyone | rows (1, 2, 3, 4, 9); viber-bridge notes (10, 11, 15, 72) |
| Forwarded: `Info.generalFwdInfo` is present with `num_forwards` ≥ 1 | 69 rows |
| Group name: `ChatInfo.Name`; a 1:1 chat has no name, so the reader takes the contact's `Name` (else `ClientName`) through `ChatRelation` | rows |
| Sender: `Events.ContactID` → `Contact.Name`, else `ClientName` | rows |
| Media file: `Events.PayloadPath`, empty until Viber Desktop downloads it | 0 of 333 media rows had a path after the history sync |

Other message types print as `[type N]`. File messages get their type number when the first one is seen; until then they print as `[type N]` with the file name from `Info.fileInfo` when present.

## R5. Link state and QR code

- **Linked**: a folder named by the phone number holds `viber.db` under `~/.ViberPC/`. This was checked on Windows (`%APPDATA%\ViberPC\<number>\viber.db`) and in the 2026-12-20 Linux test pod.
- **QR code**: screenshot the virtual screen (`import -window root`) and decode it with `zbarimg`. The payload is `viber://auth?u=<id>&k=<key>&r=1&v=2` on both platforms. The CLI re-renders the payload, so the terminal gets a clean code.
- **No QR and not linked**: the screenshot itself goes back to the caller (link.no-auto-refresh).

## R6. Cluster access

- **Decision**: The CLI runs `kubectl exec` into the account's pod with the caller's own kubeconfig. Namespace RBAC gives each user only their own account. Viktor's pod lives in the new admin-only namespace `viber`. emo's pod goes in his namespace `emo` later, where he is already admin (`stacks/emo`).
- **Rationale**: This reuses the cluster's existing per-namespace rights. It needs no new service, token or port.
- **Meets**: access.own-account-only, access.one-pod-per-account.

## R8. Resources and sleep

- **Measured**: the linked Windows client used a 280 MB working set (352 MB private) and 123 CPU-seconds in its first 30 minutes, most of it the history sync (2026-12-21).
- **Decision** (Viktor, 2026-12-21): sleep when idle. The CLI wakes the pod; a watchdog inside the pod stops it after 30 idle minutes.
- **Rationale**: A watchdog in the pod needs no extra pod runs. The android-emulator stack's idle sleeper is a CronJob that runs a pod every hour (`stacks/android-emulator/gate.tf`); here a per-minute check would start 1,440 pods a day.
- **Risk**: Viber is assumed to deliver missed messages when the desktop reconnects. outcome.wake-syncs-missed checks this during the build.

## R9. Sending

- **Decision**: Drive the Viber window on Xvfb with `xdotool` and `xclip`. Check the open chat's title through AT-SPI before typing. Confirm the send in the store.
- **Rationale**: Viber has no free API for personal accounts (its bot API costs about EUR 100 a month per bot and cannot act as a person). The store shows each sent message as an outgoing event, so the result is checked against data, not against the screen.
- **Fallback for the title check**: if Viber's QML exposes no accessible title, compare a screenshot crop of the chat header with a crop taken from a known chat; if neither works, send only to chats opened by number through `viber://chat?number=` and say so in the spec.

## R7. Network

Viber reached its servers from the devvm and from the 2026-12-20 test pod in namespace `emo` (TCP 5242 to 52.0.252.x). The Windows client used TCP 4244 and 443. Namespace `viber` gets no NetworkPolicy, the same as namespace `emo` today.
