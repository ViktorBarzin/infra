"""Tests for blast-radius.py, the PreToolUse(Bash) Blast radius note.

Spec: specs/009-service-graph/spec.md, requirements hook.* and outcomes
outcome.no-noise and outcome.hook-fast. The graph comes from the shared
contract fixture, served by a local http.server thread the way the aggregator
serves it: an ETag on every 200 and a 304 for a matching If-None-Match.

Two properties matter most. **Silence**: a note on a read-only command is
noise, and a hook that cries wolf gets ignored. **Harmlessness**: the hook only
informs; whatever goes wrong, it exits 0 and the command runs.
"""
import copy
import hashlib
import http.server
import importlib.util
import json
import os
import re
import statistics
import subprocess
import sys
import threading
import time
from collections.abc import Iterator
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
HOOK = HERE / "blast-radius.py"
REPO = HERE.parents[2]
GRAPH_FIXTURE = REPO / "specs" / "009-service-graph" / "contracts" / "graph.example.json"

_spec = importlib.util.spec_from_file_location("blast_radius", HOOK)
assert _spec is not None and _spec.loader is not None
blast_radius = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(blast_radius)


def contract_graph() -> dict[str, object]:
    return json.loads(GRAPH_FIXTURE.read_text())


class GraphServer:
    """The aggregator's GET /v1/graph, with switches for the failure cases."""

    def __init__(self) -> None:
        self.body = b""
        self.mode = "ok"            # ok | down | slow
        self.requests: list[dict[str, str]] = []
        self.set_graph(contract_graph())
        server = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                server.requests.append({"path": self.path,
                                        "if_none_match": self.headers.get("If-None-Match", "")})
                if server.mode == "slow":
                    time.sleep(3)
                if server.mode == "down":
                    self.send_response(503)
                    self.end_headers()
                    return
                etag = server.etag
                if self.headers.get("If-None-Match") == etag:
                    self.send_response(304)
                    self.send_header("ETag", etag)
                    self.end_headers()
                    return
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("ETag", etag)
                self.send_header("Content-Length", str(len(server.body)))
                self.end_headers()
                self.wfile.write(server.body)

            def log_message(self, format: str, *args: object) -> None:
                pass

        self.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.httpd.daemon_threads = True
        self.url = f"http://127.0.0.1:{self.httpd.server_address[1]}/v1/graph"
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    def set_graph(self, graph: dict[str, object]) -> None:
        self.body = json.dumps(graph).encode()
        self.etag = '"' + hashlib.sha256(self.body).hexdigest()[:32] + '"'

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()


@pytest.fixture
def server() -> Iterator[GraphServer]:
    s = GraphServer()
    yield s
    s.close()


@pytest.fixture
def env(tmp_path: Path, server: GraphServer) -> dict[str, str]:
    e = dict(os.environ)
    e["XDG_CACHE_HOME"] = str(tmp_path / "cache")
    e["SERVICE_GRAPH_URL"] = server.url
    return e


def run(command: str, env: dict[str, str], cwd: str = "/home/alice/code",
        raw: str | None = None) -> tuple[str, float]:
    """Run the hook as the harness does; return stdout and wall time."""
    payload = {"session_id": "s", "hook_event_name": "PreToolUse", "cwd": cwd,
               "tool_name": "Bash", "tool_input": {"command": command}}
    start = time.monotonic()
    proc = subprocess.run([sys.executable, str(HOOK)],
                          input=json.dumps(payload) if raw is None else raw,
                          text=True, capture_output=True, timeout=15, env=env)
    took = time.monotonic() - start
    assert proc.returncode == 0, proc.stderr
    assert proc.stderr == ""
    return proc.stdout.strip(), took


def note(command: str, env: dict[str, str], cwd: str = "/home/alice/code") -> str:
    out, _ = run(command, env, cwd)
    assert out, f"no note for {command!r}"
    body = json.loads(out)
    assert body == {"hookSpecificOutput": {"hookEventName": "PreToolUse",
                                           "additionalContext": body["hookSpecificOutput"]["additionalContext"]}}
    context = body["hookSpecificOutput"]["additionalContext"]
    assert isinstance(context, str)
    return context


def big_dbaas_graph() -> dict[str, object]:
    """immich, forgejo and 21 more Services depend on dbaas (spec US1 scenario 1)."""
    graph = copy.deepcopy(contract_graph())
    edges = graph["edges"]
    assert isinstance(edges, list)
    have = {e["src"] for e in edges if e["dst"] == "dbaas"}
    extra = [f"app{i:02d}" for i in range(23 - len(have))]
    for name in extra:
        edges.append({"src": name, "dst": "dbaas", "kinds": ["declared", "live"], "via": ["database"]})
    edges.sort(key=lambda e: (e["src"], e["dst"]))
    return graph


# --------------------------------------------------------------------------- #
# The note (hook.note, US1).
# --------------------------------------------------------------------------- #
def test_hook_note_us1_scenario1_caps_at_15_and_counts_the_rest(server: GraphServer, env: dict[str, str]) -> None:
    """hook.note, US1 scenario 1: 23 Dependents of dbaas, 15 listed with kinds,
    the count of the rest, the second-hop count and the graph's age."""
    server.set_graph(big_dbaas_graph())
    text = note("kubectl -n dbaas rollout restart statefulset/mysql", env)
    assert "dbaas" in text
    assert "23 direct Dependents" in text
    listed = re.findall(r"^- (\S+): ", text, re.MULTILINE)
    assert len(listed) == 15
    assert "forgejo: declared, live, observed (via database)" in text
    assert "and 8 more" in text
    # Second hop: redis (through vault) and traefik (through authentik, immich, vault).
    assert "2 more Services depend on those (second hop)" in text
    assert re.search(r"Graph age: \d+[dhm]", text)


def test_hook_note_contract_dependents_and_second_hop(server: GraphServer, env: dict[str, str]) -> None:
    """hook.note: on the contract graph dbaas has 7 Dependents at hop 1 and
    redis and traefik at hop 2; dbaas itself is excluded. The Dependents with
    the most edge kinds come first, then by name."""
    text = note("kubectl delete pod mysql-0 -n dbaas", env)
    listed = re.findall(r"^- (\S+): ", text, re.MULTILINE)
    assert listed == ["forgejo", "monitoring", "nextcloud",
                      "authentik", "immich", "p-fleet-boot", "vault"]
    assert not re.search(r"^- and \d+ more", text, re.MULTILINE)
    assert "- authentik: declared, live (via authentik)" not in text  # authentik -> dbaas is observed
    assert "- authentik: observed" in text
    assert "2 more Services depend on those (second hop)" in text


def test_hook_note_us1_scenario5_no_dependents_adds_nothing(server: GraphServer, env: dict[str, str]) -> None:
    """US1 scenario 5: navidrome has no Dependents, so the hook adds nothing."""
    out, _ = run("kubectl -n navidrome delete pod navidrome-0", env)
    assert out == ""


# --------------------------------------------------------------------------- #
# Never a decision (hook.inform-only).
# --------------------------------------------------------------------------- #
def test_hook_inform_only_output_carries_no_decision(server: GraphServer, env: dict[str, str]) -> None:
    """hook.inform-only: only additionalContext, never permissionDecision."""
    out, _ = run("kubectl -n vault rollout restart statefulset/vault", env)
    body = json.loads(out)
    assert set(body) == {"hookSpecificOutput"}
    assert set(body["hookSpecificOutput"]) == {"hookEventName", "additionalContext"}
    assert "permissionDecision" not in out and "decision" not in body


@pytest.mark.parametrize("raw", ["", "not json", "[]", "null", '{"tool_name": "Bash"}',
                                 '{"tool_name": "Bash", "tool_input": {"command": 7}}'])
def test_hook_inform_only_malformed_input_exits_quietly(raw: str, env: dict[str, str]) -> None:
    """hook.inform-only: any failure exits 0 with no output."""
    out, _ = run("", env, raw=raw)
    assert out == ""


def test_hook_inform_only_unbalanced_quotes_exit_quietly(server: GraphServer, env: dict[str, str]) -> None:
    """hook.inform-only: a command shlex cannot parse is let through silently."""
    out, _ = run("kubectl -n dbaas delete pod 'x", env)
    assert out == ""


def test_hook_inform_only_a_corrupt_graph_exits_quietly(server: GraphServer, env: dict[str, str]) -> None:
    """hook.inform-only: a graph body of the wrong shape adds nothing."""
    server.body = b'{"edges": "nope"}'
    out, _ = run("kubectl -n dbaas delete pod x", env)
    assert out == ""


def test_other_tools_are_ignored(server: GraphServer, env: dict[str, str]) -> None:
    payload = {"tool_name": "Read", "tool_input": {"command": "kubectl -n dbaas delete pod x"}}
    out, _ = run("", env, raw=json.dumps(payload))
    assert out == "" and server.requests == []


# --------------------------------------------------------------------------- #
# Targets (hook.targets, US1 scenario 2).
# --------------------------------------------------------------------------- #
@pytest.mark.parametrize("command", ["homelab tf apply immich", "scripts/tg apply immich",
                                     "homelab tf destroy stacks/immich/",
                                     "/home/alice/code/infra/scripts/tg apply --non-interactive immich"])
def test_hook_targets_us1_scenario2_stack_maps_to_its_namespaces(
        command: str, server: GraphServer, env: dict[str, str]) -> None:
    """hook.targets, US1 scenario 2: a stack is its namespaces in stack_namespaces."""
    text = note(command, env)
    assert "immich has 1 direct Dependent" in text
    assert "- traefik: observed" in text


def test_hook_targets_stack_with_two_namespaces(server: GraphServer, env: dict[str, str]) -> None:
    """hook.targets: dbaas owns dbaas and pg-restore-test; each Service with
    Dependents gets a section, and one with none is left out."""
    text = note("homelab tf apply dbaas", env)
    assert "dbaas has 7 direct Dependents" in text
    assert "pg-restore-test" not in text


def test_hook_targets_tg_takes_the_stack_from_the_working_directory(
        server: GraphServer, env: dict[str, str]) -> None:
    """hook.targets: scripts/tg reads its stack from cwd, after any cd in the command."""
    text = note("cd stacks/vault && ../../scripts/tg apply --non-interactive", env,
                cwd="/home/alice/code/infra")
    assert "vault has " in text
    text = note("scripts/tg apply", env, cwd="/home/alice/code/infra/stacks/authentik")
    assert "authentik has " in text


def test_hook_targets_a_stack_missing_from_the_graph_uses_its_name(
        server: GraphServer, env: dict[str, str]) -> None:
    """hook.targets: a stack not yet in stack_namespaces adds nothing unless a
    Service of the same name has Dependents."""
    out, _ = run("homelab tf apply some-new-stack", env)
    assert out == ""


@pytest.mark.parametrize("command,target", [
    ("kubectl -n dbaas rollout restart statefulset/mysql", "dbaas"),
    ("kubectl --namespace=forgejo delete pod forgejo-0", "forgejo"),
    ("kubectl --namespace forgejo scale deploy forgejo --replicas 0", "forgejo"),
    ("kubectl scale deploy x --replicas=0 -nvault", "vault"),
    ("kubectl delete ns immich", "immich"),
    ("kubectl delete namespace immich", "immich"),
    ("kubectl delete namespace/immich", "immich"),
    ("kubectl --context prod delete -n authentik deploy/x", "authentik"),
    ("helm upgrade authentik authentik/authentik -n authentik -f values.yaml", "authentik"),
    ("helm uninstall x --namespace vault", "vault"),
    ("helm install x y --namespace=forgejo", "forgejo"),
])
def test_hook_targets_kubectl_and_helm_namespaces(
        command: str, target: str, server: GraphServer, env: dict[str, str]) -> None:
    """hook.targets: kubectl and helm map to their -n/--namespace or named namespace."""
    assert f"{target} has " in note(command, env)


def test_hook_targets_delete_of_several_namespaces_covers_each(server: GraphServer, env: dict[str, str]) -> None:
    """hook.targets: `kubectl delete ns a b` names each namespace."""
    text = note("kubectl delete ns immich vault", env)
    assert "immich has " in text and "vault has " in text


@pytest.mark.parametrize("verb", ["drain k8s-node3 --ignore-daemonsets --delete-emptydir-data",
                                  "cordon k8s-node3"])
def test_hook_targets_drain_and_cordon_use_the_pods_on_the_node(
        verb: str, server: GraphServer, env: dict[str, str], tmp_path: Path) -> None:
    """hook.targets: drain or cordon names the Services with pods on that node."""
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    log = tmp_path / "kubectl.args"
    fake = bin_dir / "kubectl"
    fake.write_text(f"#!/bin/sh\necho \"$@\" > {log}\nprintf 'immich immich vault'\n")
    fake.chmod(0o755)
    env = {**env, "PATH": f"{bin_dir}:{env['PATH']}"}
    text = note(f"kubectl {verb}", env)
    assert "immich has " in text and "vault has " in text
    args = log.read_text()
    assert "get pods -A" in args and "--field-selector spec.nodeName=k8s-node3" in args


def test_hook_targets_drain_with_a_hung_kubectl_adds_nothing_within_limits(
        server: GraphServer, env: dict[str, str], tmp_path: Path) -> None:
    """hook.targets: the node lookup has a 1.5 s limit; past it the hook adds nothing."""
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    fake = bin_dir / "kubectl"
    fake.write_text("#!/bin/sh\nexec sleep 10\n")
    fake.chmod(0o755)
    out, took = run("kubectl drain k8s-node3", {**env, "PATH": f"{bin_dir}:{env['PATH']}"})
    assert out == ""
    assert took < 2.2


@pytest.mark.parametrize("command", [
    "timeout 60 kubectl -n dbaas delete pod x",
    "KUBECONFIG=/x kubectl -n dbaas delete pod x",
    "sudo kubectl -n dbaas delete pod x",
    "kubectl get pods -n dbaas && kubectl -n dbaas delete pod x",
    "kubectl -n dbaas delete pod x 2>&1 | tail -5",
    "echo start; kubectl -n dbaas delete pod x",
    "kubectl get pods -n dbaas\nkubectl -n dbaas delete pod x",
    "kubectl get pods -n dbaas  # check\nkubectl -n dbaas rollout restart sts/mysql",
    "# restart it\nkubectl -n dbaas rollout restart sts/mysql",
    "kubectl -n dbaas \\\n  rollout restart sts/mysql",
    "kubectl \\\n  -n dbaas \\\n  delete pod x",
    "kubectl delete pod a#b -n dbaas",
    "kubectl delete pod x -n dbaas # 'unbalanced quote in a comment",
])
def test_hook_triggers_a_trigger_anywhere_in_the_command(
        command: str, server: GraphServer, env: dict[str, str]) -> None:
    """hook.triggers: split on ; && || | and newlines, wrappers skipped; a
    comment ends at its newline, a backslash-newline joins two lines into one
    command, and a # inside a word is part of the word."""
    assert "dbaas has " in note(command, env)


# --------------------------------------------------------------------------- #
# Silence (hook.triggers, US1 scenario 3, outcome.no-noise).
# --------------------------------------------------------------------------- #
_READ_ONLY_TEMPLATES = [
    "kubectl get pods -n {ns}",
    "kubectl -n {ns} get pods -o wide",
    "kubectl describe pod -n {ns} {ns}-0",
    "kubectl logs -n {ns} deploy/{ns} --tail=50",
    "kubectl -n {ns} rollout status deploy/{ns}",
    "kubectl -n {ns} rollout history deploy/{ns}",
    "kubectl get events -n {ns} --sort-by=.lastTimestamp",
    "kubectl top pods -n {ns}",
    "kubectl auth can-i delete pods -n {ns}",
    "kubectl get ns {ns} -o yaml",
    "homelab tf plan {ns}",
    "homelab tf validate {ns}",
    "homelab tf fmt {ns}",
    "scripts/tg plan",
    "cd stacks/{ns} && ../../scripts/tg plan",
    "helm list -n {ns}",
    "helm status {ns} -n {ns}",
    "helm get values {ns} -n {ns}",
    "helm template {ns} ./chart -n {ns}",
    "grep -rn 'kubectl delete' stacks/{ns}",
    "rg 'helm upgrade' docs/runbooks/{ns}.md",
    "echo 'kubectl -n {ns} delete pod x'",
    "git log --oneline -5 -- stacks/{ns}",
    "cat stacks/{ns}/main.tf",
    "homelab edges --dependents {ns}",
    "homelab logs query '{{namespace=\"{ns}\"}}' --since 1h",
    "cat <<'EOF' > /tmp/note.txt\nkubectl -n {ns} delete pod x\nEOF",
    "python3 -c \"print('kubectl drain node')\" # {ns}",
    "kubectl get pods -A | grep {ns}",
    "homelab restart check # {ns}",
    "homelab maintenance check # {ns}",
    "homelab restart status # {ns}",
    "vault kv get -field=x secret/{ns}",
    "ls stacks/{ns}",
    "kubectl explain deployment.spec # {ns}",
    "kubectl -n {ns} exec deploy/{ns} -- env",
    "kubectl -n {ns} port-forward svc/{ns} 8080:80 --help",
    "jq '.edges[] | select(.dst==\"{ns}\")' graph.json",
    "man kubectl-delete # {ns}",
    "kubectl delete --help # {ns}",
]
_NAMESPACES = ["dbaas", "vault", "authentik", "immich", "forgejo"]
READ_ONLY_COMMANDS = [t.format(ns=ns) for t in _READ_ONLY_TEMPLATES for ns in _NAMESPACES]


def test_outcome_no_noise_200_read_only_commands_add_nothing(
        server: GraphServer, env: dict[str, str]) -> None:
    """outcome.no-noise, US1 scenario 3: zero notes, and no graph fetch, across
    200 read-only commands aimed at Services that do have Dependents."""
    assert len(READ_ONLY_COMMANDS) == 200
    noisy = [c for c in READ_ONLY_COMMANDS if run(c, env)[0] != ""]
    assert noisy == []
    assert server.requests == []


def fake_kubectl(tmp_path: Path, env: dict[str, str], namespaces: str, deployments: str) -> tuple[dict[str, str], Path]:
    """A kubectl that logs its arguments and answers the namespace-by-label and
    Deployment-by-namespace queries the hook makes."""
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    log = tmp_path / "kubectl.args"
    fake = bin_dir / "kubectl"
    fake.write_text(f"""#!/bin/sh
echo "$@" >> {log}
case "$*" in
  *"get namespaces"*) printf '{namespaces}' ;;
  *"get deployments"*) printf '{deployments}' ;;
esac
""")
    fake.chmod(0o755)
    return {**env, "PATH": f"{bin_dir}:{env['PATH']}"}, log


@pytest.mark.parametrize("command,verb", [("homelab restart hold --auto-release", "stops"),
                                          ("homelab restart release", "starts again")])
def test_hook_triggers_restart_hold_and_release_name_groups_2_and_3(
        command: str, verb: str, server: GraphServer, env: dict[str, str], tmp_path: Path) -> None:
    """hook.triggers, hook.note: `homelab restart hold|release` acts on every
    namespace labelled restart-group 2 or 3 (p-* is never held). The note names
    them and lists the Services outside them that depend on them."""
    env, log = fake_kubectl(tmp_path, env, "redis nextcloud immich forgejo p-fleet-boot", "")
    text = note(command, env)
    assert f"{verb} 4 namespaces (restart groups 2 and 3): forgejo, immich, nextcloud, redis." in text
    assert "2 Services outside them depend on them:" in text
    listed = re.findall(r"^- (\S+): ", text, re.MULTILINE)
    assert listed == ["traefik", "authentik"]
    assert "- traefik: observed (on forgejo, immich, nextcloud)" in text
    assert "- authentik: observed (on redis)" in text
    assert "3 more Services depend on those (second hop)." in text
    assert re.search(r"Graph age: \d+[dhm]", text)
    args = log.read_text()
    assert "get namespaces -l restart-group in (2-user-facing,3-nice-to-have,2-must-have,3-user-facing,4-nice-to-have)" in args


def test_hook_targets_restart_hold_of_named_namespaces(
        server: GraphServer, env: dict[str, str], tmp_path: Path) -> None:
    """hook.targets: `homelab restart hold --namespace NS` holds only NS."""
    env, log = fake_kubectl(tmp_path, env, "redis", "")
    text = note("homelab restart hold --for 2h --namespace immich --namespace=vault", env)
    assert "immich has 1 direct Dependent" in text and "vault has " in text
    assert "restart groups" not in text
    assert not log.exists()


def test_hook_triggers_restart_dry_run_changes_nothing_and_adds_nothing(
        server: GraphServer, env: dict[str, str], tmp_path: Path) -> None:
    """hook.triggers: a --dry-run hold or release changes nothing, so no note."""
    env, _ = fake_kubectl(tmp_path, env, "redis", "")
    for command in ("homelab restart hold --dry-run", "homelab restart release --dry-run"):
        assert run(command, env)[0] == ""


MAINTENANCE_LIST = """# test list
marker:
  kv_key: active
exclude:
  # The platform.
  - {namespace: dbaas, reason: platform}
  - {namespace: vault, reason: platform}
  - {namespace: traefik, reason: "ingress, stays"}
  - {namespace: redis, deployment: redis-proxy, reason: "a MetalLB address"}
absent:
  shared:
    - ns:immich
"""


@pytest.mark.parametrize("command,verb", [("homelab maintenance start", "may move"),
                                          ("homelab maintenance end", "moves back")])
def test_hook_triggers_maintenance_start_and_end_name_the_moved_namespaces(
        command: str, verb: str, server: GraphServer, env: dict[str, str], tmp_path: Path) -> None:
    """hook.triggers, hook.note: `homelab maintenance start|end` acts on every
    namespace with a Deployment that maintenance-apps.yaml does not exclude whole;
    one that excludes a single Deployment still moves."""
    checkout = tmp_path / "infra"
    (checkout / "stacks" / "immich").mkdir(parents=True)
    (checkout / "maintenance-apps.yaml").write_text(MAINTENANCE_LIST)
    env, log = fake_kubectl(tmp_path, env, "", "immich immich vault traefik dbaas navidrome redis")
    text = note(command, env, cwd=str(checkout / "stacks" / "immich"))
    assert f"{verb} 3 namespaces" in text
    assert ": immich, navidrome, redis." in text
    listed = re.findall(r"^- (\S+): ", text, re.MULTILINE)
    assert listed == ["authentik", "forgejo", "nextcloud", "traefik"]
    assert "- traefik: observed (on immich)" in text
    assert "3 more Services depend on those (second hop)." in text
    assert "homelab maintenance check" in text
    assert "get deployments -A" in log.read_text()


def test_hook_triggers_maintenance_without_the_list_adds_nothing(
        server: GraphServer, env: dict[str, str], tmp_path: Path) -> None:
    """hook.inform-only: with no maintenance-apps.yaml to read, the moved set is
    unknown, so the hook adds nothing rather than a wrong set."""
    env, _ = fake_kubectl(tmp_path, env, "", "immich")
    env["HOME"] = str(tmp_path / "home")
    out, _ = run("homelab maintenance start", env, cwd=str(tmp_path))
    assert out == ""


# --------------------------------------------------------------------------- #
# Cache (hook.cache, US1 scenario 4).
# --------------------------------------------------------------------------- #
def cache_file(env: dict[str, str]) -> Path:
    return Path(env["XDG_CACHE_HOME"]) / "agent-hooks" / "service-graph.json"


def test_hook_cache_saves_the_graph_with_its_etag_and_revalidates(
        server: GraphServer, env: dict[str, str]) -> None:
    """hook.cache: the first fetch is saved with its ETag; the next sends
    If-None-Match, gets 304, and still writes the note from the saved copy."""
    first = note("kubectl -n dbaas delete pod x", env)
    saved = json.loads(cache_file(env).read_text())
    assert saved["etag"] == server.etag
    assert saved["graph"] == contract_graph()
    assert oct(cache_file(env).stat().st_mode & 0o777) == oct(0o600)
    second = note("kubectl -n dbaas delete pod x", env)
    assert [r["if_none_match"] for r in server.requests] == ["", server.etag]
    assert first == second


def test_hook_cache_a_changed_graph_replaces_the_copy(server: GraphServer, env: dict[str, str]) -> None:
    """hook.cache: a new ETag means a new body, and the copy follows it."""
    note("kubectl -n dbaas delete pod x", env)
    server.set_graph(big_dbaas_graph())
    assert "23 direct Dependents" in note("kubectl -n dbaas delete pod x", env)
    assert json.loads(cache_file(env).read_text())["etag"] == server.etag


def test_hook_cache_us1_scenario4_endpoint_down_uses_the_copy_and_says_its_age(
        server: GraphServer, env: dict[str, str]) -> None:
    """hook.cache, US1 scenario 4: the endpoint fails, the saved copy is used,
    and the note says how old the copy is."""
    note("kubectl -n dbaas delete pod x", env)
    server.mode = "down"
    text = note("kubectl -n dbaas delete pod x", env)
    assert "dbaas has 7 direct Dependents" in text
    assert re.search(r"did not answer; this is the copy saved \d+[dhm]", text)


def test_hook_cache_us1_scenario4_no_copy_adds_nothing(server: GraphServer, env: dict[str, str]) -> None:
    """hook.cache, US1 scenario 4: endpoint down and no saved copy: nothing."""
    server.mode = "down"
    out, _ = run("kubectl -n dbaas delete pod x", env)
    assert out == ""
    assert not cache_file(env).exists()


def test_hook_cache_unreachable_host_uses_the_copy(server: GraphServer, env: dict[str, str]) -> None:
    """hook.cache: a refused connection is a failed fetch like any other."""
    note("kubectl -n dbaas delete pod x", env)
    text = note("kubectl -n dbaas delete pod x", {**env, "SERVICE_GRAPH_URL": "http://127.0.0.1:9/v1/graph"})
    assert "did not answer" in text


def test_hook_cache_and_outcome_hook_fast_a_slow_endpoint_is_cut_at_2s(
        server: GraphServer, env: dict[str, str]) -> None:
    """hook.cache, outcome.hook-fast: a fetch past 2 s falls back to the copy,
    and the hook never adds more than 2.2 s."""
    note("kubectl -n dbaas delete pod x", env)
    server.mode = "slow"
    out, took = run("kubectl -n dbaas delete pod x", env)
    assert "did not answer" in json.loads(out)["hookSpecificOutput"]["additionalContext"]
    assert took < 2.2


def test_hook_cache_a_corrupt_copy_with_the_endpoint_down_adds_nothing(
        server: GraphServer, env: dict[str, str]) -> None:
    """hook.cache, hook.inform-only: an unreadable copy is no copy."""
    cache_file(env).parent.mkdir(parents=True)
    cache_file(env).write_text("{not json")
    server.mode = "down"
    out, _ = run("kubectl -n dbaas delete pod x", env)
    assert out == ""


def test_hook_cache_defaults_to_home_cache(server: GraphServer, env: dict[str, str], tmp_path: Path) -> None:
    """hook.cache: with no XDG_CACHE_HOME the copy goes under ~/.cache."""
    home = tmp_path / "home"
    home.mkdir()
    e = {k: v for k, v in env.items() if k != "XDG_CACHE_HOME"}
    e["HOME"] = str(home)
    note("kubectl -n dbaas delete pod x", e)
    assert (home / ".cache" / "agent-hooks" / "service-graph.json").exists()


# --------------------------------------------------------------------------- #
# Speed (outcome.hook-fast).
# --------------------------------------------------------------------------- #
def test_outcome_hook_fast_warm_cache_under_200ms(server: GraphServer, env: dict[str, str]) -> None:
    """outcome.hook-fast: with a current saved copy (the endpoint answers 304)
    the hook adds less than 200 ms. Median of 5 runs, after one warm-up."""
    note("kubectl -n dbaas delete pod x", env)
    times = [run("kubectl -n dbaas delete pod x", env)[1] for _ in range(5)]
    assert statistics.median(times) < 0.2, times


# --------------------------------------------------------------------------- #
# Pure parts, driven directly.
# --------------------------------------------------------------------------- #
def test_age_is_from_the_newest_config_ingest() -> None:
    """hook.note: the age counts from the newer of declared_at and live_at."""
    graph = {"declared_at": "2026-12-27T09:00:00Z", "live_at": "2026-12-27T11:00:00Z",
             "generated_at": "2026-12-27T12:00:00Z"}
    now = blast_radius.parse_time("2026-12-27T13:30:00Z")
    assert blast_radius.graph_age(graph, now) == "2h 30m"
