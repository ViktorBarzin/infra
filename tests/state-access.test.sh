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
#   the OpenTofu state keys (ADR-0046): only ci and terraform-state read
#     the Tier-0 passphrase (secret/tofu-state) and use the transit key
#     tofu-state; eso-reader and openclaw-k8s are refused both;
#   the CI apply token (ci + ci-vault-admin) can write the passphrase and its
#     recovery copy, cannot read the recovery copy, and cannot delete the
#     transit key;
#   ci and terraform-state may write secret/generated/* (the
#     generated_secret module) and secret/plotting-book/telemetry (the
#     plotting-book stack's copy for its tenant SecretStore), data and
#     metadata; the other readers only read them, and terraform-state writes
#     no other KV path;
#   only ci may rotate the state login, and ci no longer uses the SOPS
#     transit keys (ADR-0046 Finish);
#   the HA fleet backup store's secret (secret/ha-fleet-backups): ci writes
#     it, the other readers only read it, the fleet manager worker's role
#     ha-fleet-ops (stacks/vault/ha_fleet.tf) only reads it, and the web
#     app's role ha-fleet-web cannot read it;
#   no reader is left out: the lists below match main.tf exactly, and no
#     other policy names tofu-state.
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
STATE_KEYS="ci terraform-state"

python3 - "$HERE" "$TMP" <<'PY'
import re, sys, pathlib
here, tmp = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
main = (here / "stacks/vault/main.tf").read_text()
kv, db, tofu = [], [], []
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
    if 'tofu-state' in text:
        tofu.append(name)
# The fleet manager's roles, for their own checks only.
fleet = (here / "stacks/vault/ha_fleet.tf").read_text()
for chunk in fleet.split('resource "vault_policy" ')[1:]:
    name = re.search(r'\n\s*name\s*=\s*"([^"]+)"', chunk).group(1)
    body = re.search(r'policy = <<-EOT\n(.*?)\n\s*EOT', chunk, re.S)
    (tmp / f"{name}.hcl").write_text(body.group(1))
(tmp / "tofu.txt").write_text(" ".join(sorted(tofu)))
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

[ "$(cat "$TMP/tofu.txt")" = "$(sorted "$KV_READERS ci-vault-admin")" ] && ok "policies that name tofu-state: $(cat "$TMP/tofu.txt")" \
  || bad "policies that name tofu-state are '$(cat "$TMP/tofu.txt")', the test knows '$KV_READERS ci-vault-admin'"

for p in $KV_READERS ci-vault-admin ha-fleet-ops ha-fleet-web; do vault policy write "$p" "$TMP/$p.hcl" >/dev/null; done

# What Vault itself decides for a token of policy $1 (comma-separated for
# several) on path $2.
caps() {
  local args=() p
  for p in ${1//,/ }; do args+=(-policy="$p"); done
  vault token capabilities "$(vault token create "${args[@]}" -field=token)" "$2"
}
is() { local got; got="$(caps "$2" "$3")"; [ "$got" = "$4" ] && ok "$1" || bad "$1 (got: $got)"; }
nowrite() { local got; got="$(caps "$2" "$3")"; [[ ",$(tr -d ' ' <<<"$got")," != *,create,* && ",$(tr -d ' ' <<<"$got")," != *,update,* && ",$(tr -d ' ' <<<"$got")," != *,delete,* ]] && ok "$1" || bad "$1 (got: $got)"; }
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

# Rotating the state login: ci only, and only that role (ADR-0046 Finish).
for p in $DB_READERS; do
  if [ "$p" = ci ]; then
    is "ci may rotate the state login" ci database/rotate-role/pg-terraform-state update
    is "ci may not rotate other static roles" ci database/rotate-role/pg-woodpecker deny
  else
    is "$p may not rotate the state login" "$p" database/rotate-role/pg-terraform-state deny
  fi
done

# SOPS left the apply path (ADR-0046 Finish): CI no longer uses the Tier-0
# sops-state-<stack> transit keys.
for op in encrypt decrypt; do
  is "ci may not use transit/$op/sops-state-vault" ci "transit/$op/sops-state-vault" deny
done

for p in $KV_READERS; do
  if [[ " $STATE_KEYS " == *" $p "* ]]; then
    reads "$p reads the Tier-0 passphrase" "$p" secret/data/tofu-state
    for op in datakey/plaintext encrypt decrypt; do
      is "$p may use transit/$op/tofu-state" "$p" "transit/$op/tofu-state" update
    done
  else
    is "$p cannot read the Tier-0 passphrase" "$p" secret/data/tofu-state deny
    is "$p cannot read the Tier-0 passphrase metadata" "$p" secret/metadata/tofu-state deny
    for op in datakey/plaintext encrypt decrypt; do
      is "$p may not use transit/$op/tofu-state" "$p" "transit/$op/tofu-state" deny
    done
  fi
done

CI="ci,ci-vault-admin"
is "the CI apply token writes and reads the Tier-0 passphrase" "$CI" secret/data/tofu-state "create, read, update"
is "the CI apply token writes the recovery copy but cannot read it" "$CI" secret/data/recovery/tofu-tier0-passphrase "create, update"
is "the CI apply token still cannot read other recovery keys" "$CI" secret/data/recovery/infra-git-crypt deny
is "the CI apply token manages the transit key but cannot delete it" "$CI" transit/keys/tofu-state "create, read, update"
is "the CI apply token cannot read the Cloud state key" "$CI" secret/data/cloud/state-key deny

# Generated secrets (modules/vault/generated_secret): the two apply roles
# write secret/generated/*, data and metadata, and write nothing else new;
# the readers that do not apply only read it.
GEN_WRITERS="ci terraform-state"
for p in $KV_READERS; do
  if [[ " $GEN_WRITERS " == *" $p "* ]]; then
    is "$p writes generated secrets" "$p" secret/data/generated/demo/app "create, delete, read, update"
    is "$p writes generated secret metadata" "$p" secret/metadata/generated/demo/app "create, delete, list, read, update"
  else
    reads "$p reads generated secrets" "$p" secret/data/generated/demo/app
    nowrite "$p cannot write generated secrets" "$p" secret/data/generated/demo/app
  fi
done
nowrite "terraform-state still cannot write other KV paths" terraform-state secret/data/platform
nowrite "terraform-state cannot write the generated prefix itself" terraform-state secret/data/generated

# plotting-book is a tenant namespace: its ExternalSecret reads only
# secret/plotting-book*, so the stack writes its telemetry copy there. The
# two apply roles write that one path and not the tenant's own secrets.
for p in $GEN_WRITERS; do
  is "$p writes the plotting-book telemetry copy" "$p" secret/data/plotting-book/telemetry "create, delete, read, update"
  is "$p writes the plotting-book telemetry metadata" "$p" secret/metadata/plotting-book/telemetry "create, delete, list, read, update"
  nowrite "$p cannot write the plotting-book tenant secrets" "$p" secret/data/plotting-book
  nowrite "$p cannot write other plotting-book paths" "$p" secret/data/plotting-book/other
done
for p in eso-reader openclaw-k8s; do
  nowrite "$p cannot write the plotting-book telemetry copy" "$p" secret/data/plotting-book/telemetry
done

# The HA fleet backup store (stacks/ha-fleet-backups): CI applies the stack,
# so ci writes its secret; it holds the master every Site's store password
# comes from, so the web app's role cannot read it.
is "ci writes the backup store secret" ci secret/data/ha-fleet-backups "create, delete, read, update"
is "ci writes the backup store secret metadata" ci secret/metadata/ha-fleet-backups "create, delete, list, read, update"
for p in eso-reader openclaw-k8s terraform-state; do
  nowrite "$p cannot write the backup store secret" "$p" secret/data/ha-fleet-backups
done
is "ha-fleet-ops only reads the backup store secret" ha-fleet-ops secret/data/ha-fleet-backups read
is "ha-fleet-ops only reads the backup store secret metadata" ha-fleet-ops secret/metadata/ha-fleet-backups read
is "ha-fleet-web cannot read the backup store secret" ha-fleet-web secret/data/ha-fleet-backups deny
reads "ha-fleet-web still reads the Site login copies" ha-fleet-web secret/data/ha-fleet-login/sim1
nowrite "ci still cannot write the fleet's own secrets" ci secret/data/ha-fleet/sim1

echo
if [ "$FAILS" -eq 0 ]; then echo "PASS: recovery keys and the state login stay with admins, CI and the apply role"; else echo "FAIL: $FAILS check(s)"; exit 1; fi
