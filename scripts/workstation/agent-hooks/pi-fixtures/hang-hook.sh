#!/bin/sh
# Fake hook that never finishes, for test_pi_extension.mjs: writes its pid to
# $1 so the test can check the timeout killed it, then sleeps.
cat >/dev/null
echo $$ > "$1"
exec sleep 30
