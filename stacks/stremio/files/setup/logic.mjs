// Pure logic of the friends' setup page (stremio.viktorbarzin.me/setup).
// No DOM and no network here, so node --test covers it (logic.test.mjs).

/** The friend's AIOStreams on the public instance. Stremio appends new
 *  installs, so the last copy is the newest. */
export function findStreamAddon(theirs, streamHost) {
  const prefix = `${streamHost}/`;
  const copies = theirs.filter((a) => a.transportUrl.startsWith(prefix));
  return copies.length ? copies[copies.length - 1] : null;
}

/** Order for Apply: the Public setup first, in its order, then every addon
 *  the friend already had that the Public setup does not replace. The
 *  streams slot holds the friend's AIOStreams in "paid" mode, and our free
 *  Torrentio in "free" mode, its Bulgarian-first copy when `bulgarian`. */
export function planApply({ setup, ours, theirs, mode = "paid", bulgarian = false }) {
  const byUrl = new Map(ours.map((a) => [a.transportUrl, a]));
  const theirsById = new Map(theirs.map((a) => [a.manifest.id, a]));
  const free = mode === "free";
  const freeUrl = bulgarian ? setup.freeStreams.bulgarianUrl : setup.freeStreams.transportUrl;
  const streams = free ? null : findStreamAddon(theirs, setup.streamHost);

  const head = [];
  for (const entry of setup.addons) {
    if (entry.slot === "streams" && !free) {
      if (streams) head.push(streams);
      continue;
    }
    const url = entry.slot === "streams" ? freeUrl : entry.transportUrl;
    const addon = byUrl.get(url);
    if (!addon) continue;
    const existing = theirsById.get(addon.manifest.id);
    head.push(existing ? { ...addon, flags: existing.flags } : addon);
  }

  const headIds = new Set(head.map((a) => a.manifest.id));
  const streamPrefix = `${setup.streamHost}/`;
  const tail = theirs.filter(
    (a) => !headIds.has(a.manifest.id) && (free || !a.transportUrl.startsWith(streamPrefix)),
  );

  const rows = [
    ...head.map((a) => ({
      name: a.manifest.name,
      kind: a === streams ? "moved" : theirsById.has(a.manifest.id) ? "ours" : "added",
    })),
    ...tail.map((a) => ({ name: a.manifest.name, kind: "kept" })),
  ];

  const streamsFound = free ? byUrl.has(freeUrl) : streams !== null;
  return { addons: [...head, ...tail], rows, streamsFound };
}

const PRIVATE_HOST = /(^|\.)viktorbarzin\.(me|lan)$|^127\.|^localhost$/;
// A run this long of letters and digits in a URL is a key or a token.
const TOKEN = /[A-Za-z0-9]{24,}/;

/** Problems that must stop a publish: a key in a URL, a private host, or a
 *  missing streams slot or free streams addon. An empty list means the
 *  Public setup is safe. */
export function checkPublicSetup(publicSetup) {
  const problems = [];
  const slots = publicSetup.addons.filter((a) => a.slot === "streams").length;
  if (slots !== 1) problems.push(`expected one streams slot, found ${slots}`);
  if (!publicSetup.freeStreams) problems.push("no free streams addon");
  const free = publicSetup.freeStreams;
  if (free && !free.bulgarianUrl) problems.push("no Bulgarian free streams addon");
  const urls = [
    ...publicSetup.addons.filter((a) => !a.slot).map((a) => a.transportUrl),
    ...(free ? [free.transportUrl, free.bulgarianUrl] : []),
  ].filter(Boolean);
  for (const raw of urls) {
    const url = new URL(raw);
    if (url.protocol !== "https:") problems.push(`not https: ${url.host}`);
    if (PRIVATE_HOST.test(url.hostname)) problems.push(`private host: ${url.hostname}`);
    if (TOKEN.test(decodeURIComponent(url.pathname + url.search))) {
      problems.push(`looks like a key in the URL of ${url.hostname}`);
    }
  }
  return problems;
}
