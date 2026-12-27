# =============================================================================
# Post-boot dependency-init reconcile — restart pods that MISSED Kyverno injection
# =============================================================================
# SECOND CHECK, added 2026-10-02: pods with NO priority class in a covered
# namespace. `inject-priority-class-from-restart-group` has the same CREATE-only +
# failurePolicy=Ignore shape, so any Kyverno restart leaves pods preemptible
# (loki-0 was preempted in a kured reboot; vault-1 ran without tier-0-core;
# wt-tracker was created the second a Kyverno pod was shutting down). Same
# gates as below, a shared per-run cap, and a loop guard: the ConfigMap
# post-boot-reconcile-state remembers owners recycled in the last 24h, and a
# pod that is still missing its class after a recycle is logged STUCK and
# counted in post_boot_reconcile_priority_stuck instead of being deleted again.
# Viktor chose this reconciler over making the webhook mandatory
# (failurePolicy=Fail would block ALL pod creation whenever Kyverno is down).
#
# INJECTION PROBE, added 2026-12-26: a ready admission-controller Deployment
# does not prove the webhook mutates. On the R730 restart night (2026-12-26)
# the job deleted ~50 pods between 01:00 and 02:00 UTC while readyReplicas
# was >= 1, every replacement came back without a class again, and the loop
# guard then pinned all those owners for 24h: 22 pods, among them traefik's
# auth-proxy, technitium-secondary and every kured/tetragon/alloy/node-exporter
# DaemonSet pod recreated at the 07:44 boot, ran at priority 0 all day
# (PodWithoutPriorityClass). Before deleting anything the job now creates a
# pod with dryRun=All in PROBE_NAMESPACE (covered, so Kyverno must give it a
# class; the webhooks are sideEffects NoneOnDryRun, so they run on a dry run)
# and acts only when the answer carries a priorityClassName. Nothing is
# persisted by a dry run. RBAC for it is a Role in that one namespace.
# =============================================================================
# See memory #10050. The ClusterPolicy `inject-dependency-init-containers`
# (dependency-init-containers.tf) injects a busybox `wait-for-<host>`
# initContainer for every entry in a pod's `dependency.kyverno.io/wait-for`
# annotation, so the pod blocks until its DB/redis/etc. is reachable.
#
# That policy is CREATE-only (operations = ["CREATE"]) with failurePolicy=Ignore.
# So a pod created during a COLD BOOT — while the Kyverno admission webhook is
# still down — is admitted WITHOUT the initContainer and starts before its
# dependencies exist, then wedges (CrashLoop / stuck app) and never self-heals.
#
# This CronJob runs every 10 min and, ONLY once Kyverno is healthy again, deletes
# such wedged pods. Their controller recreates them; this time the (now-up)
# webhook injects the initContainer and they wait for their deps correctly.
#
# SAFETY (this controller DELETES pods cluster-wide):
#   1. GATE   — never act unless the Kyverno admission controller has >=1 ready
#               replica (else we'd loop-recreate un-injected pods). Any failure
#               to determine readiness is treated as "not ready" -> skip.
#   2. FLAG   — a pod is a candidate only if it DECLARES the annotation AND has NO
#               initContainer whose name starts with "wait-for-" (missed injection).
#   3. FILTER — skip unless owned (ownerReferences; never delete bare pods), not
#               already terminating, older than GRACE_SECONDS, phase Running/Pending.
#   4. SCOPE  — skip namespaces Kyverno itself excludes from admission
#               (SKIP_NAMESPACES; kube-system/kube-public/kube-node-lease/kyverno):
#               pods there can NEVER be injected, so deleting them loops forever.
#   5. CAP    — delete at most MAX_RESTARTS_PER_RUN per run; log + leave the rest.
#   6. DRY_RUN — log the delete it WOULD do without deleting.
#
# ROLLOUT: reconcile_dry_run defaulted to TRUE while the job was observed, and
# is now FALSE — armed, 2026-09-03, bead code-avx0. Both preconditions were met
# before arming:
#   * `system:serviceaccount:kyverno:post-boot-reconcile` is in the K8sMassDelete
#     exclusion regex (stacks/monitoring/modules/monitoring/loki.tf), so a
#     >5-delete cold-boot recovery run does not trip that critical alert.
#   * arming is a no-op in steady state. Over 30 days the pushed metrics report
#     max(post_boot_reconcile_missed_found) = 0 and
#     max(post_boot_reconcile_restarted) = 0, so the job has never found a
#     candidate to delete. min(post_boot_reconcile_kyverno_ready) = 0 over the
#     same window, meaning the readiness gate DID see Kyverno down and skipped
#     rather than acting, and min(post_boot_reconcile_success) = 1, so every run
#     completed. The metrics are the check to repeat here: `homelab logs query`
#     truncates at --limit long before it covers 30 days.
#
# Structure mirrors stacks/nvidia/modules/nvidia/gpu_memory_budget.tf. Pure-stdlib
# Python on stock python:3.12-alpine (no pip/apk at runtime). The in-cluster
# apiserver is reached via the mounted SA token + CA bundle; this pod runs in the
# `kyverno` namespace where cluster DNS works, so the default target is
# https://kubernetes.default.svc.
#
# NOTE (verified live 2026-07-19): the Pushgateway Service is
# `prometheus-prometheus-pushgateway.monitoring` (ClusterIP). The name
# `prometheus-pushgateway.monitoring.svc.cluster.local` is NXDOMAIN — do not use it.
# =============================================================================

variable "reconcile_grace_seconds" {
  type        = number
  default     = 300
  description = "A missed-injection pod is only eligible for deletion once it is older than this (now - creationTimestamp), so a just-created pod mid-startup is left alone."
}

variable "reconcile_max_restarts_per_run" {
  type        = number
  default     = 15
  description = "Max pods deleted per run; the rest are logged and left for the next run. NOTE: K8sMassDelete fires at >5 pod deletes/60s by one user; the SA is added to its exclusion regex in stacks/monitoring/.../loki.tf so a legit cold-boot recovery run does not trip it."
}

variable "reconcile_dry_run" {
  type        = bool
  default     = false
  description = "Armed 2026-09-03 (bead code-avx0): the job deletes wedged missed-injection pods so their controller recreates them with the initContainer injected. Set true to return it to observe-only, where it logs the delete it WOULD do and deletes nothing."
}

variable "reconcile_skip_namespaces" {
  type        = string
  default     = "kube-system,kube-public,kube-node-lease,kyverno"
  description = "Comma-separated namespaces excluded from deletion. Defaults to exactly the namespaces Kyverno excludes from admission (resourceFilters + webhook namespaceSelector) — pods there can never be injected, so deleting them would loop forever."
}

resource "kubernetes_service_account" "post_boot_reconcile" {
  metadata {
    name      = "post-boot-reconcile"
    namespace = kubernetes_namespace.kyverno.metadata[0].name
  }
}

resource "kubernetes_cluster_role" "post_boot_reconcile" {
  metadata { name = "post-boot-reconcile" }
  # Readiness gate — GET the Kyverno admission-controller Deployment.
  rule {
    api_groups = ["apps"]
    resources  = ["deployments"]
    verbs      = ["get"]
  }
  # List candidates cluster-wide + delete the wedged ones (the recycle). The
  # script only ever deletes an owned, aged, Running/Pending pod that declared
  # dependency.kyverno.io/wait-for yet has no wait-for-* initContainer, and only
  # while Kyverno is healthy.
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["list", "delete"]
  }
  # The priority-class check (added 2026-10-02) needs each namespace's tier
  # label to know which pods SHOULD have been injected.
  rule {
    api_groups = [""]
    resources  = ["namespaces"]
    verbs      = ["list"]
  }
  # Guard: never recycle a pod into a namespace with a quota but no LimitRange.
  rule {
    api_groups = [""]
    resources  = ["resourcequotas", "limitranges"]
    verbs      = ["list"]
  }
}

# Loop guard for the priority-class check: owners already recycled in the last
# 24h, so a pod Kyverno keeps failing to inject is reported, not deleted every
# 10 minutes. Namespaced and limited to configmaps in kyverno.
resource "kubernetes_role" "post_boot_reconcile_state" {
  metadata {
    name      = "post-boot-reconcile-state"
    namespace = kubernetes_namespace.kyverno.metadata[0].name
  }
  rule {
    api_groups     = [""]
    resources      = ["configmaps"]
    resource_names = ["post-boot-reconcile-state"]
    verbs          = ["get", "update"]
  }
  rule {
    api_groups = [""]
    resources  = ["configmaps"]
    verbs      = ["create"]
  }
}

# Injection probe (2026-12-26): the job dry-run-creates one pod in this covered
# namespace to check that Kyverno is mutating before it recycles anything. The
# script only ever sends dryRun=All, and the grant is limited to this namespace.
variable "reconcile_probe_namespace" {
  type        = string
  default     = "monitoring"
  description = "Namespace with a LimitRange that inject-priority-class-from-restart-group covers, where the injection probe dry-run-creates a pod."
}

resource "kubernetes_role" "post_boot_reconcile_probe" {
  metadata {
    name      = "post-boot-reconcile-probe"
    namespace = var.reconcile_probe_namespace
  }
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["create"]
  }
}

resource "kubernetes_role_binding" "post_boot_reconcile_probe" {
  metadata {
    name      = "post-boot-reconcile-probe"
    namespace = var.reconcile_probe_namespace
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.post_boot_reconcile_probe.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.post_boot_reconcile.metadata[0].name
    namespace = kubernetes_namespace.kyverno.metadata[0].name
  }
}

resource "kubernetes_role_binding" "post_boot_reconcile_state" {
  metadata {
    name      = "post-boot-reconcile-state"
    namespace = kubernetes_namespace.kyverno.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.post_boot_reconcile_state.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.post_boot_reconcile.metadata[0].name
    namespace = kubernetes_namespace.kyverno.metadata[0].name
  }
}

resource "kubernetes_cluster_role_binding" "post_boot_reconcile" {
  metadata { name = "post-boot-reconcile" }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.post_boot_reconcile.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.post_boot_reconcile.metadata[0].name
    namespace = kubernetes_namespace.kyverno.metadata[0].name
  }
}

resource "kubernetes_config_map" "post_boot_reconcile_script" {
  metadata {
    name      = "post-boot-reconcile-script"
    namespace = kubernetes_namespace.kyverno.metadata[0].name
  }
  data = {
    "reconcile.py" = <<-EOT
#!/usr/bin/env python3
"""post-boot-reconcile — restart pods that MISSED a Kyverno CREATE-time mutation.

Two checks, same safety gates:

1. dependency-init: `inject-dependency-init-containers` is CREATE-only +
   failurePolicy=Ignore, so a pod created while the Kyverno webhook is down
   starts WITHOUT its wait-for-<host> initContainer and wedges.
2. priority class (added 2026-10-02): `inject-priority-class-from-restart-group` is the
   same shape, so a pod created during a Kyverno restart runs with NO priority
   class and is preemptible by any other pod. Seen live: loki-0 was preempted
   during a kured reboot, vault-1 ran without tier-0-core, and wt-tracker was
   created in the very second a Kyverno pod was shutting down.

Run every 10 min, it deletes such pods ONLY once Kyverno is healthy so their
controller recreates them and the now-up webhook mutates them. "Healthy" means
a ready admission-controller AND a dryRun=All pod in PROBE_NAMESPACE coming
back with a priority class: ready replicas alone did not prove the webhook was
mutating on 2026-12-26. For the priority
check a ConfigMap remembers which owners were recycled in the last 24h, so a
pod Kyverno keeps failing to inject is reported as stuck, never deleted in a
loop. Pure stdlib.
"""
import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone

APISERVER = os.environ.get("APISERVER", "https://kubernetes.default.svc")
KYVERNO_NAMESPACE = os.environ.get("KYVERNO_NAMESPACE", "kyverno")
KYVERNO_DEPLOYMENT = os.environ.get("KYVERNO_DEPLOYMENT", "kyverno-admission-controller")
GRACE_SECONDS = int(os.environ.get("GRACE_SECONDS", "300"))
MAX_RESTARTS_PER_RUN = int(os.environ.get("MAX_RESTARTS_PER_RUN", "15"))
DRY_RUN = os.environ.get("DRY_RUN", "false").lower() == "true"
SKIP_NAMESPACES = {
    ns.strip()
    for ns in os.environ.get(
        "SKIP_NAMESPACES", "kube-system,kube-public,kube-node-lease,kyverno"
    ).split(",")
    if ns.strip()
}
PUSHGATEWAY_URL = os.environ.get(
    "PUSHGATEWAY_URL", "http://prometheus-prometheus-pushgateway.monitoring:9091"
)
PUSH_JOB = os.environ.get("PUSH_JOB", "post-boot-reconcile")
WAIT_FOR_ANNOTATION = "dependency.kyverno.io/wait-for"
# Namespaces inject-priority-class-from-restart-group excludes: pods there never get a
# class from Kyverno, so they are never priority candidates.
PRIORITY_EXCLUDED = {
    ns.strip()
    for ns in os.environ.get(
        "PRIORITY_EXCLUDED",
        "kube-system,metallb-system,kyverno,calico-system,calico-apiserver",
    ).split(",")
    if ns.strip()
}
STATE_CONFIGMAP = os.environ.get("STATE_CONFIGMAP", "post-boot-reconcile-state")
STATE_TTL_SECONDS = int(os.environ.get("STATE_TTL_SECONDS", "86400"))
# A covered namespace the injection probe dry-run-creates a pod in.
PROBE_NAMESPACE = os.environ.get("PROBE_NAMESPACE", "monitoring")

TOKEN_PATH = "/var/run/secrets/kubernetes.io/serviceaccount/token"
CA = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
_ctx = None


def api(method, path, body=None):
    # Token and TLS context are loaded on first use, so the pure functions
    # below can be imported and tested outside the cluster.
    global _ctx
    if _ctx is None:
        _ctx = ssl.create_default_context(cafile=CA)
    token = open(TOKEN_PATH).read().strip()
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(
        APISERVER + path,
        method=method,
        data=data,
        headers={"Authorization": "Bearer " + token, "Accept": "application/json",
                 "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, context=_ctx, timeout=30) as r:
        out = r.read().decode()
    return json.loads(out) if out else None


def kyverno_ready():
    """Return the admission-controller ready replica count. On any error return 0
    (fail-safe: we never delete when Kyverno's health is unknown)."""
    path = "/apis/apps/v1/namespaces/%s/deployments/%s" % (
        KYVERNO_NAMESPACE,
        KYVERNO_DEPLOYMENT,
    )
    try:
        dep = api("GET", path) or {}
    except Exception as e:  # noqa: BLE001
        print("WARN: could not read %s/%s: %s -> treating as NOT ready"
              % (KYVERNO_NAMESPACE, KYVERNO_DEPLOYMENT, e), flush=True)
        return 0
    return int((dep.get("status", {}) or {}).get("readyReplicas", 0) or 0)


def probe_pod():
    return {
        "apiVersion": "v1",
        "kind": "Pod",
        "metadata": {"generateName": "post-boot-reconcile-probe-",
                     "namespace": PROBE_NAMESPACE},
        "spec": {"containers": [{"name": "probe", "image": "busybox"}]},
    }


def injection_works():
    """True only when Kyverno actually mutates a new pod right now: a
    dryRun=All create in the covered PROBE_NAMESPACE must come back with a
    priorityClassName. Nothing is stored. Any error counts as not working
    (fail-safe: never recycle into a webhook that is not injecting)."""
    path = "/api/v1/namespaces/%s/pods?dryRun=All" % PROBE_NAMESPACE
    try:
        out = api("POST", path, probe_pod()) or {}
    except Exception as e:  # noqa: BLE001
        print("WARN: injection probe in %s failed: %s -> treating as NOT injecting"
              % (PROBE_NAMESPACE, e), flush=True)
        return False
    return bool((out.get("spec", {}) or {}).get("priorityClassName"))


def list_pods():
    """Paginated list of non-terminal pods cluster-wide (Succeeded/Failed dropped
    server-side — they are never wedged and this bounds memory)."""
    items = []
    cont = ""
    fs = urllib.parse.quote("status.phase!=Succeeded,status.phase!=Failed")
    while True:
        path = "/api/v1/pods?limit=500&fieldSelector=" + fs
        if cont:
            path += "&continue=" + urllib.parse.quote(cont)
        page = api("GET", path) or {}
        items.extend(page.get("items", []))
        cont = (page.get("metadata", {}) or {}).get("continue", "")
        if not cont:
            break
    return items


def age_seconds(pod):
    ts = (pod.get("metadata", {}) or {}).get("creationTimestamp")
    if not ts:
        return 0.0
    created = datetime.fromisoformat(ts.replace("Z", "+00:00"))
    return (datetime.now(timezone.utc) - created).total_seconds()


def missed_injection(pod):
    ann = ((pod.get("metadata", {}) or {}).get("annotations") or {}).get(
        WAIT_FOR_ANNOTATION, ""
    )
    if not ann.strip():
        return False
    inits = (pod.get("spec", {}) or {}).get("initContainers") or []
    return not any((c.get("name") or "").startswith("wait-for-") for c in inits)


def covered_namespaces(namespaces):
    """The namespaces inject-priority-class-from-restart-group covers: every
    namespace it does not exclude. Since 2026-12-27 the class comes from the
    restart-group label, and a namespace without one counts as group 1, so
    every covered namespace gets a class."""
    out = set()
    for ns in namespaces:
        name = (ns.get("metadata", {}) or {}).get("name", "")
        if name and name not in PRIORITY_EXCLUDED:
            out.add(name)
    return out


def missed_priority(pod, covered):
    """True when Kyverno should have given this pod a priority class and did not:
    the policy covers its namespace and the pod has no priorityClassName at all."""
    md = pod.get("metadata", {}) or {}
    ns = md.get("namespace", "")
    if ns not in covered:
        return False
    return not (pod.get("spec", {}) or {}).get("priorityClassName")


def quota_without_limitrange(quotas, limitranges):
    """Namespaces with a ResourceQuota but no LimitRange. A replacement pod
    there is rejected unless every container declares its own requests and
    limits, so recycling a pod can take its workload down. Happened
    2026-10-02: newly tier-labelled local-path-storage and tigera-operator got
    their quota ~25 minutes before their LimitRange, and the recycled
    provisioner and Calico operator could not be recreated in between."""
    q = {((x.get("metadata") or {}).get("namespace", "")) for x in quotas}
    lr = {((x.get("metadata") or {}).get("namespace", "")) for x in limitranges}
    return q - lr


def owner_uid(pod):
    refs = (pod.get("metadata", {}) or {}).get("ownerReferences") or []
    return refs[0].get("uid", "") if refs else ""


def prune_state(state, now):
    """Drop owners recycled longer ago than STATE_TTL_SECONDS."""
    return {uid: ts for uid, ts in state.items() if now - ts < STATE_TTL_SECONDS}


def load_state():
    path = "/api/v1/namespaces/%s/configmaps/%s" % (KYVERNO_NAMESPACE, STATE_CONFIGMAP)
    try:
        cm = api("GET", path) or {}
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return {}, False
        raise
    raw = ((cm.get("data") or {}).get("priority_recycled")) or "{}"
    try:
        return {k: float(v) for k, v in json.loads(raw).items()}, True
    except ValueError:
        return {}, True


def save_state(state, exists):
    body = {
        "apiVersion": "v1",
        "kind": "ConfigMap",
        "metadata": {"name": STATE_CONFIGMAP, "namespace": KYVERNO_NAMESPACE},
        "data": {"priority_recycled": json.dumps(state, sort_keys=True)},
    }
    if exists:
        api("PUT", "/api/v1/namespaces/%s/configmaps/%s"
            % (KYVERNO_NAMESPACE, STATE_CONFIGMAP), body)
    else:
        api("POST", "/api/v1/namespaces/%s/configmaps" % KYVERNO_NAMESPACE, body)


def is_safe(pod):
    md = pod.get("metadata", {}) or {}
    if not md.get("ownerReferences"):
        return False, "no ownerReferences (bare pod)"
    if md.get("deletionTimestamp"):
        return False, "already terminating"
    if age_seconds(pod) <= GRACE_SECONDS:
        return False, "younger than grace (%ds)" % GRACE_SECONDS
    phase = (pod.get("status", {}) or {}).get("phase")
    if phase not in ("Running", "Pending"):
        return False, "phase=%s" % phase
    return True, "ok"


def push_metrics(restarted, found, ready, capped, success,
                 prio_found=0, prio_restarted=0, prio_stuck=0):
    lines = [
        "# TYPE post_boot_reconcile_priority_missing_found gauge",
        "post_boot_reconcile_priority_missing_found %d" % prio_found,
        "# TYPE post_boot_reconcile_priority_restarted gauge",
        "post_boot_reconcile_priority_restarted %d" % prio_restarted,
        "# TYPE post_boot_reconcile_priority_stuck gauge",
        "post_boot_reconcile_priority_stuck %d" % prio_stuck,
        "# TYPE post_boot_reconcile_restarted gauge",
        "post_boot_reconcile_restarted %d" % restarted,
        "# TYPE post_boot_reconcile_missed_found gauge",
        "post_boot_reconcile_missed_found %d" % found,
        "# TYPE post_boot_reconcile_kyverno_ready gauge",
        "post_boot_reconcile_kyverno_ready %d" % ready,
        "# TYPE post_boot_reconcile_capped gauge",
        "post_boot_reconcile_capped %d" % capped,
        "# TYPE post_boot_reconcile_success gauge",
        "post_boot_reconcile_success %d" % success,
        "# TYPE post_boot_reconcile_last_run_timestamp gauge",
        "post_boot_reconcile_last_run_timestamp %d" % int(time.time()),
    ]
    payload = ("\n".join(lines) + "\n").encode()
    url = "%s/metrics/job/%s" % (PUSHGATEWAY_URL, PUSH_JOB)
    req = urllib.request.Request(
        url, data=payload, method="PUT", headers={"Content-Type": "text/plain"}
    )
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            r.read()
        print("pushed metrics restarted=%d found=%d ready=%d capped=%d success=%d"
              % (restarted, found, ready, capped, success), flush=True)
    except Exception as e:  # noqa: BLE001
        print("WARN: pushgateway PUT failed: %s" % e, flush=True)


def main():
    ready = kyverno_ready()
    if ready < 1:
        print("kyverno not ready (readyReplicas=%d), skipping" % ready, flush=True)
        push_metrics(restarted=0, found=0, ready=0, capped=0, success=1)
        return
    if not injection_works():
        # Ready replicas but no mutation: the state on 2026-12-26 01:00-02:00
        # UTC. A recycle now only recreates the pod unmutated and burns the
        # owner's one try under the loop guard. ready=0 so the gauge says
        # the job is waiting on Kyverno.
        print("kyverno ready (readyReplicas=%d) but a dry-run pod in %s got no "
              "priority class: webhook not injecting yet, skipping"
              % (ready, PROBE_NAMESPACE), flush=True)
        push_metrics(restarted=0, found=0, ready=0, capped=0, success=1)
        return
    pods = list_pods()
    candidates = []
    found = 0
    for pod in pods:
        md = pod.get("metadata", {}) or {}
        ns, name = md.get("namespace", ""), md.get("name", "")
        if not missed_injection(pod):
            continue
        found += 1
        if ns in SKIP_NAMESPACES:
            print("SKIP %s/%s: namespace excluded from Kyverno admission "
                  "(injection can never happen here)" % (ns, name), flush=True)
            continue
        ok, reason = is_safe(pod)
        if not ok:
            print("SKIP %s/%s: %s" % (ns, name, reason), flush=True)
            continue
        candidates.append((ns, name))
    capped = 1 if len(candidates) > MAX_RESTARTS_PER_RUN else 0
    print("missed-injection found=%d delete-eligible=%d cap=%d%s"
          % (found, len(candidates), MAX_RESTARTS_PER_RUN,
             " [DRY_RUN]" if DRY_RUN else ""), flush=True)
    if capped:
        print("CAP: %d eligible > %d; deleting %d this run, leaving %d for next run"
              % (len(candidates), MAX_RESTARTS_PER_RUN, MAX_RESTARTS_PER_RUN,
                 len(candidates) - MAX_RESTARTS_PER_RUN), flush=True)
    restarted = 0
    for ns, name in candidates[:MAX_RESTARTS_PER_RUN]:
        if DRY_RUN:
            print("WOULD delete %s/%s (missed wait-for injection)" % (ns, name),
                  flush=True)
            continue
        try:
            api("DELETE", "/api/v1/namespaces/%s/pods/%s" % (ns, name))
            restarted += 1
            print("deleted %s/%s (missed wait-for injection; controller recreates "
                  "with initContainer)" % (ns, name), flush=True)
        except urllib.error.HTTPError as e:
            if e.code == 404:
                print("SKIP %s/%s: already gone (404)" % (ns, name), flush=True)
            else:
                print("ERROR deleting %s/%s: %s" % (ns, name, e), flush=True)
        except Exception as e:  # noqa: BLE001
            print("ERROR deleting %s/%s: %s" % (ns, name, e), flush=True)

    prio_found, prio_restarted, prio_stuck = priority_pass(
        pods, budget=max(0, MAX_RESTARTS_PER_RUN - min(len(candidates), MAX_RESTARTS_PER_RUN)))
    push_metrics(restarted=restarted, found=found, ready=1, capped=capped, success=1,
                 prio_found=prio_found, prio_restarted=prio_restarted,
                 prio_stuck=prio_stuck)


def select_priority_candidates(pods, covered, state, now, unsafe_namespaces=frozenset()):
    """Split missed-priority pods into (delete candidates, stuck, found count).
    A pod whose owner was already recycled within STATE_TTL_SECONDS is stuck:
    Kyverno failed it twice, so deleting again would only loop. Pods in
    unsafe_namespaces (quota but no LimitRange) are left alone."""
    candidates, stuck, found = [], [], 0
    for pod in pods:
        if not missed_priority(pod, covered):
            continue
        found += 1
        md = pod.get("metadata", {}) or {}
        ns, name = md.get("namespace", ""), md.get("name", "")
        if ns in unsafe_namespaces:
            print("SKIP %s/%s: namespace has a ResourceQuota but no LimitRange, a "
                  "replacement pod could be rejected" % (ns, name), flush=True)
            continue
        ok, reason = is_safe(pod)
        if not ok:
            print("SKIP %s/%s: %s" % (ns, name, reason), flush=True)
            continue
        uid = owner_uid(pod)
        if uid in state:
            stuck.append((ns, name))
            continue
        candidates.append((ns, name, uid))
    return candidates, stuck, found


def priority_pass(pods, budget):
    covered = covered_namespaces((api("GET", "/api/v1/namespaces") or {}).get("items", []))
    now = time.time()
    state, exists = load_state()
    state = prune_state(state, now)
    unsafe = quota_without_limitrange(
        (api("GET", "/api/v1/resourcequotas") or {}).get("items", []),
        (api("GET", "/api/v1/limitranges") or {}).get("items", []))
    candidates, stuck, found = select_priority_candidates(
        pods, covered, state, now, unsafe_namespaces=unsafe)
    for ns, name in stuck:
        print("STUCK %s/%s: still no priority class after a recycle in the last %ds; "
              "not deleting again" % (ns, name, STATE_TTL_SECONDS), flush=True)
    print("missing-priority found=%d delete-eligible=%d stuck=%d budget=%d%s"
          % (found, len(candidates), len(stuck), budget,
             " [DRY_RUN]" if DRY_RUN else ""), flush=True)
    restarted = 0
    for ns, name, uid in candidates[:budget]:
        if DRY_RUN:
            print("WOULD delete %s/%s (no priority class)" % (ns, name), flush=True)
            continue
        try:
            api("DELETE", "/api/v1/namespaces/%s/pods/%s" % (ns, name))
            restarted += 1
            state[uid] = now
            print("deleted %s/%s (no priority class; controller recreates it and "
                  "Kyverno injects one)" % (ns, name), flush=True)
        except urllib.error.HTTPError as e:
            if e.code == 404:
                print("SKIP %s/%s: already gone (404)" % (ns, name), flush=True)
            else:
                print("ERROR deleting %s/%s: %s" % (ns, name, e), flush=True)
        except Exception as e:  # noqa: BLE001
            print("ERROR deleting %s/%s: %s" % (ns, name, e), flush=True)
    if restarted or not exists:
        save_state(state, exists)
    return found, restarted, len(stuck)


if __name__ == "__main__":
    try:
        main()
    except Exception as e:  # noqa: BLE001
        print("FATAL: %s" % e, file=sys.stderr, flush=True)
        try:
            push_metrics(restarted=0, found=0, ready=0, capped=0, success=0)
        except Exception:  # noqa: BLE001
            pass
        sys.exit(1)
EOT
  }
}

resource "kubernetes_cron_job_v1" "post_boot_reconcile" {
  metadata {
    name      = "post-boot-reconcile"
    namespace = kubernetes_namespace.kyverno.metadata[0].name
    labels    = { app = "post-boot-reconcile" }
  }
  spec {
    schedule                      = "*/20 * * * *"
    concurrency_policy            = "Forbid"
    starting_deadline_seconds     = 300
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 5
    job_template {
      metadata { labels = { app = "post-boot-reconcile" } }
      spec {
        backoff_limit              = 1
        active_deadline_seconds    = 240
        ttl_seconds_after_finished = 300
        template {
          metadata { labels = { app = "post-boot-reconcile" } }
          spec {
            service_account_name = kubernetes_service_account.post_boot_reconcile.metadata[0].name
            restart_policy       = "OnFailure"
            container {
              name    = "reconcile"
              image   = "python:3.15-alpine"
              command = ["python3", "/scripts/reconcile.py"]
              env {
                name  = "GRACE_SECONDS"
                value = tostring(var.reconcile_grace_seconds)
              }
              env {
                name  = "MAX_RESTARTS_PER_RUN"
                value = tostring(var.reconcile_max_restarts_per_run)
              }
              env {
                name  = "DRY_RUN"
                value = tostring(var.reconcile_dry_run)
              }
              env {
                name  = "SKIP_NAMESPACES"
                value = var.reconcile_skip_namespaces
              }
              env {
                name  = "KYVERNO_NAMESPACE"
                value = kubernetes_namespace.kyverno.metadata[0].name
              }
              env {
                name  = "KYVERNO_DEPLOYMENT"
                value = "kyverno-admission-controller"
              }
              env {
                name  = "PROBE_NAMESPACE"
                value = var.reconcile_probe_namespace
              }
              env {
                # Verified live: the Service is prometheus-prometheus-pushgateway
                # (NOT prometheus-pushgateway, which is NXDOMAIN).
                name  = "PUSHGATEWAY_URL"
                value = "http://prometheus-prometheus-pushgateway.monitoring:9091"
              }
              volume_mount {
                name       = "script"
                mount_path = "/scripts"
                read_only  = true
              }
              resources {
                requests = { cpu = "10m", memory = "128Mi" }
                limits   = { memory = "256Mi" }
              }
            }
            volume {
              name = "script"
              config_map {
                name         = kubernetes_config_map.post_boot_reconcile_script.metadata[0].name
                default_mode = "0755"
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
  depends_on = [kubernetes_cluster_role_binding.post_boot_reconcile]
}
