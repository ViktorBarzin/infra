#!/usr/bin/env python3
"""csi-ghost-reconcile: the CronJob in ghost-reconcile.tf runs this every 6 hours.

Two passes:
  ghosts    scsi disks in a worker VM's config with no VolumeAttachment, which
            it detaches (see ghost-reconcile.tf for the safety rules);
  leftovers vm-9999-pvc-* volumes on the Proxmox image storages that no
            PersistentVolume names. Report only: the StorageClasses keep a
            deleted PV's volume (reclaimPolicy Retain), and lvm-pvc-snapshot
            keeps snapshotting it. The CsiLeftoverVolume alert reads it.

Tests: python3 ghost_reconcile_test.py
"""
import json, os, ssl, sys, time, traceback, urllib.request, urllib.parse

NODES = {201: "k8s-node1", 202: "k8s-node2", 203: "k8s-node3", 204: "k8s-node4", 205: "k8s-node5"}
CSI_PREFIX = "vm-9999-pvc-"
# lvm-pvc-snapshot names its daily snapshots <lv>_snap_<date> and the
# pre-upgrade ones <lv>_pre-<...>; Proxmox lists them as volumes too.
SNAPSHOT_MARKERS = ("_snap_", "_pre-")


def leftover_volumes(volids, pv_handles):
    """Origin CSI volumes no PV names, as sorted (storage, volume) pairs.

    volids: Proxmox volume ids, "<storage>:<volume>".
    pv_handles: every PV's CSI volumeHandle; Proxmox CSI writes
    "<region>/<zone>/<storage>/<volume>".
    """
    named = {tuple(h.split("/")[-2:]) for h in pv_handles if h}
    out = set()
    for volid in volids:
        storage, _, volume = volid.partition(":")
        if not volume.startswith(CSI_PREFIX):
            continue
        if any(m in volume for m in SNAPSHOT_MARKERS):
            continue
        if (storage, volume) not in named:
            out.add((storage, volume))
    return sorted(out)


def leftover_metrics(leftovers, now):
    """Pushgateway body for job csi-leftover-volumes."""
    lines = [
        "# TYPE csi_leftover_volumes gauge",
        "csi_leftover_volumes %d" % len(leftovers),
        "# TYPE csi_leftover_volume gauge",
    ]
    lines += ['csi_leftover_volume{storage="%s",volume="%s"} 1' % lv for lv in leftovers]
    lines += ["# TYPE csi_leftover_volumes_last_check gauge", "csi_leftover_volumes_last_check %d" % now]
    return "\n".join(lines) + "\n"


class Clients:
    def __init__(self):
        self.pve_url = os.environ["PVE_URL"].rstrip("/")
        self.pve_tok = os.environ["PVE_TOKEN_ID"] + "=" + os.environ["PVE_TOKEN_SECRET"]
        self.ktok = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read().strip()
        self.kctx = ssl.create_default_context(cafile="/var/run/secrets/kubernetes.io/serviceaccount/ca.crt")
        self.kctx.check_hostname = False  # reach the API by injected ClusterIP (cluster DNS may not resolve in this pod); CA chain still verified
        self.kapi = "https://%s:%s" % (os.environ["KUBERNETES_SERVICE_HOST"], os.environ.get("KUBERNETES_SERVICE_PORT", "443"))
        self.pctx = ssl.create_default_context()
        self.pctx.check_hostname = False
        self.pctx.verify_mode = ssl.CERT_NONE

    def k8s(self, path):
        r = urllib.request.Request(self.kapi + path, headers={"Authorization": "Bearer " + self.ktok})
        return json.load(urllib.request.urlopen(r, context=self.kctx, timeout=20))

    def pve(self, path, method="GET", data=None):
        body = urllib.parse.urlencode(data).encode() if data else None
        r = urllib.request.Request(self.pve_url + path, data=body, method=method, headers={"Authorization": "PVEAPIToken=" + self.pve_tok})
        return json.load(urllib.request.urlopen(r, context=self.pctx, timeout=20))


def attached(c):
    out = set()
    for v in c.k8s("/apis/storage.k8s.io/v1/volumeattachments").get("items", []):
        sp = v.get("spec", {})
        if sp.get("attacher") != "csi.proxmox.sinextra.dev": continue
        if not v.get("status", {}).get("attached"): continue
        pv = (sp.get("source", {}) or {}).get("persistentVolumeName", "")
        if pv: out.add((sp.get("nodeName", ""), pv.replace("pvc-", "")))
    return out


def find_ghosts(c, att):
    g = []
    for vmid, node in NODES.items():
        cfg = c.pve("/nodes/pve/qemu/%d/config" % vmid).get("data", {})
        for key, val in cfg.items():
            if not (key.startswith("scsi") and key[4:].isdigit()): continue
            s = str(val)
            if CSI_PREFIX not in s: continue
            uuid = s.split(CSI_PREFIX)[1].split(",")[0]
            if (node, uuid) not in att:
                g.append((vmid, node, key, uuid))
    return g


def ghost_pass(c, dry, cap):
    att = attached(c)
    ghosts = find_ghosts(c, att)
    print("[reconcile] attached_VAs=%d ghosts=%d dry=%s" % (len(att), len(ghosts), dry), flush=True)
    for vmid, node, scsi, uuid in ghosts:
        print("  ghost: VM%d/%s %s -> pvc-%s" % (vmid, node, scsi, uuid), flush=True)

    detached = 0
    if ghosts:
        time.sleep(60)  # re-confirm: never act on an in-flight attach
        att2 = attached(c)
        confirmed = [x for x in ghosts if (x[1], x[3]) not in att2]
        print("[reconcile] confirmed after 60s recheck: %d" % len(confirmed), flush=True)
        for vmid, node, scsi, uuid in confirmed:
            if detached >= cap:
                print("[reconcile] hit per-run cap %d, stopping" % cap, flush=True); break
            if dry:
                print("  DRY would detach VM%d %s (pvc-%s)" % (vmid, scsi, uuid), flush=True); continue
            try:
                c.pve("/nodes/pve/qemu/%d/config" % vmid, method="PUT", data={"delete": scsi})
                print("  DETACHED VM%d %s (pvc-%s)" % (vmid, scsi, uuid), flush=True); detached += 1
            except Exception as e:
                print("  FAILED detach VM%d %s: %s" % (vmid, scsi, e), flush=True)
    else:
        print("[reconcile] no ghosts — all nodes reconciled", flush=True)
    return len(ghosts), detached


def leftover_pass(c):
    handles = [((pv.get("spec") or {}).get("csi") or {}).get("volumeHandle", "")
               for pv in c.k8s("/api/v1/persistentvolumes").get("items", [])]
    volids = []
    for st in c.pve("/nodes/pve/storage?content=images&enabled=1").get("data", []):
        content = c.pve("/nodes/pve/storage/%s/content?vmid=9999" % urllib.parse.quote(st["storage"])).get("data", [])
        volids += [v["volid"] for v in content]
    leftovers = leftover_volumes(volids, handles)
    print("[leftovers] volumes=%d pvs=%d leftovers=%d" % (len(volids), len(handles), len(leftovers)), flush=True)
    for storage, volume in leftovers:
        print("  leftover: %s:%s" % (storage, volume), flush=True)
    return leftovers


def push(pg, job, body):
    try:
        urllib.request.urlopen(urllib.request.Request(pg.rstrip("/") + "/metrics/job/" + job, data=body.encode(), method="PUT"), timeout=10)
    except Exception as e:
        print("[reconcile] metric push to %s failed: %s" % (job, e), flush=True)


def main():
    dry = os.environ.get("DRY_RUN", "false") == "true"
    cap = int(os.environ.get("MAX_DETACH", "5"))
    pg = os.environ.get("PUSHGATEWAY", "")
    c = Clients()

    ghosts, detached = ghost_pass(c, dry, cap)
    if pg:
        push(pg, "csi-ghost-reconcile", "csi_ghosts_detected %d\ncsi_ghosts_detached %d\ncsi_ghost_reconcile_last_run %d\n" % (ghosts, detached, int(time.time())))

    # A failed leftover pass pushes nothing: the last good list stays, so a
    # CsiLeftoverVolume alert keeps its 7-day timer, and
    # csi_leftover_volumes_last_check going stale fires CsiGhostReconcileStale.
    try:
        leftovers = leftover_pass(c)
    except Exception:
        traceback.print_exc()
        return 1
    if pg:
        push(pg, "csi-leftover-volumes", leftover_metrics(leftovers, int(time.time())))
    return 0


if __name__ == "__main__":
    sys.exit(main())
