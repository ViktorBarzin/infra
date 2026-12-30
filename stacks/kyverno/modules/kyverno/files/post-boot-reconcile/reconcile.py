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

It evicts such pods ONLY once Kyverno is healthy so their controller
recreates them and the now-up webhook mutates them. Eviction, not DELETE
(since 2026-12-30), so a PodDisruptionBudget limits how many replicas of a
service go at once; a pod its PDB blocks waits for the next pass. A pass
also takes at most one pod per owner, and none while another pod of that
owner is terminating or not Ready (owner_gate).

When it runs (2026-12-28; a CronJob every 20 minutes before, and Viktor asked
for jobs that run only when something relevant changed): `reconcile.py watch`
is a one-replica Deployment that watches the Kyverno admission-controller pods
and the nodes and starts an episode when one of them becomes Ready (a Kyverno
container restart, a new Kyverno pod, a node boot), and once at its own start.
Pods miss a mutation only while Kyverno is down, so its return is the event
that matters. An episode waits until Kyverno injects, runs a pass, and runs
another pass GRACE_SECONDS + 30 s later while any pod is still missing a
mutation (too young, capped, or just recycled), at most MAX_PASSES.
`reconcile.py` or `reconcile.py once` runs one pass, for a manual run. "Healthy" means
a ready admission-controller AND a dryRun=All pod in PROBE_NAMESPACE coming
back with a priority class: ready replicas alone did not prove the webhook was
mutating on 2026-12-26. For the priority
check a ConfigMap remembers which owners were recycled in the last 24h, so a
pod Kyverno keeps failing to inject is reported as stuck, never evicted in a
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
# creationTimestamp has whole-second precision and comes from the apiserver's
# clock, the recycle time from this pod's; a pod created up to this many
# seconds before the recorded recycle still counts as its replacement.
CLOCK_SLACK_SECONDS = 5
# A covered namespace the injection probe dry-run-creates a pod in.
PROBE_NAMESPACE = os.environ.get("PROBE_NAMESPACE", "monitoring")

TOKEN_PATH = "/var/run/secrets/kubernetes.io/serviceaccount/token"
CA = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
_ctx = None


def api(method, path, body=None):
    # Token and TLS context are loaded on first use, so the pure functions
    # below can be imported and tested outside the cluster.
    _tls()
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


def evict(ns, name):
    """Evict a pod through the Eviction API, so PodDisruptionBudgets hold.
    Returns "evicted", "gone" (404) or "blocked" (429: a PDB allows no
    disruption right now). A plain DELETE bypassed them: on the 2026-12-30
    cold-start test one pass deleted all three Technitium DNS pods at once
    (PDB technitium-dns minAvailable 2), DNS was down 04:10-04:13 UTC, and
    ha-sofia cached the NXDOMAIN for half an hour
    (HomeAssistantCriticalSensorsUnavailable). A blocked pod stays a
    candidate, and the episode's next pass tries it again."""
    body = {"apiVersion": "policy/v1", "kind": "Eviction",
            "metadata": {"name": name, "namespace": ns}}
    try:
        api("POST", "/api/v1/namespaces/%s/pods/%s/eviction" % (ns, name), body)
        return "evicted"
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return "gone"
        if e.code == 429:
            return "blocked"
        raise


def kyverno_ready():
    """Return the admission-controller ready replica count. On any error return 0
    (fail-safe: we never evict when Kyverno's health is unknown)."""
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


def created_at(pod):
    """The pod's creationTimestamp as a Unix time; +inf when it is missing,
    so a pod of unknown age counts as a replacement (the safe side)."""
    ts = (pod.get("metadata", {}) or {}).get("creationTimestamp")
    if not ts:
        return float("inf")
    return datetime.fromisoformat(ts.replace("Z", "+00:00")).timestamp()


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
    """The uid of the pod's controller (the ownerRef with controller: true:
    ReplicaSet, StatefulSet, DaemonSet, a CNPG Cluster), else its first ref."""
    refs = (pod.get("metadata", {}) or {}).get("ownerReferences") or []
    for ref in refs:
        if ref.get("controller"):
            return ref.get("uid", "")
    return refs[0].get("uid", "") if refs else ""


def ready_node_names(nodes):
    """Names of the nodes whose Ready condition is True."""
    return {(n.get("metadata") or {}).get("name", "") for n in nodes if is_ready(n)}


def owner_index(pods, ready_nodes=None):
    """Owner uid -> its pods, from the one pod list a pass already holds: the
    siblings owner_gate weighs. With ready_nodes, a pod bound to any other
    node is left out. A node that is down keeps its pods Ready=False (a
    DaemonSet's) or terminating (a Deployment's, after the unreachable
    toleration) for as long as it is out; that is the node's outage, not churn
    a recycle adds, and counting it would hold every other pod of the owner
    back until the node returns. An unscheduled pod still counts."""
    out = {}
    for pod in pods:
        node = (pod.get("spec") or {}).get("nodeName")
        if ready_nodes is not None and node and node not in ready_nodes:
            continue
        uid = owner_uid(pod)
        if uid:
            out.setdefault(uid, []).append(pod)
    return out


def _key(pod):
    md = pod.get("metadata", {}) or {}
    return md.get("namespace", ""), md.get("name", "")


def owner_gate(pod, by_owner, taken, covered):
    """(ok, reason): may this pass evict `pod`? One pod per owner per pass,
    and none while a sibling is terminating or not Ready, so a recycle never
    takes more of a service down than its own churn already has (2026-12-30
    cold-start test: one pass deleted all three Technitium pods). Siblings on
    a node that is not Ready are not in by_owner (owner_index). A not-Ready
    sibling that itself misses a mutation does not hold the owner back: when
    every replica started without its wait-for init and wedged, a strict
    "the others are Ready" rule would never recycle any of them. The pod
    itself may be not Ready; that is the wedged case."""
    uid = owner_uid(pod)
    if uid in taken:
        return False, "another pod of its owner was recycled this pass"
    for sib in by_owner.get(uid, ()):
        if _key(sib) == _key(pod):
            continue
        if (sib.get("metadata", {}) or {}).get("deletionTimestamp"):
            return False, "sibling %s/%s is terminating" % _key(sib)
        if not is_ready(sib) and not (missed_injection(sib)
                                      or missed_priority(sib, covered)):
            return False, "sibling %s/%s is not Ready" % _key(sib)
    return True, "ok"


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


def kyverno_injecting():
    """True when the admission controller is ready AND mutates a new pod."""
    ready = kyverno_ready()
    if ready < 1:
        print("kyverno not ready (readyReplicas=%d), skipping" % ready, flush=True)
        return False
    if not injection_works():
        # Ready replicas but no mutation: the state on 2026-12-26 01:00-02:00
        # UTC. A recycle now only recreates the pod unmutated and burns the
        # owner's one try under the loop guard.
        print("kyverno ready (readyReplicas=%d) but a dry-run pod in %s got no "
              "priority class: webhook not injecting yet, skipping"
              % (ready, PROBE_NAMESPACE), flush=True)
        return False
    return True


def main():
    """One pass, for a manual run (`reconcile.py once`)."""
    if not kyverno_injecting():
        # ready=0 so the gauge says the job is waiting on Kyverno.
        push_metrics(restarted=0, found=0, ready=0, capped=0, success=1)
        return
    run_pass()


def select_dependency_candidates(pods, covered, by_owner, taken):
    """Split missed-injection pods into (evict candidates, found count). A pod
    the owner gate refuses is logged DEFER and still counts in found, so the
    episode passes again."""
    candidates, found, chosen = [], 0, set(taken)
    for pod in pods:
        if not missed_injection(pod):
            continue
        found += 1
        ns, name = _key(pod)
        if ns in SKIP_NAMESPACES:
            print("SKIP %s/%s: namespace excluded from Kyverno admission "
                  "(injection can never happen here)" % (ns, name), flush=True)
            continue
        ok, reason = is_safe(pod)
        if not ok:
            print("SKIP %s/%s: %s" % (ns, name, reason), flush=True)
            continue
        ok, reason = owner_gate(pod, by_owner, chosen, covered)
        if not ok:
            print("DEFER %s/%s: %s" % (ns, name, reason), flush=True)
            continue
        uid = owner_uid(pod)
        chosen.add(uid)
        candidates.append((ns, name, uid))
    return candidates, found


def run_pass():
    """One pass with Kyverno injecting. Returns how many pods are still missing
    a mutation and could be recycled later (found minus the stuck ones), so
    the caller knows whether to look again. `taken` holds the owners this
    pass already evicted from (or was refused or found gone), shared by both
    checks: one pod per owner per pass, and a pod missing both mutations is
    evicted once."""
    pods = list_pods()
    covered = covered_namespaces((api("GET", "/api/v1/namespaces") or {}).get("items", []))
    by_owner = owner_index(pods, ready_node_names(
        (api("GET", "/api/v1/nodes") or {}).get("items", [])))
    taken = set()
    candidates, found = select_dependency_candidates(pods, covered, by_owner, taken)
    capped = 1 if len(candidates) > MAX_RESTARTS_PER_RUN else 0
    print("missed-injection found=%d evict-eligible=%d cap=%d%s"
          % (found, len(candidates), MAX_RESTARTS_PER_RUN,
             " [DRY_RUN]" if DRY_RUN else ""), flush=True)
    if capped:
        print("CAP: %d eligible > %d; evicting %d this run, leaving %d for next run"
              % (len(candidates), MAX_RESTARTS_PER_RUN, MAX_RESTARTS_PER_RUN,
                 len(candidates) - MAX_RESTARTS_PER_RUN), flush=True)
    restarted = 0
    for ns, name, uid in candidates[:MAX_RESTARTS_PER_RUN]:
        if DRY_RUN:
            print("WOULD evict %s/%s (missed wait-for injection)" % (ns, name),
                  flush=True)
            continue
        # Taken before the call: after a 429 the owner's other pods would get
        # the same refusal, and after an error the pod may be gone already.
        taken.add(uid)
        try:
            result = evict(ns, name)
        except Exception as e:  # noqa: BLE001
            print("ERROR evicting %s/%s: %s" % (ns, name, e), flush=True)
            continue
        if result == "evicted":
            restarted += 1
            print("evicted %s/%s (missed wait-for injection; controller recreates "
                  "with initContainer)" % (ns, name), flush=True)
        elif result == "gone":
            print("SKIP %s/%s: already gone (404)" % (ns, name), flush=True)
        else:
            print("WAIT %s/%s: its PodDisruptionBudget allows no disruption now; "
                  "next pass" % (ns, name), flush=True)

    prio_found, prio_restarted, prio_stuck = priority_pass(
        pods, covered, by_owner, taken,
        budget=max(0, MAX_RESTARTS_PER_RUN - min(len(candidates), MAX_RESTARTS_PER_RUN)))
    push_metrics(restarted=restarted, found=found, ready=1, capped=capped, success=1,
                 prio_found=prio_found, prio_restarted=prio_restarted,
                 prio_stuck=prio_stuck)
    return found + prio_found - prio_stuck


# --- when it runs: an episode per trigger, triggers from two watches ----------

INJECT_WAIT_SECONDS = int(os.environ.get("INJECT_WAIT_SECONDS", "1800"))
MAX_PASSES = int(os.environ.get("MAX_PASSES", "8"))
# A watch request ends after this, and the list that follows catches any
# Ready edge the watch missed.
WATCH_SECONDS = int(os.environ.get("WATCH_SECONDS", "300"))


def episode(injecting=None, run_pass=None, sleep=time.sleep, now=time.time,
            grace=None, inject_wait=None, max_passes=None):
    """Wait until Kyverno injects (up to inject_wait), then pass until no pod
    is missing a mutation, a grace apart, at most max_passes."""
    injecting = injecting or kyverno_injecting
    run_pass = run_pass or globals()["run_pass"]
    grace = GRACE_SECONDS if grace is None else grace
    inject_wait = INJECT_WAIT_SECONDS if inject_wait is None else inject_wait
    max_passes = MAX_PASSES if max_passes is None else max_passes
    passes = 0
    while passes < max_passes:
        deadline = now() + inject_wait
        while not injecting():
            if now() >= deadline:
                print("kyverno did not inject for %ds; episode ends, the next "
                      "Ready edge starts another" % inject_wait, flush=True)
                push_metrics(restarted=0, found=0, ready=0, capped=0, success=1)
                return
            sleep(15)
        remaining = run_pass()
        passes += 1
        if remaining <= 0:
            return
        if passes < max_passes:
            print("%d pod(s) still missing a mutation; next pass in %ds"
                  % (remaining, grace + 30), flush=True)
            sleep(grace + 30)


def safe_episode():
    """An episode whose failure is logged and pushed (success=0) instead of
    ending the watcher; the next Ready edge starts another."""
    try:
        episode()
    except Exception as e:  # noqa: BLE001
        print("ERROR: episode failed: %s" % e, flush=True)
        try:
            push_metrics(restarted=0, found=0, ready=0, capped=0, success=0)
        except Exception:  # noqa: BLE001
            pass


def is_ready(obj):
    for c in ((obj.get("status") or {}).get("conditions") or []):
        if c.get("type") == "Ready":
            return c.get("status") == "True"
    return False


class ReadyTracker:
    """Ready state per object name; reports a not-ready (or unseen) to ready edge."""

    def __init__(self):
        self.state = None

    def relist(self, items):
        """A full list. True when an object became ready since the last list
        (an edge the watch missed); never on the first list."""
        new = {(o.get("metadata") or {}).get("name", ""): is_ready(o) for o in items}
        old, self.state = self.state, new
        if old is None:
            return False
        return any(r and old.get(n) is not True for n, r in new.items())

    def event(self, kind, obj):
        name = (obj.get("metadata") or {}).get("name", "")
        if self.state is None:
            self.state = {}
        if kind == "DELETED":
            self.state.pop(name, None)
            return False
        ready = is_ready(obj)
        was = self.state.get(name)
        self.state[name] = ready
        return ready and was is not True


def watch_forever(label, path, trigger, alive):
    """List, then watch for WATCH_SECONDS, again and again; call trigger(why)
    on each Ready edge. A failure waits 10 s and lists again."""
    tracker = ReadyTracker()
    while True:
        try:
            doc = api("GET", path) or {}
            if tracker.relist(doc.get("items") or []):
                trigger("%s became Ready (seen on a list)" % label)
            rv = (doc.get("metadata") or {}).get("resourceVersion", "")
            sep = "&" if "?" in path else "?"
            req = urllib.request.Request(
                APISERVER + path + sep + "watch=1&allowWatchBookmarks=false&timeoutSeconds=%d&resourceVersion=%s"
                % (WATCH_SECONDS, urllib.parse.quote(rv)),
                headers={"Authorization": "Bearer " + open(TOKEN_PATH).read().strip()})
            with urllib.request.urlopen(req, context=_tls(), timeout=WATCH_SECONDS + 60) as r:
                for line in r:
                    ev = json.loads(line)
                    if ev.get("type") == "ERROR":
                        break
                    obj = ev.get("object") or {}
                    if tracker.event(ev.get("type"), obj):
                        trigger("%s %s became Ready" % (label, (obj.get("metadata") or {}).get("name", "")))
            alive()
        except Exception as e:  # noqa: BLE001
            print("WARN: %s watch: %s; listing again in 10s" % (label, e), flush=True)
            time.sleep(10)


def _tls():
    global _ctx
    if _ctx is None:
        _ctx = ssl.create_default_context(cafile=CA)
    return _ctx


def watch_main():
    import threading
    wake = threading.Event()
    reasons = []
    beats = {}

    def trigger(why):
        print("trigger: " + why, flush=True)
        reasons.append(why)
        wake.set()

    watches = {
        "kyverno admission controller": "/api/v1/namespaces/%s/pods?labelSelector=%s" % (
            KYVERNO_NAMESPACE, urllib.parse.quote("app.kubernetes.io/component=admission-controller")),
        "node": "/api/v1/nodes",
    }
    for label, path in watches.items():
        beats[label] = time.time()
        threading.Thread(target=watch_forever, daemon=True,
                         args=(label, path, trigger, lambda label=label: beats.__setitem__(label, time.time()))).start()

    print("start: one episode, then one per Ready edge", flush=True)
    safe_episode()
    while True:
        if wake.wait(timeout=60):
            wake.clear()
            print("episode for: %s" % "; ".join(reasons), flush=True)
            del reasons[:]
            safe_episode()
        # A watch that has not finished a cycle in 3 of its timeouts is stuck:
        # exit, and the container restart starts it again (and runs an episode).
        stale = [k for k, t in beats.items() if time.time() - t > 3 * (WATCH_SECONDS + 60)]
        if stale:
            print("FATAL: watch stuck: %s" % ", ".join(stale), flush=True)
            sys.exit(1)


def select_priority_candidates(pods, covered, state, now, *, by_owner, taken,
                               unsafe_namespaces=frozenset()):
    """Split missed-priority pods into (evict candidates, stuck, found count).
    A pod is stuck when its owner was recycled within STATE_TTL_SECONDS AND
    the pod was created after that recycle: it is the replacement, Kyverno
    failed it twice, so recycling again would only loop. A sibling created
    before the recycle was never recycled and stays a candidate (since
    2026-12-30). Before, the guard keyed on the owner alone: after the
    2026-12-30 cold-start test the per-run cap stopped a pass part-way
    through the node-exporter and kured DaemonSets and the cloudflared and
    lean-proxy ReplicaSets, and the next pass marked their 7 untouched
    siblings STUCK for 24 h (PodWithoutPriorityClass). Pods in
    unsafe_namespaces (quota but no LimitRange) are left alone. The owner
    gate runs after the loop guard, so a replacement is still reported stuck;
    a pod it refuses is logged DEFER, counts in found and is tried next pass."""
    candidates, stuck, found, chosen = [], [], 0, set(taken)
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
        if uid in state and created_at(pod) >= state[uid] - CLOCK_SLACK_SECONDS:
            stuck.append((ns, name))
            continue
        ok, reason = owner_gate(pod, by_owner, chosen, covered)
        if not ok:
            print("DEFER %s/%s: %s" % (ns, name, reason), flush=True)
            continue
        chosen.add(uid)
        candidates.append((ns, name, uid))
    return candidates, stuck, found


def priority_pass(pods, covered, by_owner, taken, budget):
    now = time.time()
    state, exists = load_state()
    state = prune_state(state, now)
    unsafe = quota_without_limitrange(
        (api("GET", "/api/v1/resourcequotas") or {}).get("items", []),
        (api("GET", "/api/v1/limitranges") or {}).get("items", []))
    candidates, stuck, found = select_priority_candidates(
        pods, covered, state, now, by_owner=by_owner, taken=taken,
        unsafe_namespaces=unsafe)
    for ns, name in stuck:
        print("STUCK %s/%s: still no priority class after a recycle in the last %ds; "
              "not evicting again" % (ns, name, STATE_TTL_SECONDS), flush=True)
    print("missing-priority found=%d evict-eligible=%d stuck=%d budget=%d%s"
          % (found, len(candidates), len(stuck), budget,
             " [DRY_RUN]" if DRY_RUN else ""), flush=True)
    restarted = 0
    for ns, name, uid in candidates[:budget]:
        if DRY_RUN:
            print("WOULD evict %s/%s (no priority class)" % (ns, name), flush=True)
            continue
        taken.add(uid)  # before the call, as in run_pass
        try:
            result = evict(ns, name)
        except Exception as e:  # noqa: BLE001
            print("ERROR evicting %s/%s: %s" % (ns, name, e), flush=True)
            continue
        if result == "evicted":
            restarted += 1
            state[uid] = now
            print("evicted %s/%s (no priority class; controller recreates it and "
                  "Kyverno injects one)" % (ns, name), flush=True)
        elif result == "gone":
            print("SKIP %s/%s: already gone (404)" % (ns, name), flush=True)
        else:
            # Not recorded in the loop guard: it was not recycled.
            print("WAIT %s/%s: its PodDisruptionBudget allows no disruption now; "
                  "next pass" % (ns, name), flush=True)
    if restarted or not exists:
        save_state(state, exists)
    return found, restarted, len(stuck)


if __name__ == "__main__":
    if sys.argv[1:] == ["watch"]:
        watch_main()
    try:
        main()
    except Exception as e:  # noqa: BLE001
        print("FATAL: %s" % e, file=sys.stderr, flush=True)
        try:
            push_metrics(restarted=0, found=0, ready=0, capped=0, success=0)
        except Exception:  # noqa: BLE001
            pass
        sys.exit(1)
