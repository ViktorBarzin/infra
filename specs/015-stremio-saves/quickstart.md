# Quickstart: validate Stremio saves

Prerequisites: the `stremio` stack applied; Vault keys `secret/servarr` `prowlarr_api_key`, `secret/viktor` `alabala_api_key`.

1. Unit tests: `cd stacks/stremio/files && python3 -m unittest test_saves test_library`. Each acceptance scenario has a test whose name starts with its requirement ID.
2. Public film, no Real-Debrid copy: on the shared account, open a film with only P2P releases and tap "Save this film". Expected: video within 20 s (`outcome.start-under-20s`); seek to 75% resumes within 10 s (`outcome.seek-under-10s`); `copies` shows an `rd` and a `server` row for the release.
3. Real-Debrid catches up: once the `rd` copy is `ready` and nothing plays for 10 minutes, the `server` copy is `deleted` and its torrent gone from qBittorrent (`outcome.one-copy-steady`).
4. AlaBala episode for emo: an episode only AlaBala carries in Bulgarian plays in order from qBittorrent; a remove before 72 h leaves the torrent seeding (`cleanup.alabala-seeds-first`).
5. AlaBala account: no reminders or warnings in its inbox (`outcome.no-alabala-misses`).

Read the library log for each step: `kubectl -n stremio logs deploy/library | grep saves:`.
