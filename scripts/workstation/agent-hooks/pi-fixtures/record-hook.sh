#!/bin/sh
# Fake hook for test_pi_extension.mjs. Appends one JSON line to
# $AGENT_HOOKS_TEST_LOG: the hook's name ($1), the harness it was told it runs
# under, its process group, and the payload it read on stdin. With a delay in
# $2 it sleeps first, so a test can tell a detached hook from an awaited one.
name="$1"
payload="$(cat)"
[ -n "$2" ] && sleep "$2"
pgid="$(ps -o pgid= -p $$ | tr -d ' ')"
printf '{"name":"%s","harness":"%s","pgid":%s,"payload":%s}\n' \
	"$name" "$AGENT_HOOKS_HARNESS" "$pgid" "${payload:-null}" >> "$AGENT_HOOKS_TEST_LOG"
