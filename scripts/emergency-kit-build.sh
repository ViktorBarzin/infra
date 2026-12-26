#!/usr/bin/env bash
# emergency-kit-build: build the offline homelab emergency kit and copy it to
# Viktor's Mac and the Synology NAS. Run it again whenever one of the keys in
# the kit changes. Runbook: docs/runbooks/restore-full-cluster.md, "Emergency kit".
#
#   scripts/emergency-kit-build.sh [--out DIR] [--no-copy]
#
# The kit is homelab-emergency-kit.age: a tar encrypted with an age passphrase
# (scrypt), plus a plaintext README.txt. The passphrase is the Vaultwarden item
# "homelab emergency kit passphrase". The script holds no secrets; it reads
# them from Vault, Vaultwarden (`homelab vault`) and the vault-unseal-key
# Secret, and writes plaintext only to a 0700 temp dir that it shreds on exit.
#
# Each copy is uploaded under a temp name, read back, decrypted and checked
# against the kit's MANIFEST.sha256, and only then renamed into place.
#
# Needs: a Vault token that reads secret/recovery (admins only), an unlocked
# `homelab vault`, kubectl read access to the vault namespace, age 1.4+
# (batchpass plugin).
set -euo pipefail

OUT=""
COPY=1
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT=$2; shift 2 ;;
    --no-copy) COPY=0; shift ;;
    *) echo "usage: $0 [--out DIR] [--no-copy]" >&2; exit 2 ;;
  esac
done

REPO=$(cd "$(dirname "$0")/.." && pwd)
AGE_RECIPIENT_FILE=${EMERGENCY_KIT_AGE_RECIPIENT_FILE:-$REPO/state/age-recipient.txt}
LOCAL_GITCRYPT_KEY=${EMERGENCY_KIT_LOCAL_GITCRYPT_KEY:-$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir)/git-crypt/keys/default}
PASSPHRASE_ITEM="homelab emergency kit passphrase"
# The Vaultwarden item keeps its old name: it was the SOPS offline key until
# SOPS left the apply path (ADR-0046, 2026-12-07).
OFFLINE_AGE_ITEM="sops age offline recovery key"
TOFU_TIER0_ITEM="homelab tofu Tier-0 state passphrase"
# The Mac's Wi-Fi address moves; its host key is the one known as 192.168.1.204.
MAC_HOST=${EMERGENCY_KIT_MAC_HOST:-viktorbarzin@mbp-london.viktorbarzin.lan}
MAC_SSH_OPTS=(-o HostKeyAlias=192.168.1.204)
MAC_DIR='"$HOME/Documents/Homelab emergency kit"'
NAS_HOST=${EMERGENCY_KIT_NAS_HOST:-Administrator@192.168.1.13}
NAS_DIR="\"${EMERGENCY_KIT_NAS_DIR:-/volume1/Backup/Viki/emergency-kit}\""

# Vaultwarden logins a cold rebuild needs while Vaultwarden itself is down.
# IDs, because several of these names are shared by more than one item.
CREDENTIAL_ITEMS=(
  903d0524-b438-4783-8b30-1d4fbd6f8b20 # proxmox.viktorbarzin.me, root, with the Terraform API token
  ddf102e8-fcd0-4271-8659-d4e8d05d4597 # opnsense.viktorbarzin.me, root
  6e5fb416-99f4-4707-8e56-386dd84670b0 # idrac (R730 out-of-band console)
  b58aaf7b-9c30-4453-8db4-f255d06a63e2 # breakglass ssh key
  e993c4e1-6e22-4fe8-a52d-2a5214d9d0c0 # nas.viktorbarzin.me, Administrator
  5aa1b9be-30ea-4f99-9547-4a654f70bdac # dash.cloudflare.com, Viktor's account
)

log() { echo "[emergency-kit] $*" >&2; }
die() { log "ERROR: $*"; exit 1; }

# The batchpass plugin ships next to age in the release tarball.
PATH="$(dirname "$(readlink -f "$(command -v age)")"):$PATH"
command -v age-plugin-batchpass >/dev/null || die "age-plugin-batchpass not found next to age; install age 1.4+"

umask 077
WORK=$(mktemp -d)
cleanup() {
  find "$WORK" -type f -exec shred -u {} + 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

KIT=$WORK/homelab-emergency-kit
mkdir -p "$KIT/git-crypt" "$KIT/age" "$KIT/tofu" "$KIT/vault" "$KIT/credentials"

log "reading the git-crypt keys from Vault"
vault kv get -field=git_crypt_key_b64 secret/recovery/infra-git-crypt >"$KIT/git-crypt/infra-git-crypt.key.b64"
vault kv get -field=git_crypt_key_old_b64 secret/recovery/infra-git-crypt >"$KIT/git-crypt/infra-git-crypt-old.key.b64"
base64 -d "$KIT/git-crypt/infra-git-crypt.key.b64" >"$KIT/git-crypt/infra-git-crypt.key"
base64 -d "$KIT/git-crypt/infra-git-crypt-old.key.b64" >"$KIT/git-crypt/infra-git-crypt-old.key"
if [ -f "$LOCAL_GITCRYPT_KEY" ]; then
  cmp -s "$KIT/git-crypt/infra-git-crypt.key" "$LOCAL_GITCRYPT_KEY" ||
    die "the Vault git-crypt key differs from $LOCAL_GITCRYPT_KEY; settle which is current first"
else
  log "WARN: no local git-crypt key at $LOCAL_GITCRYPT_KEY to compare with"
fi

log "reading the offline age identity from Vaultwarden"
homelab vault get "$OFFLINE_AGE_ITEM" --field password | tr -d '\n' >"$KIT/age/offline-identity.txt"
echo >>"$KIT/age/offline-identity.txt"
recipient=$(age-keygen -y "$KIT/age/offline-identity.txt") || die "the offline age item is not an age identity"
grep -qxF "$recipient" "$AGE_RECIPIENT_FILE" || die "the offline age identity's recipient is not in $AGE_RECIPIENT_FILE"

log "reading the OpenTofu Tier-0 state passphrase from Vaultwarden"
homelab vault get "$TOFU_TIER0_ITEM" --field password | tr -d '\n' >"$KIT/tofu/tier0-passphrase.txt"
[ -s "$KIT/tofu/tier0-passphrase.txt" ] || die "Vaultwarden item \"$TOFU_TIER0_ITEM\" has no password"
vault kv get -field=tier0_passphrase secret/recovery/tofu-tier0-passphrase | tr -d '\n' >"$WORK/tofu-vault"
cmp -s "$KIT/tofu/tier0-passphrase.txt" "$WORK/tofu-vault" ||
  die "the Vaultwarden Tier-0 passphrase differs from Vault secret/recovery/tofu-tier0-passphrase; settle which is current first"

log "reading the Vault unseal key"
kubectl -n vault get secret vault-unseal-key -o 'jsonpath={.data.unseal-key}' | base64 -d >"$KIT/vault/unseal-key.txt"
[ -s "$KIT/vault/unseal-key.txt" ] || die "the vault-unseal-key Secret is empty"

log "exporting ${#CREDENTIAL_ITEMS[@]} Vaultwarden logins"
for id in "${CREDENTIAL_ITEMS[@]}"; do
  json=$(homelab vault get "$id" --all) || die "Vaultwarden item $id did not read"
  name=$(jq -r '.name' <<<"$json" | tr -c 'A-Za-z0-9._-' '_')
  jq . <<<"$json" >"$KIT/credentials/${name}-${id:0:8}.json"
done

cat >"$KIT/RECOVERY.md" <<'EOF'
# Homelab recovery with this kit

Use this kit when the cluster is gone, so Vault and Vaultwarden are down.
The full procedure is docs/runbooks/restore-full-cluster.md in the infra repo.

## Contents

- git-crypt/infra-git-crypt.key: the current infra git-crypt key (raw file).
  infra-git-crypt.key.b64 is the same key in base64.
- git-crypt/infra-git-crypt-old.key(.b64): the key before 2026-12-06. Use it
  only to read old history.
- age/offline-identity.txt: the offline age identity (recipient in
  state/age-recipient.txt). It opens the nightly terraform_state dumps
  (per-db/terraform_state/dump_*.dump.age), the nightly etcd snapshots
  (etcd-backup/etcd-snapshot-*.db.gz.age, gzip inside age, and the
  age-only etcd-snapshot-*.db.age of 2026-12-26) and the SOPS
  Tier-0 state files in git history (terraform.tfstate.enc, removed
  2026-12-07).
- tofu/tier0-passphrase.txt: the OpenTofu passphrase (pbkdf2 key provider)
  for the Tier-0 states (ADR-0046). scripts/tg reads it from the
  TOFU_TIER0_PASSPHRASE environment variable when Vault is down.
- vault/unseal-key.txt: the Vault unseal key (one Shamir share, threshold 1).
- credentials/*.json: Vaultwarden logins for Proxmox root, OPNsense root,
  iDRAC, the breakglass SSH key, the Synology NAS and Cloudflare.
- MANIFEST.sha256: checksums of these files.

## Order of steps

1. Get the infra repo. Use the GitHub mirror
   (https://github.com/ViktorBarzin/infra) or any surviving clone.
2. Unlock it: `git-crypt unlock /path/to/git-crypt/infra-git-crypt.key`.
   Check that `head -c 9 config.tfvars` does not print GITCRYPT.
3. Install OpenTofu 1.13.9 (playbooks/devvm.yml, devvm_tofu_version) and
   run `export TOFU_TIER0_PASSPHRASE="$(cat tofu/tier0-passphrase.txt)"`.
   `scripts/tg plan|apply` in a Tier-0 stack then opens its state
   (state/stacks/<stack>/terraform.tfstate.tofu) without Vault.
4. Follow restore-full-cluster.md: Proxmox VMs, Kubernetes, storage, PVC data.
   The Proxmox, iDRAC, OPNsense and NAS logins are in credentials/.
5. Deploy Vault, restore the raft snapshot and unseal with
   vault/unseal-key.txt: docs/runbooks/restore-vault.md.
6. Continue with ESO, platform, databases and apps in the runbook order.
   Restore Vaultwarden with docs/runbooks/restore-vaultwarden.md.

Backups: PVE host /mnt/backup, and the Synology NAS at
/volume1/Backup/Viki/pve-backup.
EOF
echo "Built $(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$KIT/BUILT"

(cd "$KIT" && find . -type f | sort | xargs sha256sum) >"$WORK/MANIFEST.sha256"
mv "$WORK/MANIFEST.sha256" "$KIT/MANIFEST.sha256"

readme() {
  cat <<'EOF'
Homelab emergency kit
=====================

homelab-emergency-kit.age holds the keys to rebuild Viktor's homelab after a
full cluster loss: the infra git-crypt key, the offline age key, the
OpenTofu Tier-0 state passphrase, the Vault unseal key and the logins for
Proxmox, OPNsense, iDRAC, the NAS and Cloudflare. This README holds no
secrets.

The file is encrypted with an age passphrase (scrypt). The passphrase is the
Vaultwarden item "homelab emergency kit passphrase" (Bitwarden apps keep an
offline copy) and Viktor's paper copy.

Decrypt (age from https://age-encryption.org, any version):

    age -d homelab-emergency-kit.age > kit.tar
    tar -xf kit.tar
    cat homelab-emergency-kit/RECOVERY.md

Then follow docs/runbooks/restore-full-cluster.md in the infra repo
(https://github.com/ViktorBarzin/infra). Delete kit.tar and the unpacked
folder when you are done.
EOF
}

PASS=$WORK/passphrase
homelab vault get "$PASSPHRASE_ITEM" --field password | tr -d '\n' >"$PASS"
[ -s "$PASS" ] || die "Vaultwarden item \"$PASSPHRASE_ITEM\" has no password"

encrypt() { AGE_PASSPHRASE_FD=3 age -e -j batchpass "$@" 3<"$PASS"; }
decrypt() { AGE_PASSPHRASE_FD=3 age -d -j batchpass "$@" 3<"$PASS"; }

# verify <kit.age>: decrypt into a fresh dir and check every file's hash.
verify() {
  local dir
  dir=$(mktemp -d -p "$WORK")
  decrypt "$1" | tar -x -C "$dir" &&
    (cd "$dir/homelab-emergency-kit" && sha256sum -c --quiet MANIFEST.sha256) &&
    cmp -s "$dir/homelab-emergency-kit/MANIFEST.sha256" "$KIT/MANIFEST.sha256"
  local rc=$?
  find "$dir" -type f -exec shred -u {} + 2>/dev/null
  rm -rf "$dir"
  return $rc
}

STAGE=$WORK/stage
mkdir -p "$STAGE"
tar -C "$WORK" -cf - homelab-emergency-kit | encrypt -o "$STAGE/homelab-emergency-kit.age"
readme >"$STAGE/README.txt"
verify "$STAGE/homelab-emergency-kit.age" || die "the new kit does not decrypt to its sources"
log "kit built and checked ($(wc -c <"$STAGE/homelab-emergency-kit.age") bytes)"

if [ -n "$OUT" ]; then
  mkdir -p "$OUT"
  cp "$STAGE/homelab-emergency-kit.age" "$STAGE/README.txt" "$OUT/"
  log "wrote $OUT/homelab-emergency-kit.age and README.txt"
fi

# copy_to <label> <host> <remote dir, quoted for the remote shell> [ssh opts...]
copy_to() {
  local label=$1 host=$2 dir=$3
  shift 3
  local back=$WORK/back-$label.age
  ssh -o BatchMode=yes -o ConnectTimeout=10 "$@" "$host" \
    "mkdir -p $dir && chmod 700 $dir && cat > $dir/homelab-emergency-kit.age.tmp" \
    <"$STAGE/homelab-emergency-kit.age" || return 1
  ssh -o BatchMode=yes "$@" "$host" "cat $dir/homelab-emergency-kit.age.tmp" >"$back" || return 1
  verify "$back" || { log "$label: the uploaded copy does not decrypt to the sources"; return 1; }
  ssh -o BatchMode=yes "$@" "$host" \
    "cat > $dir/README.txt && mv $dir/homelab-emergency-kit.age.tmp $dir/homelab-emergency-kit.age" \
    <"$STAGE/README.txt" || return 1
}

if [ "$COPY" = 1 ]; then
  stored=0
  if copy_to mac "$MAC_HOST" "$MAC_DIR" "${MAC_SSH_OPTS[@]}"; then
    log "mac: stored and verified in ~/Documents/Homelab emergency kit"; stored=$((stored + 1))
  else log "mac: FAILED"; fi
  if copy_to nas "$NAS_HOST" "$NAS_DIR"; then
    log "nas: stored and verified in $NAS_DIR"; stored=$((stored + 1))
  else log "nas: FAILED"; fi
  [ "$stored" -gt 0 ] || die "no copy was stored"
  log "$stored of 2 copies stored"
fi
