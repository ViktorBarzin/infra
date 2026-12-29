#!/usr/bin/env bash
# Checks devvm-tmp-usage against a fake /tmp: which entries it reports, how it
# escapes their names, and that it replaces the .prom file whole.
#
# Run: bash playbooks/files/devvm/devvm-tmp-usage-test.sh
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$DIR/devvm-tmp-usage"

pass=0 fail=0
ok() { if "${@:2}"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }
no() { if "${@:2}"; then fail=$((fail+1)); echo "FAIL: $1"; else pass=$((pass+1)); fi; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
root="$tmp/tmp" textdir="$tmp/textfile"
mkdir -p "$root" "$textdir"
prom="$textdir/devvm_tmp_entries.prom"

mib() { head -c "$(( $2 * 1048576 ))" /dev/urandom > "$1"; }
mkdir -p "$root/big-cache/sub" "$root/.hidden-big" "$root/small"
mib "$root/big-cache/sub/a" 2
mib "$root/big-cache/b" 1
mib "$root/.hidden-big/a" 2
mib "$root/small/a" 0
mib "$root/big-file" 3
mkdir -p "$root/we\"ird\\name"; mib "$root/we\"ird\\name/a" 2
mkdir -p "$root/new"$'\n'"line"; mib "$root/new"$'\n'"line/a" 2

echo "stale" > "$prom"
run() { DEVVM_TMP_ROOT="$root" DEVVM_TMP_TEXTFILE="$prom" DEVVM_TMP_MIN_BYTES=1048576 bash "$SCRIPT"; }
run; rc=$?
out="$(cat "$prom")"

ok "it exits 0" test "$rc" -eq 0
ok "a large directory is reported with its whole size" \
  awk -v p="devvm_tmp_entry_bytes{path=\"$root/big-cache\"}" '$1==p && $2>=3*1048576 {f=1} END {exit !f}' <<<"$out"
ok "a large file is reported" grep -qF "devvm_tmp_entry_bytes{path=\"$root/big-file\"}" <<<"$out"
ok "a hidden entry is reported" grep -qF "path=\"$root/.hidden-big\"" <<<"$out"
no "an entry under the threshold is not" grep -qF "path=\"$root/small\"" <<<"$out"
no "entries below the top level are not" grep -qF "path=\"$root/big-cache/sub\"" <<<"$out"
ok "quotes and backslashes in a name are escaped" grep -qF "path=\"$root/we\\\"ird\\\\name\"}" <<<"$out"
ok "a newline in a name is escaped" grep -qF "path=\"$root/new\\nline\"}" <<<"$out"
ok "every sample line is one well-formed line" \
  awk '!/^#/ && !/^devvm_tmp_entr(y_bytes\{path="([^"\\]|\\.)*"\}|ies_last_run_timestamp_seconds) [0-9]+$/ {bad=1} END {exit bad}' "$prom"
ok "the run timestamp is written" grep -qE '^devvm_tmp_entries_last_run_timestamp_seconds [0-9]{10}$' <<<"$out"
no "the old file content is gone" grep -q stale <<<"$out"
ok "no temp file is left next to it" test "$(ls -A "$textdir")" = "devvm_tmp_entries.prom"
ok "node_exporter can read it" test "$(stat -c %a "$prom")" = 644

# An emptied /tmp drops its old series rather than keeping them.
rm -rf "${root:?}"/* "$root"/.hidden-big
run
ok "an empty /tmp leaves only the timestamp sample" \
  test "$(grep -vc '^#' "$prom")" -eq 1

echo "devvm-tmp-usage: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
