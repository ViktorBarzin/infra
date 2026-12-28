"""The upgrade chain leaves Flatcar workers out of its apt upgrades.

Run: pytest stacks/k8s-version-upgrade/scripts/test_upgrade_step_flatcar.py

A Flatcar worker (stacks/k8s-flatcar-workers) has no apt and takes its kubelet
from a pinned sysext; it moves to a new version when that stack is bumped and
the worker rebuilt. If the chain counted it, the worker loop would drain it and
then fail on apt, and postflight and the weekly detection would see its older
kubelet. It is matched by the osImage the kubelet reports, so no label can be
forgotten. It still counts in the readiness gates, and K8sVersionSkew fires
while it lags.
"""
import json
import pathlib
import re
import subprocess

HERE = pathlib.Path(__file__).parent
SCRIPT = (HERE / "upgrade-step.sh").read_text()
MAIN_TF = (HERE.parent / "main.tf").read_text()

NODES = {"items": [
    {"metadata": {"name": "k8s-node2"},
     "status": {"nodeInfo": {"osImage": "Ubuntu 24.04.3 LTS", "kubeletVersion": "v1.35.13"}}},
    {"metadata": {"name": "k8s-node6"},
     "status": {"nodeInfo": {"osImage": "Flatcar Container Linux by Kinvolk 4757.2.6 (Oklo)",
                             "kubeletVersion": "v1.35.12"}}},
    {"metadata": {"name": "k8s-node1"},
     "status": {"nodeInfo": {"osImage": "Ubuntu 26.04 LTS", "kubeletVersion": "v1.35.13"}}},
]}


def run_function(tmp_path: pathlib.Path, name: str, body: str, call: str) -> str:
    stub = tmp_path / "kubectl"
    (tmp_path / "nodes.json").write_text(json.dumps(NODES))
    stub.write_text('#!/bin/bash\ncat "$NODES_JSON"\n')
    stub.chmod(0o755)
    func = re.search(rf"^{name}\(\) \{{.*?\}}$", body, re.S | re.M)
    assert func, f"{name}() missing"
    return subprocess.run(
        ["bash", "-c", f"KUBECTL={stub}\n{func.group(0)}\n{call}"],
        env={"NODES_JSON": str(tmp_path / "nodes.json"), "PATH": "/usr/bin:/bin"},
        capture_output=True, text=True, check=True,
    ).stdout


def test_worker_nodes_skips_flatcar(tmp_path: pathlib.Path):
    out = run_function(tmp_path, "worker_nodes", SCRIPT, "worker_nodes")
    assert out.split() == ["k8s-node1", "k8s-node2"]


def test_apt_kubelet_versions_skips_flatcar(tmp_path: pathlib.Path):
    out = run_function(tmp_path, "apt_kubelet_versions", SCRIPT, "apt_kubelet_versions")
    assert sorted(out.split()) == ["k8s-node1:v1.35.13", "k8s-node2:v1.35.13"]


def test_postflight_and_detection_use_the_flatcar_filter():
    postflight = SCRIPT[SCRIPT.index("All nodes at target."):]
    assert "versions=$(apt_kubelet_versions)" in postflight[:600]
    detection = MAIN_TF[MAIN_TF.index("RUNNING=$("):][:600]
    assert 'startswith("Flatcar")' in detection
