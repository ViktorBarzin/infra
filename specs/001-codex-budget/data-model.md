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
