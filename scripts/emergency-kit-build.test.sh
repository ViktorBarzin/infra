#!/bin/bash
# Tests for scripts/emergency-kit-build.sh. vault, homelab and kubectl are
# stubs that return fake keys; ssh runs the remote command locally, so the
# two copy destinations are directories under $WORK. age is the real one.
# Run: bash scripts/emergency-kit-build.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }

STUBS=$WORK/bin
mkdir -p "$STUBS" "$WORK/fake" "$WORK/mac-home/Documents" "$WORK/nas"

# Fake keys. The offline age identity is a real age key so its recipient can
# be derived; the fake recipient file holds that recipient.
head -c 148 /dev/urandom >"$WORK/fake/gitcrypt.key"
head -c 148 /dev/urandom >"$WORK/fake/gitcrypt-old.key"
age-keygen 2>/dev/null | grep '^AGE-SECRET-KEY' >"$WORK/fake/sops.id"
recipient=$(age-keygen -y "$WORK/fake/sops.id")
printf '%s\n' "$recipient" >"$WORK/fake/age-recipient.txt"
printf 'unseal-key-fake' >"$WORK/fake/unseal"
printf 'test-pass-phrase' >"$WORK/fake/passphrase"
printf 'tofu-tier0-passphrase-fake-0123456789' >"$WORK/fake/tofu"
cp "$WORK/fake/tofu" "$WORK/fake/tofu-vault"

cat >"$STUBS/vault" <<'STUB'
#!/bin/bash
# vault kv get -field=<f> secret/recovery/infra-git-crypt
case "$*" in
  "token lookup") echo ok ;;
  *"-field=git_crypt_key_b64 secret/recovery/infra-git-crypt") base64 -w0 "$FAKE/gitcrypt.key" ;;
  *"-field=git_crypt_key_old_b64 secret/recovery/infra-git-crypt") base64 -w0 "$FAKE/gitcrypt-old.key" ;;
  *"-field=tier0_passphrase secret/recovery/tofu-tier0-passphrase") cat "$FAKE/tofu-vault"; echo ;;
  *) echo "vault stub: unexpected: $*" >&2; exit 1 ;;
esac
STUB

cat >"$STUBS/homelab" <<'STUB'
#!/bin/bash
# homelab vault get <name> --field password | --all
[ "$1 $2" = "vault get" ] || { echo "homelab stub: unexpected: $*" >&2; exit 1; }
case "$3|$4" in
  "sops age offline recovery key|--field") cat "$FAKE/sops.id"; echo ;;
  "homelab emergency kit passphrase|--field") cat "$FAKE/passphrase"; echo ;;
  "homelab tofu Tier-0 state passphrase|--field") cat "$FAKE/tofu"; echo ;;
  *"|--all") printf '{"name":"item %s","username":"u","password":"p"}\n' "$3" ;;
  *) echo "homelab stub: unexpected: $*" >&2; exit 1 ;;
esac
STUB

cat >"$STUBS/kubectl" <<'STUB'
#!/bin/bash
# kubectl -n vault get secret vault-unseal-key -o jsonpath={.data.unseal-key}
case "$*" in
  *"vault-unseal-key"*) base64 -w0 "$FAKE/unseal" ;;
  *) echo "kubectl stub: unexpected: $*" >&2; exit 1 ;;
esac
STUB

cat >"$STUBS/ssh" <<'STUB'
#!/bin/bash
# Drop options, then run the remote command locally with the fake Mac home.
while [ $# -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
host=$1; shift
case " ${SSH_FAIL:-} " in *" $host "*) echo "ssh: connect to host $host: Connection timed out" >&2; exit 255 ;; esac
HOME=$FAKE_MAC_HOME exec bash -c "$*"
STUB
chmod +x "$STUBS"/*

run() {
  PATH="$STUBS:$PATH" FAKE="$WORK/fake" FAKE_MAC_HOME="$WORK/mac-home" \
    EMERGENCY_KIT_AGE_RECIPIENT_FILE="$WORK/fake/age-recipient.txt" \
    EMERGENCY_KIT_LOCAL_GITCRYPT_KEY="${LOCAL_KEY:-$WORK/fake/gitcrypt.key}" \
    EMERGENCY_KIT_NAS_DIR="$WORK/nas/emergency-kit" \
    EMERGENCY_KIT_MAC_HOST=mac EMERGENCY_KIT_NAS_HOST=nas \
    bash "$HERE/emergency-kit-build.sh" "$@"
}

open_kit() { # <kit.age> <dir>: decrypt and unpack
  mkdir -p "$2"
  AGE_PASSPHRASE_FD=3 PATH="$(dirname "$(readlink -f "$(command -v age)")"):$PATH" \
    age -d -j batchpass "$1" 3<"$WORK/fake/passphrase" | tar -x -C "$2"
}

# 1. A build with no copies writes the kit and README, and the kit holds
#    every key byte for byte.
OUT=$WORK/out1
if run --out "$OUT" --no-copy >"$WORK/log1" 2>&1; then ok "build --no-copy exits 0"; else bad "build --no-copy exits 0"; cat "$WORK/log1"; fi
[ -f "$OUT/homelab-emergency-kit.age" ] && [ -f "$OUT/README.txt" ] && ok "kit and README written" || bad "kit and README written"
grep -q 'age -d homelab-emergency-kit.age' "$OUT/README.txt" && ok "README says how to decrypt" || bad "README says how to decrypt"
open_kit "$OUT/homelab-emergency-kit.age" "$WORK/open1"
K=$WORK/open1/homelab-emergency-kit
cmp -s "$K/git-crypt/infra-git-crypt.key" "$WORK/fake/gitcrypt.key" && ok "current git-crypt key" || bad "current git-crypt key"
cmp -s "$K/git-crypt/infra-git-crypt-old.key" "$WORK/fake/gitcrypt-old.key" && ok "old git-crypt key" || bad "old git-crypt key"
[ "$(base64 -d "$K/git-crypt/infra-git-crypt.key.b64" | sha256sum)" = "$(sha256sum <"$WORK/fake/gitcrypt.key")" ] && ok "base64 git-crypt key" || bad "base64 git-crypt key"
[ "$(age-keygen -y "$K/age/offline-identity.txt")" = "$recipient" ] && ok "offline age identity" || bad "offline age identity"
cmp -s "$K/vault/unseal-key.txt" "$WORK/fake/unseal" && ok "vault unseal key" || bad "vault unseal key"
cmp -s "$K/tofu/tier0-passphrase.txt" "$WORK/fake/tofu" && ok "OpenTofu Tier-0 passphrase" || bad "OpenTofu Tier-0 passphrase"
ls "$K"/credentials/*.json >/dev/null 2>&1 && ok "credentials exported" || bad "credentials exported"
[ -f "$K/RECOVERY.md" ] && (cd "$K" && sha256sum -c --quiet MANIFEST.sha256) && ok "manifest matches" || bad "manifest matches"
! grep -rq 'test-pass-phrase' "$OUT" "$WORK/log1" && ok "passphrase not in output or log" || bad "passphrase not in output or log"

# 2. An offline identity whose recipient is not state/age-recipient.txt stops the build.
cp "$WORK/fake/sops.id" "$WORK/fake/sops.id.good"
age-keygen 2>/dev/null | grep '^AGE-SECRET-KEY' >"$WORK/fake/sops.id"
if run --out "$WORK/out2" --no-copy >"$WORK/log2" 2>&1; then bad "foreign offline identity refused"; else ok "foreign offline identity refused"; fi
[ ! -e "$WORK/out2/homelab-emergency-kit.age" ] && ok "no kit written on refusal" || bad "no kit written on refusal"
cp "$WORK/fake/sops.id.good" "$WORK/fake/sops.id"

# 3. A Vault git-crypt key that differs from the local clone's stops the build.
cp "$WORK/fake/gitcrypt.key" "$WORK/fake/gitcrypt.key.good"
head -c 148 /dev/urandom >"$WORK/fake/gitcrypt.key"
if LOCAL_KEY="$WORK/fake/gitcrypt.key.good" run --out "$WORK/out3" --no-copy >"$WORK/log3" 2>&1; then
  bad "stale git-crypt key refused"; else ok "stale git-crypt key refused"; fi
cp "$WORK/fake/gitcrypt.key.good" "$WORK/fake/gitcrypt.key"

# 3b. A Vaultwarden Tier-0 passphrase that differs from Vault's stops the build.
printf 'some-other-passphrase-0123456789abcdef' >"$WORK/fake/tofu-vault"
if run --out "$WORK/out3b" --no-copy >"$WORK/log3b" 2>&1; then
  bad "mismatched Tier-0 passphrase refused"; else ok "mismatched Tier-0 passphrase refused"; fi
! grep -q -e 'tofu-tier0-passphrase-fake' -e 'some-other-passphrase' "$WORK/log3b" && ok "Tier-0 passphrase not in the log" || bad "Tier-0 passphrase not in the log"
cp "$WORK/fake/tofu" "$WORK/fake/tofu-vault"

# 4. A full build copies to both places, and each copy decrypts.
if run --out "$WORK/out4" >"$WORK/log4" 2>&1; then ok "build with copies exits 0"; else bad "build with copies exits 0"; cat "$WORK/log4"; fi
for d in "$WORK/mac-home/Documents/Homelab emergency kit" "$WORK/nas/emergency-kit"; do
  rm -rf "$WORK/open4"
  if [ -f "$d/README.txt" ] && open_kit "$d/homelab-emergency-kit.age" "$WORK/open4" &&
    (cd "$WORK/open4/homelab-emergency-kit" && sha256sum -c --quiet MANIFEST.sha256); then
    ok "copy in ${d#"$WORK"/} decrypts"
  else bad "copy in ${d#"$WORK"/} decrypts"; fi
done

# 5. One unreachable place is a warning; the other copy still lands.
rm -rf "$WORK/nas/emergency-kit" "$WORK/mac-home/Documents/Homelab emergency kit"
if SSH_FAIL="nas" run --out "$WORK/out5" >"$WORK/log5" 2>&1; then ok "one place down exits 0"; else bad "one place down exits 0"; cat "$WORK/log5"; fi
[ -f "$WORK/mac-home/Documents/Homelab emergency kit/homelab-emergency-kit.age" ] && ok "other copy lands" || bad "other copy lands"
grep -q 'nas.*FAILED' "$WORK/log5" && ok "failed place reported" || bad "failed place reported"

# 6. Both places down exits non-zero.
if SSH_FAIL="nas mac" run --out "$WORK/out6" >"$WORK/log6" 2>&1; then bad "all copies failing exits non-zero"; else ok "all copies failing exits non-zero"; fi

echo
[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
