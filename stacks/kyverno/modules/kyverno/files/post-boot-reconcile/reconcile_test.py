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
        [sibling, replacement, other], set(), state, recycled + 60)
    assert found == 3
    assert [(n, u) for _, n, u in candidates] == [("ne-old", "ds"), ("x", "other")]
    assert stuck == [("monitoring", "ne-new")]


def test_loop_guard_treats_a_pod_without_a_timestamp_as_a_replacement(monkeypatch):
    monkeypatch.setattr(reconcile, "missed_priority", lambda p, c: True)
    monkeypatch.setattr(reconcile, "is_safe", lambda p: (True, ""))
    p = _classless("ne", "ds", "")
    p["metadata"].pop("creationTimestamp")
    candidates, stuck, _ = reconcile.select_priority_candidates([p], set(), {"ds": 1.0}, 2.0)
    assert candidates == [] and stuck == [("monitoring", "ne")]
