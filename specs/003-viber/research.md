# Research: Viber messaging

Findings were checked on 2026-12-21 against Viktor's linked account (Windows VM 300, Viber 29.9.2.0) and the Linux package 29.7.0.15.

## R1. Reading the message store

- **Decision**: Open `viber.db` through Viber's own Qt sqlite plugin from a small Qt program, after `PRAGMA hexkey='<64 hex>'`.
- **Rationale**: Stock SQLCipher 4 fails the HMAC check on page 1 for every `cipher_compatibility` 2 to 4 with the right key. The plugin is SQLite with the SEE codec (`CODEC=see`) and applies Viber's own key transform. Through the Linux 29.7.0.15 plugin, a database written by Windows 29.9.2.0 opened: 15 tables, 482 events, 142 text messages.
- **Windows facts**: `%LOCALAPPDATA%\Viber\plugins\sqldrivers\qsqlite.dll` exports only the two Qt plugin entry points, so it is used through `QSqlDatabase`, not called directly. Viber ships Qt 6.11.3 DLLs (`Qt6Core`, `Qt6Sql`, MSVC runtime) without a Qt namespace. A program built against Qt 6.8 or later runs on Viber's 6.11 DLLs, by Qt 6's binary compatibility within the major version.
- **Alternatives**: stock SQLCipher (fails); a frida live export inside Viber (worked for read on 2026-12-21, but injects into Viber and needs a Python runtime and scripts on the VM).

## R2. Capturing the key

- **Decision**: The relay scans Viber's private memory with `ReadProcessMemory` for `PRAGMA hexkey='<64 hex>'` in UTF-16 and ASCII, after Viber has opened the store.
- **Rationale**: This found the key in the Windows client in one pass on 2026-12-21 (then from a script as SYSTEM). The relay runs as the same user as Viber, which needs no admin right. The key stays in the relay's memory and goes to the store reader on stdin.
- **Risk**: Defender may flag a program that reads another process's memory. The spike checks this with the compiled relay before anything else is built. If it is flagged, the fallback is the frida live export (R1 alternative), with its own decision put to Viktor.
- **Meets**: key.stays-in-app.

## R3. Viber for Linux does not link

- **Finding**: Viber Desktop for Linux 29.4 (Emo's account, 2026-12-20) and 29.7.0.15, the newest Linux build on Viber's CDN (Viktor's account, 2026-12-21), both showed a valid `viber://auth?...` code. The phone scanned it and nothing happened: no error on the phone, no new device, the code unchanged. The pod held a live connection to Viber (TCP 5242). Windows Viber 29.9.2 linked Viktor's account in seconds the same morning, from the same home address. Viber states there is no limit on linked computers.
- **Decision**: Host Viber on Windows. Do not retry Linux linking: Linux Viber registers a new code with Viber's servers about every 10 minutes, and Emo's number was refused new devices after a day of such attempts.

## R4. Message shape in the store

| Fact | Source |
|---|---|
| `Events.TimeStamp` is Unix milliseconds, UTC | rows match the phone |
| `Direction` 1 = sent by the owner, 0 = received | rows |
| `MessageType` 1 text, 2 photo, 3 video, 4 sticker, 9 link, 10 shared contact, 11 voice, 15 formatted text, 72 deleted for everyone | rows (1, 2, 3, 4, 9); public notes (10, 11, 15, 72) |
| Forwarded: `Info.generalFwdInfo` is present with `num_forwards` ≥ 1 | 69 rows |
| Group name: `ChatInfo.Name`; a 1:1 chat has no name, so the reader takes the contact's `Name` (else `ClientName`) through `ChatRelation` | rows |
| Sender: `Events.ContactID` → `Contact.Name`, else `ClientName` | rows |
| Media file: `Events.PayloadPath`, empty until Viber Desktop downloads it | 0 of 333 media rows had a path after the history sync |

Other message types print as `[type N]`.

## R5. Resources

- **Measured**: linked Windows Viber 29.9.2: 280 MB working set and 123 CPU-seconds in its first 30 minutes, most of it the history sync; 315 MB right after a start in a disconnected session. VM 300 has 8 GB and about 2 GB free.
- **Decision** (Viktor, 2026-12-21): Viber runs only while used; the relay quits it after 30 idle minutes. Closing Viber does not unlink it.

## R6. Disconnected session

- **Finding**: With the wizard session disconnected (no console), a scheduled task in that user started `Viber.exe`, and its window answered UI Automation: the search box took text through `ValuePattern`, and the composer is an `Edit` with `ValuePattern` and `TextPattern`.
- **Consequence**: Neither the console nor Viktor is needed for reads or sends. Emo's session can stay on the console.

## R7. Network

The relay listens on 192.168.1.230. The Windows firewall is off on the VM's Private profile today; deploy adds an inbound rule for the relay's port so the API keeps working if the firewall is turned on. Viber used TCP 4244 and 443 outbound.

## R8. Access

- **Decision** (Viktor, 2026-12-21): any LAN host may call the relay; the per-account token is the guard. Each account has its own Windows user, relay port and token, so one account's token never reaches another account's store.
- **Token path**: `secret/viber/<account>`; Viktor's is admin-only. emo's path and Vault policy come with the migration.

## R9. Auto sign-in

- **Decision**: Windows auto sign-in for the account's user with the password held as the LSA secret `DefaultPassword`, not as a registry value in clear. The password lives in Vault `secret/vm300-windows` and in Viktor's Vaultwarden (item `192.168.1.230`), stored and read back on 2026-12-21.
- **Note**: Windows auto sign-in covers one user. emo's session starts on his own sign-in; his relay is unavailable until then. The migration revisits this.

## R10. Viber updates

- **Decision** (Viktor, 2026-12-21): let Viber update itself. The relay checks Viber's file version and refuses untested versions, naming the version, until it is added to the tested list.
- **Rationale**: Updates keep the link working and carry security fixes. A UI or schema change after an update would otherwise fail silently.

## R11. Why a compiled relay

- **Finding**: Windows Defender (real-time protection on) blocks PowerShell that drives the UI through P/Invoke (`ScriptContainedMaliciousContent`, 2026-12-21), and blocked a plain `taskkill` line inside a script the same day. Compiled programs are not scanned by AMSI that way.
- **Decision**: All VM-side logic is the compiled relay and its store reader. Deploy uses `cmd.exe` and the relay's own subcommands, not PowerShell.

## R12. Sending

- **Decision**: UI Automation from the relay. 1:1 chats open through `viber://chat?number=`; groups through search. Before Send, the store must show the typed text as the named chat's draft. After Send, the store must show the outgoing event.
- **Finding**: Viber's chat list items have no accessible names, so the relay cannot read which chat is open from the window (checked 2026-12-21).
- **Open in the spike**: whether Viber writes drafts to the store, and when. If it does not, groups are refused (send.draft-check) and only 1:1 sends by number remain.

## R13. Quitting Viber

`taskkill` without `/F` fails on Viber ("can only be terminated forcefully"). The relay kills the process. SQLite with a WAL keeps every committed transaction across a kill.

## R14. Link

- **Decision**: Capture Viber's window with `PrintWindow(PW_RENDERFULLCONTENT)` and decode with ZXing.Net. The CLI re-renders the payload, so the terminal gets a clean code.
- **Open in the spike**: whether `PrintWindow` draws in a disconnected session. If not, link first attaches the session to the console through the guest agent (Viktor only), as on 2026-12-21.
