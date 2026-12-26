// Trackpad-style touch input for the stock neko client (v3.2, the React client)
// on phones and tablets.
//
// The stock client turns a touch into a remote touch or mouse press AT the
// finger, so every tap teleports the remote cursor.
// This script copies the "mouse pointer" mode of Microsoft's Windows App:
//
//   one finger drag           moves the cursor from wherever it is (relative)
//   one finger tap            left click at the cursor
//   double tap, hold, drag    left button held down (select text, drag things)
//   one finger long press     right click
//   two finger tap            right click
//   two finger drag           scroll
//   pinch                     zoom the picture; the view follows the cursor
//
// It runs before the React app, listens on window in the capture phase and
// stops touches on the picture from reaching the client's own touch handler. It
// then sends ordinary synthetic mouse and wheel events to the client's input
// layer (a transparent <textarea> over the <video>), so the client's own
// coordinate maths and protocol do the rest. "Touch" mode in the toolbar hands
// touches back to the stock behaviour.
//
// The client marks no element of its own for this, so the hooks are its test
// ids ([data-testid=player], [data-testid=player-overlay]) and the one textarea
// inside the player. A pod logs "attach" once they are found, and "no-player"
// if a neko upgrade moved them (see the input-helper container's log).
//
// Keyboard: an iPhone opens its keyboard only when an input is focused during
// the user's own tap. So whenever the pointer comes to rest, the client asks the
// pod's input helper (input_helper.py, /_input/) whether the remote element
// under it takes text, and keeps a list of where every text field is for taps
// that come before that answer; a tap on one focuses the client's textarea in
// the same touch, and the keyboard opens over the picture. When neither can
// tell, a "Keyboard" button appears once the remote page reports a focused
// text box.
//
// Screen: the remote screen takes the phone's shape (fitScreen), and a computer
// that opens the browser later puts the old size back (restoreScreen).
(() => {
  'use strict';

  // Settings from patch-www.sh, on this script's own tag (modules/kubernetes/
  // neko_web): the neko user name to sign in as, and whether the hostname
  // carries the password (<prefix>-<token>.<domain>, the proxy browsers).
  const CFG = (document.currentScript && document.currentScript.dataset) || {};
  const USER = CFG.user || 'admin';
  const LOGIN_KEY = 'neko-layer-login';

  // The token is neko's admin password; it also gates the input helper. It comes
  // from the hostname, the address (?pwd=), or the last sign-in on this device.
  function saved() {
    try { return JSON.parse(localStorage.getItem(LOGIN_KEY) || 'null') || {}; } catch (e) { return {}; }
  }
  function save(usr, pwd) {
    try { localStorage.setItem(LOGIN_KEY, JSON.stringify({ usr, pwd })); } catch (e) { /* private mode */ }
  }
  const here = new URL(location.href);
  const fromHost = CFG.hostToken === '1' ?
    (location.hostname.match(/^[a-z0-9]+-([0-9a-f]{16,})\./) || [])[1] || '' : '';
  const fromUrl = here.searchParams.get('pwd') || '';
  if (fromUrl && !fromHost) save(here.searchParams.get('usr') || USER, fromUrl);
  let TOKEN = fromHost || fromUrl || saved().pwd || '';

  // A password typed into neko's own sign-in form is kept the same way. The
  // client signs in with fetch POST /api/login {username, password}.
  if (!fromHost && window.fetch) {
    const f = window.fetch;
    window.fetch = function (input, init) {
      const p = f.apply(this, arguments);
      const url = typeof input === 'string' ? input : (input && input.url) || '';
      if (/\/api\/login$/.test(url) && init && init.body) {
        p.then((r) => {
          if (!r.ok) return;
          try {
            const b = JSON.parse(init.body);
            if (b.password) { save(b.username || USER, b.password); TOKEN = b.password; }
          } catch (e) { /* not JSON */ }
        }, () => {});
      }
      return p;
    };
  }

  // neko takes ?usr=&pwd= off the address once it has signed in. A tab opened
  // again after the browser restarted then holds a session the server no longer
  // knows and shows neko's sign-in form. Put the link back from the token; this
  // runs before the client reads the address.
  if (TOKEN && !here.searchParams.has('pwd')) {
    here.searchParams.set('usr', fromHost ? USER : saved().usr || USER);
    here.searchParams.set('pwd', TOKEN);
    history.replaceState(history.state, '', here);
  }

  function api(path, params) {
    if (!TOKEN) return Promise.resolve(null);
    const q = new URLSearchParams(Object.assign({ t: TOKEN }, params || {}));
    return fetch('/_input/' + path + '?' + q.toString(), { cache: 'no-store' })
      .then((r) => (r.ok ? r.json() : null)).catch(() => null);
  }
  // One line to the pod's log (Loki), for checking behaviour on real phones.
  // Events and counts only, never what is typed.
  function log(ev, extra) { api('log', Object.assign({ ev }, extra || {})); }

  // neko's REST API, with the session the client keeps after sign-in. The
  // answer, {} for an empty one, or null when the call failed.
  function neko(method, path, body) {
    const token = localStorage.getItem('neko_session');
    const headers = { 'Content-Type': 'application/json' };
    if (token) headers.Authorization = 'Bearer ' + token;
    return fetch('/api' + path, {
      method, headers, cache: 'no-store', body: body ? JSON.stringify(body) : undefined,
    }).then((r) => (r.ok ? r.text().then((t) => (t ? JSON.parse(t) : {})) : null)).catch(() => null);
  }
  // The remote screen size: reading needs any session, changing it an admin.
  function screenApi(size) { return neko(size ? 'POST' : 'GET', '/room/screen', size); }

  // On a computer: if the remote screen still has the shape a phone gave it,
  // put back the size the phone replaced (the pod's input helper keeps both).
  async function restoreScreen() {
    for (let i = 0; i < 60; i++) { // the client signs in within seconds
      const cur = await screenApi();
      if (cur && cur.width) {
        const s = await api('screen');
        if (!s || !s.phone) return;
        const prev = /^(\d+)x(\d+)@(\d+)$/.exec(s.prev || '');
        const phone = /^(\d+)x(\d+)/.exec(s.phone) || [0, 0, 0];
        // Xorg may round the size the phone asked for by a pixel or two.
        if (prev && Math.abs(cur.width - phone[1]) <= 16 && Math.abs(cur.height - phone[2]) <= 16) {
          const ok = await screenApi({ width: +prev[1], height: +prev[2], rate: +prev[3] });
          log('restore', { to: s.prev, ok: ok ? 1 : 0 });
        }
        api('screen', { clear: 1 });
        return;
      }
      await new Promise((r) => setTimeout(r, 2000));
    }
  }

  const isTouch = ('ontouchstart' in window || navigator.maxTouchPoints > 0) &&
    window.matchMedia('(pointer: coarse)').matches;
  if (!isTouch) { restoreScreen(); return; }

  // The picture's connection, for checking delay on real phone networks: one
  // `rtc` event every 20 s while it plays (round trip, jitter buffer, frame
  // rate, bitrate, losses and the path: relay, srflx or host).
  const pcs = [];
  if (window.RTCPeerConnection) {
    const P = window.RTCPeerConnection;
    window.RTCPeerConnection = class extends P {
      constructor(...a) { super(...a); pcs.push(this); }
    };
  }
  let rtcPrev = null;
  setInterval(async () => {
    const pc = pcs.find((p) => p.connectionState === 'connected');
    if (!pc || document.hidden) return;
    let v = null, pair = null;
    const kinds = {};
    (await pc.getStats()).forEach((x) => {
      if (x.type === 'inbound-rtp' && x.kind === 'video') v = x;
      if (x.type === 'candidate-pair' && x.nominated && x.state === 'succeeded') pair = x;
      if (x.type === 'local-candidate' || x.type === 'remote-candidate') kinds[x.id] = x.candidateType;
    });
    if (!v) return;
    const d = (k) => (rtcPrev ? (v[k] || 0) - (rtcPrev[k] || 0) : 0);
    const shown = d('jitterBufferEmittedCount');
    log('rtc', {
      rtt: pair ? Math.round(1000 * (pair.currentRoundTripTime || 0)) : '',
      jb: shown ? Math.round(1000 * d('jitterBufferDelay') / shown) : '',
      fps: v.framesPerSecond || '', w: v.frameWidth, h: v.frameHeight,
      kbps: rtcPrev ? Math.round(8 * d('bytesReceived') / (v.timestamp - rtcPrev.timestamp)) : '',
      lost: d('packetsLost'), nack: d('nackCount'), freeze: d('freezeCount'), drop: d('framesDropped'),
      path: pair ? kinds[pair.localCandidateId] + '/' + kinds[pair.remoteCandidateId] : '',
    });
    rtcPrev = v;
  }, 20000);

  const TAP_MS = 280;            // a touch shorter than this, that did not move, is a tap
  const SLOP_PX = 9;             // finger travel before a touch counts as movement
  const LONG_PRESS_MS = 550;     // a still finger held this long is a right click
  const DOUBLE_TAP_MS = 320;     // second touch this soon after a tap may start a drag
  const DOUBLE_TAP_PX = 45;
  const PINCH_PX = 28;           // change in finger distance before two fingers mean zoom
  const SCROLL_PX = 10;          // centroid travel before two fingers mean scroll
  const WHEEL_FLUSH_MS = 40;
  const WHEEL_STEP_PX = 120;     // remote pixels one wheel step scrolls (measured in Chromium)
  const WHEEL_EVENT_PX = 60;     // the client sends one step per wheel event of 53 px or more
  const MAX_ZOOM = 4;
  const EDGE_PX = 36;            // when zoomed, keep the cursor this far inside the view
  const HIT_DELAY_MS = 90;       // pointer at rest this long: ask whether it is over a text box
  const FIELDS_MS = 1000;        // while in use, refresh where the remote text fields are
  const SCREEN_SCALE = 1.5;      // remote pixels per phone point (fitScreen)

  const BRAVE = /Brave/.test(navigator.userAgent) || !!navigator.brave;

  const MODE_KEY = 'proxy-touch-mode';
  let mode = localStorage.getItem(MODE_KEY) === 'touch' ? 'touch' : 'trackpad';
  let nekoUi = false;

  const cursor = { x: 0.5, y: 0.5 };     // remote position, 0..1 of the picture
  const zoom = { s: 1, tx: 0, ty: 0 };   // transform on the box (container)
  let kbdView = false;                    // the keyboard covers part of the picture
  let overlay = null;                     // the client's input <textarea> over the video
  let container = null;                   // its box: video + input layer, letterboxed

  // ---------------------------------------------------------------- geometry
  function rect() { return overlay.getBoundingClientRect(); }

  // Untransformed box of the picture, in client pixels.
  function baseBox() {
    const r = rect();
    const w = r.width / zoom.s, h = r.height / zoom.s;
    return { left: r.left - zoom.tx, top: r.top - zoom.ty, w, h };
  }

  function cursorClient() {
    const r = rect();
    return { x: r.left + cursor.x * r.width, y: r.top + cursor.y * r.height };
  }

  function applyZoom() {
    if (!container) return;
    container.style.transformOrigin = '0 0';
    container.style.transform = zoom.s === 1 && !zoom.tx && !zoom.ty ? '' :
      'translate(' + zoom.tx + 'px,' + zoom.ty + 'px) scale(' + zoom.s + ')';
    drawCursor();
  }

  function clampZoom() {
    if (!overlay) return; // a resize can come before the picture is found
    const b = baseBox();
    zoom.s = Math.min(MAX_ZOOM, Math.max(1, zoom.s));
    // The picture may move up or left until its far edge meets the edge of the
    // visible area, which lies further in while the keyboard is up. Unzoomed,
    // it only slides up, to keep the pointer above the keyboard.
    const s = screenBox();
    zoom.tx = Math.min(0, Math.max(Math.min(b.w * (1 - zoom.s), s.right - b.left - b.w * zoom.s), zoom.tx));
    zoom.ty = Math.min(0, Math.max(Math.min(b.h * (1 - zoom.s), s.bottom - b.top - b.h * zoom.s), zoom.ty));
    if (zoom.s === 1) { zoom.tx = 0; if (!kbdView) zoom.ty = 0; }
  }

  // The part of the page the user can see: smaller than the window while the
  // on-screen keyboard is up.
  function screenBox() {
    const vv = window.visualViewport;
    if (!vv) return { left: 0, top: 0, right: window.innerWidth, bottom: window.innerHeight };
    return { left: vv.offsetLeft, top: vv.offsetTop,
             right: vv.offsetLeft + vv.width, bottom: vv.offsetTop + vv.height };
  }

  // Visible part of the picture.
  function viewBox() {
    const b = baseBox(), s = screenBox();
    return { left: Math.max(b.left, s.left), top: Math.max(b.top, s.top),
             right: Math.min(b.left + b.w, s.right), bottom: Math.min(b.top + b.h, s.bottom) };
  }

  // When zoomed in, or while the keyboard is up, pan so the cursor never
  // leaves the visible part.
  function followCursor() {
    if (zoom.s === 1 && !kbdView) return;
    const view = viewBox();
    const c = cursorClient();
    if (c.x < view.left + EDGE_PX) zoom.tx += view.left + EDGE_PX - c.x;
    if (c.x > view.right - EDGE_PX) zoom.tx -= c.x - (view.right - EDGE_PX);
    if (c.y < view.top + EDGE_PX) zoom.ty += view.top + EDGE_PX - c.y;
    if (c.y > view.bottom - EDGE_PX) zoom.ty -= c.y - (view.bottom - EDGE_PX);
    clampZoom();
    applyZoom();
  }

  // After a pinch the cursor may sit outside the zoomed view: bring it to the
  // nearest visible point so the next tap does not click something unseen.
  function cursorIntoView() {
    if (zoom.s === 1) return;
    const r = rect();
    const v = viewBox();
    const left = v.left + EDGE_PX, right = v.right - EDGE_PX;
    const top = v.top + EDGE_PX, bottom = v.bottom - EDGE_PX;
    const c = cursorClient();
    const x = Math.min(right, Math.max(left, c.x)), y = Math.min(bottom, Math.max(top, c.y));
    if (x === c.x && y === c.y) return;
    cursor.x = (x - r.left) / r.width;
    cursor.y = (y - r.top) / r.height;
    mouse('mousemove');
    drawCursor();
  }

  // ------------------------------------------------------------ remote input
  function mouse(type, button) {
    const c = cursorClient();
    overlay.dispatchEvent(new MouseEvent(type, {
      bubbles: true, cancelable: true, view: window,
      clientX: c.x, clientY: c.y, screenX: c.x, screenY: c.y,
      button: button || 0, buttons: type === 'mousedown' ? (button === 2 ? 2 : 1) : 0,
    }));
  }

  function click(button) {
    mouse('mousemove');
    mouse('mousedown', button);
    mouse('mouseup', button);
  }

  // The client sends one remote scroll step per wheel event (of WHEEL_EVENT_PX
  // or more), and one step scrolls the remote page by about WHEEL_STEP_PX.
  // Convert finger travel into steps so the page follows the fingers, carrying
  // the remainder forward.
  let wheelAcc = { x: 0, y: 0 }, wheelTimer = null;
  function wheel(dx, dy) {
    const video = container.querySelector('video');
    const remotePerPx = ((video && video.videoWidth) || 1920) / rect().width;
    wheelAcc.x += dx * remotePerPx / WHEEL_STEP_PX;
    wheelAcc.y += dy * remotePerPx / WHEEL_STEP_PX;
    if (wheelTimer) return;
    const flush = () => {
      const sx = Math.trunc(wheelAcc.x), sy = Math.trunc(wheelAcc.y);
      if (!sx && !sy) { wheelTimer = null; return; }
      const c = cursorClient();
      const n = Math.min(4, Math.max(Math.abs(sx), Math.abs(sy)));
      for (let i = 0; i < n; i++) {
        overlay.dispatchEvent(new WheelEvent('wheel', {
          bubbles: true, cancelable: true, view: window, deltaMode: 0,
          deltaX: i < Math.abs(sx) ? Math.sign(sx) * WHEEL_EVENT_PX : 0,
          deltaY: i < Math.abs(sy) ? Math.sign(sy) * WHEEL_EVENT_PX : 0,
          clientX: c.x, clientY: c.y,
        }));
      }
      wheelAcc.x -= Math.sign(sx) * Math.min(n, Math.abs(sx));
      wheelAcc.y -= Math.sign(sy) * Math.min(n, Math.abs(sy));
      wheelTimer = setTimeout(flush, WHEEL_FLUSH_MS);
    };
    flush();
  }

  // Pointer acceleration: slow strokes are precise, fast flicks cross the screen.
  function gain(dist, ms) {
    const v = dist / Math.max(ms, 1); // px per ms
    return 1 + Math.min(2.2, Math.max(0, v - 0.15) * 2.4);
  }

  function moveBy(dx, dy, ms) {
    const r = rect();
    const g = gain(Math.hypot(dx, dy), ms);
    cursor.x = Math.min(1, Math.max(0, cursor.x + dx * g / r.width));
    cursor.y = Math.min(1, Math.max(0, cursor.y + dy * g / r.height));
    followCursor();
    mouse('mousemove');
    drawCursor();
    scheduleHit();
  }

  // ----------------------------------------------------------- gesture state
  // phase: idle | one | move | drag | two | scroll | pinch | done
  let g = { phase: 'idle' };
  let lastTap = { t: 0, x: 0, y: 0 };
  let longTimer = null;

  function centroid(ts) {
    return { x: (ts[0].clientX + ts[1].clientX) / 2, y: (ts[0].clientY + ts[1].clientY) / 2 };
  }
  function spread(ts) {
    return Math.hypot(ts[0].clientX - ts[1].clientX, ts[0].clientY - ts[1].clientY);
  }
  function cancelLong() { if (longTimer) { clearTimeout(longTimer); longTimer = null; } }

  function onStart(e) {
    ensureHost();
    lastTouch = performance.now();
    const ts = e.touches;
    if (ts.length === 1) {
      const t = ts[0], now = performance.now();
      const nearLast = now - lastTap.t < DOUBLE_TAP_MS &&
        Math.hypot(t.clientX - lastTap.x, t.clientY - lastTap.y) < DOUBLE_TAP_PX;
      g = { phase: 'one', start: now, x0: t.clientX, y0: t.clientY,
            x: t.clientX, y: t.clientY, t: now, armedDrag: nearLast };
      cancelLong();
      longTimer = setTimeout(() => {
        if (g.phase === 'one' && !g.armedDrag) { click(2); g.phase = 'done'; }
      }, LONG_PRESS_MS);
    } else if (ts.length === 2) {
      cancelLong();
      if (g.phase === 'drag') mouse('mouseup', 0);
      const c = centroid(ts);
      g = { phase: 'two', start: performance.now(), c0: c, c, d0: spread(ts),
            s0: zoom.s, tx0: zoom.tx, ty0: zoom.ty };
    } else {
      cancelLong();
      if (g.phase === 'drag') mouse('mouseup', 0);
      g = { phase: 'done' };
    }
  }

  function onMove(e) {
    const ts = e.touches;
    if (ts.length === 1 && ['one', 'move', 'drag'].includes(g.phase)) {
      const t = ts[0], now = performance.now();
      if (g.phase === 'one') {
        if (Math.hypot(t.clientX - g.x0, t.clientY - g.y0) < SLOP_PX) return;
        cancelLong();
        g.phase = g.armedDrag ? 'drag' : 'move';
        if (g.phase === 'drag') { mouse('mousemove'); mouse('mousedown', 0); }
      }
      moveBy(t.clientX - g.x, t.clientY - g.y, now - g.t);
      g.x = t.clientX; g.y = t.clientY; g.t = now;
    } else if (ts.length === 2 && ['two', 'scroll', 'pinch'].includes(g.phase)) {
      const c = centroid(ts), d = spread(ts);
      if (g.phase === 'two') {
        if (Math.abs(d - g.d0) > PINCH_PX) g.phase = 'pinch';
        else if (Math.hypot(c.x - g.c0.x, c.y - g.c0.y) > SCROLL_PX) g.phase = 'scroll';
        else return;
      }
      if (g.phase === 'scroll') {
        // Natural scrolling: fingers up, page content up.
        wheel(-(c.x - g.c.x), -(c.y - g.c.y));
      } else {
        // Keep the picture point that sat under the fingers' centre at the start
        // under their centre now, at the new scale.
        const b = { left: rect().left - zoom.tx, top: rect().top - zoom.ty };
        const px = (g.c0.x - b.left - g.tx0) / g.s0, py = (g.c0.y - b.top - g.ty0) / g.s0;
        zoom.s = Math.min(MAX_ZOOM, Math.max(1, g.s0 * d / g.d0));
        zoom.tx = c.x - b.left - zoom.s * px;
        zoom.ty = c.y - b.top - zoom.s * py;
        clampZoom();
        applyZoom();
      }
      g.c = c;
    }
  }

  function onEnd(e) {
    if (e.touches.length > 0) return; // wait until every finger is up
    cancelLong();
    const now = performance.now();
    if (g.phase === 'one' && now - g.start < LONG_PRESS_MS) {
      click(0);
      afterTap();
      lastTap = g.armedDrag ? { t: 0, x: 0, y: 0 } : { t: now, x: g.x0, y: g.y0 };
    } else if (g.phase === 'drag') {
      mouse('mouseup', 0);
      scheduleHit();
    } else if (g.phase === 'two' && now - g.start < TAP_MS * 1.5) {
      click(2);
    } else if (g.phase === 'scroll') {
      wheelAcc = { x: 0, y: 0 };
      scheduleHit(300);
      setTimeout(loadFields, 300);
    } else if (g.phase === 'pinch') {
      cursorIntoView();
      render(); // shows the Fit button once zoomed in
    }
    g = { phase: 'idle' };
  }

  // The whole picture area is the trackpad, letterbox bars included.
  function owns(target) {
    if (mode !== 'trackpad' || !overlay || !container) return false;
    const player = overlay.closest('[data-testid="player"]');
    if (!(target instanceof Element) || !player || !player.contains(target)) return false;
    // The client's "tap to play" and "tap to unmute" buttons must still get taps.
    return !target.closest('[data-testid="player-overlay"]');
  }

  function handler(fn) {
    return (e) => {
      if (!owns(e.target)) return;
      e.preventDefault();
      e.stopPropagation();
      fn(e);
    };
  }

  window.addEventListener('touchstart', handler(onStart), { capture: true, passive: false });
  window.addEventListener('touchmove', handler(onMove), { capture: true, passive: false });
  window.addEventListener('touchend', handler(onEnd), { capture: true, passive: false });
  window.addEventListener('touchcancel', handler(onEnd), { capture: true, passive: false });
  // Safari's own pinch-zoom of the page fights the picture zoom.
  document.addEventListener('gesturestart', (e) => { if (owns(e.target)) e.preventDefault(); });

  // ----------------------------------------------------------------- keyboard
  // Remote screen pixels under the pointer, as neko maps the input layer: the
  // layer's box against the screen size the server reports (not the decoded
  // video's size, which can differ, see pictureBox).
  function remotePoint() {
    const s = remoteSize();
    return { x: Math.round(cursor.x * s.width), y: Math.round(cursor.y * s.height), ok: s.width > 0 };
  }

  // Whether the remote element under the resting pointer takes text.
  let hit = { x: -1, y: -1, editable: null, where: null, at: 0 };
  let hitSeq = 0, hitTimer = null;
  function scheduleHit(delay) {
    clearTimeout(hitTimer);
    hitTimer = setTimeout(async () => {
      const p = remotePoint();
      if (!p.ok) return;
      const seq = ++hitSeq;
      const r = await api('hit', { x: p.x, y: p.y });
      if (seq === hitSeq) hit = { x: p.x, y: p.y, editable: r ? r.editable : null, where: r && r.where, at: performance.now() };
    }, delay == null ? HIT_DELAY_MS : delay);
  }

  // Why the keyboard is up: false (the Keyboard button, stays until closed),
  // 'page' (a text box in the page; closes when it loses focus) or 'omnibox'
  // (Chromium's address bar, whose focus the page cannot report; closes on
  // Enter or on the next tap elsewhere).
  let kbdAuto = false;
  function keyboardUp() { return !!overlay && document.activeElement === overlay; }
  function openKeyboard(auto) {
    if (!overlay) return;
    kbdAuto = auto;
    overlay.focus({ preventScroll: true });
    hideChip();
  }
  function closeKeyboard() { if (keyboardUp()) overlay.blur(); }

  // Where the remote text fields are, as screen rectangles [x, y, w, h, where].
  // The answer for the exact point (hit) needs the pointer to rest and a round
  // trip; a tap that comes sooner is decided from this list, kept fresh while
  // the phone is in use. A field it gets wrong costs a keyboard that closes
  // again once the page reports what has focus.
  let fields = { at: 0, list: [] };
  let fieldsBusy = false, lastTouch = 0;
  let tapMissed = false; // the last tap opened no keyboard (for the kbd-miss log)
  async function loadFields() {
    if (fieldsBusy || !overlay || mode !== 'trackpad' || document.hidden) return;
    fieldsBusy = true;
    const r = await api('fields');
    fieldsBusy = false;
    if (r && r.fields) fields = { at: performance.now(), list: r.fields };
  }
  setInterval(() => { if (performance.now() - lastTouch < 30000) loadFields(); }, FIELDS_MS);
  function fieldAt(p) {
    if (performance.now() - fields.at > 3 * FIELDS_MS) return null;
    return fields.list.find((f) => p.x >= f[0] && p.x <= f[0] + f[2] && p.y >= f[1] && p.y <= f[1] + f[3]) || null;
  }

  // Runs inside the tap's touchend, after the click went out: the one moment an
  // iPhone lets a page open the keyboard.
  function afterTap() {
    const p = remotePoint();
    // The fresher of the two answers that covers this point decides.
    const exact = hit.x === p.x && hit.y === p.y && hit.editable !== null && hit.at >= fields.at;
    const f = exact ? null : fieldAt(p);
    tapMissed = !(exact ? hit.editable === true : !!f);
    if (!tapMissed) {
      const where = exact ? hit.where : f[4];
      openKeyboard(where === 'omnibox' ? 'omnibox' : 'page');
      log('kbd', { how: 'tap', via: exact ? 'hit' : 'map', where: where || '', up: keyboardUp() ? 1 : 0 });
    } else if (kbdAuto === 'omnibox') {
      kbdAuto = 'page'; // tapped away from the address bar: follow the page again
    }
    setTimeout(checkFocus, 350);
    setTimeout(checkFocus, 1000);
    setTimeout(loadFields, 500);
    scheduleHit(400); // the page may change under the pointer
  }

  async function checkFocus() {
    const r = await api('focus');
    if (!r) return;
    if (r.editable === true && !keyboardUp()) {
      showChip();
      // A tap on a text field that the field list did not cover.
      if (tapMissed) log('kbd-miss', { fields: fields.list.length, age: Math.round(performance.now() - fields.at) });
      tapMissed = false;
    }
    if (r.editable === false) {
      hideChip();
      if (keyboardUp() && kbdAuto === 'page') closeKeyboard();
    }
  }
  // While the keyboard is up, close it once the remote text box loses focus
  // (a form sent, a page changed).
  setInterval(() => { if (keyboardUp() && kbdAuto === 'page') checkFocus(); }, 1500);

  // Fallback when the pointer had not settled before the tap: the remote page
  // reports a focused text box, and one more tap opens the keyboard.
  const chip = document.createElement('button');
  chip.type = 'button';
  chip.className = 'tp-chip';
  chip.textContent = 'Keyboard';
  let chipTimer = null;
  function showChip() {
    chip.classList.add('tp-show');
    clearTimeout(chipTimer);
    chipTimer = setTimeout(hideChip, 8000);
  }
  function hideChip() { chip.classList.remove('tp-show'); }
  chip.addEventListener('click', () => {
    openKeyboard('page');
    log('kbd', { how: 'chip', up: keyboardUp() ? 1 : 0 });
  });

  // While the keyboard is up the page keeps its size. iOS otherwise shrinks
  // the pinned page into the space above the keyboard, which in landscape left
  // a thumbnail of the picture (html.tp-kbd in touchpad.css).
  let frozenH = 0;
  function freeze(on) {
    const root = document.documentElement;
    if (on && !frozenH) {
      frozenH = window.innerHeight;
      root.style.setProperty('--tp-frozen-h', frozenH + 'px');
    }
    if (!on) frozenH = 0;
    root.classList.toggle('tp-kbd', on);
  }

  // The keyboard lies over the picture, which keeps its size. Only when the
  // pointer would sit under the keyboard does the picture slide up, just far
  // enough to keep it in view; it slides back when the keyboard closes.
  let savedZoom = null;
  function onViewport() {
    if (!overlay) return;
    const vv = window.visualViewport;
    const kbd = !!vv && keyboardUp() && vv.height < (frozenH || window.innerHeight) * 0.8;
    if (kbd && !savedZoom) {
      savedZoom = { s: zoom.s, tx: zoom.tx, ty: zoom.ty };
      kbdView = true;
      log('kbd-view', { vh: vv.height, ih: window.innerHeight, frozen: frozenH, w: window.innerWidth });
      clampZoom();
      applyZoom();
      followCursor();
    } else if (!kbd && savedZoom) {
      kbdView = false;
      Object.assign(zoom, savedZoom);
      savedZoom = null;
      clampZoom();
      applyZoom();
    }
  }

  // ------------------------------------------------------------------ pointer
  // The phone draws the remote pointer itself, at its own idea of where the
  // pointer is (the same spot clicks go to), so it moves with the finger; the
  // video leaves it out (show-pointer=false in the broker's capture pipeline).
  // The picture is the remote one: neko's client sets the remote cursor image
  // as the CSS cursor of its input layer for whoever is in control, which a
  // touch screen never shows, so it is read from there. An arrow stands in
  // until the first one arrives.
  const ARROW = 'data:image/svg+xml,' + encodeURIComponent(
    '<svg xmlns="http://www.w3.org/2000/svg" width="17" height="25" viewBox="0 0 17 25">' +
    '<path d="M1 1v20l5-5 3.5 7.5 3-1.4L9 14.7h7z" fill="#fff" stroke="#000" stroke-width="1.2" stroke-linejoin="round"/></svg>');
  const pointer = document.createElement('img');
  pointer.className = 'tp-pointer';
  pointer.alt = '';
  let shape = { src: ARROW, x: 1, y: 1 };
  pointer.src = ARROW;
  pointer.addEventListener('load', () => drawCursor());
  function readShape() {
    const m = /url\(["']?(.+?)["']?\)\s+(\d+)\s+(\d+)/.exec(overlay ? overlay.style.cursor : '');
    if (!m || m[1] === shape.src) return;
    shape = { src: m[1], x: +m[2], y: +m[3] };
    pointer.src = shape.src;
  }
  // The remote screen size neko reports (fitScreen and the video's resize
  // events read it); the decoded video's size until then.
  let remoteScreen = null;
  function remoteSize() {
    if (remoteScreen) return remoteScreen;
    const v = container && container.querySelector('video');
    return { width: (v && v.videoWidth) || 0, height: (v && v.videoHeight) || 0 };
  }
  function readScreen() {
    return screenApi().then((c) => {
      if (c && c.width) remoteScreen = { width: c.width, height: c.height };
      drawCursor();
    });
  }

  // Where the picture is on the page (for the geo log): the decoded video
  // fitted into its element. neko sizes the player box, and the input layer
  // that maps touches to the remote screen, to the screen size the server
  // reports; the two agree while the decoded picture is that size.
  function pictureBox() {
    const v = container && container.querySelector('video');
    const r = v ? v.getBoundingClientRect() : rect();
    const vw = (v && v.videoWidth) || 0, vh = (v && v.videoHeight) || 0;
    if (!vw || !vh) { const s = remoteSize(); return { left: r.left, top: r.top, k: s.width ? r.width / s.width : 1 }; }
    const k = Math.min(r.width / vw, r.height / vh); // page pixels per remote pixel
    return { left: r.left + (r.width - vw * k) / 2, top: r.top + (r.height - vh * k) / 2, k };
  }

  // The pointer lives in the player box, next to the picture, in the box's
  // own pixels: it moves with the picture whatever the page around it does,
  // zoom included. Remote pixel (X, Y) is where the decoded picture, fitted
  // into the box, shows it.
  function drawCursor() {
    const v = container && container.querySelector('video');
    const s = remoteSize();
    const bw = container ? container.clientWidth : 0, bh = container ? container.clientHeight : 0;
    const vw = (v && v.videoWidth) || s.width, vh = (v && v.videoHeight) || s.height;
    if (!overlay || mode !== 'trackpad' || !document.documentElement.classList.contains('tp-ready') ||
        !bw || !bh || !vw || !vh) {
      pointer.style.display = 'none';
      return;
    }
    const k = Math.min(bw / vw, bh / vh); // box pixels per remote pixel
    const x = (bw - vw * k) / 2 + cursor.x * s.width * k, y = (bh - vh * k) / 2 + cursor.y * s.height * k;
    pointer.style.display = 'block';
    pointer.style.width = pointer.naturalWidth * k + 'px';
    pointer.style.transform = 'translate(' + (x - shape.x * k) + 'px,' + (y - shape.y * k) + 'px)';
  }

  // iPhone: the picture is copied into a canvas in the page, and the <video>
  // is hidden. iOS composites a <video> on a layer of its own, and on Viktor's
  // iPhone that layer sat about 31 points below the element: the pointer,
  // drawn by the page where the remote pointer was, pointed above what the
  // picture showed there (and the old ring sat above the video's own arrow).
  // A canvas is drawn where the page puts it. If no frame comes through (an
  // iOS that stops decoding a hidden video), the video is shown again.
  const IOS = /iPhone|iPad|iPod/.test(navigator.userAgent) ||
    (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
  let mirror = null; // { video, canvas, frames }
  function mirrorVideo(v) {
    if (!IOS || !v.requestVideoFrameCallback || (mirror && mirror.video === v)) return;
    if (mirror) { mirror.video.classList.remove('tp-mirrored'); mirror.canvas.remove(); }
    const c = document.createElement('canvas');
    c.className = 'tp-mirror';
    v.after(c);
    const g = c.getContext('2d', { alpha: false });
    const m = mirror = { video: v, canvas: c, frames: 0 };
    const paint = () => {
      if (mirror !== m) return;
      if (v.videoWidth) {
        if (c.width !== v.videoWidth || c.height !== v.videoHeight) { c.width = v.videoWidth; c.height = v.videoHeight; }
        g.drawImage(v, 0, 0, c.width, c.height);
        m.frames++;
      }
      v.requestVideoFrameCallback(paint);
    };
    v.requestVideoFrameCallback(paint);
    v.classList.add('tp-mirrored');
    let seen = 0, quiet = 0, said = false;
    const watch = setInterval(() => {
      if (mirror !== m) { clearInterval(watch); return; }
      if (v.paused || v.readyState < 2) return; // nothing to show yet
      quiet = m.frames === seen ? quiet + 1 : 0;
      seen = m.frames;
      if (m.frames && !said) { said = true; log('mirror', { ok: 1 }); }
      if (quiet >= 2) { // 6 s without a frame while the video plays
        clearInterval(watch);
        mirror = null;
        v.classList.remove('tp-mirrored');
        c.remove();
        log('mirror', { ok: 0, frames: m.frames });
      }
    }, 3000);
  }

  // Sizes as this phone sees them, to check the pointer against the picture
  // on a real device: decoded video, reported screen, input box, picture.
  function logGeo(why) {
    const v = container && container.querySelector('video');
    if (!v || !overlay) return;
    const r = rect(), d = pictureBox(), s = remoteSize(), q = v.getBoundingClientRect();
    const f = (a) => a.map((n) => Math.round(n * 10) / 10).join(',');
    log('geo', { why, video: v.videoWidth + 'x' + v.videoHeight, screen: s.width + 'x' + s.height,
                 box: f([r.left, r.top, r.width, r.height]), el: f([q.left, q.top, q.width, q.height]),
                 pic: f([d.left, d.top, v.videoWidth * d.k, v.videoHeight * d.k]), dpr: window.devicePixelRatio });
  }

  // ------------------------------------------------------------------ toolbar
  const bar = document.createElement('div');
  bar.className = 'tp-bar';
  bar.innerHTML =
    '<button type="button" class="tp-handle" aria-label="Show controls"></button>' +
    '<div class="tp-buttons">' +
    '<button type="button" data-act="keyboard">Keyboard</button>' +
    '<button type="button" data-act="mode"></button>' +
    '<button type="button" data-act="zoom">Fit</button>' +
    '<button type="button" data-act="fullscreen">Full screen</button>' +
    '<button type="button" data-act="ui"></button>' +
    '</div>';
  const toast = document.createElement('div');
  toast.className = 'tp-toast';

  let collapseTimer = null;
  function expand(open) {
    bar.classList.toggle('tp-open', open);
    clearTimeout(collapseTimer);
    if (open) collapseTimer = setTimeout(() => expand(false), 6000);
  }
  function say(text) {
    toast.textContent = text;
    toast.classList.add('tp-show');
    clearTimeout(say.t);
    say.t = setTimeout(() => toast.classList.remove('tp-show'), 5000);
  }
  function standalone() {
    return navigator.standalone === true ||
      window.matchMedia('(display-mode: standalone), (display-mode: fullscreen)').matches;
  }
  function render() {
    const root = document.documentElement;
    root.classList.toggle('tp-trackpad', mode === 'trackpad');
    root.classList.toggle('tp-neko-ui', nekoUi);
    bar.querySelector('[data-act=mode]').textContent = mode === 'trackpad' ? 'Trackpad' : 'Touch';
    bar.querySelector('[data-act=ui]').textContent = nekoUi ? 'Hide menus' : 'Menus';
    bar.querySelector('[data-act=zoom]').hidden = zoom.s === 1;
    bar.querySelector('[data-act=fullscreen]').hidden = standalone() || !!document.fullscreenElement;
    if (mode !== 'trackpad' && zoom.s !== 1) { zoom.s = 1; clampZoom(); applyZoom(); }
    drawCursor();
  }

  bar.addEventListener('click', (e) => {
    const b = e.target.closest('button');
    if (!b) return;
    if (b.classList.contains('tp-handle')) {
      expand(!bar.classList.contains('tp-open'));
      render();
      return;
    }
    expand(true);
    const act = b.dataset.act;
    if (act === 'keyboard' && overlay) {
      // Focusing the client's textarea inside this tap opens the on-screen
      // keyboard; the client already turns its key events into remote keys.
      if (keyboardUp()) closeKeyboard();
      else openKeyboard(false);
    } else if (act === 'mode') {
      mode = mode === 'trackpad' ? 'touch' : 'trackpad';
      localStorage.setItem(MODE_KEY, mode);
      say(mode === 'trackpad'
        ? 'Trackpad: drag anywhere to move the pointer, tap to click.'
        : 'Touch: the pointer goes where you tap.');
    } else if (act === 'zoom') {
      zoom.s = 1; clampZoom(); applyZoom();
    } else if (act === 'fullscreen') {
      if (SWIPE) {
        expand(false);
        if (barsShowing()) showHint();
        else say("Brave's bars are already hidden. A browser tab always keeps the clock and the address line; a Home Screen app hides them too.");
      } else {
        const el = document.documentElement;
        const req = el.requestFullscreen || el.webkitRequestFullscreen;
        if (req) Promise.resolve(req.call(el)).catch(() => {});
      }
    } else if (act === 'ui') {
      nekoUi = !nekoUi;
      scheduleFit();
    }
    render();
  });
  document.addEventListener('fullscreenchange', render);

  // -------------------------------------------------------------- full screen
  // A browser tab on an iPhone has no Fullscreen API, but Safari and Brave hide
  // their bars when a finger scrolls a long page down, and keep them hidden
  // while the page stays away from its top. So in such a tab the page is made
  // long, the app stays pinned in place (html.tp-scroll in touchpad.css), and
  // the page sits scrolled into its middle. Touches on the picture never scroll
  // it, so whenever the bars are up a "Swipe up for full screen" pill at the
  // bottom takes one native swipe; the Full screen button shows a larger hint.
  // Brave's rules (ios/brave-ios ToolbarVisibilityViewModel.swift and
  // BrowserViewController.swift): the content must be taller than the view
  // plus the bars, the finger must travel the bars' height, a drag that ends
  // within that height of the top or that starts near the bottom shows the
  // bars again, and so does every turn of the phone and a tap on the address.
  const SWIPE = !standalone() && !(document.fullscreenEnabled || document.webkitFullscreenEnabled);
  const hint = document.createElement('div');
  hint.className = 'tp-swipe';
  hint.innerHTML = '<div class="tp-swipe-card"><div class="tp-swipe-arrow"></div>' +
    '<b>Swipe up for full screen</b><span>Tap to skip</span></div>';
  const pill = document.createElement('div');
  pill.className = 'tp-pill';
  pill.innerHTML = '<span class="tp-pill-arrow"></span>Swipe up for full screen';
  let hintShown = false, barsOn = false;

  function toMiddle() {
    const h = window.innerHeight, max = document.documentElement.scrollHeight - h;
    if (window.scrollY < h || window.scrollY > max - 2 * h) window.scrollTo(0, Math.round(max / 2));
  }
  // The browser's bars are probably up when the page is clearly shorter than
  // the screen (iOS reports the screen in portrait, whatever the orientation).
  function barsShowing() {
    const s = window.screen;
    const full = window.innerWidth > window.innerHeight
      ? Math.min(s.width, s.height) : Math.max(s.width, s.height);
    return window.innerHeight < full * 0.9;
  }
  // The pill shows while the bars are up, except under the keyboard or the hint.
  function updateBars() {
    const on = SWIPE && !!overlay && !hintShown && !keyboardUp() && barsShowing();
    if (on && !barsOn) toMiddle(); // a swipe that starts near either end does nothing
    barsOn = on;
    document.documentElement.classList.toggle('tp-bars', on);
  }
  function showHint() {
    toMiddle();
    hintShown = true;
    hint.classList.add('tp-show');
    updateBars();
  }
  function hideHint() {
    if (!hintShown) return;
    hintShown = false;
    hint.classList.remove('tp-show');
    updateBars();
    if (mode === 'trackpad') {
      say('Drag anywhere to move the pointer. Tap to click, two fingers to scroll, pinch to zoom.');
    }
  }
  // A swipe on the hint or the pill scrolls the page natively; a tap must not
  // reach the picture under it as a click.
  function swipeZone(el, via, onTap) {
    let from = null;
    el.addEventListener('touchstart', () => { from = window.scrollY; }, { passive: true });
    el.addEventListener('touchend', (e) => {
      if (e.touches.length) return;
      const moved = from !== null && Math.abs(window.scrollY - from) > 40;
      from = null;
      if (!moved) {
        e.preventDefault();
        onTap();
        return;
      }
      const h0 = window.innerHeight;
      setTimeout(() => {
        if (via === 'hint') hideHint();
        log('swipe', { via, w: window.innerWidth, h0, h: window.innerHeight });
      }, 600);
    }, { passive: false });
  }
  swipeZone(hint, 'hint', hideHint);
  swipeZone(pill, 'pill', () => say('Swipe up on this button and Brave hides its bars.'));

  // ------------------------------------------------------------ remote screen
  // The remote screen takes the shape of the picture's area on the phone, at
  // SCREEN_SCALE remote pixels per phone point: the picture fills the screen in
  // either orientation and text is readable without zooming. It follows a turn
  // of the phone and Brave's bars, not the keyboard, and stops while neko's own
  // menus are open (they hold a resolution menu). The pod's input helper keeps
  // the size it replaced, and a computer puts that back (restoreScreen).
  let fitTimer = null, fitTries = 0;
  function scheduleFit(delay) {
    clearTimeout(fitTimer);
    fitTimer = setTimeout(fitScreen, delay == null ? 800 : delay);
  }
  async function fitScreen() {
    if (!overlay || nekoUi || keyboardUp() || document.hidden) return;
    const r = overlay.closest('[data-testid="player"]').getBoundingClientRect();
    if (r.width < 120 || r.height < 120) return;
    // Both sides a multiple of 16: H.264 codes 16-pixel blocks, so any other
    // size is sent padded with a crop instruction, and an iPhone showed such a
    // picture scaled against its input layer (the pointer drifted towards the
    // edges while lining up in the centre; Chrome crops it correctly).
    const w = Math.min(2560, Math.round(r.width * SCREEN_SCALE / 16) * 16);
    const h = Math.min(2560, Math.round(r.height * SCREEN_SCALE / 16) * 16);
    const cur = await screenApi();
    if (!cur || !cur.width) { // not signed in yet
      if (++fitTries < 40) scheduleFit(3000);
      return;
    }
    fitTries = 0;
    remoteScreen = { width: cur.width, height: cur.height };
    if (!me) ensureHost(true); // signed in now
    if (Math.abs(cur.width - w) <= 16 && Math.abs(cur.height - h) <= 16) return;
    // neko's rates are multiples of 5; a 29 is an earlier retry (below).
    const rate = Math.round((cur.rate || 30) / 5) * 5;
    // Xorg makes a new size with libxcvt, whose pixel clock rounds down, so
    // about one size in six comes out at 29 Hz, and neko refuses it at 30
    // ("unsupported screen rate 30": 1128x440, an iPhone in landscape). The
    // refused request has made the mode, so asking again at 29 Hz takes it.
    let set = 0;
    for (const r of [rate, rate - 1]) {
      if (await screenApi({ width: w, height: h, rate: r })) { set = r; break; }
    }
    if (set) api('screen', { set: w + 'x' + h, prev: cur.width + 'x' + cur.height + '@' + rate });
    await readScreen(); // the size it took, which neko may round
    log('fit', { size: w + 'x' + h, from: cur.width + 'x' + cur.height, rate: set,
                 vw: window.innerWidth, vh: window.innerHeight, o: String(window.orientation) });
  }

  // ------------------------------------------------------------------ control
  // neko sends pointer moves only from the session in control, and the stock
  // client takes control at its first click. Until then the remote pointer
  // ignored drags, and the first tap clicked away from where the phone had
  // moved it. So the phone takes control once it is signed in, and again when a
  // gesture starts after another session took it (checked at most every 10 s).
  let me = null, hostChecked = 0;
  async function ensureHost(force) {
    const now = performance.now();
    if (!force && now - hostChecked < 10000) return;
    hostChecked = now;
    if (!me) {
      const w = await neko('GET', '/whoami');
      me = w && w.id;
      if (!me) { hostChecked = 0; return; } // not signed in yet
    }
    const c = await neko('GET', '/room/control');
    if (!c || c.host_id === me) return;
    if (await neko('POST', '/room/control/take')) {
      log('host', { from: c.host_id ? 'other' : 'none' });
      // the moves made meanwhile were dropped: send the phone's position again
      setTimeout(() => { if (overlay && mode === 'trackpad') mouse('mousemove'); }, 300);
    }
  }

  // In landscape only the side with the Dynamic Island needs a margin; iOS
  // reports the same safe area on both sides. window.orientation 90 means the
  // phone's top, and the island, is on the left.
  function updateOrientation() {
    const root = document.documentElement, o = window.orientation;
    root.classList.toggle('tp-island-left', o === 90);
    root.classList.toggle('tp-island-right', o === -90);
  }

  // --------------------------------------------------------------------- boot
  let attached = false;
  function attach() {
    const o = document.querySelector('[data-testid="player"] textarea');
    const box = o && o.parentElement && o.parentElement.parentElement;
    if (!o || !box || (o === overlay && box === container)) return;
    overlay = o;
    container = box;
    document.documentElement.classList.add('tp-ready');
    new MutationObserver(() => { readShape(); drawCursor(); }).observe(o, { attributes: true, attributeFilter: ['style'] });
    readShape();
    // A plain keyboard: no capitals, corrections or suggestions to rewrite
    // what reaches the remote page.
    for (const [k, v] of [['autocapitalize', 'off'], ['autocorrect', 'off'], ['autocomplete', 'off'],
                          ['spellcheck', 'false'], ['inputmode', 'text']]) o.setAttribute(k, v);
    o.addEventListener('focus', () => { freeze(true); updateBars(); setTimeout(onViewport, 450); });
    o.addEventListener('blur', () => {
      kbdAuto = false;
      freeze(false);
      setTimeout(onViewport, 50);
      setTimeout(updateBars, 700);
    });
    // Enter in the address bar loads the page: put the keyboard away.
    o.addEventListener('keydown', (e) => {
      if (e.key === 'Enter' && kbdAuto === 'omnibox') setTimeout(closeKeyboard, 150);
    });
    container.append(pointer);
    const video = container.querySelector('video');
    if (video) {
      mirrorVideo(video);
      video.addEventListener('loadedmetadata', () => { scheduleHit(0); scheduleFit(300); });
      // A new remote screen size: send the phone's pointer position again.
      video.addEventListener('resize', () => {
        if (mode === 'trackpad' && video.videoWidth) mouse('mousemove');
        readScreen().then(() => setTimeout(() => logGeo('resize'), 1500));
        scheduleHit(0);
      });
    }
    scheduleHit(0);
    scheduleFit(300);
    setTimeout(() => ensureHost(true), 1500);
    setTimeout(() => logGeo('attach'), 6000);
    // The client re-letterboxes the picture when the stream starts or the
    // remote resolution changes, without a window resize: follow it.
    new ResizeObserver(() => { clampZoom(); applyZoom(); }).observe(o);
    render();
    if (!attached) {
      attached = true;
      log('attach', { swipe: SWIPE ? 1 : 0, bars: barsShowing() ? 1 : 0 });
      updateBars();
      if (mode === 'trackpad') say('Drag anywhere to move the pointer. Tap to click, two fingers to scroll, pinch to zoom.');
    }
  }

  function boot() {
    const root = document.documentElement;
    root.classList.add('tp-touch');
    root.classList.toggle('tp-standalone', standalone());
    root.classList.toggle('tp-scroll', SWIPE);
    // The long page has the same height in both orientations: a page that got
    // shorter on a turn would leave the view at its bottom, where a swipe does
    // nothing.
    root.style.setProperty('--tp-page-h', 8 * Math.max(screen.width, screen.height) + 'px');
    updateOrientation();
    document.body.append(bar, toast, chip, hint, pill);
    if (SWIPE) toMiddle();
    log('boot', { standalone: standalone() ? 1 : 0, brave: BRAVE ? 1 : 0, swipe: SWIPE ? 1 : 0,
                  w: window.innerWidth, h: window.innerHeight });
    render();
    new MutationObserver(attach).observe(document.body, { childList: true, subtree: true });
    attach();
    setTimeout(() => { if (!attached) log('no-player'); }, 30000);
    const redraw = () => { clampZoom(); applyZoom(); };
    let settle = null;
    const resized = () => {
      requestAnimationFrame(redraw);
      clearTimeout(settle);
      settle = setTimeout(() => { updateOrientation(); updateBars(); }, 350);
      scheduleFit();
    };
    window.addEventListener('resize', resized);
    window.addEventListener('orientationchange', () => setTimeout(resized, 300));
    // Back from another tab or app: a computer may have put its size back.
    document.addEventListener('visibilitychange', () => { if (!document.hidden) scheduleFit(300); });
    if (window.visualViewport) {
      window.visualViewport.addEventListener('resize', () => { onViewport(); redraw(); });
    }
  }

  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', boot);
  else boot();
})();
