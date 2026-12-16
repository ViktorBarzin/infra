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
    audioPathKey,
    parseContentRange,
    assembleChunks,
    fmtDuration,
    wallReason,
    threadKeyFromURL,
    cssString,
  };
}
