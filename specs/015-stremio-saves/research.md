# Research: Stremio saves, watching while saving

## R1. What plays a copy that is still downloading

- **Decision**: For a public torrent from AIOStreams, the library relays our Stremio streaming server (`http://stremio.stremio.svc.cluster.local`): `POST /<hash>/create`, then `GET /<hash>/<fileIdx>` with the player's Range header, as `stacks/servarr/aiostreams/files/p2p_row.py` does. qBittorrent downloads the same torrent alongside for the lasting copy.
- **Rationale**: qBittorrent's WebAPI has no piece priority (only sequential and first/last-piece toggles), so it cannot fetch the part a viewer seeks to. The streaming server does, and it already relays to London (seek at 900 MB in 0.7 s, measured 2026-11-24).
- **Alternatives**: qBittorrent in-order only (seeks wait; rejected by Viktor); a seek-aware client such as rqbit replacing qBittorrent (new service to run and seed from).

## R2. Copies from a .torrent file (AlaBala, Internet Archive)

- **Decision**: Releases from Prowlarr sources go to qBittorrent only, with in-order download and first/last pieces first, and play from qBittorrent's file. A Range request past the downloaded part waits for it, checked with `torrents/pieceStates`. While downloading, the file is named `<name>.!qB` (qBittorrent's `incomplete_files_ext`).
- **Rationale**: AlaBala must never reach a non-seeding client (`sources.alabala-never-in-players`); the streaming server does not seed. Internet Archive torrents are web-seeded by archive.org and need the tracker list inside the .torrent, which the streaming server's `create` does not take; Real-Debrid adds little for public-domain films. The tv app (`packages/domain/src/replays/cache-reader.ts`) is the proven model for in-order reading.
- **Alternatives**: Real-Debrid `addTorrent` with the .torrent bytes for Internet Archive (more code for rare titles).
- **Found live (2026-12-29)**: qBittorrent 5.3 drops the first/last-piece boost when file priorities change, while `f_l_piece_prio` still reads true. An Internet Archive torrent carries extra files that we switch off, so the film's last piece came only at the end and every tap played the clip. The fix switches the setting off and on after each file priority change; the last piece then arrived in 15 s. qBittorrent 5.2+ also answers `torrents/add` with 202 while it fetches a .torrent URL; that counts as added.

## R3. Seeders for the pick

- **Decision**: Saves read the seeder count AIOStreams' formatter already prints as `👥 <n>` when a source reports it (5 of 14 P2P rows for one film on 2026-12-29, mostly Torrentio); a row without it counts as fewer than 5. Prowlarr results carry `seeders` directly. No AIOStreams change.
- **Rationale**: AIOStreams rows have no seeder field of their own (keys: behaviorHints, description, infoHash, name, sources).
- **Alternatives**: a hidden variant with its own formatter (no gain: sources without counts stay without them).

## R4. Two copies per save

- **Decision**: A public torrent with no ready Real-Debrid release becomes two copies of the same release: one on Real-Debrid (`adding`) and one on our server (`downloading`). The save plays, in order: Real-Debrid ready, server ready, server downloading. A Real-Debrid refusal, error or 2-hour stall ends the Real-Debrid copy only.
- **Rationale**: `copy.both-at-once`; fastest start and Real-Debrid filled.

## R5. Tap waits up to 20 s

- **Decision**: A tap on a save with no playable copy wakes the worker, which handles that save first, and waits up to 20 s for a playable copy. A server copy is playable once the streaming server lists its file (public), or once qBittorrent has the first and last pieces (Prowlarr sources).
- **Rationale**: `tap.plays`, `tap.clip-after-20s`. Today the first tap always plays the "Saved" clip for 120 s.

## R6. Now playing

- **Decision**: The library notes, per server copy, the time it last delivered bytes; a copy is playing when bytes went out in the last 10 minutes. Kept in memory: a restart only makes a removal wait one more cycle at most.
- **Rationale**: `cleanup.rd-replaces-server` must not remove a copy someone is watching.

## R7. Prowlarr sources

- **Decision**: Each save try asks Prowlarr for AlaBala (definition `alabala-api`) and Internet Archive (`internetarchive`), by English and Bulgarian title plus SxxEyy, and ranks them with the AIOStreams rows. Zamunda LIFE is not asked again: it reaches saves through AIOStreams.
- **Rationale**: `sources.all`, `sources.alabala-never-in-players`.

## R8. Network

- **Decision**: NetworkPolicy `stremio-server-ingress` admits pods labelled `app = library` in namespace `stremio`.
