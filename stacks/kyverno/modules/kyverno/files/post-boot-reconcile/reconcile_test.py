"""Tests for post-boot-reconcile's triggers (stacks/kyverno, post-boot-reconcile.tf).

Run: python3 -m pytest stacks/kyverno/modules/kyverno/files/post-boot-reconcile/reconcile_test.py -q

The job runs when a Kyverno admission-controller pod or a node becomes Ready,
not on a timer. These tests cover what decides that, and how many passes one
trigger makes. Nothing here talks to a cluster.
"""

from __future__ import annotations

import reconcile
from reconcile import ReadyTracker


def pod(name: str, ready: bool) -> dict:
    return {
        "metadata": {"name": name},
        "status": {"conditions": [{"type": "Ready", "status": "True" if ready else "False"}]},
    }


def test_is_ready_reads_the_ready_condition_of_pods_and_nodes():
    assert reconcile.is_ready(pod("a", True))
    assert not reconcile.is_ready(pod("a", False))
    assert not reconcile.is_ready({"metadata": {"name": "a"}, "status": {}})


def test_the_first_list_triggers_nothing():
    t = ReadyTracker()
    assert t.relist([pod("kyverno-a", True), pod("kyverno-b", False)]) is False


def test_a_container_restart_triggers_when_ready_comes_back():
    t = ReadyTracker()
    t.relist([pod("kyverno-a", True)])
    assert t.event("MODIFIED", pod("kyverno-a", False)) is False
    assert t.event("MODIFIED", pod("kyverno-a", True)) is True
    assert t.event("MODIFIED", pod("kyverno-a", True)) is False  # no edge, no trigger


def test_a_new_pod_triggers_when_it_becomes_ready():
    t = ReadyTracker()
    t.relist([pod("kyverno-a", True)])
    assert t.event("ADDED", pod("kyverno-b", False)) is False
    assert t.event("MODIFIED", pod("kyverno-b", True)) is True
    assert t.event("DELETED", pod("kyverno-a", False)) is False


def test_an_edge_missed_while_the_watch_was_down_triggers_on_the_next_list():
    t = ReadyTracker()
    t.relist([pod("node1", True), pod("node2", False)])
    assert t.relist([pod("node1", True), pod("node2", False)]) is False
    assert t.relist([pod("node1", True), pod("node2", True)]) is True
    # a pod that came and became ready between two lists
    assert t.relist([pod("node1", True), pod("node2", True), pod("node3", True)]) is True


class Fake:
    """Stands in for the cluster: Kyverno injects from a given check on, and
    each pass reports how many pods are still missing a mutation."""

    def __init__(self, injecting_from: int = 0, remaining: list[int] | None = None):
        self.checks = 0
        self.injecting_from = injecting_from
        self.remaining = list(remaining or [0])
        self.passes = 0
        self.slept: list[float] = []
        self.clock = 0.0

    def injecting(self) -> bool:
        self.checks += 1
        return self.checks > self.injecting_from

    def run_pass(self) -> int:
        self.passes += 1
        return self.remaining.pop(0) if self.remaining else 0

    def sleep(self, s: float) -> None:
        self.slept.append(s)
        self.clock += s

    def now(self) -> float:
        return self.clock


def episode(f: Fake, **kw) -> None:
    reconcile.episode(injecting=f.injecting, run_pass=f.run_pass, sleep=f.sleep, now=f.now, **kw)


def test_nothing_missing_is_one_pass():
    f = Fake(remaining=[0])
    episode(f)
    assert f.passes == 1


def test_passes_repeat_after_the_grace_while_pods_are_missing():
    f = Fake(remaining=[20, 5, 0, 7])
    episode(f, grace=300)
    assert f.passes == 3
    assert f.slept == [330, 330]


def test_waits_for_kyverno_to_inject_before_the_first_pass():
    f = Fake(injecting_from=3, remaining=[0])
    episode(f)
    assert f.passes == 1
    assert f.checks == 4


def test_gives_up_when_kyverno_never_injects():
    f = Fake(injecting_from=10**9)
    episode(f, inject_wait=1800)
    assert f.passes == 0
    assert f.clock >= 1800


def test_stops_after_max_passes_even_if_pods_stay_missing():
    f = Fake(remaining=[3] * 50)
    episode(f, max_passes=6)
    assert f.passes == 6


class _HTTPError(reconcile.urllib.error.HTTPError):
    def __init__(self, code: int):
        super().__init__("http://x", code, "err", {}, None)


def test_evict_posts_an_eviction_so_pdbs_hold(monkeypatch):
    calls = []
    monkeypatch.setattr(reconcile, "api", lambda m, p, b=None: calls.append((m, p, b)))
    assert reconcile.evict("technitium", "technitium-abc") == "evicted"
    method, path, body = calls[0]
    assert method == "POST"
    assert path == "/api/v1/namespaces/technitium/pods/technitium-abc/eviction"
    assert body["kind"] == "Eviction"


def test_evict_reports_a_pdb_refusal_and_a_gone_pod(monkeypatch):
    def refuse(code):
        def f(m, p, b=None):
            raise _HTTPError(code)
        return f
    monkeypatch.setattr(reconcile, "api", refuse(429))
    assert reconcile.evict("technitium", "technitium-abc") == "blocked"
    monkeypatch.setattr(reconcile, "api", refuse(404))
    assert reconcile.evict("technitium", "technitium-abc") == "gone"
    monkeypatch.setattr(reconcile, "api", refuse(500))
    try:
        reconcile.evict("technitium", "technitium-abc")
        raise AssertionError("a 500 must raise")
    except reconcile.urllib.error.HTTPError:
        pass


def _classless(name: str, owner: str, created: str) -> dict:
    return {
        "metadata": {"namespace": "monitoring", "name": name, "creationTimestamp": created,
                     "ownerReferences": [{"kind": "DaemonSet", "uid": owner}]},
        "spec": {},
        "status": {"phase": "Running"},
    }


def test_loop_guard_spares_siblings_the_capped_pass_never_reached(monkeypatch):
    monkeypatch.setattr(reconcile, "missed_priority", lambda p, c: True)
    monkeypatch.setattr(reconcile, "is_safe", lambda p: (True, ""))
    recycled = reconcile.datetime(2026, 12, 30, 4, 4, tzinfo=reconcile.timezone.utc).timestamp()
    state = {"ds": recycled}
    sibling = _classless("ne-old", "ds", "2026-12-30T03:30:00Z")      # before the recycle
    replacement = _classless("ne-new", "ds", "2026-12-30T04:04:03Z")  # after it
    other = _classless("x", "other", "2026-12-30T03:30:00Z")
    candidates, stuck, found = reconcile.select_priority_candidates(
        [sibling, replacement, other], set(), state, recycled + 60,
        by_owner=reconcile.owner_index([sibling, replacement, other]), taken=set())
    assert found == 3
    assert [(n, u) for _, n, u in candidates] == [("ne-old", "ds"), ("x", "other")]
    assert stuck == [("monitoring", "ne-new")]


def test_loop_guard_treats_a_pod_without_a_timestamp_as_a_replacement(monkeypatch):
    monkeypatch.setattr(reconcile, "missed_priority", lambda p, c: True)
    monkeypatch.setattr(reconcile, "is_safe", lambda p: (True, ""))
    p = _classless("ne", "ds", "")
    p["metadata"].pop("creationTimestamp")
    candidates, stuck, _ = reconcile.select_priority_candidates(
        [p], set(), {"ds": 1.0}, 2.0, by_owner=reconcile.owner_index([p]), taken=set())
    assert candidates == [] and stuck == [("monitoring", "ne")]


# --- one pod per owner per pass (2026-12-30) ----------------------------------
# A pass takes at most one pod of each owner and leaves the owner alone while
# another of its pods is terminating or not Ready, so a recycle never takes
# down more of a service than its own churn already has.

OLD = "2026-12-29T03:30:00Z"  # older than GRACE_SECONDS


def _pod(name: str, owner: str = "ds", *, ready: bool = True, klass: str | None = None,
         wait_for: bool = False, terminating: bool = False) -> dict:
    p = _classless(name, owner, OLD)
    p["status"]["conditions"] = [{"type": "Ready", "status": "True" if ready else "False"}]
    if klass:
        p["spec"]["priorityClassName"] = klass
    if wait_for:
        p["metadata"]["annotations"] = {reconcile.WAIT_FOR_ANNOTATION: "postgresql.dbaas:5432"}
    if terminating:
        p["metadata"]["deletionTimestamp"] = "2026-12-30T04:00:00Z"
    return p


def _select_priority(pods: list[dict], taken: set | None = None):
    return reconcile.select_priority_candidates(
        pods, {"monitoring"}, {}, 0.0,
        by_owner=reconcile.owner_index(pods), taken=set() if taken is None else taken)


def test_owner_uid_prefers_the_controller_ref():
    p = _pod("pg-1", "x")
    p["metadata"]["ownerReferences"] = [
        {"kind": "Secret", "uid": "secret"},
        {"kind": "Cluster", "uid": "cnpg", "controller": True},
    ]
    assert reconcile.owner_uid(p) == "cnpg"
    p["metadata"]["ownerReferences"] = [{"kind": "ReplicaSet", "uid": "rs"}]
    assert reconcile.owner_uid(p) == "rs"


def test_three_pods_of_one_daemonset_give_one_candidate_per_pass():
    pods = [_pod("ne-a"), _pod("ne-b"), _pod("ne-c"), _pod("x", "other")]
    candidates, stuck, found = _select_priority(pods)
    assert found == 4 and stuck == []
    assert [(n, u) for _, n, u in candidates] == [("ne-a", "ds"), ("x", "other")]


def test_a_not_ready_replacement_sibling_defers_its_owner():
    # ne-a was evicted last pass; its replacement has its class but is not Ready yet.
    pods = [_pod("ne-b"), _pod("ne-new", klass="tier-1-cluster", ready=False)]
    candidates, stuck, found = _select_priority(pods)
    assert candidates == [] and stuck == [] and found == 1


def test_a_terminating_sibling_defers_its_owner():
    pods = [_pod("ne-b"), _pod("ne-a", klass="tier-1-cluster", terminating=True)]
    candidates, _, found = _select_priority(pods)
    assert candidates == [] and found == 1


def test_three_wedged_siblings_without_wait_for_still_give_one_candidate():
    # Every replica started without its wait-for init and none is Ready: a
    # strict "the others are Ready" rule would never recycle any of them.
    pods = [_pod("app-%s" % s, "rs", ready=False, klass="tier-2-gpu", wait_for=True)
            for s in "abc"]
    candidates, found = reconcile.select_dependency_candidates(
        pods, {"monitoring"}, reconcile.owner_index(pods), set())
    assert found == 3
    assert [(n, u) for _, n, u in candidates] == [("app-a", "rs")]


def _run_pass(monkeypatch, pods: list[dict], result: str = "evicted",
              nodes: list[dict] | None = None) -> list[str]:
    evicted: list[str] = []

    def fake_api(method, path, body=None):
        if path == "/api/v1/namespaces":
            return {"items": [{"metadata": {"name": "monitoring"}}]}
        if path == "/api/v1/nodes":
            return {"items": nodes or []}
        return {"items": []}

    def fake_evict(ns, name):
        evicted.append(name)
        return result

    monkeypatch.setattr(reconcile, "DRY_RUN", False)
    monkeypatch.setattr(reconcile, "api", fake_api)
    monkeypatch.setattr(reconcile, "list_pods", lambda: pods)
    monkeypatch.setattr(reconcile, "load_state", lambda: ({}, True))
    monkeypatch.setattr(reconcile, "save_state", lambda s, e: None)
    monkeypatch.setattr(reconcile, "push_metrics", lambda **kw: None)
    monkeypatch.setattr(reconcile, "evict", fake_evict)
    reconcile.run_pass()
    return evicted


def test_a_pod_missing_both_mutations_is_evicted_once(monkeypatch):
    assert _run_pass(monkeypatch, [_pod("app-a", "rs", ready=False, wait_for=True)]) == ["app-a"]


def test_a_429_marks_its_owner_taken(monkeypatch):
    # The dependency check's eviction of app-a is refused by the PDB; its
    # sibling would get the same refusal, so the priority check leaves it.
    pods = [_pod("app-a", "rs", ready=False, klass="tier-2-gpu", wait_for=True),
            _pod("app-b", "rs")]
    assert _run_pass(monkeypatch, pods, result="blocked") == ["app-a"]


def _node(name: str, ready: str) -> dict:
    return {"metadata": {"name": name},
            "status": {"conditions": [{"type": "Ready", "status": ready}]}}


def test_siblings_on_a_down_node_do_not_defer_their_owner(monkeypatch):
    # k8s-node4 stays down after a cold start: its DaemonSet pod keeps its
    # class but shows Ready=False, and a Deployment pod there is stuck
    # terminating. Neither is churn a recycle adds, so the classless pods on
    # healthy nodes are still evicted, one per owner.
    def on(p, node):
        p["spec"]["nodeName"] = node
        return p
    pods = [on(_pod("ne-a"), "k8s-node1"),
            on(_pod("ne-d", klass="tier-1-cluster", ready=False), "k8s-node4"),
            on(_pod("app-a", "rs"), "k8s-node2"),
            on(_pod("app-d", "rs", klass="tier-2-gpu", terminating=True), "k8s-node4")]
    nodes = [_node("k8s-node1", "True"), _node("k8s-node2", "True"),
             _node("k8s-node4", "Unknown")]
    assert _run_pass(monkeypatch, pods, nodes=nodes) == ["ne-a", "app-a"]


def test_a_not_ready_sibling_on_a_ready_node_still_defers(monkeypatch):
    pods = [_pod("ne-b"), _pod("ne-new", klass="tier-1-cluster", ready=False)]
    pods[0]["spec"]["nodeName"] = "k8s-node1"
    pods[1]["spec"]["nodeName"] = "k8s-node2"
    nodes = [_node("k8s-node1", "True"), _node("k8s-node2", "True")]
    assert _run_pass(monkeypatch, pods, nodes=nodes) == []
