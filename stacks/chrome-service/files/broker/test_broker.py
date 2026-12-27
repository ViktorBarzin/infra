"""Unit tests for the chrome-broker pure logic (no k8s/CDP I/O).

Run: cd stacks/chrome-service/files/broker && python3 -m pytest test_broker.py -v
"""
import json
import os
import urllib.error

import broker
import cdp_cookies

TEMPLATE = json.load(open(os.path.join(os.path.dirname(__file__), "worker_pod.json")))


def test_build_pod_spec_stamps_labels_and_deadline():
    spec = broker.build_pod_spec(
        TEMPLATE, name="chrome-worker-abc", owner="agent-x",
        purpose="scrape", session="abc", started="1000", deadline=3600)
    assert spec["metadata"]["name"] == "chrome-worker-abc"
    assert spec["metadata"]["labels"]["chrome-pool/owner"] == "agent-x"
    assert spec["metadata"]["labels"]["chrome-pool/session"] == "abc"
    assert spec["metadata"]["annotations"]["chrome-pool/purpose"] == "scrape"
    assert spec["metadata"]["annotations"]["chrome-pool/started"] == "1000"
    assert spec["spec"]["activeDeadlineSeconds"] == 3600
    # activeDeadlineSeconds must stay an int (k8s rejects a string)
    assert isinstance(spec["spec"]["activeDeadlineSeconds"], int)
    # every placeholder is substituted — none leak through
    assert "__" not in json.dumps(spec)


def test_build_pod_spec_does_not_mutate_template():
    before = json.dumps(TEMPLATE)
    broker.build_pod_spec(TEMPLATE, name="w1", owner="o", purpose="p",
                          session="s", started="1", deadline=60)
    assert json.dumps(TEMPLATE) == before  # template reused across sessions


def test_pick_free_worker_prefers_unclaimed_ready():
    pods = [
        {"session": "", "ready": True, "name": "w1"},
        {"session": "busy", "ready": True, "name": "w2"},
    ]
    assert broker.pick_free_worker(pods)["name"] == "w1"


def test_pick_free_worker_skips_unready():
    pods = [{"session": "", "ready": False, "name": "w-booting"}]
    assert broker.pick_free_worker(pods) is None


def test_pick_free_worker_none_when_all_busy():
    assert broker.pick_free_worker([{"session": "x", "ready": True, "name": "w2"}]) is None


def test_should_reap_idle_ttl():
    now = 10_000
    # idle worker (no session), released 21 min ago > 20m idle TTL -> reap
    assert broker.should_reap({"session": "", "released_at": now - 21 * 60}, now, idle_ttl=1200) is True
    # idle 5 min < 20m -> keep
    assert broker.should_reap({"session": "", "released_at": now - 5 * 60}, now, idle_ttl=1200) is False


def test_should_reap_never_reaps_a_claimed_session():
    # a claimed session's hard cap is activeDeadlineSeconds (k8s), never the idle reaper
    now = 10_000
    assert broker.should_reap({"session": "busy", "released_at": 0}, now, idle_ttl=1200) is False


def test_worker_name_is_unique_and_dns_safe():
    a = broker.worker_name("abc123")
    assert a.startswith("chrome-worker-")
    assert a.islower() and a.replace("-", "").isalnum()
    assert len(a) <= 63  # k8s name limit


def test_wait_ready_returns_the_worker_so_acquire_can_read_its_ip(monkeypatch):
    """/acquire reports podIP from what wait_ready hands back.

    In-cluster callers (e.g. f1-stream's replays sourcing) dial the worker's CDP
    by IP — there is no Service selecting app=chrome-worker — so a wait_ready
    that stopped returning the worker would silently empty that field.
    """
    worker = {"name": "chrome-worker-abc", "ready": True, "ip": "10.10.1.5", "session": "abc"}
    monkeypatch.setattr(broker, "list_workers", lambda: [worker])
    assert broker.wait_ready("chrome-worker-abc") is worker
    assert broker.wait_ready("chrome-worker-abc")["ip"] == "10.10.1.5"


def test_list_workers_shape_carries_ip(monkeypatch):
    """The pod IP must survive list_workers, which is where /acquire reads it."""
    monkeypatch.setattr(broker, "kube", lambda *a, **k: {"items": [{
        "metadata": {"name": "chrome-worker-abc", "labels": {}, "annotations": {}},
        "status": {"phase": "Running", "podIP": "10.10.1.5",
                   "containerStatuses": [{"ready": True}]},
    }]})
    got = broker.list_workers()[0]
    assert got["ip"] == "10.10.1.5"
    assert got["ready"] is True


# ----------------------------------------------------------- browser reset
# The target list a live warm worker actually reports, measured on
# chrome-worker-f1a4fbb1 on 2026-09-19 with one test session still open.
LIVE_TABS = [
    {"id": "P1", "type": "page", "url": "https://sw-repro.test/"},
    {"id": "P2", "type": "page", "url": "about:blank"},
    {"id": "B1", "type": "background_page",
     "url": "chrome-extension://nmmhkkegccagdldgiimedpiccmgmieda/_generated_background_page.html"},
    {"id": "B2", "type": "background_page",
     "url": "chrome-extension://nkeimhogjdpnpccoofpliimaahmaaome/background.html"},
    {"id": "S1", "type": "service_worker",
     "url": "chrome-extension://fignfifoniblkonapihmkfakmlgkbkcf/service_worker.js"},
    {"id": "S2", "type": "service_worker",
     "url": "chrome-extension://ghbmnnjooekpmoecnnnilnnbdlolhkhi/service_worker.js"},
    {"id": "S3", "type": "service_worker", "url": "https://sw-repro.test/sw.js"},
]


def test_plan_browser_reset_closes_only_the_session_targets():
    close, need_blank = broker.plan_browser_reset(LIVE_TABS)
    assert sorted(close) == ["P1", "S3"]
    assert need_blank is False


def test_plan_browser_reset_keeps_every_extension_target():
    """Closing these would take out the stealth the pool exists to provide."""
    close, _ = broker.plan_browser_reset(LIVE_TABS)
    for keep in ("B1", "B2", "S1", "S2"):
        assert keep not in close


def test_plan_browser_reset_closes_the_orphan_from_issue_98():
    tabs = [{"id": "6D71A05B00BDB41A185ADD2043A71627", "type": "service_worker",
             "url": "https://embed.st/embed/admin/ppv-azerbaijan-grand-prix-practice-3/sw.js"}]
    close, need_blank = broker.plan_browser_reset(tabs)
    assert close == ["6D71A05B00BDB41A185ADD2043A71627"]
    # nothing blank survived, so the worker needs its starting tab back
    assert need_blank is True


def test_plan_browser_reset_keeps_exactly_one_blank_page():
    tabs = [
        {"id": "A", "type": "page", "url": "about:blank"},
        {"id": "B", "type": "page", "url": "about:blank"},
        {"id": "C", "type": "page", "url": "about:blank"},
    ]
    close, need_blank = broker.plan_browser_reset(tabs)
    assert close == ["B", "C"]
    assert need_blank is False


def test_plan_browser_reset_asks_for_a_blank_when_the_session_navigated_it_away():
    tabs = [{"id": "A", "type": "page", "url": "https://example.com/"}]
    close, need_blank = broker.plan_browser_reset(tabs)
    assert close == ["A"]
    assert need_blank is True


def test_plan_browser_reset_on_a_clean_worker_is_a_no_op():
    tabs = [{"id": "P2", "type": "page", "url": "about:blank"},
            {"id": "S1", "type": "service_worker",
             "url": "chrome-extension://fignfifoniblkonapihmkfakmlgkbkcf/service_worker.js"}]
    close, need_blank = broker.plan_browser_reset(tabs)
    assert close == []
    assert need_blank is False


def test_plan_browser_reset_tolerates_junk():
    assert broker.plan_browser_reset([]) == ([], True)
    assert broker.plan_browser_reset(None) == ([], True)
    # a target with no id cannot be closed, and must not crash the planner
    assert broker.plan_browser_reset([{"type": "page", "url": "https://x/"}]) == ([], True)


def test_release_worker_resets_a_warm_pod_but_not_a_bare_one(monkeypatch):
    """A bare pod's browser dies with the pod; a warm one is reused, so it is
    the one that has to be cleaned before the next caller gets it."""
    calls = []
    monkeypatch.setattr(broker, "kube", lambda *a, **k: calls.append(a[0]))
    monkeypatch.setattr(broker, "reset_browser",
                        lambda ip: (calls.append(f"reset:{ip}"), (1, 0))[1])

    broker.release_worker({"name": "w", "bare": True, "ip": "10.10.1.5"})
    assert "reset:10.10.1.5" not in calls and "DELETE" in calls

    calls.clear()
    broker.release_worker({"name": "w", "bare": False, "ip": "10.10.1.5"})
    assert calls == ["reset:10.10.1.5", "PATCH"]


def test_release_worker_recycles_a_pod_whose_label_patch_fails(monkeypatch):
    """A failed release PATCH used to escape do_POST and strand the worker.

    Seen live once on 2026-09-20: the API server answered the label-clearing
    PATCH with a 500, the exception left release_worker, and the pod kept its
    chrome-pool/session label, so pick_free_worker skipped it until the
    heartbeat went stale. Deleting the pod instead hands the Deployment a
    clean replacement, which is the same remedy the stuck-target path uses.
    """
    calls = []

    def fake_kube(method, path, body=None):
        calls.append(method)
        if method == "PATCH":
            raise urllib.error.HTTPError(path, 500, "Internal Server Error", {}, None)

    monkeypatch.setattr(broker, "kube", fake_kube)
    monkeypatch.setattr(broker, "reset_browser", lambda ip: (0, 0))

    broker.release_worker({"name": "w", "bare": False, "ip": "10.10.1.5"})

    # One PATCH attempt, one retry, then the pod is replaced rather than left
    # holding its session label.
    assert calls == ["PATCH", "PATCH", "DELETE"]


def test_reset_browser_without_an_ip_does_nothing():
    """A pod with no IP yet must not make release hang on a connect timeout."""
    assert broker.reset_browser("") == (0, 0)
    assert broker.reset_browser(None) == (0, 0)


def test_plan_browser_reset_closes_pages_before_workers():
    """A service worker closed while a page it controls is still open can be
    restarted by that page, so the client has to go first."""
    tabs = [
        {"id": "SW", "type": "service_worker", "url": "https://x.test/sw.js"},
        {"id": "PG", "type": "page", "url": "https://x.test/"},
    ]
    close, _ = broker.plan_browser_reset(tabs)
    assert close == ["PG", "SW"], "pages must be closed before workers"


class _FakeCDP:
    """Minimal /json/list + /json/close stand-in for reset_browser.

    close_delay says how many list calls a target stays visible for after its
    close returns, which is the real behaviour: /json/close answers "Target is
    closing" and the target lingers for a moment.
    """

    def __init__(self, tabs, close_delay=0, never_dies=()):
        self.tabs = {t["id"]: t for t in tabs}
        self.close_delay = close_delay
        self.never_dies = set(never_dies)
        self.closing = {}
        self.closed_calls = []
        self.new_calls = []
        self.list_calls = 0

    def open(self, req, timeout=None):
        url = req if isinstance(req, str) else req.full_url
        if "/json/list" in url:
            self.list_calls += 1
            for tid in list(self.closing):
                self.closing[tid] -= 1
                if self.closing[tid] <= 0 and tid not in self.never_dies:
                    self.tabs.pop(tid, None)
                    self.closing.pop(tid)
            return _FakeResp(json.dumps(list(self.tabs.values())).encode())
        if "/json/close/" in url:
            tid = url.rsplit("/", 1)[1]
            self.closed_calls.append(tid)
            self.closing[tid] = self.close_delay
            if self.close_delay <= 0 and tid not in self.never_dies:
                self.tabs.pop(tid, None)
            return _FakeResp(b"Target is closing")
        if "/json/new" in url:
            self.new_calls.append(url)
            return _FakeResp(b"{}")
        raise AssertionError("unexpected CDP call " + url)


class _FakeResp:
    def __init__(self, body):
        self._body = body

    def read(self):
        return self._body

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


def _patch_cdp(monkeypatch, fake):
    monkeypatch.setattr(broker.urllib.request, "urlopen", fake.open)
    monkeypatch.setattr(broker.time, "sleep", lambda s: None)


def test_reset_browser_closes_the_session_targets(monkeypatch):
    fake = _FakeCDP(LIVE_TABS)
    _patch_cdp(monkeypatch, fake)
    assert broker.reset_browser("10.0.0.1") == (2, 0)
    assert sorted(fake.closed_calls) == ["P1", "S3"]
    assert "B1" not in fake.closed_calls and "S1" not in fake.closed_calls


def test_reset_browser_waits_for_an_asynchronous_close(monkeypatch):
    """Measured on a live worker: a service worker was still listed in a
    snapshot taken right after its close returned 200. A 200 is not proof."""
    fake = _FakeCDP(LIVE_TABS, close_delay=3)
    _patch_cdp(monkeypatch, fake)
    assert broker.reset_browser("10.0.0.1") == (2, 0)
    assert fake.list_calls > 2, "should have re-listed until the targets went"


def test_reset_browser_gives_up_on_a_target_that_will_not_die(monkeypatch):
    """Release must never wedge on a stubborn target: report it and move on."""
    fake = _FakeCDP(LIVE_TABS, close_delay=1, never_dies=("S3",))
    _patch_cdp(monkeypatch, fake)
    monkeypatch.setattr(broker, "RESET_CONFIRM_SECONDS", 0.05)
    assert broker.reset_browser("10.0.0.1") == (1, 1)  # the page went, the worker did not


def test_reset_browser_reopens_a_blank_only_when_none_survived(monkeypatch):
    fake = _FakeCDP(LIVE_TABS)
    _patch_cdp(monkeypatch, fake)
    broker.reset_browser("10.0.0.1")
    assert fake.new_calls == [], "a blank page survived, so none should be opened"

    fake = _FakeCDP([{"id": "A", "type": "page", "url": "https://example.com/"}])
    _patch_cdp(monkeypatch, fake)
    broker.reset_browser("10.0.0.1")
    assert len(fake.new_calls) == 1 and "about:blank" in fake.new_calls[0]


def test_reset_browser_survives_an_unreachable_worker(monkeypatch):
    def boom(*a, **k):
        raise OSError("connection refused")
    monkeypatch.setattr(broker.urllib.request, "urlopen", boom)
    assert broker.reset_browser("10.0.0.1") == (0, 0)


# ------------------------------------------------------ session heartbeat
NOW = 1_000_000.0


def test_should_reclaim_session_when_a_heartbeating_caller_goes_quiet():
    pod = {"session": "abc", "heartbeat_at": NOW - 300}
    assert broker.should_reclaim_session(pod, NOW, heartbeat_timeout=120) is True


def test_should_reclaim_session_leaves_a_live_caller_alone():
    pod = {"session": "abc", "heartbeat_at": NOW - 30}
    assert broker.should_reclaim_session(pod, NOW, heartbeat_timeout=120) is False


def test_should_reclaim_session_never_touches_a_caller_that_does_not_heartbeat():
    """f1-stream leases through its own try/finally and sends no heartbeat. It
    must keep the DEADLINE behaviour, however old the claim is."""
    pod = {"session": "abc", "heartbeat_at": 0.0, "started": str(int(NOW - 50_000))}
    assert broker.should_reclaim_session(pod, NOW, heartbeat_timeout=120) is False
    assert broker.should_reclaim_session({"session": "abc"}, NOW, heartbeat_timeout=120) is False


def test_should_reclaim_session_ignores_a_free_pod():
    pod = {"session": "", "heartbeat_at": NOW - 9999}
    assert broker.should_reclaim_session(pod, NOW, heartbeat_timeout=120) is False


def test_should_reclaim_session_is_exclusive_with_should_reap():
    """The two reclaim paths must not both claim the same pod: should_reap only
    ever fires on an unclaimed pod, should_reclaim_session only on a claimed one."""
    claimed = {"session": "abc", "heartbeat_at": NOW - 300, "released_at": NOW - 9999}
    free = {"session": "", "heartbeat_at": NOW - 300, "released_at": NOW - 9999}
    assert broker.should_reap(claimed, NOW, idle_ttl=1200) is False
    assert broker.should_reclaim_session(claimed, NOW, heartbeat_timeout=120) is True
    assert broker.should_reap(free, NOW, idle_ttl=1200) is True
    assert broker.should_reclaim_session(free, NOW, heartbeat_timeout=120) is False


def test_list_workers_carries_the_heartbeat(monkeypatch):
    monkeypatch.setattr(broker, "kube", lambda *a, **k: {"items": [{
        "metadata": {"name": "chrome-worker-warm-x", "labels": {"chrome-pool/session": "abc"},
                     "annotations": {"chrome-pool/heartbeat": "1789811724"},
                     "ownerReferences": [{"kind": "ReplicaSet"}]},
        "status": {"phase": "Running", "podIP": "10.10.1.5",
                   "containerStatuses": [{"ready": True}]},
    }]})
    got = broker.list_workers()[0]
    assert got["heartbeat_at"] == 1789811724.0
    assert got["bare"] is False


def test_list_workers_defaults_the_heartbeat_to_zero(monkeypatch):
    monkeypatch.setattr(broker, "kube", lambda *a, **k: {"items": [{
        "metadata": {"name": "chrome-worker-warm-x", "labels": {}, "annotations": {}},
        "status": {"phase": "Running", "podIP": "10.10.1.5",
                   "containerStatuses": [{"ready": True}]},
    }]})
    assert broker.list_workers()[0]["heartbeat_at"] == 0.0


def test_claim_does_not_stamp_a_heartbeat(monkeypatch):
    """Stamping one at claim time would opt every caller in, including the ones
    that never heartbeat, and they would be reclaimed after 120s."""
    seen = {}
    monkeypatch.setattr(broker, "kube", lambda m, p, b=None: seen.update(b or {}))
    broker.claim_worker({"name": "w", "namespace": "chrome-service"}, "abc", "wizard", "scrape")
    assert "chrome-pool/heartbeat" not in seen["metadata"]["annotations"]


def test_release_clears_the_heartbeat(monkeypatch):
    """A warm pod is reused, so a heartbeat left behind would make the next
    session look reclaimable the moment it is claimed."""
    patches = []
    monkeypatch.setattr(broker, "kube", lambda m, p, b=None: patches.append((m, b)))
    monkeypatch.setattr(broker, "reset_browser", lambda ip: (0, 0))
    broker.release_worker({"name": "w", "bare": False, "ip": "10.10.1.5"})
    method, body = patches[-1]
    assert method == "PATCH"
    assert body["metadata"]["annotations"]["chrome-pool/heartbeat"] is None
    assert body["metadata"]["labels"]["chrome-pool/session"] == ""


def test_release_recycles_a_warm_pod_whose_browser_will_not_clean(monkeypatch):
    """The whole point of counting survivors.

    Measured 2026-09-19 against the real embed.st orphan: Target.closeTarget
    returned success, the target stayed in /json/list through the release, and
    the next caller's connectOverCDP died on it after its own sweep had logged
    "cleared". Replacing the pod was the only remedy that worked, so a stuck
    target must delete the pod rather than hand the browser on.
    """
    calls = []
    monkeypatch.setattr(broker, "kube", lambda m, p, b=None: calls.append((m, p)))
    monkeypatch.setattr(broker, "reset_browser", lambda ip: (1, 1))

    broker.release_worker({"name": "chrome-worker-warm-x", "bare": False, "ip": "10.10.1.5"})

    methods = [m for m, _ in calls]
    assert methods == ["DELETE"], f"expected a pod delete, got {methods}"
    assert "chrome-worker-warm-x" in calls[0][1]


def test_release_does_not_recycle_when_the_reset_worked(monkeypatch):
    """A clean reset keeps the pod warm. Recycling costs the next caller a
    ~30s cold start, so it must not happen on the ordinary path."""
    calls = []
    monkeypatch.setattr(broker, "kube", lambda m, p, b=None: calls.append((m, p)))
    monkeypatch.setattr(broker, "reset_browser", lambda ip: (3, 0))

    broker.release_worker({"name": "chrome-worker-warm-x", "bare": False, "ip": "10.10.1.5"})

    methods = [m for m, _ in calls]
    assert methods == ["PATCH"], f"expected relabel only, got {methods}"


def test_a_stuck_target_skips_reopening_the_blank_page(monkeypatch):
    """No point restoring the baseline tab on a pod about to be deleted."""
    fake = _FakeCDP(
        [{"id": "A", "type": "page", "url": "https://example.com/"}],
        close_delay=1, never_dies=("A",),
    )
    _patch_cdp(monkeypatch, fake)
    monkeypatch.setattr(broker, "RESET_CONFIRM_SECONDS", 0.05)

    closed, stuck = broker.reset_browser("10.0.0.1")

    assert (closed, stuck) == (0, 1)
    assert fake.new_calls == [], "should not reopen a blank on a doomed pod"


def test_heartbeat_worker_stamps_only_the_annotation(monkeypatch):
    patches = []
    monkeypatch.setattr(broker, "kube", lambda m, p, b=None: patches.append((m, p, b)))
    broker.heartbeat_worker({"name": "chrome-worker-warm-x", "namespace": "chrome-service"})
    method, path, body = patches[0]
    assert method == "PATCH" and "chrome-worker-warm-x" in path
    assert set(body["metadata"]) == {"annotations"}
    assert int(body["metadata"]["annotations"]["chrome-pool/heartbeat"]) > 0


# ---------------------------------------------------------------- seed export
# The shapes below were taken from the LIVE master on 2026-09-19: playwright's
# storage_state() and Storage.getCookies returned the same 225 cookies, and
# as_storage_state_cookie() reproduced playwright's output for all 225.
def test_cookie_keeps_the_fields_playwright_keeps():
    out = cdp_cookies.as_storage_state_cookie({
        "name": "_GRECAPTCHA", "value": "09AKhCRw", "domain": "www.google.com",
        "path": "/recaptcha", "expires": 1798213503.778284, "httpOnly": True,
        "secure": True, "sameSite": "None",
        # CDP-only fields playwright has no slot for
        "priority": "High", "session": False, "size": 100,
        "sourcePort": 443, "sourceScheme": "Secure",
    })
    assert out == {
        "name": "_GRECAPTCHA", "value": "09AKhCRw", "domain": "www.google.com",
        "path": "/recaptcha", "expires": 1798213503.778284, "httpOnly": True,
        "secure": True, "sameSite": "None",
    }


def test_cookie_without_samesite_defaults_to_lax():
    """Chrome omits sameSite for cookies set without the attribute; playwright
    reports those as Lax, and a worker context must be seeded the same way."""
    out = cdp_cookies.as_storage_state_cookie(
        {"name": "_C_Auth", "value": "", "domain": "www.bing.com",
         "path": "/rewardsapp", "expires": -1, "httpOnly": False, "secure": False})
    assert out["sameSite"] == "Lax"


def test_partitioned_cookie_splits_into_playwrights_two_fields():
    out = cdp_cookies.as_storage_state_cookie({
        "name": "__cf_ob", "value": "x", "domain": "player.kick.com",
        "path": "/cdn-cgi/challenge-platform", "expires": -1, "httpOnly": False,
        "secure": True, "sameSite": "None",
        "partitionKey": {"topLevelSite": "https://chess.com", "hasCrossSiteAncestor": True},
    })
    assert out["partitionKey"] == "https://chess.com"
    assert out["_crHasCrossSiteAncestor"] is True


def test_unpartitioned_cookie_carries_neither_partition_field():
    out = cdp_cookies.as_storage_state_cookie(
        {"name": "a", "value": "b", "domain": "x.test", "path": "/", "expires": -1})
    assert "partitionKey" not in out and "_crHasCrossSiteAncestor" not in out


def test_session_cookie_keeps_the_minus_one_expiry():
    out = cdp_cookies.as_storage_state_cookie(
        {"name": "s", "value": "1", "domain": "x.test", "path": "/", "expires": -1})
    assert out["expires"] == -1


def test_stale_seed_is_served_while_it_is_inside_the_window():
    assert broker.usable_stale_age(1000.0, 940.0, True, max_age=900) == 60.0


def test_stale_seed_is_refused_once_it_is_too_old():
    assert broker.usable_stale_age(2000.0, 940.0, True, max_age=900) is None


def test_stale_seed_is_refused_when_nothing_was_ever_exported():
    """A broker that has never read the master must 502, not serve an empty seed."""
    assert broker.usable_stale_age(1000.0, 0.0, False) is None


def test_stale_seed_is_refused_when_the_clock_went_backwards():
    assert broker.usable_stale_age(900.0, 1000.0, True) is None


def test_worker_template_sets_its_priority_class():
    # Kyverno's inject-priority-class-from-tier fails open, and post-boot-reconcile
    # never recycles bare pods, so a worker created while Kyverno is down would
    # otherwise run at priority 0 for its whole life (2026-12-11).
    assert TEMPLATE["spec"]["priorityClassName"] == "tier-4-aux"


def test_discard_worker_deletes_the_named_pod(monkeypatch):
    calls = []
    monkeypatch.setattr(broker, "kube", lambda method, path, body=None: calls.append((method, path)))
    broker.discard_worker("chrome-worker-abc", "chrome-emo")
    assert calls == [("DELETE", "/api/v1/namespaces/chrome-emo/pods/chrome-worker-abc")]


def test_discard_worker_swallows_errors(monkeypatch):
    # The /acquire it cleans up after is already failing; a 404 (the create never
    # landed) or a down apiserver must not turn its 500 into a crash.
    def boom(method, path, body=None):
        raise urllib.error.HTTPError(path, 404, "Not Found", {}, None)
    monkeypatch.setattr(broker, "kube", boom)
    broker.discard_worker("chrome-worker-abc")


def _http_error(code, body=b""):
    import io
    return urllib.error.HTTPError("/api/v1/namespaces/chrome-emo/pods", code, "x", {}, io.BytesIO(body))


def test_create_refused_by_quota_is_503_and_not_discarded():
    # 2026-12-18: a full chrome-emo quota plus a client retrying every 2s made a
    # 404 DELETE per attempt and fired K8sMassDelete. The pod never existed.
    err = _http_error(403, b'pods "chrome-worker-x" is forbidden: exceeded quota: chrome-emo')
    assert broker.create_failure(err) == (503, False)


def test_create_rejected_by_apiserver_is_500_and_not_discarded():
    assert broker.create_failure(_http_error(422, b"invalid")) == (500, False)


def test_create_with_no_answer_is_discarded():
    # A timed-out POST may still have created the pod (2026-12-11 orphans).
    assert broker.create_failure(TimeoutError("timed out")) == (500, True)
    assert broker.create_failure(urllib.error.URLError("reset")) == (500, True)


def _post_to_a_live_broker(monkeypatch, path, payload, kube):
    """POST to a real broker Handler on a loopback port, with `kube` faked."""
    import http.client
    import threading as _threading
    from http.server import ThreadingHTTPServer

    monkeypatch.setattr(broker, "kube", kube)
    server = ThreadingHTTPServer(("127.0.0.1", 0), broker.Handler)
    _threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        conn = http.client.HTTPConnection("127.0.0.1", server.server_address[1], timeout=5)
        conn.request("POST", path, body=json.dumps(payload),
                     headers={"Content-Type": "application/json"})
        resp = conn.getresponse()
        return resp.status, json.loads(resp.read() or b"{}")
    finally:
        server.shutdown()
        server.server_close()


def _apiserver_refuses(method, path, body=None):
    raise urllib.error.URLError(ConnectionRefusedError(111, "Connection refused"))


def test_acquire_answers_503_when_the_apiserver_is_down(monkeypatch):
    # infra#317: when kube-apiserver refused connections (2026-12-12 02:30,
    # 2026-12-20 21:00, 2026-12-26 18:52) /acquire raised inside the handler and
    # the socket closed with no answer, which tv logged as TypeError ECONNRESET.
    status, body = _post_to_a_live_broker(
        monkeypatch, "/acquire", {"owner": "tv", "purpose": "check"}, _apiserver_refuses)
    assert status == 503
    assert "Kubernetes API" in body["error"]


def test_release_answers_503_when_the_apiserver_is_down(monkeypatch):
    status, body = _post_to_a_live_broker(
        monkeypatch, "/release", {"session": "abcd1234"}, _apiserver_refuses)
    assert status == 503
    assert "Kubernetes API" in body["error"]


def test_a_handler_bug_answers_500(monkeypatch):
    def broken(method, path, body=None):
        raise KeyError("items")
    status, body = _post_to_a_live_broker(
        monkeypatch, "/acquire", {"owner": "tv", "purpose": "check"}, broken)
    assert status == 500
