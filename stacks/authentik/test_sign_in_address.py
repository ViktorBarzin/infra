"""The authentik-sign-in terminator's Caddy config (modules/authentik/sign-in-address.tf).

Cloud App pods reach Authentik through this terminator, not through the public
Ingress, so they skip Traefik's traefik-authentik-rate-limit middleware and
CrowdSec. It must forward only what sign-in and app-kit's approver need and
answer 404 to everything else: the flow executor, the rest of /api/v3, /if/,
the outpost paths, and any path that only normalises into an allowed one.

The structural tests read the template. The live tests run it in the pinned
Caddy image with a self-signed certificate and a stand-in upstream that echoes
what reached it; they skip when docker or the image is missing (no pull).

Run: python3 -m unittest discover -s stacks/authentik -p 'test_*.py'
"""

import json
import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
MODULE = os.path.join(HERE, "modules", "authentik")
GROUP = "7f0c0d1e-0000-4000-8000-000000000001"
SLUG = "cloud-app-notes-a1b2c3"

# What may reach goauthentik-server: (method, path pattern) as Caddy matches.
ALLOWED = {
    ("GET", "/application/o/*"),
    ("HEAD", "/application/o/*"),
    ("POST", "/application/o/*"),
    ("GET", "/api/v3/core/users/"),
    ("HEAD", "/api/v3/core/users/"),
    ("GET", "/api/v3/core/groups/"),
    ("HEAD", "/api/v3/core/groups/"),
    ("POST", "/api/v3/core/groups/*/add_user/"),
}


def sign_in_local(name):
    text = pathlib.Path(os.path.join(MODULE, "sign-in-address.tf")).read_text(encoding="utf-8")
    match = re.search(rf'^\s*{name}\s*=\s*"?([^"\n]*?)"?\s*$', text, re.M)
    if not match:
        raise AssertionError(f"local.sign_in.{name} not found")
    return match.group(1)


HOST = sign_in_local("host")
PORT = sign_in_local("container_port")
IMAGE = sign_in_local("image")


def render(upstream=None):
    """The template as templatefile renders it (it uses plain ${...} only)."""
    text = pathlib.Path(os.path.join(MODULE, "sign-in.caddy.json.tftpl")).read_text(encoding="utf-8")
    values = {"host": HOST, "port": PORT, "upstream": upstream or sign_in_local("upstream")}
    for key, value in values.items():
        text = text.replace("${" + key + "}", value)
    if "${" in text or "%{" in text:
        raise AssertionError("the template has an interpolation or directive the test cannot render")
    return json.loads(text)


def host_routes(config):
    routes = config["apps"]["http"]["servers"]["sign-in"]["routes"]
    host = [r for r in routes if r.get("match") == [{"host": [HOST]}]]
    if len(host) != 1:
        raise AssertionError("expected one route for the sign-in host")
    (subroute,) = host[0]["handle"]
    if subroute["handler"] != "subroute":
        raise AssertionError("the host route hands every request to one subroute")
    return routes, subroute["routes"]


ALERTS = os.path.join(HERE, "..", "monitoring", "modules", "monitoring", "alert_rules", "critical-services.yaml")


class Alert(unittest.TestCase):
    """Every App's sign-in hangs on this Deployment, so it has its own alert
    (review round 2): Authentik's own probes stay green when it is down."""

    def test_an_alert_fires_when_the_terminator_has_no_ready_pod(self):
        with open(os.environ.get("SIGN_IN_ALERTS_FILE", ALERTS), encoding="utf-8") as f:
            text = f.read()
        name = sign_in_local("name")
        selector = f'deployment="{name}"'
        blocks = [b for b in re.split(r"\n\s*- alert: ", text) if selector in b.split("\n", 2)[1]]
        self.assertEqual(len(blocks), 1, f"expected one alert on deployment {name} in alert_rules/critical-services.yaml")
        (block,) = blocks
        alert = block.split("\n", 1)[0].strip()
        expr = re.search(r"^\s+expr: (.*)$", block, re.M).group(1)
        self.assertEqual(alert, "AuthentikSignInAddressDown")
        self.assertIn(f'kube_deployment_status_replicas_available{{namespace="authentik",{selector}}}', expr.replace(", ", ","))
        # A Deployment with no series (deleted, never applied) fires too.
        self.assertIn("or on() vector(0)", expr)
        self.assertTrue(expr.rstrip().endswith("< 1"), expr)
        self.assertRegex(block, r"\n\s+for: 5m\n")
        # The description names the two usual causes and the runbook section.
        for needle in (sign_in_local("cluster_ip"), "tls-secret", "An App's sign-in"):
            self.assertIn(needle, block)


class Structure(unittest.TestCase):
    def test_only_the_sign_in_paths_reach_authentik(self):
        _, routes = host_routes(render())
        proxied = set()
        for route in routes:
            if not any(h["handler"] == "reverse_proxy" for h in route["handle"]):
                continue
            self.assertTrue(route.get("match"), "a proxying route without a matcher proxies everything")
            for matcher in route["match"]:
                self.assertEqual(set(matcher), {"path", "method"}, "each matcher names paths and methods")
                proxied |= {(m, p) for m in matcher["method"] for p in matcher["path"]}
        self.assertEqual(proxied, ALLOWED)

    def test_everything_else_is_a_404(self):
        _, routes = host_routes(render())
        self.assertEqual(routes[-1], {"handle": [{"handler": "static_response", "status_code": 404}]})
        # Encoded and dot-segment paths are refused before the allow list, on
        # the raw request target: Caddy's path matcher sees the decoded and
        # cleaned path, while the proxy forwards the raw one.
        self.assertNotIn("reverse_proxy", [h["handler"] for h in routes[0]["handle"]])
        (matcher,) = routes[0]["match"]
        self.assertEqual(set(matcher), {"expression"})
        self.assertIn("{http.request.orig_uri}", matcher["expression"])

    def test_other_hosts_are_dropped(self):
        routes, _ = host_routes(render())
        self.assertEqual(routes[-1], {"handle": [{"handler": "static_response", "abort": True}]})


def docker_ready():
    if shutil.which("docker") is None or shutil.which("openssl") is None or shutil.which("curl") is None:
        return False
    found = subprocess.run(["docker", "image", "inspect", IMAGE], capture_output=True)
    return found.returncode == 0


@unittest.skipUnless(docker_ready(), "needs docker, openssl, curl and the pinned Caddy image locally")
class Live(unittest.TestCase):
    """The rendered config in the pinned image, with an echoing upstream."""

    @classmethod
    def setUpClass(cls):
        cls.work = tempfile.mkdtemp(prefix="sign-in-caddy.")
        os.chmod(cls.work, 0o755)
        tls = os.path.join(cls.work, "tls")
        os.mkdir(tls)
        subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
             "-subj", "/CN=*.viktorbarzin.me", "-addext", "subjectAltName=DNS:*.viktorbarzin.me",
             "-keyout", os.path.join(tls, "tls.key"), "-out", os.path.join(tls, "tls.crt")],
            check=True, capture_output=True,
        )
        for name in os.listdir(tls):
            os.chmod(os.path.join(tls, name), 0o644)
        os.chmod(tls, 0o755)
        config = render(upstream="127.0.0.1:9000")
        # The stand-in for goauthentik-server: says what reached it.
        config["apps"]["http"]["servers"]["upstream"] = {
            "listen": ["127.0.0.1:9000"],
            "automatic_https": {"disable": True},
            "routes": [{"handle": [{
                "handler": "static_response",
                "status_code": 200,
                "body": "upstream {http.request.method} {http.request.orig_uri} "
                        "proto={http.request.header.X-Forwarded-Proto} port={http.request.header.X-Forwarded-Port}",
            }]}],
        }
        path = os.path.join(cls.work, "caddy.json")
        with open(path, "w", encoding="utf-8") as f:
            json.dump(config, f)
        os.chmod(path, 0o644)
        cls.name = f"sign-in-caddy-test-{os.getpid()}"
        subprocess.run(
            ["docker", "run", "-d", "--name", cls.name, "-p", f"127.0.0.1::{PORT}",
             "-v", f"{path}:/etc/caddy/caddy.json:ro", "-v", f"{tls}:/tls:ro",
             IMAGE, "caddy", "run", "--config", "/etc/caddy/caddy.json"],
            check=True, capture_output=True,
        )
        out = subprocess.run(["docker", "port", cls.name, f"{PORT}/tcp"], check=True, capture_output=True, text=True)
        cls.port = out.stdout.splitlines()[0].rsplit(":", 1)[1]
        for _ in range(50):
            code, _ = cls.request("GET", "/application/o/token/")
            if code != "000":
                break
            time.sleep(0.2)
        else:
            logs = subprocess.run(["docker", "logs", cls.name], capture_output=True, text=True)
            cls.tearDownClass()
            raise AssertionError("Caddy did not start: " + logs.stderr[-2000:])

    @classmethod
    def tearDownClass(cls):
        subprocess.run(["docker", "rm", "-f", cls.name], capture_output=True)
        shutil.rmtree(cls.work, ignore_errors=True)

    @classmethod
    def request(cls, method, path, server_name=HOST, host=None, headers=(), http="--http1.1"):
        args = ["curl", "-sk", http, "--path-as-is", "--max-time", "5", "-o", "-", "-w", "\n%{http_code}",
                "--resolve", f"{server_name}:{cls.port}:127.0.0.1", "-X", method]
        if method == "HEAD":
            args[args.index("-X"):args.index("-X") + 2] = ["-I"]
        if host:
            args += ["-H", f"Host: {host}"]
        for header in headers:
            args += ["-H", header]
        args.append(f"https://{server_name}:{cls.port}{path}")
        out = subprocess.run(args, capture_output=True, text=True)
        body, _, code = out.stdout.rpartition("\n")
        return code, body

    def test_sign_in_and_approver_paths_reach_authentik(self):
        cases = [
            ("GET", f"/application/o/{SLUG}/.well-known/openid-configuration"),
            ("GET", f"/application/o/{SLUG}/jwks/"),
            ("POST", "/application/o/token/"),
            ("GET", "/application/o/userinfo/"),
            ("POST", "/application/o/revoke/"),
            ("GET", "/api/v3/core/users/?username=ann%40example.com&include_groups=true"),
            ("GET", "/api/v3/core/groups/?name=notes.viktorbarzin.me%20Users%20(a1b2c3)"),
            ("POST", f"/api/v3/core/groups/{GROUP}/add_user/"),
        ]
        for method, path in cases:
            with self.subTest(method=method, path=path):
                code, body = self.request(method, path)
                self.assertEqual(code, "200")
                self.assertEqual(body, f"upstream {method} {path} proto=https port=443")

    def test_head_reaches_authentik(self):
        code, _ = self.request("HEAD", "/api/v3/core/users/")
        self.assertEqual(code, "200")

    def test_the_client_cannot_set_the_forwarded_proto(self):
        code, body = self.request("GET", "/application/o/userinfo/",
                                  headers=("X-Forwarded-Proto: http", "X-Forwarded-Port: 80"))
        self.assertEqual(code, "200")
        self.assertTrue(body.endswith("proto=https port=443"), body)

    def test_everything_else_is_refused(self):
        cases = [
            # The flow executor: password, passkey and invite-code attempts.
            ("GET", "/api/v3/flows/executor/default-authentication-flow/?query="),
            ("POST", "/api/v3/flows/executor/default-authentication-flow/?query="),
            ("POST", "/api/v3/flows/executor/signup-passkey/"),
            # The rest of the API, including other methods on allowed paths.
            ("GET", "/api/v3/root/config/"),
            ("GET", "/api/v3/core/users/7/"),
            ("GET", "/api/v3/core/users/me/"),
            ("POST", "/api/v3/core/users/"),
            ("DELETE", "/api/v3/core/users/"),
            ("PATCH", f"/api/v3/core/groups/{GROUP}/"),
            ("GET", f"/api/v3/core/groups/{GROUP}/"),
            ("GET", f"/api/v3/core/groups/{GROUP}/add_user/"),
            ("POST", f"/api/v3/core/groups/{GROUP}/remove_user/"),
            ("POST", f"/api/v3/core/groups/{GROUP}/x/add_user/"),
            ("GET", "/api/v3/core/tokens/"),
            ("GET", "/api/v3/admin/system/"),
            ("DELETE", "/application/o/token/"),
            ("PUT", "/application/o/token/"),
            # Interfaces, outposts, static files, health.
            ("GET", "/"),
            ("GET", "/if/admin/"),
            ("GET", "/if/flow/default-authentication-flow/"),
            ("GET", "/if/user/"),
            ("GET", "/outpost.goauthentik.io/ping"),
            ("GET", "/static/dist/admin/AdminInterface.js"),
            ("GET", "/-/health/live/"),
            ("GET", "/ws/client/"),
            ("GET", "/application/saml/x/sso/binding/redirect/"),
            # Paths that only normalise into an allowed one.
            ("GET", "/application/o/../../api/v3/flows/executor/default-authentication-flow/"),
            ("GET", "/application/o/./../api/v3/root/config/"),
            ("GET", "/application/o/%2e%2e/%2e%2e/api/v3/root/config/"),
            ("GET", "/application/o/%2E%2E/%2E%2E/api/v3/root/config/"),
            ("GET", "/application/o/x%2F..%2F..%2Fapi/v3/root/config/"),
            ("GET", "/application/o/x%2f..%2f..%2fapi/v3/root/config/"),
            ("GET", "/application/o//..//..//api/v3/root/config/"),
            ("GET", "/application/o/..%5C..%5Capi/v3/root/config/"),
            ("GET", "/application/o/..\\..\\api/v3/root/config/"),
            ("GET", "/api/v3/core/users/../../flows/executor/default-authentication-flow/"),
            ("POST", f"/api/v3/core/groups/{GROUP}/add_user/../../../../flows/executor/x/"),
            ("POST", "/api/v3/core/groups/%2E%2E/add_user/"),
            ("GET", "/api/v3/core/users/%2F..%2F..%2Fflows/executor/x/"),
            ("GET", "//api/v3/core/users/"),
        ]
        for method, path in cases:
            with self.subTest(method=method, path=path):
                code, body = self.request(method, path)
                self.assertFalse(body.startswith("upstream"), f"{method} {path} reached Authentik: {body}")
                self.assertIn(code, ("404", "400"))

    def test_paths_that_clean_into_the_allow_list_are_refused(self):
        # Caddy's path matcher decodes and cleans the path before it matches,
        # and the reverse proxy forwards the raw one. Each of these cleans to
        # an allowed path, so only a check of the raw path refuses it (review
        # round 8).
        cases = [
            ("POST", "/api/v3/flows/executor/x/..%2f..%2f..%2f..%2fapplication/o/token/"),
            ("POST", "/api/v3/flows/executor/x/..%2F..%2F..%2F..%2Fapplication/o/token/"),
            ("POST", "/api/v3/flows/executor/x/%2e%2e/%2e%2e/%2e%2e/%2e%2e/application/o/token/"),
            ("POST", "/api/v3/flows/executor/x/../../../../application/o/token/"),
            ("GET", "/if/admin/../../application/o/userinfo/"),
            ("GET", "/static/..%2F..%2Fapi/v3/core/users/"),
            ("GET", "/api/v3/root/config/../../core/users/"),
            ("POST", f"/api/v3/core/tokens/../groups/{GROUP}/add_user/"),
            ("GET", "/if//../application/o/userinfo/"),
            ("GET", "//application/o/userinfo/"),
            ("GET", "/application//o/userinfo/"),
            ("GET", "/application/o/./userinfo/"),
            ("GET", "/application/o/userinfo/."),
            ("GET", "/application/o/%75serinfo/"),
            ("GET", "/application/o/userinfo%2F"),
            ("GET", "/application/o/\\userinfo/"),
            ("GET", "/api/v3/core/users/%3Fx"),
        ]
        for method, path in cases:
            for http in ("--http1.1", "--http2"):
                with self.subTest(method=method, path=path, http=http):
                    code, body = self.request(method, path, http=http)
                    self.assertFalse(body.startswith("upstream"), f"{method} {path} reached Authentik: {body}")
                    self.assertEqual(code, "404")

    def test_a_query_string_may_hold_escapes(self):
        # The raw-path check stops at the query: the approver's lookups escape
        # their values there.
        path = "/api/v3/core/users/?username=a%2F..%2Fb%40example.com&x=//y&z=..%5C"
        code, body = self.request("GET", path)
        self.assertEqual(code, "200")
        self.assertEqual(body, f"upstream GET {path} proto=https port=443")

    def test_another_host_header_is_misdirected(self):
        code, body = self.request("GET", "/application/o/token/", host="grafana.viktorbarzin.me")
        self.assertEqual(code, "421")
        self.assertFalse(body.startswith("upstream"))

    def test_another_server_name_fails_the_handshake(self):
        code, body = self.request("GET", "/application/o/token/", server_name="grafana.viktorbarzin.me")
        self.assertEqual(code, "000")
        self.assertEqual(body, "")


if __name__ == "__main__":
    unittest.main()
