# Feature Specification: Session viewer

**Feature Branch**: `wizard/langfuse`

**Created**: 2026-12-23

**Status**: Draft

**Input**: User description: "Is there a native UI for inspecting agent sessions? I'm thinking of a UI for the ClickHouse DB that's tailored for AI. Langfuse looks really good. Can we use our existing ClickHouse database? Ideally, we don't stand up a separate instance just for this."

Terms in bold are defined in `GLOSSARY.md`, under "The agent pool". Decisions settled with Viktor on 2026-12-23.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Read a session turn by turn (Priority: P1)

Viktor opens the **Session viewer** in a browser, signs in once, and picks one of his sessions from today. He sees each turn in order: his prompt, the model's answer, every tool call with its input and output, and each subagent's turns beneath the call that started it. Each model call shows its model, tokens by kind (input, output, cache read, cache write) and its cost at list price.

**Why this priority**: This is what was asked for. Today a past session is readable only as SQL rows or a command-line dump.

**Independent Test**: Run a short Claude Code session that calls one tool and one subagent, then open it in the **Session viewer**.

**Acceptance Scenarios**:

1. **Given** Viktor ran a Claude Code session on the devvm, **When** the session's last reply ends, **Then** within 2 minutes the session is in his list in the **Session viewer**, with every turn, tool call and subagent.
2. **Given** a session in the **Session viewer**, **When** Viktor opens a model call, **Then** it shows the model, the token counts by kind and a cost.
3. **Given** Viktor ran a pi session or a Codex session, **When** it ends, **Then** it appears in the same list, marked with the program that ran it.
4. **Given** claude-agent-service ran a job, **When** the job ends, **Then** its session is in the Agents organisation.

---

### User Story 2 - Each person sees only their own sessions (Priority: P1)

emo and Ivan sign in with their usual login. Each sees only their own sessions. Viktor sees his own, theirs and the agents', each in a separate organisation.

**Why this priority**: Sessions hold prompts and tool output, which can include secrets that a tool printed.

**Independent Test**: Sign in as emo and as Viktor and compare the lists.

**Acceptance Scenarios**:

1. **Given** emo signs in, **When** he opens the **Session viewer**, **Then** he sees only his organisation and only his sessions.
2. **Given** Viktor signs in, **When** he switches organisation, **Then** he can open sessions of wizard, emo, ivanpetrov and the agents.
3. **Given** someone outside the allowed home-login group opens the page, **When** they reach the sign-in step, **Then** they cannot get in, and there is no password form.

---

### User Story 3 - The last 30 days are already there (Priority: P2)

On the first day, the **Session viewer** already holds every devvm Claude Code and Codex session of the last 30 days, not only new ones. pi sessions start from rollout, because pi's recorder only sees live sessions.

**Why this priority**: The first look should be useful at once, without waiting a week for data.

**Independent Test**: Count sessions with activity in the last 30 days in the **Session store** and in the **Session viewer**.

**Acceptance Scenarios**:

1. **Given** the backfill has run, **When** sessions from 20 days ago are listed, **Then** they are there with their original times.
2. **Given** the backfill runs, **When** it reads transcripts, **Then** it stays inside the same disk read limit as the **Session store**'s hourly ingest and reads only named transcript files.
3. **Given** the backfill is run a second time, **When** it finishes, **Then** no session appears twice.

---

### User Story 4 - The Session store stays the one lasting record (Priority: P2)

The **Session viewer** adds a way to read sessions. It removes nothing: the **Session store**, its restore of a user's home, the network data on the same database server and the Grafana "Agent pool limits" dashboard all work as before.

**Why this priority**: They share one database server. A viewer must not cost the archive.

**Independent Test**: After rollout, run a restore dry run, a `homelab netsec sql` query and open the Grafana dashboard.

**Acceptance Scenarios**:

1. **Given** the **Session viewer** is live, **When** the hourly ingest runs, **Then** it succeeds as before.
2. **Given** the **Session viewer**'s data is lost, **When** the backfill is run again, **Then** the devvm sessions it covers come back.
3. **Given** the nightly database backup runs, **When** it finishes, **Then** it has not grown by the **Session viewer**'s data.

---

### Edge Cases

- The **Session viewer** is down while a session ends: the session still ends normally, without an error, and the turns of that moment are missing from the viewer (they stay in the **Session store**).
- A user turned off on the user list: their new sessions are not sent; their old ones stay.
- A very long session (thousands of turns): it still opens; long tool outputs may be shortened in the viewer.
- A transcript deleted from disk since the **Session store** ingested it: the backfill writes the store's copy back outside the folders the hourly ingest ships, and replays that copy. In the first run 103 of 1,790 sessions (6%) had no transcript on disk.
- A transcript that the backfill cannot read and the store does not hold: the backfill logs it, skips it and continues.
- The database server is short of memory under network-data inserts: the **Session viewer** slows; the **Session store** ingest and the network inserts keep working.
- A model the viewer has no price for: tokens show, cost shows as zero.

## Requirements *(mandatory)*

### Functional Requirements

- **viewer.session-tree**: The **Session viewer** MUST show a session's turns in order, each tool call with its input and output, and each subagent's turns under the call that started it.
- **viewer.usage-per-call**: Each model call MUST show the model, token counts by kind (input, output, cache read, 5-minute and 1-hour cache write) and a list-price cost.
- **viewer.call-input-delta**: Each Claude Code model call MUST show as its input only what is new since the previous step: the prompt, tool results and subagent results it answered, not the whole conversation before it. The session's turns, read in order, still show the whole conversation. Copying the whole conversation into every call would make a session's size grow with the square of its length: about 1.3 TiB for the devvm's 30 days against 1.8 GiB of transcripts.
- **viewer.program-label**: Each session MUST say which program ran it: Claude Code, pi or Codex.
- **sources.devvm-claude**: Claude Code sessions of every devvm user switched on MUST reach the **Session viewer** within 2 minutes of the session's last reply, from the CLI, T3 and Terminal Lobby alike.
- **sources.devvm-pi**: pi sessions of every devvm user switched on MUST reach the **Session viewer**.
- **sources.devvm-codex**: Codex sessions of every devvm user switched on MUST reach the **Session viewer**.
- **sources.agents**: Sessions of claude-agent-service (its main, restricted and error-runner pods and its fixer jobs) MUST reach the **Session viewer** in the Agents organisation. t3-afk is parked at zero replicas and is out of scope until it runs again.
- **sources.never-blocks**: Sending a session MUST NOT fail the program that ran it, and MUST add at most 5 seconds to the end of a turn when the **Session viewer** is down or slow.
- **sources.per-user-switch**: Each devvm user MUST be switched on or off by one entry on the user list. wizard, emo and ivanpetrov are on.
- **access.org-per-person**: Each person (wizard, emo, ivanpetrov) MUST have their own organisation holding only their sessions, plus one Agents organisation. Viktor MUST be a member of all four; nobody else is a member of another person's organisation.
- **access.home-login-only**: Sign-in MUST go through the home login (Authentik), and only members of an allowed home-login group may get in. Password sign-in MUST be off.
- **access.ui-public**: The **Session viewer** page MUST open from the internet after the home login.
- **access.intake-inside-only**: The address that programs send sessions to MUST NOT be reachable from the internet; it MUST be reachable from the devvm and from the cluster.
- **backfill.last-30-days**: A one-off backfill MUST load every devvm Claude Code and Codex session with activity in the 30 days before it runs, with original times.
- **backfill.disk-limit**: The backfill MUST read transcripts under the same disk read limit as the **Session store**'s hourly ingest and MUST read only transcript files it names, never scan the transcript folders.
- **backfill.no-duplicates**: Running the backfill again MUST NOT create a second copy of a session.
- **store.shared-server**: The **Session viewer** MUST keep its data on the **Session store**'s database server, in its own database, under a user that can reach nothing else on that server.
- **store.no-backup**: The **Session viewer**'s session data MUST NOT be in the nightly database backup, and MUST NOT expire. Its accounts, organisations and settings MUST be backed up.
- **store.archive-unharmed**: The **Session store** ingest, its restore, the network data and the Grafana "Agent pool limits" dashboard MUST keep working.
- **cost.zero-spend**: Nothing in this feature may cost money: no paid licence, plan or cloud resource.
- **ops.monitored**: The **Session viewer** MUST have an uptime check and an alert when it is down.

### Key Entities

- **Session store**: the lasting record of every devvm agent session (see `GLOSSARY.md`). Not changed by this feature.
- **Session viewer**: the web page where a person reads their past agent sessions. Its devvm sessions are a copy that can be rebuilt from the **Session store**.
- **Organisation**: one person's, or the agents', set of sessions in the **Session viewer**, with its members.
- **Session**: one run of Claude Code, pi or Codex, made of turns, model calls, tool calls and subagents.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **outcome.read-in-browser**: Viktor opens any session from the last 30 days in a browser and reads every turn, tool call and subagent without SQL or a terminal.
- **outcome.fresh-in-2-min**: 95% of sessions are in the **Session viewer** within 2 minutes of their last reply.
- **outcome.complete-30-days**: The number of devvm Claude Code and Codex sessions with activity in the last 30 days matches between the **Session store** and the **Session viewer**, within 2%.
- **outcome.no-harm**: The week after rollout has no failed hourly ingest, no failed restore check and no network-data insert errors caused by the shared server.
- **outcome.private**: emo, signed in, can open none of Viktor's, Ivan's or the agents' sessions.

## Assumptions

- In-cluster agents have no transcripts in the **Session store**, so their sessions in the **Session viewer** are the only copy, and they are not backed up. Accepted: they had no readable record before.
- Sessions sent while the **Session viewer** is down are not re-sent later; the **Session store** still has them, and the backfill can load them.
- The **Session viewer** shows cost at list price from its own price table. The **Pool**'s spend in Grafana stays the reference for plan limits.
- Long text in a tool output may be shortened in the viewer; the full text stays in the **Session store**.
- Images in sessions (screenshots) are not copied to the viewer: the home object store is reachable only inside the cluster, by decision. The text around them is.
- A person's organisation is created once by hand in the viewer and then kept as its own state, like the **Pool**'s **Agent subscriptions**; the free edition has no way to create organisations from code.
- The Agents organisation has two projects: one for claude-agent-service's main pod and one for its restricted and error-runner pods, which read untrusted input. A key read out of an untrusted pod reaches only that second project.
- claude-agent-service runs that start Claude with a cleared environment (intake, reels, datenight) are not traced until that service passes the keys on.
- trading-bot and orchestrator-sandbox are not sources: one calls the model API directly and the other is idle.
- Viktor's existing home logins for emo and Ivan are used; no new accounts are created outside the home login.
