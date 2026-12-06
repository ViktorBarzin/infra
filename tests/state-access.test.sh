#!/usr/bin/env bash
# Checks who may read the recovery keys and the Tier-1 state login
# (ADR-0046, 2026-12-06), against a dev Vault.
#
# The policy text comes from stacks/vault/main.tf, unchanged: every
# vault_policy that grants read on secret/data/* or database/static-creds/*.
# The test checks that:
#   no such policy can read secret/recovery/* (the Tier-0 SOPS age key and
#     the infra git-crypt key), data or metadata, and each still reads
#     another path, so the deny is narrow;
#   only ci and terraform-state (the CI and claude-agent apply roles) can
#     read database/static-creds/pg-terraform-state; eso-reader is refused
#     it and still reads other static credentials;
#   no reader is left out: the lists below match main.tf exactly.
#
# Needs vault and python3. Runs in seconds; no cluster. HOME is a temp
# directory, so ~/.vault-token is never touched.
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
VPORT="${VPORT:-$((18700 + RANDOM % 500))}"
export HOME="$TMP/home" VAULT_ADDR="http://127.0.0.1:$VPORT" VAULT_TOKEN="root-state-access-test"
mkdir -p "$HOME"
VPID=""
cleanup() { [ -n "$VPID" ] && kill "$VPID" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT

FAILS=0
ok() { echo "ok   $1"; }
bad() { echo "BAD  $1"; FAILS=$((FAILS + 1)); }

KV_READERS="ci eso-reader openclaw-k8s terraform-state"
DB_READERS="ci eso-reader terraform-state"
STATE_LOGIN="ci terraform-state"

python3 - "$HERE" "$TMP" <<'PY'
import re, sys, pathlib
here, tmp = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
main = (here / "stacks/vault/main.tf").read_text()
kv, db = [], []
for chunk in main.split('resource "vault_policy" ')[1:]:
    name = re.search(r'\n\s*name\s*=\s*"([^"]+)"', chunk).group(1)
    body = re.search(r'policy = <<-EOT\n(.*?)\n\s*EOT', chunk, re.S)
    if body is None:
        continue
    text = body.group(1)
    (tmp / f"{name}.hcl").write_text(text)
    if 'path "secret/data/*"' in text:
        kv.append(name)
    if 'path "database/static-creds/*"' in text:
        db.append(name)
(tmp / "kv.txt").write_text(" ".join(sorted(kv)))
(tmp / "db.txt").write_text(" ".join(sorted(db)))
PY

sorted() { tr ' ' '\n' <<<"$1" | sort | tr '\n' ' ' | sed 's/ $//'; }
[ "$(cat "$TMP/kv.txt")" = "$(sorted "$KV_READERS")" ] && ok "secret/data/* readers: $(cat "$TMP/kv.txt")" \
  || bad "secret/data/* readers in main.tf are '$(cat "$TMP/kv.txt")', the test knows '$KV_READERS'"
[ "$(cat "$TMP/db.txt")" = "$(sorted "$DB_READERS")" ] && ok "database/static-creds/* readers: $(cat "$TMP/db.txt")" \
  || bad "database/static-creds/* readers in main.tf are '$(cat "$TMP/db.txt")', the test knows '$DB_READERS'"

vault server -dev -dev-no-store-token -dev-root-token-id="$VAULT_TOKEN" -dev-listen-address="127.0.0.1:$VPORT" >"$TMP/vault.log" 2>&1 &
VPID=$!
for _ in $(seq 1 30); do vault status >/dev/null 2>&1 && break; sleep 1; done
vault status >/dev/null 2>&1 || { echo "FAIL: dev vault did not start"; tail "$TMP/vault.log"; exit 1; }

for p in $KV_READERS; do vault policy write "$p" "$TMP/$p.hcl" >/dev/null; done

# What Vault itself decides for a token of policy $1 on path $2.
caps() { vault token capabilities "$(vault token create -policy="$1" -field=token)" "$2"; }
is() { local got; got="$(caps "$2" "$3")"; [ "$got" = "$4" ] && ok "$1" || bad "$1 (got: $got)"; }
reads() { local got; got="$(caps "$2" "$3")"; [[ ",$(tr -d ' ' <<<"$got")," == *,read,* ]] && ok "$1" || bad "$1 (got: $got)"; }

for p in $KV_READERS; do
  for k in sops-age-automation infra-git-crypt; do
    is "$p cannot read secret/recovery/$k" "$p" "secret/data/recovery/$k" deny
    is "$p cannot read the metadata of secret/recovery/$k" "$p" "secret/metadata/recovery/$k" deny
  done
  reads "$p still reads secret/data/platform" "$p" secret/data/platform
done

for p in $DB_READERS; do
  if [[ " $STATE_LOGIN " == *" $p "* ]]; then
    reads "$p reads the state login" "$p" database/static-creds/pg-terraform-state
  else
    is "$p cannot read the state login" "$p" database/static-creds/pg-terraform-state deny
  fi
  reads "$p still reads other static credentials" "$p" database/static-creds/pg-woodpecker
done

echo
if [ "$FAILS" -eq 0 ]; then echo "PASS: recovery keys and the state login stay with admins, CI and the apply role"; else echo "FAIL: $FAILS check(s)"; exit 1; fi
