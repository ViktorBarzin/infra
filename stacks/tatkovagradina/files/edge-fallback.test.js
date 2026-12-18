// Tests for edge-fallback.js, the shop's outage Worker (edge-worker.tf).
// Run: bun test stacks/tatkovagradina/files/edge-fallback.test.js
import { describe, expect, test } from "bun:test";

import { BANNER_TEXT, FULL_LOAD_SCRIPT, handle, lastGoodKey, withoutAdTags } from "./edge-fallback.js";

const SHARED = "public, max-age=0, s-maxage=300";

function page(body = "<html><body><h1>Мед</h1></body></html>", headers = {}) {
	return new Response(body, {
		status: 200,
		headers: { "content-type": "text/html; charset=utf-8", "cache-control": SHARED, ...headers },
	});
}

function setup(origin) {
	const store = new Map();
	const pending = [];
	const deps = {
		fetch: async (req) => origin(req),
		cache: {
			match: async (key) => store.get(String(key.url ?? key))?.clone(),
			put: async (key, res) => {
				store.set(String(key.url ?? key), res);
			},
		},
		waitUntil: (p) => pending.push(p),
	};
	return { deps, store, settle: () => Promise.all(pending) };
}

const get = (path, init = {}) =>
	new Request(`https://tatkovagradina.com${path}`, {
		headers: { accept: "text/html", ...init.headers },
		method: init.method ?? "GET",
	});

describe("edge-fallback", () => {
	test("a healthy shared page passes through untouched and its copy is kept 30 days", async () => {
		const t = setup(() => page());
		const res = await handle(get("/products/med"), t.deps);
		await t.settle();
		expect(res.status).toBe(200);
		expect(await res.text()).toContain("<h1>Мед</h1>");
		const kept = t.store.get(lastGoodKey(new URL("https://tatkovagradina.com/products/med")));
		expect(kept).toBeDefined();
		expect(kept.headers.get("cache-control")).toBe("public, max-age=2592000");
		expect(await kept.text()).toContain("<h1>Мед</h1>");
	});

	test("private answers, POSTs, personal requests and errors are never kept", async () => {
		const t = setup(() => page(undefined, { "cache-control": "private, no-store" }));
		await handle(get("/checkout"), t.deps);
		const t2 = setup(() => page());
		await handle(get("/cart", { method: "POST" }), t2.deps);
		await handle(get("/", { headers: { cookie: "lang=en" } }), t2.deps);
		await handle(get("/", { headers: { cookie: "__Host-tatkovagradina.session_token=x" } }), t2.deps);
		await handle(get("/", { headers: { cookie: "tg_customer.session_token=x" } }), t2.deps);
		const t3 = setup(() => new Response("boom", { status: 500, headers: { "cache-control": SHARED } }));
		await handle(get("/"), t3.deps);
		await Promise.all([t.settle(), t2.settle(), t3.settle()]);
		expect(t.store.size + t2.store.size + t3.store.size).toBe(0);
	});

	test("the consent and analytics cookies do not make a request personal", async () => {
		const t = setup(() => page());
		await handle(get("/", { headers: { cookie: "tg_consent=v1-s1-m1; lang=bg; rybbit=x" } }), t.deps);
		await t.settle();
		expect(t.store.size).toBe(1);
	});

	test("while the server is unreachable a kept page is served with the banner, never kept by a browser", async () => {
		let down = false;
		const t = setup(() => (down ? new Response("<!DOCTYPE html>1033", { status: 530 }) : page()));
		await handle(get("/products/med"), t.deps);
		await t.settle();
		down = true;
		const res = await handle(get("/products/med"), t.deps);
		expect(res.status).toBe(200);
		expect(res.headers.get("cache-control")).toBe("no-store");
		expect(res.headers.get("x-tg-fallback")).toBe("last-good");
		const body = await res.text();
		expect(body).toContain("<h1>Мед</h1>");
		expect(body).toContain(BANNER_TEXT);
		// Before the shop's markup, so it is in place before the shop's code runs.
		expect(body.indexOf(FULL_LOAD_SCRIPT)).toBeGreaterThan(-1);
		expect(body.indexOf(FULL_LOAD_SCRIPT)).toBeLessThan(body.indexOf("<h1>"));
	});

	test("the full-load script listens on window in the capture phase for links and GET forms", () => {
		expect(FULL_LOAD_SCRIPT).toContain('addEventListener("click"');
		expect(FULL_LOAD_SCRIPT).toContain('addEventListener("submit"');
		expect(FULL_LOAD_SCRIPT.match(/},true\)/g)?.length).toBe(2);
		expect(FULL_LOAD_SCRIPT).toContain("location.assign(u.href)");
	});

	test("every origin failure counts: 5xx from the server or the edge, and a fetch that threw", async () => {
		for (const fail of [500, 502, 503, 504, 521, 522, 523, 524, 530, "throw"]) {
			let down = false;
			const t = setup(() => {
				if (!down) return page();
				if (fail === "throw") throw new Error("network");
				return new Response("x", { status: fail });
			});
			await handle(get("/"), t.deps);
			await t.settle();
			down = true;
			const res = await handle(get("/"), t.deps);
			expect(res.headers.get("x-tg-fallback"), String(fail)).toBe("last-good");
		}
	});

	test("a copy keeps the headers the browser reads, such as x-tss-serialized, and drops caching ones", async () => {
		const t = setup(() =>
			page("<html><body></body></html>", {
				"x-tss-serialized": "true",
				"x-robots-tag": "noindex, nofollow",
				etag: 'W/"1"',
				"content-encoding": "br",
				"cf-cache-status": "HIT",
				age: "12",
			}),
		);
		await handle(get("/"), t.deps);
		await t.settle();
		const kept = t.store.get(lastGoodKey(new URL("https://tatkovagradina.com/")));
		expect(kept.headers.get("x-tss-serialized")).toBe("true");
		expect(kept.headers.get("x-robots-tag")).toBe("noindex, nofollow");
		expect(kept.headers.get("content-type")).toBe("text/html; charset=utf-8");
		for (const name of ["etag", "content-encoding", "cf-cache-status", "age"])
			expect(kept.headers.get(name), name).toBeNull();
	});

	test("a server-function read is served from its copy too, without the banner", async () => {
		let down = false;
		const read = () =>
			new Response('{"t":1}', {
				headers: {
					"content-type": "application/x-tss-framed; v=1",
					"x-tss-serialized": "true",
					"cache-control": SHARED,
				},
			});
		const t = setup(() => (down ? new Response("x", { status: 530 }) : read()));
		const req = () => get("/_serverFn/abc?payload=1", { headers: { accept: "application/x-tss-framed" } });
		await handle(req(), t.deps);
		await t.settle();
		down = true;
		const res = await handle(req(), t.deps);
		expect(res.status).toBe(200);
		expect(res.headers.get("x-tss-serialized")).toBe("true");
		expect(await res.text()).toBe('{"t":1}');
	});

	test("with no copy, a browser gets the shop's unavailable page; other clients get the failure as it was", async () => {
		const t = setup(() => new Response("<!DOCTYPE html>1033", { status: 530 }));
		const res = await handle(get("/products/never-seen"), t.deps);
		expect(res.status).toBe(503);
		expect(res.headers.get("retry-after")).toBe("120");
		expect(res.headers.get("x-tg-fallback")).toBe("unavailable");
		expect(await res.text()).toContain("Таткова Градина");
		const api = await handle(get("/_serverFn/x", { headers: { accept: "application/x-tss-framed" } }), t.deps);
		expect(api.status).toBe(530);
		const post = await handle(get("/_serverFn/x", { method: "POST" }), t.deps);
		expect(post.status).toBe(530);
	});

	test("a personal request is not answered from the shared copy while the server is down", async () => {
		let down = false;
		const t = setup(() => (down ? new Response("x", { status: 530 }) : page()));
		await handle(get("/"), t.deps);
		await t.settle();
		down = true;
		const res = await handle(get("/", { headers: { cookie: "lang=en" } }), t.deps);
		expect(res.headers.get("x-tg-fallback")).toBe("unavailable");
	});

	test("a 4xx passes through and changes no copy", async () => {
		const t = setup(() => new Response("nope", { status: 404 }));
		const res = await handle(get("/nope"), t.deps);
		expect(res.status).toBe(404);
		expect(res.headers.get("x-tg-fallback")).toBeNull();
	});

	test("ad-click tags leave the address the edge and the server see; the shop's own parameters stay", () => {
		const clean = (u) => withoutAdTags(new URL(u)).toString();
		expect(clean("https://tatkovagradina.com/products/med?fbclid=IwAR1&utm_source=fb&utm_campaign=x")).toBe(
			"https://tatkovagradina.com/products/med",
		);
		for (const tag of ["gclid", "gbraid", "wbraid", "dclid", "msclkid", "ttclid", "twclid", "igshid", "li_fat_id", "mc_cid", "mc_eid", "_gl", "yclid", "utm_content", "UTM_Medium"])
			expect(clean(`https://tatkovagradina.com/?${tag}=1`), tag).toBe("https://tatkovagradina.com/");
		expect(clean("https://tatkovagradina.com/search?q=%D0%BC%D0%B5%D0%B4&gclid=1")).toBe(
			"https://tatkovagradina.com/search?q=%D0%BC%D0%B5%D0%B4",
		);
		expect(clean("https://tatkovagradina.com/collections/meso?sort=price-asc&page=2")).toBe(
			"https://tatkovagradina.com/collections/meso?sort=price-asc&page=2",
		);
	});

	test("two ad clicks with different tags share one edge request and one copy", async () => {
		const asked = [];
		let down = false;
		const t = setup((req) => {
			asked.push(req.url);
			return down ? new Response("x", { status: 530 }) : page();
		});
		await handle(get("/products/med?fbclid=AAA&utm_source=fb"), t.deps);
		await handle(get("/products/med?fbclid=BBB"), t.deps);
		await t.settle();
		expect(asked).toEqual(["https://tatkovagradina.com/products/med", "https://tatkovagradina.com/products/med"]);
		expect(t.store.size).toBe(1);
		down = true;
		const res = await handle(get("/products/med?gclid=CCC"), t.deps);
		expect(res.headers.get("x-tg-fallback")).toBe("last-good");
	});

	test("a POST keeps its address as sent", async () => {
		const asked = [];
		const t = setup((req) => {
			asked.push(req.url);
			return new Response("ok", { status: 200 });
		});
		await handle(get("/_serverFn/x?utm_source=fb", { method: "POST" }), t.deps);
		expect(asked).toEqual(["https://tatkovagradina.com/_serverFn/x?utm_source=fb"]);
	});
});
