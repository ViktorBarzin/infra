# Feature Specification: Viber messaging

**Feature Branch**: `wizard/viber-reader`

**Created**: 2026-12-21

**Status**: Draft (revision 2: Windows host)

**Input**: User description: "Let's set up Viber on the Windows VM. Test it first for my user, with my account, then we'll copy the setup over to emo." Then: "The goal is to allow forwarding messages from emo's Viber for you to process." Then: "The goal is to be able to read and send messages over Viber using the least amount of resources." Revision 2, after Viber for Linux failed to link for two accounts: "Let's use Windows. We need an easy way for the agents to read and write to Viber. We can even write a small Windows app to smooth this, so we don't have to take screenshots." Settled in chat on 2026-12-21: one small app on the Windows VM does all Viber work and answers over an HTTP API on the LAN with a per-account token; Viber starts on demand and quits when idle; sends go out at once, text and files, to 1:1 chats and groups; the VM signs the account's Windows user in by itself after a reboot; the Linux pod is removed.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Claude reads a chat on demand (Priority: P1)

Viktor forwards one or more Viber messages to a chat, for example his own notes chat, and asks his Claude session to process them. The session runs `homelab message read --via viber --to "<chat name>"` and gets the last messages of that chat, oldest first. Each line shows the time, the sender and the text. A forwarded message is marked as forwarded. A photo, file or voice note is saved as a file and printed as its path.

**Why this priority**: Reading is half of the goal.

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

### User Story 2 - Claude sends a message or a file as the owner (Priority: P1)

The owner asks Claude to reply in a Viber chat. The session runs `homelab message send --via viber --to "<chat>" "<text>"`, or adds `--file <path>` to send a photo or document. The message goes out at once from the owner's account, with no prompt. The command reports success only when Viber has recorded the message as sent in the named chat.

**Why this priority**: Viktor named reading and sending as the goal.

**Independent Test**: Send to a test chat through a fake Viber window that records what was typed and adds an outgoing message to a fixture store.

**Acceptance Scenarios**:

1. **Given** a chat named exactly "Notes", **When** the owner runs send, **Then** the text goes out with no prompt and the command prints "sent".
2. **Given** `--dry-run`, **When** the owner runs send, **Then** the chat is resolved and printed and nothing is sent.
3. **Given** the message was sent, **When** an outgoing message with the same text appears in that chat in the store within 30 seconds, **Then** send prints "sent" and exits 0; otherwise it exits non-zero with "not confirmed".
4. **Given** `--to` matches no chat exactly, **When** the owner runs send, **Then** nothing is sent and the close matches print.
5. **Given** the text was typed into a chat other than the named one, **When** the app checks the store before it presses Send, **Then** it clears the typed text, sends nothing and exits non-zero.
6. **Given** `--file photo.jpg`, **When** the owner runs send, **Then** the photo goes to the chat, with the text as its caption when text is given, and send confirms it in the store.
7. **Given** any send attempt, **When** it ends, **Then** one line is appended to the message audit log with the channel, chat, text, file name and result.

---

### User Story 3 - Viber runs only while it is used (Priority: P2)

Viber Desktop runs only while someone reads or sends. A call starts it. Thirty minutes after the last call it quits. While it is closed only the small app runs. Closing Viber does not unlink it.

**Why this priority**: Viktor asked for the least resources. A linked Viber uses about 315 MB of memory while it runs.

**Independent Test**: Quit Viber, run read, and check that Viber starts and the read succeeds. Leave it idle and check that it quits.

**Acceptance Scenarios**:

1. **Given** Viber is closed, **When** the owner runs read, **Then** the app starts Viber, the command prints "waking Viber", waits until Viber has finished syncing, and then reads.
2. **Given** Viber has had no call for 30 minutes, **When** the idle check runs, **Then** Viber quits.
3. **Given** a message arrived while Viber was closed, **When** Viber starts, **Then** the message is in the store before the read runs.
4. **Given** Viber is running, **When** any call runs, **Then** the 30-minute idle timer restarts.

---

### User Story 4 - The VM comes back by itself (Priority: P2)

After a reboot of the VM, calls work again with nobody at the VM. Windows signs Viktor's user in by itself. emo's user is signed in on demand: the first call that finds his app down signs him in, and his session ends after 4 idle hours (Viktor, 2026-12-25: his session should not hold the VM all the time).

**Why this priority**: Agents call Viber at any time; a reboot must not need Viktor.

**Independent Test**: Reboot the VM and run a read from the devvm.

**Acceptance Scenarios**:

1. **Given** the VM rebooted, **When** it has booted, **Then** Viktor's Windows user is signed in and his app answers.
2. **Given** the app answers after a reboot, **When** the owner runs read, **Then** the read works with no new scan.
3. **Given** emo is not signed in on the VM, **When** emo runs read, **Then** the CLI signs him in, waits for his app, and the read works with no new scan.
4. **Given** emo's session has had no use for 4 hours, **When** the VM's idle check runs, **Then** it signs him out.

---

### User Story 5 - Each user reads only their own account (Priority: P2)

Each Viber account has its own Windows user on the VM, its own Viber, its own app instance on its own port, and its own token. A user reads and sends only through their own account. The first account is Viktor's. emo's account is added later as one more entry; his Viber Desktop was linked in his Windows user on 2026-12-22. An app instance sees and stops only the Viber in its own Windows user's session, never another account's.

**Why this priority**: The first build has one account. The rule matters once a second account is added.

**Independent Test**: Run read as a user who has no Viber account, and call one account's app with another account's token.

**Acceptance Scenarios**:

1. **Given** a user with no Viber account, **When** they run read or send, **Then** it fails with "no Viber account for <user>".
2. **Given** two accounts, **When** A's token is used on B's app, **Then** the app refuses the call.
3. **Given** a call with no token or a wrong token, **When** it reaches the app, **Then** the app refuses it and reads or sends nothing.

---

### User Story 6 - The account owner links Viber (Priority: P3)

Viktor's account is already linked on the VM. A new account, or one the phone has removed, is linked once: `homelab message link --via viber` shows the account's current Viber login QR code in the terminal and as a picture, and reports when the account is linked.

**Why this priority**: Needed again only for emo's account or after the phone removes the device.

**Independent Test**: Run link against a Viber that shows a QR code, then against one that is linked.

**Acceptance Scenarios**:

1. **Given** an unlinked Viber, **When** the owner runs link, **Then** the current QR code prints in the terminal and is saved as a PNG, and the command waits up to 10 minutes.
2. **Given** the owner scans the code, **When** Viber finishes linking, **Then** the command prints "linked" and exits 0.
3. **Given** Viber shows an error or anything else instead of a QR code, **When** the owner runs link, **Then** the command saves a picture of Viber's window, prints its path, and exits non-zero. It never presses a button in Viber.
4. **Given** a linked Viber, **When** the owner runs link, **Then** it prints "already linked" and exits 0.

---

### User Story 7 - Claude prepares a message the owner edits and sends (Priority: P3)

emo asked on 2026-12-23 that Claude write a message, and that he then open Viber, edit it and send it himself. Viber keeps a draft only on the device where it was typed, so Claude cannot put a draft in the phone app. Instead `homelab message draft --via viber "<text>"` prints Viber's share link with the text and its QR code. The owner opens the link on the phone, by a tap or a scan with the camera; Viber shows the text in the message box; the owner picks the chat, edits and sends.

**Why this priority**: It lets the owner keep the last word on a message. Send already covers the case where Claude sends.

**Independent Test**: Run draft with Cyrillic, emoji, `&` and line breaks; decode the printed link and the saved QR code and compare the text.

**Acceptance Scenarios**:

1. **Given** a text, **When** the owner runs draft, **Then** it prints `viber://forward?text=<text>`, prints the QR code of that link, saves it as a PNG, and sends nothing.
2. **Given** the link opened on the phone, **When** Viber opens, **Then** the text is in the message box and the owner picks the chat.
3. **Given** `--to` or `--file`, **When** the owner runs draft, **Then** it fails: the share link cannot name a chat or carry a file.
4. **Given** a text too long for a QR code, **When** the owner runs draft, **Then** the link still prints, with a note that it has no QR code.

---

### Edge Cases

- Viber is not linked: read and send fail with "Viber is not linked; run homelab message link --via viber".
- The phone removed the desktop device: read, send and link report that Viber is logged out.
- The store cannot be opened with the captured key: read fails with "cannot open the Viber message store" and names no key material.
- `--limit` is missing: 20 messages print. `--limit` above 500 is refused.
- Viber does not settle within 90 seconds of a start: the command fails with "Viber is starting".
- Viber updated itself to a version the app was not tested with: every call fails with "Viber <version> is not tested with this app" until the version is added to the tested list.
- The VM or the app does not answer: the command fails with "the Viber app on the VM does not answer" within 10 seconds.
- A send while another send to the same account runs: the second waits for the first.
- A file above Viber's size limit or missing on the devvm: send fails before anything reaches Viber.
- A message deleted for everyone prints as "[deleted]".

## Requirements *(mandatory)*

### Functional Requirements

- **read.last-n-oldest-first**: Read prints the last N messages of the named chat, oldest first. N comes from `--limit`, default 20, maximum 500.
- **read.line-format**: Each message line shows the local time (the account's time zone; Europe/London for Viktor's account), the sender name, and the text. Messages the owner sent show "me" as the sender.
- **read.forwarded-mark**: A forwarded message carries a forwarded mark on its line.
- **read.media-saved**: Photos, videos, files and voice notes are copied to the caller's Viber media folder, mode 700 for folders and 600 for files, and printed as their path with their kind. A media item already saved is not copied again.
- **read.media-missing**: A media item Viber has not downloaded prints its kind and "not downloaded"; the read still succeeds.
- **read.deleted**: A message deleted for everyone prints as "[deleted]".
- **read.chat-by-name**: `--to` matches a 1:1 contact name or a group name, case-insensitive. An exact match wins over a partial match.
- **read.unknown-chat-lists-names**: No match fails and prints the chat names that exist, newest activity first.
- **read.ambiguous-chat**: More than one partial match and no exact match fails and prints the matching names.
- **read.no-writes**: A read never changes Viber's data. It does not mark messages as read and does not open chats in Viber.
- **read.not-linked**: A read on an unlinked Viber fails and tells the user to run link.
- **chats.my-notes**: Viber's built-in notes chat is listed, read and resolved under the name "My Notes". In the store it has no name, its only member is the owner, and `ChatInfo.Flags` carries bit `0x80000`.
- **contacts.lists-chats**: `contacts --via viber [--search q]` prints the chat names, newest activity first, filtered by `q` case-insensitively.
- **send.no-prompt**: Send goes out at once, with no preview prompt. `--dry-run` resolves the chat, prints it and sends nothing.
- **send.exact-chat**: Send needs `--to` to match exactly one chat name, case-insensitive. A partial match is not enough; close matches print.
- **send.opens-by-number**: A 1:1 chat with a known phone number is opened through Viber's own chat link for that number, not through search.
- **send.draft-check**: Before it presses Send, the app checks in Viber's store that the typed text is the draft of the named chat. If it is not, the app clears the text, sends nothing and reports the wrong chat. If Viber does not store drafts where the app can see them, group sends are refused and 1:1 sends rely on send.opens-by-number.
- **send.my-notes**: Send to "My Notes" fails with "Viber cannot open My Notes for a send (it has no number); nothing sent" and types nothing. `--dry-run` still resolves it. The chat has no number, and Viber's chat link with the owner's own number opens nothing (tested on Viber 29.9.2, 2026-12-23), so the text would land in whatever chat was open.
- **send.confirmed-in-store**: Send succeeds only when an outgoing message with the same text, or the same file, appears in that chat in the store within 30 seconds.
- **send.text-and-files**: Send sends text, including Cyrillic, emoji and line breaks, and one file from the devvm per call (a photo or any document) up to 200 MB, with the text as its caption.
- **send.audit**: Every send attempt appends one line to the message audit log: time, channel `viber`, chat, text, file name, result.
- **send.one-at-a-time**: Sends to one account run one after another, never at the same time.
- **draft.share-link**: Draft prints Viber's share link `viber://forward?text=<text>`, with the text encoded as `encodeURIComponent` does (spaces as `%20`), so the phone shows the text exactly, Cyrillic, emoji and line breaks included.
- **draft.sends-nothing**: Draft calls no relay, reads no token, starts no Viber and writes no audit line. It works for a user with no Viber account.
- **draft.qr-code**: Draft prints the link's QR code and saves it as `draft-<first 8 hex of the text's sha256>.png` in the caller's Viber folder, mode 600. A text too long for a QR code prints the link alone and a note.
- **draft.no-chat**: Draft takes no `--to` and no `--file`, and needs text. Viber's share link cannot name a person's chat; the owner picks it on the phone.
- **sleep.idle-stop**: Viber Desktop quits after 30 minutes with no read, send, contacts or link call. The app keeps running.
- **sleep.wake-on-call**: Read, send, contacts and link start a closed Viber and wait until it is linked and has finished syncing: the store has had its first write since the start and then no write for 5 seconds, at most 90 seconds after start. A woken Viber writes nothing to its store for its first 10 to 30 seconds, so a quiet store before that first write is stale, not synced. A closed Viber receives nothing, so no read is served from the store of a closed Viber.
- **sleep.small-when-closed**: While Viber is closed, the app is the only part that runs and uses under 30 MB of memory.
- **link.shows-qr**: Link prints the account's current Viber login QR code in the terminal and saves it as a PNG under the caller's Viber folder.
- **link.follows-qr-change**: While waiting, link shows each new QR code that Viber displays.
- **link.reports-linked**: Link prints "linked" and exits 0 when the account links, and "already linked" when it was linked before.
- **link.no-auto-refresh**: Link never presses a button in Viber. When Viber shows no QR code and is not linked, link saves a picture of Viber's window, prints its path, and exits non-zero.
- **link.wait-limit**: Link waits at most 10 minutes for a scan, then exits non-zero.
- **key.stays-in-app**: The message store key is captured from the running Viber process by the app. It lives only in the app's memory. It is never written to disk, a log, Vault or the repo, never sent over the network, and no call returns it.
- **profile.survives-restart**: A restart of Viber, the app or the VM keeps the account linked.
- **host.auto-signin**: After a VM reboot, Windows signs Viktor's user in by itself and starts his app. The Windows password lives in Vault and in the owner's Vaultwarden, never in the repo.
- **host.signin-on-demand**: emo's user is not signed in at boot. A call whose connection to his app is refused signs him in through `homelab vm300 signin`, waits up to 10 minutes for the app to listen, then makes the call once more. `homelab vm300 signin` also does it by hand.
- **host.idle-signout**: The VM signs emo out when his session has been disconnected and unused for 4 hours. Use is a connection to his relay, Windows T3 or Windows-MCP, his session on the screen, or a sign-in request.
- **api.token-required**: Every call to the app carries that account's token. A call without it, or with another account's token, is refused before any Viber work. Tokens live in Vault.
- **api.lan-reachable**: The app listens on the VM's LAN address. Any LAN host that holds the token may call it.
- **access.own-account-only**: A user reads, sends and links only through the account mapped to their own OS user. A user with no mapping is refused.
- **access.one-session-per-account**: Each account runs in its own Windows user with its own Viber, its own app instance on its own port, and its own token. A new account is one new entry in the account map.
- **build.version-check**: Viber updates itself. The app reads Viber's version when it starts Viber and refuses every call on a version missing from its tested list, naming the version.
- **state.declared**: The app's release, its port, the account map and the auto sign-in setting are declared in the repo, and one command installs or upgrades them on the VM. Running it twice changes nothing the second time.

### Key Entities

- **Viber account**: One phone number linked to one Viber Desktop in one Windows user on the VM. Has an owner (an OS user on the devvm), a port, a token, a time zone, and a link state: not linked, linked, logged out.
- **App**: The small Windows program in the account's Windows user. Starts and stops Viber, reads the store, sends messages, answers the API.
- **Chat**: A 1:1 conversation or a group. Has a name and a time of last activity. A 1:1 chat has the contact's phone number, which is never printed.
- **Message**: Belongs to a chat. Has a time, a sender, a direction (received or sent), text, a forwarded flag, and an optional media item.
- **Media item**: A photo, video, file or voice note. Has a kind, a downloaded flag and, when saved, a path.
- **Send attempt**: Chat, text, file name, time, result (sent, not confirmed, wrong chat, refused). Kept in the audit log.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **outcome.read-awake-under-10s**: A read of 20 messages while Viber runs returns in under 10 seconds.
- **outcome.read-asleep-under-120s**: A read while Viber is closed returns in under 2 minutes, start included.
- **outcome.send-under-30s**: A confirmed text send while Viber runs finishes in under 30 seconds.
- **outcome.wake-syncs-missed**: A message sent to the owner while Viber was closed for an hour appears in the first read after the start.
- **outcome.idle-memory-small**: Outside calls and their 30-minute tail, the account uses under 30 MB of memory on the VM.
- **outcome.forwarded-text-intact**: A message forwarded to a chat reads back with the same text, character for character, including Cyrillic and emoji.
- **outcome.link-one-scan**: The owner links an account with one scan of the QR code.
- **outcome.restart-no-rescan**: After 3 restarts of the VM in a row, reads still work with no new scan.
- **outcome.reboot-unattended**: After a VM reboot, a read from the devvm succeeds with nobody at the VM.
- **outcome.signin-read-under-10min**: A read by emo while he is signed out returns in under 10 minutes, sign-in included.
- **outcome.draft-text-intact**: A drafted text opened on the phone shows in Viber's message box character for character.
- **outcome.no-key-at-rest**: A search of the VM's disk, the app's logs and the repo finds the message store key 0 times.

## Assumptions

- Viktor's account is the first and test account; it is already linked on the VM (2026-12-21). emo's account moves to his own Windows user on the VM after Viber lifts the activation block on his number; that migration is a later change to this spec.
- Viber Desktop for Linux (29.4 and 29.7.0.15) did not link for either account on 2026-12-21: the phone scanned the code and nothing happened. Windows Viber 29.9.2 linked in seconds. So the host is Windows.
- Viber has no free API for personal accounts. Each account is a linked desktop device of the owner's phone.
- The phone stays the primary device. If it removes the desktop device, the owner links again.
- Media appears in the store only after Viber Desktop downloads it. The reader does not ask Viber to download media.
- Voice notes are not transcribed in this version.
- Viber delivers to a linked desktop the messages that arrived while it was closed. outcome.wake-syncs-missed checks this. If it fails, the idle time is revisited.
- Sending works by operating Viber's window through Windows' accessibility interface from a compiled program. Windows Defender blocks PowerShell scripts that do this, so no part of the app is a script.
- Viber starts and its window answers the accessibility interface while the Windows session is disconnected (checked 2026-12-21).
- The VM stays up; it also runs other Windows software and is not stopped for this feature.
