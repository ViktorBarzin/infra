// Builds aiostreams-template-bg.json from aiostreams-template.json: our
// settings with Bulgarian audio first. These are the language rules of emo's
// AIOStreams variant "sofia", without Zamunda (it goes through our Prowlarr).
// After a change to the base template, regenerate and commit:
//   node stacks/stremio/files/setup/bulgarian-template.mjs
// logic.test.mjs fails while the two files disagree.

const LABEL = '{stream.languages::~Bulgarian["🇧🇬 БГ АУДИО · "||""]}';

export function bulgarianTemplate(base) {
  const template = structuredClone(base);
  const config = template.config;
  config.preferredLanguages = ["Bulgarian"];
  // Language decides first, so a dubbed copy beats a sharper undubbed one.
  config.sortCriteria.global = [
    { key: "language", direction: "desc" },
    ...config.sortCriteria.global.filter((c) => c.key !== "language"),
  ];
  // Most Bulgarian rips are not cached yet: show uncached ones, but only
  // Bulgarian, and only when something cached exists for the title.
  config.excludeUncached = false;
  // Bulgarian DVDRips rarely name a resolution.
  config.excludedResolutions = [];
  config.excludedStreamExpressions = [
    {
      expression:
        "/*Uncached, not Bulgarian*/ count(cached(streams)) > 0 ? negate(language(streams, 'Bulgarian'), uncached(streams)) : negate(streams, streams)",
      enabled: true,
    },
    {
      expression: "/*Non-Bulgarian beyond 3*/ slice(negate(language(streams, 'Bulgarian'), streams), 3)",
      enabled: true,
    },
  ];
  // Off at the source, so the de-duplicator cannot keep a torrent copy over
  // the uncached copy on the friend's service.
  for (const preset of config.presets) {
    if (preset.type === "comet" || preset.type === "stremthruTorz") preset.options.includeP2P = false;
  }
  const custom = config.formatter.definitions.custom;
  custom.name = LABEL + custom.name;
  template.metadata = {
    ...template.metadata,
    id: `${base.metadata.id}.bg`,
    name: `${base.metadata.name}, Bulgarian audio first`,
    description: `${base.metadata.description} Versions with Bulgarian audio come first and are marked 🇧🇬 БГ АУДИО.`,
    sourceUrl: base.metadata.sourceUrl.replace(".json", "-bg.json"),
  };
  return template;
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const { readFile, writeFile } = await import("node:fs/promises");
  const dir = new URL(".", import.meta.url);
  const base = JSON.parse(await readFile(new URL("aiostreams-template.json", dir), "utf8"));
  const out = new URL("aiostreams-template-bg.json", dir);
  await writeFile(out, `${JSON.stringify(bulgarianTemplate(base), null, 2)}\n`);
  console.log(`wrote ${out.pathname}`);
}
