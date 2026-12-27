# Implementation Plan: Viber messaging

**Branch**: `wizard/viber-reader` | **Date**: 2026-12-21 (revision 2) | **Spec**: [spec.md](spec.md)

**Input**: Feature specification from `specs/003-viber/spec.md`

## Summary

A small compiled Windows program, **viber-relay**, runs in the account's Windows user on VM 300. It answers an HTTP API on the LAN, checks a per-account token, starts Viber Desktop on the first call and quits it after 30 idle minutes. Reads open a copy of Viber's store through Viber's own Qt sqlite plugin with a key the relay captures from Viber's memory. Sends operate Viber's window through Windows UI Automation and are checked in the store before and after Send. `homelab message read|send|contacts|link --via viber` becomes an HTTP client of the relay. `homelab message draft --via viber` needs no relay: it prints Viber's `viber://forward?text=` share link and QR code for the owner to open on the phone (User Story 7). `scripts/viber-relay-deploy.py` installs or upgrades the relay over the Proxmox guest agent. The Linux pod, its image and its stack are removed. Research: [research.md](research.md).

## Technical Context

**Language/Version**: Go (the `homelab` CLI); C# on .NET Framework 4.8 (the relay; 4.8 ships with Windows 10, release 533325 on VM 300); C++17 with Qt 6 (the store reader, a child process of the relay)

**Primary Dependencies**: Viber Desktop for Windows (self-updating; tested list starts at 29.9.2), its bundled Qt 6.11 DLLs and `plugins\sqldrivers\qsqlite.dll`; `System.Windows.Automation` (managed UI Automation); `HttpListener`; ZXing.Net 0.16 (QR decode, Apache-2.0)

**Storage**: none of its own. Store copies go to `%LOCALAPPDATA%\viber-relay\tmp` and are deleted after each call; they stay encrypted. Config in `%LOCALAPPDATA%\viber-relay\config.json` holds the port and the SHA-256 of the token.

**Testing**: `go test` in `cli/` against a fake relay; `dotnet test` (xUnit) in the relay repo against a plain-SQLite fixture store and a fake window driver; the store reader's SQL is tested in the relay repo's C# tests through the same JSON contract

**Target Platform**: Windows 10 22H2 (VM 300, 192.168.1.230, 8 GB); the devvm CLI

**Project Type**: Windows service-like user program, CLI verb, deploy verb

**Performance Goals**: read under 10 s with Viber running, under 2 min from closed; send under 30 s

**Constraints**: key never leaves the relay's memory (key.stays-in-app); no scripts on the VM (Defender blocks PowerShell UI and memory code, R12); reads never write (read.no-writes); under 30 MB while Viber is closed (sleep.small-when-closed)

**Scale/Scope**: 1 account now, 2 after the migration

## Constitution Check

| Principle | Status |
|---|---|
| I. Declared state only | Pass with a note. VM 300 has no declarative tool in this repo today. The relay release, port, account map and auto sign-in live in `scripts/viber-relay-deploy.py`; it converges the VM to them and each step checks current state first (state.declared). Removing `stacks/viber` goes through `homelab tf destroy viber` before the directory is deleted. |
| II. Public repo | Pass. Tokens at `secret/viber/<account>` and the Windows password at `secret/vm300-windows`; the commit names the paths. No key, phone number or chat content in either repo; examples use invented names. |
| III. Docs move with the system | Pass. `docs/architecture/viber.md` is rewritten; ADR-0054 supersedes the Linux ADR; service catalogue, CLI help, capabilities, `docs/agents/homelab-cli.md`, `service-notes.md` and `ci-cd.md` change in the same commit. |
| IV. Test first | Pass. CLI and relay tests come before their code and name spec IDs. |
| V. Budget outside calls | Pass. Each send is one message an agent was asked to send. Link sends nothing; the owner scans by hand. No Viber restarts in loops: a failed start is reported, not retried. |

## Project Structure

### Documentation (this feature)

```text
specs/003-viber/
├── spec.md
├── plan.md
├── research.md
├── data-model.md
├── quickstart.md
└── contracts/
    ├── cli.md
    └── relay-api.md
```

### Source Code

```text
viber-relay/                      # new repo viktor/viber-relay (Forgejo, mirrored to GitHub), semver tags
├── src/ViberRelay/               # C# net48 console app, no window
│   ├── Program.cs                # serve | install-autologon | version
│   ├── Api.cs                    # HttpListener, token check, routes
│   ├── ViberProcess.cs           # start, settle wait, idle quit, version check
│   ├── KeyCapture.cs             # ReadProcessMemory scan for PRAGMA hexkey (key.stays-in-app)
│   ├── Store.cs                  # copy store, run viber-store.exe, parse JSON lines
│   ├── Chats.cs                  # name matching, line building
│   ├── Sender.cs                 # UI Automation send, draft check, file paste, confirm
│   └── Link.cs                   # window capture + ZXing decode
├── store/viber-store.cpp         # Qt harness: Viber's plugin, PRAGMA hexkey from stdin, fixed queries, JSON out
├── tests/ViberRelay.Tests/       # xUnit, IDs in test names
└── .github/workflows/release.yml # windows-latest: build, test, zip + sha256 to a GitHub Release on tag
infra/
├── cli/message_viber.go          # rewritten: HTTP client, account map, media save, link render, draft share link
├── cli/message_viber_test.go
scripts/viber-relay-deploy.py     # setup|update|status: release pull, guest-agent push, autologon, task, urlacl, firewall
├── docs/architecture/viber.md
└── docs/adr/0054-viber-runs-on-the-windows-vm.md
removed: stacks/viber, images/viber-session, .github/workflows/build-viber-session.yml, "viber" in kyverno ghcr_private_namespaces
```

**Structure Decision**: The relay is its own repo, because it is a Windows program with its own release cycle and a semver tag per release. The infra repo pins one release by version and SHA-256, the way `devvm.yml` pins outside tools.

## Design notes

- **Process**: a scheduled task `viber-relay` in the account's user, trigger "at log on", restart on failure every 1 min. It runs `viber-relay.exe serve` with no window. HTTP on `http://+:<port>/` (Viktor 8765, emo 8766), URL ACL for that user set by deploy.
- **Token** (api.token-required): 32 random bytes, base64url, generated by deploy into Vault `secret/viber/<account>` key `token`. The VM holds only its SHA-256. Header `Authorization: Bearer <token>`; constant-time compare; wrong or missing token → 401 before any work.
- **Start and settle** (sleep.wake-on-call): if `Viber.exe` is not running in the session, start it from `%LOCALAPPDATA%\Viber\Viber.exe`; read its file version and refuse untested versions (build.version-check). Capture the key on the first start, then watch the store files (size and write time of `viber.db` and its `-wal`) until they have changed once and then stayed unchanged for 5 s, at most 90 s after start. This runs on every start of a closed Viber, also when the key is already cached (relay v0.1.4, infra#344: until then a cached key served reads from a closed Viber's frozen store).
- **Idle** (sleep.idle-stop): every call stamps a time. A timer quits Viber 30 min after the last stamp with `Process.Kill`; the store is SQLite with a WAL, so a kill loses no committed data (R13).
- **Key capture** (key.stays-in-app): after Viber opens the store, scan Viber's private memory with `ReadProcessMemory` (same user, no admin) for the UTF-16 and ASCII forms of `PRAGMA hexkey='<64 hex>'`. Keep the 64 hex chars in a pinned byte array; pass them to `viber-store.exe` on stdin; never log them. Found this way on 2026-12-21 (R2).
- **Reads**: copy `viber.db` and `viber.db-wal` (retry until size and mtime are stable, 5 tries), run `viber-store.exe` against the copy with Viber's Qt DLLs on its DLL path, delete the copy (read.no-writes). The SQL and line rules move unchanged from the Linux helper (R4).
- **Media** (read.media-saved): `GET /media/<event id>` streams `PayloadPath` when it lies under the account's Viber folders; the CLI saves it.
- **Send** (R14): lock per account (send.one-at-a-time). Open the chat: 1:1 with a number through `viber://chat?number=%2B<n>` (send.opens-by-number); a group through the search box (`ValuePattern.SetValue`, then Enter). Set the composer with `ValuePattern.SetValue(text)`. Wait 1 s, read the store copy and require the draft of the named ChatID to equal the text (send.draft-check); else clear the composer and return `wrong_chat`. For a file, `Clipboard.SetFileDropList` and paste into the composer, then Send. Press Send with `InvokePattern` on the send button, else `SendInput` Enter. Poll the store for a new outgoing event in that ChatID, up to 30 s (send.confirmed-in-store).
- **Link** (R15): `PrintWindow` with `PW_RENDERFULLCONTENT` on Viber's window, ZXing decode; return the payload, or the PNG when there is no code. No clicks.
- **Auto sign-in** (host.auto-signin): `viber-relay.exe install-autologon` runs as SYSTEM through the guest agent, reads the password on stdin and stores it as the LSA secret `DefaultPassword` with `AutoAdminLogon=1`, `DefaultUserName=<user>`. The password is not written to the registry in clear. This covers `wizard` only.
- **Sign-in on demand** (host.signin-on-demand, host.idle-signout): `scripts/vm300/second-signin.ps1` hands the console to emo through autologon; the SYSTEM task `second-signin` has no trigger and runs on request. `scripts/vm300/session.ps1` answers `signin|status|signout` over SSH (emo's devvm key is a forced command to it) and, as the SYSTEM task `emo-idle-signout` every 5 minutes, signs emo out after 4 idle hours. In the CLI, `cmd_vm300.go` runs it, and `message_viber.go` calls it when emo's relay refuses the connection.
- **Deploy** (state.declared): `scripts/viber-relay-deploy.py` reads the latest release (version, URL, SHA-256) from the GitHub build mirror, downloads and checks it, pushes it in 400 KB chunks through the guest agent to `C:\Program Files\viber-relay\<version>\`, writes the config, sets URL ACL, an inbound firewall rule for the port on the Private profile, the scheduled task and auto sign-in, and restarts the relay. Each step checks the current state first. Needs Viktor's Proxmox token and Vault.
- **CLI** (contracts/cli.md): account map `wizard → {host 192.168.1.230, port 8765, vault secret/viber/viktor, tz Europe/London}`. 10 s connect timeout, 150 s call timeout. Prints `waking Viber` when the relay answers 202 `starting`. Send drops the preview and `--yes`; `--dry-run` stays; `--file` added; audit line gains the file name.
- **Removal**: `homelab tf destroy viber` (presence claim `stack:viber`), then delete `stacks/viber`, `images/viber-session`, the build workflow and the kyverno allowlist entry; delete the private ghcr package `viber-session`.
- **ADR-0054** supersedes the Linux ADR, which is renumbered 0053 because master already holds an ADR-0052. It records: Linux Viber does not link; Windows host; compiled relay because Defender blocks scripts; key capture by memory scan.

## Build order

1. Spike on VM 300, compiled, no scripts: key capture by memory scan; `viber-store.exe` opens the store with Viber's 6.11 DLLs; drafts in the store (R14); `PrintWindow` in a disconnected session (R15). Each result goes into research.md before the next step.
2. Relay read path, tests first; deploy verb; CLI read and contacts. Live read of Viktor's notes chat.
3. Send path, tests first; live send to a test chat Viktor names, text then a file.
4. Idle and wake; reboot test; link against a fresh Viber in a test Windows user (no scan).
5. Remove the Linux pod; docs; land.

## Complexity Tracking

| Item | Why it is needed | Simpler option rejected because |
|---|---|---|
| Second repo `viber-relay` | A Windows binary needs its own release with a version and checksum | Building in infra would need tags on a GitOps repo that is not tagged |
| C++ child process next to the C# relay | Only a Qt program can load Viber's sqlite plugin, which holds the key transform | Stock SQLCipher fails (R1); a C# SQLite library cannot apply Viber's codec |
