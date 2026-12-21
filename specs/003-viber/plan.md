# Implementation Plan: Viber reader

**Branch**: `wizard/viber-reader` | **Date**: 2026-12-21 | **Spec**: [spec.md](spec.md)

**Input**: Feature specification from `specs/003-viber/spec.md`

## Summary

Viber Desktop for Linux runs headless in one StatefulSet pod per account. A memcpy shim catches the store key into a memory-backed file at start. A reader script in the pod copies the store and queries it through Viber's own sqlite plugin, and prints JSON lines. `homelab message read|link --via viber` runs that reader through `kubectl exec` with the caller's own rights and formats the result. Research: [research.md](research.md).

## Technical Context

**Language/Version**: Go 1.x (the `homelab` CLI), Python 3.12 (reader in the pod), C (key shim), C++ with Qt 6 (store harness)

**Primary Dependencies**: Viber 29.7.0.15 for Linux (pinned, fetched at first start), Xvfb, ImageMagick `import`, `zbarimg`, `qrencode`

**Storage**: Viber profile on a 5 Gi `proxmox-lvm-encrypted` volume per account; key and scratch copies on memory-backed `emptyDir`

**Testing**: `go test` in `cli/`; `pytest` in `images/viber-session/` against a plain SQLite fixture with Viber's schema

**Target Platform**: the cluster (amd64), the devvm CLI

**Project Type**: CLI verb, container image, OpenTofu stack

**Performance Goals**: read of 20 messages under 10 s (outcome.read-under-10s)

**Constraints**: key never at rest (key.memory-only); no Viber binary in a public image (R3); read-only on the store (read.read-only)

**Scale/Scope**: 1 account now, 2 after the migration

## Constitution Check

| Principle | Status |
|---|---|
| I. Declared state only | Pass. Namespace, StatefulSet and volume live in `stacks/viber`. The manual 2026-12-20 test Deployment in `emo` stays untouched; the later migration replaces it. |
| II. Public repo | Pass. No key, phone number or chat content in the repo. Examples use invented names. |
| III. Docs move with the system | Pass. Architecture doc, service catalogue row, CLI help and agent docs land in the same commit. |
| IV. Test first | Pass. Reader and CLI tests come before their code and name spec IDs. |
| V. Budget outside calls | Pass. One CDN download per new volume. The reader makes no outside calls. Link sends no requests; the owner scans by hand. |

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
├── viber_reader.py       # status | chats | read | screenshot subcommands, JSON out
└── test_viber_reader.py  # pytest, IDs in test names
.github/workflows/build-viber-session.yml
stacks/viber/
├── main.tf               # namespace viber, accounts map, StatefulSet per account
└── terragrunt.hcl
cli/
├── message_viber.go      # account map, read, link, media copy-out, refusal of send/contacts
└── message_viber_test.go
docs/architecture/viber.md
docs/adr/NNNN-viber-runtime-install-and-key-capture.md
```

**Structure Decision**: One image, one stack, one CLI file. The reader logic sits in the pod, next to the store and the plugin, so the CLI only formats and copies files.

## Design notes

- **Pod**: container `viber`, uid 1000, `HOME=/data`. Volumes: `/data` (encrypted PVC), `/run/viber` (emptyDir Memory, 64 Mi), `/dev/shm` (emptyDir Memory, 1 Gi). Requests 250m / 1 Gi, limit 3 Gi, the same as the 2026-12-20 test pod. Readiness: Xvfb and Viber processes alive. Existing pod-health alerts then cover it. Image pinned by commit-sha tag in the stack.
- **Reader copies first**: each call copies `viber.db`, `-wal` and `-shm` to `/run/viber/tmp`, queries the copy, and deletes it. Viber's live files are opened read-only and never written (read.read-only).
- **Startup wait**: `status` reports `starting` until the key file exists and the store opens. The CLI waits up to 60 s.
- **Media**: the reader returns the in-pod path. The CLI copies it out with `kubectl exec cat` and skips files it already holds (read.media-saved).
- **Account map**: in the CLI, `wizard → viber/viber-viktor-0, Europe/London`. emo's entry comes with the migration.
- **ADR**: the runtime install (no redistribution) and the key capture method go in one ADR that cites build.pinned-viber and key.memory-only.

## Complexity Tracking

No violations.
