"""Tests for agent_pool_fallback.py (spec 003, User Story 7, fallback.*).

Every upstream here is a plain-HTTP fake on a random local port.

Run: cd scripts/workstation && python3 -m unittest test_agent_pool_fallback -v
"""

import contextlib
import http.client
import http.server
import io
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

import agent_pool_fallback as apf

KEY = "client-key-123"
TOKEN = "sk-ant-oat01-secret-token"
IDENTITY = "You are Claude Code, Anthropic's official CLI for Claude."
HERE = os.path.dirname(os.path.abspath(__file__))


class Fake:
    """An upstream that records each request and answers with respond(handler, request)."""

    def __init__(self, respond):
        self.requests = []
        fake = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def _any(self):
                n = int(self.headers.get("Content-Length") or 0)
                body = self.rfile.read(n) if n else b""
                req = {"method": self.command, "path": self.path,
                       "headers": self.headers, "body": body, "peer": self.client_address}
                fake.requests.append(req)
                respond(self, req)

            do_GET = do_POST = do_PUT = do_DELETE = do_HEAD = do_PATCH = _any

            def log_message(self, *args):
                pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = "http://127.0.0.1:%d" % self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, args=(0.05,), daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


def reply(h, status, body=b"", ctype="application/json", extra=()):
    h.send_response(status)
    h.send_header("Content-Type", ctype)
    h.send_header("Content-Length", str(len(body)))
    for k, v in extra:
        h.send_header(k, v)
    h.end_headers()
    if h.command != "HEAD":
        h.wfile.write(body)


def ok_json(h, req):
    reply(h, 200, b'{"id":"msg_1","type":"message"}', extra=[("x-upstream", "yes")])


def closed_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


class ProxyCase(unittest.TestCase):
    pool_respond = staticmethod(ok_json)
    direct_respond = staticmethod(ok_json)
    pool_url = None  # set to override the pool fake's URL
    write_token = True

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.pool = Fake(self.pool_respond)
        self.direct = Fake(self.direct_respond)
        self.addCleanup(self.pool.close)
        self.addCleanup(self.direct.close)
        key_file = os.path.join(self.tmp.name, "client-key")
        with open(key_file, "w") as f:
            f.write(KEY + "\n")
        self.token_file = os.path.join(self.tmp.name, "claude-oauth.env")
        if self.write_token:
            with open(self.token_file, "w") as f:
                f.write('# managed\nOTHER=x\nCLAUDE_CODE_OAUTH_TOKEN="%s"\n' % TOKEN)
        cfg = apf.Config(pool_url=self.pool_url or self.pool.url, direct_url=self.direct.url,
                         key_file=key_file, token_file=self.token_file)
        self.lines = []
        patcher = mock.patch.object(apf, "log", self.lines.append)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.proxy = apf.make_server(cfg, 0)
        self.now = [1000.0]
        self.proxy.clock = lambda: self.now[0]
        threading.Thread(target=self.proxy.serve_forever, args=(0.05,), daemon=True).start()
        self.addCleanup(self.proxy.server_close)
        self.addCleanup(self.proxy.shutdown)
        self.port = self.proxy.server_address[1]

    def send(self, method="POST", path="/v1/messages?beta=true", body=None, headers=None, key=KEY):
        if body is None and method in ("POST", "PUT", "PATCH"):
            body = json.dumps({"model": "claude-opus-5-5", "max_tokens": 5,
                               "messages": [{"role": "user", "content": "hi"}]}).encode()
        h = {"Content-Type": "application/json", "anthropic-version": "2023-06-01"}
        if key is not None:
            h["x-api-key"] = key
        h.update(headers or {})
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        self.addCleanup(conn.close)
        conn.request(method, path, body=body, headers=h)
        resp = conn.getresponse()
        return resp, resp.read()

    def direct_lines(self):
        return [ln for ln in self.lines if ln.startswith("fallback direct ")]


class PoolAnswers(ProxyCase):
    def test_pool_answer_reaches_client_unchanged(self):
        body = b'{"model":"claude-opus-5-5","messages":[]}'
        resp, data = self.send(body=body, headers={"anthropic-beta": "x-1", "X-Custom": "c"})
        self.assertEqual(resp.status, 200)
        self.assertEqual(data, b'{"id":"msg_1","type":"message"}')
        self.assertEqual(resp.getheader("x-upstream"), "yes")
        (req,) = self.pool.requests
        self.assertEqual(req["method"], "POST")
        self.assertEqual(req["path"], "/v1/messages?beta=true")
        self.assertEqual(req["body"], body)
        self.assertEqual(req["headers"]["x-api-key"], KEY)
        self.assertEqual(req["headers"]["anthropic-beta"], "x-1")
        self.assertEqual(req["headers"]["X-Custom"], "c")
        self.assertEqual(req["headers"]["Host"], self.pool.url[len("http://"):])
        self.assertEqual(self.direct.requests, [])
        self.assertEqual(self.direct_lines(), [])

    def test_bearer_client_key_is_accepted(self):
        resp, _ = self.send(key=None, headers={"Authorization": "Bearer " + KEY})
        self.assertEqual(resp.status, 200)
        self.assertEqual(len(self.pool.requests), 1)

    def test_get_without_body_is_forwarded(self):
        resp, data = self.send(method="GET", path="/v1/models")
        self.assertEqual(resp.status, 200)
        self.assertEqual(self.pool.requests[0]["path"], "/v1/models")

    def test_chunked_request_body_is_forwarded_whole(self):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        self.addCleanup(conn.close)
        conn.request("POST", "/v1/messages", body=iter([b'{"a":', b'1}']),
                     headers={"x-api-key": KEY, "Transfer-Encoding": "chunked"},
                     encode_chunked=True)
        resp = conn.getresponse()
        resp.read()
        self.assertEqual(resp.status, 200)
        self.assertEqual(self.pool.requests[0]["body"], b'{"a":1}')

    def test_body_without_length_gets_411(self):
        s = socket.create_connection(("127.0.0.1", self.port), timeout=5)
        self.addCleanup(s.close)
        s.sendall(b"POST /v1/messages HTTP/1.1\r\nHost: x\r\nx-api-key: " + KEY.encode()
                  + b"\r\nConnection: close\r\n\r\n")
        self.assertIn(b" 411 ", s.recv(4096).split(b"\r\n")[0] + b" ")
        self.assertEqual(self.pool.requests, [])

    def test_healthz_needs_no_key_and_contacts_nothing(self):
        resp, data = self.send(method="GET", path="/healthz", key=None)
        self.assertEqual((resp.status, data), (200, b"ok"))
        self.assertEqual(self.pool.requests, [])
        self.assertEqual(self.direct.requests, [])


def ok_then_close(h, req):
    """Answer as keep-alive, then drop the connection, the way an idle timeout does."""
    ok_json(h, req)
    h.close_connection = True


class BackgroundAgentSpeed(ProxyCase):
    """A Background agent runs at standard Speed; a Main thread keeps its choice (plan 2026-12-30)."""

    def body(self, **extra):
        doc = {"model": "claude-opus-5-5", "max_tokens": 5, "messages": [{"role": "user", "content": "hi"}]}
        doc.update(extra)
        return json.dumps(doc).encode()

    def test_subagent_fast_request_goes_standard(self):
        resp, _ = self.send(body=self.body(speed="fast"), headers={"x-claude-code-agent-id": "a1b2"})
        self.assertEqual(resp.status, 200)
        (req,) = self.pool.requests
        self.assertEqual(json.loads(req["body"])["speed"], "standard")
        self.assertEqual(req["headers"]["x-claude-code-agent-id"], "a1b2")

    def test_main_thread_fast_request_is_unchanged(self):
        body = self.body(speed="fast")
        self.send(body=body)
        (req,) = self.pool.requests
        self.assertEqual(req["body"], body)

    def test_subagent_request_without_fast_is_unchanged(self):
        body = self.body()
        self.send(body=body, headers={"x-claude-code-agent-id": "a1b2"})
        (req,) = self.pool.requests
        self.assertEqual(req["body"], body)


class PoolConnectionReuse(ProxyCase):
    # A new TLS connection per request added about 40 ms (outcome.fallback-overhead).
    def test_sequential_requests_share_one_pool_connection(self):
        for _ in range(3):
            resp, _ = self.send()
            self.assertEqual(resp.status, 200)
        self.assertEqual(len({r["peer"] for r in self.pool.requests}), 1)

    def test_connection_idle_past_the_limit_is_not_reused(self):
        self.send()
        deadline = time.monotonic() + 5
        while not self.proxy._idle and time.monotonic() < deadline:
            time.sleep(0.01)  # the proxy parks the connection after the client has the answer
        self.now[0] += apf.IDLE_SECONDS + 1
        self.send()
        self.assertEqual(len({r["peer"] for r in self.pool.requests}), 2)


class PoolClosesIdleConnection(ProxyCase):
    pool_respond = staticmethod(ok_then_close)

    def test_closed_connection_is_dropped_not_a_fallback(self):
        for _ in range(2):
            resp, _ = self.send()
            self.assertEqual(resp.status, 200)
            time.sleep(0.1)  # the Pool's close reaches the proxy
        self.assertEqual(len(self.pool.requests), 2)
        self.assertEqual(self.direct_lines(), [])

    def test_close_racing_the_reuse_gets_one_fresh_try(self):
        self.send()
        time.sleep(0.1)
        with mock.patch.object(apf, "dead", lambda conn: False):
            resp, _ = self.send()
        self.assertEqual(resp.status, 200)
        self.assertEqual(len(self.pool.requests), 2)
        self.assertEqual(self.direct_lines(), [])
        self.assertFalse(self.proxy.holding())


class WrongKey(ProxyCase):
    def test_wrong_key_gets_401_and_nothing_upstream(self):
        for kw in ({"key": "nope"}, {"key": None},
                   {"key": None, "headers": {"Authorization": "Bearer nope"}}):
            resp, data = self.send(**kw)
            self.assertEqual(resp.status, 401)
            self.assertEqual(json.loads(data)["type"], "error")
        self.assertEqual(self.pool.requests, [])
        self.assertEqual(self.direct.requests, [])


def json_error(status, etype):
    def respond(h, req):
        reply(h, status, json.dumps({"type": "error", "error": {"type": etype}}).encode())
    return respond


class PoolJson429(ProxyCase):
    pool_respond = staticmethod(json_error(429, "model_cooldown"))

    def test_json_429_reaches_client_unchanged(self):
        resp, data = self.send()
        self.assertEqual(resp.status, 429)
        self.assertEqual(json.loads(data)["error"]["type"], "model_cooldown")
        self.assertEqual(self.direct.requests, [])


class PoolJson503(ProxyCase):
    pool_respond = staticmethod(json_error(503, "auth_unavailable"))

    def test_json_503_reaches_client_unchanged(self):
        resp, data = self.send()
        self.assertEqual(resp.status, 503)
        self.assertEqual(json.loads(data)["error"]["type"], "auth_unavailable")
        self.assertEqual(self.direct.requests, [])


def traefik(status):
    def respond(h, req):
        reply(h, status, b"no available server", ctype="text/plain; charset=utf-8")
    return respond


class DirectAssertions:
    def assert_went_direct(self, reason, resp, data):
        self.assertEqual(resp.status, 200)
        self.assertEqual(data, b'{"id":"msg_1","type":"message"}')
        req = self.direct.requests[-1]
        self.assertEqual(req["method"], "POST")
        self.assertEqual(req["path"], "/v1/messages?beta=true")
        self.assertEqual(req["headers"]["Authorization"], "Bearer " + TOKEN)
        self.assertIsNone(req["headers"]["x-api-key"])
        self.assertEqual(self.direct_lines()[-1],
                         "fallback direct method=POST path=/v1/messages model=claude-opus-5-5 "
                         "reason=%s status=200" % reason)
        for ln in self.lines:
            self.assertNotIn(TOKEN, ln)
            self.assertNotIn(KEY, ln)


class PoolRefused(ProxyCase, DirectAssertions):
    pool_url = "http://127.0.0.1:%d" % closed_port()

    def test_refused_goes_direct(self):
        resp, data = self.send()
        self.assert_went_direct("connect-refused", resp, data)


class PoolDns(ProxyCase, DirectAssertions):
    pool_url = "http://pool.invalid:80"

    def test_dns_failure_goes_direct(self):
        resp, data = self.send()
        self.assert_went_direct("dns", resp, data)


class PoolTls(ProxyCase, DirectAssertions):
    def setUp(self):
        super().setUp()
        # An https URL pointed at a plain-HTTP server fails the TLS handshake.
        self.proxy.cfg = self.proxy.cfg._replace(pool_url=self.pool.url.replace("http:", "https:"))

    def test_tls_failure_goes_direct(self):
        resp, data = self.send()
        self.assert_went_direct("tls", resp, data)


class PoolConnectTimeout(ProxyCase, DirectAssertions):
    def setUp(self):
        super().setUp()
        # A listener that never accepts, with its one-slot queue already full:
        # the next connect hangs until the timeout.
        self.blackhole = socket.socket()
        self.blackhole.bind(("127.0.0.1", 0))
        self.blackhole.listen(0)
        self.addCleanup(self.blackhole.close)
        filler = socket.create_connection(self.blackhole.getsockname())
        self.addCleanup(filler.close)
        self.proxy.cfg = self.proxy.cfg._replace(
            pool_url="http://127.0.0.1:%d" % self.blackhole.getsockname()[1])
        patcher = mock.patch.object(apf, "CONNECT_TIMEOUT", 0.3)
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_connect_timeout_goes_direct(self):
        resp, data = self.send()
        self.assert_went_direct("connect-timeout", resp, data)


class PoolTraefik503(ProxyCase, DirectAssertions):
    pool_respond = staticmethod(traefik(503))

    def test_nonjson_503_goes_direct(self):
        resp, data = self.send()
        self.assert_went_direct("pool-503-nonjson", resp, data)
        self.assertEqual(len(self.pool.requests), 1)

    def test_hold_direct_for_60s_then_pool_again(self):
        self.send()
        self.now[0] += 30
        resp, data = self.send()
        self.assert_went_direct("hold-direct", resp, data)
        self.assertEqual(len(self.pool.requests), 1)
        self.now[0] += 31
        self.send()
        self.assertEqual(len(self.pool.requests), 2)
        self.assertEqual(self.direct_lines()[-1].split(" reason=")[1], "pool-503-nonjson status=200")


class PoolTraefik502And504(ProxyCase):
    status = [502]
    pool_respond = staticmethod(lambda h, req: traefik(PoolTraefik502And504.status[0])(h, req))

    def test_nonjson_502_and_504_go_direct(self):
        for status in (502, 504):
            self.status[0] = status
            self.now[0] += 61  # past any hold from the previous round
            resp, _ = self.send()
            self.assertEqual(resp.status, 200)
            self.assertIn("reason=pool-%d-nonjson" % status, self.direct_lines()[-1])
        self.assertEqual(len(self.pool.requests), 2)


class EarlyAnswerUpstream:
    """Like Traefik with no server: reads only the headers, answers (or not) and closes,
    so the rest of a large body meets a reset."""

    def __init__(self, answer):
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(8)
        self.url = "http://127.0.0.1:%d" % self.sock.getsockname()[1]
        self.count = 0
        threading.Thread(target=self.loop, args=(answer,), daemon=True).start()

    def loop(self, answer):
        while True:
            try:
                c, _ = self.sock.accept()
            except OSError:
                return
            self.count += 1
            data = b""
            while b"\r\n\r\n" not in data:
                data += c.recv(65536)
            if answer:
                c.sendall(b"HTTP/1.1 503 Service Unavailable\r\nContent-Type: text/plain; charset=utf-8\r\n"
                          b"Content-Length: 19\r\nConnection: close\r\n\r\nno available server")
            time.sleep(0.05)
            c.close()  # unread body in the buffer makes this a reset

    def close(self):
        self.sock.close()


class PoolEarly503OnLargeBody(ProxyCase, DirectAssertions):
    answer = True
    reason = "pool-503-nonjson"

    def setUp(self):
        super().setUp()
        self.early = EarlyAnswerUpstream(self.answer)
        self.addCleanup(self.early.close)
        self.proxy.cfg = self.proxy.cfg._replace(pool_url=self.early.url)

    def test_large_body_still_goes_direct(self):
        body = json.dumps({"model": "claude-opus-5-5", "max_tokens": 5,
                           "messages": [{"role": "user", "content": "x" * (16 << 20)}]}).encode()
        resp, data = self.send(body=body)
        self.assert_went_direct(self.reason, resp, data)
        self.assertEqual(self.early.count, 1)
        self.assertGreater(len(self.direct.requests[-1]["body"]), 16 << 20)


class PoolResetWithoutAnswerOnLargeBody(PoolEarly503OnLargeBody):
    answer = False
    reason = "connect-error"


def switchable(state, key):
    def respond(h, req):
        state[key](h, req)
    return respond


def direct_401(h, req):
    reply(h, 401, json.dumps({"type": "error", "error": {
        "type": "authentication_error", "message": "OAuth token has expired"}}).encode())


class DirectRefusesToken(ProxyCase):
    state = {}
    pool_respond = staticmethod(switchable(state, "pool"))
    direct_respond = staticmethod(switchable(state, "direct"))

    def setUp(self):
        self.state.update(pool=traefik(503), direct=direct_401)
        super().setUp()

    def test_pool_503_is_replayed_and_not_held(self):
        resp, data = self.send()
        self.assertEqual((resp.status, data), (503, b"no available server"))
        self.assertEqual(self.direct_lines()[-1].split(" reason=")[1], "pool-503-nonjson status=401")
        self.state["pool"] = ok_json  # the Pool is back
        resp, data = self.send()
        self.assertEqual(resp.status, 200)
        self.assertEqual(len(self.pool.requests), 2)
        self.assertEqual(len(self.direct.requests), 1)

    def test_held_request_refused_direct_tries_the_pool(self):
        self.state["direct"] = ok_json
        self.assertEqual(self.send()[0].status, 200)  # went direct, hold starts
        self.state.update(pool=ok_json, direct=direct_401)
        self.now[0] += 10
        resp, data = self.send()
        self.assertEqual(resp.status, 200)
        self.assertEqual(data, b'{"id":"msg_1","type":"message"}')
        self.assertEqual(len(self.pool.requests), 2)
        self.assertIn("reason=hold-direct status=401", self.direct_lines()[-1])
        self.now[0] += 10
        self.send()  # hold ended: straight to the Pool
        self.assertEqual(len(self.pool.requests), 3)
        self.assertEqual(len(self.direct.requests), 2)

    def test_held_request_refused_direct_and_pool_down_gets_pool_answer(self):
        self.state["direct"] = ok_json
        self.send()
        self.state["direct"] = direct_401
        self.now[0] += 10
        resp, data = self.send()
        self.assertEqual((resp.status, data), (503, b"no available server"))
        self.assertEqual(len(self.direct.requests), 2)  # not sent direct a second time
        self.assertEqual(len(self.pool.requests), 2)


class DirectRefusesTokenPoolRefused(ProxyCase):
    pool_url = "http://127.0.0.1:%d" % closed_port()
    direct_respond = staticmethod(direct_401)

    def test_retryable_error_naming_both_and_no_hold(self):
        resp, data = self.send()
        self.assertGreaterEqual(resp.status, 500)
        msg = json.loads(data)["error"]["message"]
        self.assertIn("connect-refused", msg)
        self.assertIn("401", msg)
        self.send()
        self.assertEqual([ln.split(" reason=")[1] for ln in self.direct_lines()],
                         ["connect-refused status=401"] * 2)


class Identity(ProxyCase):
    pool_url = "http://127.0.0.1:%d" % closed_port()

    def direct_body(self, payload, headers=None):
        self.send(body=json.dumps(payload).encode(), headers=headers)
        req = self.direct.requests[-1]
        self.assertEqual(int(req["headers"]["Content-Length"]), len(req["body"]))
        return json.loads(req["body"])

    def test_system_absent(self):
        out = self.direct_body({"model": "m", "messages": []})
        self.assertEqual(out["system"], [{"type": "text", "text": IDENTITY}])
        self.assertEqual(out["messages"], [])

    def test_system_string(self):
        out = self.direct_body({"model": "m", "messages": [], "system": "Be terse."})
        self.assertEqual(out["system"], [{"type": "text", "text": IDENTITY},
                                         {"type": "text", "text": "Be terse."}])

    def test_system_list(self):
        block = {"type": "text", "text": "Be terse.", "cache_control": {"type": "ephemeral"}}
        out = self.direct_body({"model": "m", "messages": [], "system": [block]})
        self.assertEqual(out["system"], [{"type": "text", "text": IDENTITY}, block])

    def test_no_double_injection(self):
        for system in (IDENTITY + "\nmore", [{"type": "text", "text": IDENTITY}, {"type": "text", "text": "x"}]):
            out = self.direct_body({"model": "m", "messages": [], "system": system})
            self.assertEqual(out["system"], system)

    def test_body_without_messages_is_unchanged(self):
        raw = b'{"model": "m",  "x": 1}'
        self.send(body=raw)
        self.assertEqual(self.direct.requests[-1]["body"], raw)

    def test_beta_merge(self):
        self.send(headers={"anthropic-beta": "a-1, oauth-2025-04-20,a-1,b-2"})
        beta = self.direct.requests[-1]["headers"]["anthropic-beta"]
        self.assertEqual(beta, "a-1,oauth-2025-04-20,b-2,claude-code-20250219")
        self.send()
        beta = self.direct.requests[-1]["headers"]["anthropic-beta"]
        self.assertEqual(beta, "oauth-2025-04-20,claude-code-20250219")


class NoTokenRefused(ProxyCase):
    pool_url = "http://127.0.0.1:%d" % closed_port()
    write_token = False

    def test_no_token_and_no_pool_answer_gives_json_502(self):
        resp, data = self.send()
        self.assertEqual(resp.status, 502)
        self.assertEqual(json.loads(data), {"type": "error", "error": {
            "type": "api_error", "message": "agent pool unreachable and no setup-token found"}})
        self.assertEqual(self.direct.requests, [])


class NoTokenTraefik(ProxyCase):
    pool_respond = staticmethod(traefik(503))
    write_token = False

    def test_no_token_gives_the_pools_own_answer(self):
        resp, data = self.send()
        self.assertEqual((resp.status, data), (503, b"no available server"))
        self.assertEqual(resp.getheader("Content-Type"), "text/plain; charset=utf-8")
        self.assertEqual(self.direct.requests, [])


class DirectAlsoDown(ProxyCase):
    pool_url = "http://127.0.0.1:%d" % closed_port()

    def setUp(self):
        super().setUp()
        self.proxy.cfg = self.proxy.cfg._replace(direct_url="http://127.0.0.1:%d" % closed_port())

    def test_both_down_gives_json_502_naming_both(self):
        resp, data = self.send()
        self.assertEqual(resp.status, 502)
        msg = json.loads(data)["error"]["message"]
        self.assertIn("connect-refused", msg)
        self.assertIn("direct", msg)
        self.assertIn("status=connect-refused", self.direct_lines()[-1])
        self.send()  # a failed direct request starts no hold
        self.assertNotIn("hold-direct", self.direct_lines()[-1])


def sse_upstream(gate, done):
    """Sends one SSE event, waits until the test has read it, then sends the rest and sets done."""
    def respond(h, req):
        h.send_response(200)
        h.send_header("Content-Type", "text/event-stream")
        h.send_header("Transfer-Encoding", "chunked")
        h.end_headers()

        def chunk(b):
            h.wfile.write(b"%x\r\n%s\r\n" % (len(b), b))
            h.wfile.flush()
        chunk(b"event: message_start\ndata: {}\n\n")
        gate.wait(5)
        time.sleep(0.05)
        chunk(b"event: message_stop\ndata: {}\n\n")
        h.wfile.write(b"0\r\n\r\n")
        h.wfile.flush()
        done.set()
    return respond


class Streaming(ProxyCase):
    gate, done = threading.Event(), threading.Event()
    pool_respond = staticmethod(sse_upstream(gate, done))

    def test_first_event_arrives_before_upstream_finishes(self):
        Streaming.gate.clear()
        Streaming.done.clear()
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        self.addCleanup(conn.close)
        conn.request("POST", "/v1/messages", body=b'{"stream":true}',
                     headers={"x-api-key": KEY, "Content-Type": "application/json"})
        resp = conn.getresponse()
        self.assertEqual(resp.getheader("Content-Type"), "text/event-stream")
        first = resp.readline()
        self.assertFalse(Streaming.done.is_set())  # upstream is still holding the rest
        self.assertEqual(first, b"event: message_start\n")
        Streaming.gate.set()
        rest = resp.read()
        self.assertTrue(rest.endswith(b"event: message_stop\ndata: {}\n\n"))


class StreamingDirect(ProxyCase):
    gate, done = threading.Event(), threading.Event()
    pool_respond = staticmethod(traefik(503))
    direct_respond = staticmethod(sse_upstream(gate, done))

    def test_direct_answer_streams_too(self):
        StreamingDirect.gate.clear()
        StreamingDirect.done.clear()
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        self.addCleanup(conn.close)
        conn.request("POST", "/v1/messages", body=b'{"messages":[]}',
                     headers={"x-api-key": KEY, "Content-Type": "application/json"})
        resp = conn.getresponse()
        self.assertEqual(resp.readline(), b"event: message_start\n")
        self.assertFalse(StreamingDirect.done.is_set())
        StreamingDirect.gate.set()
        self.assertTrue(resp.read().endswith(b"event: message_stop\ndata: {}\n\n"))


def run_cli(args, env, **kw):
    full = dict(os.environ, **env)
    return subprocess.run([sys.executable, os.path.join(HERE, "agent_pool_fallback.py")] + args,
                          env=full, capture_output=True, text=True, timeout=10, **kw)


class Canary(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.token_file = os.path.join(self.tmp.name, "claude-oauth.env")
        with open(self.token_file, "w") as f:
            f.write("CLAUDE_CODE_OAUTH_TOKEN=%s\n" % TOKEN)

    def fake(self, respond):
        f = Fake(respond)
        self.addCleanup(f.close)
        return f

    def test_canary_ok(self):
        direct = self.fake(ok_json)
        r = run_cli(["canary"], {"DIRECT_URL": direct.url, "TOKEN_FILE": self.token_file})
        self.assertEqual((r.returncode, r.stdout), (0, "canary ok status=200\n"))
        (req,) = direct.requests
        self.assertEqual(req["path"], "/v1/messages")
        self.assertEqual(req["headers"]["Authorization"], "Bearer " + TOKEN)
        self.assertIn("oauth-2025-04-20", req["headers"]["anthropic-beta"])
        body = json.loads(req["body"])
        self.assertEqual(body["model"], "claude-haiku-5-5")
        self.assertEqual(body["max_tokens"], 1)
        self.assertEqual(body["messages"], [{"role": "user", "content": "ok"}])
        self.assertEqual(body["system"][0]["text"], IDENTITY)

    def test_canary_failed_status(self):
        msg = {"type": "error", "error": {"type": "authentication_error",
                                          "message": "OAuth token has expired"}}
        direct = self.fake(lambda h, req: reply(h, 401, json.dumps(msg).encode()))
        r = run_cli(["canary"], {"DIRECT_URL": direct.url, "TOKEN_FILE": self.token_file})
        self.assertEqual(r.returncode, 1)
        self.assertEqual(r.stdout.count("\n"), 1)
        self.assertTrue(r.stdout.startswith("canary FAILED status=401 "), r.stdout)
        self.assertIn("OAuth token has expired", r.stdout)
        self.assertNotIn(TOKEN, r.stdout + r.stderr)

    def test_canary_failed_connect(self):
        r = run_cli(["canary"], {"DIRECT_URL": "http://127.0.0.1:%d" % closed_port(),
                                 "TOKEN_FILE": self.token_file})
        self.assertEqual(r.returncode, 1)
        self.assertTrue(r.stdout.startswith("canary FAILED status=connect-refused "), r.stdout)

    def test_canary_failed_no_token(self):
        r = run_cli(["canary"], {"DIRECT_URL": "http://127.0.0.1:1",
                                 "TOKEN_FILE": os.path.join(self.tmp.name, "missing")})
        self.assertEqual(r.returncode, 1)
        self.assertTrue(r.stdout.startswith("canary FAILED status=no-token "), r.stdout)


class Serve(unittest.TestCase):
    def test_serve_logs_listening_line_and_answers_healthz(self):
        port = closed_port()
        env = dict(os.environ, FALLBACK_PORT=str(port), POOL_URL="http://pool.example:9")
        p = subprocess.Popen([sys.executable, os.path.join(HERE, "agent_pool_fallback.py"), "serve"],
                             env=env, stdout=subprocess.PIPE, text=True)
        self.addCleanup(p.wait)
        self.addCleanup(p.kill)
        self.assertEqual(p.stdout.readline(), "listening 127.0.0.1:%d pool=http://pool.example:9\n" % port)
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
        self.addCleanup(conn.close)
        conn.request("GET", "/healthz")
        resp = conn.getresponse()
        self.assertEqual((resp.status, resp.read()), (200, b"ok"))
        p.stdout.close()

    def test_default_port_is_27000_plus_uid(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertEqual(apf.default_port(), 27000 + os.getuid())


class TokenFile(unittest.TestCase):
    def test_quoted_and_bare_values(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "t.env")
            for text, want in (("CLAUDE_CODE_OAUTH_TOKEN='abc'\n", "abc"),
                               ("export CLAUDE_CODE_OAUTH_TOKEN=abc\n", "abc"),
                               ("CLAUDE_CODE_OAUTH_TOKEN=\n", None),
                               ("OTHER=1\n", None)):
                with open(p, "w") as f:
                    f.write(text)
                self.assertEqual(apf.read_token(p), want, text)
            self.assertIsNone(apf.read_token(os.path.join(d, "missing")))


if __name__ == "__main__":
    with contextlib.redirect_stderr(io.StringIO()):
        unittest.main()
