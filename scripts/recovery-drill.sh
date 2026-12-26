#!/usr/bin/env bash
# recovery-drill.sh: prove that the backups bring infra management back after
# Vault and the terraform_state database are lost. Runbook:
# docs/runbooks/recovery-drill.md
#
# It builds a throwaway VM on the R730, on vmbr1 with VLAN 99, which no other
# port carries and which has no route out. Inside it, recovery-drill-vm.sh
# restores Vault from the newest raft snapshot, unseals it with the emergency
# kit's unseal key, makes a root token with generate-root, restores the newest
# terraform_state dump into a local Postgres, runs `scripts/tg state list` on
# every Tier-1 stack (repo at master, OpenTofu providers from an offline
# mirror) and restores the newest etcd snapshot. Then this script destroys the
# VM and its disks and keeps only the report.
#
# Run it from the devvm, in the infra repo:
#   scripts/recovery-drill.sh [--kit FILE] [--passphrase-file FILE] [--etcd-wait SECONDS]
#     --kit FILE              a local copy of homelab-emergency-kit.age
#                             (default: the Synology copy)
#     --passphrase-file FILE  the kit passphrase, for example typed from the
#                             paper copy (default: Vaultwarden)
#     --etcd-wait SECONDS     wait this long for an age-encrypted etcd
#                             snapshot when the share has none (default 0)
# Needs: ssh as root to the PVE host, ssh to the Synology, podman, age 1.4
# with age-plugin-batchpass, tofu, terragrunt, kubectl read access, and a
# warm OpenTofu plugin cache (scripts/tg init in any stack fills it).
# Report: /srv/nfs/recovery-drill/recovery-drill-<UTC time>.txt on the PVE host.
#
# The unseal key and the offline age identity live only in a tmpfs on the
# devvm, in a tmpfs file on the PVE host that the VM reads as a read-only
# disk, and in the VM's tmpfs. The script deletes the first two when it ends,
# however it ends, and nothing prints them.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PVE=${DRILL_PVE:-root@192.168.1.127}
NAS=${DRILL_NAS:-Administrator@192.168.1.13}
KIT_REMOTE=${DRILL_KIT_REMOTE:-/volume1/Backup/Viki/emergency-kit/homelab-emergency-kit.age}
KIT_ITEM="homelab emergency kit passphrase"
VMID=${DRILL_VMID:-9090}
VM_NAME=recovery-drill
BRIDGE=${DRILL_BRIDGE:-vmbr1}
VLAN=${DRILL_VLAN:-99}
STORAGE=${DRILL_STORAGE:-local-lvm} # the HDD pool pve/data, not sas-lvm
IMAGE=${DRILL_IMAGE:-/var/lib/vz/template/iso/noble-server-cloudimg-amd64.img}
MEMORY=${DRILL_MEMORY:-6144}
CORES=${DRILL_CORES:-4}
PARALLEL=${DRILL_PARALLEL:-4}
TIMEOUT=${DRILL_TIMEOUT:-5400}
REPORT_DIR=${DRILL_REPORT_DIR:-/srv/nfs/recovery-drill}
CACHE=${DRILL_CACHE:-$HOME/.cache/recovery-drill}
PLUGIN_CACHE=${TF_PLUGIN_CACHE_DIR:-$HOME/.terraform.d/plugin-cache}
JQ_IMAGE=${DRILL_JQ_IMAGE:-ghcr.io/jqlang/jq:1.8.1}
VAULT_BACKUPS=/srv/nfs/vault-backup
STATE_DUMPS=/srv/nfs/postgresql-backup/per-db/terraform_state
ETCD_BACKUPS=/srv/nfs/etcd-backup
HOST_RUN=/run/recovery-drill     # PVE host: mount points, seed ISO, serial log
HOST_SHM=/dev/shm/recovery-drill # PVE host: the secrets disk, in RAM only
SEED_ISO=local:iso/recovery-drill-seed.iso # cloud-init seed; a cdrom must sit on a storage

KIT_FILE=""
PASS_FILE=""
ETCD_WAIT=0
while [ $# -gt 0 ]; do
  case "$1" in
    --kit) KIT_FILE=$2; shift 2 ;;
    --passphrase-file) PASS_FILE=$2; shift 2 ;;
    --etcd-wait) ETCD_WAIT=$2; shift 2 ;;
    -h | --help) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
done

log() { echo "[drill $(date -u +%H:%M:%S)] $*" >&2; }
die() { log "ERROR: $*"; exit 1; }
# Drops the warning every pve command prints about a stale token in the PVE user config.
pve() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$PVE" "$@" 2> >(grep -v --line-buffered 'ignore invalid acl token' >&2); }

for c in ssh podman age age-keygen git jq tofu terragrunt kubectl sha256sum shred; do
  command -v "$c" >/dev/null || die "$c is not on PATH"
done
# The batchpass plugin ships next to age in the release tarball.
PATH="$(dirname "$(readlink -f "$(command -v age)")"):$PATH"
command -v age-plugin-batchpass >/dev/null || die "age-plugin-batchpass not found next to age; install age 1.4+"
[ -n "$PASS_FILE" ] || command -v homelab >/dev/null || die "homelab is not on PATH; use --passphrase-file"

RUN_ID=$(date -u +%Y%m%d-%H%M%S)
STARTED=$(date -u +%s)
WORK=$(mktemp -d "${XDG_RUNTIME_DIR:-/dev/shm}/recovery-drill.XXXXXX") # tmpfs, mode 0700
CLAIMED=""

# Leaves the PVE host as it was before any run, whatever a crash left behind.
host_teardown() {
  pve bash -s -- "$VMID" "$VM_NAME" "$HOST_RUN" "$HOST_SHM" "$STORAGE" "$SEED_ISO" <<'EOF'
set -u
vmid=$1 name=$2 run=$3 shm=$4 storage=$5 iso=$6
conf=/etc/pve/qemu-server/$vmid.conf
if [ -e "$conf" ]; then
  n=$(sed -n 's/^name: //p' "$conf" | head -1)
  [ "$n" = "$name" ] || { echo "VMID $vmid belongs to '$n', not $name; set DRILL_VMID" >&2; exit 3; }
  qm stop "$vmid" --skiplock 1 --timeout 60 >/dev/null 2>&1
fi
pkill -f "[s]ocat .*qemu-server/$vmid.serial0" 2>/dev/null
for m in "$run/art" "$run/out"; do mountpoint -q "$m" && umount "$m"; done
rm -rf "$shm"
if [ -e "$conf" ]; then
  qm destroy "$vmid" --purge 1 --destroy-unreferenced-disks 1 >/dev/null 2>&1 || { echo "qm destroy $vmid failed" >&2; exit 4; }
fi
for v in $(pvesm list "$storage" --vmid "$vmid" 2>/dev/null | awk 'NR > 1 {print $1}'); do pvesm free "$v" >/dev/null 2>&1; done
rm -f "$(pvesm path "$iso" 2>/dev/null)"
rm -rf "$run"
EOF
}

cleanup() {
  local rc=$?
  set +e
  log "cleaning up: VM $VMID, its disks and the secrets"
  host_teardown || log "WARN: the PVE host teardown failed; run the script again or clean up by hand (runbook)"
  find "$WORK" -type f -exec shred -u {} + 2>/dev/null
  rm -rf "$WORK"
  [ -z "$CLAIMED" ] || presence release host:pve-r730 >/dev/null 2>&1
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

if command -v presence >/dev/null && [ -z "${DRILL_NO_PRESENCE:-}" ]; then
  presence claim host:pve-r730 --purpose "recovery drill VM $VMID on $BRIDGE VLAN $VLAN (scripts/recovery-drill.sh)" \
    --ttl $((TIMEOUT + 3600)) >/dev/null || die "host:pve-r730 is claimed by another session: presence peek host:pve-r730"
  CLAIMED=1
fi

# ── Repo at master ──
remote=$(git -C "$REPO_ROOT" config branch.master.remote 2>/dev/null || echo origin)
git -C "$REPO_ROOT" fetch -q "$remote" master
SHA=$(git -C "$REPO_ROOT" rev-parse FETCH_HEAD)
log "repo: $remote/master at ${SHA:0:12}"

# ── Leftovers and isolation of the bridge VLAN ──
host_teardown
# Prints one "check: result" line per check and fails if any is FAIL.
host_checks() { # <yes|no>: whether the drill VM's port must already carry the VLAN
  pve bash -s -- "$BRIDGE" "$VLAN" "$VMID" "$1" <<'EOF'
set -u
bridge=$1 vlan=$2 vmid=$3 running=$4 bad=0
ports=$(ls /sys/class/net/"$bridge"/brif)
uplinks=$(printf '%s\n' $ports | grep -vE '^(tap|fwpr)' | paste -sd' ')
if [ -z "$uplinks" ]; then echo "host.$bridge.uplinks: none, VM ports only"; else echo "host.$bridge.uplinks: FAIL ($uplinks)"; bad=1; fi
carriers=$(bridge -j vlan show | jq -r --argjson v "$vlan" --arg p "$ports" \
  '($p | split("\n")) as $ports | .[] | select(.ifname | IN($ports[])) | select(any(.vlans[]; .vlan <= $v and ((.vlanEnd // .vlan) >= $v))) | .ifname')
others=$(printf '%s\n' $carriers | grep -vx "tap${vmid}i0" | paste -sd' ')
if [ -z "$others" ]; then echo "host.$bridge.vlan$vlan.other_ports: none"; else echo "host.$bridge.vlan$vlan.other_ports: FAIL ($others)"; bad=1; fi
if [ "$running" = yes ]; then
  if printf '%s\n' $carriers | grep -qx "tap${vmid}i0"; then echo "host.$bridge.vlan$vlan.drill_port: tap${vmid}i0"
  else echo "host.$bridge.vlan$vlan.drill_port: FAIL (tap${vmid}i0 not on VLAN $vlan)"; bad=1; fi
fi
hostif=$(ip -d -j link show | jq -r --argjson v "$vlan" '.[] | select(.linkinfo.info_kind? == "vlan" and .linkinfo.info_data.id? == $v) | .ifname' | paste -sd' ')
if [ -z "$hostif" ]; then echo "host.vlan$vlan.interfaces: none, so the host has no address the VM could route through"; else echo "host.vlan$vlan.interfaces: FAIL ($hostif)"; bad=1; fi
guests=""
for f in /etc/pve/qemu-server/*.conf /etc/pve/lxc/*.conf; do
  [ -e "$f" ] && [ "$f" != "/etc/pve/qemu-server/$vmid.conf" ] || continue
  grep -E '^net[0-9]+:' "$f" | grep -E "bridge=$bridge(,|$)" | grep -qE "(^|,)tag=$vlan(,|$)" && guests="$guests $(basename "$f")"
done
if [ -z "$guests" ]; then echo "host.guests_on_vlan$vlan: none"; else echo "host.guests_on_vlan$vlan: FAIL ($guests)"; bad=1; fi
echo "host.ip_forward: $(sysctl -n net.ipv4.ip_forward)"
exit $bad
EOF
}
HOST_CHECKS=$(host_checks no) || die "VLAN $VLAN on $BRIDGE is not isolated:"$'\n'"$HOST_CHECKS"
log "isolation checks on the host passed"

# ── Newest artifacts ──
pick_artifacts() {
  pve bash -s -- "$VAULT_BACKUPS" "$STATE_DUMPS" "$ETCD_BACKUPS" <<'EOF'
pick() { # file names carry a UTC timestamp, so the last in sort order is the newest
  local f
  f=$(ls -1 $2 2>/dev/null | sort | tail -1)
  [ -n "$f" ] && printf '%s %s %s %s\n' "$1" "$f" "$(stat -c %s "$f")" "$(stat -c %Y "$f")"
  return 0
}
pick vault "$1/vault-raft-*.db"
pick state "$2/dump_*.dump.age"
pick etcd "$3/etcd-snapshot-*.age" # *.db.gz.age, and *.db.age from 2026-12-26
EOF
}
declare -A ART_PATH ART_BYTES ART_MTIME
deadline=$(($(date +%s) + ETCD_WAIT))
while :; do
  while read -r kind path bytes mtime; do
    ART_PATH[$kind]=$path ART_BYTES[$kind]=$bytes ART_MTIME[$kind]=$mtime
  done < <(pick_artifacts)
  if [ -n "${ART_PATH[etcd]:-}" ] || [ "$(date +%s)" -ge "$deadline" ]; then break; fi
  log "no etcd-snapshot-*.age yet; waiting"
  sleep 60
done
[ -n "${ART_PATH[vault]:-}" ] || die "no Vault raft snapshot in $VAULT_BACKUPS"
[ -n "${ART_PATH[state]:-}" ] || die "no terraform_state dump in $STATE_DUMPS"
[ -n "${ART_PATH[etcd]:-}" ] || log "WARN: no age-encrypted etcd snapshot in $ETCD_BACKUPS; the etcd step will fail"
for k in vault state etcd; do
  [ -z "${ART_PATH[$k]:-}" ] || log "artifact $k: ${ART_PATH[$k]}"
done

# ── Secrets from the emergency kit ──
install -d -m 0700 "$WORK/sec" "$WORK/kit"
if [ -n "$KIT_FILE" ]; then
  cp "$KIT_FILE" "$WORK/kit.age"
  KIT_SOURCE="local file $KIT_FILE, written $(date -u -d "@$(stat -c %Y "$KIT_FILE")" +%FT%TZ)"
else
  ssh -o BatchMode=yes -o ConnectTimeout=10 "$NAS" "cat '$KIT_REMOTE'" >"$WORK/kit.age" ||
    die "cannot read the kit from $NAS:$KIT_REMOTE"
  kit_mtime=$(ssh -o BatchMode=yes "$NAS" "stat -c %Y '$KIT_REMOTE'" 2>/dev/null || true)
  KIT_SOURCE="Synology $NAS:$KIT_REMOTE${kit_mtime:+, written $(date -u -d "@$kit_mtime" +%FT%TZ)}"
fi
if [ -n "$PASS_FILE" ]; then
  tr -d '\n' <"$PASS_FILE" >"$WORK/kit.pass"
  PASS_SOURCE="file $PASS_FILE"
else
  homelab vault get "$KIT_ITEM" --field password | tr -d '\n' >"$WORK/kit.pass"
  PASS_SOURCE="Vaultwarden item \"$KIT_ITEM\""
fi
[ -s "$WORK/kit.pass" ] || die "the kit passphrase is empty"
AGE_PASSPHRASE_FD=3 age -d -j batchpass "$WORK/kit.age" 3<"$WORK/kit.pass" |
  tar -x -C "$WORK/kit" homelab-emergency-kit/vault/unseal-key.txt homelab-emergency-kit/age/offline-identity.txt ||
  die "the kit did not decrypt with that passphrase, or lacks vault/unseal-key.txt or age/offline-identity.txt"
mv "$WORK/kit/homelab-emergency-kit/vault/unseal-key.txt" "$WORK/sec/unseal-key"
mv "$WORK/kit/homelab-emergency-kit/age/offline-identity.txt" "$WORK/sec/age-identity"
shred -u "$WORK/kit.pass" "$WORK/kit.age"
rm -rf "$WORK/kit"
recipient=$(age-keygen -y "$WORK/sec/age-identity") || die "the kit's age/offline-identity.txt is not an age identity"
grep -qxF "$recipient" "$REPO_ROOT/state/age-recipient.txt" ||
  die "the kit's age identity does not belong to the recipient in state/age-recipient.txt"
live_hash=$(kubectl -n vault get secret vault-unseal-key -o 'jsonpath={.data.unseal-key}' 2>/dev/null | base64 -d | tr -d '[:space:]' | sha256sum | cut -d' ' -f1)
kit_hash=$(tr -d '[:space:]' <"$WORK/sec/unseal-key" | sha256sum | cut -d' ' -f1)
empty_hash=$(printf '' | sha256sum | cut -d' ' -f1)
if [ "$live_hash" = "$empty_hash" ]; then UNSEAL_MATCH="not checked (cannot read the vault-unseal-key Secret)"
elif [ "$live_hash" = "$kit_hash" ]; then UNSEAL_MATCH="yes"
else UNSEAL_MATCH="NO: the kit holds a different key; rebuild the kit (scripts/emergency-kit-build.sh)"; fi
log "secrets: kit opened; unseal key matches the live Secret: $UNSEAL_MATCH"

# ── Tools: binaries and the Postgres rootfs, cached per image ──
image_cache() { # <image>: a directory under $CACHE named after the image
  printf '%s/images/%s' "$CACHE" "$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_')"
}
from_image() { # <image> <path in image>...: copy files out of an image into its cache dir
  local image=$1 dir cid p
  shift
  dir=$(image_cache "$image")
  for p in "$@"; do [ -e "$dir/$(basename "$p")" ] || break; done
  [ -e "$dir/$(basename "$p")" ] && return 0
  mkdir -p "$dir"
  podman pull -q "$image" >/dev/null
  cid=$(podman create "$image" none)
  for p in "$@"; do podman cp "$cid:$p" "$dir/"; done
  podman rm -f "$cid" >/dev/null
}
VAULT_VERSION=$(sed -n 's/^ *vault_version *= *"\([^"]*\)".*/\1/p' "$REPO_ROOT/stacks/vault/main.tf" | head -1)
VAULT_IMAGE=${DRILL_VAULT_IMAGE:-docker.io/hashicorp/vault:$VAULT_VERSION}
# The image whose pg_dump wrote the dump, and the image the etcd member runs.
PG_IMAGE=${DRILL_PG_IMAGE:-$(kubectl -n dbaas get cronjob postgresql-backup -o 'jsonpath={.spec.jobTemplate.spec.template.spec.containers[0].image}')}
ETCD_IMAGE=${DRILL_ETCD_IMAGE:-$(kubectl -n kube-system get pods -l component=etcd -o 'jsonpath={.items[0].spec.containers[0].image}')}
if [ -z "$VAULT_VERSION" ] || [ -z "$PG_IMAGE" ] || [ -z "$ETCD_IMAGE" ]; then
  die "could not read the Vault, Postgres or etcd image (set DRILL_VAULT_IMAGE, DRILL_PG_IMAGE, DRILL_ETCD_IMAGE)"
fi
log "tools: $VAULT_IMAGE, $PG_IMAGE, $ETCD_IMAGE, $JQ_IMAGE"
from_image "$VAULT_IMAGE" /bin/vault
from_image "$ETCD_IMAGE" /usr/local/bin/etcd /usr/local/bin/etcdctl /usr/local/bin/etcdutl
from_image "$JQ_IMAGE" /jq
PGROOT_TAR="$(image_cache "$PG_IMAGE").tar"
if [ ! -s "$PGROOT_TAR" ]; then
  podman pull -q "$PG_IMAGE" >/dev/null
  cid=$(podman create "$PG_IMAGE" none)
  podman export "$cid" >"$PGROOT_TAR.tmp" && mv "$PGROOT_TAR.tmp" "$PGROOT_TAR"
  podman rm -f "$cid" >/dev/null
fi
PG_BIN=$(tar -tf "$PGROOT_TAR" | sed -n 's|^\.\{0,1\}/\{0,1\}\(usr/lib/postgresql/[0-9]*/bin\)/pg_restore$|/\1|p' | head -1)
[ -n "$PG_BIN" ] || die "no pg_restore in $PG_IMAGE"

# Provider mirror: every version a terragrunt.hcl pins (the root one and the
# standalone stacks that generate their own providers), else the newest cached.
provider_pins() {
  awk '/# renovate: datasource=terraform-provider / { for (i = 1; i <= NF; i++) if ($i ~ /^depName=/) d = substr($i, 9); next }
       d != "" && /version *=/ { match($0, /"[^"]+"/); print d, substr($0, RSTART + 1, RLENGTH - 2); d = "" }' \
    <(git -C "$REPO_ROOT" grep -h -A3 'datasource=terraform-provider' "$SHA" -- terragrunt.hcl 'stacks/*/terragrunt.hcl') |
    sort -u
}
pins=$(provider_pins)
while read -r p v; do
  [ -d "$PLUGIN_CACHE/registry.opentofu.org/$p/$v/linux_amd64" ] ||
    die "provider $p $v is not in $PLUGIN_CACHE; run scripts/tg init in a stack that pins it"
done <<<"$pins"
: >"$WORK/providers.txt"
for d in "$PLUGIN_CACHE"/registry.opentofu.org/*/*; do
  p=${d#"$PLUGIN_CACHE"/registry.opentofu.org/}
  versions=$(awk -v p="$p" '$1 == p {print $2}' <<<"$pins")
  [ -n "$versions" ] || versions=$(find "$d" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort -V | tail -1)
  for v in $versions; do
    if [ -d "$d/$v/linux_amd64" ]; then echo "registry.opentofu.org/$p/$v" >>"$WORK/providers.txt"; fi
  done
done
log "provider mirror: $(wc -l <"$WORK/providers.txt") providers"

# ── The VM and its disks ──
log "creating VM $VMID on $STORAGE, $BRIDGE VLAN $VLAN"
pve bash -s -- "$VMID" "$VM_NAME" "$STORAGE" "$IMAGE" "$BRIDGE" "$VLAN" "$MEMORY" "$CORES" "$HOST_RUN" "$RUN_ID" <<'EOF'
set -euo pipefail
vmid=$1 name=$2 storage=$3 image=$4 bridge=$5 vlan=$6 mem=$7 cores=$8 run=$9 run_id=${10}
[ -r "$image" ] || { echo "no cloud image at $image" >&2; exit 1; }
install -d -m 0700 "$run" "$run/art" "$run/out"
qm create "$vmid" --name "$name" --tags recovery-drill --onboot 0 --agent 0 \
  --description "Recovery drill $run_id (scripts/recovery-drill.sh). Destroyed when the run ends." \
  --memory "$mem" --cores "$cores" --cpu host --ostype l26 --scsihw virtio-scsi-single \
  --net0 "virtio,bridge=$bridge,tag=$vlan,firewall=0" --serial0 socket --vga serial0 >/dev/null
qm disk import "$vmid" "$image" "$storage" --format raw >/dev/null 2>&1
boot=$(qm config "$vmid" | sed -n 's/^unused0: //p')
[ -n "$boot" ] || { echo "the cloud image did not import" >&2; exit 1; }
qm set "$vmid" --scsi0 "$boot,discard=on,mbps_rd=80,mbps_wr=80" --boot order=scsi0 >/dev/null
qm disk resize "$vmid" scsi0 24G >/dev/null
pvesm alloc "$storage" "$vmid" "vm-$vmid-disk-1" 8G >/dev/null
pvesm alloc "$storage" "$vmid" "vm-$vmid-disk-2" 1G >/dev/null
mkfs.ext4 -q -L DRILLART "$(pvesm path "$storage:vm-$vmid-disk-1")"
mkfs.ext4 -q -L DRILLOUT "$(pvesm path "$storage:vm-$vmid-disk-2")"
mount "$(pvesm path "$storage:vm-$vmid-disk-1")" "$run/art"
install -d "$run/art/bin" "$run/art/providers" "$run/art/artifacts"
EOF

log "filling the artifact disk"
tar -h -cf - -C "$(image_cache "$VAULT_IMAGE")" vault -C "$(image_cache "$ETCD_IMAGE")" etcd etcdctl etcdutl \
  -C "$(image_cache "$JQ_IMAGE")" jq -C "$(dirname "$(command -v tofu)")" tofu \
  -C "$(dirname "$(command -v terragrunt)")" terragrunt -C "$(dirname "$(readlink -f "$(command -v age)")")" age |
  pve "tar -C $HOST_RUN/art/bin -xf -"
pve "cat > $HOST_RUN/art/pgroot.tar" <"$PGROOT_TAR"
tar -cf - -C "$PLUGIN_CACHE" -T "$WORK/providers.txt" | pve "tar -C $HOST_RUN/art/providers -xf -"
# git-crypt files stay ciphertext, as in the public mirror: the smudge filter is off.
git -C "$REPO_ROOT" -c filter.git-crypt.smudge=cat archive --format=tar "$SHA" | pve "cat > $HOST_RUN/art/repo.tar"
pve "install -m 0755 /dev/stdin $HOST_RUN/art/recovery-drill-vm.sh" <"$REPO_ROOT/scripts/recovery-drill-vm.sh"
files="'${ART_PATH[vault]}' '${ART_PATH[state]}'"
[ -z "${ART_PATH[etcd]:-}" ] || files+=" '${ART_PATH[etcd]}'"
pve "cp --preserve=timestamps $files $HOST_RUN/art/artifacts/"
{
  echo "DRILL_RUN_ID=$RUN_ID"
  echo "DRILL_REPO_SHA=$SHA"
  echo "DRILL_VAULT_SNAPSHOT=$(basename "${ART_PATH[vault]}")"
  echo "DRILL_STATE_DUMP=$(basename "${ART_PATH[state]}")"
  echo "DRILL_ETCD_SNAPSHOT=$([ -z "${ART_PATH[etcd]:-}" ] || basename "${ART_PATH[etcd]}")"
  echo "DRILL_PG_BIN=$PG_BIN"
  echo "DRILL_PARALLEL=$PARALLEL"
} | pve "cat > $HOST_RUN/art/manifest.env"
pve "umount $HOST_RUN/art"

# The secrets disk: a tar in the host's RAM, attached read-only.
tar -C "$WORK/sec" -cf - unseal-key age-identity |
  pve "[ \"\$(stat -f -c %T /dev/shm)\" = tmpfs ] && umask 077 && mkdir -p $HOST_SHM && cat > $HOST_SHM/secrets.raw" ||
  die "could not write the secrets disk to the host's /dev/shm"

# cloud-init: no user, no SSH, no packages; a static address with no gateway
# and no DNS; run the drill once.
pve bash -s -- "$VMID" "$STORAGE" "$HOST_RUN" "$HOST_SHM" "$RUN_ID" "$SEED_ISO" <<'EOF'
set -euo pipefail
vmid=$1 storage=$2 run=$3 shm=$4 run_id=$5 iso=$6
seed=$run/seed
install -d "$seed"
printf 'instance-id: recovery-drill-%s\nlocal-hostname: recovery-drill\n' "$run_id" >"$seed/meta-data"
cat >"$seed/network-config" <<'NET'
version: 2
ethernets:
  drill0:
    match:
      name: "e*"
    addresses: [10.99.99.10/24]
    dhcp4: false
    dhcp6: false
    accept-ra: false
NET
cat >"$seed/user-data" <<'USER'
#cloud-config
users: []
disable_root: true
ssh_pwauth: false
package_update: false
package_upgrade: false
runcmd:
  - [sh, -c, "mkdir -p /drill && mount -o ro LABEL=DRILLART /drill && /drill/recovery-drill-vm.sh"]
USER
genisoimage -quiet -output "$(pvesm path "$iso")" -volid cidata -joliet -rock \
  "$seed/user-data" "$seed/meta-data" "$seed/network-config"
qm set "$vmid" \
  --virtio1 "$storage:vm-$vmid-disk-1,serial=drillart,ro=1,backup=0" \
  --virtio2 "$storage:vm-$vmid-disk-2,serial=drillout,backup=0" \
  --virtio3 "$shm/secrets.raw,format=raw,serial=drillsec,ro=1,cache=writethrough,aio=threads,backup=0" \
  --ide2 "$iso,media=cdrom" >/dev/null
qm start "$vmid"
setsid nohup socat -u "UNIX-CONNECT:/var/run/qemu-server/$vmid.serial0" "OPEN:$run/serial.log,creat,append" \
  </dev/null >/dev/null 2>&1 &
EOF
log "VM $VMID started"
HOST_CHECKS_RUNNING=$(host_checks yes) || die "isolation check with the VM running failed:"$'\n'"$HOST_CHECKS_RUNNING"

# ── Wait for the VM to power itself off ──
shown=0
deadline=$(($(date +%s) + TIMEOUT))
while :; do
  sleep 20
  lines=$(pve "grep -a 'drill: ' $HOST_RUN/serial.log 2>/dev/null | tr -d '\r' | tail -n +$((shown + 1))" || true)
  if [ -n "$lines" ]; then
    printf '%s\n' "$lines" | sed 's/^.*drill: /  vm: /' >&2
    shown=$((shown + $(printf '%s\n' "$lines" | wc -l)))
  fi
  [ "$(pve "qm status $VMID" 2>/dev/null | awk '{print $2}')" != stopped ] || break
  [ "$(date +%s)" -lt "$deadline" ] || die "the VM did not finish within $TIMEOUT s; serial log: $HOST_RUN/serial.log on the host (deleted at exit)"
done
pve "rm -rf $HOST_SHM"
log "VM stopped; reading the output disk"
mkdir -p "$WORK/out"
pve "mount -o ro,noload \$(pvesm path $STORAGE:vm-$VMID-disk-2) $HOST_RUN/out && tar -C $HOST_RUN/out -cf - . ; umount $HOST_RUN/out" |
  tar -C "$WORK/out" -xf -
pve "cat $HOST_RUN/serial.log" 2>/dev/null | tr -d '\r' >"$WORK/out/serial.log" || true
mkdir -p "$CACHE/reports/$RUN_ID"
cp -r "$WORK/out/." "$CACHE/reports/$RUN_ID/"
[ -s "$WORK/out/report.txt" ] || die "the VM wrote no report; serial log tail:"$'\n'"$(tail -40 "$WORK/out/serial.log")"

# ── Report ──
age_of() { # <epoch>: "<UTC time>, <hours> h before the run"
  printf '%s, %s h before the run' "$(date -u -d "@$1" +%FT%TZ)" "$(((STARTED - $1) / 3600))"
}
vm() { sed -n "s/^$1: //p" "$WORK/out/report.txt" | head -1; }
OVERALL=$(vm overall)
REPORT="$WORK/recovery-drill-$RUN_ID.txt"
{
  echo "Recovery drill $RUN_ID: ${OVERALL:-no result}"
  echo "Runbook: docs/runbooks/recovery-drill.md. Script: scripts/recovery-drill.sh. Repo master: $SHA"
  echo "VM $VMID on $PVE, $BRIDGE VLAN $VLAN, disks on $STORAGE; destroyed after the run."
  echo
  echo "== Artifacts"
  echo "vault_snapshot: ${ART_PATH[vault]} (${ART_BYTES[vault]} bytes, written $(age_of "${ART_MTIME[vault]}"))"
  echo "state_dump: ${ART_PATH[state]} (${ART_BYTES[state]} bytes, written $(age_of "${ART_MTIME[state]}"))"
  if [ -n "${ART_PATH[etcd]:-}" ]; then
    echo "etcd_snapshot: ${ART_PATH[etcd]} (${ART_BYTES[etcd]} bytes, written $(age_of "${ART_MTIME[etcd]}"))"
  else
    echo "etcd_snapshot: none (no etcd-snapshot-*.age on the share)"
  fi
  echo
  echo "== Secrets (values never printed or kept)"
  echo "kit: $KIT_SOURCE"
  echo "kit_passphrase: $PASS_SOURCE"
  echo "unseal_key: the kit's vault/unseal-key.txt; matches the live vault-unseal-key Secret: $UNSEAL_MATCH"
  echo "age_identity: the kit's age/offline-identity.txt; its recipient is in state/age-recipient.txt"
  echo "root_token: generate-root on the drill Vault with that unseal key (enable_unauthenticated_access, then removed)"
  echo
  echo "== Isolation"
  echo "$HOST_CHECKS"
  echo "$HOST_CHECKS_RUNNING" | grep 'drill_port'
  grep '^isolation\.' "$WORK/out/report.txt"
  echo
  echo "== Result inside the VM"
  grep -v '^isolation\.' "$WORK/out/report.txt"
  echo
  echo "== Tier-1 stacks"
  if [ -s "$WORK/out/stacks.tsv" ]; then column -t -s $'\t' "$WORK/out/stacks.tsv"; else echo "not run"; fi
} >"$REPORT"
pve "install -d -m 0755 $REPORT_DIR && cat > $REPORT_DIR/recovery-drill-$RUN_ID.txt" <"$REPORT"
cp "$REPORT" "$CACHE/reports/$RUN_ID/"
cat "$REPORT"
log "report: $PVE:$REPORT_DIR/recovery-drill-$RUN_ID.txt (logs: $CACHE/reports/$RUN_ID/)"
[ "$OVERALL" = PASS ]
