#!/bin/bash
# Turn on freed-space handback for the proxmox-csi volumes of one workload.
# usage: proxmox-csi-discard-volume.sh <ns> <kind:name> <pvc> [<pvc>...]
#   kind: deploy:<name> | sts:<name> | cnpg:<cluster>/<instance pod>
#         pod:<pod>   one pod of a StatefulSet that must keep its other pods
#                     (Vault): taints its node so the pod comes back elsewhere
#         none:-      volumes attached nowhere: flags only, no restart; qemu
#                     discard comes with their next attach
# Steps per PVC: VolumeAttributesClass proxmox-discard (qemu discard on next
# attach), PV mountOptions discard (ext4 online discard), and on encrypted
# volumes the LUKS2 header flag allow-discards (set live with cryptsetup
# refresh --persistent, or on the PVE host for a detached volume). Then one
# restart that detaches the disk, then fstrim of the free space.
set -euo pipefail
ns=$1 target=$2; shift 2; pvcs=("$@")
kind=${target%%:*} name=${target#*:}
HOST=root@192.168.1.127
log(){ echo "$(date -u +%T) $*"; }

nodepod(){ kubectl -n proxmox-csi get pod -l app.kubernetes.io/component=node --field-selector spec.nodeName=$1 -o name; }
pvof(){ kubectl -n $ns get pvc $1 -o jsonpath='{.spec.volumeName}'; }
vaof(){ kubectl get volumeattachment -o json | jq -r --arg pv $1 '.items[]|select(.spec.source.persistentVolumeName==$pv)|.spec.nodeName'; }
encof(){ [ -n "$(kubectl get pv $1 -o jsonpath='{.spec.csi.nodeStageSecretRef.name}')" ]; }
lvof(){ kubectl get pv $1 -o jsonpath='{.spec.csi.volumeHandle}' | awk -F/ '{print $3=="sas-lvm"?"sas/"$4:"pve/"$4}'; }

# mapped dm-crypt name of a PV on its node, matched by LUKS UUID
mapname(){
  local pv=$1 node np uuid d
  node=$(vaof $pv); np=$(nodepod $node)
  uuid=$(ssh $HOST "cryptsetup luksUUID /dev/$(lvof $pv)")
  for d in sd{a..z} sda{a..z}; do
    if kubectl -n proxmox-csi exec $np -c proxmox-csi-plugin-node -- cryptsetup status $d-encrypted >/dev/null 2>&1; then
      if [ "$(kubectl -n proxmox-csi exec $np -c proxmox-csi-plugin-node -- cryptsetup luksUUID /dev/$d 2>/dev/null)" = "$uuid" ]; then
        echo "$np $d-encrypted"; return 0
      fi
    fi
  done
  return 1
}

for pvc in "${pvcs[@]}"; do
  pv=$(pvof $pvc)
  log "$pvc ($pv): set VolumeAttributesClass"
  kubectl -n $ns patch pvc $pvc --type merge -p '{"spec":{"volumeAttributesClassName":"proxmox-discard"}}' >/dev/null
  # proxmox-csi refuses to modify a detached volume (NotFound); the resizer
  # retries, so the class lands at its next attach and discard at the one after.
  [ -z "$(vaof $pv)" ] || until [ "$(kubectl -n $ns get pvc $pvc -o jsonpath='{.status.currentVolumeAttributesClassName}')" = proxmox-discard ]; do sleep 3; done
  kubectl patch pv $pv --type merge -p '{"spec":{"mountOptions":["discard"]}}' >/dev/null
  encof $pv || continue
  if [ -z "$(vaof $pv)" ]; then
    # Detached: open and close the LUKS header on the host with --persistent.
    lv=$(lvof $pv)
    log "$pvc: LUKS allow-discards on the host ($lv)"
    ssh $HOST "set -e; act=\$(lvs --noheadings -o lv_active $lv | tr -d ' ')
      [ \"\$act\" = active ] || lvchange -ay -K $lv
      cryptsetup open --allow-discards --persistent --key-file=/root/.luks-backup-key /dev/$lv discard-${pv#pvc-}
      cryptsetup close discard-${pv#pvc-}
      cryptsetup luksDump /dev/$lv | grep -q allow-discards
      [ \"\$act\" = active ] || lvchange -an $lv"
    continue
  fi
  read -r np mapped < <(mapname $pv)
  log "$pvc: LUKS allow-discards on $mapped ($np)"
  ssh $HOST 'cat /root/.luks-backup-key' | kubectl -n proxmox-csi exec -i ${np#pod/} -c proxmox-csi-plugin-node -- cryptsetup refresh --allow-discards --persistent --key-file=- $mapped
  kubectl -n proxmox-csi exec ${np#pod/} -c proxmox-csi-plugin-node -- cryptsetup luksDump /dev/${mapped%-encrypted} | grep -q allow-discards
done

waitdetach(){ for pvc in "${pvcs[@]}"; do pv=$(pvof $pvc); until [ -z "$(vaof $pv)" ]; do sleep 2; done; done; }

log "restart $target"
case $kind in
  deploy|sts)
    reps=$(kubectl -n $ns get $kind $name -o jsonpath='{.spec.replicas}')
    sel=$(kubectl -n $ns get $kind $name -o json | jq -r '.spec.selector.matchLabels|to_entries|map("\(.key)=\(.value)")|join(",")')
    kubectl -n $ns scale $kind $name --replicas=0 >/dev/null
    kubectl -n $ns wait --for=delete pod -l "$sel" --timeout=600s >/dev/null || true
    waitdetach; log "detached"
    kubectl -n $ns scale $kind $name --replicas=$reps >/dev/null
    sleep 5
    kubectl -n $ns wait --for=condition=Ready pod -l "$sel" --timeout=900s >/dev/null ;;
  pod)
    node=$(kubectl -n $ns get pod $name -o jsonpath='{.spec.nodeName}')
    kubectl taint node $node discard-retrofit=$name:NoSchedule >/dev/null
    trap 'kubectl taint node $node discard-retrofit- >/dev/null 2>&1 || true' EXIT
    kubectl -n $ns delete pod $name --wait=true >/dev/null
    # the new pod may attach elsewhere before we look, so wait on the old node
    for pvc in "${pvcs[@]}"; do pv=$(pvof $pvc); while vaof $pv | grep -qx $node; do sleep 2; done; done
    log "detached from $node"
    until kubectl -n $ns get pod $name >/dev/null 2>&1; do sleep 3; done
    kubectl -n $ns wait --for=condition=Ready pod/$name --timeout=900s >/dev/null
    kubectl taint node $node discard-retrofit- >/dev/null ;;
  none) log "nothing to restart"; exit 0 ;;
  cnpg)
    cluster=${name%/*} pod=${name#*/}
    kubectl -n $ns annotate cluster $cluster cnpg.io/reconciliationLoop=disabled --overwrite >/dev/null
    kubectl -n $ns delete pod $pod --wait=true >/dev/null
    waitdetach; log "detached"
    kubectl -n $ns annotate cluster $cluster cnpg.io/reconciliationLoop- >/dev/null
    until kubectl -n $ns get pod $pod >/dev/null 2>&1; do sleep 3; done
    kubectl -n $ns wait --for=condition=Ready pod/$pod --timeout=900s >/dev/null ;;
esac
log "ready"

for pvc in "${pvcs[@]}"; do
  pv=$(pvof $pvc); node=$(vaof $pv); np=$(nodepod $node)
  ssh $HOST "grep -h ${pv#pvc-} /etc/pve/qemu-server/*.conf | grep -o 'discard=on'" >/dev/null || { log "$pvc: NO discard=on after attach"; exit 1; }
  before=$(ssh $HOST "lvs --noheadings -o data_percent $(lvof $pv)" | tr -d ' ')
  h=$(printf %s "$(kubectl get pv $pv -o jsonpath='{.spec.csi.volumeHandle}')" | sha256sum | cut -d' ' -f1)
  kubectl -n proxmox-csi exec ${np#pod/} -c proxmox-csi-plugin-node -- fstrim -v /var/lib/kubelet/plugins/kubernetes.io/csi/csi.proxmox.sinextra.dev/$h/globalmount
  after=$(ssh $HOST "lvs --noheadings -o data_percent $(lvof $pv)" | tr -d ' ')
  log "$pvc: LV used $before% -> $after%"
done
