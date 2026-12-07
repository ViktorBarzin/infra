// Run: node --test stacks/stremio/files/setup/logic.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { findStreamAddon, planApply, checkPublicSetup } from "./logic.mjs";

const d = (id, url, extra = {}) => ({
  transportUrl: url,
  transportName: "",
  manifest: { id, name: id, resources: ["stream"], ...extra.manifest },
  flags: extra.flags ?? { official: false, protected: false },
});

const AIO = "https://aiostreams.elfhosted.com";
const FREE = "https://torrentio.strem.fun/providers=yts|limit=3/manifest.json";
const FREE_BG = "https://torrentio.strem.fun/providers=yts|limit=3|language=bulgarian/manifest.json";
const setup = {
  streamHost: AIO,
  freeStreams: { transportUrl: FREE, bulgarianUrl: FREE_BG },
  addons: [
    { transportUrl: "https://tmdb.example/manifest.json" },
    { transportUrl: "https://v3-cinemeta.strem.io/manifest.json" },
    { slot: "streams" },
    { transportUrl: "https://subs.example/manifest.json" },
  ],
};
const ours = [
  d("tmdb-addon", "https://tmdb.example/manifest.json"),
  d("com.linvo.cinemeta", "https://v3-cinemeta.strem.io/manifest.json"),
  d("bg.subs", "https://subs.example/manifest.json"),
  d("com.stremio.torrentio.addon", FREE),
  d("com.stremio.torrentio.addon", FREE_BG),
];

test("finds the friend's AIOStreams on the public instance, newest copy wins", () => {
  const theirs = [
    d("aiostreams", `${AIO}/stremio/old/manifest.json`),
    d("torrentio", "https://torrentio.strem.fun/manifest.json"),
    d("aiostreams", `${AIO}/stremio/new/manifest.json`),
  ];
  assert.equal(findStreamAddon(theirs, AIO).transportUrl, `${AIO}/stremio/new/manifest.json`);
});

test("ignores AIOStreams copies on other hosts", () => {
  const theirs = [d("aiostreams", "https://aiostreams.viktorbarzin.me/x/manifest.json")];
  assert.equal(findStreamAddon(theirs, AIO), null);
});

test("puts ours first in order with AIOStreams in its slot, then keeps theirs", () => {
  const theirs = [
    d("com.linvo.cinemeta", "https://v3-cinemeta.strem.io/manifest.json", {
      flags: { official: true, protected: true },
    }),
    d("torrentio", "https://torrentio.strem.fun/manifest.json"),
    d("aiostreams", `${AIO}/stremio/u/manifest.json`),
    d("org.stremio.local", "http://127.0.0.1:11470/local-addon/manifest.json"),
  ];
  const plan = planApply({ setup, ours, theirs });
  assert.deepEqual(
    plan.addons.map((a) => a.manifest.id),
    ["tmdb-addon", "com.linvo.cinemeta", "aiostreams", "bg.subs", "torrentio", "org.stremio.local"],
  );
  assert.equal(plan.streamsFound, true);
});

test("keeps the friend's flags on an addon both sides have", () => {
  const theirs = [
    d("com.linvo.cinemeta", "https://v3-cinemeta.strem.io/manifest.json", {
      flags: { official: true, protected: true },
    }),
  ];
  const cinemeta = planApply({ setup, ours, theirs }).addons.find(
    (a) => a.manifest.id === "com.linvo.cinemeta",
  );
  assert.deepEqual(cinemeta.flags, { official: true, protected: true });
});

test("replaces a duplicate of ours that came from another URL", () => {
  const theirs = [d("tmdb-addon", "https://tmdb.other/manifest.json")];
  const plan = planApply({ setup, ours, theirs });
  const tmdb = plan.addons.filter((a) => a.manifest.id === "tmdb-addon");
  assert.equal(tmdb.length, 1);
  assert.equal(tmdb[0].transportUrl, "https://tmdb.example/manifest.json");
});

test("drops older AIOStreams copies from the same instance", () => {
  const theirs = [
    d("aiostreams", `${AIO}/stremio/old/manifest.json`),
    d("aiostreams", `${AIO}/stremio/new/manifest.json`),
  ];
  const urls = planApply({ setup, ours, theirs }).addons.map((a) => a.transportUrl);
  assert.ok(urls.includes(`${AIO}/stremio/new/manifest.json`));
  assert.ok(!urls.includes(`${AIO}/stremio/old/manifest.json`));
});

test("without AIOStreams the rest still applies and the plan says so", () => {
  const plan = planApply({ setup, ours, theirs: [] });
  assert.equal(plan.streamsFound, false);
  assert.deepEqual(plan.addons.map((a) => a.manifest.id), ["tmdb-addon", "com.linvo.cinemeta", "bg.subs"]);
});

test("labels every row for the before/after list", () => {
  const theirs = [
    d("com.linvo.cinemeta", "https://v3-cinemeta.strem.io/manifest.json"),
    d("torrentio", "https://torrentio.strem.fun/manifest.json"),
    d("aiostreams", `${AIO}/stremio/u/manifest.json`),
  ];
  const rows = planApply({ setup, ours, theirs }).rows;
  assert.deepEqual(
    rows.map((r) => [r.name, r.kind]),
    [
      ["tmdb-addon", "added"],
      ["com.linvo.cinemeta", "ours"],
      ["aiostreams", "moved"],
      ["bg.subs", "added"],
      ["torrentio", "kept"],
    ],
  );
});

test("the committed public setup carries no keys or private hosts", async () => {
  const { readFile } = await import("node:fs/promises");
  const url = new URL("./public-setup.json", import.meta.url);
  const publicSetup = JSON.parse(await readFile(url, "utf8"));
  assert.deepEqual(checkPublicSetup(publicSetup), []);
});

for (const file of ["aiostreams-template.json", "aiostreams-template-bg.json"]) {
  test(`${file} carries no keys, private indexers or our proxy`, async () => {
    const { readFile } = await import("node:fs/promises");
    const raw = await readFile(new URL(`./${file}`, import.meta.url), "utf8");
    const template = JSON.parse(raw);
    const withoutSource = raw.replace(template.metadata.sourceUrl, "");
    assert.doesNotMatch(withoutSource, /viktorbarzin\.(me|lan)|localhost|127\.0\.0\.1/);
    assert.doesNotMatch(raw, /[0-9a-f]{32}/i, "a 32-hex string is an API key");
    assert.doesNotMatch(raw, /prowlarr|zamunda|credentials|password/i);
    assert.equal(template.config.proxy.enabled, false);
    assert.equal(template.config.variants, undefined);
    assert.equal(template.metadata.serviceRequired, true, "the public instance has no torrents, so a service is needed");
  });
}

test("the Bulgarian template is the base one with Bulgarian audio first", async () => {
  const { readFile } = await import("node:fs/promises");
  const { bulgarianTemplate } = await import("./bulgarian-template.mjs");
  const read = async (f) => JSON.parse(await readFile(new URL(`./${f}`, import.meta.url), "utf8"));
  const base = await read("aiostreams-template.json");
  const bg = await read("aiostreams-template-bg.json");
  assert.deepEqual(bg, bulgarianTemplate(base), "regenerate: node stacks/stremio/files/setup/bulgarian-template.mjs");
  assert.deepEqual(bg.config.preferredLanguages, ["Bulgarian"]);
  assert.equal(bg.config.sortCriteria.global[0].key, "language");
  assert.match(bg.config.formatter.definitions.custom.name, /^\{stream\.languages::~Bulgarian/);
  assert.equal(bg.metadata.sourceUrl, base.metadata.sourceUrl.replace(".json", "-bg.json"));
});

test("the check catches a keyed URL and a private host", () => {
  const bad = {
    streamHost: AIO,
    freeStreams: { transportUrl: FREE, bulgarianUrl: FREE_BG },
    addons: [
      { transportUrl: "https://x.baby-beamup.club/list/0123456789abcdef0123456789abcdef/manifest.json" },
      { transportUrl: "https://stremio-library.viktorbarzin.me/manifest.json" },
      { slot: "streams" },
    ],
  };
  assert.equal(checkPublicSetup(bad).length, 2);
});

test("free mode puts Torrentio in the streams slot and keeps the friend's AIOStreams", () => {
  const theirs = [d("aiostreams", `${AIO}/stremio/u/manifest.json`)];
  const plan = planApply({ setup, ours, theirs, mode: "free" });
  assert.deepEqual(
    plan.addons.map((a) => a.manifest.id),
    ["tmdb-addon", "com.linvo.cinemeta", "com.stremio.torrentio.addon", "bg.subs", "aiostreams"],
  );
  assert.equal(plan.streamsFound, true);
});

test("free mode replaces the friend's own Torrentio with ours", () => {
  const theirs = [d("com.stremio.torrentio.addon", "https://torrentio.strem.fun/manifest.json")];
  const plan = planApply({ setup, ours, theirs, mode: "free" });
  const torrentio = plan.addons.filter((a) => a.manifest.id === "com.stremio.torrentio.addon");
  assert.deepEqual(torrentio.map((a) => a.transportUrl), [FREE]);
  assert.deepEqual(plan.rows.find((r) => r.name === "com.stremio.torrentio.addon").kind, "ours");
});

test("paid mode leaves our Torrentio out", () => {
  const plan = planApply({ setup, ours, theirs: [], mode: "paid" });
  assert.ok(!plan.addons.some((a) => a.transportUrl === FREE));
});

test("the check needs a safe free streams addon", () => {
  const { freeStreams, ...withoutFree } = setup;
  assert.ok(freeStreams);
  assert.equal(checkPublicSetup(withoutFree).length, 1);
  const keyed = { ...setup, freeStreams: { transportUrl: "https://torrentio.strem.fun/realdebrid=0123456789abcdef0123456789abcdef/manifest.json", bulgarianUrl: FREE_BG } };
  assert.equal(checkPublicSetup(keyed).length, 1);
});

test("every text on the page has Bulgarian, and Bulgarian has nothing extra", async () => {
  const { readFile } = await import("node:fs/promises");
  const { BG, MSG } = await import("./i18n.mjs");
  const html = await readFile(new URL("./index.html", import.meta.url), "utf8");
  const keys = new Set([...html.matchAll(/data-i18n="([^"]+)"/g)].map((m) => m[1]));
  assert.deepEqual([...keys].sort(), Object.keys(BG).sort());
  assert.deepEqual(Object.keys(MSG.bg).sort(), Object.keys(MSG.en).sort());
  const tips = (s) => (s.match(/class="tip"/g) ?? []).length;
  assert.equal(Object.values(BG).reduce((n, v) => n + tips(v), 0), tips(html), "a tooltip got lost");
});

test("language comes from the link, then the last choice, then the browser", async () => {
  const { pickLang } = await import("./i18n.mjs");
  assert.equal(pickLang({ param: "bg", saved: "en", browser: ["en-GB"] }), "bg");
  assert.equal(pickLang({ param: "xx", saved: "en", browser: ["bg-BG"] }), "en");
  assert.equal(pickLang({ browser: ["en-GB", "bg"] }), "bg");
  assert.equal(pickLang({ browser: ["de-DE"] }), "en");
});

test("free mode with Bulgarian audio first uses the Bulgarian Torrentio", () => {
  const plan = planApply({ setup, ours, theirs: [], mode: "free", bulgarian: true });
  const urls = plan.addons.map((a) => a.transportUrl);
  assert.ok(urls.includes(FREE_BG));
  assert.ok(!urls.includes(FREE));
});

test("the check covers the Bulgarian Torrentio too", () => {
  const keyed = { ...setup, freeStreams: { transportUrl: FREE, bulgarianUrl: "https://x.viktorbarzin.me/manifest.json" } };
  assert.equal(checkPublicSetup(keyed).length, 1);
});
