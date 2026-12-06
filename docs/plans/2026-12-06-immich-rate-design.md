---
status: done
plan: true
---

# Immich Rate: rate photos on a phone with one drag

A review needs the best photos, but almost no photos in Immich have a rating today. Immich Rate is a phone web page where a person rates their own photos with one drag. Reels and immich-memories then pick by that rating.

## In numbers

```numbers
caption: Immich database, 2026-12-06. Time assumes 2 seconds a photo, before bursts are grouped.
rows:
  - {label: Viktor's photos with a rating, before: "12 of 67,332", after: "all, over time"}
  - {label: Anca's photos with a rating, before: "260 of 86,572", after: "all, over time"}
  - {label: Viktor's new photos a week (2026 rate), before: "about 450", after: "about 15 minutes to rate"}
  - {label: Time to rate the backlog of Viktor once, before: "not started", after: "about 37 hours", better: false}
```

## The system, with the change on it

```topology
caption: Immich Rate writes ratings into Immich. Reels and immich-memories read them.
direction: TD
groups:
  - {id: phone, label: Phone}
  - {id: cluster, label: Cluster}
  - {id: build, label: Build}
nodes:
  - {id: safari, label: Safari web page, group: phone, state: same}
  - {id: authentik, label: Authentik forward auth, group: cluster, state: same}
  - {id: rate, label: immich-rate, note: "fork of immich-swipe, nginx with /api proxy", group: cluster, state: new, risk: medium}
  - {id: immich, label: Immich server v3.4.2, note: stores rating 1-5 and the reject tag, group: cluster, state: same}
  - {id: reels, label: Reels worker, note: rating first in best picking, group: cluster, state: changed, risk: low}
  - {id: memories, label: immich-memories, note: own build, rating first in ranking, group: cluster, state: changed, risk: low}
  - {id: gha, label: GitHub Actions to ghcr, group: build, state: same}
  - {id: frames, label: ImmichFrame frames, scope: out}
edges:
  - {from: safari, to: authentik, label: sign in}
  - {from: authentik, to: rate, state: new}
  - {from: rate, to: immich, state: new, label: "search, PUT /assets rating"}
  - {from: reels, to: immich, state: changed, label: reads rating}
  - {from: memories, to: immich, state: changed, label: reads rating}
  - {from: gha, to: rate, state: new, label: image}
  - {from: gha, to: memories, state: new, label: image}
  - {from: frames, to: immich}
checks:
  - {node: rate, text: "Live page loads behind Authentik on the real iPhone and at phone size; the /api proxy reaches Immich", status: passed}
  - {node: rate, text: "Drag to 4 stars, reject a burst, skip and undo send the right writes (phone-size browser, fake Immich)", status: passed}
  - {node: rate, text: "First rating on the real iPhone with a real key", status: open}
  - {node: rate, text: "Album, date range and person queues send the filters from this plan (81 unit tests)", status: passed}
  - {node: reels, text: "Unit tests: 5 stars ranks first in best picking, a reject behaves like junk (159 worker tests); deployed", status: passed}
  - {node: reels, text: "A real cut puts a 5-star photo before an unrated one from the same moment", status: open}
  - {node: memories, text: "Unit tests: a rating-5 photo ranks like a favourite, a rejected photo only fills gaps (22 tests); pod runs the fork image", status: passed}
left_out:
  - Upstream PRs to immich-swipe
  - A server or database for Immich Rate
  - A best-of album and a weekly reminder
  - Rating filters on the frames
  - Videos
```

## How rating works

A person drags across the photo. The value snaps to one of six positions. Release saves the value, and a release near the centre does nothing.

| Drag | Stored in Immich | Favourite |
|---|---|---|
| Left of centre | tag `Immich Rate/Rejected`, no rating | off |
| Right, 1st to 5th step | 1 to 5 stars | on only at 5 |
| Flick down | none (skip, comes back later) | unchanged |
| Tap | opens the burst | unchanged |

A **burst** is a run of photos taken less than 5 seconds apart. The page shows the first photo of the burst. The photo the person rates gets the value, and its unrated burst-mates are rejected. A tap shows all photos of the burst, so the person can rate a different one. The undo button restores the old rating and favourite of every photo that the last action changed.

The **queue** shows unrated, unfavourited photos only, newest first. The default queue is the whole library, so the last week comes first and the backlog follows year by year. A person can pick one album, one date range or one person instead. A re-rate switch also shows rated photos with their stars, and it turns burst grouping off. An oldest-first switch reverses the order. Each device keeps its last choice in the browser.

> [!NOTE]
> The page sends one filter to `POST /search/metadata`: `rating: {eq: null}`, `isFavorite: {eq: false}`, `type: {eq: IMAGE}`.
> A picked source adds `albumIds`, `personIds` or `takenAt`. Immich v3.4.2 supports all of them.
> The filter also has `tagIds: {none: [reject tag]}`, so rejected photos stay out.

> [!IMPORTANT]
> Amendment, 2026-12-06: a reject is the tag `Immich Rate/Rejected`, not rating -1.
> Immich v3.4.2 takes -1 through `PUT /assets`. After each write it writes the sidecar file and reads it back. That reader accepts only 1 to 5, so -1 becomes "unrated" again within a second.
> A tag survives the read-back, and Immich hides tags until a person turns on Tags.
> Viktor chose the tag over a patch to Immich and over an album, because albums cannot be hidden.
> The 72 rejects made before the change were tagged from their sidecar files.
> Reels and immich-memories still read only rating -1, so they do not see these rejects yet.

## Decisions

```decision
- question: Which tool does the rating?
  options:
    - {name: Fork of immich-swipe, chosen: true}
    - {name: New app on the default stack, note: more code to own}
    - {name: "Immich's own viewer", note: keyboard only, no reject}
  why: "immich-swipe is MIT, 3,795 lines of Vue, already a phone web page with per-user keys."
- question: Do the changes go upstream?
  options:
    - {name: "No, our fork only", chosen: true}
    - {name: Upstream PRs, note: "the slider replaces swipe-to-trash, which upstream users rely on"}
  why: Viktor chose a fork that we own.
- question: What does a drag store?
  options:
    - {name: "Snap to reject or 1-5 stars", chosen: true}
    - {name: "0-100 score in our own database", note: every reader would need it}
  why: Immich stores only -1, 1-5 or none, and every reader already reads Immich.
- question: What happens to the rest of a burst?
  options:
    - {name: "Unrated burst-mates get -1", chosen: true}
    - {name: Burst-mates copy the rating}
    - {name: Burst-mates stay unrated}
  why: One keeper for each burst, and the queue never shows the burst again.
- question: How do existing marks count?
  options:
    - {name: "Favourite equals 5 stars, any rating counts as rated", chosen: true}
    - {name: Start over}
  why: Nobody rates a photo twice. Readers treat an unrated favourite as 5.
- question: Can a rejected photo appear in a film?
  options:
    - {name: "Only to fill a gap, like junk", chosen: true}
    - {name: "Never, like an exclusion"}
  why: A short trip can still fill its slots.
- question: Who can open immich-rate?
  options:
    - {name: "Any Immich user, with their own API key", chosen: true}
    - {name: Viktor and Anca only}
  why: "Authentik groups Home Server Admins and Home Users, the same groups that open Immich. Viktor and Anca have their keys on the server and paste nothing."
```

## Order of work

```timeline
caption: Every step is reversible. The ratings that people write are their own data and stay.
steps:
  - {when: Step 1, what: "Fork immich-swipe to Forgejo viktor/immich-rate; GitHub mirror and GHA build to ghcr (offinfra-onboard)", rollback: archive the repo}
  - {when: Step 2, what: "Slider, bursts, queue picker, undo, tests; remove swipe-to-trash", rollback: revert commits}
  - {when: Step 3, what: "Infra stack immich-rate, Authentik entry, Uptime Kuma monitor, docs", rollback: destroy the stack}
  - {when: Step 4, what: "Reels: rating first in best picking, rejects as junk", rollback: revert and redeploy}
  - {when: Step 5, what: "immich-memories: Forgejo fork, rating in ranking_key, GHA image, stack points at it", rollback: set the upstream tag again}
  - {when: Step 6, what: "Check on the real iPhone and on real cuts", rollback: none needed}
```

## Configuration

```config
- {key: host, where: stacks/immich-rate/main.tf, old: "none", new: "immich-rate.viktorbarzin.me"}
- {key: allowed_groups, where: stacks/immich-rate/main.tf, old: "none", new: "Home Server Admins, Home Users"}
- {key: IMMICH_URL, where: immich-rate Deployment, old: "none", new: "http://immich-server.immich:2283"}
- {key: IMMICH_RATE_USER_KEYS, where: immich-rate Deployment, old: "none", new: "Vault secret/immich-rate user_keys: Viktor's and Anca's keys, added by nginx from X-authentik-email"}
- {key: image, where: stacks/immich-memories/main.tf, old: "ghcr.io/sam-dumont/immich-memories:1.0.0", new: "ghcr.io/viktorbarzin/immich-memories:<sha8>"}
```

## Commands

```sh
scripts/offinfra-onboard immich-rate --clone ~/code/immich-rate --visibility public --namespace immich-rate --deploy 'immich-rate=immich-rate'
homelab tf apply immich-rate
homelab tf apply immich-memories
homelab ios shot rate.png --url https://immich-rate.viktorbarzin.me
```
