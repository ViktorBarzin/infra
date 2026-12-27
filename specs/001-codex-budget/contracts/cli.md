# CLI contract: `homelab codex budget`

| Verb | Tier | Output | Exit |
|---|---|---|---|
| `codex budget [--json]` | write (it may take a Reading) | Table per window: used %, reset (local time); Reading age and who took it; a reached limit; last refresh failure; any Stop | 0 |
| `codex budget --clear-stop` | write (admins) | Confirms the Stop is cleared | 0 |
| `codex budget read` | write | One line: the Reading, or why it was skipped | 0, or 1 on a Stop |

Example:

```text
Codex usage of Anca's shared Codex account
WINDOW  USED  RESETS
5h      12%   Sat 12 Dec 12:30
weekly  58%   Fri 18 Dec 10:00
Reading: 1 min old (Sat 12 Dec 09:59, by wizard)
```

`--json` prints `windows[]` (`kind`, `seconds`, `used_percent`, `reset_at`), `limit_reached`, `reading_at`, `reading_age_seconds`, `refresh_error` and `stop`.

The `gate` and `turn-end` hook verbs and the `--override`, `--owner-away` and `--owner-back` flags were removed on 2026-12-27.

## T3 pace snapshot (proposed)

`$codex-pace` uses one agent turn. It shows the current window first and offers the previous window when present. Its inputs are time-ordered account readings. Exclude user identifiers, prompt content and credentials.

## Automatic launch check (proposed)

`homelab codex budget --automatic --json` returns the automatic verdict, the deciding rule, reading time, provisional status and estimated catch-up when known. A closed or unavailable result prevents dispatch. Direct requests never call it. The chart can display the same result but a displayed snapshot cannot authorise a later launch.
