#!/usr/bin/env bash
# Tests for the paths t3-preview-pin locks in page cache.
#
# T3 keeps every chrome-headless-shell it ever downloaded and starts the
# newest. Pinning an old one costs ~280 MB for nothing and leaves the browser
# T3 does start on the saturated disk, which is the failure the pin exists for
# (infra#350). Version strings must compare numerically: 99.x sorts after
# 100.x as text.
set -uo pipefail
SCRIPT="$(dirname "$0")/t3-preview-pin"
pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL %s\n     %s\n' "$1" "$2"; fail=$((fail+1)); }

root=$(mktemp -d); trap 'rm -rf "$root"' EXIT
for v in 99.0.1.1 100.0.2.2; do
  mkdir -p "$root/home/alice/.t3/tools/chrome-headless-shell/linux64/$v"
done
mkdir -p "$root/home/alice/.cache/fontconfig" "$root/home/bob/.t3" "$root/etc-fonts"

out=$(T3_PREVIEW_PIN_HOME_ROOT="$root/home" \
      T3_PREVIEW_PIN_SYSTEM_PATHS="$root/etc-fonts $root/missing" \
      "$SCRIPT" --list 2>&1)

newest="$root/home/alice/.t3/tools/chrome-headless-shell/linux64/100.0.2.2"
if grep -qxF "$newest" <<<"$out"; then ok "pins the newest browser"; else bad "pins the newest browser" "$out"; fi
if grep -q '99.0.1.1' <<<"$out"; then bad "skips older browsers" "$out"; else ok "skips older browsers"; fi
if grep -qxF "$root/home/alice/.cache/fontconfig" <<<"$out"; then ok "pins the user's font cache"; else bad "pins the user's font cache" "$out"; fi
if grep -qxF "$root/etc-fonts" <<<"$out"; then ok "pins existing system paths"; else bad "pins existing system paths" "$out"; fi
if grep -q 'missing' <<<"$out"; then bad "skips missing system paths" "$out"; else ok "skips missing system paths"; fi
if grep -q '/bob/' <<<"$out"; then bad "skips users without a browser" "$out"; else ok "skips users without a browser"; fi

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
