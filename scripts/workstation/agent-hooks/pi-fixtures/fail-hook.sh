#!/bin/sh
# Fake hook that crashes, for test_pi_extension.mjs.
cat >/dev/null
echo 'Traceback: boom' >&2
exit 1
