#!/usr/bin/env python3
"""Tests for scripts/image-store-fill: python3 scripts/test-image-store-fill.py"""
import importlib.machinery
import importlib.util
import os
import unittest

_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "image-store-fill")
_loader = importlib.machinery.SourceFileLoader("image_store_fill", _path)
_spec = importlib.util.spec_from_loader("image_store_fill", _loader)
fill = importlib.util.module_from_spec(_spec)
_loader.exec_module(fill)


def event(reason, message, host="k8s-node2", kind="Pod"):
    return {"reason": reason, "message": message, "source": {"host": host},
            "involvedObject": {"kind": kind}}


class Normalize(unittest.TestCase):
    def test_short_names_get_the_registry_and_tag(self):
        self.assertEqual(fill.normalize("nginx:1"), "docker.io/library/nginx:1")
        self.assertEqual(fill.normalize("bitnami/redis"), "docker.io/bitnami/redis:latest")
        self.assertEqual(fill.normalize("docker.io/nginx"), "docker.io/library/nginx:latest")
        self.assertEqual(fill.normalize("localhost:5000/a"), "localhost:5000/a:latest")

    def test_a_digest_wins_over_the_tag(self):
        self.assertEqual(fill.normalize("ghcr.io/x/y:t@sha256:ab"), "ghcr.io/x/y@sha256:ab")
        self.assertEqual(fill.normalize("quay.io/x/y:1.2"), "quay.io/x/y:1.2")


class ParseEvent(unittest.TestCase):
    def test_kubelet_image_events(self):
        self.assertEqual(fill.parse_event(event("Pulling", 'Pulling image "nginx:1"')),
                         ("pulling", "k8s-node2", "docker.io/library/nginx:1"))
        self.assertEqual(fill.parse_event(event(
            "Pulled", 'Successfully pulled image "ghcr.io/a/b:1" in 966ms (966ms including waiting). Image size: 1 bytes.')),
            ("pulled", "k8s-node2", "ghcr.io/a/b:1"))
        self.assertEqual(fill.parse_event(event(
            "Pulled", 'Container image "ghcr.io/a/b:1" already present on machine and can be accessed by the pod')),
            ("present", "k8s-node2", "ghcr.io/a/b:1"))
        self.assertEqual(fill.parse_event(event("Failed", 'Failed to pull image "ghcr.io/a/b:1": not found')),
                         ("failed", "k8s-node2", "ghcr.io/a/b:1"))

    def test_other_events_are_ignored(self):
        self.assertIsNone(fill.parse_event(event("Failed", "Error: ImagePullBackOff")))
        self.assertIsNone(fill.parse_event(event("Started", "Started container x")))
        self.assertIsNone(fill.parse_event(event("Pulling", 'Pulling image "a:1"', kind="Node")))

    def test_combined_events_still_count(self):
        self.assertEqual(fill.parse_event(event(
            "Pulling", '(combined from similar events): Pulling image "a:1"')),
            ("pulling", "k8s-node2", "docker.io/library/a:1"))

    def test_the_node_comes_from_reporting_instance_when_source_is_empty(self):
        ev = event("Pulling", 'Pulling image "a:1"')
        ev["source"] = {}
        ev["reportingInstance"] = "k8s-node3"
        self.assertEqual(fill.parse_event(ev)[1], "k8s-node3")


class Tracker(unittest.TestCase):
    def setUp(self):
        self.t = fill.Tracker(quiet=120, stale=1800)

    def test_a_download_is_filled_once_the_image_is_quiet(self):
        self.t.see("pulling", "n2", "a:1", 0)
        self.t.see("pulled", "n2", "a:1", 10)
        self.assertEqual(self.t.due(100), [])
        self.assertEqual(self.t.due(130), ["a:1"])
        self.t.done("a:1")
        self.assertEqual(self.t.due(200), [])
        self.assertEqual(self.t.counts, {"pulled": 1, "present": 0})

    def test_no_fill_while_another_worker_still_downloads_it(self):
        self.t.see("pulling", "n2", "a:1", 0)
        self.t.see("pulled", "n2", "a:1", 10)
        self.t.see("pulling", "n3", "a:1", 20)
        self.assertEqual(self.t.due(500), [])
        self.assertTrue(self.t.busy("a:1", 500))
        self.t.see("pulled", "n3", "a:1", 600)
        self.assertEqual(self.t.due(700), [])
        self.assertEqual(self.t.due(720), ["a:1"])

    def test_a_download_that_never_reports_back_stops_blocking(self):
        self.t.see("pulling", "n2", "a:1", 0)
        self.t.see("pulling", "n3", "a:1", 0)
        self.t.see("pulled", "n3", "a:1", 10)
        self.assertEqual(self.t.due(1000), [])
        self.assertEqual(self.t.due(1800 + 120), ["a:1"])

    def test_a_failed_download_ends_the_pull_and_queues_nothing(self):
        self.t.see("pulling", "n2", "a:1", 0)
        self.t.see("failed", "n2", "a:1", 5)
        self.assertFalse(self.t.busy("a:1", 200))
        self.assertEqual(self.t.due(200), [])

    def test_an_image_found_on_the_worker_is_a_hit(self):
        self.t.see("present", "n2", "a:1", 0)
        self.assertEqual(self.t.due(500), [])
        self.assertEqual(self.t.counts, {"pulled": 0, "present": 1})


class Images(unittest.TestCase):
    def pod(self, ns, node, images, owner=None, init=()):
        meta = {"namespace": ns}
        if owner:
            meta["ownerReferences"] = [{"kind": owner}]
        return {"metadata": meta, "spec": {"nodeName": node,
                "initContainers": [{"image": i} for i in init],
                "containers": [{"image": i} for i in images]}}

    def test_worker_images_and_the_ssd_picks(self):
        pods = [
            self.pod("app", "n2", ["ghcr.io/viktorbarzin/app:1"]),
            self.pod("vault", "n3", ["hashicorp/vault:1.2"], init=["busybox:1"]),
            self.pod("calico-system", "n4", ["quay.io/calico/node:v3"], owner="DaemonSet"),
            self.pod("vault", "k8s-master", ["not-a-worker:1"]),
            self.pod("vault", "n2", ["nginx:latest"]),
        ]
        workers = {"n2", "n3", "n4"}
        self.assertEqual(fill.worker_images(pods, workers), [
            "ghcr.io/viktorbarzin/app:1", "docker.io/library/busybox:1", "docker.io/hashicorp/vault:1.2",
            "quay.io/calico/node:v3", "docker.io/library/nginx:latest", fill.PAUSE])
        self.assertEqual(fill.hot_images(pods, workers, {"vault"}), [
            fill.PAUSE, "quay.io/calico/node:v3", "docker.io/library/busybox:1", "docker.io/hashicorp/vault:1.2"])

    def test_images_of_containers_not_yet_pulled(self):
        started = self.pod("a", "n2", ["a:1"])
        started["status"] = {"containerStatuses": [{"imageID": "sha256:x"}]}
        pulling = self.pod("b", "n3", ["b:1"], init=["c:1"])
        pulling["status"] = {"initContainerStatuses": [{"imageID": "sha256:y"}],
                             "containerStatuses": [{"imageID": ""}]}
        new = self.pod("d", "n4", ["d:1"])
        master = self.pod("e", "k8s-master", ["e:1"])
        rejected = self.pod("f", "n2", ["f:1"])
        rejected["status"] = {"phase": "Failed", "reason": "OutOfcpu"}
        self.assertEqual(fill.pulling_images([started, pulling, new, master, rejected], {"n2", "n3", "n4"}),
                         {"docker.io/library/b:1", "docker.io/library/c:1", "docker.io/library/d:1"})

    def test_store_names_include_the_digest_forms(self):
        images = [{"names": ["ghcr.io/a/b:1"], "digests": ["sha256:x"]}]
        self.assertEqual(fill.store_names(images), {"ghcr.io/a/b:1", "ghcr.io/a/b@sha256:x"})


if __name__ == "__main__":
    unittest.main()
