"""Pure parts of t3-probe's T3 contract check (probe.py).

Fixtures are copied from T3 v0.1.17-nightly.20261218.6412 as served on
2026-12-21.

Run: python3 -m pytest stacks/t3code/test_probe.py
"""

import math
import os
import subprocess
import sys
import unittest

from aiohttp import ClientResponseError, ClientSession, web
from aiohttp.test_utils import TestServer
from prometheus_client import REGISTRY

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import probe  # noqa: E402  (path set up above)

INDEX_HTML = """<!doctype html>
<html lang="en">
  <head>
    <link rel="icon" href="/favicon.ico" sizes="48x48" />
    <script type="module" crossorigin src="/assets/index-BQ6kVCIv.js"></script>
    <link rel="modulepreload" crossorigin href="/assets/preload-helper-TyZgMhTY.js">
  </head>
</html>"""

ENTRY_JS = (
    "const __vite__mapDeps=(i,m=__vite__mapDeps,d=(m.f||(m.f=["
    '"assets/main-kWVttl79.js","assets/rolldown-runtime-9C0vUP4u.js",'
    '"assets/main-zzzzzzzz.js"])))=>i.map(i=>d[i]);'
)

ROUTE_LINE = (
    "$ve=sve.update({id:`/$environmentId/$threadId`,"
    "path:`/$environmentId/$threadId`,getParentRoute:()=>U$})"
)


class FramingContract(unittest.TestCase):
    def test_accepts_exactly_none(self):
        """adapter.frame-allowed: framing_ok accepts exactly frame-ancestors 'none'"""
        self.assertTrue(probe.framing_ok({"Content-Security-Policy": "frame-ancestors 'none'"}))
        self.assertTrue(probe.framing_ok({"content-security-policy": "frame-ancestors 'none'"}))

    def test_rejects_anything_else(self):
        """adapter.frame-allowed: framing_ok rejects a CSP the lobby override would drop or change"""
        for name, headers in [
            ("extra directive", {"Content-Security-Policy": "frame-ancestors 'none'; script-src 'self'"}),
            ("missing header", {"X-Frame-Options": "DENY"}),
            ("other value", {"Content-Security-Policy": "frame-ancestors 'self'"}),
        ]:
            with self.subTest(name):
                self.assertFalse(probe.framing_ok(headers))

    def test_rejects_two_csp_headers(self):
        """adapter.frame-allowed: a second CSP header is a change too"""
        headers = [
            ("Content-Security-Policy", "frame-ancestors 'none'"),
            ("Content-Security-Policy", "script-src 'self'"),
        ]
        self.assertFalse(probe.framing_ok(headers))


class DeepLinkRoute(unittest.TestCase):
    def test_finds_route(self):
        """observe.t3-open-failures: deep_link_route_present finds the TanStack route"""
        self.assertTrue(probe.deep_link_route_present("var a=1;" + ROUTE_LINE + ";var b=2;"))

    def test_renamed_route(self):
        """observe.t3-open-failures: deep_link_route_present is false when the route is renamed"""
        renamed = ROUTE_LINE.replace("$environmentId/$threadId", "$environmentId/thread/$threadId")
        self.assertFalse(probe.deep_link_route_present(renamed))

    def test_stream_scan_across_chunk_boundary(self):
        """observe.t3-open-failures: the streamed scan finds the route split across chunks"""
        text = ("x" * 1000 + ROUTE_LINE + "y" * 1000).encode()
        cut = 1000 + ROUTE_LINE.index("path:") + 7
        chunks = [text[:cut], text[cut:]]
        self.assertTrue(probe.route_in_chunks(chunks))
        self.assertFalse(probe.route_in_chunks([b"x" * 100, b"y" * 100]))


class EntryChunk(unittest.TestCase):
    def test_index_name(self):
        """parse entry chunk: the index-*.js module script from index.html"""
        self.assertEqual(probe.entry_chunk(INDEX_HTML), "/assets/index-BQ6kVCIv.js")
        self.assertIsNone(probe.entry_chunk("<html></html>"))

    def test_main_from_mapdeps(self):
        """parse entry chunk: the first main-*.js listed in __vite__mapDeps"""
        self.assertEqual(probe.main_chunk(ENTRY_JS), "/assets/main-kWVttl79.js")
        self.assertIsNone(probe.main_chunk("const x=1;"))


MAIN_JS = "var a=1;" + ROUTE_LINE + ";var b=2;"


def gauge(name):
    return REGISTRY.get_sample_value(name)


class ContractCheck(unittest.IsolatedAsyncioTestCase):
    """check_contract against a fake t3 serve on a local port."""

    async def asyncSetUp(self):
        probe.FRAMING_OK.set(math.nan)
        probe.DEEP_LINK_ROUTE_OK.set(math.nan)
        self.status = {"/": 200, "/assets/index-BQ6kVCIv.js": 200, "/assets/main-kWVttl79.js": 200}
        bodies = {"/": INDEX_HTML, "/assets/index-BQ6kVCIv.js": ENTRY_JS, "/assets/main-kWVttl79.js": MAIN_JS}

        async def serve(request):
            path = request.path
            headers = {"Content-Security-Policy": "frame-ancestors 'none'"} if path == "/" else {}
            return web.Response(text=bodies.get(path, "{}"), status=self.status.get(path, 200), headers=headers)

        app = web.Application()
        app.router.add_get("/{tail:.*}", serve)
        self.server = TestServer(app)
        await self.server.start_server()
        self.session = ClientSession()
        self.base = str(self.server.make_url("")).rstrip("/")

    async def asyncTearDown(self):
        await self.session.close()
        await self.server.close()

    def test_unknown_until_checked(self):
        """observe.t3-open-failures: the contract gauges start unknown, so a probe that cannot reach T3 never reads as a broken contract"""
        here = os.path.dirname(os.path.abspath(__file__))
        code = (
            "import probe; from prometheus_client import REGISTRY as R; "
            "print(R.get_sample_value('t3probe_framing_contract_ok'), R.get_sample_value('t3probe_deep_link_route_ok'))"
        )
        out = subprocess.run([sys.executable, "-c", code], cwd=here, capture_output=True, text=True, check=True)
        self.assertEqual(out.stdout.split(), ["nan", "nan"])

    async def test_good_release(self):
        """observe.t3-open-failures: a release that keeps the contract sets both gauges to 1"""
        checked = await probe.check_contract(self.session, self.base, None)
        self.assertEqual(checked, "/assets/index-BQ6kVCIv.js")
        self.assertEqual(gauge("t3probe_framing_contract_ok"), 1)
        self.assertEqual(gauge("t3probe_deep_link_route_ok"), 1)

    async def test_transient_error_does_not_latch(self):
        """observe.t3-open-failures: a 5xx on the main chunk leaves the route gauge as it was and retries next run"""
        self.status["/assets/main-kWVttl79.js"] = 503
        with self.assertRaises(ClientResponseError):
            await probe.check_contract(self.session, self.base, None)
        self.assertTrue(math.isnan(gauge("t3probe_deep_link_route_ok")))
        self.status["/assets/main-kWVttl79.js"] = 200
        checked = await probe.check_contract(self.session, self.base, None)
        self.assertEqual(checked, "/assets/index-BQ6kVCIv.js")
        self.assertEqual(gauge("t3probe_deep_link_route_ok"), 1)

    async def test_root_error_does_not_read_as_framing_change(self):
        """adapter.frame-allowed: a 5xx on / is an error, not a CSP change"""
        self.status["/"] = 502
        with self.assertRaises(ClientResponseError):
            await probe.check_contract(self.session, self.base, None)
        self.assertTrue(math.isnan(gauge("t3probe_framing_contract_ok")))


if __name__ == "__main__":
    unittest.main()
