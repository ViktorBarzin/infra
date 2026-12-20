# Feature Specification: Stremio unwatchable marks

**Feature Branch**: `wizard/stremio-marks`

**Created**: 2026-12-20

**Status**: Implemented

**Input**: User description: "Some movies appear on the list but have no sources. Can we highlight they are not available beforehand, before opening the stream? Show Real-Debrid or torrent sources that have some active peers. Only sources that can't be watched should be highlighted." Later: "All accounts should be covered by this setup."

Code: `stacks/servarr/aiostreams/files/catalog_marks.py` (sidecar `catalog-marks` in the AIOStreams pod). Tests: `test_catalog_marks.py`; each test's docstring names the IDs it covers.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - A title nobody can watch looks different in the rows (Priority: P1)

Viktor or emo browses a movie or series row on either household Stremio account (IMDB Top 250, Criterion, Cinemeta Popular, Netflix and the others). A title that has no Real-Debrid stream and no torrent with a seeder shows a dimmed grey poster with a red "NO SOURCES" band. Every other title looks as before.

**Why this priority**: This is the whole feature.

**Independent Test**: Record a title as unwatchable and serve a catalog that holds it. Its poster URL points at the marked poster; the other posters are unchanged.

**Acceptance Scenarios**:

1. **Given** a title recorded as unwatchable, **When** a row holding it is served, **Then** its poster is the marked poster of its original image.
2. **Given** a title recorded as watchable, or not yet checked, or checked with an unsure result, **When** a row holding it is served, **Then** its poster is unchanged.

---

### User Story 2 - The check matches what the stream list would offer (Priority: P1)

A background worker checks each title that a row has shown. A title is watchable when Viktor's main AIOStreams config returns a playable row, or when the "p2p" variant returns a torrent with at least one seeder. Before a title is marked, variant "bg-rows" (emo's rows, which add the Zamunda BG archive) is asked too.

**Independent Test**: Feed the check fake AIOStreams answers and fake tracker counts.

**Acceptance Scenarios**:

1. **Given** the main config returns a Real-Debrid row, **Then** the title is watchable and no torrent lookup is made.
2. **Given** no Real-Debrid row and a torrent row showing "👥 4", **Then** the title is watchable.
3. **Given** no Real-Debrid row and torrent rows without a peer count, **When** a tracker reports a seeder for one of them, **Then** the title is watchable.
4. **Given** only "Removal Reasons" rows and torrents with no seeders, or no torrents, **Then** the title is unwatchable.
5. **Given** an AIOStreams error row (such as "Rate Limit Exceeded"), an upstream error, or no tracker answering, **Then** the result is unsure and the title stays unmarked.
6. **Given** a series, **Then** the check asks for its first episode.
7. **Given** no Real-Debrid row and no seeded torrent, **When** variant "bg-rows" returns a playable row, **Then** the title is watchable; when it fails or returns an error row, the result is unsure.

## Requirements *(mandatory)*

### Functional Requirements

- **check.debrid-row**: A playable row from the main AIOStreams config makes a title watchable.
- **check.seeded-torrent**: A torrent row from variant "p2p" whose description shows one or more peers makes a title watchable.
- **check.tracker-scrape**: For torrent rows without a peer count, the public UDP trackers are scraped (BEP 15); one seeder on any tracker makes the title watchable.
- **check.bulgarian-archive**: A title that would be unwatchable is first asked of variant "bg-rows"; a playable row there makes it watchable. Titles found watchable earlier cost no extra lookup.
- **check.nothing-watchable**: A title with none of these is unwatchable.
- **check.unsure-stays-unmarked**: Error rows, upstream failures and silent trackers give an unsure result, which is never marked and is retried after 30 minutes.
- **check.series-first-episode**: A series is checked on S1E1.
- **marks.only-unwatchable**: Only titles recorded as unwatchable get a marked poster; names and order are unchanged.
- **marks.poster-band**: The marked poster is the original image in dimmed grey with a red "NO SOURCES" band across the middle.
- **rows.same-titles**: The addon serves the movie and series catalogs of the addon it wraps, including those with a required extra that offers options (the year of Cinemeta "New"); the upstream addon keeps the others (Cinemeta "Last videos" and "Calendar videos", whose required extra the client fills, and AIOStreams "RealDebrid").
- **rows.queue-shown-titles**: Every IMDb title a row shows joins the check queue; unchecked titles go first, newest IMDb id first, because new releases most often have no source.
- **store.recheck**: Watchable titles are re-checked after 7 days, unwatchable after 1 day.
- **store.forget**: A title no row has shown for 14 days leaves the queue.
- **store.survives-restart**: Results persist across restarts.
- **rows.household-accounts**: Both household accounts, the shared `stremio@viktorbarzin.me` and emo's `emostremio@viktorbarzin.me`, show the wrapped rows in place of the original ones. Both share one result per title.
- **check.pace**: The worker checks one title every 8 seconds, below AIOStreams' own rate limit.

## Success Criteria *(mandatory)*

- **outcome.marked-before-opening**: On the shared account, a row title with no Real-Debrid row and no seeded torrent shows the marked poster within a day of first appearing in a row.
- **outcome.marked-on-every-account**: The same holds on emo's account, for titles that the Zamunda BG archive does not have either.

## Assumptions

- Scope is the two household accounts. Friends set up through the setup page use their own accounts and public addons, and are not wrapped.
- One result per title covers both accounts. A title only the Zamunda BG archive has stays unmarked on the shared account too, though that account has no Zamunda rows; such titles are rare in these rows, and a second result per account would double the lookups.
- The rows of TMDB search, YouTube and Public Domain Movies on emo's account are not wrapped: search needs typed text, YouTube has no movies, and Public Domain Movies plays from its own archive.
- "Our server", "On the tablet", Formulio and Sports Streams rows are not wrapped: their titles are always playable or not IMDb titles.
