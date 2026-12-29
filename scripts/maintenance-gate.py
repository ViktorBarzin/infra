#!/usr/bin/env python3
"""Refuse Terraform state verbs and image rolls while a maintenance window may be open.

Spec 005 gate.window-wide, ADR-0053 and ADR-0055. During a maintenance window
the Moved apps run on the island, and a Sofia apply or image roll would change
the copy that is about to be thrown away. Which apps moved is decided at
`start`, so the gate does not try to tell them apart: while a window may be
open it refuses every stack and every deploy. scripts/tg runs it before every
state verb, and scripts/first-party-deploy.sh runs it before every image roll.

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
import subprocess
import sys

VAULT_PATH = "secret/maintenance"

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


def vault_marker_set(vault_path: str) -> bool:
    """Vault <vault_path>#active: "true" is set; "false", absent or no secret is clear."""
    p = _vault(["kv", "get", "-format=json", vault_path])
    if p.returncode == 2 and "No value found" in p.stderr + p.stdout:
        return False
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
        return False
    if active == "true":
        return True
    raise Unreadable(f"Vault {vault_path}#active unreadable (value {active!r})")


def check_markers() -> str:
    """Return the refusal reason, or "" when the marker is clear."""
    open_hint = "; run `homelab maintenance end` or `abort` first"
    try:
        if vault_marker_set(VAULT_PATH):
            return f"Vault {VAULT_PATH}#active is true, a maintenance window is open{open_hint}"
    except Denied as exc:
        return f"{exc}; {DENIED_HINT}"
    except Unreadable as exc:
        return f"marker unreadable: {exc}; a window may or may not be open, fix the read and retry"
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

    reason = check_markers()
    if reason:
        print(f"maintenance-gate: refused {mode} {' '.join(targets)}: {reason} (spec 005 gate.window-wide)",
              file=sys.stderr)
        return EXIT_REFUSED
    return EXIT_PASS


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
