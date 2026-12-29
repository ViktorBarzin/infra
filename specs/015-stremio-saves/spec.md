# Feature Specification: Stremio saves

**Feature Branch**: `wizard/watch-while-saving`

**Created**: 2026-12-29

**Status**: Approved (living spec)

**Input**: User description: "From the add-on, use all of our libraries to download movies: use Stremio's catalog, download to the server with our infrastructure, and download progressively so we can watch while downloading." Settled in a grilling session on 2026-12-29; the behaviour that existed before is recorded here too.

Words as in GLOSSARY.md, "Saved films and episodes": **Save**, **Follow**, **Saver**, **Copy**, **Watched**, **Source**, **Watching while saving**. A **Download** (the London tablet's offline file) is not part of this area.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Tap and watch any film or episode (Priority: P1)

A viewer opens any film or episode from any Stremio catalog and taps the "Our server" save row. The video starts as soon as it can: from Real-Debrid when the release is ready there, otherwise from our server while it is still downloading. The viewer can seek anywhere, including past what has downloaded.

**Why this priority**: It is the new value: the shortest time from "I want to watch this" to the picture, for titles no ready source offers.

**Independent Test**: Tap the save row of a film with no Real-Debrid copy; playback starts within 20 s and seeking to the last third plays.

**Acceptance Scenarios**:

1. **Given** a release ready on Real-Debrid, **When** the viewer taps the save row, **Then** it plays from Real-Debrid at once.
2. **Given** no ready Real-Debrid release, **When** the viewer taps the save row, **Then** the same release starts on Real-Debrid and on our server together, and the video plays from our server while it downloads.
3. **Given** a copy that is downloading, **When** the viewer seeks past the downloaded part, **Then** playback continues from the new position without waiting for the download to get there.
4. **Given** nothing can start within 20 s, **When** the viewer taps, **Then** the "Saving" clip plays and the save keeps going.
5. **Given** a save made earlier, **When** the viewer taps the same row again (Continue Watching included), **Then** it plays the copy that is ready, Real-Debrid first.

---

### User Story 2 - Every source, one pick (Priority: P1)

A save looks at every **Source** at once: the torrent sites behind AIOStreams and Zamunda, plus AlaBala and Internet Archive, and ranks their releases together with the usual pick rules.

**Why this priority**: Titles that only one source carries, such as Bulgarian dubs on AlaBala, become watchable.

**Independent Test**: Save a title that only AlaBala carries; the copy comes from AlaBala.

**Acceptance Scenarios**:

1. **Given** releases from several sources, **When** a save picks, **Then** the best by the pick rules wins whatever its source.
2. **Given** two fitting torrents for our server, one with 5+ seeders and one with fewer, **When** a save picks, **Then** it takes the one with 5+ seeders.
3. **Given** an AlaBala release, **When** it is picked, **Then** it goes only to our server and never to Real-Debrid or a player that does not seed.

---

### User Story 3 - Save and follow for later (Priority: P2)

A viewer saves a film or episode, or follows a season, to watch later. Episodes of a followed season are saved as they air.

**Why this priority**: Existing behaviour that must keep working.

**Independent Test**: Follow a running season; an episode that airs later becomes a copy without a tap.

**Acceptance Scenarios**:

1. **Given** a followed season, **When** an episode airs, **Then** it is saved in the background.
2. **Given** a save with no copy anywhere, **When** 14 days pass, **Then** its row says "No copy found" and offers "Try again".

---

### User Story 4 - Disk stays in bounds and private trackers stay happy (Priority: P2)

Copies on our server go when they are no longer needed, but never before AlaBala's seeding rule is met.

**Why this priority**: Our disk is limited, and three seeding misses lose the AlaBala account its downloads.

**Independent Test**: Remove an AlaBala save after 1 hour of seeding; the copy stays until 72 hours of seeding or ratio 1, then goes.

**Acceptance Scenarios**:

1. **Given** a copy on our server and the same release ready on Real-Debrid, **When** nobody is playing the server copy, **Then** the server copy is removed and later plays come from Real-Debrid.
2. **Given** an AlaBala copy that has seeded less than 72 hours and below ratio 1, **When** its last saver removes it, the cleanup runs or the cap is passed, **Then** it stays until one of the two is reached.

### User Story 5 - The row tells the state (Priority: P2)

A viewer opens a saved film or episode and its "Our server" row says, as of that moment, whether a tap plays now, plays while saving or must wait, how far each copy has downloaded with its torrent detail, and where a ready copy lives. Opening the page again shows the newer state.

**Why this priority**: Today the row says only "Saving 34%", so a viewer cannot tell whether to tap now or come back later. Settled in a grilling session on 2026-12-29.

**Independent Test**: Save a film that downloads to our server; open its page twice a minute apart; the second opening shows more downloaded, with speed, time left, seeds and peers.

**Acceptance Scenarios**:

1. **Given** a copy downloading to our server, **When** Viktor opens the page, **Then** the row shows whether a tap plays now, the downloaded and total size with percent, speed, time left, and connected seeds and peers out of the swarm's.
2. **Given** a copy downloading on Real-Debrid, **When** Viktor opens the page, **Then** the row shows its percent and speed on its own line.
3. **Given** an AlaBala or Internet Archive copy downloading in order, **When** Viktor opens the page, **Then** the row says how many minutes from the start are ready to watch.
4. **Given** a ready copy, **When** Viktor opens the page, **Then** the row says where it plays from (Real-Debrid or our server) and its source; an AlaBala copy also shows its seeding duty (hours of 72, ratio).
5. **Given** any of these states, **When** emo opens the page, **Then** his row keeps two short lines and the coloured second line carries the state in Bulgarian.

---

### Edge Cases

- Real-Debrid refuses the release: the server copy carries on alone and stays.
- The server copy finishes before Real-Debrid: it plays from our server until Real-Debrid is ready.
- A viewer is playing the server copy when Real-Debrid becomes ready: the server copy stays until that play ends.
- An AlaBala release is a season pack: it is not taken, since the whole pack would owe seeding.
- Files in the title folder that belong to another qBittorrent category (such as Viktor's own AlaBala torrents): shown and played, never stopped or deleted.
- An AlaBala or Internet Archive copy can play only about a minute after its first and last pieces arrive, until our share has the bytes; a tap in that minute plays the "Saving" clip.
- A server copy's torrent has no seeders: after 6 hours without a byte it is dropped and the save picks another release (found 2026-12-29: three saves sat at 0% for up to 23 days).
- qBittorrent keeps a server copy queued or stopped and never starts it: the 6 hours do not run while it waits, but only for 14 days from the copy's creation; after that they run, so the copy is dropped at most 14 days and 6 hours after the newest of our copies in that torrent was made. The same holds for a stop caused by a local fault (a full disk or a file error), which is not a dead torrent. qBittorrent dropping the torrent it was given counts as no bytes too. A copy with every byte in is never dropped.
- Two accounts want different releases of one title (a Bulgarian dub and the original): each has its own copy.

## Requirements *(mandatory)*

### Functional Requirements

- **rows.every-title**: Every film and episode in any Stremio catalog MUST show the save rows on the shared account and on emo's account (emo's through the home-network host).
- **rows.one-url**: The save row and the status row it becomes, while saving and once saved, MUST share one URL per account and video, so Continue Watching replays it.
- **rows.state-fresh**: The status row MUST be built from the copies' state at the moment Stremio asks for the rows, so each opening of the page shows the current state.
- **rows.state-playable**: The status row's first line MUST say whether a tap plays now, plays while still saving, or must wait, and for a wait when play can start if that is known.
- **rows.state-download**: For each copy still downloading, the status row MUST show its download state: on our server the downloaded and total size, percent, speed, time left, and connected seeds and peers out of those in the swarm; on Real-Debrid its percent and speed.
- **rows.state-in-order-ready**: For an AlaBala or Internet Archive copy downloading in order, the status row MUST show how many minutes from the start are ready to watch.
- **rows.state-where**: For a ready copy, the status row MUST say where it plays from and its source; an AlaBala copy still owing seeding MUST also show hours seeded of 72 and its ratio. Other copies show no seeding detail.
- **rows.state-emo-short**: emo's status row MUST keep two short lines (quality, language and size; then one coloured line) with the state in Bulgarian on the coloured line.
- **rows.state-scope**: The Save, Follow, Try again and Remove rows and the "Saved" shelf MUST stay as they are.
- **tap.plays**: A tap on the save row MUST save the video and start playing it as soon as a copy can play.
- **tap.clip-after-20s**: When no copy can start within 20 s of a tap, the tap MUST play the "Saving" clip instead, and the save MUST carry on.
- **follow.airs**: A Follow MUST save each episode of the season when it airs, look for the next episode number after the last one found, and end after 14 days without it.
- **save.partial-answers**: When a source fails to answer, a tapped save MUST pick from the sources that answered (a viewer is waiting), and a background save MUST search again later instead of keeping a pick from a partial answer.
- **save.retry**: A save with no copy MUST be tried again every 6 hours for 14 days, then show "No copy found" and "Try again". The 14 days count from the save, or from the last time a copy of it was dropped (copy.server-stall-repick), whichever is later.
- **sources.all**: A save MUST consider releases from every source together: AIOStreams' torrent sites and Zamunda, AlaBala and Internet Archive.
- **sources.alabala-never-in-players**: No AlaBala release may reach a player or service that does not seed; AlaBala MUST NOT be added to AIOStreams.
- **pick.order**: The pick MUST prefer 1080p, then 2160p, 720p and 480p, the largest file up to 6 GB, and for emo a release with Bulgarian audio first.
- **pick.title-names**: A release MUST count as the title when its file name carries the title's English name, its Bulgarian or original name, or the Bulgarian name written in Latin letters (so "1952.Ivan.i.Aleksandra" is "1952: Иван и Александра", English "Ivan and Alexandra").
- **pick.skip-dead**: A torrent whose source reports 0 seeders MUST NOT be picked; a torrent with an unknown count may be.
- **pick.seeders**: For a copy on our server, a torrent with 5 or more seeders MUST beat one with fewer when both fit the other rules.
- **pick.alabala-no-packs**: An AlaBala episode MUST come from a single-episode release, never a season pack.
- **copy.rd-ready-first**: A release ready on Real-Debrid MUST play from Real-Debrid at once.
- **copy.both-at-once**: When no ready Real-Debrid release exists, the picked torrent MUST go to Real-Debrid and to our server at the same time.
- **copy.server-stall-repick**: A server copy that gains no bytes for 6 hours MUST be dropped and its release never picked again for that video. Bytes gained by any of our copies in the same torrent count, and the 6 hours do not run while qBittorrent is queued, stopped or checking the torrent, for at most 14 days from the copy's creation; when no other copy of the save is on its way, the save MUST pick again at once. An AlaBala copy that has downloaded anything is excepted (dropping it would miss its seeding).
- **copy.prowlarr-server-only**: A release from AlaBala or Internet Archive MUST go to our server only (AlaBala must seed; Internet Archive torrents rely on archive.org's own seeding, and Real-Debrid adds little for them).
- **watch.while-saving**: A copy on our server MUST be playable while it downloads, including seeks past the downloaded part, which fetch that part first.
- **watch.prowlarr-in-order**: A copy from AlaBala or Internet Archive that is downloading MUST play in download order, and a seek past the downloaded part waits for it.
- **watched.ninety-percent**: An account has watched a copy when its own URL delivered bytes past 90% of the file; requests that start in the last 2% do not count.
- **cleanup.rd-replaces-server**: When a save's Real-Debrid copy is ready, its server copy MUST be removed once nobody is playing it, AlaBala copies excepted.
- **cleanup.after-watched**: A server copy MUST be removed 7 days after every saver watched it, or when its last saver removes it.
- **cleanup.cap**: Server copies MUST stay under 300 GB, removing copies every saver watched first, then the oldest.
- **cleanup.rd-kept**: Real-Debrid copies MUST never be deleted.
- **cleanup.alabala-seeds-first**: An AlaBala copy MUST NOT be removed before it has seeded 72 hours or reached ratio 1, and MUST stop seeding at the first of the two; a removal that has to wait MUST happen later by itself.
- **cleanup.other-categories-untouched**: Torrents in qBittorrent categories other than the saves' own MUST never be stopped, limited or deleted.
- **adopt.existing-files**: Video files placed in a title's folder by hand MUST become copies and play.
- **limits.none-of-our-own**: Saves MUST NOT add a download limit of their own beyond qBittorrent's settings.

### Key Entities

- **Save**: one account's wish to watch one film or episode; made by a tap or a Follow.
- **Copy**: the file of one release in one place, Real-Debrid or our server; a save has one, or one of each while Real-Debrid catches up.
- **Source**: where a release can come from; private sources (AlaBala) carry seeding duties.
- **Saver**: an account attached to a copy; a copy can have several.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **outcome.start-under-20s**: For a release with 5+ seeders and no Real-Debrid copy, playback starts within 20 s of the tap.
- **outcome.seek-under-10s**: Seeking to any point of a copy that is still downloading resumes playback within 10 s (AlaBala excepted).
- **outcome.no-alabala-misses**: Zero AlaBala seeding reminders or warnings caused by saves.
- **outcome.one-copy-steady**: Once Real-Debrid has a release, the save holds one copy (on Real-Debrid) within one cleanup pass after playback ends.
- **outcome.rows-current**: A status row never shows a download state older than 30 s at the moment the page opens.
- **outcome.cap-held**: Server copies never exceed 300 GB for longer than one cleanup pass, except AlaBala copies still owing seeding.

## Assumptions

- Our Stremio streaming server in Sofia, which already relays torrent playback to London, plays copies while they download; qBittorrent keeps the lasting copy (qBittorrent cannot fetch the part being seeked to first).
- Downloading the same torrent twice while watching (streaming server and qBittorrent) is acceptable.
- Viktor accepted the disk-load risk of having no download limit of our own (the R730 disk pair shared with etcd).
- Accounts in scope: the shared account and emo's; others need a new account entry.
- Pick limits (6 GB, 1080p first) and the 300 GB cap stay as they are.
- Internet Archive releases follow AlaBala's path (our server only, in order): found while planning, because their torrents need archive.org's tracker list and web seed, which only the .torrent file carries.
