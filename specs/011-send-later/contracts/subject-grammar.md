# Contract: the time at the start of the subject

Case-insensitive. One or more spaces separate the parts. The rest of the
subject follows after a space and may be empty.

```text
subject   = time SP rest
time      = absolute / dayword / relative
absolute  = YYYY "-" MM "-" DD SP HH ":" MM SP zone
dayword   = ("today" / "tomorrow" / "mon" / "tue" / "wed" / "thu" / "fri" / "sat" / "sun") SP HH ":" MM SP zone
relative  = "in" SP 1*DIGIT ("m" / "h" / "d")
zone      = iana-name / city / offset
iana-name = an IANA zone, e.g. "Europe/Sofia"
city      = the last part of exactly one IANA zone, e.g. "Sofia", "London", "New_York"
offset    = ("+" / "-") HH ":" MM
```

Rules:
- Weekday means the next occurrence after today in that zone; `today` with a past time is late (60-minute rule).
- `HH` is 00 to 23. `in 0m` is unreadable.
- A subject with no time at the start fails with "no time"; a time-like start that does not match fails with "unreadable time"; an absolute or day-word time with nothing after it fails with "missing zone"; a word after the time that is no zone and has no `/` fails with "missing or unknown zone", because it may be a mistyped city or the first word of the subject; one with a `/` fails with "unknown zone".
- Rewritten form (`rewrite.exact-time`): `YYYY-MM-DD HH:MM <zone>` where zone is the IANA name (for `iana-name` and `city`), the offset as written, or `UTC` for `relative`.

Examples (seen Monday 2026-12-28 14:05 UTC):

| Typed | Rewritten |
|---|---|
| `2026-12-29 09:00 Europe/Sofia Hello` | unchanged |
| `tomorrow 09:00 London Hello` | `2026-12-29 09:00 Europe/London Hello` |
| `mon 08:30 +02:00 Hi` | `2027-01-04 08:30 +02:00 Hi` |
| `in 2h Hi` | `2026-12-28 16:05 UTC Hi` |
| `09:00 Hello` | Failed: unreadable time |
| `2026-12-29 09:00 Hello` | Failed: missing or unknown zone |
| `Hello` | Failed: no time |
