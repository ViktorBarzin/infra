# ADR-0053: Viber runs as a Windows relay with a frida key hook

- Status: accepted
- Date: 2026-12-21
- Supersedes: ADR-0052
- Related: `specs/003-viber/spec.md`, `specs/003-viber/contracts/relay-api.md`, `docs/architecture/viber.md`, repo `ViktorBarzin/viber-relay`

## Context

Claude sessions read and send Viber as the account owner. Viber has no free personal API, so one linked Viber Desktop must be driven. ADR-0052 put that client in a Linux pod and caught the store key by scanning memory. Two things broke it, found 2026-12-21:

- **Viber for Linux would not link.** 29.4 and 29.7 (the newest Linux builds) never linked any account — Viktor's own (which linked Windows 29.9 in seconds the same morning) or emo's. The phone scans the pod's QR and nothing happens. The Linux client is the cause, not the account or the IP.
- **Memory key capture is unreliable.** The `PRAGMA hexkey` string is transient; scanning for it caught the key only intermittently (~40 % per attempt, sometimes a whole batch missed). The DB key is hardware-derived (`DbKeyFingerprints` = `{hw, key, version:v3}`), so it cannot be computed offline from `config.db`.

## Decision

1. **Run Viber Desktop on Windows, driven by a compiled relay.** Viber for Windows links reliably. The relay is a .NET Framework 4.8 app (`viber-relay`) that runs as the account's Windows user and exposes an HTTP API on the LAN behind a bearer token (the relay keeps only the token's sha256; the value is in Vault `secret/viber/<account>`). One relay per account; today `wizard` on VM 300. Compiled, not scripted: Windows Defender AMSI blocks PowerShell UI-automation and P/Invoke, but leaves unsigned compiled binaries alone.

2. **Capture the key deterministically with a frida hook on Qt.** Viber opens the store by running `PRAGMA hexkey='<key>'` through `QSqlQuery::exec(const QString&)`, exported by `Qt6Sql.dll`. The relay launches Viber under `frida-inject` with `hook.js`, reads the key from the hook's stdout into memory, and never writes it anywhere (`key.stays-in-app`). Caught in 4–8 s, every run.

3. **Read through Viber's own Qt SQLite plugin** (`viber-store.exe`) against a copy of the store; stock SQLCipher cannot open it.

4. **Send by driving the window, confirmed in the store.** Open the 1:1 chat with `viber://chat?number=<digits>`, force Viber frontmost (refusing to type otherwise), paste, Enter, then confirm a new outbound row in the intended chat. Groups are refused: the store has no draft columns, so the open chat cannot be checked first. Auto sign-in (LSA secret + Winlogon) gives the relay an active desktop after a reboot.

5. **Canonical on Forgejo, built and released on the GitHub mirror, deployed from infra.** The `viber-relay` repo is canonical on Forgejo `viktor/viber-relay` and push-mirrors to GitHub `ViktorBarzin/viber-relay`, where GitHub Actions runs the Windows build (the cluster CI is Linux-only, ADR-0002). A `vX.Y.Z` tag builds a zip (relay + `viber-store` + `hook.js` + a pinned, checksum-verified `frida-inject.exe`) and publishes a GitHub release. The public repo stays generic; the deployer that carries this homelab's hosts, Proxmox node and Vault paths lives infra-side as `scripts/viber-relay-deploy.py` and pushes the release to the Windows host over the Proxmox guest agent.

## Consequences

- No cluster footprint for Viber: the Linux stack (`stacks/viber`), image (`images/viber-session`), its build workflow and ghcr package are removed; `homelab message --via viber` is now an HTTP client.
- The relay depends on one shared Windows VM and its Defender/console state; sends need an active session.
- A second account (emo) is a second relay with its own token, once Viber lifts the new-device block on his number.

## Amendment, 2026-12-29: the relays run on VM 301

Both relays and their linked Viber Desktop moved with the shared Windows machine to VM 301 (Windows Server 2025, same address and ports). Each account's store moved with it; Viber keeps using VM 300's platform ID (`docs/runbooks/vm300-restore.md`, "Move Viber to a new Windows").
