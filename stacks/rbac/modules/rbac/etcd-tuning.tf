# Tune etcd on k8s-master, and expose its metrics port to Prometheus.
#
# 1. snapshot-count 10000 (default) -> 50000 to reduce WAL snapshot frequency.
#    etcd writes ~37.5 GB/day; less frequent snapshots reduce this by ~30-40%.
#
# 2. listen-metrics-urls gains the node IP alongside loopback (code-at4f,
#    2026-09-03). kubeadm binds it to 127.0.0.1:2381 only, so nothing outside
#    the master could scrape it and Prometheus had no etcd disk metrics at all:
#    `count(etcd_disk_wal_fsync_duration_seconds_count)` returned no series,
#    and the only etcd_* metrics in Prometheus were etcd_request_duration_*,
#    which the APISERVER emits about its own calls rather than etcd about its
#    disk. That matters more since 2026-09-03, when the decision to keep etcd
#    on the shared HDD was explicitly risk-accepted (bead code-oflt): the
#    compensating control is measurement, and wal_fsync / backend_commit p99
#    are the two numbers that show the spindle hurting.
#
#    Scope of the exposure: :2381 serves /metrics and /health only. It is not
#    the client API, which stays on https://127.0.0.1:2379 with mTLS and is
#    deliberately NOT widened here. The port is reachable only from the
#    10.0.20.0/24 management network.
#
# 3. backend-batch-interval 100ms (default) -> 1s (2026-11-03). etcd fsyncs
#    every write to its WAL before acknowledging it; the bbolt backend then
#    commits batches of applied writes on this interval, and each commit is a
#    page write plus its own fsync. Durability is unchanged: after a crash etcd
#    replays the WAL into the backend. Measured before: 2.66 backend commits/s,
#    6.8 WAL fsyncs/s, 38.8 w/s on vm-200-disk-1 (1h), on the IOPS-bound sdc.
#    The batch limit (10000 txns) still forces an earlier commit under load.
#    1s -> 5s (2026-12-29). At 1s each backend commit still cost 7-9 bbolt
#    page writes plus 2 fdatasyncs at about 1 commit/s: 9-11 of master's
#    19 writes/s. Page writes per commit grow sub-linearly with the proposals
#    in it (4 gave 7, 17 gave 10.5), so 0.2 commits/s should cost about 2.5.
#    The WAL still fsyncs every proposal, so durability is unchanged; after a
#    crash etcd replays up to 5 s of WAL into the backend.
#    docs/research/2026-12-29-r730-host-io/nodes.md, "Candidate cuts" item 5.

# This patches the kubeadm-managed static pod manifest AND records the same
# value in the kubeadm-config ClusterConfiguration, because the manifest alone
# does not survive an upgrade.
#
# Measured 2026-09-19: the v1.35.8 control-plane upgrade on 2026-09-16 rewrote
# etcd.yaml and `up{job="etcd"}` went 1 -> 0 that evening, staying down for
# three days. --snapshot-count=50000 came back and --listen-metrics-urls did
# not, and the reason is which of the two kubeadm knows about. snapshot-count
# is in kubeadm-config under etcd.local.extraArgs, so kubeadm re-emits it every
# time it regenerates the manifest; listen-metrics-urls was only ever written
# into the file on disk, so kubeadm reset it to its own default of
# 127.0.0.1:2381 and Prometheus, which scrapes the node IP, got connection
# refused. Putting it in extraArgs alongside snapshot-count is what makes it
# durable; the manifest edit below is what makes it take effect now without
# waiting for the next upgrade.
#
# Apply it through CI. The remote-exec SSH key is the Vault-held one CI uses;
# a local `homelab tf apply rbac` from the devvm fails with "SSH authentication
# failed (wizard@10.0.20.100)" (seen 2026-11-03), leaving this resource
# destroyed-not-recreated in state until CI applies. A commit message that
# quotes the CI skip marker anywhere also suppresses the pipeline.
#
# Applying a changed flag RESTARTS the etcd static pod on a single-node control
# plane, so the apiserver loses its datastore for 1-3 minutes and the apply
# waits until it is back (step 3). Rollback is a file copy: the
# pre-change manifest is kept at /root/etcd.yaml.bak-code-at4f-2026-09-03.

resource "null_resource" "etcd_tuning" {
  connection {
    type        = "ssh"
    user        = "wizard"
    host        = var.k8s_master_host
    private_key = var.ssh_private_key
  }

  provisioner "remote-exec" {
    inline = [
      # 1. Reconcile kubeadm-config so the NEXT `kubeadm upgrade` regenerates
      # etcd.yaml with the same --listen-metrics-urls (node IP included) and
      # --backend-batch-interval as step 2 writes. Writing only the manifest
      # is what let the 2026-09-16 upgrade silently take etcd metrics away for
      # three days. It runs before step 2 because step 2 restarts etcd: run
      # after it, it read the ConfigMap or wrote it while the datastore was
      # away and reported success having changed nothing, on 2026-09-19 and
      # again on 2026-12-29 (its API wait passed before the kubelet had even
      # restarted etcd). Stdlib-only: the master is guaranteed
      # python3 but not pyyaml. Idempotent, and it leaves every other field of
      # the ClusterConfiguration verbatim. Best-effort: a failure here loses
      # durability across the next upgrade, not the fix applied above, so it
      # warns rather than failing the apply.
      <<-SCRIPT
      set -u
      KC="sudo kubectl --kubeconfig /etc/kubernetes/admin.conf"

      # Wait for the apiserver before reading anything, in case the control
      # plane is still coming back from something else.
      for i in $(seq 1 60); do
        if curl -sk https://localhost:6443/livez 2>/dev/null | grep -q '^ok'; then break; fi
        sleep 2
      done

      CC=$($KC -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' 2>/dev/null || true)
      if [ -z "$CC" ]; then
        # Loud on purpose. This branch reads as success to Terraform, so
        # without the marker the only symptom is etcd metrics quietly vanishing
        # at the NEXT upgrade, months from now.
        echo "WARN: RECONCILE DID NOT RUN. Could not read kubeadm-config after waiting 120s for the apiserver."
        echo "WARN: etcd metrics will NOT survive the next kubeadm upgrade. Re-apply the rbac stack once the control plane is healthy."
      else
        printf '%s' "$CC" > /tmp/kubeadm-cc.yaml
        # Exit 4: nothing to change. It sets each wanted value, not only the
        # missing keys: a version that only added keys left
        # backend-batch-interval at 1s when the manifest moved to 5s, so the
        # next upgrade would have reverted it.
        rc=0
        sudo python3 -c "
import sys

# Both are etcd-only flags, so their names appear in etcd.local.extraArgs and
# nowhere else in the ClusterConfiguration.
WANT = [
    ('listen-metrics-urls', 'http://127.0.0.1:2381,http://${var.k8s_master_host}:2381'),
    ('backend-batch-interval', '5s'),
]

lines = open('/tmp/kubeadm-cc.yaml').read().split('\n')
changed, missing = [], []
for k, v in WANT:
    at = [i for i, ln in enumerate(lines) if ln.strip() == '- name: ' + k]
    if not at:
        missing.append((k, v))
        continue
    i = at[0] + 1
    if i < len(lines) and lines[i].strip().startswith('value:'):
        if lines[i].strip()[len('value:'):].strip().strip(chr(34)) != v:
            indent = lines[i][:len(lines[i]) - len(lines[i].lstrip())]
            lines[i] = indent + 'value: ' + v
            changed.append(k)
if not changed and not missing:
    print('kubeadm-config already carries ' + ', '.join(k + '=' + v for k, v in WANT) + ' (no drift)')
    sys.exit(4)
out, i, n, done = [], 0, len(lines), not missing
while i < n:
    ln = lines[i]
    out.append(ln)
    # Anchor on the snapshot-count entry, which lives in etcd.local.extraArgs
    # and is the one arg known to survive an upgrade. Appending immediately
    # after it puts the new entry in the same list at the same indent without
    # having to parse the document structure.
    if (not done) and ln.strip() == '- name: snapshot-count':
        indent = ln[:len(ln) - len(ln.lstrip())]
        if i + 1 < n and lines[i + 1].strip().startswith('value:'):
            out.append(lines[i + 1]); i += 1
        for k, v in missing:
            out.append(indent + '- name: ' + k)
            out.append(indent + '  value: ' + v)
        done = True
    i += 1
if not done:
    sys.stderr.write('ANCHOR-NOT-FOUND: no etcd.local.extraArgs snapshot-count entry\n')
    sys.exit(3)
open('/tmp/kubeadm-cc-new.yaml', 'w').write('\n'.join(out))
print('kubeadm-config rewritten: ' + ', '.join(changed + [k for k, _ in missing]))
" || rc=$?
        if [ "$rc" -eq 0 ] && sudo kubeadm init phase upload-config kubeadm --config /tmp/kubeadm-cc-new.yaml; then
          echo "kubeadm-config reconciled: the etcd flags survive the next control-plane upgrade"
        elif [ "$rc" -ne 4 ]; then
          echo "WARN: kubeadm-config reconcile failed; re-apply this stack after the next kubeadm upgrade"
        fi
        # sudo: the reconcile above writes kubeadm-cc-new.yaml as root, and a
        # plain rm cannot remove a root-owned file in sticky /tmp. That failing
        # rm was the script's last command, so it exited 1 and failed the
        # apply even though both steps had worked (2026-11-03, pipeline 3242).
        sudo rm -f /tmp/kubeadm-cc.yaml /tmp/kubeadm-cc-new.yaml
      fi
      SCRIPT
      ,
      # 2. Rewrite the static pod manifest. The kubelet restarts etcd when the
      # file changes, and the apiserver loses its datastore until it is back.
      <<-SCRIPT
      sudo python3 -c "
import yaml

path = '/etc/kubernetes/manifests/etcd.yaml'
METRICS_URLS = 'http://127.0.0.1:2381,http://${var.k8s_master_host}:2381'

with open(path) as f:
    doc = yaml.safe_load(f)

container = doc['spec']['containers'][0]
args = container['command']

# Update or add --snapshot-count=50000
new_args = [a for a in args if not a.startswith('--snapshot-count=')]
new_args.append('--snapshot-count=50000')

# Update or add --listen-metrics-urls. Loopback stays first so anything on the
# host that already reads it keeps working; the node IP is what Prometheus
# scrapes. Metrics and health only, never the client API.
new_args = [a for a in new_args if not a.startswith('--listen-metrics-urls=')]
new_args.append('--listen-metrics-urls=' + METRICS_URLS)

# Update or add --backend-batch-interval (see item 3 in the header).
new_args = [a for a in new_args if not a.startswith('--backend-batch-interval=')]
new_args.append('--backend-batch-interval=5s')

# Update or add --quota-backend-bytes (256MB, default is 2GB which is fine)
# Keep default for now

container['command'] = new_args

# The kubelet restarts the static pod only when the file actually changes, so
# write nothing when the desired args are already in place. Without this an
# apply would bounce etcd every time the rbac stack runs, which on a
# single-node control plane means a datastore blip for no reason.
with open(path) as f:
    before = f.read()
after = yaml.dump(doc, default_flow_style=False)
if before == after:
    print('etcd manifest already correct, not rewriting')
else:
    with open(path, 'w') as f:
        f.write(after)
    print('etcd manifest updated: --snapshot-count=50000, --backend-batch-interval=5s, --listen-metrics-urls=' + METRICS_URLS)
"
      SCRIPT
      ,
      # 3. Return only once etcd runs with every flag above and the apiserver
      # answers, so the stacks CI applies next do not meet a missing API (on
      # 2026-12-29 four failed with "connection refused"). The kubelet picks
      # up the manifest within about 20 s. After etcd's restart the apiserver
      # can sit in its etcd client's reconnect backoff until its liveness
      # probe restarts it, about 2.5 min in all on 2026-12-29.
      <<-SCRIPT
      set -u
      for i in $(seq 1 150); do
        ARGS=$(ps -o args= -C etcd || true)
        if printf '%s' "$ARGS" | grep -q -- '--snapshot-count=50000' \
          && printf '%s' "$ARGS" | grep -q -- '--backend-batch-interval=5s' \
          && printf '%s' "$ARGS" | grep -q -- '--listen-metrics-urls=http://127.0.0.1:2381,http://${var.k8s_master_host}:2381' \
          && curl -sk https://localhost:6443/livez 2>/dev/null | grep -q '^ok'; then
          echo "etcd runs the tuned flags and the apiserver is live"
          exit 0
        fi
        sleep 2
      done
      echo "etcd is not running the tuned flags, or the apiserver is not live, 300 s after the manifest rewrite"
      exit 1
      SCRIPT
    ]
  }

  # Re-run if the configuration changes
  triggers = {
    snapshot_count         = "50000"
    backend_batch_interval = "5s"
    listen_metrics_url     = "http://127.0.0.1:2381,http://${var.k8s_master_host}:2381"
    # Bumped when the kubeadm-config reconcile step was added (2026-09-19), and
    # again when it moved before the manifest rewrite (2026-12-29), so it runs
    # against a master that already has the right manifest.
    kubeadm_config_reconcile = "v3"
  }
}
