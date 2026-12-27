#!/usr/bin/env python3
"""Service graph extractor: Declared and Live Edges for the edge aggregator.

Spec: specs/009-service-graph/spec.md. Contract: specs/009-service-graph/
contracts/ (README.md, ingest.example.json). Decision: ADR-0065. Terms:
GLOSSARY.md, section "Service dependency graph".

CI runs it after the master apply (default.yml) and after the nightly plans
(drift-detection.yml). Nothing else refreshes the graph (refresh.no-poll).

  extract.py declared [-o FILE] <stack>=<show.json>...
      Declared Edges and stack ownership from `scripts/tg show -json` of a
      plan file (planned_values) or of the state (values), every child module
      included. A stack whose JSON is missing or unreadable is left out, so the
      aggregator keeps its previous Declared Edges (refresh.nightly).
  extract.py live [--from FILE] [-o FILE]
      Live Edges from one `kubectl get pv,pvc,externalsecrets,ingress -A -o
      json` (or a saved copy of it).
  extract.py drift <declared.json> <live.json> [--previous-graph FILE] [-o FILE]
      Edge drift: live-only and declared-only edges, each with its owning stack.
  extract.py push <declared.json> [<live.json>] [--previous-graph FILE [--stacks-ref REF]]
      PUT the ingest body to $SERVICE_GRAPH_INGEST_URL with the token from
      Vault. Any failure prints one line and exits 0 (refresh.never-blocks-ci).
      With --previous-graph, a stack that graph owns namespaces for but that
      has no stacks/<stack>/terragrunt.hcl on git commit REF (deleted or
      renamed on master) joins the scope empty, so its Declared Edges and
      ownership are deleted.

Standard library only: it runs in the infra-ci image.
Tests: python3 scripts/service-graph/extract_test.py
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import urllib.error
import urllib.request
from collections.abc import Callable, Iterable, Iterator, Mapping
from dataclasses import dataclass
from typing import Union

JSON = Union[dict[str, "JSON"], list["JSON"], str, int, float, bool, None]
JSONObject = dict[str, JSON]

DEFAULT_INGEST_URL = "http://goldmane-edge-aggregator.goldmane-edge-aggregator.svc.cluster.local:8080/v1/config-edges"
TOKEN_COMMAND = ["vault", "kv", "get", "-field=ingest_token", "secret/goldmane-edge-aggregator"]
KUBECTL_COMMAND = ["kubectl", "get", "pv,pvc,externalsecrets.external-secrets.io,ingress", "-A", "-o", "json"]
UNOWNED = "(unowned)"

NFS_DRIVER = "nfs.csi.k8s.io"
MIDDLEWARES = "traefik.ingress.kubernetes.io/router.middlewares"
AUTHENTIK_MIDDLEWARES = frozenset({
    "traefik-authentik-forward-auth@kubernetescrd",
    "traefik-authentik-forward-auth-public@kubernetescrd",
})
HELM_RELEASE = "meta.helm.sh/release-name"
# ExternalSecret store -> (target Service, via). vault-database serves
# static-creds/pg-<role> and static-creds/mysql-<role>; both engines run in
# dbaas. Any other store (calico-system's kubernetes-provider SecretStore)
# gives no edge.
STORES = {
    "vault-database": ("dbaas", "database"),
    "vault-kv": ("vault", "vault"),
    "vault-tenant": ("vault", "vault"),
    "cloud-vault": ("vault", "vault"),
}
PV_TYPES = ("kubernetes_persistent_volume", "kubernetes_persistent_volume_v1")
PVC_TYPES = ("kubernetes_persistent_volume_claim", "kubernetes_persistent_volume_claim_v1")
NAMESPACE_TYPES = ("kubernetes_namespace", "kubernetes_namespace_v1")


class PushError(Exception):
    """The push could not be completed; reported in one line, never fatal."""


# ── JSON access ──────────────────────────────────────────────────────────────

def _obj(value: JSON) -> JSONObject:
    return value if isinstance(value, dict) else {}


def _list(value: JSON) -> list[JSON]:
    return value if isinstance(value, list) else []


def _str(value: JSON) -> str:
    return value if isinstance(value, str) else ""


def _block(value: JSON) -> JSONObject:
    """First element of a Terraform nested block (a one-element list)."""
    items = _list(value)
    return _obj(items[0]) if items else {}


def _path(value: JSON, *keys: str) -> JSON:
    for key in keys:
        value = _obj(value).get(key)
    return value


# ── Edges ────────────────────────────────────────────────────────────────────

@dataclass(frozen=True)
class Edge:
    src: str
    dst: str
    via: str
    provenance: str
    # The Kubernetes object behind the edge, <Kind>/<namespace>/<name>. Drift
    # compares on it, so a second ExternalSecret made by hand in a namespace
    # that already reads Vault still shows up (outcome.drift-visible).
    object: str
    stack: str = ""
    helm: bool = False

    def sort_key(self) -> tuple[str, str, str, str]:
        return (self.src, self.dst, self.via, self.provenance)


def _keep(edge: Edge) -> bool:
    return edge.src != "" and edge.src != edge.dst


def _middlewares_use_authentik(annotations: JSONObject) -> bool:
    names = {m.strip() for m in _str(annotations.get(MIDDLEWARES)).split(",")}
    return bool(names & AUTHENTIK_MIDDLEWARES)


# ── Declared ─────────────────────────────────────────────────────────────────

@dataclass(frozen=True)
class Resource:
    address: str
    type: str
    values: JSONObject


def _resources(module: JSONObject) -> Iterator[Resource]:
    for item in _list(module.get("resources")):
        res = _obj(item)
        if res.get("mode", "managed") != "managed":
            continue
        yield Resource(_str(res.get("address")), _str(res.get("type")), _obj(res.get("values")))
    for child in _list(module.get("child_modules")):
        yield from _resources(_obj(child))


def root_module(show: JSON) -> JSONObject | None:
    """The root module of plan JSON (planned_values) or state JSON (values).

    None when the document is not `tofu show -json` output at all. State with
    no resources has no `values` key and is a valid, empty stack."""
    doc = _obj(show)
    if "format_version" not in doc:
        return None
    if "planned_values" in doc:
        return _obj(_path(doc, "planned_values", "root_module"))
    return _obj(_path(doc, "values", "root_module"))


@dataclass(frozen=True)
class StackEdges:
    edges: list[Edge]
    namespaces: list[str]
    # PVCs the stack declares, by object. A PVC on a dynamic NFS class has no
    # PV in the plan, so its server is known only live; drift does not report
    # its Live Edge as undeclared (spec Assumptions: read from the Live side).
    claims: list[str]


def stack_edges(stack: str, module: JSONObject) -> StackEdges:
    resources = list(_resources(module))
    provenance = "stacks/%s: " % stack
    edges: list[Edge] = []
    namespaces: set[str] = set()
    claims: list[str] = []
    pvc_by_volume: dict[str, Resource] = {}
    pvc_by_name: dict[tuple[str, str], Resource] = {}

    for res in resources:
        if res.type in PVC_TYPES:
            meta = _block(res.values.get("metadata"))
            ns, name = _str(meta.get("namespace")), _str(meta.get("name"))
            pvc_by_name[(ns, name)] = res
            volume = _str(_block(res.values.get("spec")).get("volume_name"))
            if volume:
                pvc_by_volume[volume] = res
            claims.append("PersistentVolumeClaim/%s/%s" % (ns, name))

    for res in resources:
        if res.type in NAMESPACE_TYPES:
            namespaces.add(_str(_block(res.values.get("metadata")).get("name")))
        elif res.type in PV_TYPES:
            edge = _declared_nfs(stack, res, pvc_by_volume, pvc_by_name)
            if edge:
                edges.append(edge)
        elif res.type == "kubernetes_manifest":
            manifest = _obj(res.values.get("manifest"))
            if manifest.get("kind") != "ExternalSecret":
                continue
            target = STORES.get(_str(_path(manifest, "spec", "secretStoreRef", "name")))
            if target:
                ns = _str(_path(manifest, "metadata", "namespace"))
                name = _str(_path(manifest, "metadata", "name"))
                edges.append(Edge(ns, target[0], target[1], provenance + res.address,
                                  "ExternalSecret/%s/%s" % (ns, name), stack))
        elif res.type == "kubernetes_ingress_v1":
            meta = _block(res.values.get("metadata"))
            if _middlewares_use_authentik(_obj(meta.get("annotations"))):
                ns, name = _str(meta.get("namespace")), _str(meta.get("name"))
                edges.append(Edge(ns, "authentik", "authentik", provenance + res.address,
                                  "Ingress/%s/%s" % (ns, name), stack))

    # declared.no-cloud: p-* namespaces belong to Cloud, not to this repo.
    edges = [e for e in edges if _keep(e) and not e.src.startswith("p-")]
    owned = sorted(n for n in namespaces if n and not n.startswith("p-"))
    return StackEdges(edges, owned, claims)


def _declared_nfs(stack: str, pv: Resource, by_volume: Mapping[str, Resource],
                  by_name: Mapping[tuple[str, str], Resource]) -> Edge | None:
    spec = _block(pv.values.get("spec"))
    csi = _block(_block(spec.get("persistent_volume_source")).get("csi"))
    if csi.get("driver") != NFS_DRIVER:
        return None
    server = _str(_obj(csi.get("volume_attributes")).get("server"))
    if not server:
        return None
    pv_name = _str(_block(pv.values.get("metadata")).get("name"))
    claim_ref = _block(spec.get("claim_ref"))
    ref = (_str(claim_ref.get("namespace")), _str(claim_ref.get("name")))
    pvc = by_volume.get(pv_name) or by_name.get(ref)
    if pvc:
        meta = _block(pvc.values.get("metadata"))
        ns, name, address = _str(meta.get("namespace")), _str(meta.get("name")), pvc.address
    elif ref[0] and ref[1]:
        (ns, name), address = ref, pv.address
    else:
        return None
    return Edge(ns, "nfs:" + server, "nfs", "stacks/%s: %s" % (stack, address),
                "PersistentVolumeClaim/%s/%s" % (ns, name), stack)


def declared(shows: Mapping[str, JSON]) -> JSONObject:
    """Declared Edges and stack ownership of every stack in `shows`."""
    edges: list[Edge] = []
    namespaces: dict[str, JSON] = {}
    claims: set[str] = set()
    for stack in sorted(shows):
        module = root_module(shows[stack])
        if module is None:
            continue
        result = stack_edges(stack, module)
        edges.extend(result.edges)
        namespaces[stack] = list(result.namespaces)
        claims.update(result.claims)
    edges.sort(key=Edge.sort_key)
    claim_list: list[JSON] = [c for c in sorted(claims)]
    return {
        "declared": [_declared_json(e) for e in edges],
        "stack_namespaces": namespaces,
        "claims": claim_list,
    }


def _declared_json(edge: Edge) -> JSONObject:
    return {"src": edge.src, "dst": edge.dst, "via": edge.via, "provenance": edge.provenance,
            "stack": edge.stack, "object": edge.object}


# ── Live ─────────────────────────────────────────────────────────────────────

def _is_helm(meta: JSONObject) -> bool:
    return HELM_RELEASE in _obj(meta.get("annotations"))


def live_edges(kubectl: JSON) -> list[Edge]:
    items = [_obj(i) for i in _list(_obj(kubectl).get("items"))]
    helm_claims = {
        "%s/%s" % (_str(_path(i, "metadata", "namespace")), _str(_path(i, "metadata", "name")))
        for i in items
        if i.get("kind") == "PersistentVolumeClaim" and _is_helm(_obj(i.get("metadata")))
    }
    edges: list[Edge] = []
    for item in items:
        kind = _str(item.get("kind"))
        meta = _obj(item.get("metadata"))
        spec = _obj(item.get("spec"))
        ns, name = _str(meta.get("namespace")), _str(meta.get("name"))
        ident = "%s/%s/%s" % (kind, ns, name)
        if kind == "PersistentVolume":
            csi = _obj(spec.get("csi"))
            server = _str(_obj(csi.get("volumeAttributes")).get("server"))
            claim = _obj(spec.get("claimRef"))
            cns, cname = _str(claim.get("namespace")), _str(claim.get("name"))
            if csi.get("driver") != NFS_DRIVER or not server or not cns or not cname:
                continue
            ident = "PersistentVolumeClaim/%s/%s" % (cns, cname)
            helm = _is_helm(meta) or ("%s/%s" % (cns, cname)) in helm_claims
            edges.append(Edge(cns, "nfs:" + server, "nfs", ident, ident, helm=helm))
        elif kind == "ExternalSecret":
            target = STORES.get(_str(_path(spec, "secretStoreRef", "name")))
            if target:
                edges.append(Edge(ns, target[0], target[1], ident, ident, helm=_is_helm(meta)))
        elif kind == "Ingress":
            if _middlewares_use_authentik(_obj(meta.get("annotations"))):
                edges.append(Edge(ns, "authentik", "authentik", ident, ident, helm=_is_helm(meta)))
    edges = [e for e in edges if _keep(e)]
    edges.sort(key=Edge.sort_key)
    return edges


def live(kubectl: JSON) -> JSONObject:
    out: list[JSON] = []
    for edge in live_edges(kubectl):
        entry: JSONObject = {"src": edge.src, "dst": edge.dst, "via": edge.via,
                             "provenance": edge.provenance}
        if edge.helm:
            # Made by a Helm release whose values live in Terraform: a Live
            # Edge no plan JSON can declare, so drift leaves it alone.
            entry["helm"] = True
        out.append(entry)
    return {"live": out}


# ── Ingest body ──────────────────────────────────────────────────────────────

_CONTRACT_KEYS_DECLARED = ("src", "dst", "via", "provenance", "stack")
_CONTRACT_KEYS_LIVE = ("src", "dst", "via", "provenance")


def ingest_body(declared_doc: JSON, live_doc: JSON | None,
                retired: Iterable[str] = ()) -> JSONObject:
    """The PUT /v1/config-edges body (contracts/README.md, "Ingest body").

    Each retired stack (see retired_stacks) joins the scope with no edges and
    no namespaces, so the aggregator deletes what it still holds for it."""
    doc = _obj(declared_doc)
    namespaces = dict(_obj(doc.get("stack_namespaces")))
    for stack in retired:
        namespaces.setdefault(stack, [])
    stacks = sorted(namespaces)
    in_scope = set(stacks)
    body_declared: list[JSON] = [
        {k: _obj(e).get(k) for k in _CONTRACT_KEYS_DECLARED}
        for e in _list(doc.get("declared")) if _str(_obj(e).get("stack")) in in_scope
    ]
    body_live: list[JSON] = []
    if live_doc is not None:
        body_live = [{k: _obj(e).get(k) for k in _CONTRACT_KEYS_LIVE}
                     for e in _list(_obj(live_doc).get("live"))]
    return {
        "scope": {"stacks": list(stacks), "live": live_doc is not None},
        "declared": body_declared,
        "live": body_live,
        "stack_namespaces": {s: _sorted_strings(namespaces[s]) for s in stacks},
    }


def _sorted_strings(value: JSON) -> list[JSON]:
    return [s for s in sorted(_str(v) for v in _list(value))]


def existing_stacks(ref: str) -> set[str] | None:
    """Stacks on git commit ref: names with a stacks/<name>/terragrunt.hcl,
    scaffolds (_*) left out, as the nightly plan loop does. The nightly passes
    master as fetched at push time, not its own checkout, which can predate a
    stack that landed and applied mid-run. None when git cannot read ref or it
    holds no stack: a broken fetch must not read as every stack deleted."""
    try:
        listing = subprocess.run(["git", "ls-tree", "-r", "--name-only", ref, "--", "stacks/"],
                                 capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.SubprocessError):
        return None
    if listing.returncode != 0:
        return None
    found: set[str] = set()
    for path in listing.stdout.splitlines():
        parts = path.split("/")
        if len(parts) == 3 and parts[2] == "terragrunt.hcl" and not parts[1].startswith("_"):
            found.add(parts[1])
    return found or None


def retired_stacks(previous_graph: JSON, existing: set[str], planned: set[str]) -> list[str]:
    """Stacks the aggregator still owns namespaces for whose directory is gone
    from stacks/: deleted or renamed on master (refresh.nightly). A stack that
    exists but did not plan is not retired; it keeps its Declared Edges."""
    known = _obj(_obj(previous_graph).get("stack_namespaces"))
    return sorted(s for s in known if s not in existing and s not in planned)


# ── Drift ────────────────────────────────────────────────────────────────────

def _owners(namespaces: JSONObject) -> dict[str, str]:
    owners: dict[str, str] = {}
    for stack in sorted(namespaces):
        for ns in _list(namespaces[stack]):
            owners.setdefault(_str(ns), stack)
    return owners


def drift(declared_doc: JSON, live_doc: JSON, previous_graph: JSON | None) -> JSONObject:
    """Edge drift (drift.compare): live-only and declared-only edges.

    Compared on (src, dst, via, object). Observed Edges are never read
    (drift.observed-exempt). A live-only edge is skipped when it cannot be
    drift: a p-* source (declared.no-cloud), an object made by a Helm release,
    a PVC some stack declares on a dynamic NFS class, or a namespace whose
    owning stack was not planned this run, so its Declared Edges are unknown
    (refresh.nightly). Ownership comes from this run's plans, then from the
    previous graph's stack_namespaces."""
    doc = _obj(declared_doc)
    planned = _obj(doc.get("stack_namespaces"))
    owners = _owners(_obj(_obj(previous_graph).get("stack_namespaces")))
    owners.update(_owners(planned))
    claims = {_str(c) for c in _list(doc.get("claims"))}

    declared_entries = [_obj(e) for e in _list(doc.get("declared"))]
    live_entries = [_obj(e) for e in _list(_obj(live_doc).get("live"))]

    def key(e: JSONObject) -> tuple[str, str, str, str]:
        obj = _str(e.get("object")) or _str(e.get("provenance"))
        return (_str(e.get("src")), _str(e.get("dst")), _str(e.get("via")), obj)

    declared_keys = {key(e) for e in declared_entries}
    live_keys = {key(e) for e in live_entries}
    findings: list[JSONObject] = []

    for e in declared_entries:
        if key(e) not in live_keys:
            findings.append(_finding(_str(e.get("stack")), "declared-only", e))

    for e in live_entries:
        if key(e) in declared_keys or e.get("helm") is True:
            continue
        src = _str(e.get("src"))
        if src.startswith("p-"):
            continue
        if e.get("via") == "nfs" and _str(e.get("provenance")) in claims:
            continue
        owner = owners.get(src, UNOWNED)
        if owner != UNOWNED and owner not in planned:
            continue
        findings.append(_finding(owner, "live-only", e))

    findings.sort(key=lambda f: (_str(f["stack"]), _str(f["side"]), _str(f["src"]),
                                 _str(f["dst"]), _str(f["provenance"])))
    return {"findings": list(findings)}


def _finding(stack: str, side: str, e: JSONObject) -> JSONObject:
    return {"stack": stack, "side": side, "src": e.get("src"), "dst": e.get("dst"),
            "via": e.get("via"), "provenance": e.get("provenance")}


# ── Push ─────────────────────────────────────────────────────────────────────

def ingest_url(env: Mapping[str, str]) -> str:
    return env.get("SERVICE_GRAPH_INGEST_URL") or DEFAULT_INGEST_URL


def vault_token() -> str:
    try:
        run = subprocess.run(TOKEN_COMMAND, capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.SubprocessError) as err:
        raise PushError("cannot run vault: %s" % err) from err
    token = run.stdout.strip()
    if run.returncode != 0 or not token:
        raise PushError("vault kv get secret/goldmane-edge-aggregator gave no ingest_token (exit %d)"
                        % run.returncode)
    return token


def push(body: JSONObject, url: str, token: Callable[[], str]) -> int:
    """PUT the body. Always returns 0: the graph never fails CI."""
    scope = _obj(body.get("scope"))
    summary = "%d stacks, %d declared, %d live" % (
        len(_list(scope.get("stacks"))), len(_list(body.get("declared"))), len(_list(body.get("live"))))
    try:
        data = json.dumps(body).encode()
        req = urllib.request.Request(url, data=data, method="PUT", headers={
            "Authorization": "Bearer " + token(), "Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=30) as resp:
            status = resp.status
        print("service graph: pushed %s to %s (HTTP %d)" % (summary, url, status))
    except urllib.error.HTTPError as err:
        print("service graph: push refused by %s with HTTP %d; graph not refreshed" % (url, err.code))
    except (PushError, urllib.error.URLError, OSError, ValueError) as err:
        print("service graph: push failed (%s); graph not refreshed" % str(err).replace("\n", " "))
    return 0


# ── CLI ──────────────────────────────────────────────────────────────────────

def _read_json(path: str) -> JSON:
    with open(path) as fh:
        doc: JSON = json.load(fh)
    return doc


def _write_json(doc: JSON, path: str | None) -> None:
    text = json.dumps(doc, indent=1, sort_keys=False) + "\n"
    if path:
        with open(path, "w") as fh:
            fh.write(text)
    else:
        sys.stdout.write(text)


def _cmd_declared(args: argparse.Namespace) -> int:
    shows: dict[str, JSON] = {}
    for pair in args.shows:
        stack, sep, path = pair.partition("=")
        if not sep or not stack:
            print("service graph: ignoring %r, want <stack>=<show.json>" % pair, file=sys.stderr)
            continue
        try:
            doc = _read_json(path)
        except (OSError, ValueError) as err:
            print("service graph: %s left out (keeps its previous Declared Edges): %s" % (stack, err),
                  file=sys.stderr)
            continue
        if root_module(doc) is None:
            print("service graph: %s left out (keeps its previous Declared Edges): not tofu show -json output"
                  % stack, file=sys.stderr)
            continue
        shows[stack] = doc
    _write_json(declared(shows), args.output)
    return 0


def _cmd_live(args: argparse.Namespace) -> int:
    try:
        if args.source:
            kubectl = _read_json(args.source)
        else:
            run = subprocess.run(KUBECTL_COMMAND, capture_output=True, text=True, timeout=300, check=True)
            kubectl = json.loads(run.stdout)
    except (OSError, ValueError, subprocess.SubprocessError) as err:
        print("service graph: cannot read the cluster: %s" % str(err).replace("\n", " "), file=sys.stderr)
        return 1
    _write_json(live(kubectl), args.output)
    return 0


def _cmd_drift(args: argparse.Namespace) -> int:
    previous: JSON | None = None
    if args.previous_graph:
        try:
            previous = _read_json(args.previous_graph)
        except (OSError, ValueError) as err:
            print("service graph: previous graph unreadable (%s); ownership from this run only" % err,
                  file=sys.stderr)
    _write_json(drift(_read_json(args.declared), _read_json(args.live), previous), args.output)
    return 0


def _cmd_push(args: argparse.Namespace) -> int:
    try:
        declared_doc = _read_json(args.declared)
        live_doc = _read_json(args.live) if args.live else None
    except (OSError, ValueError) as err:
        print("service graph: push skipped, input unreadable (%s); graph not refreshed" % err)
        return 0
    retired: list[str] = []
    if args.previous_graph:
        existing = existing_stacks(args.stacks_ref)
        try:
            previous = _read_json(args.previous_graph)
        except (OSError, ValueError) as err:
            previous = None
            print("service graph: previous graph unreadable (%s); no stack retired" % err, file=sys.stderr)
        if existing is None:
            print("service graph: no stack found at %s; no stack retired" % args.stacks_ref, file=sys.stderr)
        elif previous is not None:
            planned = {str(s) for s in _obj(_obj(declared_doc).get("stack_namespaces"))}
            retired = retired_stacks(previous, existing, planned)
            if retired:
                print("service graph: retiring stacks gone from %s: %s"
                      % (args.stacks_ref, " ".join(retired)), file=sys.stderr)
    return push(ingest_body(declared_doc, live_doc, retired), ingest_url(os.environ), vault_token)


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    sub = ap.add_subparsers(dest="command", required=True)

    p = sub.add_parser("declared")
    p.add_argument("-o", "--output")
    p.add_argument("shows", nargs="*", metavar="STACK=SHOW.json")
    p.set_defaults(func=_cmd_declared)

    p = sub.add_parser("live")
    p.add_argument("--from", dest="source", metavar="KUBECTL.json")
    p.add_argument("-o", "--output")
    p.set_defaults(func=_cmd_live)

    p = sub.add_parser("drift")
    p.add_argument("declared")
    p.add_argument("live")
    p.add_argument("--previous-graph")
    p.add_argument("-o", "--output")
    p.set_defaults(func=_cmd_drift)

    p = sub.add_parser("push")
    p.add_argument("declared")
    p.add_argument("live", nargs="?")
    p.add_argument("--previous-graph", help="GET /v1/graph output; its stacks with no "
                   "stacks/<stack>/terragrunt.hcl on --stacks-ref are retired")
    p.add_argument("--stacks-ref", default="FETCH_HEAD", help="git commit to read stacks/ from")
    p.set_defaults(func=_cmd_push)

    args = ap.parse_args(argv)
    func: Callable[[argparse.Namespace], int] = args.func
    return func(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
