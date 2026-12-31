// homelab message — WhatsApp Web automation (embedded in the Go CLI, run via the
// same chrome-service --shared-context path as `homelab browser run`). Inputs
// arrive via HOMELAB_MSG_* env vars; page/context/browser/log are in scope.
// Actions: send | read | contacts. Selectors verified against WhatsApp Web 2026.
// Design: docs/plans/2026-07-20-homelab-message-personal-messaging-design.md

const ACTION = process.env.HOMELAB_MSG_ACTION || '';
const TO = process.env.HOMELAB_MSG_TO || '';
const TEXT = process.env.HOMELAB_MSG_TEXT || '';
const SEARCH = process.env.HOMELAB_MSG_SEARCH || '';
const LIMIT = parseInt(process.env.HOMELAB_MSG_LIMIT || '20', 10);
const FILE = process.env.HOMELAB_MSG_FILE || ''; // send: absolute path, sent as a document

const SEL = {
  paneSide: '#pane-side',
  search: '[aria-label="Ask Meta AI or Search"]',
  composer: 'footer div[contenteditable="true"][role="textbox"]',
  attach: 'footer button[aria-label="Attach"]',
  caption: 'div[contenteditable="true"][role="textbox"][aria-label="Add a caption"]',
};

const sleep = (ms) => page.waitForTimeout(ms);
const rnd = (a, b) => a + Math.random() * (b - a);
const cssTitle = (t) => `span[title=${JSON.stringify(t)}]`;

// Human-like typing: per-character non-deterministic delay, longer at word and
// punctuation boundaries, with rare "thinking" pauses. Defends against
// client-side input-cadence fingerprinting (design safety-model §7). Real
// keyboard events are required anyway — the composer is a Lexical editor.
//
// A newline goes in as Shift+Enter: Enter alone sends, so typing a multi-line
// text (a delegation is one) would otherwise post every line as its own message.
async function typeHuman(s) {
  for (const ch of s) {
    if (ch === '\n') await page.keyboard.press('Shift+Enter');
    else await page.keyboard.type(ch);
    let d = rnd(55, 150);
    if (ch === ' ') d += rnd(40, 160);
    else if ('.,!?;:'.includes(ch)) d += rnd(120, 380);
    if (Math.random() < 0.03) d += rnd(300, 850); // occasional pause
    await sleep(Math.round(d));
  }
}

async function ensureLoggedIn() {
  await page.goto('https://web.whatsapp.com/', { waitUntil: 'domcontentloaded', timeout: 60000 });
  try {
    await page.locator(SEL.paneSide).first().waitFor({ state: 'visible', timeout: 60000 });
  } catch (e) {
    throw new Error('WhatsApp Web is not logged in (no chat list appeared). Log in via noVNC at chrome.viktorbarzin.me, then retry.');
  }
  await sleep(1200);
  await dismissPopups();
}

// dismissPopups clears the announcement dialogs WhatsApp shows after a re-link
// or an update ("What's new on WhatsApp Web" / Continue, "Start Dogfooding on
// Web" / Dismiss, "Manage your groups, invites and join requests" / Close).
// They cover the chat list, so every later click times out after 30s. There
// are two kinds: the older confirm-popup, and a role=dialog inside a
// data-wds-dialog-overlay that takes every click on the page (infra#318).
// Only a visible button with a harmless label is clicked, topmost dialog
// first. Escape closes a dialog that has no such button, or that a click did
// not close. getByRole saw no button in the newer dialogs on 2026-12-22, so a
// button's label is read from the DOM: its text or its aria-label.
async function dismissPopups() {
  const popups = page.locator('[data-testid="confirm-popup"], [data-wds-dialog-overlay="true"], [role="dialog"]');
  const visible = async (loc) => {
    const out = [];
    for (let i = (await loc.count()) - 1; i >= 0; i--) {
      if (await loc.nth(i).isVisible().catch(() => false)) out.push(loc.nth(i));
    }
    return out; // last in the DOM first: the topmost dialog, and a dialog before its overlay
  };
  // A button's harmless label, from its text or its aria-label; '' if neither is.
  const harmless = (b) => b.evaluate((e) => [e.innerText, e.getAttribute('aria-label')]
    .map((s) => (s || '').trim())
    .find((s) => /^(continue|dismiss|ok|got it|close|not now)$/i.test(s)) || '').catch(() => '');
  for (let round = 0; round < 6; round++) {
    const open = await visible(popups);
    if (open.length === 0) return;
    let btn = null;
    let text = '';
    for (const b of await visible(open[0].locator('button, [role="button"]'))) {
      text = await harmless(b);
      if (text) { btn = b; break; }
    }
    if (btn) {
      if (await btn.click({ timeout: 3000 }).then(() => true, () => false)) {
        await sleep(800);
        if ((await visible(popups)).length < open.length) {
          log(`dismissed a WhatsApp popup (${JSON.stringify(text)})`);
          continue;
        }
      }
    }
    await page.keyboard.press('Escape');
    log('pressed Escape on a WhatsApp popup');
    await sleep(800);
  }
  const left = await visible(popups);
  if (left.length) log(`a WhatsApp popup is still open: ${JSON.stringify((await left[0].innerText().catch(() => '')).slice(0, 120))}`);
}

// openExact opens the chat whose row title is `title`, ignoring case, and
// returns the title as WhatsApp shows it. A chat with no row in the list is
// looked up through search; a miss lists what search did find.
async function openExact(title) {
  const sel = (scope) => `${scope}div[role="row"]:has(span[title=${JSON.stringify(title)} i])`;
  let row = page.locator(sel(`${SEL.paneSide} `)).first();
  if (await row.count() === 0) {
    await page.locator(SEL.search).first().click();
    await sleep(400);
    await page.keyboard.type(title);
    await sleep(1800);
    row = page.locator(sel('')).first();
  }
  if (await row.count() === 0) {
    const seen = await page.evaluate(() => [...new Set([...document.querySelectorAll('div[role="row"]')]
      .map((r) => r.querySelector('span[title]')?.getAttribute('title')).filter(Boolean))].slice(0, 8));
    throw new Error('contact not found in WhatsApp: ' + title + (seen.length ? ` (search found: ${seen.join(', ')})` : ''));
  }
  const titles = await row.locator('span[title]').evaluateAll((els) => els.map((e) => e.getAttribute('title')));
  const opened = titles.find((t) => t.toLowerCase() === title.toLowerCase()) || title;
  await row.click();
  await sleep(2500);
  return opened;
}

// openFuzzy opens the best matching chat for a free-text query (read path) and
// returns the actual opened title.
async function openFuzzy(q) {
  let row = page.locator(`${SEL.paneSide} div[role="row"]:has(${cssTitle(q)})`).first();
  if (await row.count() === 0) {
    await page.locator(SEL.search).first().click();
    await sleep(400);
    await page.keyboard.type(q);
    await sleep(1800);
    row = page.locator('div[role="row"]:has(span[title])').first();
  }
  if (await row.count() === 0) throw new Error('no chat found for: ' + q);
  const opened = await row.locator('span[title]').first().getAttribute('title');
  await row.click();
  await sleep(2500);
  return opened;
}

// verifyRecipient guards against a wrong-recipient send: the open chat must match
// `title` via the composer's own aria-label ("Type a message to <name>") or, as a
// fallback, the conversation header text.
async function verifyRecipient(title) {
  const composer = page.locator(SEL.composer).first();
  await composer.waitFor({ state: 'visible', timeout: 15000 });
  const aria = (await composer.getAttribute('aria-label')) || '';
  if (aria.includes(title)) return composer;
  const header = await page.locator('header').first().innerText().catch(() => '');
  if (header.includes(title)) return composer;
  throw new Error(`recipient verification FAILED — opened chat is not ${JSON.stringify(title)} (composer aria=${JSON.stringify(aria)}). Not sending.`);
}

// The thread's message rows, by data-id, newest last.
const rowIds = () => page.evaluate(() => [...document.querySelectorAll('#main div[data-id]')].map((e) => e.getAttribute('data-id')));

// waitSent holds the tab open until WhatsApp marks every new outgoing row Sent,
// Delivered or Read. Closing the tab sooner (the runner does, as soon as this
// script returns) leaves the message stuck with a red "Something went wrong"
// badge, which is how sends were failing while the audit log said "sent".
async function waitSent(before) {
  const deadline = Date.now() + 90000;
  let state = 'no new message row appeared';
  while (Date.now() < deadline) {
    state = await page.evaluate((before) => {
      const seen = new Set(before);
      const labels = [...document.querySelectorAll('#main div[data-id]')]
        .filter((e) => !seen.has(e.getAttribute('data-id')))
        .map((e) => [...e.querySelectorAll('[aria-label]')].map((l) => l.getAttribute('aria-label').trim()))
        .filter((ls) => ls.includes('You:')); // outgoing only; a reply arriving meanwhile has no status
      if (labels.length === 0) return 'no new message row appeared';
      if (labels.some((ls) => ls.some((l) => l.startsWith('Something went wrong')))) return 'failed';
      if (labels.every((ls) => ls.some((l) => ['Sent', 'Delivered', 'Read'].includes(l)))) return 'ok';
      return 'still pending';
    }, before);
    if (state === 'ok' || state === 'failed') break;
    await sleep(1000);
  }
  if (state !== 'ok') {
    const why = state === 'failed' ? 'it shows "Something went wrong" in the chat' : state + ' after 90s';
    throw new Error(`WhatsApp did not send the message to ${JSON.stringify(TO)} (${why})`);
  }
}

const MIME = {
  pdf: 'application/pdf', epub: 'application/epub+zip', txt: 'text/plain', csv: 'text/csv',
  zip: 'application/zip', json: 'application/json', mobi: 'application/x-mobipocket-ebook',
  doc: 'application/msword', docx: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  xls: 'application/vnd.ms-excel', xlsx: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  jpg: 'image/jpeg', jpeg: 'image/jpeg', png: 'image/png', gif: 'image/gif', mp3: 'audio/mpeg', mp4: 'video/mp4',
};

// attachDocument opens Attach > Document in the verified chat and hands the
// file to WhatsApp's file chooser, then waits for the preview's caption box.
// The bytes go as a Playwright payload over the CDP connection: chrome-service
// runs in the cluster and cannot read a path on this machine (50 MB cap,
// checked by the CLI). Document keeps every file type as a file, where
// "Photos & videos" would recompress an image.
async function attachDocument() {
  const fs = process.getBuiltinModule('fs');
  const path = process.getBuiltinModule('path');
  const buffer = fs.readFileSync(FILE);
  const name = path.basename(FILE);
  const ext = path.extname(name).slice(1).toLowerCase();
  const attach = page.locator(SEL.attach).first();
  if (await attach.count() === 0) throw new Error('no Attach button in the WhatsApp chat footer; nothing sent');
  await attach.click();
  await sleep(rnd(500, 1100));
  const item = page.getByRole('menuitem', { name: 'Document', exact: true });
  const [chooser] = await Promise.all([
    page.waitForEvent('filechooser', { timeout: 10000 }),
    item.click({ timeout: 10000 }),
  ]).catch((e) => { throw new Error('could not open Attach > Document in WhatsApp (' + e.message.split('\n')[0] + '); nothing sent'); });
  await chooser.setFiles({ name, mimeType: MIME[ext] || 'application/octet-stream', buffer });
  const caption = page.locator(SEL.caption).first();
  await caption.waitFor({ state: 'visible', timeout: 30000 })
    .catch(() => { throw new Error('WhatsApp did not show the document preview for ' + name + '; nothing sent'); });
  log(`attached ${name} (${buffer.length} bytes)`);
  return caption;
}

async function doSend() {
  if (!TO) throw new Error('HOMELAB_MSG_TO empty');
  if (!TEXT) throw new Error('HOMELAB_MSG_TEXT empty');
  const title = await openExact(TO);
  const composer = await verifyRecipient(title);
  const before = await rowIds();
  // With a file the text goes in as the document's caption.
  const box = FILE ? await attachDocument() : composer;
  await box.click();
  await sleep(rnd(300, 800)); // pre-type pause
  await typeHuman(TEXT);
  await sleep(rnd(350, 1000)); // pre-send pause
  await page.keyboard.press('Enter');
  // Success signal: the composer clears once the message is committed; a
  // document's preview (and its caption box) closes.
  if (FILE) {
    await page.locator(SEL.caption).first().waitFor({ state: 'hidden', timeout: 15000 })
      .catch(() => { throw new Error('the WhatsApp document preview did not close after Enter; not sent'); });
  } else {
    await page.waitForFunction(() => {
      const c = document.querySelector('footer div[contenteditable="true"][role="textbox"]');
      return c && (c.innerText || '').replace(/​/g, '').trim() === '';
    }, null, { timeout: 12000 });
  }
  await waitSent(before);
  log(`sent to ${title} (${[...TEXT].length} chars${FILE ? ', file ' + FILE : ''})`);
  return { sent: true, to: title, chars: [...TEXT].length, ...(FILE ? { file: FILE } : {}) };
}

// waitThread holds the read until the opened chat's messages have rendered.
// Right after a page load WhatsApp Web runs a history sync ("Syncing messages,
// 25 of 502" chip in the thread, a "Syncing messages" toast): until it drains,
// the store holds no messages for the chat and the thread renders none, so a
// fixed sleep read 0 messages from every chat (infra#360). Done when the
// row count is non-zero, unchanged for two polls and no sync chip shows; a
// chat that stays row-less with no sync running for 10s is really empty. On
// timeout, rows that did render are returned with a warning; none is an error,
// never a silent "read 0".
async function waitThread(budgetMs = 75000) {
  const deadline = Date.now() + budgetMs;
  let last = -1, stable = 0, idleSince = 0, s = { rows: 0, syncing: false };
  while (Date.now() < deadline) {
    s = await page.evaluate(() => {
      const main = document.querySelector('#main');
      return {
        rows: main ? main.querySelectorAll('div[data-id]').length : 0,
        // The chip's text, not its presence: "Syncing older messages" (history
        // from the phone, can show for days) must not hold the read.
        syncing: !!main && /Syncing messages/i.test(main.innerText || ''),
      };
    });
    if (s.syncing) { stable = 0; idleSince = 0; }
    else if (s.rows > 0) {
      stable = s.rows === last ? stable + 1 : 0;
      if (stable >= 2) return s.rows;
    } else {
      idleSince = idleSince || Date.now();
      if (Date.now() - idleSince >= 10000) return 0;
    }
    last = s.rows;
    await sleep(1000);
  }
  if (s.rows > 0) {
    log(`WhatsApp was still syncing after ${budgetMs / 1000}s; the newest messages may be missing`);
    return s.rows;
  }
  throw new Error(`WhatsApp Web is still syncing messages and showed none in the chat after ${budgetMs / 1000}s; retry in a minute`);
}

async function doRead() {
  if (!TO) throw new Error('read requires --to');
  const opened = await openFuzzy(TO);
  await waitThread();
  // Which message is ours comes from WhatsApp's own store (msg.id.fromMe,
  // keyed by the row's data-id). It needs page.evaluate's third argument
  // false (main world, where window.require lives); if the store is not
  // reachable, the row's own signals below are used instead.
  const fromMe = await page.evaluate(() => {
    try {
      const C = window.require('WAWebCollections');
      const out = {};
      for (const chat of C.Chat.getModelsArray()) {
        for (const m of chat.msgs.getModelsArray()) out[m.id.id] = !!m.id.fromMe;
      }
      return out;
    } catch (e) {
      return {};
    }
  }, null, false).catch(() => ({}));
  // Every message row counts, not only rows with a span.copyable-text: a bot
  // contact such as Muse sends "rich_response" messages (text answers and
  // "Browser / Working" cards) that have no copyable-text span at all, and
  // filtering on it dropped every incoming message (infra#219). WhatsApp Web
  // has no .message-in/.message-out classes either. Direction, in order: the
  // store, the row's sender label ("You:" or "<name>:"), then geometry
  // (outgoing bubbles sit right of the column's midline).
  const msgs = await page.evaluate(([limit, fromMe]) => {
    const clean = (s) => (s || '').replace(/\s+/g, ' ').trim();
    const anchor = document.querySelector('#main') || document.querySelector('div[role="application"]') || document.body;
    const p = anchor.getBoundingClientRect();
    const mid = p.left + p.width / 2;
    const rows = [...anchor.querySelectorAll('div[data-id]')]
      .filter((e) => !e.parentElement.closest('div[data-id]')) // outermost rows only
      .map((e) => {
        const id = e.getAttribute('data-id') || '';
        const cp = e.querySelector('span.copyable-text');
        // A document prints as "[document] <file name>" and its caption: the
        // copyable-text span holds only the caption, and the row's own text
        // runs the type badge, size and time into the name.
        const dl = e.querySelector('[data-icon^="document-"]') && e.querySelector('[title^="Download "]');
        const doc = dl ? dl.getAttribute('title').replace(/^Download "(.*)"$/, '$1') : '';
        // The whole copyable-text span: its first selectable-text child holds
        // only the first item of a "- " list.
        const body = doc ? (cp ? clean(cp.innerText) : '') : clean((cp || e).innerText);
        const text = (doc ? `[document] ${doc}${body ? ' ' + body : ''}` : body).slice(0, 1500);
        let dir = null;
        const key = id.includes('_') ? id.split('_')[2] || id : id;
        if (key in fromMe) dir = fromMe[key] ? 'out' : 'in';
        else if (id.startsWith('true_')) dir = 'out';
        else if (id.startsWith('false_')) dir = 'in';
        if (!dir) {
          const labels = [...e.querySelectorAll('[aria-label]')].map((l) => l.getAttribute('aria-label').trim());
          if (labels.includes('You:')) dir = 'out';
          else if (labels.some((l) => /\S:$/.test(l))) dir = 'in';
        }
        if (!dir) {
          // The bubble: the first text-bearing box narrower than the row.
          const box = [...e.querySelectorAll('div')].map((d) => d.getBoundingClientRect())
            .find((r) => r.width > 40 && r.width < p.width * 0.9) || (cp || e).getBoundingClientRect();
          dir = box.left + box.width / 2 > mid ? 'out' : 'in';
        }
        return { dir, text };
      })
      .filter((m) => m.text);
    return rows.slice(-limit);
  }, [LIMIT, fromMe]);
  console.log(`--- ${opened} (last ${msgs.length}) ---`);
  for (const m of msgs) console.log((m.dir === 'out' ? '→ ' : '← ') + m.text);
  return { read: msgs.length, opened };
}

async function doContacts() {
  if (SEARCH) {
    await page.locator(SEL.search).first().click();
    await sleep(400);
    await page.keyboard.type(SEARCH);
    await sleep(1600);
  }
  // Take the FIRST span[title] per row = the chat name. (A row's later
  // span[title] is the last-message preview — must not be listed as a contact.)
  const rowSel = SEARCH ? 'div[role="row"]' : `${SEL.paneSide} div[role="row"]`;
  const titles = await page.evaluate((sel) => {
    const names = [...document.querySelectorAll(sel)]
      .map((r) => { const s = r.querySelector('span[title]'); return s ? s.getAttribute('title') : null; })
      .filter(Boolean);
    return [...new Set(names)];
  }, rowSel);
  for (const t of titles) console.log(t);
  return { contacts: titles.length };
}

await ensureLoggedIn();
if (ACTION === 'send') return await doSend();
if (ACTION === 'read') return await doRead();
if (ACTION === 'contacts') return await doContacts();
throw new Error('unknown HOMELAB_MSG_ACTION: ' + ACTION);
