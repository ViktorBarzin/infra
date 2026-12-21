# Implementation Plan: Viber messaging

**Branch**: `wizard/viber-reader` | **Date**: 2026-12-21 | **Spec**: [spec.md](spec.md)

**Input**: Feature specification from `specs/003-viber/spec.md`

## Summary

Viber Desktop for Linux runs headless in one StatefulSet pod per account. The pod sleeps (0 replicas) until a call. `homelab message read|send|contacts|link --via viber` scales it to 1, waits for Viber to sync, and runs a helper in the pod through `kubectl exec` with the caller's own rights. A memcpy shim catches the store key into a memory-backed file at start. Reads query a copy of the store through Viber's own sqlite plugin. Sends drive Viber's window with `xdotool` and are confirmed in the store. A watchdog in the pod scales its own StatefulSet to 0 after 30 idle minutes. Research: [research.md](research.md).

## Technical Context

**Language/Version**: Go 1.x (the `homelab` CLI), Python 3.12 (reader in the pod), C (key shim), C++ with Qt 6 (store harness)

**Primary Dependencies**: Viber 29.7.0.15 for Linux (pinned, fetched at first start), Xvfb, `xdotool`, `xclip`, AT-SPI (`python3-pyatspi`), ImageMagick `import`, `zbarimg`, `qrencode`

**Storage**: Viber profile on a 5 Gi `proxmox-lvm-encrypted` volume per account; key and scratch copies on memory-backed `emptyDir`

**Testing**: `go test` in `cli/`; `pytest` in `images/viber-session/` against a plain SQLite fixture with Viber's schema

**Target Platform**: the cluster (amd64), the devvm CLI

**Project Type**: CLI verb, container image, OpenTofu stack

**Performance Goals**: read under 10 s awake, under 2 min from sleep; send under 30 s awake

**Constraints**: key never at rest (key.memory-only); no Viber binary in a public image (R3); reads never write (read.no-writes); 0 MB while asleep (sleep.no-cost-stopped)

**Scale/Scope**: 1 account now, 2 after the migration

## Constitution Check

| Principle | Status |
|---|---|
| I. Declared state only | Pass. Namespace, StatefulSet and volume live in `stacks/viber`. The manual 2026-12-20 test Deployment in `emo` stays untouched; the later migration replaces it. |
| II. Public repo | Pass. No key, phone number or chat content in the repo. Examples use invented names. |
| III. Docs move with the system | Pass. Architecture doc, service catalogue row, CLI help and agent docs land in the same commit. |
| IV. Test first | Pass. Reader and CLI tests come before their code and name spec IDs. |
| V. Budget outside calls | Pass. One CDN download per new volume. Each send is one message the owner approved. Link sends no requests; the owner scans by hand. |

## Project Structure

### Documentation (this feature)

```text
specs/003-viber/
├── spec.md
├── plan.md
├── research.md
├── data-model.md
├── quickstart.md
└── contracts/cli.md
```

### Source Code

```text
images/viber-session/
├── Dockerfile            # ubuntu 24.04, Xvfb, Viber's runtime libs, Qt 6 build deps, zbar, qrencode, imagemagick
├── entrypoint.sh         # fetch + verify + unpack pinned .deb, start Xvfb, start Viber with the shim
├── hexkey_shim.c         # memcpy interposer → /run/viber/key (key.memory-only)
├── store_dump.cpp        # Qt harness: open via Viber's plugin, run SQL, print JSON lines
├── idle_watchdog.sh      # scales its own StatefulSet to 0 after 30 min with no call
├── viber_helper.py       # status | chats | read | send | screenshot subcommands, JSON out; touches the activity mark
└── test_viber_helper.py  # pytest, IDs in test names
.github/workflows/build-viber-session.yml
stacks/viber/
├── main.tf               # namespace viber, accounts map, StatefulSet per account, ServiceAccount + Role (patch own StatefulSet)
└── terragrunt.hcl
cli/
├── message_viber.go      # account map, wake + settle wait, read, send, contacts, link, media copy-out
└── message_viber_test.go
docs/architecture/viber.md
docs/adr/NNNN-viber-runtime-install-and-key-capture.md
```

**Structure Decision**: One image, one stack, one CLI file. The reader logic sits in the pod, next to the store and the plugin, so the CLI only formats and copies files.

## Design notes

- **Pod**: container `viber`, uid 1000, `HOME=/data`. Volumes: `/data` (encrypted PVC), `/run/viber` (emptyDir Memory, 64 Mi), `/dev/shm` (emptyDir Memory, 256 Mi). Requests 50m CPU / 400 Mi memory, limit 1 Gi, from the 280 MB working set measured on the linked Windows client. Readiness: Xvfb and Viber processes alive. Image pinned by commit-sha tag in the stack. `replicas` is `ignore_changes`, because the CLI and the watchdog own it.
- **Wake**: the CLI patches `replicas` to 1, waits for Ready, then polls `status` until `linked` and the newest EventID is unchanged for 5 s, at most 90 s (sleep.wake-on-call).
- **Sleep**: every call touches `/run/viber/last-call`. `idle_watchdog.sh` checks it every minute and, after 30 min, patches its own StatefulSet to 0 through the API with the pod's ServiceAccount. Its Role grants `get, patch` on `statefulsets` and `statefulsets/scale` with `resourceNames` = its own StatefulSet only. No CronJob, so sleeping costs no pod runs (sleep.idle-stop).
- **Send**: `flock` on `/run/viber/send.lock` (send.one-at-a-time). Focus the Viber window, open search, type the chat name, open the first result. Read the open chat's title through AT-SPI (`QT_LINUX_ACCESSIBILITY_ALWAYS_ON=1`) and compare it with the name (send.checks-open-chat). Put the text on the clipboard with `xclip`, paste, press Enter. Poll the store copy for a new outgoing event in that chat with the same body, up to 30 s (send.confirmed-in-store). Preview, confirm, `--dry-run` and the audit line reuse the WhatsApp send path in `cli/message.go`.
- **Reader copies first**: each call copies `viber.db`, `-wal` and `-shm` to `/run/viber/tmp`, queries the copy, and deletes it. Viber's live files are opened read-only and never written (read.no-writes).
- **Startup wait**: `status` reports `starting` until the key file exists and the store opens. The CLI waits up to 60 s.
- **Media**: the reader returns the in-pod path. The CLI copies it out with `kubectl exec cat` and skips files it already holds (read.media-saved).
- **Account map**: in the CLI, `wizard → viber/viber-viktor-0, Europe/London`. emo's entry comes with the migration.
- **ADR**: the runtime install (no redistribution) and the key capture method go in one ADR that cites build.pinned-viber and key.memory-only.

## Complexity Tracking

No violations.
