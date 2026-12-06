#!/usr/bin/env bash
# Tests for scripts/tofu-transit-key, the OpenTofu external key provider that
# takes Tier-1 state data keys from the Vault transit key tofu-state
# (ADR-0046). It runs against a throwaway Vault dev server; HOME is a temp
# directory, so ~/.vault-token is never touched.
#
# The test checks that the program:
#   writes the protocol header as its first line;
#   with input null, returns a 32-byte encryption key and only that key, with
#     the transit-wrapped copy in meta.external_data;
#   with that meta as input, returns the same key as the decryption key, plus
#     a new encryption key with its own meta;
#   fails, and prints no keys, when the wrapped key was altered, when the meta
#     names another transit key, when the token may not decrypt, and when
#     Vault does not answer;
#   never writes a key to stderr.
# When OpenTofu is on PATH (or in $TOFU), it also checks the real consumer:
# tofu apply writes an encrypted state, tofu plan reads it back, and tofu plan
# fails once Vault is down.
#
# Run: bash scripts/tofu-transit-key.test.sh   (needs vault, jq)
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PROG="$HERE/tofu-transit-key"
TMP="$(mktemp -d)"
VPORT="${VPORT:-$((19200 + RANDOM % 500))}"
ROOT_TOKEN="root-tofu-transit-key-test"
TOFU_BIN="${TOFU:-$(command -v tofu || true)}"
export HOME="$TMP/home" VAULT_ADDR="http://127.0.0.1:$VPORT" VAULT_TOKEN="$ROOT_TOKEN"
mkdir -p "$HOME"
VPID=""
cleanup() { [ -n "$VPID" ] && kill "$VPID" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT

FAILS=0
ok() { echo "ok   $1"; }
bad() { echo "BAD  $1"; FAILS=$((FAILS + 1)); }

vault server -dev -dev-no-store-token -dev-root-token-id="$ROOT_TOKEN" -dev-listen-address="127.0.0.1:$VPORT" >"$TMP/vault.log" 2>&1 &
VPID=$!
for _ in $(seq 1 30); do vault status >/dev/null 2>&1 && break; sleep 1; done
vault status >/dev/null 2>&1 || { echo "FAIL: dev vault did not start"; tail "$TMP/vault.log"; exit 1; }

vault secrets enable transit >/dev/null
vault write -f transit/keys/tofu-state type=aes256-gcm96 >/dev/null
vault write -f transit/keys/other-key type=aes256-gcm96 >/dev/null
vault policy write state-user - >/dev/null <<'EOF'
path "transit/datakey/plaintext/tofu-state" { capabilities = ["update"] }
path "transit/decrypt/tofu-state" { capabilities = ["update"] }
EOF
vault policy write datakey-only - >/dev/null <<'EOF'
path "transit/datakey/plaintext/tofu-state" { capabilities = ["update"] }
EOF
USER_TOKEN="$(vault token create -policy=state-user -field=token)"
DATAKEY_ONLY="$(vault token create -policy=datakey-only -field=token)"

# run <name> <token> <stdin> [args...]: run the program; stdout, stderr and
# the exit code land in $TMP/<name>.{out,err,rc}.
run() {
  local name="$1" token="$2" input="$3"
  shift 3
  printf '%s' "$input" | VAULT_TOKEN="$token" "$PROG" "$@" >"$TMP/$name.out" 2>"$TMP/$name.err"
  echo $? >"$TMP/$name.rc"
}
rc() { cat "$TMP/$1.rc"; }
body() { tail -n +2 "$TMP/$1.out"; }
no_keys() { ! grep -q '"keys"' "$TMP/$1.out"; }

HEADER='{"magic":"OpenTofu-External-Key-Provider","version":1}'

# 1. Encrypt only: input null.
run enc "$USER_TOKEN" null
[ "$(rc enc)" = 0 ] && ok "input null: exit 0" || bad "input null: exit $(rc enc): $(cat "$TMP/enc.err")"
[ "$(head -n 1 "$TMP/enc.out")" = "$HEADER" ] && ok "the first line is the protocol header" || bad "the first line is not the header"
K1="$(body enc | jq -r '.keys.encryption_key // empty' 2>/dev/null)"
[ -n "$K1" ] && [ "$(printf '%s' "$K1" | base64 -d 2>/dev/null | wc -c)" = 32 ] \
  && ok "input null: the encryption key is 32 bytes" || bad "input null: no 32-byte encryption key"
[ "$(body enc | jq -r '.keys | has("decryption_key")' 2>/dev/null)" = false ] \
  && ok "input null: no decryption key" || bad "input null: a decryption key was returned"
META1="$(body enc | jq -c '.meta' 2>/dev/null)"
[[ "$(jq -r '.external_data.ciphertext // empty' <<<"$META1")" == vault:v1:* ]] \
  && ok "meta holds the transit-wrapped key" || bad "meta has no transit ciphertext: $META1"
[ "$(jq -r '.external_data.key // empty' <<<"$META1")" = tofu-state ] \
  && ok "meta names the transit key" || bad "meta does not name tofu-state"

# 2. Decrypt: the meta from run 1 comes back as input.
run dec "$USER_TOKEN" "$META1"
[ "$(rc dec)" = 0 ] && ok "input meta: exit 0" || bad "input meta: exit $(rc dec): $(cat "$TMP/dec.err")"
[ "$(head -n 1 "$TMP/dec.out")" = "$HEADER" ] && ok "input meta: header first" || bad "input meta: header missing"
[ "$(body dec | jq -r '.keys.decryption_key // empty')" = "$K1" ] \
  && ok "input meta: the decryption key is the key from run 1" || bad "input meta: the decryption key differs from run 1"
K2="$(body dec | jq -r '.keys.encryption_key // empty')"
[ -n "$K2" ] && [ "$K2" != "$K1" ] && ok "input meta: a new encryption key" || bad "input meta: the encryption key was reused or is missing"
META2="$(body dec | jq -c '.meta')"
run dec2 "$USER_TOKEN" "$META2"
[ "$(body dec2 | jq -r '.keys.decryption_key // empty')" = "$K2" ] \
  && ok "the new meta opens the new key" || bad "the new meta does not open the new key"

# 3. Failures print no keys.
TAMPERED="$(jq -c '.external_data.ciphertext |= sub("vault:v1:.{4}"; "vault:v1:AAAA")' <<<"$META1")"
run tamper "$USER_TOKEN" "$TAMPERED"
[ "$(rc tamper)" != 0 ] && no_keys tamper && ok "an altered wrapped key fails with no keys" || bad "an altered wrapped key did not fail cleanly"

OTHER="$(jq -c '.external_data.key = "other-key"' <<<"$META1")"
run other "$USER_TOKEN" "$OTHER"
[ "$(rc other)" != 0 ] && no_keys other && ok "meta that names another key fails" || bad "meta that names another key was accepted"

run nometa "$USER_TOKEN" '{"external_data":{}}'
[ "$(rc nometa)" != 0 ] && no_keys nometa && ok "meta without a wrapped key fails" || bad "meta without a wrapped key was accepted"

run garbage "$USER_TOKEN" 'not json'
[ "$(rc garbage)" != 0 ] && no_keys garbage && ok "input that is not JSON fails" || bad "input that is not JSON was accepted"

run denied "$DATAKEY_ONLY" "$META1"
[ "$(rc denied)" != 0 ] && no_keys denied && ok "a token without transit decrypt fails" || bad "a token without transit decrypt got keys"

run notoken "" null
[ "$(rc notoken)" != 0 ] && no_keys notoken && ok "no token fails" || bad "no token got keys"

VAULT_ADDR="http://127.0.0.1:1" run down "$USER_TOKEN" null
[ "$(rc down)" != 0 ] && no_keys down && ok "Vault unreachable fails" || bad "Vault unreachable did not fail"

# 4. No key on stderr, in any run.
leak=0
for k in "$K1" "$K2"; do
  [ -n "$k" ] || continue
  for f in "$TMP"/*.err; do grep -qF -e "$k" "$f" && leak=1; done
done
[ -n "$K1" ] && [ "$leak" = 0 ] && ok "no key appears on stderr" || bad "a key appears on stderr, or no key was made"

# 5. The real consumer.
if [ -n "$TOFU_BIN" ]; then
  E2E="$TMP/e2e"
  mkdir -p "$E2E"
  cat >"$E2E/main.tf" <<EOF
terraform {
  encryption {
    key_provider "external" "transit" {
      command = ["$PROG"]
    }
    method "aes_gcm" "transit" {
      keys = key_provider.external.transit
    }
    state {
      method   = method.aes_gcm.transit
      enforced = true
    }
  }
}
resource "terraform_data" "marker" {
  input = "plaintext-marker-0f3c"
}
EOF
  export VAULT_TOKEN="$USER_TOKEN"
  (cd "$E2E" && "$TOFU_BIN" init -input=false >"$TMP/tofu-init.log" 2>&1 &&
    "$TOFU_BIN" apply -input=false -auto-approve >"$TMP/tofu-apply.log" 2>&1)
  [ $? = 0 ] && ok "tofu apply writes the state" || bad "tofu apply failed: $(tail -5 "$TMP/tofu-apply.log")"
  if jq -e '.encrypted_data and .meta' "$E2E/terraform.tfstate" >/dev/null 2>&1 &&
    ! grep -q plaintext-marker-0f3c "$E2E/terraform.tfstate"; then
    ok "the state file is encrypted"
  else
    bad "the state file is not encrypted"
  fi
  (cd "$E2E" && "$TOFU_BIN" plan -input=false -detailed-exitcode >"$TMP/tofu-plan.log" 2>&1)
  [ $? = 0 ] && ok "tofu plan opens the state, no changes" || bad "tofu plan did not open the state: $(tail -5 "$TMP/tofu-plan.log")"
  (cd "$E2E" && VAULT_ADDR="http://127.0.0.1:1" "$TOFU_BIN" plan -input=false >"$TMP/tofu-down.log" 2>&1)
  [ $? != 0 ] && ok "tofu plan fails while Vault is down" || bad "tofu plan worked while Vault is down"
  export VAULT_TOKEN="$ROOT_TOKEN"
else
  echo "skip tofu end-to-end checks: no tofu on PATH and \$TOFU unset"
fi

echo
if [ "$FAILS" -eq 0 ]; then echo "PASS: tofu-transit-key"; else echo "FAIL: $FAILS check(s)"; exit 1; fi
