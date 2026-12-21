"""halt_on_alert_query() ignores the drained node's own KubeletRunningContainersDrop.

Run: pytest stacks/k8s-version-upgrade/scripts/test_upgrade_step_gate.py

On 2026-12-20 the worker soak for k8s-node2 aborted on the first check
because KubeletRunningContainersDrop was firing for k8s-node2 itself: the
phase had just drained it. The test extracts halt_on_alert_query from
upgrade-step.sh and runs it in bash against a stub curl that returns a fixed
Prometheus /api/v1/alerts body.
"""
import json
import pathlib
import re
import subprocess

SCRIPT = (pathlib.Path(__file__).parent / "upgrade-step.sh").read_text()
GATE = re.search(r"^UPGRADE_GATE_ALERTS=(?:.*\\\n)*.*\n", SCRIPT, re.M).group(0)


def function(name: str) -> str:
    match = re.search(rf"^{name}\(\) \{{\n.*?^\}}\n", SCRIPT, re.S | re.M)
    assert match, f"{name}() missing from upgrade-step.sh"
    return match.group(0)


def alert(name: str, instance: str, severity: str = "critical", state: str = "firing") -> dict:
    return {"state": state, "labels": {"alertname": name, "instance": instance, "severity": severity}}


def gate(tmp_path: pathlib.Path, alerts: list[dict], *args: str) -> list[str]:
    body = tmp_path / "alerts.json"
    body.write_text(json.dumps({"data": {"alerts": alerts}}))
    curl = tmp_path / "curl"
    curl.write_text(f'#!/bin/bash\ncat "{body}"\n')
    curl.chmod(0o755)
    script = (
        "set -euo pipefail\nPROM=http://prom\n" + GATE
        + function("halt_on_alert_query")
        + 'halt_on_alert_query "$UPGRADE_GATE_ALERTS" ' + " ".join(f'"{a}"' for a in args) + "\n"
    )
    out = subprocess.run(
        ["bash", "-c", script], capture_output=True, text=True, check=True,
        env={"PATH": f"{tmp_path}:/usr/bin:/bin"},
    )
    return [line for line in out.stdout.splitlines() if line]


def test_drained_nodes_own_drop_does_not_block(tmp_path):
    alerts = [alert("KubeletRunningContainersDrop", "k8s-node2")]
    assert gate(tmp_path, alerts, "k8s-node2") == []


def test_drop_on_another_node_still_blocks(tmp_path):
    alerts = [alert("KubeletRunningContainersDrop", "k8s-node3")]
    assert gate(tmp_path, alerts, "k8s-node2") == ["KubeletRunningContainersDrop"]


def test_other_gate_alerts_on_the_drained_node_still_block(tmp_path):
    alerts = [alert("NodeNotReady", "k8s-node2"), alert("KubeletRunningContainersDrop", "k8s-node2")]
    assert gate(tmp_path, alerts, "k8s-node2") == ["NodeNotReady"]


def test_without_a_drained_node_every_drop_blocks(tmp_path):
    alerts = [alert("KubeletRunningContainersDrop", "k8s-node2")]
    assert gate(tmp_path, alerts) == ["KubeletRunningContainersDrop"]


def test_non_gate_and_non_critical_alerts_are_ignored(tmp_path):
    alerts = [alert("BankSyncConsentExpired", "x"), alert("NodeNotReady", "k8s-node1", severity="warning"),
              alert("NodeNotReady", "k8s-node1", state="pending")]
    assert gate(tmp_path, alerts, "k8s-node2") == []
