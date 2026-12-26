"""Tests for coredns-sync.py's decision and DNS-packet helpers.

Run: python3 -m pytest stacks/k8s-version-upgrade/scripts/test_coredns_sync.py
"""
import importlib.util
import json
import pathlib
import struct

import pytest

_spec = importlib.util.spec_from_file_location(
    "coredns_sync", pathlib.Path(__file__).with_name("coredns-sync.py"))
cs = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cs)

KUBEADM = "registry.k8s.io/coredns/coredns:v1.13.1"


@pytest.mark.parametrize("live,want", [
    ("registry.k8s.io/coredns/coredns:v1.12.4", "upgrade"),
    ("registry.k8s.io/coredns/coredns:v1.13.0", "upgrade"),
    ("registry.k8s.io/coredns/coredns:v1.13.1", "unchanged"),
    ("registry.k8s.io/coredns/coredns:v1.13.2", "newer"),
    ("registry.k8s.io/coredns/coredns:v1.14.0", "newer"),
    # A mirror or a different repo with the same tag is still that version.
    ("docker.io/coredns/coredns:1.13.1", "unchanged"),
    ("docker.io/coredns/coredns:1.12.0", "upgrade"),
])
def test_decide_compares_versions_not_strings(live, want):
    assert cs.decide(live, KUBEADM) == want


@pytest.mark.parametrize("live", [
    "registry.k8s.io/coredns/coredns:latest",
    "registry.k8s.io/coredns/coredns@sha256:" + "a" * 64,
    "registry.k8s.io/coredns/coredns",
])
def test_decide_leaves_an_unreadable_live_tag_alone(live):
    assert cs.decide(live, KUBEADM) == "unknown"


def test_decide_refuses_an_unreadable_kubeadm_tag():
    assert cs.decide("registry.k8s.io/coredns/coredns:v1.13.1",
                     "registry.k8s.io/coredns/coredns:latest") == "unknown"


def test_digest_suffix_is_ignored_when_a_tag_is_present():
    live = "registry.k8s.io/coredns/coredns:v1.12.0@sha256:" + "b" * 64
    assert cs.decide(live, KUBEADM) == "upgrade"


def test_registry_port_is_not_mistaken_for_a_tag():
    assert cs.decide("mirror.lan:5000/coredns/coredns:v1.13.1", KUBEADM) == "unchanged"


def test_kubeadm_image_is_picked_from_the_images_list():
    listing = "\n".join([
        "registry.k8s.io/kube-apiserver:v1.35.9",
        "registry.k8s.io/kube-proxy:v1.35.9",
        "registry.k8s.io/coredns/coredns:v1.13.1",
        "registry.k8s.io/pause:3.10.1",
    ])
    assert cs.coredns_from_images_list(listing) == KUBEADM


def test_images_list_without_coredns_is_an_error():
    with pytest.raises(ValueError):
        cs.coredns_from_images_list("registry.k8s.io/pause:3.10.1\n")


def _response(query: bytes, rcode: int, answers: int) -> bytes:
    qid = struct.unpack(">H", query[:2])[0]
    flags = 0x8180 | rcode
    return struct.pack(">HHHHHH", qid, flags, 1, answers, 0, 0) + query[12:]


def test_answer_with_records_counts_as_resolved():
    q = cs.build_query("kubernetes.default.svc.cluster.local", qid=4242)
    assert cs.parse_answer(q, _response(q, 0, 1))


@pytest.mark.parametrize("rcode,answers", [(3, 0), (2, 0), (0, 0)])
def test_nxdomain_servfail_or_empty_answer_is_not_resolved(rcode, answers):
    q = cs.build_query("kubernetes.default.svc.cluster.local", qid=7)
    assert not cs.parse_answer(q, _response(q, rcode, answers))


def test_reply_to_another_query_id_is_not_resolved():
    q = cs.build_query("kubernetes.default.svc.cluster.local", qid=1)
    other = cs.build_query("kubernetes.default.svc.cluster.local", qid=2)
    assert not cs.parse_answer(q, _response(other, 0, 1))


def test_query_encodes_the_name_as_labels():
    q = cs.build_query("a.bc", qid=0)
    assert q[12:] == b"\x01a\x02bc\x00" + struct.pack(">HH", 1, 1)


# --- Anti-affinity re-applied from kube-system/coredns-affinity ---

RULE = {"podAntiAffinity": {"requiredDuringSchedulingIgnoredDuringExecution": [{
    "labelSelector": {"matchExpressions": [
        {"key": "k8s-app", "operator": "In", "values": ["kube-dns"]}]},
    "topologyKey": "kubernetes.io/hostname"}]}}
KUBEADM_DEFAULT = {"podAntiAffinity": {"preferredDuringSchedulingIgnoredDuringExecution": [{
    "podAffinityTerm": RULE["podAntiAffinity"]["requiredDuringSchedulingIgnoredDuringExecution"][0],
    "weight": 100}]}}


class FakeCluster:
    """Answers the kubectl calls sync_affinity makes and records patches."""

    def __init__(self, live, rule=RULE, rollout=True):
        self.live, self.rule, self.rollout = live, rule, rollout
        self.patches, self.undone = [], False

    def kubectl(self, kc, *args):
        if args[2:4] == ("get", "configmap"):
            if self.rule is None:
                raise cs.subprocess.CalledProcessError(1, "kubectl", stderr="NotFound")
            return json.dumps(self.rule)
        if args[2:4] == ("get", "deploy"):
            return json.dumps(self.live) if self.live else ""
        if args[2] == "patch":
            self.patches.append(json.loads(args[args.index("-p") + 1]))
            return ""
        if args[2:4] == ("rollout", "undo"):
            self.undone = True
            return ""
        raise AssertionError(f"unexpected kubectl call: {args}")


@pytest.fixture
def cluster(monkeypatch):
    def make(**kw):
        fake = FakeCluster(**kw)
        monkeypatch.setattr(cs, "kubectl", fake.kubectl)
        monkeypatch.setattr(cs, "dns_ok", lambda kc: (True, "3/3 pods resolve"))
        monkeypatch.setattr(cs, "rollout_ok", lambda kc: fake.rollout or fake.undone)
        return fake
    return make


def test_kubeadm_default_affinity_is_replaced_by_the_published_rule(cluster):
    fake = cluster(live=KUBEADM_DEFAULT)
    assert cs.sync_affinity("kubectl", dry_run=False) == "applied"
    assert fake.patches == [[{"op": "add", "path": "/spec/template/spec/affinity", "value": RULE}]]


def test_missing_affinity_is_added(cluster):
    fake = cluster(live=None)
    assert cs.sync_affinity("kubectl", dry_run=False) == "applied"
    assert fake.patches[0][0]["value"] == RULE


def test_matching_affinity_is_left_alone(cluster):
    fake = cluster(live=json.loads(json.dumps(RULE, sort_keys=True)))
    assert cs.sync_affinity("kubectl", dry_run=False) == "in-sync"
    assert fake.patches == []


def test_failed_rollout_is_rolled_back(cluster):
    fake = cluster(live=KUBEADM_DEFAULT, rollout=False)
    assert cs.sync_affinity("kubectl", dry_run=False) == "rolled-back"
    assert fake.undone


def test_no_published_rule_changes_nothing(cluster):
    fake = cluster(live=KUBEADM_DEFAULT, rule=None)
    assert cs.sync_affinity("kubectl", dry_run=False) == "no-source"
    assert fake.patches == []


def test_dry_run_reports_drift_without_patching(cluster):
    fake = cluster(live=KUBEADM_DEFAULT)
    assert cs.sync_affinity("kubectl", dry_run=True) == "drifted"
    assert fake.patches == []
