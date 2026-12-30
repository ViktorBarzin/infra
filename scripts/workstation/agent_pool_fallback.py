#!/usr/bin/env python3
"""Fallback proxy: send to the Pool, and to Anthropic only when the Pool cannot be reached (spec 003, story 7).

  agent-pool-fallback serve    listen on 127.0.0.1:(27000 + uid) as the user
  agent-pool-fallback canary   one Haiku request on the direct path; exit 0 on 200

Env overrides: FALLBACK_PORT, POOL_URL, DIRECT_URL, KEY_FILE, TOKEN_FILE.
Python 3 standard library only (fallback.home).
"""

import collections
import hmac
import http.client
import http.server
import json
import os
import select
import socket
import ssl
import sys
import threading
import time
import urllib.parse

CONNECT_TIMEOUT = 5.0
# A non-streaming answer can take minutes before its first header.
READ_TIMEOUT = 600.0
HOLD_SECONDS = 60.0
CHUNK = 65536
IDENTITY = "You are Claude Code, Anthropic's official CLI for Claude."
OAUTH_BETAS = ("oauth-2025-04-20", "claude-code-20250219")
CANARY_MODEL = "claude-haiku-5-5"
HOP_BY_HOP = {"connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te",
              "trailer", "trailers", "transfer-encoding", "upgrade", "expect", "host",
              "content-length"}
BODY_METHODS = {"POST", "PUT", "PATCH"}
# Direct answers that say the setup-token path itself is refused: passing them on would turn
# a retryable Pool outage into an error the client does not retry.
DIRECT_REFUSED = {400, 401, 403}
# Kept-alive Pool connections: a new TLS connection per request added about 40 ms
# (outcome.fallback-overhead). Reused only while idle for less than Traefik's 180 s idle
# timeout, so a reused connection is rarely one Traefik is closing at that moment.
IDLE_SECONDS = 60.0
IDLE_MAX = 8
# What a reused connection raises when the Pool closed it before reading the request.
STALE = (http.client.RemoteDisconnected, BrokenPipeError, ConnectionResetError)
# Built once: loading the CA bundle costs about 40 ms, too much for every request.
TLS_CONTEXT = ssl.create_default_context()

Config = collections.namedtuple("Config", "pool_url direct_url key_file token_file")


def log(line):
    print(line, flush=True)


def default_port():
    return int(os.environ.get("FALLBACK_PORT") or 27000 + os.getuid())


def config_from_env():
    return Config(
        pool_url=os.environ.get("POOL_URL", "https://ai.viktorbarzin.me"),
        direct_url=os.environ.get("DIRECT_URL", "https://api.anthropic.com"),
        key_file=os.environ.get("KEY_FILE") or os.path.expanduser("~/.config/agent-pool/client-key"),
        token_file=os.environ.get("TOKEN_FILE")
        or os.path.expanduser("~/.config/claude-auth-sync/claude-oauth.env"),
    )


def read_token(path):
    """CLAUDE_CODE_OAUTH_TOKEN from a KEY=VALUE env file, read fresh each time so a rotated token is used at once."""
    try:
        with open(path) as f:
            lines = f.read().splitlines()
    except OSError:
        return None
    for line in lines:
        line = line.strip()
        if line.startswith("export "):
            line = line[len("export "):].lstrip()
        key, sep, value = line.partition("=")
        if sep and key.strip() == "CLAUDE_CODE_OAUTH_TOKEN":
            value = value.strip()
            if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
                value = value[1:-1]
            return value or None
    return None


class UpstreamUnreachable(Exception):
    def __init__(self, kind, detail):
        super().__init__("%s: %s" % (kind, detail))
        self.kind = kind


def classify(exc):
    if isinstance(exc, socket.gaierror):
        return "dns"
    if isinstance(exc, ConnectionRefusedError):
        return "connect-refused"
    if isinstance(exc, (socket.timeout, TimeoutError)):
        return "connect-timeout"
    if isinstance(exc, ssl.SSLError):
        return "tls"
    return "connect-error"


def connect(base_url):
    """Open a connection to base_url; raise UpstreamUnreachable on DNS, TCP or TLS failure."""
    u = urllib.parse.urlsplit(base_url)
    if u.scheme == "https":
        conn = http.client.HTTPSConnection(u.hostname, u.port or 443, timeout=CONNECT_TIMEOUT,
                                           context=TLS_CONTEXT)
    else:
        conn = http.client.HTTPConnection(u.hostname, u.port or 80, timeout=CONNECT_TIMEOUT)
    try:
        conn.connect()
    except (OSError, ssl.SSLError) as exc:
        conn.close()
        raise UpstreamUnreachable(classify(exc), exc) from exc
    conn.sock.settimeout(READ_TIMEOUT)
    return conn, u


def dead(conn):
    """An idle kept-alive socket that is readable was closed by the peer."""
    try:
        return bool(select.select([conn.sock], [], [], 0)[0])
    except (OSError, ValueError, TypeError):
        return True


def write_request(conn, u, method, target, headers, body):
    conn.putrequest(method, u.path.rstrip("/") + target, skip_host=True, skip_accept_encoding=True)
    conn.putheader("Host", u.netloc)
    for k, v in headers:
        conn.putheader(k, v)
    if body or method in BODY_METHODS:
        conn.putheader("Content-Length", str(len(body)))
    conn.endheaders()
    if body:
        conn.send(body)


def send(base_url, method, target, headers, body, idle=None):
    """Send one request; returns (conn, response). Connect failures raise UpstreamUnreachable.
    With idle (the Server), a kept-alive connection is tried first."""
    conn = idle.take_idle() if idle is not None else None
    if conn is not None:
        try:
            write_request(conn, urllib.parse.urlsplit(base_url), method, target, headers, body)
            return conn, conn.getresponse()
        except STALE:
            conn.close()  # closed by the Pool as it was reused: one fresh connection
        except BaseException:
            conn.close()
            raise
    conn, u = connect(base_url)
    try:
        try:
            write_request(conn, u, method, target, headers, body)
        except OSError as exc:
            # Traefik with no server answers 503 before reading the body, then resets it.
            # The request never fully arrived, so it cannot have run: read that early answer
            # if there is one, else treat it as unreachable.
            try:
                return conn, conn.getresponse()
            except (OSError, http.client.HTTPException):
                raise UpstreamUnreachable("connect-error", exc) from exc
        return conn, conn.getresponse()
    except BaseException:
        conn.close()
        raise


def forward_headers(headers):
    drop = HOP_BY_HOP | {t.strip().lower() for v in headers.get_all("Connection", []) for t in v.split(",")}
    return [(k, v) for k, v in headers.items() if k.lower() not in drop]


def merge_betas(values):
    out = []
    for v in list(values) + list(OAUTH_BETAS):
        for b in v.split(","):
            b = b.strip()
            if b and b not in out:
                out.append(b)
    return ",".join(out)


def with_identity(body):
    """Put Claude Code's identity line first in system, which a setup-token needs; other bodies pass unchanged."""
    try:
        doc = json.loads(body)
    except ValueError:
        return body
    if not isinstance(doc, dict) or not isinstance(doc.get("messages"), list):
        return body
    ident = {"type": "text", "text": IDENTITY}
    system = doc.get("system")
    if isinstance(system, str):
        if system.startswith(IDENTITY):
            return body
        # The API refuses an empty text block, so an empty string is dropped.
        doc["system"] = [ident] + ([{"type": "text", "text": system}] if system else [])
    elif isinstance(system, list):
        first = system[0] if system else None
        if isinstance(first, dict) and str(first.get("text", "")).startswith(IDENTITY):
            return body
        doc["system"] = [ident] + system
    else:
        doc["system"] = [ident]
    return json.dumps(doc, ensure_ascii=False, separators=(",", ":")).encode()


def background_speed(headers, body):
    """A Background agent runs at standard Speed (plan 2026-12-30-token-cost-cuts).

    Claude Code has no per-subagent speed setting, but it marks every subagent request with
    x-claude-code-agent-id. Its fast output saves no one any waiting and costs twice the
    list price, so such a request goes out as standard. A Main thread keeps its own choice.
    """
    if not any(k.lower() == "x-claude-code-agent-id" for k, _ in headers):
        return body
    try:
        doc = json.loads(body)
    except ValueError:
        return body
    if not isinstance(doc, dict) or doc.get("speed") != "fast":
        return body
    doc["speed"] = "standard"
    return json.dumps(doc, ensure_ascii=False, separators=(",", ":")).encode()


def direct_request(headers, body, token):
    """Headers and body for a direct call: setup-token auth, OAuth betas, identity line."""
    out = [(k, v) for k, v in headers
           if k.lower() not in ("x-api-key", "authorization", "anthropic-beta")]
    out.append(("Authorization", "Bearer " + token))
    out.append(("anthropic-beta", merge_betas(v for k, v in headers if k.lower() == "anthropic-beta")))
    return out, with_identity(body) if body else body


def model_of(body):
    try:
        model = json.loads(body).get("model")
    except (ValueError, AttributeError):
        return "-"
    if not isinstance(model, str):
        return "-"
    return "".join(model.split()) or "-"


def is_json(content_type):
    return "json" in (content_type or "").split(";")[0].lower()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    # Headers and body go out as separate small writes; with Nagle on, the body waits for the
    # client's delayed ACK, 40 ms per answer.
    disable_nagle_algorithm = True

    def log_message(self, *args):
        pass  # Only the fallback lines go to the journal.

    def do_GET(self):
        if self.path == "/healthz":
            self.reply(200, b"ok", "text/plain")
            return
        self.handle_proxy()

    def reply(self, status, body, ctype="application/json"):
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def error(self, status, etype, message):
        doc = {"type": "error", "error": {"type": etype, "message": message}}
        self.reply(status, json.dumps(doc).encode())

    def authorized(self):
        key = self.server.client_key()
        if not key:
            return False
        offered = [self.headers.get("x-api-key")]
        auth = self.headers.get("Authorization") or ""
        if auth[:7].lower() == "bearer ":
            offered.append(auth[7:].strip())
        return any(o and hmac.compare_digest(o.encode(), key.encode()) for o in offered)

    def read_body(self):
        """The whole request body, or None after answering 400 or 411."""
        if "chunked" in (self.headers.get("Transfer-Encoding") or "").lower():
            parts = []
            while True:
                try:
                    size = int(self.rfile.readline().split(b";")[0].strip(), 16)
                except ValueError:
                    self.close_connection = True
                    self.error(400, "invalid_request_error", "bad chunked body")
                    return None
                if size == 0:
                    while self.rfile.readline() not in (b"\r\n", b"\n", b""):
                        pass  # trailers
                    return b"".join(parts)
                parts.append(self.rfile.read(size))
                self.rfile.readline()
        length = self.headers.get("Content-Length")
        if length is not None:
            return self.rfile.read(int(length))
        if self.command in BODY_METHODS:
            self.close_connection = True
            self.error(411, "invalid_request_error", "Content-Length required")
            return None
        return b""

    def handle_proxy(self):
        if not self.authorized():
            self.close_connection = True  # its body was never read
            self.error(401, "authentication_error", "not this user's agent pool client key")
            return
        body = self.read_body()
        if body is None:
            return
        headers = forward_headers(self.headers)
        if body:
            body = background_speed(headers, body)
        direct_failure = None
        if self.server.holding():
            token = read_token(self.server.cfg.token_file)
            if token:
                outcome, value = self.try_direct(headers, body, token, "hold-direct", False)
                if outcome != "refused":
                    return
                # The direct path stopped working, so the hold ends and this request tries the Pool.
                self.server.unhold()
                direct_failure = value
        try:
            conn, resp = send(self.server.cfg.pool_url, self.command, self.path, headers, body,
                              self.server)
        except UpstreamUnreachable as exc:
            reason, pool_answer, detail = exc.kind, None, str(exc)
        except (OSError, http.client.HTTPException) as exc:
            # Connected, then failed: the Pool may have run the request, so it is not sent again.
            self.error(502, "api_error", "agent pool connection failed: %s" % exc)
            return
        else:
            ctype = resp.getheader("Content-Type")
            if resp.status not in (502, 503, 504) or is_json(ctype):
                self.stream(conn, resp, self.server)
                return
            reason, detail = "pool-%d-nonjson" % resp.status, "pool answered %d" % resp.status
            try:
                pool_answer = (resp.status, resp.getheaders(), resp.read())
            except (OSError, http.client.HTTPException):
                pool_answer = None
            finally:
                conn.close()
        if direct_failure is None:
            token = read_token(self.server.cfg.token_file)
            if not token:
                if pool_answer:
                    self.replay(*pool_answer)
                else:
                    self.error(502, "api_error", "agent pool unreachable and no setup-token found")
                return
            outcome, value = self.try_direct(headers, body, token, reason, True)
            if outcome != "refused":
                return
            direct_failure = value
        # Both paths failed: give the Pool's own failure, which clients retry.
        if pool_answer:
            self.replay(*pool_answer)
        else:
            self.error(502, "api_error", "agent pool unreachable (%s) and %s" % (detail, direct_failure))

    do_POST = do_PUT = do_DELETE = do_HEAD = do_PATCH = handle_proxy

    def try_direct(self, headers, body, token, reason, start_hold):
        """Send the request direct and log it. Returns ("streamed", None) after passing a usable
        answer on, ("answered", None) after a 502 for a direct connection that broke mid-request,
        or ("refused", why) with nothing written to the client yet. Only a usable answer starts
        the hold."""
        out_headers, out_body = direct_request(headers, body, token)
        line = "fallback direct method=%s path=%s model=%s reason=%s status=%%s" % (
            self.command, urllib.parse.urlsplit(self.path).path, model_of(body), reason)
        try:
            conn, resp = send(self.server.cfg.direct_url, self.command, self.path, out_headers, out_body)
        except UpstreamUnreachable as exc:
            log(line % exc.kind)
            return "refused", "direct request failed (%s)" % exc
        except (OSError, http.client.HTTPException) as exc:
            log(line % "connect-error")
            # Anthropic may have run it, so it is not sent anywhere else.
            self.error(502, "api_error", "direct request failed after connecting: %s" % exc)
            return "answered", None
        log(line % resp.status)
        if resp.status in DIRECT_REFUSED:
            try:
                resp.read()  # a small error body; reading it lets the connection close cleanly
            except (OSError, http.client.HTTPException):
                pass
            conn.close()
            return "refused", "direct request refused (%d)" % resp.status
        if start_hold:
            self.server.hold()  # before streaming, so the client's next request sees it
        self.stream(conn, resp)
        return "streamed", None

    def send_head(self, status, headers, length_known):
        self.send_response_only(status)
        for k, v in headers:
            if k.lower() not in HOP_BY_HOP or (k.lower() == "content-length" and length_known):
                self.send_header(k, v)
        no_body = self.command == "HEAD" or status in (204, 304) or 100 <= status < 200
        chunked = not length_known and not no_body
        if chunked:
            self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        return chunked, no_body

    def replay(self, status, headers, body):
        names = {k.lower() for k, _ in headers}
        if "content-length" not in names:
            headers = headers + [("Content-Length", str(len(body)))]
        _, no_body = self.send_head(status, headers, True)
        if not no_body:
            self.wfile.write(body)

    def stream(self, conn, resp, idle=None):
        """Pass the answer through as it arrives. Nothing is retried from here on. With idle (the
        Server), a connection whose answer was read to the end is kept for the next request."""
        try:
            chunked, no_body = self.send_head(resp.status, resp.getheaders(),
                                              resp.getheader("Content-Length") is not None)
            if no_body:
                return
            while True:
                try:
                    data = resp.read1(CHUNK)
                except (OSError, http.client.HTTPException):
                    # Cut the client off too, so a truncated answer does not look complete.
                    self.close_connection = True
                    return
                if not data:
                    break
                self.wfile.write(b"%x\r\n%s\r\n" % (len(data), data) if chunked else data)
                self.wfile.flush()
            if chunked:
                self.wfile.write(b"0\r\n\r\n")
            if idle is not None and not resp.will_close and resp.isclosed():
                idle.keep_idle(conn)
                conn = None
        except (BrokenPipeError, ConnectionResetError):
            self.close_connection = True
        finally:
            if conn is not None:
                conn.close()


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, cfg, port):
        super().__init__(("127.0.0.1", port), Handler)
        self.cfg = cfg
        self.clock = time.monotonic
        self.hold_until = 0.0
        self._lock = threading.Lock()
        self._key = (None, None)
        self._idle = []

    def client_key(self):
        """The Client key, re-read when the file's mtime changes."""
        try:
            mtime = os.stat(self.cfg.key_file).st_mtime_ns
            if self._key[0] != mtime:
                with open(self.cfg.key_file) as f:
                    self._key = (mtime, f.read().strip())
        except OSError:
            return None
        return self._key[1]

    def take_idle(self):
        with self._lock:
            while self._idle:
                conn, since = self._idle.pop()
                if self.clock() - since < IDLE_SECONDS and not dead(conn):
                    return conn
                conn.close()
        return None

    def keep_idle(self, conn):
        with self._lock:
            if len(self._idle) < IDLE_MAX:
                self._idle.append((conn, self.clock()))
                return
        conn.close()

    def hold(self):
        with self._lock:
            self.hold_until = self.clock() + HOLD_SECONDS

    def unhold(self):
        with self._lock:
            self.hold_until = 0.0

    def holding(self):
        with self._lock:
            return self.clock() < self.hold_until


def make_server(cfg, port):
    return Server(cfg, port)


def serve():
    cfg = config_from_env()
    server = make_server(cfg, default_port())
    log("listening 127.0.0.1:%d pool=%s" % (server.server_address[1], cfg.pool_url))
    server.serve_forever()


def canary():
    cfg = config_from_env()
    token = read_token(cfg.token_file)
    if not token:
        log("canary FAILED status=no-token setup-token not readable in %s" % cfg.token_file)
        return 1
    body = json.dumps({"model": CANARY_MODEL, "max_tokens": 1,
                       "messages": [{"role": "user", "content": "ok"}]}).encode()
    headers, body = direct_request([("Content-Type", "application/json"),
                                    ("anthropic-version", "2023-06-01")], body, token)
    try:
        conn, resp = send(cfg.direct_url, "POST", "/v1/messages", headers, body)
    except UpstreamUnreachable as exc:
        log("canary FAILED status=%s %s" % (exc.kind, str(exc).replace(token, "<token>")[:200]))
        return 1
    except (OSError, http.client.HTTPException) as exc:
        log("canary FAILED status=connect-error %s" % str(exc).replace(token, "<token>")[:200])
        return 1
    try:
        data = resp.read()
    finally:
        conn.close()
    if resp.status == 200:
        log("canary ok status=200")
        return 0
    try:
        reason = json.loads(data)["error"]["message"]
    except (ValueError, KeyError, TypeError):
        reason = data.decode("utf-8", "replace")
    reason = " ".join(str(reason).replace(token, "<token>").split())[:200] or "-"
    log("canary FAILED status=%d %s" % (resp.status, reason))
    return 1


def main(argv):
    if argv[1:] == ["serve"]:
        serve()
        return 0
    if argv[1:] == ["canary"]:
        return canary()
    sys.stderr.write("usage: agent-pool-fallback serve|canary\n")
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
