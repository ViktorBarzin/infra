#!/usr/bin/env python3
"""Tests for extract.py, the service graph extractor (spec 009).

Run: python3 scripts/service-graph/extract_test.py   (or pytest on this file)

testdata/ holds real `scripts/tg show -json` output (immich state, dbaas and
monitoring plans) and a real `kubectl get pv,pvc,externalsecrets,ingress -A -o
json`, trimmed to the objects behind specs/009-service-graph/contracts/
ingest.example.json plus a few that must give no edge. The contract fixtures
are read from the spec directory, so the extractor and the aggregator are
tested against the same bytes.
"""
import contextlib
import copy
import http.server
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest import mock

_HERE = os.path.dirname(os.path.abspath(__file__))
_REPO = os.path.dirname(os.path.dirname(_HERE))
_TESTDATA = os.path.join(_HERE, "testdata")
_CONTRACTS = os.path.join(_REPO, "specs", "009-service-graph", "contracts")
_EXTRACT = os.path.join(_HERE, "extract.py")

_spec = importlib.util.spec_from_file_location("extract", _EXTRACT)
ex = importlib.util.module_from_spec(_spec)
sys.modules["extract"] = ex  # dataclasses resolve annotations through sys.modules
_spec.loader.exec_module(ex)


def _load(path):
    with open(path) as fh:
        return json.load(fh)


def _fixture(name):
    return _load(os.path.join(_TESTDATA, name))


def _contract(name):
    return _load(os.path.join(_CONTRACTS, name))


SHOWS = {
    "dbaas": "dbaas.plan.json",
    "immich": "immich.state.json",
    "monitoring": "monitoring.plan.json",
}


def _declared_doc(stacks=("dbaas", "immich", "monitoring")):
    return ex.declared({s: _fixture(SHOWS[s]) for s in stacks})


def _live_doc(kubectl=None):
    return ex.live(kubectl if kubectl is not None else _fixture("live.kubectl.json"))


def _plan(resources, child_modules=()):
    """A minimal plan JSON with the given root resources and child modules."""
    root = {"resources": list(resources)}
    if child_modules:
        root["child_modules"] = list(child_modules)
    return {"format_version": "1.2", "planned_values": {"root_module": root}}


def _res(address, rtype, values):
    return {"address": address, "mode": "managed", "type": rtype,
            "name": address.rsplit(".", 1)[-1], "values": values}


def _es(address, namespace, name, store):
    return _res(address, "kubernetes_manifest", {"manifest": {
        "apiVersion": "external-secrets.io/v1", "kind": "ExternalSecret",
        "metadata": {"name": name, "namespace": namespace},
        "spec": {"secretStoreRef": {"kind": "ClusterSecretStore", "name": store}}}})


def _ns(address, name, rtype="kubernetes_namespace"):
    return _res(address, rtype, {"metadata": [{"name": name}]})


def _ingress(address, namespace, name, middlewares):
    return _res(address, "kubernetes_ingress_v1", {"metadata": [{
        "name": name, "namespace": namespace,
        "annotations": {"traefik.ingress.kubernetes.io/router.middlewares": middlewares}}]})


def _nfs_pair(module, namespace, name, server="192.168.1.127"):
    pv = _res(module + ".kubernetes_persistent_volume.this", "kubernetes_persistent_volume", {
        "metadata": [{"name": name}],
        "spec": [{"claim_ref": [{"name": name, "namespace": namespace}],
                  "persistent_volume_source": [{"csi": [{
                      "driver": "nfs.csi.k8s.io",
                      "volume_attributes": {"server": server, "share": "/srv/nfs/x"}}]}]}]})
    pvc = _res(module + ".kubernetes_persistent_volume_claim.this", "kubernetes_persistent_volume_claim", {
        "metadata": [{"name": name, "namespace": namespace}],
        "spec": [{"volume_name": name}]})
    return {"address": module, "resources": [pv, pvc]}


def _contract_edges(edges):
    return [{k: e[k] for k in ("src", "dst", "via", "provenance", "stack") if k in e} for e in edges]


class TestDeclared(unittest.TestCase):
    def test_graph_ingest_real_plans_give_the_contract_declared_edges(self):
        """graph.ingest, declared.from-plan: plan JSON (dbaas, monitoring, nested
        two modules deep) and state JSON (immich) give exactly the contract's
        Declared Edges and stack ownership."""
        doc = _declared_doc()
        want = _contract("ingest.example.json")
        self.assertEqual(_contract_edges(doc["declared"]), want["declared"])
        self.assertEqual(doc["stack_namespaces"], want["stack_namespaces"])

    def test_declared_kinds_us4_1_nfs_vault_database_and_authentik(self):
        """declared.kinds (US4 scenario 1): an NFS volume, an ExternalSecret on
        database/static-creds/pg-immich, a Vault ExternalSecret and a
        forward-auth ingress in immich give the four edges, each with its
        resource address."""
        plan = _plan(
            [
                _ns("kubernetes_namespace.immich", "immich"),
                _es("kubernetes_manifest.db_creds", "immich", "immich-db", "vault-database"),
                _es("kubernetes_manifest.secrets", "immich", "immich-secrets", "vault-kv"),
            ],
            [
                _nfs_pair("module.nfs_library", "immich", "immich-library"),
                {"address": "module.ingress", "resources": [_ingress(
                    "module.ingress.kubernetes_ingress_v1.proxied-ingress", "immich", "immich",
                    "traefik-retry@kubernetescrd,traefik-authentik-forward-auth@kubernetescrd")]},
            ])
        doc = ex.declared({"immich": plan})
        got = {(e["dst"], e["via"], e["provenance"]) for e in doc["declared"]}
        self.assertEqual(got, {
            ("nfs:192.168.1.127", "nfs", "stacks/immich: module.nfs_library.kubernetes_persistent_volume_claim.this"),
            ("dbaas", "database", "stacks/immich: kubernetes_manifest.db_creds"),
            ("vault", "vault", "stacks/immich: kubernetes_manifest.secrets"),
            ("authentik", "authentik", "stacks/immich: module.ingress.kubernetes_ingress_v1.proxied-ingress"),
        })
        self.assertTrue(all(e["src"] == "immich" and e["stack"] == "immich" for e in doc["declared"]))

    def test_service_key_nfs_target_names_the_server(self):
        """service.key: an NFS target is nfs:<server>, and the second server
        (navidrome's 192.168.1.13) is a Service of its own."""
        plan = _plan([], [_nfs_pair("module.music", "navidrome", "navidrome-music", "192.168.1.13")])
        doc = ex.declared({"navidrome": plan})
        self.assertEqual([e["dst"] for e in doc["declared"]], ["nfs:192.168.1.13"])

    def test_nfs_source_falls_back_to_claim_ref_when_volume_name_is_unknown(self):
        """declared.kinds: a PVC whose volume_name is unknown at plan time is
        still found through the PV's claim_ref."""
        group = _nfs_pair("module.v", "immich", "immich-upload")
        del group["resources"][1]["values"]["spec"][0]["volume_name"]
        doc = ex.declared({"immich": _plan([], [group])})
        self.assertEqual([(e["src"], e["provenance"]) for e in doc["declared"]],
                         [("immich", "stacks/immich: module.v.kubernetes_persistent_volume_claim.this")])

    def test_other_stores_and_middlewares_give_no_edge(self):
        """declared.kinds: only the four derivations give an edge. A
        kubernetes-provider store, a non-ExternalSecret manifest, a non-NFS PV
        and an ingress without forward-auth give none."""
        plan = _plan([
            _es("kubernetes_manifest.tls", "goldmane-edge-aggregator", "goldmane-client-tls", "calico-system"),
            _res("kubernetes_manifest.store", "kubernetes_manifest", {"manifest": {
                "kind": "ObjectStore", "metadata": {"name": "s", "namespace": "dbaas"}, "spec": {}}}),
            _res("kubernetes_persistent_volume.local", "kubernetes_persistent_volume", {
                "metadata": [{"name": "local"}],
                "spec": [{"persistent_volume_source": [{"csi": [{"driver": "csi.proxmox.sinextra.dev",
                                                                  "volume_attributes": {}}]}]}]}),
            _ingress("kubernetes_ingress_v1.open", "x", "open",
                     "traefik-retry@kubernetescrd,learn-strip-authentik-headers@kubernetescrd"),
        ])
        self.assertEqual(ex.declared({"x": plan})["declared"], [])

    def test_forward_auth_public_and_tenant_and_cloud_stores(self):
        """declared.kinds: forward-auth-public counts as Authentik; vault-tenant
        and cloud-vault count as Vault; a MySQL role on vault-database counts
        as dbaas."""
        plan = _plan([
            _ingress("kubernetes_ingress_v1.pub", "novelapp", "pub",
                     "traefik-authentik-forward-auth-public@kubernetescrd"),
            _es("kubernetes_manifest.t", "novelapp", "novelapp-secrets", "vault-tenant"),
            _es("kubernetes_manifest.c", "novelapp", "c", "cloud-vault"),
            _es("kubernetes_manifest.m", "novelapp", "mysql", "vault-database"),
        ])
        got = sorted((e["dst"], e["via"]) for e in ex.declared({"novelapp": plan})["declared"])
        self.assertEqual(got, [("authentik", "authentik"), ("dbaas", "database"),
                               ("vault", "vault"), ("vault", "vault")])

    def test_declared_no_cloud_p_namespaces_give_no_edges_and_no_ownership(self):
        """declared.no-cloud: an edge whose source is a p-* namespace is
        dropped, and a p-* namespace is not recorded as owned."""
        plan = _plan([
            _ns("kubernetes_namespace.p", "p-fleet-boot"),
            _es("kubernetes_manifest.p", "p-fleet-boot", "auth", "vault-kv"),
        ])
        doc = ex.declared({"cloud": plan})
        self.assertEqual(doc["declared"], [])
        self.assertEqual(doc["stack_namespaces"], {"cloud": []})

    def test_self_edges_are_dropped(self):
        """Contract rule: dbaas's pg-restore-test-creds reads vault-database, a
        dbaas -> dbaas edge, which is dropped."""
        doc = _declared_doc(("dbaas",))
        self.assertFalse([e for e in doc["declared"] if e["src"] == e["dst"]])
        self.assertNotIn("pg_restore_test_creds", json.dumps(doc["declared"]))

    def test_namespace_v1_counts_and_a_stack_without_namespaces_gets_empty_list(self):
        """Contract rule: every stack in scope is a stack_namespaces key, with []
        when it creates none; kubernetes_namespace_v1 counts like
        kubernetes_namespace."""
        doc = ex.declared({
            "status-page": _plan([_ns("kubernetes_namespace_v1.s", "status-page", "kubernetes_namespace_v1")]),
            "cloudflared": _plan([]),
        })
        self.assertEqual(doc["stack_namespaces"], {"cloudflared": [], "status-page": ["status-page"]})

    def test_data_sources_are_ignored(self):
        """declared.from-plan: only managed resources declare anything."""
        es = _es("data.kubernetes_manifest.x", "immich", "x", "vault-kv")
        es["mode"] = "data"
        self.assertEqual(ex.declared({"immich": _plan([es])})["declared"], [])


class TestLive(unittest.TestCase):
    def test_live_from_cluster_real_objects_give_the_contract_live_edges(self):
        """live.from-cluster, graph.ingest: one kubectl read of the four kinds
        gives exactly the contract's Live Edges. The fixture also holds a
        calico-system store, dbaas's self-edge, a Proxmox PV and an ingress
        without forward-auth, none of which give an edge."""
        doc = _live_doc()
        want = _contract("ingest.example.json")["live"]
        self.assertEqual(_contract_edges(doc["live"]), want)

    def test_unbound_nfs_pv_gives_no_edge(self):
        """live.from-cluster: an NFS PV with no claimRef has no source Service."""
        kubectl = {"items": [{"kind": "PersistentVolume", "metadata": {"name": "free"},
                              "spec": {"csi": {"driver": "nfs.csi.k8s.io",
                                               "volumeAttributes": {"server": "192.168.1.127"}}}}]}
        self.assertEqual(_live_doc(kubectl)["live"], [])

    def test_helm_made_objects_are_marked(self):
        """drift.compare: the grafana ingress comes from Helm values, so it is a
        Live Edge that no plan can declare; it is marked for the drift step."""
        helm = [e["provenance"] for e in _live_doc()["live"] if e.get("helm")]
        self.assertEqual(helm, ["Ingress/monitoring/grafana"])


class TestIngestBody(unittest.TestCase):
    def test_graph_ingest_body_equals_the_contract_fixture(self):
        """graph.ingest: declared + live of dbaas, immich and monitoring give
        the contract's PUT body byte for byte, as JSON."""
        body = ex.ingest_body(_declared_doc(), _live_doc())
        self.assertEqual(body, _contract("ingest.example.json"))

    def test_refresh_apply_scope_is_exactly_the_applied_stacks(self):
        """refresh.apply (US4 scenario 2): after an apply of two stacks the
        body replaces those two stacks' Declared Edges and all Live Edges."""
        body = ex.ingest_body(_declared_doc(("immich", "monitoring")), _live_doc())
        self.assertEqual(body["scope"], {"stacks": ["immich", "monitoring"], "live": True})
        self.assertEqual({e["stack"] for e in body["declared"]}, {"immich", "monitoring"})
        self.assertEqual(sorted(body["stack_namespaces"]), ["immich", "monitoring"])

    def test_without_live_the_scope_leaves_live_edges_alone(self):
        """graph.ingest: scope.live false requires an empty live list."""
        body = ex.ingest_body(_declared_doc(("immich",)), None)
        self.assertEqual(body["scope"], {"stacks": ["immich"], "live": False})
        self.assertEqual(body["live"], [])


class TestRetiredStacks(unittest.TestCase):
    """refresh.nightly: a stack deleted or renamed on master loses its Declared
    Edges and stack ownership at the next nightly push (review finding F2)."""

    def test_refresh_nightly_deleted_stack_is_purged_from_the_graph(self):
        """refresh.nightly: a stack the previous graph owns but that has no
        directory under stacks/ goes into scope with no edges and no
        namespaces, so the aggregator deletes its rows."""
        retired = ex.retired_stacks(_contract("graph.example.json"),
                                    existing={"authentik", "dbaas", "immich", "monitoring",
                                              "navidrome", "nextcloud", "redis", "traefik", "vault"},
                                    planned={"dbaas", "immich", "monitoring"})
        self.assertEqual(retired, ["forgejo"])
        body = ex.ingest_body(_declared_doc(), _live_doc(), retired)
        self.assertEqual(body["scope"]["stacks"], ["dbaas", "forgejo", "immich", "monitoring"])
        self.assertEqual(body["stack_namespaces"]["forgejo"], [])
        self.assertNotIn("forgejo", {e["stack"] for e in body["declared"]})
        contract = _contract("ingest.example.json")
        self.assertEqual(body["declared"], contract["declared"])
        self.assertEqual(body["live"], contract["live"])

    def test_refresh_nightly_stack_whose_plan_failed_is_not_purged(self):
        """refresh.nightly: a stack that still exists but did not plan keeps its
        previous Declared Edges: it stays out of scope."""
        names = set(_contract("graph.example.json")["stack_namespaces"])
        self.assertEqual(ex.retired_stacks(_contract("graph.example.json"), existing=names,
                                           planned={"immich"}), [])

    def test_refresh_nightly_push_cli_purges_stacks_gone_from_master(self):
        """refresh.nightly: `push --previous-graph G --stacks-ref REF` adds every
        stack of G with no stacks/<stack>/terragrunt.hcl at REF to scope."""
        with tempfile.TemporaryDirectory() as d:
            ref = _git_repo_with_stacks(d, [["authentik", "dbaas", "immich", "monitoring", "navidrome",
                                             "nextcloud", "redis", "traefik", "vault"]])
            body, out = _push_with_ref(d, ref)
        self.assertEqual(body["scope"]["stacks"], ["dbaas", "forgejo", "immich", "monitoring"], out)
        self.assertEqual(body["stack_namespaces"]["forgejo"], [])

    def test_refresh_nightly_stack_added_to_master_mid_run_is_not_purged(self):
        """refresh.nightly: a stack that lands on master during the run is in
        the previous graph (its apply pushed it) but missing from the checkout
        cloned at the start. Retirement reads master, not that stale checkout,
        so the stack keeps its Declared Edges and ownership."""
        with tempfile.TemporaryDirectory() as d:
            base = ["authentik", "dbaas", "immich", "monitoring", "nextcloud", "redis", "traefik", "vault"]
            master = _git_repo_with_stacks(d, [base, base + ["navidrome"]])
            # The working tree is the stale checkout: navidrome is not on disk.
            subprocess.run(["git", "-C", d, "checkout", "-q", "HEAD~1"], check=True)
            self.assertFalse(os.path.exists(os.path.join(d, "stacks", "navidrome")))
            body, out = _push_with_ref(d, master)
        self.assertEqual(body["scope"]["stacks"], ["dbaas", "forgejo", "immich", "monitoring"], out)
        self.assertNotIn("navidrome", body["stack_namespaces"])

    def test_refresh_nightly_unreadable_ref_or_no_stacks_purges_nothing(self):
        """refresh.nightly: a ref git cannot read, or one with no stack, is a
        broken fetch, not a repo with every stack deleted."""
        with tempfile.TemporaryDirectory() as d:
            with mock.patch.dict(os.environ, {"GIT_DIR": os.path.join(d, ".git")}):
                self.assertIsNone(ex.existing_stacks("FETCH_HEAD"))
            empty = _git_repo_with_stacks(d, [[]])
            only = _git_repo_with_stacks(d, [["immich", "_template"]])
            with mock.patch.dict(os.environ, {"GIT_DIR": os.path.join(d, ".git")}):
                self.assertIsNone(ex.existing_stacks(empty))
                self.assertEqual(ex.existing_stacks(only), {"immich"})
                self.assertIsNone(ex.existing_stacks("no-such-ref"))


def _git_repo_with_stacks(d, commits):
    """Commit each list of stack names in turn into the git repo at d (made if
    missing), as stacks/<name>/terragrunt.hcl; returns the last commit's sha."""
    if not os.path.isdir(os.path.join(d, ".git")):
        subprocess.run(["git", "init", "-q", d], check=True)
    git = ["git", "-C", d, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
    for names in commits:
        subprocess.run(git + ["rm", "-rq", "--ignore-unmatch", "stacks"], check=True)
        for name in names:
            os.makedirs(os.path.join(d, "stacks", name), exist_ok=True)
            open(os.path.join(d, "stacks", name, "terragrunt.hcl"), "w").close()
        os.makedirs(os.path.join(d, "stacks", "forgejo"), exist_ok=True)
        open(os.path.join(d, "stacks", "forgejo", "README"), "w").close()  # no terragrunt.hcl: not a stack
        subprocess.run(git + ["add", "-A"], check=True)
        subprocess.run(git + ["commit", "-qm", "stacks", "--allow-empty"], check=True)
    return subprocess.run(["git", "-C", d, "rev-parse", "HEAD"], check=True,
                          capture_output=True, text=True).stdout.strip()


def _push_with_ref(d, ref):
    """Run `push` against graph.example.json with retirement read from ref in
    the git repo at d; returns the one body the server received and the log."""
    declared_path = os.path.join(d, "declared.json")
    live_path = os.path.join(d, "live.json")
    with open(declared_path, "w") as fh:
        json.dump(_declared_doc(), fh)
    with open(live_path, "w") as fh:
        json.dump(_live_doc(), fh)
    out = io.StringIO()
    with _server(204) as (url, handler), \
            mock.patch.dict(os.environ, {"SERVICE_GRAPH_INGEST_URL": url,
                                         "GIT_DIR": os.path.join(d, ".git")}), \
            mock.patch.object(ex, "vault_token", lambda: "t0ken"), \
            contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
        code = ex.main(["push", declared_path, live_path,
                        "--previous-graph", os.path.join(_CONTRACTS, "graph.example.json"),
                        "--stacks-ref", ref])
    assert code == 0, out.getvalue()
    assert len(handler.requests) == 1, out.getvalue()
    return handler.requests[0]["body"], out.getvalue()


class TestDeclaredCli(unittest.TestCase):
    def test_refresh_nightly_a_stack_without_usable_json_keeps_its_edges(self):
        """refresh.nightly (US4 scenario 4): a stack whose plan JSON is missing,
        empty or broken is left out of scope, so the aggregator keeps its
        previous Declared Edges; the other stacks still go through."""
        with tempfile.TemporaryDirectory() as d:
            empty = os.path.join(d, "empty.json")
            broken = os.path.join(d, "broken.json")
            open(empty, "w").close()
            with open(broken, "w") as fh:
                fh.write('{"planned_values": ')
            out = os.path.join(d, "declared.json")
            run = subprocess.run(
                [sys.executable, _EXTRACT, "declared", "-o", out,
                 "immich=" + os.path.join(_TESTDATA, "immich.state.json"),
                 "forgejo=" + broken, "nextcloud=" + empty,
                 "vault=" + os.path.join(d, "missing.json")],
                capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, run.stderr)
            doc = _load(out)
        self.assertEqual(sorted(doc["stack_namespaces"]), ["immich"])
        for stack in ("forgejo", "nextcloud", "vault"):
            self.assertIn(stack, run.stderr)

    def test_refresh_nightly_every_planned_stack_is_in_scope(self):
        """refresh.nightly (US4 scenario 3): every stack handed over is in scope."""
        with tempfile.TemporaryDirectory() as d:
            out = os.path.join(d, "declared.json")
            args = [s + "=" + os.path.join(_TESTDATA, f) for s, f in SHOWS.items()]
            subprocess.run([sys.executable, _EXTRACT, "declared", "-o", out] + args, check=True)
            live_out = os.path.join(d, "live.json")
            subprocess.run([sys.executable, _EXTRACT, "live", "--from",
                            os.path.join(_TESTDATA, "live.kubectl.json"), "-o", live_out], check=True)
            body = ex.ingest_body(_load(out), _load(live_out))
        self.assertEqual(body, _contract("ingest.example.json"))


def _graph_prev():
    return _contract("graph.example.json")


class TestDrift(unittest.TestCase):
    def test_drift_compare_contract_fixtures_report_only_the_undeclared_ingress(self):
        """drift.compare, drift.observed-exempt: with the contract's declared and
        live sets, the one finding is dbaas's pma ingress, which the trimmed
        dbaas plan does not declare. Observed-only pairs in the previous graph
        (immich -> redis), Cloud's p-fleet-boot, Helm's grafana ingress and the
        namespaces of stacks this run did not plan are not findings."""
        findings = ex.drift(_declared_doc(), _live_doc(), _graph_prev())["findings"]
        self.assertEqual(findings, [{
            "stack": "dbaas", "side": "live-only", "src": "dbaas", "dst": "authentik",
            "via": "authentik", "provenance": "Ingress/dbaas/pma"}])

    def test_drift_us5_1_hand_made_external_secret_is_live_only(self):
        """drift.compare (US5 scenario 1, outcome.drift-visible): an
        ExternalSecret in immich that no stack declares is reported live-only
        with the object that made it, although immich -> vault is declared
        through other ExternalSecrets."""
        kubectl = _fixture("live.kubectl.json")
        kubectl["items"].append({"apiVersion": "external-secrets.io/v1", "kind": "ExternalSecret",
                                 "metadata": {"name": "by-hand", "namespace": "immich"},
                                 "spec": {"secretStoreRef": {"name": "vault-kv"}}})
        findings = ex.drift(_declared_doc(), _live_doc(kubectl), _graph_prev())["findings"]
        self.assertIn({"stack": "immich", "side": "live-only", "src": "immich", "dst": "vault",
                       "via": "vault", "provenance": "ExternalSecret/immich/by-hand"}, findings)

    def test_drift_us5_2_declared_edge_without_live_edge_is_declared_only(self):
        """drift.compare (US5 scenario 2): a Declared Edge with no Live Edge is
        reported declared-only, with its resource address and its stack."""
        kubectl = _fixture("live.kubectl.json")
        kubectl["items"] = [i for i in kubectl["items"]
                            if not (i["kind"] == "ExternalSecret" and i["metadata"]["name"] == "alert-digest")]
        findings = ex.drift(_declared_doc(), _live_doc(kubectl), _graph_prev())["findings"]
        self.assertIn({"stack": "monitoring", "side": "declared-only", "src": "monitoring",
                       "dst": "vault", "via": "vault",
                       "provenance": 'stacks/monitoring: module.monitoring.kubernetes_manifest.external_secret["alert_digest"]'},
                      findings)

    def test_drift_unowned_namespace_is_reported_as_unowned(self):
        """drift.compare: a live-only edge in a namespace no stack owns, before
        or in this run, is reported under (unowned)."""
        kubectl = {"items": [{"kind": "ExternalSecret", "metadata": {"name": "x", "namespace": "stray"},
                              "spec": {"secretStoreRef": {"name": "vault-kv"}}}]}
        findings = ex.drift(_declared_doc(("immich",)), _live_doc(kubectl), None)["findings"]
        self.assertEqual([(f["stack"], f["provenance"]) for f in findings if f["side"] == "live-only"],
                         [("(unowned)", "ExternalSecret/stray/x")])

    def test_refresh_nightly_namespace_of_an_unplanned_stack_is_not_drift(self):
        """refresh.nightly: forgejo's plan failed this run, so its Declared
        Edges are unknown; its namespace (known from the previous graph) is
        skipped rather than reported as live-only."""
        findings = ex.drift(_declared_doc(), _live_doc(), _graph_prev())["findings"]
        self.assertFalse([f for f in findings if f["src"] == "forgejo"])

    def test_drift_observed_exempt_observed_edges_never_count(self):
        """drift.observed-exempt (US5 scenario 4): an Observed Edge with no
        Declared or Live Edge gives no finding, even in a namespace this run
        planned."""
        prev = copy.deepcopy(_graph_prev())
        prev["edges"].append({"src": "immich", "dst": "authentik", "kinds": ["observed"], "via": []})
        findings = ex.drift(_declared_doc(), _live_doc(), prev)["findings"]
        self.assertFalse([f for f in findings if f["src"] == "immich"])

    def test_dynamic_nfs_claim_declared_by_a_stack_is_not_drift(self):
        """drift.compare: pages-publish declares a PVC on the dynamic nfs-pve
        class and no PV, so the server is known only live (spec Assumptions).
        Its Live Edge is not reported; an undeclared claim still is."""
        plan = _plan([
            _ns("kubernetes_namespace.pages_publish", "pages-publish"),
            _res("kubernetes_persistent_volume_claim.state", "kubernetes_persistent_volume_claim", {
                "metadata": [{"name": "pages-publish-state", "namespace": "pages-publish"}],
                "spec": [{"storage_class_name": "nfs-pve"}]}),
        ])
        kubectl = {"items": [
            {"kind": "PersistentVolume", "metadata": {"name": "pvc-1"},
             "spec": {"csi": {"driver": "nfs.csi.k8s.io", "volumeAttributes": {"server": "192.168.1.127"}},
                      "claimRef": {"namespace": "pages-publish", "name": name}}}
            for name in ("pages-publish-state", "by-hand")]}
        findings = ex.drift(ex.declared({"pages-publish": plan}), _live_doc(kubectl), None)["findings"]
        self.assertEqual([f["provenance"] for f in findings], ["PersistentVolumeClaim/pages-publish/by-hand"])

    def test_declared_no_cloud_p_namespaces_never_drift(self):
        """declared.no-cloud: p-* Live Edges can never be declared, so they are
        not drift even without a previous graph."""
        findings = ex.drift(_declared_doc(), _live_doc(), None)["findings"]
        self.assertFalse([f for f in findings if f["src"].startswith("p-")])


class _Recorder(http.server.BaseHTTPRequestHandler):
    status = 204
    requests = []

    def do_PUT(self):
        length = int(self.headers.get("Content-Length", "0"))
        type(self).requests.append({"path": self.path, "auth": self.headers.get("Authorization"),
                                    "type": self.headers.get("Content-Type"),
                                    "body": json.loads(self.rfile.read(length))})
        self.send_response(type(self).status)
        self.end_headers()

    def log_message(self, *args):
        return


@contextlib.contextmanager
def _server(status):
    handler = type("H", (_Recorder,), {"status": status, "requests": []})
    srv = http.server.HTTPServer(("127.0.0.1", 0), handler)
    thread = threading.Thread(target=srv.serve_forever, daemon=True)
    thread.start()
    try:
        yield "http://127.0.0.1:%d/v1/config-edges" % srv.server_address[1], handler
    finally:
        srv.shutdown()
        srv.server_close()


class TestPush(unittest.TestCase):
    def _push(self, url, token=lambda: "t0ken"):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = ex.push(ex.ingest_body(_declared_doc(), _live_doc()), url, token)
        return code, out.getvalue()

    def test_graph_ingest_push_sends_the_body_with_the_bearer_token(self):
        """graph.ingest: one PUT to /v1/config-edges with the Vault token as a
        Bearer token and the contract body."""
        with _server(204) as (url, handler):
            code, _ = self._push(url)
        self.assertEqual(code, 0)
        self.assertEqual(len(handler.requests), 1)
        req = handler.requests[0]
        self.assertEqual(req["path"], "/v1/config-edges")
        self.assertEqual(req["auth"], "Bearer t0ken")
        self.assertEqual(req["type"], "application/json")
        self.assertEqual(req["body"], _contract("ingest.example.json"))

    def test_refresh_never_blocks_ci_refused_push_prints_one_line_and_exits_0(self):
        """refresh.never-blocks-ci: a 401, a 500 and an unreachable aggregator
        each print one line and exit 0."""
        for status in (401, 500):
            with _server(status) as (url, _):
                code, out = self._push(url)
            self.assertEqual(code, 0)
            self.assertEqual(len(out.strip().splitlines()), 1, out)
            self.assertIn(str(status), out)
        code, out = self._push("http://127.0.0.1:9/v1/config-edges")
        self.assertEqual(code, 0)
        self.assertEqual(len(out.strip().splitlines()), 1, out)

    def test_refresh_never_blocks_ci_token_failure_exits_0(self):
        """refresh.never-blocks-ci: no token from Vault prints one line, sends
        nothing and exits 0."""
        def no_token():
            raise ex.PushError("vault kv get failed")

        with _server(204) as (url, handler):
            code, out = self._push(url, no_token)
        self.assertEqual(code, 0)
        self.assertEqual(handler.requests, [])
        self.assertEqual(len(out.strip().splitlines()), 1, out)

    def test_refresh_never_blocks_ci_push_cli_exits_0_on_broken_input(self):
        """refresh.never-blocks-ci: the push command exits 0 even when its
        input file is missing."""
        run = subprocess.run([sys.executable, _EXTRACT, "push", "/nonexistent/declared.json"],
                             capture_output=True, text=True,
                             env=dict(os.environ, SERVICE_GRAPH_INGEST_URL="http://127.0.0.1:9/x"))
        self.assertEqual(run.returncode, 0)
        self.assertEqual(len((run.stdout + run.stderr).strip().splitlines()), 1, run.stdout + run.stderr)

    def test_default_ingest_url_is_the_in_cluster_service(self):
        """graph.ingest: CI reaches the aggregator through its Service, by its
        full name: CI pods resolve with ndots:2 on musl, which never applies the
        search list to a name with two dots, so `<svc>.<ns>.svc` does not resolve."""
        env = dict(os.environ)
        env.pop("SERVICE_GRAPH_INGEST_URL", None)
        self.assertEqual(ex.ingest_url(env),
                         "http://goldmane-edge-aggregator.goldmane-edge-aggregator.svc.cluster.local:8080/v1/config-edges")
        self.assertEqual(ex.ingest_url({"SERVICE_GRAPH_INGEST_URL": "http://x/y"}), "http://x/y")


if __name__ == "__main__":
    unittest.main(verbosity=2)
