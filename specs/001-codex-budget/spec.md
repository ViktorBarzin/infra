# Feature Specification: Codex budget

**Feature Branch**: `wizard/codex-budget`

**Created**: 2026-12-12

**Status**: Draft

**Input**: User description: "Codex in T3 Code and on the devvm runs on Anca's ChatGPT Plus account, which has limited usage that we share with her. She rarely uses it. Use it up to a dynamic quota that we set ourselves, built from the live usage and its history, so that Anca always has it when she needs it and we can still use a second model on demand."

Terms in bold are defined in `GLOSSARY.md`, under "Borrowing Anca's Codex account".

## User Scenarios & Testing *(mandatory)*

### User Story 1 - A Borrower is stopped before the Reserve (Priority: P1)

Viktor or emo sends a prompt to Codex, in the CLI or in T3. If the account total is still inside the **Allowance** of both **Usage windows**, the prompt runs. If it is not, the prompt is refused before it reaches OpenAI. The message says which window is full, the numbers, and when the gate opens again.

**Why this priority**: The **Owner** must always have the **Reserve**. Everything else builds on this check.

**Independent Test**: Feed the gate a **Reading** above and below the **Allowance** and send a prompt as a **Borrower**. The first prompt is refused with the reason. The second prompt runs.

**Acceptance Scenarios**:

1. **Given** the weekly window is 20% used with 6 days to reset and the 5h window is 10% used, **When** wizard sends a prompt, **Then** the prompt runs.
2. **Given** the weekly window is 58% used with 6 days to reset (the **Reserve** is 10 + 40 × 6/7 ≈ 44%, so the **Allowance** is about 56%), **When** emo sends a prompt, **Then** the prompt is refused, and the message names the weekly window, 58% used, the 56% **Allowance** and the reset time.
3. **Given** the weekly window is 85% used with 2 hours to reset (the **Reserve** is about 10.5%), **When** wizard sends a prompt, **Then** the prompt runs.
4. **Given** the 5h window is 72% used, **When** wizard sends a prompt, **Then** the prompt is refused because the 5h **Allowance** is 70%.
5. **Given** a **Borrower** turn is running when the account crosses the **Allowance**, **When** the turn continues, **Then** it finishes, and the next **Borrower** prompt is refused.

---

### User Story 2 - The Owner is never blocked, and Borrowers Yield to her (Priority: P1)

Anca uses Codex on her laptop or on her own devvm user. Her prompts are never checked. When the account total rises while no **Borrower** turn is running, that rise is hers, and **Borrowers** **Yield** until her 5h window resets.

**Why this priority**: The purpose of the feature is that Anca does not notice us.

**Independent Test**: Record two **Readings** with a rise between them and no **Borrower** turn in that time. A **Borrower** prompt is then refused with a **Yield** message until the 5h reset in the later **Reading**.

**Acceptance Scenarios**:

1. **Given** ancamilea on the devvm sends a prompt while the account is above the **Allowance**, **When** the gate checks the prompt, **Then** the prompt runs.
2. **Given** a **Reading** at 10:00 shows 5h 4%, a **Reading** at 10:30 shows 5h 12%, and no **Borrower** turn ran between them, **When** wizard sends a prompt at 10:35, **Then** it is refused until the 5h reset given in the 10:30 **Reading**.
3. **Given** the account rose between two **Readings** and a **Borrower** turn ran in that time, **When** a **Borrower** sends a prompt, **Then** no **Yield** starts, and only the **Allowance** decides.
4. **Given** a **Yield** is in force, **When** the 5h window resets, **Then** the **Yield** ends.

---

### User Story 3 - Viktor sees the budget (Priority: P2)

Viktor runs `homelab codex budget` and sees, for each **Usage window**: percent used, **Reserve**, **Allowance**, reset time, the age of the last **Reading**, and whether **Borrowers** may send prompts now. If a **Yield** or an **Override** is in force, it shows that too, with its end time.

**Why this priority**: Viktor plans his Codex use from this. The gate works without it.

**Independent Test**: Run the verb against the live account and compare the percentages with the numbers Codex itself reports.

**Acceptance Scenarios**:

1. **Given** a fresh **Reading**, **When** Viktor runs `homelab codex budget`, **Then** it prints both windows with the used percent, **Reserve**, **Allowance** and reset time, and a one-line verdict ("open" or "closed: <reason> until <time>").
2. **Given** the last **Reading** is older than 30 minutes and a new one fails, **When** Viktor runs the verb, **Then** it prints "closed: no fresh reading" and the reason for the failure.

---

### User Story 4 - Viktor overrides for a time box (Priority: P2)

Viktor needs Codex past the **Allowance** for a short time. He runs `homelab codex budget --override 2h`. **Borrower** prompts then run past the **Allowance** until the **Override** ends. The **Ceiling** and any **Yield** still apply.

**Why this priority**: This is a rare escape hatch for a rule that may sometimes be too strict.

**Independent Test**: Set an **Override**, then send a **Borrower** prompt above the **Allowance** (it runs) and above the **Ceiling** (it is refused).

**Acceptance Scenarios**:

1. **Given** an **Override** is in force and the weekly window is 70% used with 5 days to reset, **When** wizard sends a prompt, **Then** the prompt runs.
2. **Given** an **Override** is in force and the weekly window is 91% used, **When** wizard sends a prompt, **Then** it is refused at the **Ceiling**.
3. **Given** an **Override** is in force and a **Yield** starts, **When** emo sends a prompt, **Then** it is refused for the **Yield**.
4. **Given** an **Override** was set, **When** anyone reads the record, **Then** it shows who set it, when, and for how long.

---

### User Story 5 - The Reserve learns Anca's weeks (Priority: P3)

After 4 weeks of **Readings**, the starting weekly **Reserve** is no longer fixed at 50%. It becomes Anca's highest observed week plus 10 points, and never less than 20%.

**Why this priority**: The fixed 50% is a guess. Her real use may be smaller, and then we waste capacity, or larger, and then she is at risk.

**Independent Test**: Load 4 weeks of recorded **Readings** in which the **Owner**'s attributed use peaks at 14% in one week, and check that the starting **Reserve** is 24%.

**Acceptance Scenarios**:

1. **Given** fewer than 28 days of **Readings**, **When** the **Reserve** is computed, **Then** the starting weekly **Reserve** is 50%.
2. **Given** 28 days of **Readings** with the **Owner**'s highest week at 14%, **When** the **Reserve** is computed, **Then** the starting weekly **Reserve** is 24%.
3. **Given** 28 days of **Readings** with no **Owner** use, **When** the **Reserve** is computed, **Then** the starting weekly **Reserve** is 20%.

---

### User Story 6 - The Owner is away (Priority: P2)

Anca says she does not need Codex for a while. Viktor runs `homelab codex budget --owner-away`. **Borrowers** may then use the account up to the **Ceiling**, all week. The **Yield** still pauses them if the account rises while no **Borrower** works. When Anca wants Codex again, Viktor or Anca runs `homelab codex budget --owner-back`, and the **Reserve** rules apply again.

**Why this priority**: The fixed **Reserve** keeps half the week unused while the **Owner** does not use the account at all.

**Independent Test**: Set the **Owner away** and send a **Borrower** prompt at 85% weekly with 6 days to reset (it runs) and at 90% (it is refused at the **Ceiling**). Set the **Owner** back and send it at 60% (it is refused by the **Allowance**).

**Acceptance Scenarios**:

1. **Given** the **Owner** is away and the weekly window is 85% used with 6 days to reset, **When** wizard sends a prompt, **Then** the prompt runs.
2. **Given** the **Owner** is away and the weekly window is 90% used, **When** wizard sends a prompt, **Then** it is refused at the **Ceiling**.
3. **Given** the **Owner** is away and a **Yield** is in force, **When** emo sends a prompt, **Then** it is refused for the **Yield**.
4. **Given** the **Owner** was set away and then back, **When** wizard sends a prompt at 60% weekly with 6 days to reset, **Then** it is refused by the **Allowance**.
5. **Given** emo, who is neither an admin nor the **Owner**, **When** emo runs `--owner-away`, **Then** it is refused and nothing changes.
6. **Given** the **Owner** was set away 13 weeks ago, **When** old records are trimmed, **Then** the **Owner** is still away.

---

### User Story 7 - Plan useful work before reset (Priority: P2)

A Borrower checks current limits with `/usage-limits` or asks for `$codex-pace` in T3 to see how much useful work fits before reset. Spare capacity can expire.

**Independent test**. Replay these account readings with a fixed clock.

1. **pace.chart**, **pace.advice**. With the Owner away, 52% used and two days left, the chart shows 48% left and a 10% reserve. Advice suggests 19 weekly points in the next 24 hours. If only three five-hour points remain, show them separately with their reset.
2. **pace.advice**. When the Owner returns, 40% used against a 60% allowance with four days left gives five points over 24 hours. With 12 hours left and eight points available, suggest at most eight before reset.
3. **pace.history**. When use falls from 52% to zero early, start a provisional week. Repeated zero readings with moving reset times stay together. Selecting the previous window shows the 52% reading without joining the lines.
4. **pace.blocked**. When the five-hour limit closes the gate, lead with the reason and next known opening. A stale reading cannot justify a suggestion to start work.

### User Story 8 - Bring in Astra for a hard question (Priority: P2)

The main agent can ask Astra for an independent diagnosis or a choice between credible alternatives. Routine work stays on the usual model even when capacity would expire.

**Independent test**. Hold the weekly window at its midpoint and the ordinary gate open unless stated otherwise.

1. **astra.selection**, **astra.council**. At 45% used, a serious failed attempt with a concrete diagnostic question qualifies for a separate Astra review from Opus. A high-stakes council comparing two credible designs uses two Opus reviewers and one Astra. Routine work, a vague request for reassurance, a main model in Astra's family or another user's session triggers no automatic Astra launch.
2. **astra.pace**, **astra.display**. At 46%, the chart shows explicit access open and automatic access blocked for an estimated 112 minutes. The council uses three Opus reviewers. At 45% a closed five-hour gate still rules out Astra.
3. **astra.handoff**. If usage rises from 45% to 46% during review, the review finishes. The main agent verifies the finding and implements it immediately. With room still available, the main agent can instead assign the verified fix to Astra in a new task.

### Edge Cases

- The account reports only the weekly window, as it did from July to August 2026. The gate applies the weekly rule and skips the 5h rule. A **Yield** then lasts 5 hours from the **Reading** that showed the rise.
- OpenAI reports a limit as reached. The gate refuses **Borrower** prompts, even during an **Override**.
- Anca's use and a **Borrower** turn overlap. The rise cannot be attributed, so no **Yield** starts, and the **Reserve** covers her.
- A **Borrower** turn ended a moment before a **Reading**. Usage can show up late, so a rise within 5 minutes after a **Borrower** turn ends counts as **Borrower** use.
- The sign-in has expired when a **Reading** is due. The reader does not renew the sign-in. It skips the **Reading**, and the gate falls back to the last fresh **Reading** or closes.
- The weekly window resets during a **Yield**. The **Yield** still lasts until the 5h reset.
- The usage endpoint answers 401, 403 or 429. The reader stops reading until an admin clears the stop, and files one issue.
- A new devvm user appears who is neither the **Owner** nor a listed **Borrower**. The gate treats them as a **Borrower**.
- OpenAI lists the windows as primary and secondary, and the weekly window can be the primary when it is the only one. The gate tells the windows apart by their length, 5 hours or 7 days, not by their position.
- A **Borrower** interrupts a turn, and Codex sends no turn end. The turn counts as running for at most 2 hours after it started.

## Requirements *(mandatory)*

### Functional Requirements

- **reading.schedule**: The system MUST take a **Reading** of both **Usage windows** every 30 minutes, and when a **Borrower** sends a prompt and the last **Reading** is more than 2 minutes old.
- **reading.history**: The system MUST store every **Reading** with its time, and keep at least 12 weeks of them.
- **reading.no-sign-in-renewal**: Taking a **Reading** MUST NOT renew or change the account's sign-in.
- **reading.stop-on-refusal**: After a 401, 403 or 429 from the usage endpoint, the system MUST take no further **Readings** until an admin clears the stop. It MUST file one issue for each stop.
- **reserve.weekly-shrinks**: The weekly **Reserve** MUST fall in a straight line, from the starting **Reserve** at the start of the window to 10% at reset.
- **reserve.five-hour-fixed**: The 5h **Reserve** MUST be 30% at all times.
- **gate.allowance**: A **Borrower** prompt MUST run only if, for every **Usage window** reported, the account's percent used is below 100 minus that window's **Reserve**.
- **gate.every-prompt**: The gate MUST check every **Borrower** prompt, in the Codex CLI and in T3, before the prompt reaches OpenAI. A turn that has already started MUST finish.
- **gate.explains-refusal**: A refused prompt MUST show the rule that refused it, the window, its percent used, the limit, and when the gate opens again.
- **gate.owner-exempt**: The **Owner**'s own devvm user MUST never be gated.
- **turn.recorded**: The system MUST record when each **Borrower** turn starts and ends.
- **yield.owner-activity**: A rise of at least 1 point in either window between two consecutive **Readings** MUST start a **Yield** if no **Borrower** turn ran between them or in the 5 minutes before the first. The **Yield** lasts until the 5h reset in the later **Reading**.
- **gate.stale-reading**: If a new **Reading** fails, the gate MUST use the last **Reading** if it is under 30 minutes old. Otherwise it MUST refuse **Borrower** prompts.
- **override.time-boxed**: `homelab codex budget --override <duration>` MUST let **Borrower** prompts past the **Allowance** for that duration: 2 hours by default, at most 4 hours. It MUST record who set it, when and for how long.
- **override.ceiling**: **Borrower** prompts MUST be refused at the **Ceiling** of 90% weekly or 80% 5h, and when OpenAI reports a limit as reached, even during an **Override**.
- **override.yield-applies**: A **Yield** MUST apply during an **Override**.
- **view.budget**: `homelab codex budget` MUST show, for each window: percent used, **Reserve**, **Allowance** and reset time. It MUST also show the age of the last **Reading**, any **Yield** or **Override** with its end time, and an open or closed verdict that names the reason.
- **reserve.learned**: Once there are 28 days of **Readings**, the starting weekly **Reserve** MUST be the **Owner**'s highest attributed use in any complete weekly window, plus 10 points. It MUST be at least 20% and at most 90%. Before 28 days it MUST be 50%. The **Owner**'s attributed use is the sum of the rises that started a **Yield**.
- **gate.shared-allowance**: All **Borrowers** MUST share one **Allowance**.
- **signin.group-readable**: The shared sign-in MUST stay usable by every devvm user in the Codex group, including after the sign-in renews itself.
- **away.switch**: `homelab codex budget --owner-away` and `--owner-back` MUST set whether the **Owner** is away. Only an admin or the **Owner** may run them. Each switch MUST record who set it and when. The latest switch wins, and with no switch the **Owner** is present.
- **away.ceiling-only**: While the **Owner** is away, each window's **Reserve** MUST be 100 minus its **Ceiling**, so the **Ceiling** is the only limit on use.
- **away.other-rules-apply**: While the **Owner** is away, the **Yield**, a **Stop**, a stale **Reading** and a reached limit MUST still refuse **Borrower** prompts.
- **away.kept**: The latest switch MUST be kept whatever its age.
- **away.shown**: `homelab codex budget` MUST show that the **Owner** is away, since when, and who set it.

- **pace.chart**: The T3 skill menu MUST offer `$codex-pace` for a timestamped thread snapshot of the current week. Plot account percentage remaining against a fixed straight line from 100% to 10% over seven days. Show the current Reserve and count everyone's use together.
- **pace.advice**: When open, show the unused current weekly Allowance spread evenly across the time left, for at most the next 24 hours. Recalculate each invocation, including when the Owner is back. Show five-hour room and reset separately. Advice MUST leave gate decisions and model selection unchanged.
- **pace.history**: Offer the preceding observed window when available. Label an early return to zero with a moving reset as provisional and its advice as estimated. Preserve the previous observations separately.
- **pace.blocked**: A closed verdict MUST take precedence over advice. Both the chart and the refusal message MUST lead with the reason and next known opening, then report both windows and resets. Mark missing or stale figures and unknown opening times explicitly.

- **astra.selection**: In Viktor's T3 sessions only, automatically ask Astra for a fresh, independent opinion when a serious attempt leaves a blocker or a high-stakes decision has competing credible solutions. Require a concrete unresolved question that benefits from a different model family. Keep the main model unchanged.
- **astra.pace**: Before each automatic Astra launch, including each council round and implementation, require an open ordinary budget and weekly use at or below 90% times the elapsed fraction of the week. Missing or invalid timing blocks automatic launch. Recheck at launch without rounding or slack. Let started tasks finish. Explicit requests keep the ordinary gate.
- **astra.council**: An eligible council MUST use two Opus reviewers and one Astra. Otherwise retain three Opus reviewers. Outside council use a separate Astra task only when eligible. Keep reviews independent, in fresh contexts and read-only.
- **astra.handoff**: After all reviews finish, the main agent MUST verify findings and assign the scope and files before Astra can implement a fix in a separate task. If the new check blocks Astra, the main agent MUST continue the fix without waiting.
- **astra.display**: Show explicit access and automatic budget eligibility separately beside weekly advice. When ahead, show estimated catch-up assuming unchanged usage. Mark provisional estimates. Eligibility alone never triggers work.

### Key Entities

- **Reading**: time taken; for each **Usage window**, the percent used, the window length and the reset time; whether OpenAI reports a limit as reached.
- **Borrower turn**: devvm user, start time, end time.
- **Yield**: start time, the **Reading** that triggered it, and its end time (the 5h reset).
- **Override**: who set it, start time, end time.
- **Stop**: the time, the status code, the issue it filed, and whether an admin has cleared it.
- **Owner switch**: who set it, when, and whether the **Owner** is away.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **outcome.no-prompt-over-allowance**: Over the first 4 weeks, no **Borrower** prompt starts while the account is above the **Allowance** without an **Override**. This is checked against the stored **Readings** and **Borrower** turns.
- **outcome.owner-never-limited**: Over the first 4 weeks, the account never reaches 100% in either window in a window where a **Borrower** turn ran.
- **outcome.quiet-week-usable**: In a weekly window with no **Owner** use, **Borrowers** may use up to 89% of the week by its last hour.
- **outcome.gate-fast**: The gate adds at most 2 seconds to a **Borrower** prompt, including a fresh **Reading**.
- **outcome.reading-budget**: The system makes at most 48 timed **Readings** a day, plus at most 1 for each 2 minutes of **Borrower** activity.
- **outcome.view-matches-codex**: The percentages that `homelab codex budget` prints match the ones Codex reports for the same moment within 1 point.

- **outcome.pace-accuracy**: Each open example in story 7 MUST match the expected weekly recommendation within 0.1 percentage point. No blocked example suggests starting work.

- **outcome.astra-routing**: Across story 8 fixtures, every automatic launch passes both checks. No routine task launches Astra and no explicit request is denied by the Pace block.

## Assumptions

- Anca knows about this arrangement and agrees to it.
- Plain ChatGPT chat uses a separate pool from Codex. Codex, ChatGPT Work and agents share the 5h and weekly windows. OpenAI's pages do not state this outright.
- The usage endpoint that Codex reads for its own status shows the account total for all devices, including Anca's laptop.
- OpenAI reports percentages as whole numbers, so a rise of 1 point is the smallest one we can see.
- Anca's use, on her laptop and on her devvm user, is visible only as rises in the account total. The gate does not check or record her devvm prompts, and her turns are not **Borrower** turns.
- Out of scope: per-Borrower shares, notifications to Anca, and ChatGPT chat usage.
