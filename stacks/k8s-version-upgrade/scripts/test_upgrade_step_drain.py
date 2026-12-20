"""drain_node() cordons before it deletes anything, and leaves CNPG alone.

Run: pytest stacks/k8s-version-upgrade/scripts/test_upgrade_step_drain.py

On 2026-11-02 predrain_unstick deleted the CNPG primary 7 s before node5 was
cordoned. The pod was recreated on a schedulable node and CNPG had to fail
over instead of switching over, which put every Postgres app into a crash
loop. CNPG switches over by itself once the primary's node is unschedulable,
so its PDBs must not be force-deleted.

The test extracts the two shell functions from upgrade-step.sh and runs them
in bash against a stub kubectl that records every call.
"""
import json
import pathlib
import re
import subprocess

SCRIPT = (pathlib.Path(__file__).parent / "upgrade-step.sh").read_text()

PDBS = {
    "items": [
        {   # single-replica app: blocks drain, must be deleted
            "metadata": {"namespace": "anubis", "name": "anubis"},
            "spec": {"selector": {"matchLabels": {"app": "anubis"}}},
            "status": {"disruptionsAllowed": 0},
        },
        {   # CNPG primary PDB: CNPG switches over on cordon, must be left alone
            "metadata": {"namespace": "dbaas", "name": "pg-cluster-v18-primary"},
            "spec": {"selector": {"matchLabels": {
                "cnpg.io/cluster": "pg-cluster-v18",
                "cnpg.io/instanceRole": "primary"}}},
            "status": {"disruptionsAllowed": 0},
        },
        {   # has headroom: not touched
            "metadata": {"namespace": "traefik", "name": "traefik"},
            "spec": {"selector": {"matchLabels": {"app": "traefik"}}},
            "status": {"disruptionsAllowed": 1},
        },
    ]
}

STUB = """#!/bin/bash
echo "$*" >> "$CALLS"
case "$*" in
  "get pdb -A -o json") cat "$PDB_JSON" ;;
  *"get pods"*"app=anubis"*) echo "pod/anubis-1" ;;
  *"get pods"*"cnpg.io/cluster=pg-cluster-v18"*) echo "pod/pg-cluster-v18-1" ;;
esac
exit 0
"""


def function(name: str) -> str:
    match = re.search(rf"^{name}\(\) \{{\n.*?^\}}\n", SCRIPT, re.S | re.M)
    assert match, f"{name}() missing from upgrade-step.sh"
    return match.group(0)


def run_drain(tmp_path: pathlib.Path, handoff: str = "") -> list[str]:
    stub = tmp_path / "kubectl"
    stub.write_text(STUB)
    stub.chmod(0o755)
    (tmp_path / "pdb.json").write_text(json.dumps(PDBS))
    calls = tmp_path / "calls"
    calls.touch()
    body = ('release_node_lock() { echo "release-lock" >> "$CALLS"; }\n'
            + handoff
            + function("predrain_unstick") + function("drain_node")
            + 'drain_node k8s-node5\necho "after-drain" >> "$CALLS"\n')
    subprocess.run(
        ["bash", "-c", body],
        check=True,
        timeout=30,
        env={"PATH": "/usr/bin:/bin", "KUBECTL": str(stub),
             "CALLS": str(calls), "PDB_JSON": str(tmp_path / "pdb.json")},
    )
    return calls.read_text().splitlines()


def test_cordon_comes_before_any_delete(tmp_path):
    calls = run_drain(tmp_path)
    cordon = [i for i, c in enumerate(calls) if c == "cordon k8s-node5"]
    deletes = [i for i, c in enumerate(calls) if " delete " in f" {c} "]
    assert cordon, calls
    assert deletes, calls
    assert cordon[0] < deletes[0], calls


def test_single_replica_pdb_pod_is_deleted(tmp_path):
    calls = run_drain(tmp_path)
    assert any("delete pod/anubis-1" in c for c in calls), calls


def test_cnpg_pods_are_left_to_cnpg_switchover(tmp_path):
    calls = run_drain(tmp_path)
    assert not any("pg-cluster-v18" in c for c in calls if "delete" in c), calls
    assert not any("cnpg.io/cluster" in c for c in calls), calls


def test_drain_still_runs(tmp_path):
    calls = run_drain(tmp_path)
    assert any(c.startswith("drain k8s-node5 ") for c in calls), calls


def test_node_lock_is_released_when_the_phase_exits(tmp_path):
    # The phase holds kured's node lock from before the drain until it exits.
    # drain_node swaps the EXIT trap for its watcher; it must leave the lock
    # release armed, not clear the trap.
    calls = run_drain(tmp_path)
    assert "release-lock" in calls, calls
    assert calls.index("release-lock") > calls.index("after-drain"), calls


def test_phases_take_the_node_lock_before_draining():
    for phase in ("phase_master", "phase_worker"):
        body = function(phase)
        assert "take_node_lock" in body, phase
        assert body.index("take_node_lock") < body.index("drain_node"), phase


HANDOFF = 'cloud_drain_handoff() { echo "handoff $1 $2" >> "$CALLS"; return %d; }\n'


def test_cloud_handoff_runs_after_cordon_and_before_any_eviction(tmp_path):
    calls = run_drain(tmp_path, HANDOFF % 0)
    handoff = calls.index("handoff k8s-node5 240")
    assert calls.index("cordon k8s-node5") < handoff, calls
    first_delete = min(i for i, c in enumerate(calls) if " delete " in f" {c} ")
    drain = next(i for i, c in enumerate(calls) if c.startswith("drain k8s-node5 "))
    assert handoff < first_delete and handoff < drain, calls


def test_an_incomplete_cloud_handoff_still_drains(tmp_path):
    calls = run_drain(tmp_path, HANDOFF % 1)
    assert "handoff k8s-node5 240" in calls, calls
    assert any(c.startswith("drain k8s-node5 ") for c in calls), calls


def test_without_the_handoff_library_the_drain_runs_as_before(tmp_path):
    calls = run_drain(tmp_path)
    assert not any(c.startswith("handoff") for c in calls), calls
    assert any(c.startswith("drain k8s-node5 ") for c in calls), calls


# 2026-12-20: CNPG looked for a switchover candidate once, at the cordon, while
# the only replica was still starting, and never looked again; the drain
# looped on the primary's PDB. drain_node now waits for CNPG to be ready
# before the cordon, and restarts the operator if a primary stays stuck.
def cnpg_env(tmp_path, clusters, primary_node):
    stub = tmp_path / "kubectl"
    stub.write_text(f"""#!/bin/bash
echo "$*" >> "$CALLS"
case "$*" in
  "get clusters.postgresql.cnpg.io -A -o json") cat "$CNPG_JSON" ;;
  *"get pod pg-cluster-v18-2 -o jsonpath"*) echo -n "{primary_node}" ;;
esac
exit 0
""")
    stub.chmod(0o755)
    (tmp_path / "cnpg.json").write_text(json.dumps({"items": clusters}))
    calls = tmp_path / "calls"
    calls.touch()
    return {"PATH": "/usr/bin:/bin", "KUBECTL": str(stub), "CALLS": str(calls),
            "CNPG_JSON": str(tmp_path / "cnpg.json"),
            "CNPG_NUDGE_STAMP": str(tmp_path / "stamp")}, calls


def cluster(ready, target="pg-cluster-v18-2"):
    return {"metadata": {"namespace": "dbaas", "name": "pg-cluster-v18"},
            "spec": {"instances": 2},
            "status": {"readyInstances": ready, "currentPrimary": "pg-cluster-v18-2",
                       "targetPrimary": target}}


def run_fn(env, body):
    funcs = (function("cnpg_clusters_json") + function("cnpg_wait_ready")
             + function("cnpg_switchover_nudge"))
    return subprocess.run(["bash", "-c", funcs + body], check=True, timeout=30,
                          env=env, capture_output=True, text=True).stdout


def test_nudge_restarts_operator_when_primary_stuck_on_node(tmp_path):
    env, calls = cnpg_env(tmp_path, [cluster(2)], "k8s-node3")
    run_fn(env, "cnpg_switchover_nudge k8s-node3\ncnpg_switchover_nudge k8s-node3\n")
    deletes = [c for c in calls.read_text().splitlines() if "delete pod" in c]
    assert deletes == ["-n cnpg-system delete pod -l app.kubernetes.io/name=cloudnative-pg --wait=false"]


def test_nudge_waits_for_replica_and_running_switchover(tmp_path):
    for clusters, node in (([cluster(1)], "k8s-node3"),
                           ([cluster(2, target="pg-cluster-v18-1")], "k8s-node3"),
                           ([cluster(2)], "k8s-node4")):
        env, calls = cnpg_env(tmp_path, clusters, node)
        run_fn(env, "cnpg_switchover_nudge k8s-node3\n")
        assert not any("delete" in c for c in calls.read_text().splitlines()), clusters
        calls.write_text("")


def test_wait_ready_returns_once_all_instances_ready(tmp_path):
    env, _ = cnpg_env(tmp_path, [cluster(2)], "k8s-node3")
    assert "waiting" not in run_fn(env, "cnpg_wait_ready 30\n")
