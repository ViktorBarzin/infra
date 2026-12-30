"""etcd-exec-guard: refuse `etcdctl watch` through `kubectl exec`. The BLOCK
commands are the agent commands that left watches running in the etcd container
on 2026-12-27 and 12-28 (claude.blocks, session 3127a37d), TLS flags shortened."""
import importlib.util
import json
import os
import pathlib
import subprocess
import sys

import pytest

HERE = pathlib.Path(__file__).parent
SCRIPT = HERE / "etcd-exec-guard.py"
spec = importlib.util.spec_from_file_location("etcd_exec_guard", SCRIPT)
g = importlib.util.module_from_spec(spec)
spec.loader.exec_module(g)

TLS = "--endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt"

BLOCK = [
    f"mkdir -p /tmp/etcdw && timeout 120 kubectl -n kube-system exec etcd-k8s-master -- etcdctl {TLS} watch --prefix / -w json > /tmp/etcdw/watch.json 2>/tmp/etcdw/err.txt; echo done",
    f"cd /tmp/node-iops && E='kubectl -n kube-system exec etcd-k8s-master -- etcdctl {TLS}'; timeout 6 $E watch --prefix / -w json 2>/dev/null | head -c 3000; $E endpoint status -w json",
    f"cd /tmp/etcd-finish && E=(kubectl -n kube-system exec etcd-k8s-master -- etcdctl {TLS}); date -u; timeout 120 \"${{E[@]}}\" watch --prefix / -w json 2>/dev/null | jq -c . > w.ndjson",
    f"mkdir -p /tmp/u1b && cat > /tmp/u1b/measure.sh <<'EOF'\n#!/usr/bin/env bash\nset -u\nE=(kubectl -n kube-system exec etcd-k8s-master -- etcdctl {TLS})\ntimeout $2 \"${{E[@]}}\" watch --prefix / -w json > out.json\nEOF\nchmod +x /tmp/u1b/measure.sh",
    f"kubectl exec -it -n kube-system etcd-k8s-master -- etcdctl {TLS} watch --prefix /registry/leases",
    f"bash -c 'kubectl -n kube-system exec etcd-k8s-master -- etcdctl watch /x'",
]

ALLOW = [
    f"E=(kubectl -n kube-system exec etcd-k8s-master -- etcdctl {TLS}); \"${{E[@]}}\" endpoint status -w json",
    "grep -c 'etcdctl watch' docs/agents/known-issues.md",
    "git commit -q -F - <<'EOF'\nStop leaving etcdctl watch processes behind\n\nAgents ran them through kubectl exec.\nEOF",
    "homelab etcd watch --seconds 120 --prefix /registry/leases",
    "kubectl -n kube-system exec etcd-k8s-master -- etcdctl endpoint status -w json",
    "kubectl get pods -w",
    "echo 'unbalanced",
]


@pytest.mark.parametrize("cmd", BLOCK)
def test_blocks(cmd):
    assert g.check(cmd), cmd


@pytest.mark.parametrize("cmd", ALLOW)
def test_allows(cmd):
    assert g.check(cmd) is None, cmd


def test_blocks_a_script_it_runs(tmp_path):
    s = tmp_path / "capture.sh"
    s.write_text(f"#!/usr/bin/env bash\nE=(kubectl -n kube-system exec etcd-k8s-master -- etcdctl {TLS})\n"
                 "timeout \"$2\" \"${E[@]}\" watch --prefix / -w json > \"$D/etcd.json\" &\nwait\n")
    assert g.check(f"bash {s} w1 600")
    assert g.check("./capture.sh w1 600", cwd=str(tmp_path))


def test_allows_a_script_without_a_watch(tmp_path):
    s = tmp_path / "status.sh"
    s.write_text(f"E=(kubectl -n kube-system exec etcd-k8s-master -- etcdctl {TLS})\n\"${{E[@]}}\" endpoint status\n")
    assert g.check(f"bash {s}") is None


def _run(cmd, harness="claude"):
    env = dict(os.environ, AGENT_HOOKS_HARNESS=harness)
    return subprocess.run([sys.executable, str(SCRIPT)], input=json.dumps(
        {"tool_name": "Bash", "tool_input": {"command": cmd}}), text=True,
        capture_output=True, env=env)


def test_hook_protocol():
    r = _run(BLOCK[0])
    assert r.returncode == 2 and "homelab etcd watch" in r.stderr
    r = _run(BLOCK[0], "codex")
    assert r.returncode == 0 and json.loads(r.stdout)["hookSpecificOutput"]["permissionDecision"] == "deny"
    assert _run(ALLOW[0]).returncode == 0
