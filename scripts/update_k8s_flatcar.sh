#!/usr/bin/env bash
#
# Kubernetes upgrade of one Flatcar worker (stacks/k8s-flatcar-workers), in
# place: the Flatcar twin of update_k8s.sh, with the same interface, run the
# same way by the k8s-version-upgrade chain (piped into `bash -s` over SSH as
# wizard, node already drained).
#
# A Flatcar worker has no apt. Its kubelet, kubeadm and kubectl come from the
# Flatcar sysext bakery's kubernetes system extension, linked at
# /etc/extensions/kubernetes.raw and merged into /usr at boot. This script:
#   1. downloads kubernetes-v<release>-x86-64.raw into /opt/extensions/kubernetes
#      and checks it against the bakery's SHA256SUMS;
#   2. runs that version's `kubeadm upgrade node` from the image, mounted
#      read-only, as the apt path runs the new kubeadm before the kubelet;
#   3. points the link at the image, keeps the one it replaced for a rollback
#      and deletes older ones;
#   4. reboots the node 5 s after it returns, so the boot merges the new
#      kubelet. The caller waits for the new boot to be Ready.
# No live `systemd-sysext refresh`: run from a shell it also covered /opt with
# an empty overlay, hiding /opt/extensions and /opt/bin until the next boot
# (k8s-node6, 2026-12-28). A boot merges the same images cleanly, and a
# Flatcar worker boots in about 35 s.
# Rollback: run it again with the previous --release.
#
# Usage: update_k8s_flatcar.sh --role worker --release <X.Y.Z>
set -euo pipefail
shopt -s nullglob

ROLE=""
RELEASE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --role)    ROLE="$2"; shift 2;;
    --release) RELEASE="$2"; shift 2;;
    *) echo "Unknown arg: $1" >&2; exit 2;;
  esac
done
if [[ "$ROLE" != "worker" || -z "$RELEASE" ]]; then
  echo "usage: $0 --role worker --release <X.Y.Z> (Flatcar nodes are workers only)" >&2
  exit 2
fi

BASE=${SYSEXT_BASE:-https://extensions.flatcar.org/extensions}
DIR=/opt/extensions/kubernetes
LINK=/etc/extensions/kubernetes.raw
RAW="kubernetes-v$RELEASE-x86-64.raw"

echo "==> Upgrading $(hostname) (Flatcar worker) to v$RELEASE through the kubernetes sysext"

if [[ "$(findmnt -no SOURCE /opt || true)" == sysext* ]]; then
  echo "ERROR: /opt is covered by a sysext overlay, so a download would not survive the reboot; reboot first" >&2
  exit 1
fi

sum=$(curl -fsSL "$BASE/kubernetes/SHA256SUMS" | awk -v f="$RAW" '$2 == f {print $1}')
if [[ -z "$sum" ]]; then
  echo "ERROR: $RAW is not in $BASE/kubernetes/SHA256SUMS (not published yet?)" >&2
  exit 1
fi

if ! echo "$sum  $DIR/$RAW" | sudo sha256sum -c --status 2>/dev/null; then
  echo "==> Downloading $RAW"
  sudo mkdir -p "$DIR"
  sudo curl -fsSL -o "$DIR/$RAW.part" "$BASE/$RAW"
  echo "$sum  $DIR/$RAW.part" | sudo sha256sum -c -
  sudo mv "$DIR/$RAW.part" "$DIR/$RAW"
fi

mnt=$(mktemp -d /tmp/k8s-sysext.XXXXXX)
sudo mount -o loop,ro "$DIR/$RAW" "$mnt"
trap 'sudo umount "$mnt" 2>/dev/null; rmdir "$mnt" 2>/dev/null' EXIT
got=$("$mnt/usr/bin/kubeadm" version -o short)
if [[ "$got" != "v$RELEASE" ]]; then
  echo "ERROR: $RAW holds kubeadm $got, not v$RELEASE" >&2
  exit 1
fi
echo "==> kubeadm upgrade node (kubeadm $got)"
sudo "$mnt/usr/bin/kubeadm" upgrade node

previous=$(readlink -f "$LINK" || true)
sudo ln -sfn "$DIR/$RAW" "$LINK"
for f in "$DIR"/kubernetes-v*-x86-64.raw; do
  [[ "$f" == "$DIR/$RAW" || "$f" == "$previous" ]] && continue
  echo "==> Removing $(basename "$f")"
  sudo rm -f "$f"
done

echo "==> $(hostname) reboots in 5 s into kubelet v$RELEASE"
sudo systemd-run --quiet --on-active=5 --timer-property=AccuracySec=100ms /usr/bin/systemctl reboot
