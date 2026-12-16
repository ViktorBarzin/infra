// homelab message — Instagram read path, the browser half. The CLI puts
// message_instagram_lib.js in front of this file and runs the result in the
// shared chrome-service session (`homelab browser run --shared-context`), so
// page/context/browser/log are in scope and the lib's functions are defined.
//
// READ ONLY. In the page this does three things and nothing else: open the
// inbox, open one thread, and press Play on a voice note whose audio the page
// did not load by itself. It never types, reacts, opens Instagram's own
// transcription (it asks for a Meta-sharing consent), opens a photo or
// touches settings. Messages come from the GraphQL answers the page gets
// anyway; voice-note audio and photos come from the page's own CDN responses.
// A photo the page did not load is fetched once from its signed CDN URL,
// outside the page; a CDN that answers 401/403/429 stops those fetches.
//
// Inputs (env): HOMELAB_MSG_TO (chat name), HOMELAB_MSG_LIMIT,
// HOMELAB_IG_OUT (a private directory for result.json and <fbid>.mp4),
// HOMELAB_IG_CACHED (comma-separated attachment ids already transcribed),
// HOMELAB_IG_THREAD_KEY (open this thread directly, skipping the inbox),
// HOMELAB_IG_PHOTOS_CACHED (comma-separated photo ids already saved).

const fs = await import('node:fs');
const nodePath = await import('node:path');

const TO = process.env.HOMELAB_MSG_TO || '';
const LIMIT = parseInt(process.env.HOMELAB_MSG_LIMIT || '20', 10);
const OUT = process.env.HOMELAB_IG_OUT || '';
const CACHED = new Set((process.env.HOMELAB_IG_CACHED || '').split(',').filter(Boolean));
const THREAD_KEY = process.env.HOMELAB_IG_THREAD_KEY || '';
const MAX_SCROLLS = 8;
const MAX_PLAYS = 10;
const PHOTOS_CACHED = new Set((process.env.HOMELAB_IG_PHOTOS_CACHED || '').split(',').filter(Boolean));
const MAX_PHOTO_FETCHES = 20;
const MAX_PHOTO_BODIES = 300;

if (!OUT) throw new Error('HOMELAB_IG_OUT not set');
if (!TO && !THREAD_KEY) throw new Error('read requires --to');

const sleep = (ms) => page.waitForTimeout(ms);
const pause = (a, b) => sleep(Math.round(a + Math.random() * (b - a)));

const state = newState();
const audioChunks = new Map(); // URL path -> [{start, total, buf}]
const audioDone = new Map(); // URL path -> Buffer
const photoBodies = new Map(); // URL path -> Buffer, the biggest seen
const pending = new Set();
let blocked = '';

async function onResponse(r) {
  const url = r.url();
  let u;
  try {
    u = new URL(url);
  } catch (_) {
    return;
  }
  const st = r.status();
  if (/(^|\.)instagram\.com$/.test(u.hostname) && (st === 401 || st === 403 || st === 429)) {
    if (!blocked) blocked = `HTTP ${st} from ${u.hostname}${u.pathname}`;
    return;
  }
  if (u.hostname === 'www.instagram.com' && /^\/(api\/graphql|graphql\/query)/.test(u.pathname)) {
    const text = await r.text().catch(() => '');
    if (text.includes('message_id') || text.includes('thread_key')) {
      for (const doc of parseGraphQLBody(text)) collect(state, doc);
    }
    return;
  }
  if (st === 200 && isImageResponse(url, r.headers()['content-type'])) {
    const key = u.pathname;
    if (!photoBodies.has(key) && photoBodies.size >= MAX_PHOTO_BODIES) return;
    const buf = await r.body().catch(() => null);
    if (buf && buf.length > (photoBodies.get(key) || { length: 0 }).length) photoBodies.set(key, buf);
    return;
  }
  if (/\.fbcdn\.net$/.test(u.hostname) && /\/audioclip-/.test(u.pathname)) {
    const key = u.pathname;
    if (audioDone.has(key)) return;
    const buf = await r.body().catch(() => null);
    if (!buf || !buf.length) return;
    const range = st === 200 ? { start: 0, total: buf.length } : parseContentRange(r.headers()['content-range']);
    if (!range) return;
    const list = audioChunks.get(key) || [];
    list.push({ start: range.start, total: range.total, buf });
    audioChunks.set(key, list);
    const whole = assembleChunks(list);
    if (whole) audioDone.set(key, whole);
  }
}

page.on('response', (r) => {
  const p = onResponse(r).catch(() => {});
  pending.add(p);
  p.finally(() => pending.delete(p));
});

function stopIfBlocked() {
  if (blocked) {
    throw new Error(`Instagram answered ${blocked}. Stopped at once; nothing was retried. Check the account in the Instagram app before running this again.`);
  }
}

// stopIfWall checks the URL always, and the page text only when asked: once a
// thread shows, its messages could quote any warning text.
async function stopIfWall(readText) {
  const text = readText ? await page.evaluate(() => (document.body ? document.body.innerText.slice(0, 5000) : '')).catch(() => '') : '';
  const why = wallReason(page.url(), text);
  if (why) throw new Error(`${why} (${page.url()}). Stopped; nothing was retried. Sort it out in noVNC at chrome.viktorbarzin.me or in the Instagram app.`);
}

async function open(url) {
  const resp = await page.goto(url, { waitUntil: 'domcontentloaded', timeout: 60000 });
  stopIfBlocked();
  await stopIfWall(false);
  if (resp && resp.status() >= 400) throw new Error(`Instagram answered HTTP ${resp.status()} for ${url}. Stopped; nothing was retried.`);
}

const threadList = page.locator('[aria-label="Thread list"]');

async function openFromInbox() {
  await open('https://www.instagram.com/direct/inbox/');
  try {
    await threadList.first().waitFor({ state: 'visible', timeout: 30000 });
  } catch (_) {
    await stopIfWall(true);
    throw new Error('the Instagram inbox did not load (no thread list after 30 s). Is instagram.com logged in in the shared browser?');
  }
  await pause(2500, 4500);
  stopIfBlocked();
  const row = threadList.locator(`span[title=${cssString(TO)} i]`).first();
  if ((await row.count()) === 0) {
    const titles = await threadList.locator('span[title]').evaluateAll((els) => [...new Set(els.map((e) => e.getAttribute('title')))]);
    throw new Error(`no chat named ${JSON.stringify(TO)} on the first page of the Instagram inbox. Chats shown: ${titles.join(' | ') || '(none)'}. Pass the name exactly as listed, or the thread id from https://www.instagram.com/direct/t/<id>/.`);
  }
  await row.click();
  await page.waitForURL(/\/direct\/t\//, { timeout: 15000 });
}

if (THREAD_KEY) {
  await open(`https://www.instagram.com/direct/t/${THREAD_KEY}/`);
} else {
  await openFromInbox();
}
const key = threadKeyFromURL(page.url());
if (!key) throw new Error('could not read the thread id from ' + page.url());

// The thread's messages arrive in the page's own GraphQL answers.
let thread = null;
for (let i = 0; i < 20 && !thread; i++) {
  await sleep(1000);
  stopIfBlocked();
  const t = state.threads.get(key);
  if (t && recentMessages(state, t, 1).length) thread = t;
}
if (!thread) {
  await stopIfWall(true);
  throw new Error(`opened ${page.url()} but saw no messages for it in 20 s`);
}
log(`instagram: opened "${thread.title}" (${key})`);
await pause(3000, 5000);

// Older messages load when the list is scrolled up. Scroll only as far as
// --limit needs, at a reading pace, and stop when nothing new arrives.
async function scrollUpOnce() {
  const box = await page.evaluate(() => {
    const art = document.querySelector('[role="main"] [role="article"]');
    for (let el = art; el; el = el.parentElement) {
      const s = getComputedStyle(el);
      if (/(auto|scroll)/.test(s.overflowY) && el.scrollHeight > el.clientHeight) {
        const r = el.getBoundingClientRect();
        return { x: r.left + r.width / 2, y: r.top + r.height / 3 };
      }
    }
    return null;
  });
  if (!box) return false;
  await page.mouse.move(box.x, box.y);
  for (let i = 0; i < 4; i++) {
    await page.mouse.wheel(0, -(500 + Math.random() * 400));
    await pause(400, 900);
  }
  return true;
}

let stale = 0;
for (let n = 0; n < MAX_SCROLLS && recentMessages(state, thread, 0).length < LIMIT && stale < 2; n++) {
  const before = recentMessages(state, thread, 0).length;
  if (!(await scrollUpOnce())) break;
  await pause(3500, 5500);
  stopIfBlocked();
  await stopIfWall(false);
  stale = recentMessages(state, thread, 0).length > before ? 0 : stale + 1;
}

await Promise.allSettled([...pending]);
let messages = recentMessages(state, thread, LIMIT);

// A voice note the page did not preload gets its Play button pressed. Its
// progress bar carries the exact length (aria-valuemax="117.802"), which
// tells same-length notes apart better than the m:ss timer; the timer is the
// fallback. The audio that arrives is matched to its message by URL, so a
// press on the wrong note costs a press, never a wrong transcript.
function voiceNotes(a) {
  const main = page.locator('[role="main"]');
  const exact = main.locator(`[role="article"]:has([role="slider"][aria-valuemax="${a.durationMs / 1000}"])`);
  const timer = page.getByRole('timer').filter({ hasText: new RegExp(`^${fmtDuration(a.durationMs)}$`) });
  return { exact, loose: main.getByRole('article').filter({ has: timer }) };
}

let plays = 0;
for (const a of neededAudio(messages, CACHED, new Set(audioDone.keys()))) {
  const { exact, loose } = voiceNotes(a);
  const notes = (await exact.count()) > 0 ? exact : loose;
  const count = await notes.count();
  for (let i = count - 1; i >= 0 && !audioDone.has(a.pathKey) && plays < MAX_PLAYS; i--) {
    const play = notes.nth(i).getByRole('button', { name: 'Play', exact: true });
    if ((await play.count()) === 0) continue;
    await pause(1500, 3000);
    await play.first().click({ timeout: 10000 });
    plays++;
    for (let w = 0; w < 15 && !audioDone.has(a.pathKey); w++) {
      await sleep(1000);
      stopIfBlocked();
    }
  }
}
await Promise.allSettled([...pending]);
stopIfBlocked();

const missing = [];
for (const m of messages) {
  for (const a of m.audio) {
    if (CACHED.has(a.fbid)) continue;
    const buf = audioDone.get(a.pathKey);
    if (buf) fs.writeFileSync(nodePath.join(OUT, `${a.fbid}.mp4`), buf, { mode: 0o600 });
    else missing.push(a.fbid);
  }
}
// Photos: what the page loaded first, by URL path; else one GET of the
// biggest URL, outside the page. Each body must look like an image by its
// bytes before it is saved.
const photoFile = new Map(); // id -> file name in OUT
const photoError = new Map(); // id -> why it was not saved
let photoFetches = 0;
let photoStop = '';
for (const p of neededPhotos(messages, PHOTOS_CACHED)) {
  let buf = null;
  for (const k of p.pathKeys) {
    const b = photoBodies.get(k);
    if (b && imageExt(b) && (!buf || b.length > buf.length)) buf = b;
  }
  if (!buf && photoStop) {
    photoError.set(p.fbid, `not fetched: ${photoStop}`);
    continue;
  }
  if (!buf && photoFetches >= MAX_PHOTO_FETCHES) {
    photoError.set(p.fbid, `not fetched: over ${MAX_PHOTO_FETCHES} photos to fetch in one run`);
    continue;
  }
  if (!buf) {
    photoFetches++;
    await pause(300, 900);
    const resp = await context.request.get(p.urls[0], { timeout: 30000, failOnStatusCode: false }).catch((e) => e);
    if (resp instanceof Error) {
      photoError.set(p.fbid, `fetch failed: ${resp.message.split('\n')[0]}`);
      continue;
    }
    const st = resp.status();
    if (st === 401 || st === 403 || st === 429) {
      photoStop = `the CDN answered HTTP ${st}; no more photos fetched this run`;
      photoError.set(p.fbid, photoStop);
      continue;
    }
    if (st !== 200) {
      photoError.set(p.fbid, `the CDN answered HTTP ${st}`);
      continue;
    }
    buf = await resp.body().catch(() => null);
  }
  const ext = buf && imageExt(buf);
  if (!ext) {
    photoError.set(p.fbid, 'the answer was not an image');
    continue;
  }
  const name = `${p.fbid}.${ext}`;
  fs.writeFileSync(nodePath.join(OUT, name), buf, { mode: 0o600 });
  photoFile.set(p.fbid, name);
}

// An image message with no image URL in the page's data: keep its content so
// the parser can be fixed without another live read.
const unparsedPhotos = messages
  .filter((m) => m.kind === 'photo' && !m.photos.length)
  .map((m) => ({ id: m.id, content: (state.messages.get(m.id) || {}).content || null }));

messages = messages.map((m) => ({
  ...m,
  audio: m.audio.map(({ fbid, durationMs }) => ({ fbid, durationMs })),
  photos: m.photos.map(({ fbid }) => ({ fbid, file: photoFile.get(fbid) || '', error: photoError.get(fbid) || '' })),
}));
fs.writeFileSync(
  nodePath.join(OUT, 'result.json'),
  JSON.stringify({ thread: { key: thread.key, title: thread.title }, messages, missingAudio: missing, plays, photoFetches, photoStop, unparsedPhotos }),
  { mode: 0o600 },
);
log(`instagram: ${messages.length} messages, ${plays} Play press(es), ${missing.length} voice note(s) without audio, ${photoFile.size} photo(s) saved (${photoFetches} fetched outside the page)`);
