# Feature Specification: Send later on the server

**Feature Branch**: `wizard/send-later`

**Created**: 2026-12-28

**Status**: Draft

**Input**: User description: "Server-side scheduled sending for me@viktorbarzin.me, so a scheduled mail goes out with the Mac and iPhone off. Decisions settled by Viktor in a grilling session on 2026-12-28."

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Schedule a mail for a set time (Priority: P1)

Viktor writes a mail in Thunderbird, Apple Mail or Roundcube, starts its subject with a send time such as `2026-12-29 09:00 Europe/Sofia`, saves it as a draft and moves it into the `Send Later` folder of me@. At that time the mail goes out to its recipients exactly as written, without the time in the subject, and a copy appears in Sent. His Mac and phone may be off.

**Why this priority**: it is the whole point of the feature: mail that leaves on time without a device running.

**Independent Test**: put a message with a send time 2 minutes ahead into `Send Later`, switch the clients off, and check that the recipient gets it within a minute of that time and that Sent holds a copy.

**Acceptance Scenarios**:

1. **Given** a message in `Send Later` with subject `2026-12-29 09:00 Europe/Sofia Hello`, **When** 09:00 Sofia time arrives, **Then** the recipients get a mail with subject `Hello`, the same body and attachments, and me@'s Sent folder holds a copy.
2. **Given** a message with To, Cc and Bcc recipients, **When** it is sent, **Then** all three get it and no recipient can see the Bcc addresses.
3. **Given** a message whose From is another @viktorbarzin.me address, **When** it is sent, **Then** it goes out with that From.
4. **Given** a message in Drafts with a send time in its subject, **When** that time passes, **Then** nothing is sent.

---

### User Story 2 - Short time forms and a visible check (Priority: P2)

Instead of a full date Viktor may write `tomorrow 09:00 London`, `mon 08:30 +02:00` or `in 2h`. Within seconds the subject in his mail app changes to the exact time the mail will go out, so he can see that it was read right.

**Why this priority**: it makes scheduling quick to type on a phone, and the rewrite catches mistakes before the send.

**Independent Test**: move messages with each short form into `Send Later` and check the rewritten subjects against the expected times.

**Acceptance Scenarios**:

1. **Given** a message `tomorrow 09:00 London Hello` moved in on 2026-12-28, **When** the service sees it, **Then** its subject becomes `2026-12-29 09:00 Europe/London Hello` within 30 seconds.
2. **Given** a message `mon 08:30 +02:00 Hi` moved in on Monday 2026-12-28, **When** the service sees it, **Then** its subject becomes `2027-01-04 08:30 +02:00 Hi` (the next Monday, not today).
3. **Given** a message `in 2h Hi` first seen at 14:05 UTC, **When** the service sees it, **Then** its subject becomes `<that date> 16:05 UTC Hi`.
4. **Given** a message whose subject is already in the exact form, **When** the service sees it, **Then** the subject is left as it is.

---

### User Story 3 - Failures are kept and reported (Priority: P2)

When a message cannot be sent on time, Viktor finds it untouched in `Send Later/Failed` with the reason, and gets an alert in Slack #alerts. After he fixes the subject and moves it back, it is scheduled again.

**Why this priority**: a scheduled mail that silently does not go out is worse than no feature.

**Independent Test**: move in messages with no time, no zone, an unknown zone and a time 2 hours ago, and check each lands in Failed with the right reason and one alert each.

**Acceptance Scenarios**:

1. **Given** a message `09:00 Hello` or `2026-12-29 09:00 Hello` (no zone), **When** the service sees it, **Then** it moves to `Send Later/Failed`, nothing is sent, and an alert names the subject and the reason.
2. **Given** a message whose send time passed 2 hours ago, **When** the service sees it, **Then** it moves to Failed with the reason "more than 60 minutes late".
3. **Given** a message whose send time passed 20 minutes ago, **When** the service sees it, **Then** it is sent at once.
4. **Given** the mail server refuses the message at send time, **When** the service tries to send it, **Then** it moves to Failed with the server's answer as the reason and is not retried.
5. **Given** a failed message that Viktor fixed and moved back into `Send Later`, **When** the service sees it, **Then** it is scheduled like a new message.

---

### User Story 4 - The service watches without polling and is watched (Priority: P3)

The service learns of new messages as they arrive instead of checking on a timer, sleeps until the next send time, picks up where it left off after a restart, and an alert fires if it stops running.

**Why this priority**: it keeps the feature cheap and trustworthy over months of running unattended.

**Independent Test**: restart the service with a message due in 5 minutes and check it is still sent on time; stop it for longer than the alert window and check the alert fires.

**Acceptance Scenarios**:

1. **Given** the service is running and idle, **When** a message is moved into `Send Later`, **Then** its subject is rewritten within 30 seconds, with no fixed-interval check involved.
2. **Given** the service restarts while a message is waiting, **When** it comes back, **Then** it rereads the folder and sends the message at its time, or at once if it is no more than 60 minutes late.
3. **Given** the service has stopped running, **When** 10 minutes pass, **Then** an alert reaches Slack #alerts.

---

### Edge Cases

- Two messages due at the same minute: both are sent, each once.
- A message is edited or deleted in `Send Later` before its time: the service uses the current version, and a deleted message is not sent.
- A day word with a time already passed today, such as `today 08:00 London` seen at 10:00: it counts as late and follows the 60-minute rule.
- A summer-time gap or repeat in the written zone: the time resolves to the zone's rules for that date, and the rewritten subject shows the result.
- `in 0m` or a negative number: a failure, "unreadable time".
- The `Send Later` or `Send Later/Failed` folder does not exist: the service creates it.
- Sent filing fails after the send succeeded: the message is not sent again, and an alert reports the filing failure.

## Requirements *(mandatory)*

### Functional Requirements

- **queue.folder-only**: The service MUST send only messages that are in the `Send Later` folder of me@viktorbarzin.me, and MUST NOT read any other folder or mailbox for sending.
- **queue.creates-folders**: The service MUST create `Send Later` and `Send Later/Failed` if they do not exist.
- **time.absolute**: A subject starting with `YYYY-MM-DD HH:MM <zone>` MUST be read as that local time in that zone.
- **time.day-words**: A subject starting with `today`, `tomorrow` or `mon`..`sun`, then `HH:MM <zone>`, MUST be read as that time on that day in that zone; a weekday means its next occurrence after today.
- **time.relative**: A subject starting with `in <N>m`, `in <N>h` or `in <N>d` (N a whole number above 0) MUST be read as that long after the service first sees the message, with no zone needed.
- **time.case-insensitive**: Day words, units and zone names MUST be matched without regard to case.
- **zone.forms**: A zone MUST be accepted as an IANA name (`Europe/Sofia`), the last part of exactly one IANA name (`Sofia`, `London`) or a UTC offset (`+02:00`); anything else is an unknown zone, and a city that matches more than one IANA name is an ambiguous zone.
- **zone.required**: An absolute or day-word time without a zone MUST be a failure.
- **rewrite.exact-time**: On first sight the service MUST rewrite the subject to `YYYY-MM-DD HH:MM <zone>` followed by the rest of the subject, where the zone is the IANA name for a named zone, the offset as written for an offset, and `UTC` for a relative time; a subject already in that form MUST be left as it is.
- **send.as-written**: At the send time the service MUST send the message with its From, To, Cc, Bcc, body and attachments, through the mail server's authenticated submission as me@.
- **send.strips-time**: The sent subject MUST be the subject with the time prefix removed.
- **send.hides-bcc**: Bcc recipients MUST receive the message, and the sent message MUST NOT name them.
- **send.files-sent**: After a send the service MUST file a copy in me@'s Sent folder and remove the message from `Send Later`.
- **send.at-most-once**: Each message MUST be sent at most once, including across restarts and failures after the send.
- **send.interrupted-fails**: A message found mid-send after a restart, which may already have gone out, MUST move to Failed with the reason "interrupted send, check Sent" and MUST NOT be sent again.
- **late.sixty-minutes**: A message no more than 60 minutes past its send time MUST be sent at once; one more than 60 minutes late MUST be a failure.
- **fail.moves-to-failed**: A failure (no or unreadable time, missing, unknown or ambiguous zone, more than 60 minutes late, larger than 25 MiB, refused send, interrupted send) MUST move the message to `Send Later/Failed` with its content unchanged and the reason recorded on it, and MUST NOT retry it.
- **fail.alerts**: Each failure MUST raise one alert in Slack #alerts naming the subject and the reason.
- **fail.rearm**: A message moved from `Send Later/Failed` back into `Send Later` MUST be handled as a new message.
- **watch.event-driven**: The service MUST learn of changes to `Send Later` from the mail server as they happen, with no fixed-interval checking of the mailbox, and MUST sleep until the next send time between events.
- **watch.resumes**: After a restart the service MUST reread `Send Later` and apply the same rules, so nothing scheduled is lost.
- **health.alerts-when-down**: An alert MUST reach Slack #alerts when the service has not been running for 10 minutes.
- **secret.never-logged**: The me@ password MUST come from Vault and MUST NOT appear in logs, alerts or the repo.

### Key Entities

- **Scheduled message**: a message in `Send Later`. Has a send time (from its subject), the rest of the subject, and its recipients, body and attachments.
- **Failed message**: a message in `Send Later/Failed`, with the reason it failed.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **outcome.on-time-devices-off**: A message scheduled 2 minutes ahead reaches its recipient within 1 minute of its send time with Viktor's Mac and iPhone switched off.
- **outcome.rewrite-under-30s**: The rewritten subject shows in Viktor's mail app within 30 seconds of moving a message into `Send Later`.
- **outcome.no-double-sends**: Zero messages are sent twice.
- **outcome.only-send-later**: Zero messages are sent from anywhere other than `Send Later`.
- **outcome.no-silent-failure**: Every message that does not go out on time produces an alert.

## Assumptions

- Viktor writes the time at the very start of the subject, separated from the rest by a space.
- The service's clock is the cluster's clock, kept by NTP.
- me@ may send as any @viktorbarzin.me address (the mail server's sender rules allow it since 2026-12-25).
- iPhone Mail can move a saved draft into another folder; this is checked during the build, and if it cannot, Viktor gets an alternative for the iPhone before release.
- Gmail scheduling stays with Gmail's own Schedule send; only me@ is in scope.
- Slack #alerts is reached through the cluster's existing alerting.
