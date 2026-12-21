# Feature Specification: Viber reader

**Feature Branch**: `wizard/viber-reader`

**Created**: 2026-12-21

**Status**: Draft

**Input**: User description: "Let's set up Viber on the Windows VM. Test it first for my user, with my account, then we'll copy the setup over to emo." Then: "The goal is to allow forwarding messages from emo's Viber for you to process." Then: "Let's build the flow first, test using my account, and once emo's account is unblocked we'll migrate." Settled in chat on 2026-12-21: Viber runs in a Linux pod in the cluster, reads are on demand, and any chat can be read by name.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Claude reads a chat on demand (Priority: P1)

Viktor forwards one or more Viber messages to a chat, for example his own notes chat, and asks his Claude session to process them. The session runs `homelab message read --via viber --to "<chat name>"` and gets the last messages of that chat, oldest first. Each line shows the time, the sender and the text. A forwarded message is marked as forwarded. A photo, file or voice note is saved as a file and printed as its path.

**Why this priority**: This is the whole feature. Linking and access exist to make this read possible.

**Independent Test**: Give the reader a saved Viber message store with known chats and messages. Run the read and compare the printed lines.

**Acceptance Scenarios**:

1. **Given** a chat named "Notes" with 30 messages, **When** the user runs read with `--to Notes --limit 5`, **Then** the 5 newest messages print, oldest first, each with its time, sender and text.
2. **Given** a message that was forwarded from another chat, **When** it is printed, **Then** its line carries a forwarded mark.
3. **Given** a message with a photo, **When** it is printed, **Then** the photo is saved under the caller's Viber media folder and the line shows `[photo] <path>`. A file shows `[file] <path>` and a voice note `[voice <duration>] <path>`.
4. **Given** a media item that Viber has not downloaded, **When** it is printed, **Then** the line shows its kind and "not downloaded" and the read still succeeds.
5. **Given** no chat matches the name, **When** the user runs read, **Then** it fails and prints the names of the chats that exist.
6. **Given** two chats whose names both match, **When** the user runs read, **Then** it fails and prints the matching names, and nothing is read.
7. **Given** a group chat, **When** it is read, **Then** each line shows the sender's name in the group.

---

### User Story 2 - The account owner links Viber once (Priority: P1)

The account owner runs `homelab message link --via viber`. The command shows the Viber login QR code of the owner's pod in the terminal and saves it as a picture. The owner scans it with the phone. The command reports when the account is linked. After a pod restart the account stays linked.

**Why this priority**: No read works until the account is linked.

**Independent Test**: Run link against a pod that shows a QR code, then against a pod that is already linked.

**Acceptance Scenarios**:

1. **Given** an unlinked pod, **When** the owner runs link, **Then** the current QR code prints in the terminal and is saved as a PNG, and the command waits up to 10 minutes for the link.
2. **Given** the owner scans the code, **When** Viber finishes linking, **Then** the command prints "linked" and exits 0.
3. **Given** the QR code on the pod changes while the command waits, **When** it changes, **Then** the command shows the new code.
4. **Given** Viber shows an error or anything else instead of a QR code, **When** the owner runs link, **Then** the command saves a screenshot of Viber's screen, prints its path, and exits non-zero. It never presses a refresh or retry button.
5. **Given** a linked pod, **When** the owner runs link, **Then** it prints "already linked" and exits 0.
6. **Given** a linked pod that restarts, **When** it is running again, **Then** reads work without a new scan.

---

### User Story 3 - Each user reads only their own account (Priority: P2)

Each Viber account has its own pod. A user reads and links only the pod of their own account. The first account is Viktor's. A second account, emo's, is added later as one more entry with its own access.

**Why this priority**: The first build has one account. The rule matters once a second account is added.

**Independent Test**: Run read as a user who has no Viber account, and as one user against another user's account.

**Acceptance Scenarios**:

1. **Given** a user with no Viber account, **When** they run read or link, **Then** it fails with "no Viber account for <user>".
2. **Given** two accounts, **When** user A runs read, **Then** the command reads only A's pod, and A has no access to B's pod or its stored data.

---

### Edge Cases

- The pod is not linked yet: read fails with "Viber is not linked; run homelab message link --via viber".
- Viber restarted and has not opened its message store yet: read waits up to 60 seconds, then fails with "Viber is starting".
- The message store cannot be opened with the captured key: read fails with "cannot open the Viber message store" and names no key material.
- Viber was unlinked from the phone: read and link report that the device is logged out.
- `--limit` is missing: 20 messages print. `--limit` above 500 is refused.
- `send` or `contacts` with `--via viber`: refused with "Viber is read-only".
- A message deleted for everyone prints as "[deleted]".

## Requirements *(mandatory)*

### Functional Requirements

- **read.last-n-oldest-first**: Read prints the last N messages of the named chat, oldest first. N comes from `--limit`, default 20, maximum 500.
- **read.line-format**: Each message line shows the local time (Europe/London for Viktor's account; the account's time zone in general), the sender name, and the text. Messages the owner sent show "me" as the sender.
- **read.forwarded-mark**: A forwarded message carries a forwarded mark on its line.
- **read.media-saved**: Photos, videos, files and voice notes are copied to the caller's Viber media folder, mode 700 for folders and 600 for files, and printed as their path with their kind. A media item already saved is not copied again.
- **read.media-missing**: A media item Viber has not downloaded prints its kind and "not downloaded"; the read still succeeds.
- **read.deleted**: A message deleted for everyone prints as "[deleted]".
- **read.chat-by-name**: `--to` matches a 1:1 contact name or a group name, case-insensitive. An exact match wins over a partial match.
- **read.unknown-chat-lists-names**: No match fails and prints the chat names that exist, newest activity first.
- **read.ambiguous-chat**: More than one partial match and no exact match fails and prints the matching names.
- **read.read-only**: The reader never sends, reacts, marks as read, or changes Viber's data. `send` and `contacts` with `--via viber` are refused.
- **read.not-linked**: A read on an unlinked pod fails and tells the user to run link.
- **link.shows-qr**: Link prints the pod's current login QR code in the terminal and saves it as a PNG under the caller's Viber folder.
- **link.follows-qr-change**: While waiting, link shows each new QR code that the pod displays.
- **link.reports-linked**: Link prints "linked" and exits 0 when the account links, and "already linked" when it was linked before.
- **link.no-auto-refresh**: Link never presses a button in Viber. When Viber shows no QR code and is not linked, link saves a screenshot of Viber's screen, prints its path, and exits non-zero.
- **link.wait-limit**: Link waits at most 10 minutes for a scan, then exits non-zero.
- **key.memory-only**: The message store key is captured from the running Viber process. It is kept only in memory or in a memory-backed file inside the pod. It is never written to a persistent volume, a log, Vault, or the repo, and no command prints it.
- **profile.survives-restart**: The Viber profile lives on a persistent encrypted volume, so a restart keeps the account linked.
- **access.own-account-only**: A user reads and links only the pod mapped to their own OS user. A user with no mapping is refused.
- **access.one-pod-per-account**: Each account runs in its own pod with its own volume. A new account is one new entry in the account map.
- **build.pinned-viber**: The pod runs one pinned Viber build, checked against its SHA-256. A build with another checksum fails.
- **state.declared**: The pod, its volume and its access rules are declared in OpenTofu.

### Key Entities

- **Viber account**: One phone number linked to one pod. Has an owner (an OS user on the devvm), a time zone, and a link state: not linked, linked, logged out.
- **Chat**: A 1:1 conversation or a group. Has a name and a time of last activity.
- **Message**: Belongs to a chat. Has a time, a sender, a direction (received or sent), text, a forwarded flag, and an optional media item.
- **Media item**: A photo, video, file or voice note. Has a kind, a downloaded flag and, when saved, a path.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **outcome.read-under-10s**: A read of 20 messages from a linked pod returns in under 10 seconds.
- **outcome.forwarded-text-intact**: A message forwarded to a chat reads back with the same text, character for character, including Cyrillic and emoji.
- **outcome.link-one-scan**: The owner links an account with one scan of the QR code.
- **outcome.restart-no-rescan**: After 3 pod restarts in a row, reads still work with no new scan.
- **outcome.no-key-at-rest**: A search of the persistent volume, the pod logs and the repo finds the message store key 0 times.

## Assumptions

- Viktor's account is the first and test account. emo's account moves to its own pod after Viber lifts the activation block on his number; that migration is a later change to this spec.
- Viber has no free API for personal accounts. The pod is a linked desktop device of the owner's phone, so each account owner scans once.
- The phone stays the primary device. If it removes the desktop device, the owner links again.
- Media appears in the store only after Viber Desktop downloads it. The reader does not ask Viber to download media.
- Voice notes are not transcribed in this version.
- The pod leaves the cluster through the home internet connection, the same address Viber already sees from the owner's other desktops.
