# Data model: Codex budget

Each file holds one JSON object per line, in `/var/lib/codex-budget/`. Times are RFC 3339 UTC.

| File | Record | Fields |
|---|---|---|
| `readings.jsonl` | **Reading** | `at`, `by` (OS user), `windows[]` (each `{seconds, used_percent, reset_at}`), `limit_reached` |
| `stops.jsonl` | **Stop** | `at`, `by`, `status`, `issue` (number or null), `cleared_at` |

`last-failed-attempt.json` holds the last request that failed without a refusal, one object `{at, by, error}`. The view does not retry within 2 minutes of it.

Window kind is derived, not stored: a window of a day or longer is the weekly window, a shorter one is the 5h window.

Records older than 12 weeks are trimmed when the reader runs; an uncleared **Stop** stays.

Until 2026-12-27 the directory also held `turns.jsonl`, `overrides.jsonl` and `owner.jsonl` for the prompt gate. Nothing reads them now.

## Derived pace snapshot (proposed)

Use one clock. Each weekly point contains observation time and 100 minus account use. Split on a reset boundary or an early return from positive use to zero. Group consecutive provisional zeros and anchor the week to the reported reset once use resumes. Keep observed points only. Never join separate windows or infer missing consumption.

Let R be the positive hours until weekly reset and A be 90 minus the weekly percent used. The recommendation is max(0, A) × min(24, R) / R. Round to one decimal for display. If R is missing or nonpositive, show that the estimate is unavailable. The five-hour figure is 100 minus its percent used.

## Pace block (proposed)

For a valid weekly window, elapsed fraction is the time since its start divided by its duration. Compare the reported account usage percentage with 90 times that fraction before display rounding. Equality permits a review if no limit is reached. Above the line, estimate catch-up at window start plus window duration times usage divided by 90. Recompute from the latest reading. Never promise an opening when another rule could still block it.
