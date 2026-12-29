# Implementation Plan: Stremio saves, watching while saving

**Branch**: `wizard/watch-while-saving` | **Date**: 2026-12-29 | **Spec**: [spec.md](spec.md)

**Input**: Feature specification from `specs/015-stremio-saves/spec.md`

## Summary

A tap on the "Our server" save row now saves and plays: a ready Real-Debrid release at once; otherwise the same public torrent goes to Real-Debrid and qBittorrent together and plays at once through our Stremio streaming server, which fetches what the viewer seeks to. Releases from Prowlarr sources (AlaBala, Internet Archive) are ranked with AIOStreams' rows, go to qBittorrent only, and play from its file in download order. The server copy goes once Real-Debrid is ready and nobody plays it; AlaBala copies first seed 72 hours or to ratio 1. Research: [research.md](research.md).

## Technical Context

**Language/Version**: Python 3 standard library only (no pip at start), as `saves.py` and `library.py` today

**Primary Dependencies**: AIOStreams (variant `p2p`; seeders read from its `👥 <n>` text), Real-Debrid API, qBittorrent WebAPI, Prowlarr API, Stremio streaming server (`stremio` service, ns `stremio`)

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
| I. Declared state only | NetworkPolicy and env in `stacks/stremio/*.tf`; no AIOStreams change | Pass |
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

## Live row state (User Story 5, added 2026-12-29)

`rows()` asks the live state of each copy of the save when Stremio asks for rows (`rows.state-fresh`). The answer is kept 15 s per copy, so a page opened by both accounts, or opened twice, asks each service once (`outcome.rows-current`, 30 s).

- Our server: qBittorrent `torrents/info` for the torrent (`downloaded`, `size` of the selected file via `torrents/files`, `dlspeed`, `eta`, `num_seeds`/`num_complete`, `num_leechs`/`num_incomplete`, `ratio`, `seeding_time`).
- Real-Debrid: `torrents/info/<id>` (`progress`, `speed`).
- Minutes ready to watch (`rows.state-in-order-ready`): contiguous bytes from the file start (`available_bytes(copy, 0)`) over file size, times the Cinemeta runtime of the film or episode; omitted when Cinemeta has no runtime.
- Where and source (`rows.state-where`): place from the copy; source from its flags (`private`: AlaBala, `inorder`: Internet Archive), else "torrent" or "Real-Debrid cached".
- First line (`rows.state-playable`): `play_now()` decides plays now / plays while saving; otherwise "waits", with the in-order or Real-Debrid time left when known.
- A service that does not answer leaves its line out; the row never fails because of it.
- The stream answer carries `cacheMaxAge: 0` and `Cache-Control: no-store`, so Stremio asks again on each opening.
- emo (`rows.state-emo-short`): line 1 stays quality, language and size; line 2 becomes one coloured state line in Bulgarian (🟢 plays now, 🟡 plays while saving with percent and time left, 🔴 waits).

Work order: 7. live copy state with its 15 s cache; 8. Viktor's row lines; 9. emo's line; 10. stream answer cache rule. Tests name the IDs.

## Server copy stall (copy.server-stall-repick, added 2026-12-29)

`advance_qb` drops a server copy whose `progress_at` is 6 h old (SERVER_STALL): the torrent is deleted from qBittorrent unless another copy uses it, the copy's status becomes `dead`, and its savers are detached. A `dead` copy's `release_key` is excluded from later picks for that video. When the save has no other live copy (an RD copy still adding counts), its `last_try` is cleared so the next cycle picks again. AlaBala copies with any downloaded bytes are skipped. The stall is measured per torrent: the newest `progress_at` of any live server copy in the same torrent counts, because a season pack downloads in order and a later episode waits for earlier ones. The clock does not run while qBittorrent is not fetching the torrent (states in `QB_WAITING`: queued, stopped, checking, moving, allocating): `progress_at` is set to now on each such cycle, but only while the copy is younger than `GIVE_UP_AFTER` (14 days from `created_at`), so a torrent queued or stopped for good is still dropped. `pick_again` also sets the save's `window_start` to now, so the 14-day `GIVE_UP_AFTER` window of save.retry counts from the last dropped copy, not from the save. Work order: 11.

## Title names and dead torrents (pick.title-names, pick.skip-dead, added 2026-12-29)

`candidates()` takes a list of names instead of one title: Cinemeta's English name, the Bulgarian metadata's name (TMDB gives the original name when it has no Bulgarian one), and that name transliterated with the Bulgarian streamlined system (official since 2009: щ=sht, ъ=a, ю=yu, я=ya, ж=zh, ц=ts, ч=ch, ш=sh, й=y, х=h). A row passes when any name's words appear in a row in its file name. Rows whose seeders are reported as 0 are dropped (`seeders_of` returns None when unknown). Each try that places nothing logs one line: rows seen and how many each rule dropped (title, size, episode, dead, no hash or link). Work order: 12.
