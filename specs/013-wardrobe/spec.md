# Feature Specification: Wardrobe

**Feature Branch**: `wizard/wardrobe`

**Created**: 2026-12-28

**Status**: Draft

**Input**: User description: "A self-hosted digital wardrobe that catalogues Viktor's clothes from photos and helps him pick outfits, run from the open-source Wardrowbe app at wardrobe.viktorbarzin.me."

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Catalogue clothes from photos (Priority: P1)

Viktor photographs a garment with his phone. The wardrobe stores the photo and fills in the garment's type, colours, pattern and season. With one tap, or for many items at once, it removes the photo's background. Viktor corrects any tag he disagrees with.

**Why this priority**: Every other feature works only on clothes already in the wardrobe.

**Independent Test**: Sign in, add 3 garments from photos, and confirm each shows a cut-out image and tags.

**Acceptance Scenarios**:

1. **Given** Viktor is signed in, **When** he adds a photo of a garment, **Then** the item appears with type, colours, pattern and season filled in.
2. **Given** an item with a photo, **When** Viktor asks to remove its background, **Then** the photo shows only the garment.
3. **Given** an item has a wrong tag, **When** Viktor edits it, **Then** the item keeps his value.
4. **Given** the tagging service fails for a photo, **When** Viktor opens the item, **Then** he sees that tagging failed and can retry it.

---

### User Story 2 - Get a daily outfit suggestion (Priority: P1)

Viktor opens the wardrobe in the morning and sees an outfit made only of clothes he owns. The outfit suits today's weather where he is and the occasion he picks.

**Why this priority**: Picking an outfit is the main reason Viktor wants the app.

**Independent Test**: With at least 15 catalogued items, ask for a suggestion for an office day and confirm every piece is owned and suits the weather.

**Acceptance Scenarios**:

1. **Given** a catalogued wardrobe, **When** Viktor asks for an outfit for an occasion, **Then** he gets a complete outfit that uses only his items.
2. **Given** cold or wet weather, **When** Viktor asks for an outfit, **Then** the outfit includes an outer layer and leaves out summer-only items.
3. **Given** the suggestion service fails, **When** Viktor asks for an outfit, **Then** he sees an error and can try again.

---

### User Story 3 - Build and plan outfits (Priority: P2)

Viktor puts outfits together by hand, saves them, and places them on a calendar. He marks what he wore on a day.

**Why this priority**: It covers planning ahead and keeps a wear history, but the wardrobe has value without it.

**Independent Test**: Build an outfit from 3 items, plan it for tomorrow, mark it worn, and confirm the calendar shows it.

**Acceptance Scenarios**:

1. **Given** catalogued items, **When** Viktor combines them and saves, **Then** the outfit is listed with those items.
2. **Given** a saved outfit, **When** Viktor plans it for a date, **Then** the calendar shows it on that date.
3. **Given** a planned outfit, **When** Viktor marks it worn, **Then** each of its items records that wear.

---

### User Story 4 - Use it from the iPhone app (Priority: P2)

Viktor signs in to the wardrobe from the native iPhone app with his household account, at home or away.

**Why this priority**: Photos are taken on the phone, so the phone is where most items are added.

**Independent Test**: On the iPhone, away from the home network, sign in with the household account and add one item.

**Acceptance Scenarios**:

1. **Given** the iPhone app is pointed at the wardrobe address, **When** Viktor signs in with his household account, **Then** he sees his wardrobe.
2. **Given** someone without a household account, **When** they open the wardrobe address, **Then** they cannot see any wardrobe.

---

### User Story 5 - Invite a household member (Priority: P3)

Viktor invites a household member, who then keeps a wardrobe of their own.

**Why this priority**: Viktor is the first user; others join later.

**Independent Test**: Invite a household member, sign in as them, and confirm their wardrobe is separate from Viktor's.

**Acceptance Scenarios**:

1. **Given** a household member with a household account, **When** Viktor invites them and they sign in, **Then** they get their own wardrobe.

---

### Edge Cases

- A photo shows more than one garment: the item is tagged as the main garment, and Viktor can correct it.
- A photo is not a garment: tagging returns low-quality tags or fails, and Viktor can delete the item.
- The wardrobe has too few items for an outfit: the suggestion says so instead of inventing items.
- The wardrobe restarts or moves to another server: items, photos, outfits and history are all still there.
- Weather data is unavailable: suggestions still work and say the weather is unknown.

## Requirements *(mandatory)*

### Functional Requirements

- **access.household-only**: The wardrobe MUST be reachable at `wardrobe.viktorbarzin.me` and MUST show wardrobe data only to people signed in with a household account.
- **access.phone-app-sign-in**: The native iPhone app MUST be able to sign in with the same household account from any network.
- **access.invite-household**: Viktor MUST be able to invite a household member, who then gets a separate wardrobe.
- **item.create-from-photo**: A user MUST be able to add an item from a photo.
- **item.remove-background**: A user MUST be able to remove the background of one item's photo, or of many items at once. Wardrowbe does not do it on upload.
- **item.auto-tags**: The wardrobe MUST fill in type, colours, pattern and season for each new item without manual input.
- **item.edit-tags**: A user MUST be able to change any tag, and the user's value MUST stay.
- **item.tag-failure-visible**: When tagging fails, the item MUST show the failure and offer a retry. A missing tag MUST never look like a finished item.
- **suggest.owned-items-only**: An outfit suggestion MUST use only items the user owns.
- **suggest.weather-and-occasion**: An outfit suggestion MUST take the current weather at the user's location and the chosen occasion into account.
- **suggest.in-app-only**: Suggestions MUST appear in the app. The homelab MUST NOT set up any push or email notification channel. A household member can still add a channel of their own in Settings; the app offers no switch to stop that.
- **outfit.build-manual**: A user MUST be able to combine items into an outfit and save it.
- **outfit.calendar**: A user MUST be able to plan an outfit for a date and mark an outfit as worn, and the calendar MUST show both.
- **data.survives-restart**: Items, photos, outfits and wear history MUST survive a restart or a move of the wardrobe.
- **data.backed-up**: Wardrobe data and photos MUST be included in the homelab's backups.
- **ai.single-provider**: Tagging and suggestions MUST go to claude-agent-service. The homelab MUST NOT set up any other AI provider or a local fallback. A household member can still add an AI provider of their own in Settings, and the app then sends it the homelab's AI access token; that token works only inside the cluster. Viktor accepted this on 2026-12-28; upstream request: https://github.com/Anyesh/wardrowbe/issues/435.
- **ops.uptime-check**: An uptime check MUST watch the public address and alert when it is down.

### Key Entities

- **Household Member**: A person who signs in with a household account and owns one wardrobe.
- **Item**: One garment a Household Member owns, with a cut-out photo and tags: type, colours, pattern, season.
- **Outfit**: A saved set of Items that a Household Member wears together.
- **Suggestion**: An Outfit the wardrobe proposes for a given weather and occasion.
- **Wear**: A record that a Household Member wore an Outfit, or an Item, on a date.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **outcome.add-item-under-30s**: Viktor can add an item from a phone photo and see its tags in under 30 seconds.
- **outcome.tags-mostly-right**: At least 9 of 10 new items need no correction to their type.
- **outcome.suggestion-under-30s**: An outfit suggestion appears within 30 seconds of asking.
- **outcome.no-lost-data**: After a restart of the wardrobe, 100% of items, photos and outfits are still present.
- **outcome.outsiders-blocked**: A visitor without a household account sees no wardrobe data.

## Assumptions

- claude-agent-service is metered at about $0.05 per call on the agent pool's seat. Tagging one item makes 2 calls, the tags and then a description, so about $0.10 per item or about $19 to catalogue 200 items; a suggestion is one call. A failing item costs at most 9 calls. Viktor accepted this 2-call cost on 2026-12-28.
- The wardrobe is the unmodified open-source Wardrowbe app. Features it lacks, such as virtual try-on, are out of scope.
- Household accounts are the existing Authentik accounts. No separate sign-up exists.
- Weather comes from a free public weather service that needs no key.
- The iPhone app comes from the App Store; nothing is built or published for it.
