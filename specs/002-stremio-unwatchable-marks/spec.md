# Feature Specification: Stremio unwatchable marks

**Feature Branch**: `wizard/stremio-marks`

**Created**: 2026-12-20

**Status**: Implemented

**Input**: User description: "Some movies appear on the list but have no sources. Can we highlight they are not available beforehand, before opening the stream? Show Real-Debrid or torrent sources that have some active peers. Only sources that can't be watched should be highlighted."

Code: `stacks/servarr/aiostreams/files/catalog_marks.py` (sidecar `catalog-marks` in the AIOStreams pod). Tests: `test_catalog_marks.py`; each test's docstring names the IDs it covers.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - A title nobody can watch looks different in the rows (Priority: P1)

Viktor browses a movie or series row on the shared Stremio account (IMDB Top 250, Criterion, Cinemeta Popular, Netflix and the others). A title that has no Real-Debrid stream and no torrent with a seeder shows a dimmed grey poster with a red "NO SOURCES" band. Every other title looks as before.

**Why this priority**: This is the whole feature.

**Independent Test**: Record a title as unwatchable and serve a catalog that holds it. Its poster URL points at the marked poster; the other posters are unchanged.

**Acceptance Scenarios**:

1. **Given** a title recorded as unwatchable, **When** a row holding it is served, **Then** its poster is the marked poster of its original image.
2. **Given** a title recorded as watchable, or not yet checked, or checked with an unsure result, **When** a row holding it is served, **Then** its poster is unchanged.

---

### User Story 2 - The check matches what the stream list would offer (Priority: P1)

A background worker checks each title that a row has shown. A title is watchable when Viktor's main AIOStreams config returns a playable row, or when the "p2p" variant returns a torrent with at least one seeder.

**Independent Test**: Feed the check fake AIOStreams answers and fake tracker counts.

**Acceptance Scenarios**:

1. **Given** the main config returns a Real-Debrid row, **Then** the title is watchable and no torrent lookup is made.
2. **Given** no Real-Debrid row and a torrent row showing "👥 4", **Then** the title is watchable.
3. **Given** no Real-Debrid row and torrent rows without a peer count, **When** a tracker reports a seeder for one of them, **Then** the title is watchable.
4. **Given** only "Removal Reasons" rows and torrents with no seeders, or no torrents, **Then** the title is unwatchable.
5. **Given** an AIOStreams error row (such as "Rate Limit Exceeded"), an upstream error, or no tracker answering, **Then** the result is unsure and the title stays unmarked.
6. **Given** a series, **Then** the check asks for its first episode.

## Requirements *(mandatory)*

### Functional Requirements

- **check.debrid-row**: A playable row from the main AIOStreams config makes a title watchable.
- **check.seeded-torrent**: A torrent row from variant "p2p" whose description shows one or more peers makes a title watchable.
- **check.tracker-scrape**: For torrent rows without a peer count, the public UDP trackers are scraped (BEP 15); one seeder on any tracker makes the title watchable.
- **check.nothing-watchable**: A title with neither is unwatchable.
- **check.unsure-stays-unmarked**: Error rows, upstream failures and silent trackers give an unsure result, which is never marked and is retried after 30 minutes.
- **check.series-first-episode**: A series is checked on S1E1.
- **marks.only-unwatchable**: Only titles recorded as unwatchable get a marked poster; names and order are unchanged.
- **marks.poster-band**: The marked poster is the original image in dimmed grey with a red "NO SOURCES" band across the middle.
- **rows.same-titles**: The addon serves the movie and series catalogs of the addon it wraps, including those with a required extra that offers options (the year of Cinemeta "New"); the upstream addon keeps the others (Cinemeta "Last videos" and "Calendar videos", whose required extra the client fills, and AIOStreams "RealDebrid").
- **rows.queue-shown-titles**: Every IMDb title a row shows joins the check queue; unchecked titles go first, newest IMDb id first, because new releases most often have no source.
- **store.recheck**: Watchable titles are re-checked after 7 days, unwatchable after 1 day.
- **store.forget**: A title no row has shown for 14 days leaves the queue.
- **store.survives-restart**: Results persist across restarts.
- **check.pace**: The worker checks one title every 8 seconds, below AIOStreams' own rate limit.

## Success Criteria *(mandatory)*

- **outcome.marked-before-opening**: On the shared account, a row title with no Real-Debrid row and no seeded torrent shows the marked poster within a day of first appearing in a row.

## Assumptions

- Scope is the shared account `stremio@viktorbarzin.me`. emo's account is not wrapped.
- "Our server", "On the tablet", Formulio and Sports Streams rows are not wrapped: their titles are always playable or not IMDb titles.
