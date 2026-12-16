// Unit tests for message_instagram_lib.js, the pure half of the Instagram
// read path. Run directly (`node cli/message_instagram_test.js`) or through
// TestMessageInstagramJS. Every fixture is synthetic: the shapes copy what
// instagram.com's own `get_slide_thread_nullable` answer looked like on
// 2026-12-16, and the names, ids and text are made up.
'use strict';
const assert = require('assert');
const lib = require('./message_instagram_lib.js');

let failures = 0;
function check(name, fn) {
  try {
    fn();
    console.log('ok   ' + name);
  } catch (e) {
    failures++;
    console.log('FAIL ' + name + ': ' + e.message);
  }
}

const VIEWER = '900000000000001';
const FRIEND = '900000000000002';
const sender = (id, name) => ({ name, id, igid: id + '9', user_dict: { username: name.toLowerCase().replace(/ /g, '') } });

function textMsg(id, ts, from, name, body) {
  return {
    node: {
      id, message_id: id, thread_fbid: '700000000000001', content_type: 'TEXT', timestamp_ms: String(ts),
      sender_fbid: from, text_body: body, sender: sender(from, name),
      content: { __typename: 'SlideMessageText', text_body: body }, __typename: 'SlideMessage',
    },
    cursor: 'c-' + id,
  };
}

function voiceMsg(id, ts, from, name, fbid, ms) {
  return {
    node: {
      id, message_id: id, thread_fbid: '700000000000001', content_type: 'AUDIOS', timestamp_ms: String(ts),
      sender_fbid: from, text_body: null, sender: sender(from, name),
      content: {
        __typename: 'SlideMessageAudiosContent',
        audio_attachments: [{
          attachment_fbid: fbid, playable_duration_ms: ms, waveform_data: [0.1, 0.5],
          attachment_cdn_url: `https://scontent.example-1.fna.fbcdn.net/v/t59.3654-36/${fbid}_1_n.mp4/audioclip-${ts}-${ms}.mp4?sdl=1&oh=sig&oe=1`,
        }],
      },
      __typename: 'SlideMessage',
    },
    cursor: 'c-' + id,
  };
}

function reactionMsg(id, ts) {
  return {
    node: {
      id, message_id: id, thread_fbid: '700000000000001', content_type: 'REACTION_LOG_XMAT', timestamp_ms: String(ts),
      sender_fbid: FRIEND, text_body: null, sender: sender(FRIEND, 'Alice Example'),
      content: { __typename: 'SlideMessageAdminText', is_reaction_action_log: true, text_fragments: [{ plaintext: 'Reacted 👍 to your message ' }] },
      __typename: 'SlideMessage',
    },
  };
}

// The shape of an image message was not captured from instagram.com, so the
// photo fixtures cover the forms the parser accepts: attachments with an
// attachment_fbid and several sizes, and attachments with only an id.
const img = (fbid, size) => `https://scontent.example-1.cdninstagram.com/v/t51.2885-15/${fbid}_1_n.jpg?stp=dst-jpg_s${size}x${size}&oh=sig&oe=1`;

function photoMsg(id, ts) {
  return {
    node: {
      id, message_id: id, thread_fbid: '700000000000001', content_type: 'IMAGES', timestamp_ms: String(ts),
      sender_fbid: FRIEND, text_body: null, sender: sender(FRIEND, 'Alice Example'),
      content: {
        __typename: 'SlideMessageImageContent',
        attachments: [{
          attachment_fbid: '5100000000000001',
          preview: { url: img('5100000000000001', 320), width: 320, height: 240 },
          original: { url: img('5100000000000001', 1080), width: 1080, height: 810 },
        }],
      },
      __typename: 'SlideMessage',
    },
  };
}

// Newest first, as instagram.com returns them.
const threadBody = {
  data: {
    get_slide_thread_nullable: {
      as_ig_direct_thread: {
        id: '700000000000001', thread_key: '800000000000002', thread_fbid: '700000000000001', thread_title: 'Alice Example',
        viewer: { id: '1', interop_messaging_user_fbid: VIEWER },
        users: [{ full_name: 'Alice Example', interop_messaging_user_fbid: FRIEND }],
        slide_messages: {
          edges: [
            voiceMsg('mid.$v2', 1797417496000, FRIEND, 'Alice Example', '4100000000000002', 20267),
            reactionMsg('mid.$r1', 1797417417742),
            textMsg('mid.$t2', 1797417315123, VIEWER, 'Viktor Example', 'line one\nline two'),
            photoMsg('mid.$p1', 1797417200000),
            voiceMsg('mid.$v1', 1797417103000, FRIEND, 'Alice Example', '4100000000000001', 117802),
            textMsg('mid.$t1', 1797417000000, FRIEND, 'Alice Example', 'hello'),
          ],
          page_info: { has_next_page: true, has_previous_page: false },
        },
      },
    },
  },
  extensions: {},
};

// An older page, as a later scroll would bring it; overlaps by one message.
const olderBody = {
  data: {
    some_pagination_query: {
      slide_messages: {
        edges: [
          textMsg('mid.$t1', 1797417000000, FRIEND, 'Alice Example', 'hello'),
          textMsg('mid.$t0', 1797300000000, VIEWER, 'Viktor Example', 'older one'),
        ],
      },
    },
  },
};

check('parseGraphQLBody reads several JSON lines and skips junk', () => {
  const text = 'for (;;);' + JSON.stringify({ a: 1 }) + '\n' + 'not json\n' + JSON.stringify({ b: 2 }) + '\n';
  assert.deepStrictEqual(lib.parseGraphQLBody(text), [{ a: 1 }, { b: 2 }]);
});

check('collect finds the thread and its messages in a nested answer', () => {
  const st = lib.newState();
  lib.collect(st, threadBody);
  const th = st.threads.get('800000000000002');
  assert.ok(th, 'thread by key');
  assert.strictEqual(th.fbid, '700000000000001');
  assert.strictEqual(th.title, 'Alice Example');
  assert.strictEqual(th.viewerFbid, VIEWER);
  assert.strictEqual(st.messages.size, 6);
});

check('a later thread answer without messages or viewer keeps what is known', () => {
  const st = lib.newState();
  lib.collect(st, threadBody);
  lib.collect(st, { data: { get_slide_thread_nullable: { as_ig_direct_thread: { thread_key: '800000000000002', thread_fbid: '700000000000001', thread_title: 'Alice Example' } } } });
  assert.strictEqual(st.threads.get('800000000000002').viewerFbid, VIEWER);
});

check('a preview without content does not replace the full message', () => {
  const st = lib.newState();
  lib.collect(st, threadBody);
  lib.collect(st, { data: { last_message: { message_id: 'mid.$t1', timestamp_ms: '1797417000000', content_type: 'TEXT', thread_fbid: '700000000000001' } } });
  assert.strictEqual(st.messages.get('mid.$t1').text_body, 'hello');
});

check('recentMessages drops reactions, sorts oldest first and keeps the last N', () => {
  const st = lib.newState();
  lib.collect(st, threadBody);
  const th = st.threads.get('800000000000002');
  const all = lib.recentMessages(st, th, 50);
  assert.deepStrictEqual(all.map((m) => m.id), ['mid.$t1', 'mid.$v1', 'mid.$p1', 'mid.$t2', 'mid.$v2']);
  const last2 = lib.recentMessages(st, th, 2);
  assert.deepStrictEqual(last2.map((m) => m.id), ['mid.$t2', 'mid.$v2']);
});

check('recentMessages merges an older page without duplicates', () => {
  const st = lib.newState();
  lib.collect(st, threadBody);
  lib.collect(st, olderBody);
  const th = st.threads.get('800000000000002');
  const all = lib.recentMessages(st, th, 50);
  assert.deepStrictEqual(all.map((m) => m.id), ['mid.$t0', 'mid.$t1', 'mid.$v1', 'mid.$p1', 'mid.$t2', 'mid.$v2']);
});

check('recentMessages ignores another thread\'s messages', () => {
  const st = lib.newState();
  lib.collect(st, threadBody);
  const other = textMsg('mid.$x', 1797417999999, FRIEND, 'Bob Other', 'not here');
  other.node.thread_fbid = '700000000000999';
  lib.collect(st, { data: { x: { edges: [other] } } });
  const th = st.threads.get('800000000000002');
  assert.ok(!lib.recentMessages(st, th, 50).some((m) => m.id === 'mid.$x'));
});

check('normalizeMessage gives sender, direction, kind and text', () => {
  const st = lib.newState();
  lib.collect(st, threadBody);
  const th = st.threads.get('800000000000002');
  const byId = Object.fromEntries(lib.recentMessages(st, th, 50).map((m) => [m.id, m]));
  assert.strictEqual(byId['mid.$t2'].fromMe, true);
  assert.strictEqual(byId['mid.$t2'].senderName, 'Viktor Example');
  assert.strictEqual(byId['mid.$t2'].kind, 'text');
  assert.strictEqual(byId['mid.$t2'].text, 'line one\nline two');
  assert.strictEqual(byId['mid.$t1'].fromMe, false);
  assert.strictEqual(byId['mid.$p1'].kind, 'photo');
  assert.strictEqual(byId['mid.$t1'].tsMs, 1797417000000);
});

check('normalizeMessage reads a voice note\'s attachment id, length and URL path', () => {
  const st = lib.newState();
  lib.collect(st, threadBody);
  const th = st.threads.get('800000000000002');
  const v = lib.recentMessages(st, th, 50).find((m) => m.id === 'mid.$v1');
  assert.strictEqual(v.kind, 'voice');
  assert.strictEqual(v.audio.length, 1);
  assert.strictEqual(v.audio[0].fbid, '4100000000000001');
  assert.strictEqual(v.audio[0].durationMs, 117802);
  assert.strictEqual(v.audio[0].pathKey, '/v/t59.3654-36/4100000000000001_1_n.mp4/audioclip-1797417103000-117802.mp4');
});

check('audioPathKey drops host and signed query, so a CDN edge change still matches', () => {
  const a = lib.audioPathKey('https://scontent.fsof8-1.fna.fbcdn.net/v/t59/x_n.mp4/audioclip-1-2.mp4?oh=a&oe=b');
  const b = lib.audioPathKey('https://scontent.fsof11-1.fna.fbcdn.net/v/t59/x_n.mp4/audioclip-1-2.mp4?oh=c');
  assert.strictEqual(a, b);
  assert.strictEqual(lib.audioPathKey('not a url'), '');
});

check('parseContentRange reads start, end and total', () => {
  assert.deepStrictEqual(lib.parseContentRange('bytes 0-99/100'), { start: 0, end: 99, total: 100 });
  assert.deepStrictEqual(lib.parseContentRange('bytes 100-199/*'), { start: 100, end: 199, total: null });
  assert.strictEqual(lib.parseContentRange(''), null);
  assert.strictEqual(lib.parseContentRange(undefined), null);
});

check('assembleChunks returns the whole file only once every byte is there', () => {
  const b = (s) => Buffer.from(s);
  assert.strictEqual(lib.assembleChunks([{ start: 0, total: 6, buf: b('abc') }]), null);
  const whole = lib.assembleChunks([{ start: 3, total: 6, buf: b('def') }, { start: 0, total: 6, buf: b('abc') }]);
  assert.strictEqual(whole.toString(), 'abcdef');
  const overlap = lib.assembleChunks([{ start: 0, total: 6, buf: b('abcd') }, { start: 2, total: 6, buf: b('cdef') }]);
  assert.strictEqual(overlap.toString(), 'abcdef');
  assert.strictEqual(lib.assembleChunks([{ start: 1, total: 3, buf: b('bc') }]), null);
  assert.strictEqual(lib.assembleChunks([{ start: 0, total: null, buf: b('abc') }]), null);
});

check('fmtDuration floors to whole seconds the way the player shows them', () => {
  assert.strictEqual(lib.fmtDuration(117802), '1:57');
  assert.strictEqual(lib.fmtDuration(14037), '0:14');
  assert.strictEqual(lib.fmtDuration(60501), '1:00');
  assert.strictEqual(lib.fmtDuration(3600000), '60:00');
});

check('wallReason spots login, checkpoint and suspicious-activity pages', () => {
  assert.match(lib.wallReason('https://www.instagram.com/accounts/login/?next=/direct/inbox/', ''), /login/);
  assert.match(lib.wallReason('https://www.instagram.com/challenge/action/xyz/', ''), /checkpoint/);
  assert.match(lib.wallReason('https://www.instagram.com/accounts/suspended/', ''), /suspended/);
  assert.match(lib.wallReason('https://www.instagram.com/direct/inbox/', 'We suspect automated behavior on your account'), /automated/);
  assert.match(lib.wallReason('https://www.instagram.com/direct/inbox/', 'We noticed suspicious activity'), /suspicious/);
  assert.strictEqual(lib.wallReason('https://www.instagram.com/direct/t/1/', 'Alice Example hello'), null);
});

check('threadKeyFromURL reads the key of an open thread', () => {
  assert.strictEqual(lib.threadKeyFromURL('https://www.instagram.com/direct/t/800000000000002/'), '800000000000002');
  assert.strictEqual(lib.threadKeyFromURL('https://www.instagram.com/direct/inbox/'), '');
});

check('cssString escapes quotes and backslashes for an attribute selector', () => {
  assert.strictEqual(lib.cssString('a"b\\c'), '"a\\"b\\\\c"');
});

check('neededAudio lists uncached voice notes still missing their audio', () => {
  const st = lib.newState();
  lib.collect(st, threadBody);
  const th = st.threads.get('800000000000002');
  const msgs = lib.recentMessages(st, th, 50);
  const have = new Set(['/v/t59.3654-36/4100000000000002_1_n.mp4/audioclip-1797417496000-20267.mp4']);
  assert.deepStrictEqual(lib.neededAudio(msgs, new Set(), have).map((a) => a.fbid), ['4100000000000001']);
  assert.deepStrictEqual(lib.neededAudio(msgs, new Set(['4100000000000001']), have), []);
});

check('normalizeMessage lists a photo\'s attachment id and URLs, biggest first', () => {
  const st = lib.newState();
  lib.collect(st, threadBody);
  const th = st.threads.get('800000000000002');
  const p = lib.recentMessages(st, th, 50).find((m) => m.id === 'mid.$p1');
  assert.deepStrictEqual(p.photos, [{
    fbid: '5100000000000001',
    urls: [img('5100000000000001', 1080), img('5100000000000001', 320)],
    pathKeys: ['/v/t51.2885-15/5100000000000001_1_n.jpg'],
  }]);
  assert.deepStrictEqual(lib.recentMessages(st, th, 50).find((m) => m.id === 'mid.$t1').photos, []);
});

check('photoAttachments keeps several images in order and skips video and audio URLs', () => {
  const node = {
    message_id: 'mid.$p2', content_type: 'IMAGES',
    content: {
      images: [
        { id: '5200000000000001', image_url: img('5200000000000001', 640) },
        { id: '5200000000000002', image_url: img('5200000000000002', 640), video_url: 'https://scontent.example-1.fna.fbcdn.net/v/t50/x_n.mp4?oh=a' },
      ],
    },
  };
  assert.deepStrictEqual(lib.photoAttachments(node).map((p) => [p.fbid, p.urls.length]), [['5200000000000001', 1], ['5200000000000002', 1]]);
});

check('photoAttachments falls back to the message id and ignores non-CDN URLs', () => {
  const node = { message_id: 'mid.$p3/x', content_type: 'IMAGES', content: { url: img('53', 480), link: 'https://evil.example.com/a.jpg' } };
  assert.deepStrictEqual(lib.photoAttachments(node), [{ fbid: 'mid__p3_x', urls: [img('53', 480)], pathKeys: ['/v/t51.2885-15/53_1_n.jpg'] }]);
  assert.deepStrictEqual(lib.photoAttachments({ message_id: 'm', content: { attachments: [{}] } }), []);
});

check('imageExt names JPEG, PNG, WebP, GIF and HEIC by their bytes, and nothing else', () => {
  const pad = (b) => Buffer.concat([Buffer.from(b), Buffer.alloc(16)]);
  assert.strictEqual(lib.imageExt(pad([0xff, 0xd8, 0xff, 0xe0])), 'jpg');
  assert.strictEqual(lib.imageExt(pad([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])), 'png');
  assert.strictEqual(lib.imageExt(pad(Buffer.from('RIFF\0\0\0\0WEBPVP8 ', 'latin1'))), 'webp');
  assert.strictEqual(lib.imageExt(pad(Buffer.from('GIF89a', 'latin1'))), 'gif');
  assert.strictEqual(lib.imageExt(pad(Buffer.from('\0\0\0\x18ftypheic', 'latin1'))), 'heic');
  assert.strictEqual(lib.imageExt(pad(Buffer.from('<!DOCTYPE html>', 'latin1'))), null);
  assert.strictEqual(lib.imageExt(Buffer.alloc(0)), null);
});

check('neededPhotos lists uncached photos the page did not load', () => {
  const st = lib.newState();
  lib.collect(st, threadBody);
  const th = st.threads.get('800000000000002');
  const msgs = lib.recentMessages(st, th, 50);
  assert.deepStrictEqual(lib.neededPhotos(msgs, new Set()).map((p) => p.fbid), ['5100000000000001']);
  assert.deepStrictEqual(lib.neededPhotos(msgs, new Set(['5100000000000001'])), []);
});

check('isImageResponse takes CDN images and leaves voice notes and pages alone', () => {
  assert.strictEqual(lib.isImageResponse(img('1', 640), 'image/jpeg'), true);
  assert.strictEqual(lib.isImageResponse('https://scontent.example-1.fna.fbcdn.net/v/t59/x_n.mp4/audioclip-1-2.mp4', 'audio/mp4'), false);
  assert.strictEqual(lib.isImageResponse('https://www.instagram.com/direct/t/1/', 'image/png'), false);
  assert.strictEqual(lib.isImageResponse(img('1', 640), 'text/html'), false);
});

if (failures) {
  console.log(`${failures} message_instagram test(s) failed`);
  process.exit(1);
}
console.log('all message_instagram tests passed');
