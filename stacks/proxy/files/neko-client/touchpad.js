// Trackpad-style touch input for the stock neko client on phones and tablets.
//
// The stock client turns a touch into a mouse event AT the finger, so every tap
// teleports the remote cursor and dragging a finger holds the left button down.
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
// It runs before the Vue app, listens on window in the capture phase and stops
// touches on the picture from reaching the client's own touch handler. It then
// sends ordinary synthetic mouse and wheel events to the client's overlay
// element, so the client's own coordinate maths and protocol do the rest.
// "Touch" mode in the toolbar hands touches back to the stock behaviour.
//
// Keyboard: an iPhone opens its keyboard only when an input is focused during
// the user's own tap. So whenever the pointer comes to rest, the client asks the
// pod's input helper (input_helper.py, /_input/) whether the remote element
// under it takes text; a tap there then focuses the client's textarea in the
// same touch, and the keyboard opens. When the helper cannot tell in time, a
// "Keyboard" button appears once the remote page reports a focused text box.
(() => {
  'use strict';

  const isTouch = ('ontouchstart' in window || navigator.maxTouchPoints > 0) &&
    window.matchMedia('(pointer: coarse)').matches;
  if (!isTouch) return;

  const TAP_MS = 280;            // a touch shorter than this, that did not move, is a tap
  const SLOP_PX = 9;             // finger travel before a touch counts as movement
  const LONG_PRESS_MS = 550;     // a still finger held this long is a right click
  const DOUBLE_TAP_MS = 320;     // second touch this soon after a tap may start a drag
  const DOUBLE_TAP_PX = 45;
  const PINCH_PX = 28;           // change in finger distance before two fingers mean zoom
  const SCROLL_PX = 10;          // centroid travel before two fingers mean scroll
  const WHEEL_FLUSH_MS = 100;    // the client sends at most one wheel event per 100 ms
  const WHEEL_STEP_PX = 120;     // remote pixels one wheel step scrolls (measured in Chromium)
  const MAX_ZOOM = 4;
  const EDGE_PX = 36;            // when zoomed, keep the cursor this far inside the view
  const HIT_DELAY_MS = 90;       // pointer at rest this long: ask whether it is over a text box
  const KEYBOARD_ZOOM = 1.8;     // zoom while the keyboard covers the lower half

  // The hostname is proxy-<token>.<domain>; the token gates the input helper.
  const TOKEN = (location.hostname.match(/^proxy-([0-9a-f]{16,})\./) || [])[1] ||
    new URLSearchParams(location.search).get('pwd') || '';
  const IPHONE = /iPhone|iPod/.test(navigator.userAgent);
  const BRAVE = /Brave/.test(navigator.userAgent) || !!navigator.brave;

  const MODE_KEY = 'proxy-touch-mode';
  let mode = localStorage.getItem(MODE_KEY) === 'touch' ? 'touch' : 'trackpad';
  let nekoUi = false;

  const cursor = { x: 0.5, y: 0.5 };     // remote position, 0..1 of the picture
  const zoom = { s: 1, tx: 0, ty: 0 };   // transform on .player-container
  let overlay = null;                     // the client's <textarea class="overlay">
  let container = null;                   // .player-container: video + overlay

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
    container.style.transform = zoom.s === 1 ? '' :
      'translate(' + zoom.tx + 'px,' + zoom.ty + 'px) scale(' + zoom.s + ')';
  }

  function clampZoom() {
    const b = baseBox();
    zoom.s = Math.min(MAX_ZOOM, Math.max(1, zoom.s));
    // The picture may move up or left until its far edge meets the edge of the
    // visible area, which lies further in while the keyboard is up.
    const s = screenBox();
    zoom.tx = Math.min(0, Math.max(Math.min(b.w * (1 - zoom.s), s.right - b.left - b.w * zoom.s), zoom.tx));
    zoom.ty = Math.min(0, Math.max(Math.min(b.h * (1 - zoom.s), s.bottom - b.top - b.h * zoom.s), zoom.ty));
    if (zoom.s === 1) { zoom.tx = 0; zoom.ty = 0; }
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

  // When zoomed in, pan so the cursor never leaves the visible part.
  function followCursor() {
    if (zoom.s === 1) return;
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

  // The client forwards a wheel delta as whole scroll steps, and one step
  // scrolls the remote page by about WHEEL_STEP_PX. Convert finger travel into
  // steps so the page follows the fingers, carrying the remainder forward.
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
      overlay.dispatchEvent(new WheelEvent('wheel', {
        bubbles: true, cancelable: true, view: window, deltaMode: 0,
        deltaX: sx, deltaY: sy, clientX: c.x, clientY: c.y,
      }));
      wheelAcc.x -= sx; wheelAcc.y -= sy;
      wheelTimer = setTimeout(flush, WHEEL_FLUSH_MS + 5);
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
    const ts = e.touches;
    if (ts.length === 1) {
      const t = ts[0], now = performance.now();
      const nearLast = now - lastTap.t < DOUBLE_TAP_MS &&
        Math.hypot(t.clientX - lastTap.x, t.clientY - lastTap.y) < DOUBLE_TAP_PX;
      g = { phase: 'one', start: now, x0: t.clientX, y0: t.clientY,
            x: t.clientX, y: t.clientY, t: now, armedDrag: nearLast };
      cancelLong();
      longTimer = setTimeout(() => {
        if (g.phase === 'one' && !g.armedDrag) { click(2); g.phase = 'done'; pulse(); }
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
        drawCursor();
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
      pulse();
    } else if (g.phase === 'scroll') {
      wheelAcc = { x: 0, y: 0 };
      scheduleHit(300);
    } else if (g.phase === 'pinch') {
      cursorIntoView();
      render(); // shows the Fit button once zoomed in
    }
    g = { phase: 'idle' };
  }

  function owns(target) {
    if (mode !== 'trackpad' || !overlay || !container) return false;
    if (!(target instanceof Element) || !container.contains(target)) return false;
    // The client's "tap to play" and "tap to unmute" layers must still get taps.
    return !target.closest('.player-overlay');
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
  function api(path, params) {
    if (!TOKEN) return Promise.resolve(null);
    const q = new URLSearchParams(Object.assign({ t: TOKEN }, params || {}));
    return fetch('/_input/' + path + '?' + q.toString(), { cache: 'no-store' })
      .then((r) => (r.ok ? r.json() : null)).catch(() => null);
  }
  // One line to the pod's log (Loki), for checking behaviour on real phones.
  // Events and counts only, never what is typed.
  function log(ev, extra) { api('log', Object.assign({ ev }, extra || {})); }

  function remotePoint() {
    const v = container && container.querySelector('video');
    const w = (v && v.videoWidth) || 0, h = (v && v.videoHeight) || 0;
    return { x: Math.round(cursor.x * w), y: Math.round(cursor.y * h), ok: w > 0 };
  }

  // Whether the remote element under the resting pointer takes text.
  let hit = { x: -1, y: -1, editable: null, where: null };
  let hitSeq = 0, hitTimer = null;
  function scheduleHit(delay) {
    clearTimeout(hitTimer);
    hitTimer = setTimeout(async () => {
      const p = remotePoint();
      if (!p.ok) return;
      const seq = ++hitSeq;
      const r = await api('hit', { x: p.x, y: p.y });
      if (seq === hitSeq) hit = { x: p.x, y: p.y, editable: r ? r.editable : null, where: r && r.where };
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

  // Runs inside the tap's touchend, after the click went out: the one moment an
  // iPhone lets a page open the keyboard.
  function afterTap() {
    const p = remotePoint();
    if (hit.editable === true && hit.x === p.x && hit.y === p.y) {
      openKeyboard(hit.where === 'omnibox' ? 'omnibox' : 'page');
      log('kbd', { how: 'tap', where: hit.where || '', up: keyboardUp() ? 1 : 0 });
    } else if (kbdAuto === 'omnibox') {
      kbdAuto = 'page'; // tapped away from the address bar: follow the page again
    }
    setTimeout(checkFocus, 350);
    setTimeout(checkFocus, 1000);
    scheduleHit(400); // the page may change under the pointer
  }

  async function checkFocus() {
    const r = await api('focus');
    if (!r) return;
    if (r.editable === true && !keyboardUp()) showChip();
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

  // With the keyboard up, zoom in on the pointer and keep it in the part of
  // the screen the keyboard leaves free; put the view back when it closes.
  let savedZoom = null;
  function onViewport() {
    if (!overlay) return;
    const vv = window.visualViewport;
    const kbd = !!vv && keyboardUp() && vv.height < window.innerHeight * 0.8;
    if (kbd && !savedZoom) {
      savedZoom = { s: zoom.s, tx: zoom.tx, ty: zoom.ty };
      if (zoom.s < KEYBOARD_ZOOM) {
        const c = cursorClient(), b = baseBox(), s = screenBox();
        const px = (c.x - b.left - zoom.tx) / zoom.s, py = (c.y - b.top - zoom.ty) / zoom.s;
        zoom.s = KEYBOARD_ZOOM;
        zoom.tx = (s.left + s.right) / 2 - b.left - zoom.s * px;
        zoom.ty = (s.top + s.bottom) / 2 - b.top - zoom.s * py;
      }
      clampZoom();
      applyZoom();
      followCursor();
    } else if (!kbd && savedZoom) {
      Object.assign(zoom, savedZoom);
      savedZoom = null;
      clampZoom();
      applyZoom();
    }
    drawCursor();
  }

  // ------------------------------------------------------------------- cursor
  const ring = document.createElement('div');
  ring.className = 'tp-cursor';
  function drawCursor() {
    if (!overlay || mode !== 'trackpad' || !document.documentElement.classList.contains('tp-ready')) {
      ring.style.display = 'none';
      return;
    }
    const c = cursorClient();
    ring.style.display = 'block';
    ring.style.transform = 'translate(' + c.x + 'px,' + c.y + 'px)';
  }
  function pulse() {
    ring.classList.remove('tp-pulse');
    void ring.offsetWidth;
    ring.classList.add('tp-pulse');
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
    // The client sizes the picture on window resize only.
    window.dispatchEvent(new Event('resize'));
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
      const el = document.documentElement;
      const req = el.requestFullscreen || el.webkitRequestFullscreen;
      if (req && (document.fullscreenEnabled || document.webkitFullscreenEnabled)) {
        req.call(el).catch(() => {});
      } else {
        openSheet();
      }
    } else if (act === 'ui') {
      nekoUi = !nekoUi;
    }
    render();
  });
  document.addEventListener('fullscreenchange', render);

  // iPhone browsers give full screen only to Home Screen apps, so "Full screen"
  // explains the one-time step. The Home Screen app opens signed in
  // (patch-www.sh writes the start URL) with no browser bars, edge to edge.
  const sheet = document.createElement('div');
  sheet.className = 'tp-sheet';
  function openSheet() {
    const steps = BRAVE
      ? ['Tap <b>\u22EF</b> in Brave\'s toolbar, then <b>Share</b>.',
         'Choose <b>Add to Home Screen</b>, then <b>Add</b>.',
         'Open <b>Proxy</b> from your Home Screen and turn the phone sideways.']
      : ['Tap <b>Share</b> in Safari\'s toolbar.',
         'Choose <b>Add to Home Screen</b>, then <b>Add</b>.',
         'Open <b>Proxy</b> from your Home Screen and turn the phone sideways.'];
    sheet.innerHTML =
      '<div class="tp-sheet-card" role="dialog" aria-label="Full screen">' +
      '<div class="tp-sheet-grip"></div><h2>Full screen</h2>' +
      '<p>On iPhone, only Home Screen apps can use the whole screen. Add this browser once:</p>' +
      '<ol>' + steps.map((s) => '<li>' + s + '</li>').join('') + '</ol>' +
      '<p class="tp-note">It opens straight into your browser, already signed in, with no address bar.</p>' +
      '<button type="button" class="tp-sheet-ok">Done</button></div>';
    sheet.classList.add('tp-show');
    log('fullscreen-sheet');
  }
  sheet.addEventListener('click', (e) => {
    if (e.target === sheet || e.target.classList.contains('tp-sheet-ok')) sheet.classList.remove('tp-show');
  });

  // --------------------------------------------------------------------- boot
  function attach() {
    const o = document.querySelector('.player-container .overlay');
    if (o && o !== overlay) {
      overlay = o;
      container = o.closest('.player-container');
      document.documentElement.classList.add('tp-ready');
      // A plain keyboard: no capitals, corrections or suggestions to rewrite
      // what reaches the remote page.
      for (const [k, v] of [['autocapitalize', 'off'], ['autocorrect', 'off'], ['autocomplete', 'off'],
                            ['spellcheck', 'false'], ['inputmode', 'text']]) o.setAttribute(k, v);
      o.addEventListener('focus', () => setTimeout(onViewport, 450));
      o.addEventListener('blur', () => { kbdAuto = false; setTimeout(onViewport, 50); });
      // Enter in the address bar loads the page: put the keyboard away.
      o.addEventListener('keydown', (e) => {
        if (e.key === 'Enter' && kbdAuto === 'omnibox') setTimeout(closeKeyboard, 150);
      });
      const video = container.querySelector('video');
      if (video) video.addEventListener('loadedmetadata', () => scheduleHit(0));
      scheduleHit(0);
      // The client resizes the picture when the stream starts or the remote
      // resolution changes, without a window resize: follow it.
      new ResizeObserver(() => { clampZoom(); applyZoom(); drawCursor(); }).observe(o);
      render();
    }
  }

  function boot() {
    document.documentElement.classList.add('tp-touch');
    document.body.append(ring, bar, toast, chip, sheet);
    document.documentElement.classList.toggle('tp-standalone', standalone());
    log('boot', { standalone: standalone() ? 1 : 0, brave: BRAVE ? 1 : 0,
                  fs: (document.fullscreenEnabled || document.webkitFullscreenEnabled) ? 1 : 0,
                  w: window.innerWidth, h: window.innerHeight });
    render();
    new MutationObserver(attach).observe(document.body, { childList: true, subtree: true });
    attach();
    const redraw = () => { clampZoom(); applyZoom(); drawCursor(); };
    window.addEventListener('resize', () => requestAnimationFrame(redraw));
    window.addEventListener('orientationchange', () => setTimeout(redraw, 300));
    if (window.visualViewport) {
      window.visualViewport.addEventListener('resize', () => { onViewport(); redraw(); });
      window.visualViewport.addEventListener('scroll', drawCursor);
    }
    if (mode === 'trackpad') {
      say('Drag anywhere to move the pointer. Tap to click, two fingers to scroll, pinch to zoom.');
    }
    // Offer the Home Screen app once on an iPhone browser tab.
    if (IPHONE && !standalone() && !localStorage.getItem('proxy-fullscreen-offered')) {
      localStorage.setItem('proxy-fullscreen-offered', '1');
      setTimeout(openSheet, 4000);
    }
  }

  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', boot);
  else boot();
})();
