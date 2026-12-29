#!/bin/bash
# Turn on freed-space handback for encrypted proxmox-csi volumes of one workload.
# usage: discard-volume.sh <ns> <kind:name> <pvc> [<pvc>...]
#   kind: deploy | sts | cnpg (cnpg:<cluster>/<instance pod>)
# Steps per PVC: VolumeAttributesClass proxmox-discard (qemu discard on next
# attach), PV mountOptions discard (ext4 online discard), LUKS2 header flag
# allow-discards (set live with cryptsetup refresh --persistent). Then one
# restart that detaches the disk, then fstrim of the free space.
set -euo pipefail
ns=$1 target=$2; shift 2; pvcs=("$@")
kind=${target%%:*} name=${target#*:}
HOST=root@192.168.1.127
log(){ echo "$(date -u +%T) $*"; }

nodepod(){ kubectl -n proxmox-csi get pod -l app.kubernetes.io/component=node --field-selector spec.nodeName=$1 -o name; }
pvof(){ kubectl -n $ns get pvc $1 -o jsonpath='{.spec.volumeName}'; }
vaof(){ kubectl get volumeattachment -o json | jq -r --arg pv $1 '.items[]|select(.spec.source.persistentVolumeName==$pv)|.spec.nodeName'; }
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
  until [ "$(kubectl -n $ns get pvc $pvc -o jsonpath='{.status.currentVolumeAttributesClassName}')" = proxmox-discard ]; do sleep 3; done
  kubectl patch pv $pv --type merge -p '{"spec":{"mountOptions":["discard"]}}' >/dev/null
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
