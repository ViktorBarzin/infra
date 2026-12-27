// Tests for the shared Error page template and its words (spec
// specs/009-error-pages). Each test name starts with the requirement ID it
// covers. The renderers are tested where they live: the outage Worker in
// stacks/cloudflared/modules/cloudflared/worker_failover.test.js and the
// error-page Traefik plugin in its own Go tests.
// Run: bun test modules/error_page/error_page.test.js
import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";

const read = (path) => readFileSync(new URL(path, import.meta.url), "utf8");

const template = read("./error_page.html");
const savedBar = read("./saved_bar.html");
const causes = JSON.parse(read("./causes.json"));
const spec = read("../../specs/009-error-pages/spec.md");

const TOKENS = ["title", "headline", "body", "site_description", "dot", "status_code", "rendered_at", "status_list"];

/** The words.per-cause table of spec.md, as causes.json should hold it. */
function specCauses() {
	const start = spec.indexOf("- **words.per-cause**");
	const rows = spec
		.slice(start)
		.split("\n")
		.filter((line) => /^\s*\| [A-Z]/.test(line))
		.slice(1)
		.map((line) =>
			line
				.trim()
				.slice(1, -1)
				.split("|")
				.map((cell) => cell.trim().replaceAll("`<Site>`", "{{site}}").replaceAll("`<host>`", "{{host}}")),
		);
	return rows.map(([cause, status, headline, body, dot]) => ({
		key: cause === "Outage" ? "outage" : status,
		status: Number(status),
		headline,
		body,
		dot,
		status_list: Number(status) >= 500,
	}));
}

describe("template", () => {
	test("look.one-template: the page holds every shared token and no other", () => {
		const found = new Set([...template.matchAll(/\{\{(\w+)\}\}/g)].map((m) => m[1]));
		expect([...found].sort()).toEqual([...TOKENS].sort());
	});

	test("look.one-template: the saved bar holds only the site and saved_at tokens", () => {
		const found = new Set([...savedBar.matchAll(/\{\{(\w+)\}\}/g)].map((m) => m[1]));
		expect([...found].sort()).toEqual(["saved_at", "site"]);
	});

	test("look.one-template: the page and the bar load no external asset", () => {
		for (const html of [template, savedBar]) {
			expect(html).not.toMatch(/<(link|img|iframe)\b/i);
			expect(html).not.toMatch(/<script[^>]+src=/i);
			expect(html).not.toMatch(/url\(/i);
		}
	});

	test("look.code-and-time: the small print names the status code and the time it was made", () => {
		expect(template).toMatch(/<small[^>]*>Error \{\{status_code\}\}/);
		expect(template).toContain('datetime="{{rendered_at}}"');
	});

	test("look.one-template: the bar's style and script carry no token, so their CSP hashes are fixed", () => {
		for (const tag of ["style", "script"]) {
			const blocks = [...savedBar.matchAll(new RegExp(`<${tag}>([\\s\\S]*?)</${tag}>`, "g"))];
			expect(blocks.length, tag).toBe(1);
			expect(blocks[0][1]).not.toContain("{{");
		}
		expect(savedBar).not.toMatch(/\sstyle=/);
	});

	test("words.english: no em or en dash in the page, the bar or the words", () => {
		for (const text of [template, savedBar, JSON.stringify(causes)]) {
			expect(text).not.toMatch(/[\u2013\u2014]/);
		}
	});

	test("words.no-homelab-claim: neither the page, the bar nor the words name the homelab, a server or the cluster", () => {
		for (const text of [template, savedBar, JSON.stringify(causes)]) {
			expect(text.toLowerCase()).not.toMatch(/\b(homelab|server|cluster)\b/);
		}
	});
});

describe("causes", () => {
	test("words.per-cause: causes.json holds exactly the words of the spec table", () => {
		const expected = specCauses();
		expect(expected.length).toBe(7);
		expect(causes).toEqual(expected);
	});

	test("status.list-on-5xx: the outage and 500-504 causes show the service list, 403 and 404 do not", () => {
		const shown = Object.fromEntries(causes.map((c) => [c.key, c.status_list]));
		expect(shown).toEqual({ outage: true, 500: true, 502: true, 503: true, 504: true, 403: false, 404: false });
	});

	test("words.per-cause: every dot is one the template styles", () => {
		for (const { dot } of causes) {
			expect(["red", "amber", "grey"]).toContain(dot);
			expect(template).toContain(`.${dot}{`);
		}
	});
});
