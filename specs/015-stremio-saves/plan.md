# Implementation Plan: Stremio saves, watching while saving

**Branch**: `wizard/watch-while-saving` | **Date**: 2026-12-29 | **Spec**: [spec.md](spec.md)

**Input**: Feature specification from `specs/015-stremio-saves/spec.md`

## Summary

A tap on the "Our server" save row now saves and plays: a ready Real-Debrid release at once; otherwise the same public torrent goes to Real-Debrid and qBittorrent together and plays at once through our Stremio streaming server, which fetches what the viewer seeks to. Releases from Prowlarr sources (AlaBala, Internet Archive) are ranked with AIOStreams' rows, go to qBittorrent only, and play from its file in download order. The server copy goes once Real-Debrid is ready and nobody plays it; AlaBala copies first seed 72 hours or to ratio 1. Research: [research.md](research.md).

## Technical Context

**Language/Version**: Python 3 standard library only (no pip at start), as `saves.py` and `library.py` today

**Primary Dependencies**: AIOStreams (variant `p2p`, seeders added to its formatter), Real-Debrid API, qBittorrent WebAPI, Prowlarr API, Stremio streaming server (`stremio` service, ns `stremio`)

**Storage**: SQLite `saves.db` on the library's block volume ([data-model.md](data-model.md)); video files on NFS `/srv/nfs/servarr/downloads/stremio/<imdb>/`

**Testing**: `python3 -m unittest test_saves test_library` in `stacks/stremio/files`, with fakes for every outside service; one test per acceptance scenario, named by requirement ID

**Target Platform**: Kubernetes, deployment `library` in namespace `stremio`, code shipped as a ConfigMap

**Project Type**: web service (Stremio addon)

**Performance Goals**: playback within 20 s of a tap; seek within 10 s on a downloading public copy

**Constraints**: AlaBala's seeding rule; no new download limit; 300 GB server cap

**Scale/Scope**: 2 accounts, a few saves a day

## Constitution Check

| Principle | Gate | Result |
|---|---|---|
| I. Declared state only | NetworkPolicy and env in `stacks/stremio/*.tf`; AIOStreams variant change is app config in its database (backed up weekly), as every AIOStreams setting is | Pass |
| II. Public repo | Prowlarr key only in Vault and the pod env; `saves.db` stores URLs without it | Pass |
| III. Docs move with the system | `saves.py` docstring, `library.tf` header, GLOSSARY.md, service catalog | Pass |
| IV. Test first | Each requirement gets a failing test before code | Pass |
| V. Budget outside calls | Per save try: 1-2 AIOStreams, up to 4 Prowlarr searches (2 sources x 2 titles); AlaBala allows 60/min | Pass |

## Project Structure

### Documentation (this feature)

```text
specs/015-stremio-saves/
├── spec.md
├── plan.md
├── research.md
├── data-model.md
├── quickstart.md
└── checklists/requirements.md
```

### Source Code (repository root)

```text
stacks/stremio/
├── files/saves.py          # pick, copies, tap wait, cleanup
├── files/library.py        # relay to the streaming server; in-order reads of .!qB files
├── files/test_saves.py
├── files/test_library.py
├── library.tf              # env, docs header
└── main.tf                 # NetworkPolicy: admit app=library
```

**Structure Decision**: Extend the existing library service; no new service.

## Work order

1. `pick.seeders`, `sources.all`: Prowlarr search for both sources, seeders parsed, one pool.
2. `copy.both-at-once`, `copy.prowlarr-server-only`: two copies per public release.
3. `watch.while-saving`: relay to the streaming server; NetworkPolicy.
4. `watch.prowlarr-in-order`: in-order reads with piece checks.
5. `tap.plays`, `tap.clip-after-20s`: tap waits for a playable copy.
6. `cleanup.rd-replaces-server`: now-playing tracking and removal.
7. AIOStreams `p2p` formatter: seeders; live check on two titles.
