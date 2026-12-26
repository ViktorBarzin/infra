#!/usr/bin/env python3
"""Proxy input helper: tells the phone client whether a tap will land in a text box.

Runs as a sidecar in each browser pod (proxy-br-<user>) next to neko. The phone
client (touchpad.js) moves a remote pointer; an iPhone only opens its on-screen
keyboard when a page focuses an input *during* the user's tap, so the client has
to know before the tap whether the spot under the pointer takes text. It asks:

  GET /_input/hit?x=<px>&y=<px>&t=<token>   is the element at that screen point editable?
  GET /_input/focus?t=<token>               is the focused element editable right now?
  GET /_input/fields?t=<token>              where every text field on the screen is, so the
                                            client can decide at the tap without asking
  GET /_input/log?t=<token>&ev=...          one line of client diagnostics to stdout
  GET /_input/screen?t=<token>[&set=WxH&prev=WxH@R][&clear=1]
                                            the remote screen size a phone set, and
                                            the size it replaced, for a computer
                                            that opens the browser later to put back

Answers are {"editable": true|false|null, "where": "page"|"omnibox"|"toolbar"};
null means "cannot tell" (for example a cross-origin frame), and the client then
falls back to a keyboard button. "omnibox" is Chromium's address bar, which the
page cannot see, so it is recognised by where it sits on the screen.

It reads Chromium over the DevTools protocol on loopback (the port the visit
collector also uses), evaluates one expression in the visible tab, and never
reads or logs page content, form values or keystrokes. Requests must carry the
browser's token (the same secret as the hostname and neko's password).

Pure stdlib, like the visit collector: a stock python image with no pip.
"""
import base64
import hmac
import json
import os
import re
import socket
import struct
import sys
import threading
import time
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CDP_URL = os.environ.get("CDP_URL", "http://127.0.0.1:9222").rstrip("/")
PORT = int(os.environ.get("PORT", "8090"))
TOKEN = os.environ.get("TOKEN", "")
PROXY_USER = os.environ.get("PROXY_USER", "")

# Shared by the page scripts below: what counts as a text field, and the box
# around one that a click focuses it through (a search box pads its input, and
# a click on the padding focuses it): up to three parents that hold no other
# field and are not much bigger than it.
FIELD_LIB_JS = r"""
  const TEXT = /^(text|search|email|url|tel|password|number|date|datetime-local|month|time|week)$/;
  const SEL = 'input, textarea, [contenteditable]';
  const isField = (n) => n.isContentEditable ? !(n.parentElement && n.parentElement.isContentEditable)
    : n.tagName === 'TEXTAREA' ? !n.disabled && !n.readOnly
    : n.tagName === 'INPUT' ? TEXT.test(n.type || 'text') && !n.disabled && !n.readOnly : false;
  const area = (el) => {
    const r = el.getBoundingClientRect();
    let a = r;
    for (let n = el.parentElement, i = 0; n && i < 3 && n.tagName !== 'BODY'; n = n.parentElement, i++) {
      if (/^(A|BUTTON|FORM)$/.test(n.tagName)) break;
      const q = n.getBoundingClientRect();
      if (q.height > Math.max(r.height * 2.5, r.height + 40) || q.width > r.width + 240) break;
      if (n.querySelectorAll(SEL).length !== 1) break;
      a = q;
    }
    return a;
  };
  // A point on the box around a field (not the field itself) counts as the field.
  const nearField = (el, x, y) => {
    for (let n = el, i = 0; n && i < 3 && n.tagName !== 'BODY'; n = n.parentElement, i++) {
      if (/^(A|BUTTON|FORM)$/.test(n.tagName)) return false;
      const fs = n.querySelectorAll(SEL);
      if (fs.length > 1) return false;
      if (fs.length === 1 && isField(fs[0])) {
        const a = area(fs[0]);
        return x >= a.left && x <= a.right && y >= a.top && y <= a.bottom;
      }
    }
    return false;
  };
"""

# Runs in the page. `__ARGS__` is replaced with JSON {x, y} (screen pixels) or
# null for a focus check. Returns true/false, or null when it cannot tell.
PAGE_JS = r"""
(() => {
  const args = __ARGS__;
  if (document.visibilityState !== 'visible') return {visible: false};
__LIB__
  const editable = (el) => {
    for (let n = el; n; n = n.parentElement) {
      if (n.isContentEditable) return true;
      if (n.tagName === 'TEXTAREA') return !n.disabled && !n.readOnly;
      if (n.tagName === 'INPUT') return TEXT.test(n.type || 'text') && !n.disabled && !n.readOnly;
      if (n.tagName === 'LABEL' && n.control) return editable(n.control);
    }
    return false;
  };
  const deepActive = () => {
    let el = document.activeElement;
    while (el && el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;
    return el;
  };
  if (!args) {
    const el = deepActive();
    if (el && (el.tagName === 'IFRAME' || el.tagName === 'FRAME')) {
      try { const d = el.contentDocument; if (!d) return {visible: true, editable: null}; return {visible: true, editable: editable(d.activeElement)}; }
      catch (e) { return {visible: true, editable: null}; }
    }
    return {visible: true, editable: !!el && editable(el)};
  }
  // Screen pixels to viewport CSS pixels. Chromium runs maximised, so the
  // browser frame sits above the page; dpr carries any page zoom.
  const dpr = window.devicePixelRatio || 1;
  const bx = Math.max(0, (window.outerWidth - window.innerWidth * dpr) / 2);
  const by = window.outerHeight - window.innerHeight * dpr - bx;
  // Above the page is Chromium's own toolbar, which the page cannot see. Its
  // address bar is the one text box there: the toolbar row (the 40 px above
  // the page) between the navigation buttons (130 px) and the extension icons
  // (180 px), measured on the neko image. The icons keep their size on a
  // narrow phone-shaped screen, so the bounds are pixels from each edge.
  const wx = args.x - window.screenX, wy = args.y - window.screenY;
  if (wy < by) {
    const omnibox = wy >= by - 40 && wy <= by - 4 && wx >= 130 && wx <= window.outerWidth - 180;
    return {visible: true, editable: omnibox, where: omnibox ? 'omnibox' : 'toolbar'};
  }
  let x = (wx - bx) / dpr, y = (wy - by) / dpr;
  if (x < 0 || y < 0 || x > window.innerWidth || y > window.innerHeight) return {visible: true, editable: false};
  let el = document.elementFromPoint(x, y);
  for (let i = 0; el && i < 10; i++) {
    if (el.shadowRoot) {
      const inner = el.shadowRoot.elementFromPoint(x, y);
      if (inner && inner !== el) { el = inner; continue; }
    }
    if (el.tagName === 'IFRAME' || el.tagName === 'FRAME') {
      let d;
      try { d = el.contentDocument; } catch (e) { d = null; }
      if (!d) return {visible: true, editable: null};
      const r = el.getBoundingClientRect();
      x -= r.left + el.clientLeft; y -= r.top + el.clientTop;
      const inner = d.elementFromPoint(x, y);
      if (!inner) break;
      el = inner;
      continue;
    }
    break;
  }
  return {visible: true, editable: !!el && (editable(el) || nearField(el, x, y))};
})()
""".replace("__LIB__", FIELD_LIB_JS)

# Runs in the page: every text field a click would type into, with the box
# around it (area), as screen rectangles [x, y, w, h, where], plus the
# cross-origin frames it cannot see into. A field covered by something else
# (a dialog, a cookie banner) is left out.
FIELDS_JS = r"""
(() => {
  if (document.visibilityState !== 'visible') return {visible: false};
__LIB__
  const dpr = window.devicePixelRatio || 1;
  const bx = Math.max(0, (window.outerWidth - window.innerWidth * dpr) / 2);
  const by = window.outerHeight - window.innerHeight * dpr - bx;
  const sx = (x) => Math.round(window.screenX + bx + x * dpr);
  const sy = (y) => Math.round(window.screenY + by + y * dpr);
  const fields = [], frames = [];
  const visit = (doc, root, ox, oy, depth) => {
    const W = doc.defaultView.innerWidth, H = doc.defaultView.innerHeight;
    const roots = [root];
    for (const el of root.querySelectorAll('*')) if (el.shadowRoot) roots.push(el.shadowRoot);
    for (const r0 of roots) {
      for (const el of r0.querySelectorAll(SEL)) {
        if (fields.length >= 100 || !isField(el)) continue;
        const r = el.getBoundingClientRect();
        if (r.width < 2 || r.height < 2 || r.bottom <= 0 || r.right <= 0 || r.top >= H || r.left >= W) continue;
        const cx = Math.min(W - 1, Math.max(0, r.left + r.width / 2));
        const cy = Math.min(H - 1, Math.max(0, r.top + r.height / 2));
        const top = r0.elementFromPoint(cx, cy);
        const a = area(el);
        if (top && !el.contains(top) && !top.contains(el)) continue; // covered
        const l = Math.max(0, a.left), t = Math.max(0, a.top);
        const w = Math.min(W, a.right) - l, h = Math.min(H, a.bottom) - t;
        if (w > 0 && h > 0) fields.push([sx(ox + l), sy(oy + t), Math.round(w * dpr), Math.round(h * dpr), 'page']);
      }
      if (depth > 2) continue;
      for (const f of r0.querySelectorAll('iframe, frame')) {
        const r = f.getBoundingClientRect();
        if (r.width < 2 || r.height < 2 || r.bottom <= 0 || r.top >= H) continue;
        let d = null;
        try { d = f.contentDocument; } catch (e) { d = null; }
        if (d && d.documentElement) visit(d, d, ox + r.left + f.clientLeft, oy + r.top + f.clientTop, depth + 1);
        else frames.push([sx(ox + r.left), sy(oy + r.top), Math.round(r.width * dpr), Math.round(r.height * dpr)]);
      }
    }
  };
  visit(document, document, 0, 0, 0);
  // Chromium's address bar, from the same bounds as the hit check above.
  fields.push([Math.round(window.screenX + 130), Math.round(window.screenY + by - 40),
               Math.round(window.outerWidth - 310), 36, 'omnibox']);
  return {visible: true, fields, frames};
})()
""".replace("__LIB__", FIELD_LIB_JS)


# ------------------------------------------------------------------ CDP client
class CDP:
    """Just enough of a WebSocket client for one CDP request/response."""

    def __init__(self, ws_url, timeout=3.0):
        u = urllib.parse.urlparse(ws_url)
        self.sock = socket.create_connection((u.hostname, u.port or 80), timeout=timeout)
        key = base64.b64encode(os.urandom(16)).decode()
        req = ("GET %s HTTP/1.1\r\nHost: %s:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
               "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n"
               % (u.path, u.hostname, u.port or 80, key))
        self.sock.sendall(req.encode())
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise ConnectionError("websocket handshake closed")
            head += chunk
        if b" 101 " not in head.split(b"\r\n", 1)[0]:
            raise ConnectionError("websocket handshake refused: %r" % head[:80])
        self.buf = head.split(b"\r\n\r\n", 1)[1]
        self.next_id = 0

    def _recv_exact(self, n):
        while len(self.buf) < n:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise ConnectionError("websocket closed")
            self.buf += chunk
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def _send_text(self, text):
        payload = text.encode()
        head = bytearray([0x81])
        n = len(payload)
        if n < 126:
            head.append(0x80 | n)
        elif n < 65536:
            head.append(0x80 | 126)
            head += struct.pack(">H", n)
        else:
            head.append(0x80 | 127)
            head += struct.pack(">Q", n)
        mask = os.urandom(4)
        head += mask
        self.sock.sendall(bytes(head) + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))

    def _recv_message(self):
        data = b""
        while True:
            b0, b1 = self._recv_exact(2)
            n = b1 & 0x7F
            if n == 126:
                n = struct.unpack(">H", self._recv_exact(2))[0]
            elif n == 127:
                n = struct.unpack(">Q", self._recv_exact(8))[0]
            if b1 & 0x80:
                mask = self._recv_exact(4)
                chunk = bytes(b ^ mask[i % 4] for i, b in enumerate(self._recv_exact(n)))
            else:
                chunk = self._recv_exact(n)
            op = b0 & 0x0F
            if op == 0x8:
                raise ConnectionError("websocket closed by peer")
            if op in (0x9, 0xA):
                continue
            data += chunk
            if b0 & 0x80:
                return data.decode("utf-8", "replace")

    def call(self, method, params=None, session=None):
        self.next_id += 1
        mid = self.next_id
        msg = {"id": mid, "method": method, "params": params or {}}
        if session:
            msg["sessionId"] = session
        self._send_text(json.dumps(msg))
        while True:
            msg = json.loads(self._recv_message())
            if msg.get("id") == mid:
                return msg

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


def browser_ws():
    with urllib.request.urlopen(CDP_URL + "/json/version", timeout=3) as r:
        return json.load(r)["webSocketDebuggerUrl"]


def targets(c):
    r = c.call("Target.getTargets")
    return (r.get("result") or {}).get("targetInfos") or []


def evaluate(c, target_id, expression):
    """Evaluate in one target through the browser connection. Chromium 146 in
    the neko image never answers on the per-page /devtools/page/ sockets, so
    attach to the target as a flat session instead."""
    r = c.call("Target.attachToTarget", {"targetId": target_id, "flatten": True})
    session = (r.get("result") or {}).get("sessionId")
    if not session:
        return None
    try:
        r = c.call("Runtime.evaluate", {"expression": expression, "returnByValue": True}, session)
        return ((r.get("result") or {}).get("result") or {}).get("value")
    finally:
        c.call("Target.detachFromTarget", {"sessionId": session})


def check(point):
    """{"editable": True/False/None, "where": "page"|"omnibox"|"toolbar"} for a
    screen point, or for the focused element when point is None."""
    expr = PAGE_JS.replace("__ARGS__", json.dumps(point))
    try:
        c = CDP(browser_ws())
    except (OSError, ValueError, KeyError, ConnectionError):
        return {"editable": None}
    try:
        ts = targets(c)
        for t in ts:
            if t.get("type") != "page":
                continue
            v = evaluate(c, t["targetId"], expr)
            if isinstance(v, dict) and v.get("visible"):
                ans = v.get("editable")
                if ans is None and point is None:
                    ans = focus_in_frames(c, ts)
                return {"editable": ans, "where": v.get("where", "page")}
        return {"editable": None}
    except (OSError, ValueError, ConnectionError):
        return {"editable": None}
    finally:
        c.close()


def fields():
    """{"fields": [[x, y, w, h, where], ...], "frames": [[x, y, w, h], ...]} in
    screen pixels for the visible tab, or {"fields": None} when it cannot be read."""
    try:
        c = CDP(browser_ws())
    except (OSError, ValueError, KeyError, ConnectionError):
        return {"fields": None}
    try:
        for t in targets(c):
            if t.get("type") != "page":
                continue
            v = evaluate(c, t["targetId"], FIELDS_JS)
            if isinstance(v, dict) and v.get("visible"):
                return {"fields": v.get("fields") or [], "frames": v.get("frames") or []}
        return {"fields": None}
    except (OSError, ValueError, ConnectionError):
        return {"fields": None}
    finally:
        c.close()


def focus_in_frames(c, ts):
    """Cross-origin frames run as their own targets: ask the one holding focus."""
    expr = ("(() => { if (!document.hasFocus()) return null; let el = document.activeElement;"
            " while (el && el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;"
            " if (!el) return false; if (el.isContentEditable || el.tagName === 'TEXTAREA') return true;"
            " return el.tagName === 'INPUT' && /^(text|search|email|url|tel|password|number)$/.test(el.type || 'text'); })()")
    for t in ts:
        if t.get("type") != "iframe":
            continue
        v = evaluate(c, t["targetId"], expr)
        if v is not None:
            return v
    return None


# ---------------------------------------------------------- screen size
# The phone client resizes the remote screen to its own shape; it records here
# the size it set and the first size it replaced. Memory only: a new pod starts
# at the default size, with nothing to put back.
SIZE = re.compile(r"^\d{2,5}x\d{2,5}(@\d{1,3})?$")
SCREEN = {"phone": "", "prev": ""}
SCREEN_LOCK = threading.Lock()


def screen(q):
    def arg(k):
        v = q.get(k, [""])[0]
        return v if SIZE.match(v) else ""
    with SCREEN_LOCK:
        if q.get("clear"):
            SCREEN.update(phone="", prev="")
        if arg("set"):
            if not SCREEN["prev"]:
                SCREEN["prev"] = arg("prev")
            SCREEN["phone"] = arg("set")
        return dict(SCREEN)


# ------------------------------------------------------------------ HTTP
def authorised(q):
    return bool(TOKEN) and hmac.compare_digest(q.get("t", [""])[0], TOKEN)


def _num(q, k):
    try:
        return float(q[k][0])
    except (KeyError, ValueError, IndexError):
        return None


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        q = urllib.parse.parse_qs(u.query)
        if u.path == "/healthz":
            return self._json(200, {"ok": True})
        if not authorised(q):
            return self._json(403, {"error": "forbidden"})
        if u.path == "/_input/hit":
            x, y = _num(q, "x"), _num(q, "y")
            if x is None or y is None:
                return self._json(400, {"error": "x and y are required"})
            return self._json(200, check({"x": x, "y": y}))
        if u.path == "/_input/focus":
            return self._json(200, check(None))
        if u.path == "/_input/fields":
            return self._json(200, fields())
        if u.path == "/_input/screen":
            return self._json(200, screen(q))
        if u.path == "/_input/log":
            rec = {k: v[0][:200] for k, v in q.items() if k != "t"}
            rec.update(ts=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), user=PROXY_USER, kind="client")
            sys.stdout.write(json.dumps(rec, separators=(",", ":")) + "\n")
            sys.stdout.flush()
            return self._json(200, {"ok": True})
        return self._json(404, {"error": "not found"})

    def _json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


if __name__ == "__main__":
    print("input-helper on :%d (cdp=%s)" % (PORT, CDP_URL), flush=True)
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
