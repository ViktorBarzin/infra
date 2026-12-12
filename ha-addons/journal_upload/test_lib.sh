#!/bin/sh
# Tests for lib.sh. Run: sh test_lib.sh (no Pi needed).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
. "$here/lib.sh"
fail=0
check() { # name expected actual
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1"; printf 'want:\n%s\ngot:\n%s\n' "$2" "$3"; fail=1; fi
}

want='[Service]
DynamicUser=no
User=systemd-journal-upload
ExecStart=
ExecStart=/usr/lib/systemd/systemd-journal-upload --save-state=/run/journal-upload/state -u http://10.0.20.200:19532'
check "drop-in without cursor" "$want" "$(render_dropin http://10.0.20.200:19532 /run/journal-upload/state)"

want='[Service]
DynamicUser=no
User=systemd-journal-upload
ExecStart=
ExecStart=/usr/lib/systemd/systemd-journal-upload --save-state=/run/journal-upload/state -u http://10.0.20.200:19532 --cursor="s=abc;i=1;b=x"'
check "drop-in with first-run cursor" "$want" "$(render_dropin http://10.0.20.200:19532 /run/journal-upload/state 's=abc;i=1;b=x')"

want='[Journal]
RuntimeMaxUse=48M'
check "journald drop-in caps the RAM journal" "$want" "$(render_journald_dropin 48M)"

tmp=$(mktemp -d)
printf '{"url": "http://10.0.20.200:19532"}' > "$tmp/options.json"
check "url from options" "http://10.0.20.200:19532" "$(option_url "$tmp/options.json")"
printf '{}' > "$tmp/options.json"
check "missing url is empty" "" "$(option_url "$tmp/options.json")"

printf '{"url": "http://10.0.20.200:19532"}' > "$tmp/options.json"
check "ram journal defaults to 48M" "48M" "$(option_ram_journal "$tmp/options.json")"
printf '{"url": "http://10.0.20.200:19532", "ram_journal": "256M"}' > "$tmp/options.json"
check "ram journal from options" "256M" "$(option_ram_journal "$tmp/options.json")"
check "size 256M is valid" "yes" "$(valid_size 256M && echo yes || echo no)"
check "size 1G is valid" "yes" "$(valid_size 1G && echo yes || echo no)"
check "size without unit is invalid" "no" "$(valid_size 256 && echo yes || echo no)"
check "size with spaces is invalid" "no" "$(valid_size '256M x' && echo yes || echo no)"
check "empty size is invalid" "no" "$(valid_size '' && echo yes || echo no)"

check "cursor line parsed" "s=abc;i=1;b=x" "$(printf '%s\n' '{"__CURSOR":"s=abc;i=1;b=x","MESSAGE":"hi"}' | first_cursor)"
check "no entries gives empty cursor" "" "$(printf '' | first_cursor)"

state='# This is private data. Do not parse.
LAST_CURSOR=s=3f2a;i=bb12;b=9c1e;m=1a2b;t=6461a0c3;x=77ef'
check "cursor read from state file" "s=3f2a;i=bb12;b=9c1e;m=1a2b;t=6461a0c3;x=77ef" "$(printf '%s\n' "$state" | state_cursor)"
check "state file without cursor is empty" "" "$(printf '# This is private data.\n' | state_cursor)"
check "real cursor accepted" "yes" "$(valid_cursor 's=3f2a;i=bb12;b=9c1e;m=1a2b;t=6461a0c3;x=77ef' && echo yes || echo no)"
check "cursor with quote refused" "no" "$(valid_cursor "s=1';reboot;'" && echo yes || echo no)"
check "empty cursor refused" "no" "$(valid_cursor '' && echo yes || echo no)"

check "url accepted" "yes" "$(valid_url http://10.0.20.200:19532 && echo yes || echo no)"
check "url with quote refused" "no" "$(valid_url 'http://x" ; rm' && echo yes || echo no)"
check "https accepted" "yes" "$(valid_url https://logs.example:443 && echo yes || echo no)"
check "empty url refused" "no" "$(valid_url '' && echo yes || echo no)"
c='s=3f2a;i=bb12;b=9c1e'
check "stuck count grows while the cursor stands and newer entries wait" "3" "$(stuck_rounds 2 "$c" "$c" yes)"
check "stuck count resets when the cursor moves" "0" "$(stuck_rounds 5 "$c" 's=3f2a;i=bb13;b=9c1e' yes)"
check "stuck count resets when nothing newer waits" "0" "$(stuck_rounds 5 "$c" "$c" no)"
check "stuck count stays 0 without a cursor" "0" "$(stuck_rounds 5 '' '' yes)"
rm -rf "$tmp"
exit $fail
