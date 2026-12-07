#!/usr/bin/env bash
# Checks modules/vault/kv_field/read-field.sh offline, against a fake vault
# CLI on PATH:
#
#   1. A string field comes back as {"value": <the string>}, byte for byte.
#   2. A missing field, a field that is not a string, and a failed vault read
#      all exit non-zero.
#   3. No value of another field of the path reaches stdout or stderr, in
#      success or failure.
#
# Needs bash and jq.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$HERE/modules/vault/kv_field/read-field.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

OTHER="other-field-value-must-not-leak"
CONFIG='{"alice":{"role":"namespace-owner","namespaces":["alice"]}}'
jq -n --arg other "$OTHER" --arg config "$CONFIG" \
  '{data: {data: {k8s_users: $config, api_key: $other, count: 3}, metadata: {version: 7}}}' > "$TMP/secret.json"

mkdir -p "$TMP/bin"
cat > "$TMP/bin/vault" <<EOF
#!/usr/bin/env bash
# Fake vault CLI: answers only "kv get -format=json -mount=secret platform".
[ "\$*" = "kv get -format=json -mount=secret platform" ] || { echo "fake vault: unexpected args: \$*" >&2; exit 2; }
[ -n "\${FAKE_VAULT_FAIL:-}" ] && { echo "permission denied" >&2; exit 2; }
cat "$TMP/secret.json"
EOF
chmod +x "$TMP/bin/vault"

run() { # <query json> -> sets OUT, ERR, RC
  OUT=$(printf '%s' "$1" | PATH="$TMP/bin:$PATH" bash "$SCRIPT" 2>"$TMP/err")
  RC=$?
  ERR=$(cat "$TMP/err")
}
no_leak() { # <case>
  case "$OUT$ERR" in *"$OTHER"*) fail "$1: another field's value leaked" ;; esac
}

run '{"mount":"secret","path":"platform","field":"k8s_users"}'
[ "$RC" = 0 ] || fail "string field: exit $RC ($ERR)"
[ "$(jq -r .value <<<"$OUT")" = "$CONFIG" ] || fail "string field: value differs"
[ "$(jq -c 'keys' <<<"$OUT")" = '["value"]' ] || fail "string field: output must hold only value"
no_leak "string field"

run '{"mount":"secret","path":"platform","field":"missing"}'
[ "$RC" != 0 ] || fail "missing field: exit 0"
no_leak "missing field"

run '{"mount":"secret","path":"platform","field":"count"}'
[ "$RC" != 0 ] || fail "number field: exit 0"
no_leak "number field"

FAKE_VAULT_FAIL=1 run '{"mount":"secret","path":"platform","field":"k8s_users"}'
[ "$RC" != 0 ] || fail "vault failure: exit 0"

if [ "$FAILS" = 0 ]; then echo "PASS: kv-field"; else echo "$FAILS failure(s)"; exit 1; fi
