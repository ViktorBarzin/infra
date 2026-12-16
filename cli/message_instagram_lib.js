// homelab message — Instagram read path, the pure half. No browser here, so
// message_instagram_test.js can test it with node. The CLI writes this file
// and message_instagram.js into one script for the browser runner.
//
// instagram.com loads a thread's messages through its own GraphQL calls
// (`get_slide_thread_nullable` for the newest page, a pagination query for
// older ones). The read path never sends a request: it only reads the
// answers the page already gets, so these helpers parse those answers.
'use strict';

function newState() {
  return { threads: new Map(), messages: new Map() };
}

// parseGraphQLBody returns every JSON document in a GraphQL answer. An answer
// can hold several, one per line, and can start with an anti-hijack prefix.
function parseGraphQLBody(text) {
  const out = [];
  for (let line of String(text || '').split('\n')) {
    line = line.trim().replace(/^for \(;;\);/, '');
    if (!line) continue;
    try {
      out.push(JSON.parse(line));
    } catch (_) { /* not JSON: skip */ }
  }
  return out;
}

function isMessageNode(o) {
  return typeof o.message_id === 'string' && o.timestamp_ms != null && typeof o.content_type === 'string';
}

function isThreadNode(o) {
  return typeof o.thread_key === 'string' && typeof o.thread_fbid === 'string';
}

// collect walks one parsed answer and records every thread and message in it.
function collect(state, doc) {
  const stack = [doc];
  while (stack.length) {
    const o = stack.pop();
    if (!o || typeof o !== 'object') continue;
    if (Array.isArray(o)) {
      for (const v of o) stack.push(v);
      continue;
    }
    // A thread-list preview can name a message without its content; never let
    // it replace the full record.
    if (isMessageNode(o) && (o.content || !state.messages.has(o.message_id))) state.messages.set(o.message_id, o);
    if (isThreadNode(o)) {
      const prev = state.threads.get(o.thread_key) || {};
      const viewerFbid = o.viewer && o.viewer.interop_messaging_user_fbid;
      state.threads.set(o.thread_key, {
        key: o.thread_key,
        fbid: o.thread_fbid,
        title: o.thread_title || prev.title || '',
        viewerFbid: viewerFbid || prev.viewerFbid || '',
      });
    }
    for (const v of Object.values(o)) {
      if (v && typeof v === 'object') stack.push(v);
    }
  }
}

function audioPathKey(url) {
  try {
    return new URL(url).pathname;
  } catch (_) {
    return '';
  }
}

const CDN_HOST = /(^|\.)(fbcdn\.net|cdninstagram\.com)$/;

// cdnImageURL returns the URL when s is an https image URL on Instagram's CDN:
// not a voice note, not a video.
function cdnImageURL(s) {
  if (typeof s !== 'string' || !s.startsWith('https://')) return null;
  let u;
  try {
    u = new URL(s);
  } catch (_) {
    return null;
  }
  if (!CDN_HOST.test(u.hostname) || /audioclip-/.test(u.pathname) || /\.(mp4|m4a|mov|webm)$/i.test(u.pathname)) return null;
  return u;
}

// imageArea is the pixel count of a URL: the width and height beside it, or
// the size in its stp parameter (dst-jpg_s1080x1080), else 0.
function imageArea(u, o) {
  const w = Number(o.width || o.original_width);
  const h = Number(o.height || o.original_height);
  if (w > 0 && h > 0) return w * h;
  const m = /(\d{2,5})x(\d{2,5})/.exec(u.searchParams.get('stp') || '');
  return m ? Number(m[1]) * Number(m[2]) : 0;
}

// imageURLs lists the CDN image URLs anywhere under root, biggest first.
function imageURLs(root) {
  const area = new Map();
  const stack = [root];
  while (stack.length) {
    const o = stack.pop();
    if (!o || typeof o !== 'object') continue;
    for (const v of Object.values(o)) {
      const u = cdnImageURL(v);
      if (u) area.set(u.href, Math.max(area.get(u.href) || 0, imageArea(u, o)));
      else if (v && typeof v === 'object') stack.push(v);
    }
  }
  return [...area].sort((a, b) => b[1] - a[1]).map(([href]) => href);
}

function fileSafe(s) {
  return String(s).replace(/[^A-Za-z0-9_-]/g, '_');
}

// photoRoots finds the objects that each hold one image of a message, with
// the id to save it under. The shape of an image message was never captured,
// so this accepts three forms: objects with an attachment_fbid; else the
// elements of an array that carry image URLs, by their own id; else the whole
// content, by the message id.
function photoRoots(node) {
  const c = node.content || {};
  const byFbid = [];
  const arrays = [];
  const queue = [c];
  while (queue.length) {
    const o = queue.shift();
    if (!o || typeof o !== 'object') continue;
    if (!Array.isArray(o) && o.attachment_fbid != null) {
      byFbid.push({ id: o.attachment_fbid, o });
      continue;
    }
    if (Array.isArray(o)) arrays.push(o);
    for (const v of Object.values(o)) {
      if (v && typeof v === 'object') queue.push(v);
    }
  }
  if (byFbid.length) return byFbid;
  for (const arr of arrays) {
    const els = arr.filter((e) => e && typeof e === 'object' && !Array.isArray(e) && imageURLs(e).length);
    if (els.length) return els.map((e, i) => ({ id: e.fbid || e.id || e.pk || e.media_id || `${node.message_id}_${i}`, o: e }));
  }
  return [{ id: node.message_id, o: c }];
}

// photoAttachments returns each image of a message: the id it is saved under,
// its URLs biggest first, and their URL paths for matching what the page loaded.
function photoAttachments(node) {
  const out = [];
  for (const { id, o } of photoRoots(node)) {
    const urls = imageURLs(o);
    if (!urls.length) continue;
    out.push({ fbid: fileSafe(id), urls, pathKeys: [...new Set(urls.map(audioPathKey))] });
  }
  return out;
}

// isImageResponse says whether a response is an image from Instagram's CDN.
function isImageResponse(url, contentType) {
  return !!cdnImageURL(url) && /^image\//i.test(String(contentType || ''));
}

// imageExt names an image file's type by its first bytes, or null when the
// bytes are not an image (an error page, say).
function imageExt(buf) {
  if (!buf || buf.length < 12) return null;
  const ascii = (a, b) => buf.toString('latin1', a, b);
  if (buf[0] === 0xff && buf[1] === 0xd8 && buf[2] === 0xff) return 'jpg';
  if (buf[0] === 0x89 && ascii(1, 4) === 'PNG') return 'png';
  if (ascii(0, 4) === 'RIFF' && ascii(8, 12) === 'WEBP') return 'webp';
  if (ascii(0, 4) === 'GIF8') return 'gif';
  if (ascii(4, 8) === 'ftyp') {
    const brand = ascii(8, 12);
    if (/^(heic|heix|heim|heis|mif1)$/.test(brand)) return 'heic';
    if (/^avi[fs]$/.test(brand)) return 'avif';
  }
  return null;
}

// neededPhotos lists the photos not saved already (`cached`, by id).
function neededPhotos(messages, cached) {
  const out = [];
  for (const m of messages) {
    for (const p of m.photos) {
      if (!cached.has(p.fbid)) out.push(p);
    }
  }
  return out;
}

function messageKind(node) {
  const c = node.content || {};
  if (node.content_type === 'REACTION_LOG_XMAT' || c.is_reaction_action_log) return 'reaction';
  if (Array.isArray(c.audio_attachments) && c.audio_attachments.length) return 'voice';
  switch (node.content_type) {
    case 'TEXT': return 'text';
    case 'IMAGES': return 'photo';
    case 'VIDEOS': return 'video';
    case 'MESSAGE_INLINE_SHARE': return 'share';
    default: return 'other';
  }
}

function messageText(node) {
  const c = node.content || {};
  if (node.text_body) return node.text_body;
  if (c.text_body) return c.text_body;
  if (c.xma_text_body) return c.xma_text_body;
  if (Array.isArray(c.text_fragments)) return c.text_fragments.map((f) => f.plaintext || '').join('').trim();
  return '';
}

// normalizeMessage turns one GraphQL message node into the record the CLI prints.
function normalizeMessage(node, viewerFbid) {
  const c = node.content || {};
  const senderFbid = String(node.sender_fbid || (node.sender && node.sender.id) || '');
  return {
    id: node.message_id,
    tsMs: Number(node.timestamp_ms),
    senderName: (node.sender && node.sender.name) || '',
    fromMe: !!viewerFbid && senderFbid === viewerFbid,
    kind: messageKind(node),
    type: node.content_type,
    text: messageText(node),
    audio: (c.audio_attachments || []).map((a) => ({
      fbid: String(a.attachment_fbid),
      durationMs: Number(a.playable_duration_ms) || 0,
      pathKey: audioPathKey(a.attachment_cdn_url || ''),
    })),
    photos: messageKind(node) === 'photo' ? photoAttachments(node) : [],
  };
}

// recentMessages returns the thread's last `limit` messages, oldest first.
// Reaction notices are not messages, so they neither print nor count.
function recentMessages(state, thread, limit) {
  const out = [];
  for (const node of state.messages.values()) {
    if (node.thread_fbid !== thread.fbid) continue;
    const m = normalizeMessage(node, thread.viewerFbid);
    if (m.kind !== 'reaction') out.push(m);
  }
  out.sort((a, b) => a.tsMs - b.tsMs);
  return limit > 0 ? out.slice(-limit) : out;
}

// neededAudio lists the voice-note attachments that are neither transcribed
// already (`cached`, by attachment id) nor captured this run (`have`, by URL path).
function neededAudio(messages, cached, have) {
  const out = [];
  for (const m of messages) {
    for (const a of m.audio) {
      if (!cached.has(a.fbid) && !have.has(a.pathKey)) out.push(a);
    }
  }
  return out;
}

function parseContentRange(h) {
  const m = /^bytes (\d+)-(\d+)\/(\d+|\*)$/.exec(String(h || '').trim());
  if (!m) return null;
  return { start: Number(m[1]), end: Number(m[2]), total: m[3] === '*' ? null : Number(m[3]) };
}

// assembleChunks joins byte ranges of one file. It returns null until the
// ranges cover every byte from 0 to the total.
function assembleChunks(chunks) {
  if (!chunks.length) return null;
  const total = chunks[0].total;
  if (!total || chunks.some((c) => c.total !== total)) return null;
  const sorted = [...chunks].sort((a, b) => a.start - b.start);
  const parts = [];
  let have = 0;
  for (const c of sorted) {
    if (c.start > have) return null;
    const end = c.start + c.buf.length;
    if (end > have) {
      parts.push(c.buf.subarray(have - c.start));
      have = end;
    }
  }
  if (have < total) return null;
  return Buffer.concat(parts).subarray(0, total);
}

function fmtDuration(ms) {
  const s = Math.floor(ms / 1000);
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`;
}

// wallReason names the reason a page is not the logged-in inbox or thread:
// a login page, a checkpoint, a suspended account or an automation warning.
function wallReason(url, bodyText) {
  let path = '';
  try {
    path = new URL(url).pathname;
  } catch (_) { /* keep empty */ }
  if (/^\/accounts\/login/.test(path)) return 'Instagram shows its login page (not logged in)';
  if (/^\/(challenge|checkpoint)\b/.test(path) || /^\/accounts\/(checkpoint|onetap)/.test(path)) return 'Instagram shows a checkpoint';
  if (/^\/accounts\/(suspended|disabled)/.test(path)) return 'Instagram says the account is suspended or disabled';
  const t = String(bodyText || '');
  if (/automated behaviou?r/i.test(t)) return 'Instagram warns about automated behavior';
  if (/suspicious (login|activity)/i.test(t)) return 'Instagram warns about suspicious activity';
  if (/confirm (it'?s|that it'?s) you/i.test(t)) return 'Instagram asks to confirm it is you';
  return null;
}

function threadKeyFromURL(url) {
  const m = /\/direct\/t\/([^/?#]+)/.exec(String(url || ''));
  return m ? m[1] : '';
}

function cssString(s) {
  return '"' + String(s).replace(/\\/g, '\\\\').replace(/"/g, '\\"') + '"';
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = {
    newState,
    parseGraphQLBody,
    collect,
    normalizeMessage,
    recentMessages,
    neededAudio,
    photoAttachments,
    neededPhotos,
    isImageResponse,
    imageExt,
    audioPathKey,
    parseContentRange,
    assembleChunks,
    fmtDuration,
    wallReason,
    threadKeyFromURL,
    cssString,
  };
}
