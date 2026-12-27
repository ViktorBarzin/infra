# CLI contract: `homelab codex budget`

| Verb | Tier | Output | Exit |
|---|---|---|---|
| `codex budget [--json]` | read | Table per window: used %, Reserve, Allowance, reset (local time); Reading age; starting Reserve or "Owner away since"; Yield or Override with end; verdict line | 0 |
| `codex budget --override [D]` | write | Confirms the Override and its end. D defaults to 2h, max 4h | 0, or 2 over 4h |
| `codex budget --clear-stop` | write (admins) | Confirms the Stop is cleared | 0 |
| `codex budget --owner-away` / `--owner-back` | write (admins, the Owner) | Confirms the switch | 0 |
| `codex budget read` | write | One line: the Reading, or why it was skipped | 0, or 1 on a Stop |
| `codex budget gate` | write | Hook JSON on stdout (below) | always 0 |
| `codex budget turn-end` | write | nothing | always 0 |

## Hook input and output

`gate` and `turn-end` read Codex's hook JSON on stdin. They use `session_id` and `turn_id`.

When the gate is open, `gate` prints `{}`. When it is closed, it prints:

```json
{"continue": false, "stopReason": "Codex budget: weekly allowance reached. Estimated opening Thu 17 Dec 14:00. Weekly 58% used, Allowance 56%, Reserve for Anca 44%, resets Fri 18 Dec 09:12. 5h 12% used, Allowance 70%, resets Wed 16 Dec 19:00. See homelab codex budget"}
```

Verdict line in the table:

- `open`
- `closed: weekly over Allowance until ~Thu 17 Dec 14:00`
- `closed: Yield to Anca until 15:42`
- `closed: no fresh reading (stop: 429 at 12:03, issue #312)`

## T3 pace snapshot

`$codex-pace` uses one agent turn. It shows the current window first and offers the previous window when present. Its inputs are the existing budget verdict and time-ordered account readings. Exclude user identifiers, prompt content and credentials. The normal refusal path must work before the skill can run.

## Automatic launch check

Proposed `homelab codex budget --automatic --json` returns the ordinary verdict, the automatic verdict, the deciding rule, reading time, provisional status and estimated catch-up when known. A closed or unavailable automatic result prevents dispatch. Direct requests keep the ordinary interface. The chart can display the same result but a displayed snapshot cannot authorise a later launch.
