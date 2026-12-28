# Quickstart: prove send later works

Prerequisites: the stack is applied (`homelab tf apply mailserver`, `homelab tf apply monitoring`), the pod `send-later` is Ready, and the `Send Later` group is on for Viktor's Slack in notify.

1. **Unit tests**: `python3 -m unittest discover -s stacks/mailserver/modules/mailserver/send-later -p "test_*.py"` passes; the GitHub Actions run of `send-later.yml` on the pushed commit is green.
2. **Rewrite** (`outcome.rewrite-under-30s`): APPEND a draft to me@ `Send Later` with subject `in 3m send-later test` and To set to a test address. Within 30 s the subject reads `<date> <time> UTC send-later test`.
3. **On time, devices off** (`outcome.on-time-devices-off`): the message arrives at the test address within 1 min of the rewritten time, subject `send-later test`; me@ Sent holds a copy; `Send Later` is empty. Viktor's Mac Thunderbird and iPhone are not involved (the draft is put there over IMAP from the devvm).
4. **Bcc** (`send.hides-bcc`): repeat with a Bcc recipient; both get it and the received headers name no Bcc.
5. **Failures** (`fail.*`): move in `Hello`, `2026-12-29 09:00 Hello` and `2026-12-28 08:00 Europe/London late` (more than 60 minutes ago); each lands in `Send Later/Failed` with `X-Send-Later-Error`, and `SendLaterFailed` fires once per message with subject and reason. Delete them; the alerts resolve.
6. **Restart** (`watch.resumes`): schedule `in 4m restart test`, delete the pod after the rewrite, and check it is still sent on time.
7. **Down alert** (`health.alerts-when-down`): scale to 0 in a transient test, see `SendLaterDown` firing within 10 minutes, scale back. Check first that no one is applying the mailserver stack: an apply puts the replica back and ends the test.
8. **Clients**: from Thunderbird and from the iPhone, save a draft `in 5m client test`, move it to `Send Later`, see the rewrite and the send. If the iPhone cannot move a draft, stop and tell Viktor before release.
