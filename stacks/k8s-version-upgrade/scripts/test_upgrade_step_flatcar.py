"""The upgrade chain upgrades Flatcar workers in place, not through apt.

Run: pytest stacks/k8s-version-upgrade/scripts/test_upgrade_step_flatcar.py

A Flatcar worker (stacks/k8s-flatcar-workers) has no apt: its kubelet comes
from the Flatcar sysext bakery's kubernetes extension. The worker phase must
run update_k8s_flatcar.sh on it (swap the extension, reboot), the apt-only
steps (containerd skew probe, apt repo rewrite) must skip it, and preflight
must hold while the target's extension is not published, so the chain never
upgrades the control plane and then stops at a Flatcar worker. Nodes are told
apart by the osImage the kubelet reports.
"""
import json
import pathlib
import re
import subprocess

HERE = pathlib.Path(__file__).parent
SCRIPT = (HERE / "upgrade-step.sh").read_text()
MAIN_TF = (HERE.parent / "main.tf").read_text()

OS = {
    "k8s-master": "Ubuntu 26.04 LTS",
    "k8s-node1": "Ubuntu 26.04 LTS",
    "k8s-node2": "Ubuntu 24.04.3 LTS",
    "k8s-node6": "Flatcar Container Linux by Kinvolk 4757.2.6 (Oklo)",
}
WORKERS = ["k8s-node2", "k8s-node6", "k8s-node1"]
SUMS = (
    "8f02abd9860885fd3017ff4a1680ee164b8d57854a1d1a0818fc8e01ae09bbf1  kubernetes-v1.35.12-x86-64.raw\n"
    "0000000000000000000000000000000000000000000000000000000000000000  kubernetes-v1.35.11-x86-64.raw\n"
)
FUNCS = ["worker_nodes", "all_nodes", "is_flatcar", "flatcar_nodes", "apt_nodes",
         "apt_worker_nodes", "node_update_script", "flatcar_sysext_published"]


def run(tmp_path: pathlib.Path, call: str) -> subprocess.CompletedProcess:
    """Runs `call` with the chain's node functions against stub kubectl and curl."""
    items = [{"metadata": {"name": n}, "status": {"nodeInfo": {"osImage": OS[n]}}} for n in OS]
    (tmp_path / "nodes.json").write_text(json.dumps({"items": items}))
    (tmp_path / "os").mkdir(exist_ok=True)
    for n, image in OS.items():
        (tmp_path / "os" / n).write_text(image)
    (tmp_path / "workers").write_text("\n".join(WORKERS) + "\n")
    (tmp_path / "SHA256SUMS").write_text(SUMS)
    kubectl = tmp_path / "kubectl"
    kubectl.write_text(
        '#!/bin/bash\n'
        'if [ "$1 $2" = "get nodes" ]; then\n'
        '  j=; for a in "$@"; do [ "$a" = json ] && j=1; done\n'
        '  if [ -n "$j" ]; then cat "$D/nodes.json"; else cat "$D/workers"; fi\n'
        'elif [ "$1 $2" = "get node" ]; then cat "$D/os/$3"; fi\n')
    kubectl.chmod(0o755)
    curl = tmp_path / "curl"
    curl.write_text('#!/bin/bash\ncat "$D/SHA256SUMS"\n')
    curl.chmod(0o755)
    defs = []
    for name in FUNCS:
        m = re.search(rf"^{name}\(\) \{{.*?\}}$", SCRIPT, re.S | re.M)
        assert m, f"{name}() missing from upgrade-step.sh"
        defs.append(m.group(0))
    prelude = (f"KUBECTL={kubectl}\nUPDATE_K8S_SH=/scripts/update_k8s.sh\n"
               "UPDATE_K8S_FLATCAR_SH=/scripts/update_k8s_flatcar.sh\nSYSEXT_SUMS_URL=stub\n")
    return subprocess.run(
        ["bash", "-c", prelude + "\n".join(defs) + "\n" + call],
        env={"D": str(tmp_path), "PATH": f"{tmp_path}:/usr/bin:/bin"},
        capture_output=True, text=True,
    )


def test_flatcar_workers_are_in_the_worker_sequence(tmp_path):
    assert run(tmp_path, "worker_nodes").stdout.split() == ["k8s-node1", "k8s-node2", "k8s-node6"]


def test_apt_only_lists_skip_flatcar(tmp_path):
    assert run(tmp_path, "apt_nodes").stdout.split() == ["k8s-master", "k8s-node1", "k8s-node2"]
    assert run(tmp_path, "apt_worker_nodes").stdout.split() == ["k8s-node1", "k8s-node2"]
    assert run(tmp_path, "flatcar_nodes").stdout.split() == ["k8s-node6"]


def test_flatcar_worker_gets_the_sysext_script(tmp_path):
    assert run(tmp_path, "node_update_script k8s-node6").stdout.strip() == "/scripts/update_k8s_flatcar.sh"
    assert run(tmp_path, "node_update_script k8s-node2").stdout.strip() == "/scripts/update_k8s.sh"


def test_sysext_publication_check(tmp_path):
    assert run(tmp_path, "flatcar_sysext_published 1.35.12").returncode == 0
    assert run(tmp_path, "flatcar_sysext_published 1.35.7").returncode == 1


def test_steps_use_the_right_lists():
    containerd_probe = SCRIPT[SCRIPT.index("Containerd skew fix"):SCRIPT.index("Apt repo URL rewrite")]
    assert "done < <(apt_worker_nodes)" in containerd_probe
    apt_rewrite = SCRIPT[SCRIPT.index("Apt repo URL rewrite"):SCRIPT.index("Preflight clean.")]
    assert "done < <(apt_nodes)" in apt_rewrite
    worker = SCRIPT[SCRIPT.index("phase_worker() {"):SCRIPT.index("phase_postflight() {")]
    assert 'script=$(node_update_script "$TARGET_NODE")' in worker
    assert "wait_for_new_boot" in worker
    preflight = SCRIPT[SCRIPT.index("phase_preflight() {"):SCRIPT.index("phase_master() {")]
    hold = preflight.index("flatcar_sysext_published")
    assert hold < preflight.index("# 1. All nodes Ready"), "the hold must come before any mutation"


def test_detection_and_postflight_count_flatcar_workers():
    detection = MAIN_TF[MAIN_TF.index("RUNNING=$("):][:400]
    assert "Flatcar" not in detection
    postflight = SCRIPT[SCRIPT.index("All nodes at target."):][:600]
    assert "Flatcar" not in postflight
    assert '"update_k8s_flatcar.sh"' in MAIN_TF
