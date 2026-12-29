# Data model: Stremio saves

SQLite `saves.db` on the library's block volume (never NFS). Tables `saves`, `follows`, `copies`, `savers`, `watched`, `seeds` as in `stacks/stremio/files/saves.py`. Changes:

## copies

| Column | Change | Meaning |
|---|---|---|
| `torrent` | exists (2026-12-29) | Prowlarr download URL without its API key, for a .torrent source |
| `file_idx` | new, INTEGER | the video's index in the torrent, for the streaming server |
| `seeders` | new, INTEGER | seeders when picked (for logs and tests) |
| `flags` | new words | `private` (AlaBala: seed 72 h or ratio 1), `inorder` (plays from qBittorrent's file while downloading), `delete` (a removal that waits) |

A save may have two live copies of one release: `place='rd'` and `place='server'`, same `release_key`, both linked through `savers`.

## Copy states

```
server: downloading -> ready -> deleted
rd:     adding -> ready            (never deleted)
        adding -> deleted          (refused, error, 2 h stall; the server copy carries on)
```

The server copy goes to `deleted` when its Real-Debrid twin is `ready` and it is not playing (`cleanup.rd-replaces-server`), unless `private` and not yet seeded 72 h or ratio 1.

## Which copy a tap plays

1. `rd` and `ready`
2. `server` and `ready`
3. `server` and `downloading` and playable (streaming server lists the file, or in-order head and tail present)
4. else the "Saving" clip (after up to 20 s), or "No copy found"
