#!/usr/bin/env python3
"""Tests for the reaper helpers and the recreate path. Zero-dependency:
`python3 broker_capacity_test.py`. The capacity check (browser count) and the
reaper deletes are thin k8s-API I/O, validated live.
"""
import broker
import pool


def _routes(*userkeys):
    return [{"userkey": uk, "name": "proxy-br-" + uk} for uk in userkeys]


def test_orphan_routing_ignores_routes_whose_pod_is_alive():
    orphans, streak = pool.plan_orphan_routing_reaping(
        _routes("alice"), {"proxy-br-alice"}, {}, required_streak=3)
    assert orphans == []
    # a live pod must not accumulate a streak, or it would eventually be reaped
    assert streak == {}


def test_orphan_routing_needs_consecutive_misses():
    """One missed tick is a browser being recreated (switch-country), not a leak."""
    streak = {}
    for tick in range(1, 3):
        orphans, streak = pool.plan_orphan_routing_reaping(
            _routes("bob"), set(), streak, required_streak=3)
        assert orphans == [], "reaped after only %d tick(s)" % tick
    orphans, streak = pool.plan_orphan_routing_reaping(
        _routes("bob"), set(), streak, required_streak=3)
    assert orphans == ["bob"]


def test_orphan_routing_streak_resets_when_pod_returns():
    _, streak = pool.plan_orphan_routing_reaping(
        _routes("carol"), set(), {}, required_streak=3)
    assert streak == {"carol": 1}
    # pod came back mid-recreate — the count must not carry over
    orphans, streak = pool.plan_orphan_routing_reaping(
        _routes("carol"), {"proxy-br-carol"}, streak, required_streak=3)
    assert orphans == [] and streak == {}


def test_orphan_routing_forgets_deleted_routes():
    """Once the Service is gone its streak must not linger and re-fire later."""
    _, streak = pool.plan_orphan_routing_reaping(
        _routes("dave"), set(), {}, required_streak=3)
    orphans, streak = pool.plan_orphan_routing_reaping([], set(), streak, required_streak=3)
    assert orphans == [] and streak == {}


def test_ts_parses_rfc3339():
    assert broker._ts("1970-01-01T00:00:00Z") == 0.0
    assert broker._ts("") == 0.0
    assert broker._ts(None) == 0.0
    assert broker._ts("not-a-time") == 0.0
    # a real creationTimestamp round-trips to a positive epoch
    assert broker._ts("2026-07-26T19:15:34Z") > 1_700_000_000
    # newer timestamp is strictly greater (the reaper's 5-min age gate relies on this)
    assert broker._ts("2026-07-26T19:20:00Z") > broker._ts("2026-07-26T19:15:00Z")


class _FakeApiserver:
    """Just enough of the pods API for create_browser's recreate path.

    Like the real ResourceQuota admission plugin, every pod create that gets
    past admission charges the quota, even one the store then rejects with 409
    because a same-name pod is still terminating. The quota controller only
    gives those charges back on its next resync, minutes later.
    """

    def __init__(self, shutdown_seconds, quota_mib=28 * 1024, pod_mib=3720):
        self.now = 0.0
        self.pod_gone_at = None          # None: the old pod is running
        self.new_pod = False
        self.quota_mib, self.pod_mib = quota_mib, pod_mib
        self.used_mib = pod_mib          # the old pod
        self.shutdown_seconds = shutdown_seconds

    def old_pod_exists(self):
        return self.pod_gone_at is None or self.now < self.pod_gone_at

    def sleep(self, s):
        self.now += s
        if self.pod_gone_at is not None and self.now >= self.pod_gone_at:
            self.used_mib = 0            # replenished when the pod is removed

    def k8s(self, method, path, body=None, content_type=None):
        self.sleep(0.2)                  # each API call takes a moment
        is_pod = path.startswith("/api/v1/namespaces/proxy/pods")
        if method == "DELETE" and is_pod:
            self.pod_gone_at = self.now + self.shutdown_seconds
            return 200, {}
        if method == "GET" and is_pod:
            return (200, {}) if self.old_pod_exists() or self.new_pod else (404, {})
        if method == "POST" and is_pod:
            if self.used_mib + self.pod_mib > self.quota_mib:
                return 403, {"message": "exceeded quota: proxy"}
            self.used_mib += self.pod_mib
            if self.old_pod_exists():
                return 409, {"message": "object is being deleted"}
            self.new_pod = True
            return 201, {}
        return 200, {}


def _recreate(api):
    """Switch an existing Netherlands browser to the United Kingdom."""
    orig = {k: getattr(broker, k) for k in (
        "k8s", "_apply", "browser_for", "list_browsers", "ensure_gateway",
        "update_gw_peers", "_touch_gw", "build_br_pod")}
    orig_sleep = broker.time.sleep
    broker.k8s = api.k8s
    broker._apply = lambda kind_path, name, body: (201, {})
    broker.browser_for = lambda uk: {"country": "Netherlands", "dead": False}
    broker.list_browsers = lambda: []
    broker.ensure_gateway = lambda c: {"idx": 1, "pubkey": "k", "endpoint_ip": "10.0.0.1"}
    broker.update_gw_peers = lambda idx: None
    broker._touch_gw = lambda idx: None
    broker.build_br_pod = lambda *a, **kw: {}
    broker.time.sleep = api.sleep
    try:
        return broker.create_browser("viktor", "United Kingdom")
    finally:
        for k, v in orig.items():
            setattr(broker, k, v)
        broker.time.sleep = orig_sleep


def test_recreate_waits_out_a_slow_shutdown():
    """An old browser takes about 33 s to stop; the new one must still start."""
    api = _FakeApiserver(shutdown_seconds=33)
    _recreate(api)
    assert api.new_pod, "create_browser returned but no new pod exists"


def test_refused_pod_create_is_an_error_not_a_url():
    """A refused create used to return 202 and a URL to a browser that never existed."""
    api = _FakeApiserver(shutdown_seconds=1, quota_mib=1024)
    try:
        _recreate(api)
    except RuntimeError:
        return
    raise AssertionError("create_browser reported success for a refused pod")


def _run():
    fns = [v for k, v in sorted(globals().items()) if k.startswith("test_") and callable(v)]
    for fn in fns:
        fn()
    print("broker_capacity: %d tests passed" % len(fns))


if __name__ == "__main__":
    _run()
