#!/usr/bin/env python3
"""Unit tests for ingress_readiness_audit.

Run: python3 ingress_readiness_audit_test.py
"""

import unittest

from ingress_readiness_audit import ANNOTATION, find_missing, route_backends


def svc(ns, name, selector=None, annotations=None):
    return {
        "metadata": {"namespace": ns, "name": name, "annotations": annotations or {}},
        "spec": {"selector": selector} if selector is not None else {},
    }


def deploy(ns, name, labels, probe=None, annotations=None, kind="Deployment"):
    container = {"name": "app"}
    if probe:
        container["readinessProbe"] = probe
    return {
        "kind": kind,
        "metadata": {"namespace": ns, "name": name, "annotations": annotations or {}},
        "spec": {"template": {"metadata": {"labels": labels}, "spec": {"containers": [container]}}},
    }


HTTP = {"httpGet": {"path": "/", "port": 80}}
TCP = {"tcpSocket": {"port": 80}}


class RouteBackends(unittest.TestCase):
    def test_ingress_and_ingressroute_services(self):
        ing = {"metadata": {"namespace": "a"}, "spec": {"rules": [
            {"http": {"paths": [{"backend": {"service": {"name": "web"}}}]}}]}}
        ir = {"metadata": {"namespace": "b"}, "spec": {"routes": [{"services": [
            {"name": "api"},
            {"name": "other", "namespace": "c"},
            {"name": "noop@internal", "kind": "TraefikService"},
        ]}]}}
        self.assertEqual(route_backends([ing], [ir]), {("a", "web"), ("b", "api"), ("c", "other")})


class FindMissing(unittest.TestCase):
    def test_reports_tcp_only_and_no_probe(self):
        services = [svc("a", "web", {"app": "web"}), svc("a", "api", {"app": "api"})]
        workloads = [deploy("a", "web", {"app": "web"}, TCP), deploy("a", "api", {"app": "api"})]
        self.assertEqual(
            find_missing({("a", "web"), ("a", "api")}, services, workloads),
            [("a", "Deployment", "api"), ("a", "Deployment", "web")],
        )

    def test_http_probe_on_any_container_passes(self):
        w = deploy("a", "web", {"app": "web"}, HTTP)
        w["spec"]["template"]["spec"]["containers"].append({"name": "sidekiq"})
        self.assertEqual(find_missing({("a", "web")}, [svc("a", "web", {"app": "web"})], [w]), [])

    def test_selector_must_be_subset_of_template_labels(self):
        services = [svc("a", "web", {"app": "web", "tier": "front"})]
        workloads = [deploy("a", "web", {"app": "web"}), deploy("b", "web", {"app": "web", "tier": "front"})]
        self.assertEqual(find_missing({("a", "web")}, services, workloads), [])

    def test_unrouted_workloads_are_ignored(self):
        self.assertEqual(find_missing(set(), [svc("a", "w", {"app": "w"})], [deploy("a", "w", {"app": "w"})]), [])

    def test_exemptions(self):
        backends = {("a", "web"), ("a", "api"), ("p-x", "app"), ("a", "ext")}
        services = [
            svc("a", "web", {"app": "web"}, {ANNOTATION: "reason"}),
            svc("a", "api", {"app": "api"}),
            svc("p-x", "app", {"app": "app"}),
            svc("a", "ext"),
        ]
        workloads = [
            deploy("a", "web", {"app": "web"}),
            deploy("a", "api", {"app": "api"}, annotations={ANNOTATION: "reason"}),
            deploy("p-x", "app", {"app": "app"}),
        ]
        self.assertEqual(find_missing(backends, services, workloads), [])

    def test_statefulset(self):
        w = deploy("a", "db", {"app": "db"}, TCP, kind="StatefulSet")
        self.assertEqual(
            find_missing({("a", "db")}, [svc("a", "db", {"app": "db"})], [w]),
            [("a", "StatefulSet", "db")],
        )


if __name__ == "__main__":
    unittest.main()
