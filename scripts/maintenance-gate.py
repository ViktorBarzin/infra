#!/usr/bin/env python3
"""Refuse Terraform state verbs and image rolls while a maintenance window may be open.

Spec 005 gate.window-wide, ADR-0053 and ADR-0055. During a maintenance window
the Moved apps run on the island, and a Sofia apply or image roll would change
the copy that is about to be thrown away. Which apps moved is decided at
`start`, so the gate does not try to tell them apart: while a window may be
open it refuses every stack and every deploy. scripts/tg runs it before every
state verb, and scripts/first-party-deploy.sh runs it before every image roll.

Spec 005 gate.drill-scoped. `drill` writes `state.drill = {batch, namespaces}`
into the Vault marker. Batch trial changes nothing in Sofia, so the gate
passes every stack and every deploy while it runs, whatever the namespaces
hold. Batches app and nice-to-have move a few namespaces while the rest of
Sofia runs as usual, so they refuse only what could touch them: a stack is
refused when a .tf or .hcl file under stacks/<name>/ holds a moved namespace
as a quoted string, such as "website" in stacks/blog, and a deploy is refused
when a target's namespace moved. Everything else passes. Batch outage, a
state with no drill key (a real window) and a state the gate cannot parse
refuse everything, as gate.window-wide. The scan skips .terraform and
.terragrunt-cache, which hold generated copies, and follows no directory
symlink, such as the shared secrets/ link.

Usage:
    maintenance-gate.py stack <name>
    maintenance-gate.py deploy <namespace>/<deployment> [...]

The gate reads no list and makes no Cloudflare call. Every valid call reads
one marker, Vault secret/maintenance#active, with the vault CLI, and passes
only when it reads clear. A marker that is set, or that cannot be read,
refuses (fail closed). Vault runs on the R730, so while the R730 is off the
read fails and the gate stays shut; `start` sets the Vault marker before it
changes anything and `end` clears it last. The Workers KV marker is for the
outage Worker only.

A 403 has two causes the vault CLI prints alike: a bad token (missing,
expired, revoked) and a valid token without read on the marker. The gate
asks `vault token lookup` to tell them apart and names the fix: log in again,
or use a token with the grant. Neither says anything about a window.

Exit codes: 0 pass, 3 refused, 2 usage error. Stdlib only.

The Vault path below must match `marker.vault_path` in maintenance-apps.yaml,
which the CLI reads; maintenance_gate_test.py checks that they agree.
"""
import json
import os
import re
import subprocess
import sys
from pathlib import Path

VAULT_PATH = "secret/maintenance"

# The Drill batch that gates nothing: a Twin trial changes nothing in Sofia.
TRIAL_BATCH = "trial"
# The Drill batches that gate only their moved namespaces (gate.drill-scoped).
# The fourth batch, outage, is a full window and gets gate.window-wide.
SCOPED_BATCHES = ("app", "nice-to-have")
# A Kubernetes namespace name (RFC 1123 label).
NAMESPACE_RE = re.compile(r"[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?")
# Generated copies of Terraform code inside a stack; not the stack's own files.
SKIP_DIRS = {".terraform", ".terragrunt-cache"}
STACKS_DIR = Path(__file__).resolve().parent.parent / "stacks"

EXIT_PASS = 0
EXIT_USAGE = 2
EXIT_REFUSED = 3


class Unreadable(Exception):
    """A marker could not be read. The gate treats it as set."""


class Denied(Unreadable):
    """The Vault token has no read on a path the gate needs: a grant problem, not a window."""


DENIED_HINT = ("this says nothing about a window. Use an admin or CI token, "
               "or push and let CI apply")


# ── Markers ──

def _vault(args: list[str]) -> subprocess.CompletedProcess[str]:
    try:
        return subprocess.run(["vault", *args], capture_output=True, text=True, timeout=30)
    except FileNotFoundError as exc:
        raise Unreadable("vault CLI not found") from exc
    except subprocess.TimeoutExpired as exc:
        raise Unreadable("vault did not answer in 30 s") from exc


def read_marker(vault_path: str) -> dict | None:
    """Vault <vault_path>: its data when #active is "true"; None when "false", absent or no secret."""
    p = _vault(["kv", "get", "-format=json", vault_path])
    if p.returncode == 2 and "No value found" in p.stderr + p.stdout:
        return None
    if p.returncode != 0 and "permission denied" in p.stderr:
        if "invalid token" in p.stderr or _vault(["token", "lookup"]).returncode != 0:
            raise Unreadable("the Vault token is missing, expired or revoked; "
                             "run `vault login -method=oidc` and retry")
        raise Denied(f"this Vault token cannot read {vault_path} (permission denied), "
                     "so the gate cannot see the marker")
    if p.returncode != 0:
        first = (p.stderr.strip() or p.stdout.strip()).splitlines()[:1]
        raise Unreadable(f"Vault {vault_path} unreadable (exit {p.returncode}: {' '.join(first)})")
    try:
        data = (json.loads(p.stdout).get("data") or {}).get("data") or {}
    except (ValueError, AttributeError) as exc:
        raise Unreadable(f"Vault {vault_path} unreadable (not JSON)") from exc
    active = data.get("active")
    if active is None or active == "false":
        return None
    if active == "true":
        return data
    raise Unreadable(f"Vault {vault_path}#active unreadable (value {active!r})")


def drill_scope(data: dict) -> tuple[str, list[str]] | None:
    """The (batch, moved namespaces) of a Drill batch the gate does not refuse outright:
    (trial, []) for the trial, which gates nothing, or the scoped batch and its namespaces.
    None for a window that refuses everything: batch outage, or no drill key. Raises
    Unreadable on any other shape."""
    where = f"Vault {VAULT_PATH}#state"
    raw = data.get("state")
    if raw is None:
        return None
    try:
        state = json.loads(raw)
    except (TypeError, ValueError) as exc:
        raise Unreadable(f"{where} unreadable (not JSON)") from exc
    if not isinstance(state, dict):
        raise Unreadable(f"{where} unreadable (not an object)")
    drill = state.get("drill")
    if drill is None:
        return None
    if not isinstance(drill, dict):
        raise Unreadable(f"{where} unreadable (drill is not an object)")
    batch, namespaces = drill.get("batch"), drill.get("namespaces")
    if batch == "outage":
        return None
    if batch == TRIAL_BATCH:
        return batch, []
    if batch not in SCOPED_BATCHES:
        raise Unreadable(f"{where} unreadable (drill batch {batch!r})")
    if (not isinstance(namespaces, list) or not namespaces
            or not all(isinstance(n, str) and NAMESPACE_RE.fullmatch(n) for n in namespaces)):
        raise Unreadable(f"{where} unreadable (drill namespaces {namespaces!r})")
    return batch, sorted(set(namespaces))


def check_markers() -> tuple[str, tuple[str, list[str]] | None]:
    """Return (refusal reason, None), ("", drill scope) for a trial or scoped Drill batch, or
    ("", None) when the marker is clear."""
    open_hint = "; run `homelab maintenance end` or `abort` first"
    try:
        data = read_marker(VAULT_PATH)
        if data is None:
            return "", None
        scope = drill_scope(data)
        if scope is None:
            return f"Vault {VAULT_PATH}#active is true, a maintenance window is open{open_hint}", None
        return "", scope
    except Denied as exc:
        return f"{exc}; {DENIED_HINT}", None
    except Unreadable as exc:
        return f"marker unreadable: {exc}; a window may or may not be open, fix the read and retry", None


def stack_namings(stack: str, namespaces: list[str]) -> list[tuple[str, str]]:
    """(repo-relative file, namespace) for each moved namespace that a .tf or .hcl file of
    stacks/<stack>/ holds as a quoted string. Raises Unreadable when the stack cannot be scanned."""
    root = STACKS_DIR / stack
    if "/" in stack or stack in ("", ".", "..") or not root.is_dir():
        raise Unreadable(f"stack {stack!r} is not a directory under stacks/, so the gate cannot scan it")
    quoted = {ns: f'"{ns}"'.encode() for ns in namespaces}
    found = []
    for dirpath, dirnames, filenames in os.walk(root, onerror=_walk_error):
        dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
        for name in sorted(filenames):
            if not name.endswith((".tf", ".hcl")):
                continue
            path = Path(dirpath) / name
            try:
                text = path.read_bytes()
            except OSError as exc:
                raise Unreadable(f"cannot read {path}: {exc.strerror}") from exc
            rel = path.relative_to(STACKS_DIR.parent).as_posix()
            found += [(rel, ns) for ns, q in quoted.items() if q in text]
    return found


def _walk_error(exc: OSError) -> None:
    raise Unreadable(f"cannot scan {exc.filename}: {exc.strerror}")


def scoped_refusal(mode: str, targets: list[str], batch: str, namespaces: list[str]) -> str:
    """The gate.drill-scoped refusal reason, or "" when the call may pass."""
    if mode == "stack":
        namings = stack_namings(targets[0], namespaces)
        if namings:
            named = ", ".join(f"{ns} in {rel}" for rel, ns in namings)
            return f"drill batch {batch} is open and this stack names a moved namespace: {named}"
        return ""
    moved = [t for t in targets if t.partition("/")[0] in namespaces]
    if moved:
        named = ", ".join(f"{t} (moved namespace {t.partition('/')[0]})" for t in moved)
        return f"drill batch {batch} is open and these targets are in a moved namespace: {named}"
    return ""


# ── Entry point ──

def usage(msg: str) -> int:
    print(f"maintenance-gate: {msg}", file=sys.stderr)
    print("usage: maintenance-gate.py stack <name> | deploy <namespace>/<deployment> [...]", file=sys.stderr)
    return EXIT_USAGE


def main(argv: list[str]) -> int:
    if len(argv) < 2 or argv[0] not in ("stack", "deploy"):
        return usage("expected a mode and a target")
    mode, targets = argv[0], argv[1:]
    if mode == "stack" and len(targets) != 1:
        return usage("stack mode takes one stack name")
    if mode == "deploy":
        for t in targets:
            ns, sep, deploy = t.partition("/")
            if not sep or not ns or not deploy or "/" in deploy:
                return usage(f"deploy target {t!r} is not <namespace>/<deployment>")

    what = f"{mode} {' '.join(targets)}"
    reason, scope = check_markers()
    if reason:
        print(f"maintenance-gate: refused {what}: {reason} (spec 005 gate.window-wide)", file=sys.stderr)
        return EXIT_REFUSED
    if scope is None:
        return EXIT_PASS
    batch, namespaces = scope
    if batch == TRIAL_BATCH:
        print(f"maintenance-gate: passed {what}: drill batch trial is open and gates nothing "
              "(spec 005 gate.drill-scoped)", file=sys.stderr)
        return EXIT_PASS
    try:
        reason = scoped_refusal(mode, targets, batch, namespaces)
    except Unreadable as exc:
        reason = f"drill batch {batch} is open and {exc}"
    if reason:
        print(f"maintenance-gate: refused {what}: {reason}; wait for the batch to close "
              "(spec 005 gate.drill-scoped)", file=sys.stderr)
        return EXIT_REFUSED
    print(f"maintenance-gate: passed {what}: drill batch {batch} is open and moved only "
          f"{', '.join(namespaces)} (spec 005 gate.drill-scoped)", file=sys.stderr)
    return EXIT_PASS


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
