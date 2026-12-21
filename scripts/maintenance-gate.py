#!/usr/bin/env python3
"""Refuse changes to a listed app while a maintenance window may be open.

Spec 005 marker.fail-closed, ADR-0053. During a maintenance window the listed
apps run on the island, and a Sofia apply or image roll would change the copy
that is about to be thrown away. scripts/tg runs this before every terraform
op, and .woodpecker/first-party-deploy.yml runs it before every image roll.

Usage:
    maintenance-gate.py stack <name>
    maintenance-gate.py deploy <namespace>/<deployment> [...]
    maintenance-gate.py listed stack|deploy <target> [...]

Refused stacks are every apps[].stack in maintenance-apps.yaml plus
cloudflared. Refused deploy targets are every apps[] namespace/deployment.
An unlisted target passes at once and makes no outside call. `listed` reads
only the list and prints the targets that are listed, one per line, so CI
fetches credentials only when the full gate has something to check.

If the list cannot be read, the gate cannot tell listed from unlisted. It
then refuses cloudflared and every stack or namespace that the raw text
names after `stack:` or `namespace:`, and passes the rest with a warning, so
one style mistake in the list does not block every stack.

A listed target reads both markers and passes only when both are clear:
  - Vault <marker.vault_path>#active, read with the vault CLI;
  - Workers KV key <marker.kv_key> in the namespace titled
    <marker.kv_namespace_title>, read with the Cloudflare global key
    (secret/platform#cloudflare_api_key) and the account email from
    config.tfvars, the same credential the Cloudflare provider uses.
A marker that is set, or that cannot be read, refuses (fail closed).
Cloudflare gets one attempt per call with a 10 s timeout; there is no retry.

One exception, for bootstrap: the KV namespace exists only after the
cloudflared stack is applied, and the gate guards that stack. Without the
exception that apply would be refused for good. A namespace that a complete
listing does not contain counts as clear: a missing namespace cannot hold a
set key, and the gate reads it only after the Vault marker read as clear.
A namespace deleted during a window still refuses through Vault.

Exit codes: 0 pass, 3 refused, 2 usage error.

Stdlib only: claude-agent-service runs scripts/tg and has no PyYAML, so the
list is read with a line reader that understands the block style the
`marker` and `apps` sections use. maintenance_gate_test.py checks that it
agrees with PyYAML on the real file.

Environment, for tests:
    MAINTENANCE_LIST     path of the list (default <repo>/maintenance-apps.yaml)
    MAINTENANCE_TFVARS   path of config.tfvars (default <repo>/config.tfvars)
    MAINTENANCE_CF_API   Cloudflare API base (default https://api.cloudflare.com/client/v4)
"""
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
ALWAYS_REFUSED_STACKS = frozenset({"cloudflared"})
MARKER_KEYS = ("vault_path", "kv_namespace_title", "kv_key")
APP_KEYS = ("namespace", "deployment", "stack")
CF_TIMEOUT = 10

EXIT_PASS = 0
EXIT_USAGE = 2
EXIT_REFUSED = 3


class ListError(Exception):
    """maintenance-apps.yaml is missing or has a shape the line reader cannot follow.

    raw is the file text when the file could be read, else "".
    """

    def __init__(self, msg: str, raw: str = "") -> None:
        super().__init__(msg)
        self.raw = raw


class Unreadable(Exception):
    """A marker could not be read. The gate treats it as set."""


@dataclass(frozen=True)
class App:
    namespace: str
    deployment: str
    stack: str


@dataclass(frozen=True)
class MaintenanceList:
    marker: dict[str, str]
    apps: list[App] = field(default_factory=list)


# ── List reader ──

def _scalar(raw: str) -> str:
    """One YAML plain or quoted scalar, without a trailing comment."""
    raw = raw.strip()
    if raw[:1] in ("'", '"'):
        end = raw.find(raw[0], 1)
        if end < 0:
            raise ListError(f"unterminated quote in {raw!r}")
        return raw[1:end]
    return re.split(r"\s#", raw, maxsplit=1)[0].strip()


def _key_value(body: str) -> tuple[str, str]:
    key, sep, rest = body.partition(":")
    if not sep or not key or key != key.strip():
        raise ListError(f"expected 'key: value', got {body!r}")
    return key, _scalar(rest)


def parse_list(text: str) -> MaintenanceList:
    """Read the top-level `marker` mapping and the `apps` list items.

    Only scalar keys directly under `marker` and directly in each `apps` item
    are read. Deeper lines (an app's hosts or allow list) are skipped by
    indentation, and every other top-level section is skipped whole.
    """
    marker: dict[str, str] = {}
    apps: list[dict[str, str]] = []
    section = ""
    marker_indent = -1
    dash_indent = -1
    item: dict[str, str] | None = None
    item_indent = -1
    seen: set[str] = set()

    for raw in text.splitlines():
        stripped = raw.strip()
        if not stripped or stripped.startswith("#") or stripped in ("---", "..."):
            continue
        if "\t" in raw[: len(raw) - len(raw.lstrip())]:
            raise ListError("tab in indentation")
        indent = len(raw) - len(raw.lstrip(" "))

        if section == "apps" and stripped.startswith("- ") and (dash_indent < 0 or indent == dash_indent):
            dash_indent = indent
            item = {}
            apps.append(item)
            item_indent = indent + 2
            key, value = _key_value(stripped[2:].strip())
            if value:
                item[key] = value
            continue

        if indent == 0:
            key, sep, rest = stripped.partition(":")
            if not sep:
                raise ListError(f"expected a top-level key, got {stripped!r}")
            section = key
            item = None
            if section in ("marker", "apps"):
                if section in seen:
                    raise ListError(f"duplicate section {section}")
                seen.add(section)
                rest_value = _scalar(rest)
                if section == "apps" and rest_value == "[]":
                    continue
                if rest_value:
                    raise ListError(f"{section} must be block style, one key per line")
            continue

        # A "- " line at key indent is a compact list under the previous key.
        nested_item = stripped.startswith("- ") or stripped == "-"
        if section == "marker":
            if marker_indent < 0:
                marker_indent = indent
            if indent == marker_indent and not nested_item:
                key, value = _key_value(stripped)
                if value:
                    marker[key] = value
        elif section == "apps":
            if item is None:
                raise ListError(f"apps: expected '- key: value', got {stripped!r}")
            if indent == item_indent and not nested_item:
                key, value = _key_value(stripped)
                if value:
                    item[key] = value
            elif indent < item_indent:
                raise ListError(f"apps: unexpected indentation at {stripped!r}")

    for name in ("marker", "apps"):
        if name not in seen:
            raise ListError(f"no {name} section")
    for key in MARKER_KEYS:
        if not marker.get(key):
            raise ListError(f"marker.{key} is missing")
    parsed: list[App] = []
    for i, entry in enumerate(apps):
        missing = [k for k in APP_KEYS if not entry.get(k)]
        if missing:
            raise ListError(f"apps[{i}] lacks {', '.join(missing)}")
        parsed.append(App(entry["namespace"], entry["deployment"], entry["stack"]))
    return MaintenanceList(marker=marker, apps=parsed)


def load_list() -> MaintenanceList:
    path = Path(os.environ.get("MAINTENANCE_LIST") or REPO_ROOT / "maintenance-apps.yaml")
    try:
        text = path.read_text()
    except OSError as exc:
        raise ListError(f"cannot read {path}: {exc.strerror}") from exc
    try:
        return parse_list(text)
    except ListError as exc:
        raise ListError(f"{path}: {exc}", raw=text) from exc


def named_in_raw(raw: str, key: str) -> set[str]:
    """Every value written after `<key>:` anywhere in the raw list text, block or flow style."""
    return set(re.findall(rf"\b{key}:\s*['\"]?([A-Za-z0-9_.-]+)", raw))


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


def _tfvars_string(text: str, name: str) -> str:
    m = re.search(rf'^\s*{name}\s*=\s*"([^"]+)"', text, re.MULTILINE)
    return m.group(1) if m else ""


def cloudflare_identity(marker: dict[str, str]) -> tuple[str, str]:
    """The account email and account id, from config.tfvars (the id may come from the list)."""
    path = Path(os.environ.get("MAINTENANCE_TFVARS") or REPO_ROOT / "config.tfvars")
    try:
        raw = path.read_bytes()
    except OSError as exc:
        raise Unreadable(f"cannot read {path} for cloudflare_email: {exc.strerror}") from exc
    if raw.startswith(b"\x00GITCRYPT"):
        raise Unreadable(f"{path} is locked by git-crypt, so cloudflare_email is unknown")
    text = raw.decode("utf-8", errors="replace")
    email = _tfvars_string(text, "cloudflare_email")
    account = marker.get("cloudflare_account_id") or _tfvars_string(text, "cloudflare_account_id")
    if not email or not account:
        raise Unreadable(f"{path} has no cloudflare_email or cloudflare_account_id")
    return email, account


def _cf_get(url: str, email: str, key: str) -> tuple[int, bytes]:
    req = urllib.request.Request(url, headers={"X-Auth-Email": email, "X-Auth-Key": key})
    try:
        with urllib.request.urlopen(req, timeout=CF_TIMEOUT) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read()
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        reason = getattr(exc, "reason", exc)
        raise Unreadable(f"Cloudflare API unreachable ({reason})") from exc


def _cf_status_reason(what: str, status: int) -> str:
    if status in (401, 403, 429):
        return f"{what} returned HTTP {status}; stopping, no retry"
    return f"{what} returned HTTP {status}"


def kv_marker_set(marker: dict[str, str]) -> bool:
    """Workers KV <kv_key>: 200 "true" is set, 404 is clear, anything else is unreadable."""
    email, account = cloudflare_identity(marker)
    p = _vault(["kv", "get", "-field=cloudflare_api_key", "secret/platform"])
    key = p.stdout.strip()
    if p.returncode != 0 or not key:
        raise Unreadable(f"secret/platform#cloudflare_api_key unreadable (exit {p.returncode})")

    api = (os.environ.get("MAINTENANCE_CF_API") or "https://api.cloudflare.com/client/v4").rstrip("/")
    q = urllib.parse.quote
    base = f"{api}/accounts/{q(account, safe='')}/storage/kv/namespaces"
    title = marker["kv_namespace_title"]

    status, body = _cf_get(f"{base}?per_page=100", email, key)
    if status != 200:
        raise Unreadable(_cf_status_reason("KV namespace list", status))
    try:
        doc = json.loads(body)
        namespaces = doc.get("result") or []
        ids = [n["id"] for n in namespaces if n.get("title") == title]
        total_pages = int((doc.get("result_info") or {}).get("total_pages") or 1)
    except (ValueError, AttributeError, KeyError, TypeError) as exc:
        raise Unreadable("KV namespace list is not the expected JSON") from exc
    if len(ids) > 1:
        raise Unreadable(f"KV namespace {title} is not unique")
    if not ids:
        if total_pages > 1:
            raise Unreadable(f"KV namespace {title} not on page 1 of {total_pages}")
        # Bootstrap: see the module docstring. Vault was read as clear first.
        print(f"maintenance-gate: KV namespace {title} does not exist yet (the cloudflared stack "
              "creates it); Vault reads clear, so the KV marker counts as clear", file=sys.stderr)
        return False

    kv_key = marker["kv_key"]
    status, body = _cf_get(f"{base}/{q(ids[0], safe='')}/values/{q(kv_key, safe='')}", email, key)
    if status == 404:
        return False
    if status != 200:
        raise Unreadable(_cf_status_reason(f"KV {title}/{kv_key}", status))
    if body.strip() == b"true":
        return True
    raise Unreadable(f"KV {title}/{kv_key} holds an unexpected value")


def check_markers(marker: dict[str, str]) -> str:
    """Return the refusal reason, or "" when both markers are clear.

    Vault is read first: a set or unreadable Vault marker refuses without
    spending a Cloudflare call.
    """
    vault_path = marker["vault_path"]
    open_hint = "; run `homelab maintenance end` or `abort` first"
    try:
        if vault_marker_set(vault_path):
            return f"Vault {vault_path}#active is true, a maintenance window is open{open_hint}"
        if kv_marker_set(marker):
            return (f"KV {marker['kv_namespace_title']}/{marker['kv_key']} is set, "
                    f"a maintenance window is open{open_hint}")
    except Unreadable as exc:
        return f"marker unreadable: {exc}; a window may or may not be open, fix the read and retry"
    return ""


# ── Entry point ──

def usage(msg: str) -> int:
    print(f"maintenance-gate: {msg}", file=sys.stderr)
    print("usage: maintenance-gate.py [listed] stack <name> | [listed] deploy <namespace>/<deployment> [...]",
          file=sys.stderr)
    return EXIT_USAGE


def listed_targets(mode: str, targets: list[str], listed: MaintenanceList) -> list[str]:
    if mode == "stack":
        refusable = {a.stack for a in listed.apps} | ALWAYS_REFUSED_STACKS
        return [t for t in targets if t in refusable]
    refusable = {f"{a.namespace}/{a.deployment}" for a in listed.apps}
    return [t for t in targets if t in refusable]


def maybe_listed_targets(mode: str, targets: list[str], raw: str) -> list[str]:
    """With no readable list: targets the raw text may name, plus cloudflared."""
    if mode == "stack":
        named = named_in_raw(raw, "stack") | ALWAYS_REFUSED_STACKS
        return [t for t in targets if t in named]
    named = named_in_raw(raw, "namespace")
    return [t for t in targets if t.partition("/")[0] in named]


def main(argv: list[str]) -> int:
    only_list = argv[:1] == ["listed"]
    if only_list:
        argv = argv[1:]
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

    try:
        listed = load_list()
    except ListError as exc:
        hits = maybe_listed_targets(mode, targets, exc.raw)
        if only_list:
            print(f"maintenance-gate: warning: {exc}", file=sys.stderr)
            print("\n".join(hits), end="\n" if hits else "")
            return EXIT_PASS
        if hits:
            print(f"maintenance-gate: refused {mode} {' '.join(hits)}: cannot read the list: {exc}",
                  file=sys.stderr)
            return EXIT_REFUSED
        print(f"maintenance-gate: warning: {exc}; {' '.join(targets)} not named there, passing",
              file=sys.stderr)
        return EXIT_PASS

    hits = listed_targets(mode, targets, listed)
    if only_list:
        print("\n".join(hits), end="\n" if hits else "")
        return EXIT_PASS
    if not hits:
        return EXIT_PASS

    reason = check_markers(listed.marker)
    if reason:
        print(f"maintenance-gate: refused {mode} {' '.join(hits)}: {reason} (spec 005 marker.fail-closed)",
              file=sys.stderr)
        return EXIT_REFUSED
    return EXIT_PASS


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
