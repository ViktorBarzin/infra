# Data model: Codex budget

Each file holds one JSON object per line, in `/var/lib/codex-budget/`. Times are RFC 3339 UTC.

| File | Record | Fields |
|---|---|---|
| `readings.jsonl` | **Reading** | `at`, `by` (OS user), `windows[]` (each `{seconds, used_percent, reset_at}`), `limit_reached` |
| `turns.jsonl` | **Borrower turn** event | `at`, `user`, `session_id`, `turn_id`, `event` (`start` or `end`) |
| `overrides.jsonl` | **Override** | `at`, `user`, `until` |
| `stops.jsonl` | **Stop** | `at`, `by`, `status`, `issue` (number or null), `cleared_at` |
| `owner.jsonl` | **Owner switch** | `at`, `user`, `away` |

## Derived at decision time (not stored)

- **Window kind**: 300 min is the 5h window, and 10,080 min is the weekly window.
- **Starting Reserve**: 50 while there are fewer than 28 days of **Readings**. After that, clamp(**Owner**'s highest complete-week attributed use + 10, 20, 90).
- **Owner away**: the latest **Owner switch** at or before now says away. Each window's Reserve is then 100 minus its **Ceiling**, and the latest switch is never trimmed.
- **Weekly Reserve** at time t, while the Owner is present: `10 + (start - 10) × (reset_at - t) / window length`.
- **Yield**: in force when a rise of at least 1 point happened between consecutive **Readings** in the current 5h window and no **Borrower turn** overlapped it. It ends at that window's `reset_at`.
- **Verdict**: checked in this order:
  1. a **Stop**, or no **Reading** under 30 min old;
  2. `limit_reached`;
  3. the **Ceiling**;
  4. a **Yield**;
  5. the **Allowance**, which an active **Override** skips;
  6. otherwise open.

Records older than 12 weeks are trimmed when the reader runs.

## Derived pace snapshot

Use one clock and one budget verdict. Each weekly point contains observation time and 100 minus account use. Split on a reset boundary or an early return from positive use to zero. Group consecutive provisional zeros and anchor the week to the reported reset once use resumes. Keep observed points only. Never join separate windows or infer missing consumption.

For an open verdict, let R be the positive hours until weekly reset and A the current weekly Allowance minus used points. The recommendation is max(0, A) × min(24, R) / R. Round to one decimal for display. If R is missing or nonpositive, show that the estimate is unavailable. The five-hour figure is its own unused Allowance. An Override grants no extra suggested spend.

## Pace block

For a valid weekly window, elapsed fraction is the time since its start divided by its duration. Compare the reported account usage percentage with 90 times that fraction before display rounding. Equality permits a review if the ordinary verdict is open. Above the line, estimate catch-up at window start plus window duration times usage divided by 90. Recompute from the latest reading. Never promise an opening when another rule could still block it.
