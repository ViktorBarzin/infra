# Contract: build-gate socket

Unix stream socket `/run/build-gate/sock`, mode 0666. The request is read until the client half-closes, so a multi-line command works; one reply line, then the daemon closes. The caller's uid comes from `SO_PEERCRED`, never from the request.

| Request | Reply | Used by |
|---|---|---|
| `status` | JSON: `{"holders":[{"user","pid","argv","since","how"}],"waiters":[...],"psi_full_avg10":N,"slots":3,"light":N}` (`light`: light results since start, counted instead of logged) | `build-gate status`, people |
| `would-wait <command text>` | `no` (light, or a usable slot is free and PSI under 40) or `yes <notice>` | the Claude hook (`claude.background-when-full`) |

`would-wait` classifies the shell text by splitting it on `;`, `&&`, `||`, `|` and newlines and classifying each simple command's words as an argv (classification.md); any heavy part makes the whole command heavy. A `no` for a heavy command reserves a place for that user for 10 s, so hooks asking at once do not all hear `no`; the reservation only affects later `would-wait` answers, never a real exec. The BPF hold is the enforcement, the answer is advice.

A client that cannot connect within 200 ms treats the gate as down and does nothing (`safety.fail-open`).

## Journald lines

`build-gate: event=<admit|wait|nested|release|gone|timeout|signalled|resumed-by-other|hold-failed|fail-open|drop> user=<u> pid=<p> wait_s=<n> slot=<n> argv="<first 120 chars>"`. Light results write no line: agents run `node` and `python` constantly, and each line is a write to the slow disk.
