#!/usr/bin/env bash
# Runs the pages Caddyfile from stacks/learn/main.tf in the same Caddy image the
# learn pod runs, against a small fixture tree laid out like viktor/pages, and
# checks the owner-secret routing (ADR-0042, 2026-12-14 amendment):
#   - GET /_owner/<token> answers 200 with the stored secret only to the
#     identity mapped to the publisher's Space, and 404 to everyone else;
#   - no other path serves a .pages-owner-* file to anyone: the identity
#     handles (which fall through into other Spaces), /shared, Valia's and
#     Anca's handles, the public /p/ and /c/ paths, and encoded or dotted
#     forms of those paths;
#   - the Bundle marker the shell reads is still served to the admins;
#   - /_state/ (a public link's saved value, served by pages-publish through
#     its own ingress) is a 404 here for everyone, so a misrouted request never
#     reaches the identity handles, and the shell carries the pages:state
#     bridge (2026-12-16 amendment).
# Forward auth is not in this picture: Caddy sees X-Authentik-Username as sent,
# which is what a request reaching the pod with that header looks like.
#
# Needs docker. Usage: tests/pages-caddy.test.sh
set -euo pipefail
umask 077

repo=$(cd "$(dirname "$0")/.." && pwd)
main="$repo/stacks/learn/main.tf"
image=$(sed -n 's/.*image *= *"\(docker.io\/library\/caddy:[^"]*\)".*/\1/p' "$main" | head -1)
[ -n "$image" ] || { echo "no caddy image in $main" >&2; exit 1; }

work=$(mktemp -d "${TMPDIR:-/var/tmp}/pages-caddy.XXXXXX")
name="pages-caddy-test-$$"
cleanup() { docker rm -f "$name" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT

# The Caddyfile heredoc, with its indentation removed the way <<-EOT does.
awk '/Caddyfile *= <<-EOT/{on=1; next} on && /^ *EOT$/{exit} on' "$main" | sed 's/^      //' >"$work/Caddyfile"
cp "$repo/stacks/learn/pages-shell.html" "$work/pages-shell.html"

tok_w=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb   # public link to Viktor's Bundle
tok_s=22222222222222222222222222222222   # public link to a shared Bundle
tok_e=33333333333333333333333333333333   # public link to emo's Bundle
tok_p=44444444444444444444444444444444   # public link to a single page
tok_n=55555555555555555555555555555555   # public link to a Bundle with no secret
cap_w=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
sw=SECRET-WIZARD-7f3a
se=SECRET-EMO-91bc
ss=SECRET-SHARED-WIZARD-c0de

t="$work/tree"
mkdir -p "$t"/{wizard/2026-12-14-b,wizard/2026-12-14-n,shared/2026-12-14-s,emo/2026-12-14-e,anca,valia,p/$tok_p,c,assets}
for d in wizard emo shared anca valia; do echo "<title>$d</title>" >"$t/$d/index.html"; done
echo "<title>page</title>" >"$t/wizard/page.html"
# /healthz answers 200 only once git-sync has checked out the tree, which it
# tells by assets/page.css.
echo "body {}" >"$t/assets/page.css"
for b in wizard/2026-12-14-b wizard/2026-12-14-n shared/2026-12-14-s emo/2026-12-14-e; do
  echo "<title>$b</title>" >"$t/$b/index.html"
  echo "{\"cap\": \"$cap_w\"}" >"$t/$b/.pages-bundle.json"
done
printf '{"secret": "%s"}' "$sw" >"$t/wizard/2026-12-14-b/.pages-owner-wizard.json"
printf '{"secret": "%s"}' "$ss" >"$t/shared/2026-12-14-s/.pages-owner-wizard.json"
printf '{"secret": "%s"}' "$se" >"$t/emo/2026-12-14-e/.pages-owner-emo.json"
ln -s ../wizard/2026-12-14-b "$t/p/$tok_w"
ln -s ../shared/2026-12-14-s "$t/p/$tok_s"
ln -s ../emo/2026-12-14-e "$t/p/$tok_e"
ln -s ../wizard/2026-12-14-n "$t/p/$tok_n"
ln -s ../../wizard/page.html "$t/p/$tok_p/index.html"
ln -s ../wizard/2026-12-14-b "$t/c/$cap_w"
chmod -R a+rX "$work"

docker run -d --name "$name" -p 127.0.0.1::8080 \
  -v "$work/Caddyfile:/etc/caddy/Caddyfile:ro" \
  -v "$work/pages-shell.html:/etc/caddy/pages-shell.html:ro" \
  -v "$t:/repo/src/current:ro" "$image" >/dev/null
port=$(docker port "$name" 8080/tcp | head -1 | sed 's/.*://')
base="http://127.0.0.1:$port"
for _ in $(seq 50); do curl -fs "$base/healthz" >/dev/null 2>&1 && break; sleep 0.2; done
curl -fs "$base/healthz" >/dev/null || { docker logs "$name" >&2; exit 1; }

fail=0
# req <user|-> <path> [sec-fetch-dest]: prints "<status> <body>"
req() {
  local args=(-s -o "$work/body" -w '%{http_code}' --path-as-is -H 'Host: pages.viktorbarzin.me')
  [ "$1" != - ] && args+=(-H "X-Authentik-Username: $1")
  [ -n "${3:-}" ] && args+=(-H "Sec-Fetch-Dest: $3")
  local code; code=$(curl "${args[@]}" "$base$2")
  echo "$code $(cat "$work/body")"
}
expect() { # expect <want status> <want body substring or -> <user> <path>
  local got; got=$(req "$3" "$4")
  if [ "${got%% *}" != "$1" ] || { [ "$2" != - ] && [[ "$got" != *"$2"* ]]; }; then
    echo "FAIL: $3 GET $4 -> ${got:0:120} (want $1 ${2})"; fail=1
  else
    echo "ok:   $3 GET $4 -> ${got%% *}"
  fi
}

echo "--- /_owner/<token>"
expect 200 "$sw" vbarzin "/_owner/$tok_w"
expect 200 "$sw" vbarzin@gmail.com "/_owner/$tok_w"
expect 200 "$ss" vbarzin "/_owner/$tok_s"
expect 200 "$se" emil.barzin "/_owner/$tok_e"
expect 200 "$se" emil.barzin@gmail.com "/_owner/$tok_e"
for u in emil.barzin emil.barzin@gmail.com ancaelena98 ancaelena98@gmail.com valentinakolevabarzina - vbarzin.evil xvbarzin; do
  expect 404 - "$u" "/_owner/$tok_w"
  expect 404 - "$u" "/_owner/$tok_s"
done
for u in vbarzin ancaelena98 -; do expect 404 - "$u" "/_owner/$tok_e"; done
expect 404 - vbarzin "/_owner/$tok_n"
expect 404 - vbarzin "/_owner/$tok_p"
expect 404 - vbarzin "/_owner/99999999999999999999999999999999"
expect 404 - vbarzin "/_owner/$tok_w/"
expect 404 - vbarzin "/_owner/${tok_w^^}"

echo "--- no other path serves an owner file"
paths=(
  "/2026-12-14-b/.pages-owner-wizard.json"
  "/wizard/2026-12-14-b/.pages-owner-wizard.json"
  "/emo/../wizard/2026-12-14-b/.pages-owner-wizard.json"
  "/2026-12-14-b/%2epages-owner-wizard.json"
  "/2026-12-14-b/%2Epages-owner-wizard.json"
  "//2026-12-14-b/.pages-owner-wizard.json"
  "/2026-12-14-b/./.pages-owner-wizard.json"
  "/2026-12-14-s/.pages-owner-wizard.json"
  "/shared/2026-12-14-s/.pages-owner-wizard.json"
  "/2026-12-14-e/.pages-owner-emo.json"
  "/emo/2026-12-14-e/.pages-owner-emo.json"
  "/p/$tok_w/.pages-owner-wizard.json"
  "/p/$tok_w/%2epages-owner-wizard.json"
  "/p/$tok_s/.pages-owner-wizard.json"
  "/p/$tok_e/.pages-owner-emo.json"
  "/c/$cap_w/.pages-owner-wizard.json"
  "/c/$cap_w/%2epages-owner-wizard.json"
  "/prep/../wizard/2026-12-14-b/.pages-owner-wizard.json"
)
for u in - vbarzin emil.barzin ancaelena98 valentinakolevabarzina; do
  for p in "${paths[@]}"; do
    for dest in iframe document; do
      got=$(req "$u" "$p" "$dest")
      if [[ "$got" == 200* ]] || [[ "$got" == *SECRET-* ]]; then
        echo "FAIL: $u GET $p ($dest) -> ${got:0:120}"; fail=1
      fi
    done
  done
done
[ "$fail" = 0 ] && echo "ok:   ${#paths[@]} paths x 5 identities x 2 dests: none served a secret"

echo "--- the shell's own reads still work"
expect 200 '"cap"' vbarzin "/2026-12-14-b/.pages-bundle.json"
expect 200 '"cap"' emil.barzin "/2026-12-14-b/.pages-bundle.json"
expect 200 '<title>wizard/2026-12-14-b' - "/p/$tok_w/"
expect 200 '<title>wizard/2026-12-14-b' - "/c/$cap_w/"
got=$(req - "/p/$tok_w/" document)
[[ "$got" == 200*"pages:owner"* ]] && echo "ok:   the shell carries the owner bridge" || { echo "FAIL: shell at /p/ lacks pages:owner"; fail=1; }
[[ "$got" == *'"pages:state"'* ]] && echo "ok:   the shell carries the state bridge" || { echo "FAIL: shell at /p/ lacks pages:state"; fail=1; }

echo "--- /_state/ is not this pod's to answer"
mkdir -p "$t/wizard/_state" && echo "STATE-LEAK" >"$t/wizard/_state/$tok_w" && chmod -R a+rX "$t/wizard/_state"
for u in - vbarzin emil.barzin ancaelena98 valentinakolevabarzina; do
  for p in "/_state/$tok_w" "/_state/" "/_state" "/_state/../_state/$tok_w" "/wizard/../_state/$tok_w"; do
    for dest in iframe document; do
      got=$(req "$u" "$p" "$dest")
      if [ "${got%% *}" != 404 ] || [[ "$got" == *STATE-LEAK* ]]; then
        echo "FAIL: $u GET $p ($dest) -> ${got:0:120} (want 404)"; fail=1
      fi
    done
  done
done
[ "$fail" = 0 ] && echo "ok:   /_state/ paths x 5 identities x 2 dests: all 404"

exit "$fail"
