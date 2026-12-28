# Feature Specification: Codex budget

**Feature Branch**: `wizard/codex-budget`

**Created**: 2026-12-12

**Status**: Readings and view live. Stories 2 and 3 proposed, not approved.

**Input**: User description: "Codex in T3 Code and on the devvm runs on Anca's ChatGPT Plus account, which has limited usage that we share with her. She rarely uses it. Use it up to a dynamic quota that we set ourselves, built from the live usage and its history, so that Anca always has it when she needs it and we can still use a second model on demand."

**Change 2026-12-27**: Viktor removed the prompt gate: "let's remove the budget codex hook. i'll manage it manually". The Reserve, Allowance, Yield, Override, Ceiling and Owner-away rules went with it, and so did the turn records they needed. The Readings and the view stay, because the burndown in story 2 needs their history.

Terms in bold are defined in `GLOSSARY.md`, under "Anca's shared Codex account".

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Viktor sees the usage (Priority: P1)

Viktor runs `homelab codex budget` and sees, for each **Usage window**, the percent used and the reset time, with the age of the last **Reading**. He decides by hand how much Codex to use.

**Why this priority**: The account is shared and managed by hand, so the numbers are the whole feature.

**Independent Test**: Run the verb against the live account and compare the percentages with the numbers Codex itself reports.

**Acceptance Scenarios**:

1. **Given** a fresh **Reading**, **When** Viktor runs `homelab codex budget`, **Then** it prints both windows with the percent used and reset time, and the **Reading**'s age.
2. **Given** the last **Reading** is over 2 minutes old, **When** Viktor runs the verb, **Then** it takes a new **Reading** first.
3. **Given** a new **Reading** fails, **When** Viktor runs the verb, **Then** it prints the last **Reading** with its age and the reason for the failure.
4. **Given** a **Stop** is in force, **When** Viktor runs the verb, **Then** it shows the **Stop** and how an admin clears it.

---

### User Story 2 - Plan useful work before reset (Priority: P2, proposed)

Viktor checks current limits with `/usage-limits` or asks for `$codex-pace` in T3 to see how much useful work fits before reset. Spare capacity can expire.

**Independent test**. Replay these account readings with a fixed clock.

1. **pace.chart**, **pace.advice**. At 52% used with two days left, the chart shows 48% left against the 90% **Weekly pace** target. Advice suggests 19 weekly points in the next 24 hours. If only three five-hour points remain, show them separately with their reset.
2. **pace.advice**. With 12 hours left and eight points to the target, suggest at most eight before reset.
3. **pace.history**. When use falls from 52% to zero early, start a provisional week. Repeated zero readings with moving reset times stay together. Selecting the previous window shows the 52% reading without joining the lines.
4. **pace.limited**. When the five-hour window is at 100% or OpenAI reports a limit reached, lead with that and the next known reset. A stale reading cannot justify a suggestion to start work.

### User Story 3 - Bring in Astra for a hard question (Priority: P2, proposed)

The main agent can ask Astra for an independent diagnosis or a choice between credible alternatives. Routine work stays on the usual model even when capacity would expire.

**Independent test**. Hold the weekly window at its midpoint unless stated otherwise.

1. **astra.selection**, **astra.council**. At 45% used, a serious failed attempt with a concrete diagnostic question qualifies for a separate Astra review from Opus. A high-stakes council comparing two credible designs uses two Opus reviewers and one Astra. Routine work, a vague request for reassurance, a main model in Astra's family or another user's session triggers no automatic Astra launch.
2. **astra.pace**, **astra.display**. At 46%, the chart shows automatic access blocked for an estimated 112 minutes. The council uses three Opus reviewers. At 45% a five-hour window at its limit still rules out Astra.
3. **astra.handoff**. If usage rises from 45% to 46% during review, the review finishes. The main agent verifies the finding and implements it immediately. With room still available, the main agent can instead assign the verified fix to Astra in a new task.

### Edge Cases

- The account reports only the weekly window, as it did from July to August 2026. The view shows that one window.
- OpenAI lists the windows as primary and secondary, and the weekly window can be the primary when it is the only one. The view tells the windows apart by their length, not by their position.
- The sign-in has expired when a **Reading** is due. The reader does not renew the sign-in. It skips the **Reading** and says why.
- The usage endpoint answers 401, 403 or 429. The reader stops reading until an admin clears the stop, and files one issue.

## Requirements *(mandatory)*

### Functional Requirements

- **reading.schedule**: The system MUST take a **Reading** of both **Usage windows** every 30 minutes, and when someone runs the view and the last **Reading** is more than 2 minutes old.
- **reading.history**: The system MUST store every **Reading** with its time, and keep at least 12 weeks of them.
- **reading.no-sign-in-renewal**: Taking a **Reading** MUST NOT renew or change the account's sign-in.
- **reading.stop-on-refusal**: After a 401, 403 or 429 from the usage endpoint, the system MUST take no further **Readings** until an admin clears the stop. It MUST file one issue for each stop.
- **reading.parse**: A **Reading** MUST record a limit as reached when OpenAI reports `allowed: false`, `limit_reached` or a `rate_limit_reached_type`. A response with no windows MUST be stored as a **Reading** with none.
- **view.usage**: `homelab codex budget` MUST show, for each window, the percent used and the reset time. It MUST also show the age of the last **Reading**, a reached limit, the last refresh failure and any **Stop**.
- **signin.group-readable**: The shared sign-in MUST stay usable by every devvm user in the Codex group, including after the sign-in renews itself.
- **no-gate**: No hook or wrapper MUST refuse a Codex prompt because of usage.

- **pace.chart**: The T3 skill menu MUST offer `$codex-pace` for a timestamped thread snapshot of the current week. Plot account percentage remaining against a fixed straight line from 100% to 10% over seven days, the 90% **Weekly pace** target. Count everyone's use together.
- **pace.advice**: Show the points left to the 90% target spread evenly across the time left, for at most the next 24 hours. Recalculate each invocation. Show five-hour room and reset separately. Advice MUST leave model selection unchanged.
- **pace.history**: Offer the preceding observed window when available. Label an early return to zero with a moving reset as provisional and its advice as estimated. Preserve the previous observations separately.
- **pace.limited**: A reached limit MUST take precedence over advice: lead with it and the next known reset, then report both windows and resets. Mark missing or stale figures and unknown reset times explicitly.

- **astra.selection**: In Viktor's T3 sessions only, automatically ask Astra for a fresh, independent opinion when a serious attempt leaves a blocker or a high-stakes decision has competing credible solutions. Require a concrete unresolved question that benefits from a different model family. Keep the main model unchanged.
- **astra.pace**: Before each automatic Astra launch, including each council round and implementation, require a fresh **Reading** with no reached limit and weekly use at or below 90% times the elapsed fraction of the week. Missing or invalid timing blocks automatic launch. Recheck at launch without rounding or slack. Let started tasks finish. Explicit requests are never blocked.
- **astra.council**: An eligible council MUST use two Opus reviewers and one Astra. Otherwise retain three Opus reviewers. Outside council use a separate Astra task only when eligible. Keep reviews independent, in fresh contexts and read-only.
- **astra.handoff**: After all reviews finish, the main agent MUST verify findings and assign the scope and files before Astra can implement a fix in a separate task. If the new check blocks Astra, the main agent MUST continue the fix without waiting.
- **astra.display**: Show automatic eligibility beside weekly advice. When ahead, show estimated catch-up assuming unchanged usage. Mark provisional estimates. Eligibility alone never triggers work.

### Key Entities

- **Reading**: time taken; for each **Usage window**, the percent used, the window length and the reset time; whether OpenAI reports a limit as reached.
- **Stop**: the time, the status code, the issue it filed, and whether an admin has cleared it.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **outcome.reading-budget**: The system makes at most 48 timed **Readings** a day, plus at most 1 for each 2 minutes of view use.
- **outcome.view-matches-codex**: The percentages that `homelab codex budget` prints match the ones Codex reports for the same moment within 1 point.

- **outcome.pace-accuracy**: Each example in story 2 MUST match the expected weekly recommendation within 0.1 percentage point. No limited example suggests starting work.

- **outcome.astra-routing**: Across story 3 fixtures, every automatic launch passes its check. No routine task launches Astra and no explicit request is blocked.

## Assumptions

- Anca knows about this arrangement and agrees to it.
- Plain ChatGPT chat uses a separate pool from Codex. Codex, ChatGPT Work and agents share the 5h and weekly windows. OpenAI's pages do not state this outright.
- The usage endpoint that Codex reads for its own status shows the account total for all devices, including Anca's laptop.
- OpenAI reports percentages as whole numbers.
- Out of scope: per-user shares, notifications to Anca, ChatGPT chat usage, and any automatic refusal of Codex prompts.
