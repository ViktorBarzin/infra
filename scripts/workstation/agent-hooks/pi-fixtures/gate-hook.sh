#!/bin/sh
# Fake `homelab codex budget gate` for test_pi_extension.mjs. Records its
# payload as "gate", then answers in the form named by $1.
payload="$(cat)"
printf '%s' "$payload" | sh "$(dirname "$0")/record-hook.sh" gate
case "$1" in
	allow) echo '{}' ;;
	stop) echo '{"continue":false,"stopReason":"Codex budget: the Reserve is spent"}' ;;
	decision) echo '{"decision":"block","reason":"Codex budget: decision form"}' ;;
	exit2) echo 'Codex budget: exit 2 form' >&2; exit 2 ;;
	exit2-silent) exit 2 ;;
esac
exit 0
