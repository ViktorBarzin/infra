# Quickstart: check Viber messaging end to end

Prerequisites: the `viber` stack applied, the image built, Viktor's phone at hand.

1. `kubectl -n viber get pod viber-viktor-0`: Running, ready.
2. `homelab message link --via viber`: a QR code prints. Scan it from the phone (Viber > More > QR icon). Expect `linked`.
3. On the phone, forward one text message and one photo to your own notes chat.
4. `homelab message read --via viber --to "<notes chat>" --limit 5`: the forwarded text shows with `[fwd]`, identical text. The photo shows as `[photo] <path>` or `[photo not downloaded]`.
5. `homelab message read --via viber --to zzz-no-such-chat`: exit 1 and a list of chat names.
6. `kubectl -n viber delete pod viber-viktor-0`, wait for Ready, repeat step 4: same output, no new scan (outcome.restart-no-rescan).
7. `homelab message send --via viber --to "<notes chat>" "test from Claude"`, answer `y`: `sent`, and the phone shows the message from you.
8. Leave the pod idle for 31 minutes: `kubectl -n viber get sts viber-viktor` shows 0/0. Send yourself a message from another phone or chat, wait an hour, run read: the pod wakes and the message is there (outcome.wake-syncs-missed).
9. Key at rest check: take the key from the pod's `/run/viber/key` into a shell variable, then search the volume (`grep -rc` over `/data`), the pod logs and the repo for it. Expect 0 hits (outcome.no-key-at-rest).
10. Unit tests: `cd cli && go test -run Viber ./...` and `cd images/viber-session && python3 -m pytest`.
