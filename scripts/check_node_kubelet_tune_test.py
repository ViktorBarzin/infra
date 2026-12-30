#!/usr/bin/env python3
"""Unit tests for which nodes scripts/check-node-kubelet-tune reads.

Run: python3 scripts/check_node_kubelet_tune_test.py

An Opportunistic worker (label node-role.viktorbarzin.me/opportunistic=true,
ADR-0045) is offline for days by design. While it is NotReady its kubelet
cannot answer /configz, and counting it as unreachable made the hourly drift
check report "could not check" (K8sNodeDriftCheckFailing). Such a node is
skipped while it is offline and checked like any other node while it is Ready.
"""
import importlib.machinery
import importlib.util
import os
import unittest

_HERE = os.path.dirname(os.path.abspath(__file__))
_loader = importlib.machinery.SourceFileLoader(
    "check_node_kubelet_tune", os.path.join(_HERE, "check-node-kubelet-tune")
)
_spec = importlib.util.spec_from_loader(_loader.name, _loader)
tune = importlib.util.module_from_spec(_spec)
_loader.exec_module(tune)

OPP = "node-role.viktorbarzin.me/opportunistic"


def node(name, ready, labels=None):
    return {
        "metadata": {"name": name, "labels": labels or {}},
        "status": {"conditions": [
            {"type": "MemoryPressure", "status": "False"},
            {"type": "Ready", "status": "True" if ready else "Unknown"},
        ]},
    }


class NodesToCheck(unittest.TestCase):
    def test_offline_opportunistic_node_is_skipped(self):
        nodes = [node("k8s-node1", True), node("dell-worker", False, {OPP: "true"})]
        self.assertEqual(tune.nodes_to_check(nodes), (["k8s-node1"], ["dell-worker"]))

    def test_ready_opportunistic_node_is_checked(self):
        nodes = [node("k8s-node1", True), node("dell-worker", True, {OPP: "true"})]
        self.assertEqual(tune.nodes_to_check(nodes), (["k8s-node1", "dell-worker"], []))

    def test_notready_ordinary_node_is_still_checked(self):
        # A regular node that is down must stay visible as unreachable.
        nodes = [node("k8s-node2", False)]
        self.assertEqual(tune.nodes_to_check(nodes), (["k8s-node2"], []))

    def test_label_with_other_value_does_not_skip(self):
        nodes = [node("k8s-node3", False, {OPP: "false"})]
        self.assertEqual(tune.nodes_to_check(nodes), (["k8s-node3"], []))

    def test_node_without_conditions_counts_as_not_ready(self):
        n = {"metadata": {"name": "dell-worker", "labels": {OPP: "true"}}, "status": {}}
        self.assertEqual(tune.nodes_to_check([n]), ([], ["dell-worker"]))



def full_cfg(eviction):
    """A kubelet config that passes every row except what eviction decides."""
    return {
        "allowedUnsafeSysctls": ["net.ipv4.ip_forward"],
        "memorySwap": {"swapBehavior": "LimitedSwap"},
        "serializeImagePulls": True,
        "imageMaximumGCAge": "168h",
        "shutdownGracePeriodByPodPriority": [
            {"priority": p, "shutdownGracePeriodSeconds": s} for p, s in tune.SHUTDOWN_LADDER
        ],
        "imageGCHighThresholdPercent": 80,
        "imageGCLowThresholdPercent": 75,
        "crashLoopBackOff": {"maxContainerRestartPeriod": "1m0s"},
        "nodeLeaseDurationSeconds": 80,
        "evictionHard": eviction,
    }


class PerNodeEvictionHard(unittest.TestCase):
    """twin.placement / design section 2: dell-worker carries its own evictionHard
    (playbooks/host_vars/dell-worker.yml, kubelet_node_overrides), so the checker
    must expect that on dell-worker and the cluster values everywhere else."""

    def test_dell_worker_with_override_is_ok(self):
        cfg = full_cfg(dict(tune.NODE_EVICTION_HARD["dell-worker"]))
        self.assertEqual(tune.missing_keys("dell-worker", cfg), [])

    def test_dell_worker_with_cluster_defaults_is_drifted(self):
        cfg = full_cfg(dict(tune.EVICTION_HARD))
        self.assertEqual(tune.missing_keys("dell-worker", cfg), ["evictionHard"])

    def test_ordinary_node_keeps_cluster_values(self):
        self.assertEqual(tune.missing_keys("k8s-node1", full_cfg(dict(tune.EVICTION_HARD))), [])
        cfg = full_cfg(dict(tune.NODE_EVICTION_HARD["dell-worker"]))
        self.assertEqual(tune.missing_keys("k8s-node1", cfg), ["evictionHard"])

    def test_override_table_matches_host_vars(self):
        import yaml  # devvm has PyYAML; the checker itself stays stdlib-only
        for name, want in tune.NODE_EVICTION_HARD.items():
            path = os.path.join(_HERE, "..", "playbooks", "host_vars", "%s.yml" % name)
            with open(path) as f:
                hv = yaml.safe_load(f)
            got = {**tune.EVICTION_HARD, **hv["kubelet_node_overrides"]["evictionHard"]}
            self.assertEqual(got, want, name)


class ImageGcCopiesAgree(unittest.TestCase):
    """The image-GC pair lives in three places: the playbook (master, node1),
    the kubelet-config ConfigMap (every kubeadm join and upgrade, so every
    Flatcar worker) and this checker. A partial edit leaves the nodes split and
    shows up only as drift after the next upgrade."""

    def _read(self, rel, pattern):
        import re
        with open(os.path.join(_HERE, "..", rel)) as f:
            text = f.read()
        return {k: int(v) for k, v in re.findall(pattern, text, re.M)}

    def test_playbook_configmap_and_checker_agree(self):
        keys = ["imageGCHighThresholdPercent", "imageGCLowThresholdPercent"]
        playbook = self._read("playbooks/k8s-node-tuning.yml", r"^\s+(imageGC\w+ThresholdPercent):\s*(\d+)\s*$")
        configmap = self._read("stacks/rbac/modules/rbac/kubelet-config-tuning.tf", r"^\s+(imageGC\w+ThresholdPercent)\s*=\s*(\d+)\s*$")
        self.assertEqual(sorted(playbook), keys)
        self.assertEqual(playbook, configmap)
        for key, value in playbook.items():
            self.assertTrue(tune.EXPECTED[key]({key: value}), key)
            self.assertFalse(tune.EXPECTED[key]({key: value + 5}), key)


class NodeMonitorGracePeriod(unittest.TestCase):
    """The controller-manager marks a node NotReady when its Lease has not been
    renewed for --node-monitor-grace-period. kubelets renew every
    nodeLeaseDurationSeconds / 4, so a grace under 4 renewals makes a healthy
    node flap NotReady on one slow etcd write. The check fails below 4x."""

    def test_durations(self):
        for text, secs in [("100s", 100), ("50s", 50), ("1m40s", 100), ("2m", 120),
                           ("1h0m0s", 3600), ("1.5s", 1.5), ("500ms", 0.5)]:
            self.assertEqual(tune.parse_duration(text), secs, text)
        with self.assertRaises(ValueError):
            tune.parse_duration("100")

    def test_grace_read_from_the_controller_manager_command(self):
        cmd = ["kube-controller-manager", "--leader-elect=false", "--node-monitor-grace-period=100s"]
        self.assertEqual(tune.kcm_grace_seconds(cmd), 100)

    def test_absent_flag_means_the_50s_default(self):
        self.assertEqual(tune.kcm_grace_seconds(["kube-controller-manager", "--leader-elect=false"]), 50)

    def test_lease_80_with_grace_100_is_ok(self):
        cfg = full_cfg(dict(tune.EVICTION_HARD))
        cfg["nodeLeaseDurationSeconds"] = 80
        self.assertNotIn(tune.GRACE_ROW, tune.missing_keys("k8s-node1", cfg, grace=100))

    def test_lease_80_with_default_grace_is_drifted(self):
        # A kubeadm upgrade that drops the flag while the kubelets keep 80 s.
        cfg = full_cfg(dict(tune.EVICTION_HARD))
        cfg["nodeLeaseDurationSeconds"] = 80
        self.assertIn(tune.GRACE_ROW, tune.missing_keys("k8s-node1", cfg, grace=50))

    def test_lease_40_with_default_grace_is_ok(self):
        cfg = full_cfg(dict(tune.EVICTION_HARD))
        cfg["nodeLeaseDurationSeconds"] = 40
        self.assertNotIn(tune.GRACE_ROW, tune.missing_keys("k8s-node1", cfg, grace=50))

    def test_exactly_four_renewals_is_ok(self):
        cfg = full_cfg(dict(tune.EVICTION_HARD))
        cfg["nodeLeaseDurationSeconds"] = 100
        self.assertNotIn(tune.GRACE_ROW, tune.missing_keys("k8s-node1", cfg, grace=100))


class TerminatedPodGcThreshold(unittest.TestCase):
    """kube-controller-manager deletes terminated pods above
    --terminated-pod-gc-threshold. The default, 12500, let 4,996 Evicted pods
    pile up on 2026-06-24, and since 2026-12-30 no Symptom guard cleans them
    up, so a kubeadm upgrade that drops the flag must show as drift."""

    BASE = ["kube-controller-manager", "--leader-elect=false", "--node-monitor-grace-period=100s"]

    def test_flag_at_declared_value_is_ok(self):
        cmd = self.BASE + ["--terminated-pod-gc-threshold=%s" % tune.KCM_GC_THRESHOLD]
        self.assertEqual(tune.kcm_missing(cmd), [])

    def test_absent_flag_is_drifted(self):
        self.assertEqual(tune.kcm_missing(self.BASE), [tune.GC_ROW])

    def test_other_value_is_drifted(self):
        cmd = self.BASE + ["--terminated-pod-gc-threshold=12500"]
        self.assertEqual(tune.kcm_missing(cmd), [tune.GC_ROW])

    def test_checker_matches_the_terraform_that_sets_it(self):
        import re
        path = os.path.join(_HERE, "..", "stacks", "rbac", "modules", "rbac", "leader-election-tuning.tf")
        with open(path) as f:
            values = re.findall(r'^\s+"terminated-pod-gc-threshold"\s*=\s*"(\d+)"\s*$', f.read(), re.M)
        self.assertEqual(values, [tune.KCM_GC_THRESHOLD])


if __name__ == "__main__":
    unittest.main()
