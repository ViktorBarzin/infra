# Flags on the two kubeadm static pods kube-controller-manager and
# kube-scheduler, beyond kubeadm's own defaults.
#
# LEADER ELECTION IS OFF (2026-12-27, Viktor's etcd write cut). This control
# plane has one replica of each, so a Lease held against no contender only
# costs etcd writes: each renewal is one write on k8s-master's WAL, which
# fsyncs onto the R730's HDDs. With `--leader-elect=false` neither component
# writes its Lease at all. The kubelet never runs two copies of one static pod
# at once (a changed manifest starts the new pod only after the old one has
# terminated), so there is nothing to elect between.
#
# History. From 2026-09-08 both ran a 60 s lease, 45 s renew deadline and 15 s
# retry, because the client-go defaults (15/10/2 s) lost the Lease during etcd
# fsync stalls of 3-8 s and the process exited ("leaderelection lost"; 200
# restarts each by 2026-09-06, docs/research/2026-09-06-etcd-fsync-root-cause.md).
# With leader election off that failure mode is gone too: there is no renew
# deadline to miss. The three timing flags are removed below, because they are
# dead config once election is off.
#
# A crashed process is replaced by the kubelet straight away, and the new one
# starts work without waiting out a lease (it used to wait up to 60 s).
#
# NODE GRACE PERIOD 100 s (2026-12-27, same request). The controller-manager
# marks a node NotReady when its kubelet has not renewed the node Lease for
# --node-monitor-grace-period (default 50 s). The kubelets renew every
# nodeLeaseDurationSeconds / 4, and that goes from 40 s to 80 s (renew every
# 20 s instead of 10 s; playbooks/k8s-node-tuning.yml and
# kubelet-config-tuning.tf), which halves the six node Lease writes. 100 s keeps
# five renewals of slack, as 50 s did at 10 s. It must be live BEFORE any kubelet
# moves to 80 s, and it must never fall below 4x the renew interval:
# scripts/check-node-kubelet-tune fails (alert K8sNodeKubeletTuneDrift) when the
# live flag is under that. Cost: a node that dies hard is marked NotReady after
# up to 100 s instead of 50 s. Pods are evicted 1800 s after that either way
# (apiserver-eviction-tuning.tf), and a planned reboot drains first.
#
# TERMINATED POD GC AT 50 (2026-12-30, Viktor's periodic-work consolidation).
# A pod that ends Succeeded or Failed stays in the API until something deletes
# it. A Job or CronJob deletes its own pods with the Job (history limits, TTL),
# but a Failed pod of a ReplicaSet, such as one the kubelet failed or rejected
# around an undrained node restart, has no owner that removes it. The
# controller-manager's pod garbage collector deletes terminated pods once there
# are more than --terminated-pod-gc-threshold, Evicted ones first, then oldest
# first. The default, 12500, is sized for large clusters: here it let 4,996
# Evicted pods pile up on 2026-06-24 and OOM two controllers that list every
# pod. Until 2026-12-30 two hourly Symptom guards did the GC's job instead
# (CronJob default/cleanup-failed-pods and Kyverno DeletingPolicy
# cleanup-failed-pods). With them, the cluster held a median of 50 and a
# maximum of 131 terminated pods over 7 days; 50 keeps that median as a hard
# ceiling. Without a ceiling the natural count is about 143 Job pods (the
# history the CronJobs keep) plus every orphaned Failed pod. Deleting a
# finished Job pod does not change the Job's status, so the Job alerts in
# k8s-health.yaml still see every run; the pod's logs are in Loki.
# scripts/check-node-kubelet-tune (alert K8sNodeKubeletTuneDrift) reports drift
# when the live flag is missing or not this value; its KCM_GC_THRESHOLD must
# match, which scripts/check_node_kubelet_tune_test.py checks.
#
# This file patches the manifests AND writes the same flags into the
# kubeadm-config ClusterConfiguration (controllerManager.extraArgs and
# scheduler.extraArgs), because `kubeadm upgrade` regenerates both manifests from
# kubeadm-config. On 2026-09-16 the v1.35.8 upgrade regenerated them with a bare
# --leader-elect=true and the tuning was gone for ten days (memory #14092). So
# the kubeadm-config step FAILS the apply when it cannot write, rather than
# warning: a warning is how a flag silently disappears at the next upgrade.
#
# The backup of each pre-change manifest goes to /root/manifest-backups, OUTSIDE
# staticPodPath, on purpose. The kubelet parses every file in
# /etc/kubernetes/manifests as a pod manifest whatever its extension, so a .bak
# written next to the original becomes a second definition of the same static
# pod. On 2026-09-08 the kubelet spent several minutes flipping both components
# between the two specs, restarting them each time, until the backups moved.
#
# Applying a change restarts each static pod once, about 10-30 s apiece, one at
# a time. If a component does not come back healthy with the new flags within
# 180 s, the script restores its backup and fails the apply. The apiserver and
# etcd are untouched.
#
# Apply from a workstation with TF_VAR_ssh_private_key set (the CI key only
# works from the node VLAN, see stacks/rbac/main.tf), or through CI.

locals {
  # Keyed by the ClusterConfiguration section; `manifest` names the static pod
  # and `port` its secure health port. `set` is flag name -> value, no dashes.
  control_plane_components = {
    controllerManager = {
      manifest = "kube-controller-manager"
      port     = 10257
      set = {
        "leader-elect"                = "false"
        "node-monitor-grace-period"   = "100s"
        "terminated-pod-gc-threshold" = "50"
      }
    }
    scheduler = {
      manifest = "kube-scheduler"
      port     = 10259
      set = {
        "leader-elect" = "false"
      }
    }
  }

  # Removed from both manifests and both extraArgs lists wherever found.
  control_plane_flags_removed = [
    "leader-elect-lease-duration",
    "leader-elect-renew-deadline",
    "leader-elect-retry-period",
  ]

  # Edits one manifest as text, so the rest of kubeadm's file keeps its format.
  # A `set` flag is replaced in place or, when absent, inserted after the last
  # flag line with the same indent; a removed flag's line is dropped.
  # Exit 10 means nothing to change.
  control_plane_manifest_py = <<-PY
    import json, os, sys
    path, backup = sys.argv[1], sys.argv[2]
    want = json.loads(sys.argv[3])
    drop = set(json.loads(sys.argv[4]))
    before = open(path).read()
    out, seen, last, indent = [], set(), None, None
    for ln in before.splitlines(True):
        s = ln.strip()
        if s.startswith('- --'):
            name = s[4:].split('=', 1)[0]
            ind = ln[:len(ln) - len(ln.lstrip())]
            if name in drop:
                continue
            if name in want:
                seen.add(name)
                ln = '%s- --%s=%s\n' % (ind, name, want[name])
            last, indent = len(out), ind
        out.append(ln)
    missing = [k for k in sorted(want) if k not in seen]
    if missing:
        if last is None:
            sys.stderr.write('no flag lines found in %s\n' % path)
            sys.exit(3)
        out[last + 1:last + 1] = ['%s- --%s=%s\n' % (indent, k, want[k]) for k in missing]
    after = ''.join(out)
    if after == before:
        print('%s: flags already set, not rewriting' % path)
        sys.exit(10)
    os.makedirs(os.path.dirname(backup), exist_ok=True)
    with open(backup, 'w') as f:
        f.write(before)
    # Temp file and rename, so the kubelet never reads a half-written manifest.
    tmp = path + '.tmp-flags'
    with open(tmp, 'w') as f:
        f.write(after)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    print('%s: rewritten' % path)
  PY

  # Sets and removes the same flags in the ClusterConfiguration extraArgs lists
  # (v1beta4: a list of {name, value}). Exit 10 means kubeadm-config already
  # matches.
  control_plane_kubeadm_py = <<-PY
    import json, sys, yaml
    src, dst = sys.argv[1], sys.argv[2]
    comps = json.loads(sys.argv[3])
    drop = set(json.loads(sys.argv[4]))
    cc = yaml.safe_load(open(src))
    changed = False
    for section, want in comps.items():
        sec = cc.get(section) or {}
        args = sec.get('extraArgs') or []
        kept = [a for a in args if a['name'] not in drop and a['name'] not in want]
        new = kept + [{'name': k, 'value': v} for k, v in sorted(want.items())]
        if sorted((a['name'], a['value']) for a in new) != sorted((a['name'], a['value']) for a in args):
            sec['extraArgs'] = new
            cc[section] = sec
            changed = True
    if not changed:
        print('kubeadm-config already carries the control-plane flags (no drift)')
        sys.exit(10)
    with open(dst, 'w') as f:
        yaml.safe_dump(cc, f, default_flow_style=False, sort_keys=False)
    print('kubeadm-config rewritten with the control-plane flags')
  PY

  control_plane_flags_remote_script = <<-SH
    set -eu
    T=$(mktemp -d)
    trap 'sudo rm -rf "$T"' EXIT
    echo '${base64encode(local.control_plane_manifest_py)}' | base64 -d > "$T/manifest.py"
    echo '${base64encode(local.control_plane_kubeadm_py)}' | base64 -d > "$T/kubeadm.py"
    DROP='${jsonencode(local.control_plane_flags_removed)}'
    DROP_WORDS="${join(" ", local.control_plane_flags_removed)}"

    livez() { curl -sk https://localhost:6443/livez 2>/dev/null | grep -q '^ok'; }

    # True once exactly one process of the component runs, it carries every
    # wanted flag and none of the removed ones, and its /healthz answers ok.
    # /healthz alone would pass against the old process, which keeps answering
    # until the kubelet notices the new manifest (up to ~20 s).
    running_with() {
      NAME=$1; PORT=$2; WANT=$3
      N=$(ps -eo args | grep -c "^$NAME " || true)
      [ "$N" = "1" ] || return 1
      ARGS=" $(ps -eo args | grep "^$NAME ") "
      for kv in $WANT; do
        echo "$ARGS" | grep -q -- " --$kv " || return 1
      done
      for k in $DROP_WORDS; do
        if echo "$ARGS" | grep -q -- " --$k="; then return 1; fi
      done
      [ "$(curl -sk "https://127.0.0.1:$PORT/healthz" 2>/dev/null)" = "ok" ]
    }

    # 1. Manifests, one component at a time, each health-gated with rollback.
    %{for section, c in local.control_plane_components~}
    MANIFEST=/etc/kubernetes/manifests/${c.manifest}.yaml
    BACKUP=/root/manifest-backups/${c.manifest}.yaml.bak-flags.$(date +%s)
    WANT="${join(" ", [for k, v in c.set : "${k}=${v}"])}"
    RC=0
    sudo python3 "$T/manifest.py" "$MANIFEST" "$BACKUP" '${jsonencode(c.set)}' "$DROP" || RC=$?
    if [ "$RC" -ne 0 ] && [ "$RC" -ne 10 ]; then
      echo "ERROR: could not edit $MANIFEST (exit $RC); nothing changed"
      exit 1
    fi
    if [ "$RC" -eq 0 ]; then
      echo "Waiting for ${c.manifest} to restart with: $WANT"
      ok=0
      for i in $(seq 1 90); do
        sleep 2
        if running_with ${c.manifest} ${c.port} "$WANT"; then ok=1; break; fi
      done
      if [ "$ok" != "1" ]; then
        echo "ERROR: ${c.manifest} not healthy with the new flags after 180 s; restoring $BACKUP"
        sudo cp "$BACKUP" "$MANIFEST"
        exit 1
      fi
      echo "${c.manifest} healthy with: $WANT"
    fi
    %{endfor~}

    # 2. kubeadm-config, so the next `kubeadm upgrade` keeps the flags. Fails the
    #    apply on any error: see the header.
    ok=0
    for i in $(seq 1 60); do if livez; then ok=1; break; fi; sleep 2; done
    if [ "$ok" != "1" ]; then
      echo "ERROR: apiserver not live after 120 s; kubeadm-config NOT updated"
      exit 1
    fi
    KC="sudo kubectl --kubeconfig /etc/kubernetes/admin.conf"
    $KC -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' > "$T/cc.yaml"
    [ -s "$T/cc.yaml" ] || { echo "ERROR: kubeadm-config ClusterConfiguration is empty"; exit 1; }
    RC=0
    python3 "$T/kubeadm.py" "$T/cc.yaml" "$T/cc-new.yaml" '${jsonencode({ for s, c in local.control_plane_components : s => c.set })}' "$DROP" || RC=$?
    if [ "$RC" -eq 0 ]; then
      sudo kubeadm config validate --config "$T/cc-new.yaml"
      sudo kubeadm init phase upload-config kubeadm --config "$T/cc-new.yaml"
      echo "kubeadm-config reconciled: the flags survive the next control-plane upgrade"
    elif [ "$RC" -ne 10 ]; then
      echo "ERROR: kubeadm-config rewrite failed (exit $RC)"
      exit 1
    fi
  SH
}

resource "null_resource" "leader_election_tuning" {
  connection {
    type        = "ssh"
    user        = "wizard"
    host        = var.k8s_master_host
    private_key = var.ssh_private_key
  }

  provisioner "remote-exec" {
    inline = [
      "echo '${base64encode(local.control_plane_flags_remote_script)}' | base64 -d | bash",
    ]
  }

  # Both this and etcd_tuning read, modify and re-upload the same kubeadm-config
  # ConfigMap. Run concurrently, the second upload would silently drop the
  # first one's change.
  depends_on = [null_resource.etcd_tuning]

  # Only the flags. An edit to the script alone does not restart the two
  # components on a routine CI apply.
  triggers = {
    components = jsonencode({ for s, c in local.control_plane_components : c.manifest => c.set })
    removed    = join(",", local.control_plane_flags_removed)
  }
}
