// Tests for worker_failover.js, the outage Worker (worker.tf, spec
// specs/004-saved-pages). Each test name starts with the requirement ID it
// covers.
// Run: bun test stacks/cloudflared/modules/cloudflared/worker_failover.test.js
//
// The module is loaded the way worker.tf builds it: the Error page template,
// the Saved page bar and the causes from modules/error_page, and the host
// classes, replace their quoted placeholders, so a renamed placeholder fails
// here and not in production. HTMLRewriter is Bun's own, the same lol-html
// engine Cloudflare runs, so the Saved page bar is tested as it streams.
import { afterAll, describe, expect, test } from "bun:test";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const HOSTS = {
	"anon.viktorbarzin.me": { class: "anonymous", name: "Recipes <Tandoor>", description: 'Cook & "eat" $& more' },
	"plain.viktorbarzin.me": { class: "anonymous", name: "", description: "" },
	"fa.viktorbarzin.me": { class: "forward-auth", name: "Files", description: "Private files" },
	"never.viktorbarzin.me": { class: "never", name: "NAS", description: "LAN only" },
	"sablier.viktorbarzin.me": { class: "anonymous", name: "", description: "", waiting_page: true },
	"desc-only.viktorbarzin.me": { class: "anonymous", name: "", description: "Unnamed but described" },
	"tokens.viktorbarzin.me": { class: "anonymous", name: "{{body}} {{host}}", description: "{{headline}}" },
};

const dir = mkdtempSync(join(tmpdir(), "worker-failover-"));
afterAll(() => rmSync(dir, { recursive: true, force: true }));

const read = (path) => readFileSync(new URL(path, import.meta.url), "utf8");
const MODULE = "../../../../modules/error_page/";
const source = read("./worker_failover.js");
const page = read(`${MODULE}error_page.html`);
const savedBar = read(`${MODULE}saved_bar.html`);
const causesJson = read(`${MODULE}causes.json`);
const built = source
	.replace('"__INLINE_PAGE_JSON__"', () => JSON.stringify(page))
	.replace('"__SAVED_BAR_JSON__"', () => JSON.stringify(savedBar))
	.replace('"__CAUSES_JSON__"', () => causesJson)
	.replace('"__HOST_CLASSES_JSON__"', () => JSON.stringify(HOSTS));
const builtPath = join(dir, "worker.mjs");
writeFileSync(builtPath, built);
const worker = await import(builtPath);
const { handle } = worker;

const TEN_MB = 10 * 1024 * 1024;

// Traefik's websecure entrypoint adds this to every answer from the cluster
// (stacks/traefik middleware origin-stamp).
const FROM_CLUSTER = { "x-homelab-origin": "traefik" };

function html(body = "<html><body><h1>Hello</h1></body></html>", headers = {}) {
	return new Response(body, { status: 200, headers: { "content-type": "text/html; charset=utf-8", ...headers } });
}

function setup(origin, { marker = null, markerThrows = false } = {}) {
	const store = new Map();
	const pending = [];
	const calls = { marker: 0 };
	const deps = {
		fetch: async (req) => origin(req),
		cache: {
			match: async (key) => store.get(String(key.url ?? key))?.clone(),
			put: async (key, res) => {
				store.set(String(key.url ?? key), res);
			},
		},
		waitUntil: (p) => pending.push(p),
		marker: async () => {
			calls.marker += 1;
			if (markerThrows) throw new Error("kv down");
			return marker;
		},
		hosts: HOSTS,
	};
	return { deps, store, calls, settle: () => Promise.all(pending) };
}

const req = (host, path = "/x", init = {}) =>
	new Request(`https://${host}${path}`, {
		method: init.method ?? "GET",
		headers: { accept: "text/html,application/xhtml+xml", ...init.headers },
	});

/** Origin that is up until `down` is set, then answers `fail` (or throws). */
function switchable(fail, up = () => html()) {
	const state = { down: false };
	const origin = (r) => {
		if (!state.down) return up(r);
		if (fail === "throw") throw new Error("network");
		return new Response(`origin ${fail}`, { status: fail });
	};
	return { state, origin };
}

describe("saving copies", () => {
	test("save.html-only: a healthy GET page is stored once and passes through untouched", async () => {
		const t = setup(() => html());
		const res = await handle(req("anon.viktorbarzin.me"), t.deps);
		await t.settle();
		expect(res.status).toBe(200);
		expect(await res.text()).toContain("<h1>Hello</h1>");
		expect(t.store.size).toBe(1);
	});

	test("save.html-only: POST, no text/html Accept, Range, WebSocket, non-200, non-HTML and over 10 MB are not stored", async () => {
		const cases = [
			[req("anon.viktorbarzin.me", "/x", { method: "POST" }), () => html()],
			[req("anon.viktorbarzin.me", "/x", { headers: { accept: "application/json" } }), () => html()],
			[req("anon.viktorbarzin.me", "/x", { headers: { range: "bytes=0-10" } }), () => html()],
			[req("anon.viktorbarzin.me", "/x", { headers: { upgrade: "websocket" } }), () => html()],
			[req("anon.viktorbarzin.me"), () => new Response("<p>moved</p>", { status: 301, headers: { "content-type": "text/html", location: "/y" } })],
			[req("anon.viktorbarzin.me"), () => new Response("{}", { status: 200, headers: { "content-type": "application/json" } })],
			[req("anon.viktorbarzin.me"), () => html("a".repeat(TEN_MB + 1))],
			[req("anon.viktorbarzin.me"), () => html("<p>big</p>", { "content-length": String(TEN_MB + 1) })],
		];
		for (const [request, origin] of cases) {
			const t = setup(origin);
			await handle(request, t.deps);
			await t.settle();
			expect(t.store.size, `${request.method} ${[...request.headers].join(" ")}`).toBe(0);
		}
	});

	test("save.html-only: HEAD is never stored", async () => {
		const t = setup(() => html());
		await handle(req("anon.viktorbarzin.me", "/x", { method: "HEAD" }), t.deps);
		await t.settle();
		expect(t.store.size).toBe(0);
	});

	test("save.no-cookies: the origin's Set-Cookie is absent from the stored copy", async () => {
		const t = setup(() => html(undefined, { "set-cookie": "sid=abc; Path=/", "x-app": "kept" }));
		const res = await handle(req("anon.viktorbarzin.me"), t.deps);
		await t.settle();
		expect(res.headers.get("set-cookie")).toBe("sid=abc; Path=/");
		const [copy] = [...t.store.values()];
		expect(copy.headers.get("set-cookie")).toBeNull();
		expect(copy.headers.get("x-app")).toBe("kept");
	});

	test("save.ttl: the stored copy is kept 30 days and records when it was stored", async () => {
		const t = setup(() => html(undefined, { "cache-control": "no-store", etag: '"1"' }));
		await handle(req("anon.viktorbarzin.me"), t.deps);
		await t.settle();
		const [copy] = [...t.store.values()];
		expect(copy.headers.get("cache-control")).toBe("public, max-age=2592000");
		expect(copy.headers.get("etag")).toBeNull();
		expect(Number.isNaN(Date.parse(copy.headers.get("x-saved-at") ?? ""))).toBe(false);
	});

	test("save.anonymous-shared: a request with no cookie is stored under the shared key", async () => {
		const t = setup(() => html());
		await handle(req("anon.viktorbarzin.me", "/a?b=1"), t.deps);
		await t.settle();
		expect([...t.store.keys()]).toEqual(["https://anon.viktorbarzin.me/a?b=1&__saved=shared"]);
	});

	test("save.anonymous-shared: an Authorization header or a personal cookie stores nothing", async () => {
		for (const headers of [
			{ authorization: "Bearer x" },
			{ cookie: "sid=1" },
			{ cookie: "tsgate=ok; authentik_proxy_abc=1" },
		]) {
			const t = setup(() => html());
			await handle(req("anon.viktorbarzin.me", "/x", { headers }), t.deps);
			await t.settle();
			expect(t.store.size, JSON.stringify(headers)).toBe(0);
		}
	});

	test("save.anonymous-shared: a request with headers that can change the page for others stores nothing", async () => {
		for (const headers of [
			{ "x-forwarded-host": "evil.example" },
			{ "x-original-url": "/admin" },
			{ "x-rewrite-url": "/admin" },
			{ forwarded: "host=evil.example" },
			{ "x-forwarded-proto": "http" },
		]) {
			const t = setup(() => html());
			await handle(req("anon.viktorbarzin.me", "/x", { headers }), t.deps);
			await t.settle();
			expect(t.store.size, JSON.stringify(headers)).toBe(0);
		}
	});

	test("save.anonymous-shared: x-forwarded-proto matching the URL scheme still counts as anonymous", async () => {
		const t = setup(() => html());
		await handle(req("anon.viktorbarzin.me", "/x", { headers: { "x-forwarded-proto": "https" } }), t.deps);
		await t.settle();
		expect([...t.store.keys()]).toEqual(["https://anon.viktorbarzin.me/x?__saved=shared"]);
	});

	test("save.html-only: a Sablier waiting page (no-store on a scale-to-zero host) is not stored", async () => {
		const t = setup(() => html("<p>starting...</p>", { "cache-control": "no-store" }));
		await handle(req("sablier.viktorbarzin.me"), t.deps);
		await t.settle();
		expect(t.store.size).toBe(0);
	});

	test("save.html-only: a scale-to-zero host still stores its real pages", async () => {
		const t = setup(() => html(undefined, { "cache-control": "private, max-age=0" }));
		await handle(req("sablier.viktorbarzin.me"), t.deps);
		await t.settle();
		expect(t.store.size).toBe(1);
	});

	test("save.anonymous-shared: gate and Cloudflare cookies alone still count as anonymous", async () => {
		const t = setup(() => html());
		const cookie = "tsgate=1; tsgate_fb=2; techaro.lol-anubis-auth=3; cf_clearance=4; __cf_bm=5; _cfuvid=6";
		await handle(req("anon.viktorbarzin.me", "/x", { headers: { cookie } }), t.deps);
		await t.settle();
		expect([...t.store.keys()]).toEqual(["https://anon.viktorbarzin.me/x?__saved=shared"]);
	});

	test("save.forward-auth-keyed: the key is the sha256 of the sorted authentik_proxy_* cookies", async () => {
		const t = setup(() => html());
		const cookie = "authentik_proxy_b=2; other=x; authentik_proxy_a=1";
		await handle(req("fa.viktorbarzin.me", "/x", { headers: { cookie } }), t.deps);
		await t.settle();
		const digest = new Bun.CryptoHasher("sha256").update("authentik_proxy_a=1;authentik_proxy_b=2").digest("hex");
		expect([...t.store.keys()]).toEqual([`https://fa.viktorbarzin.me/x?__saved=${digest}`]);
	});

	test("save.forward-auth-keyed: nothing is stored without an authentik_proxy_* cookie", async () => {
		for (const headers of [{}, { cookie: "tsgate=1" }]) {
			const t = setup(() => html());
			await handle(req("fa.viktorbarzin.me", "/x", { headers }), t.deps);
			await t.settle();
			expect(t.store.size).toBe(0);
		}
	});

	test("save.allowlist-never: a never-class host stores nothing", async () => {
		const t = setup(() => html());
		await handle(req("never.viktorbarzin.me"), t.deps);
		await t.settle();
		expect(t.store.size).toBe(0);
	});

	test("save.host-classes: a host missing from the map is treated as never", async () => {
		const t = setup(() => html());
		await handle(req("missing.viktorbarzin.me"), t.deps);
		await handle(req("constructor"), t.deps);
		await t.settle();
		expect(t.store.size).toBe(0);
	});

	test("save.host-classes: the built module carries the host map from Terraform", async () => {
		expect(built).not.toContain("__HOST_CLASSES_JSON__");
		expect(built).not.toContain("__INLINE_PAGE_JSON__");
		expect(built).not.toContain("__SAVED_BAR_JSON__");
		expect(built).not.toContain("__CAUSES_JSON__");
		const store = new Map();
		const pending = [];
		const original = { fetch: globalThis.fetch, caches: globalThis.caches };
		globalThis.fetch = async () => html();
		globalThis.caches = {
			default: {
				match: async (key) => store.get(String(key.url ?? key))?.clone(),
				put: async (key, res) => {
					store.set(String(key.url ?? key), res);
				},
			},
		};
		try {
			const env = { MAINTENANCE: { get: async () => null } };
			const ctx = { waitUntil: (p) => pending.push(p) };
			await worker.default.fetch(req("anon.viktorbarzin.me"), env, ctx);
			await worker.default.fetch(req("missing.viktorbarzin.me"), env, ctx);
			await Promise.all(pending);
		} finally {
			globalThis.fetch = original.fetch;
			globalThis.caches = original.caches;
		}
		expect([...store.keys()]).toEqual(["https://anon.viktorbarzin.me/x?__saved=shared"]);
	});
});

describe("serving copies", () => {
	for (const fail of [530, 521, 522, 523, 502, 503, 504, "throw"]) {
		test(`serve.statuses: a stored copy answers ${fail} as 200 with x-failover: saved`, async () => {
			const s = switchable(fail);
			const t = setup(s.origin);
			await handle(req("anon.viktorbarzin.me"), t.deps);
			await t.settle();
			s.state.down = true;
			const res = await handle(req("anon.viktorbarzin.me", "/x", { headers: { cookie: "sid=1" } }), t.deps);
			expect(res.status).toBe(200);
			expect(res.headers.get("x-failover")).toBe("saved");
			expect(res.headers.get("cache-control")).toBe("no-store");
			expect(await res.text()).toContain("<h1>Hello</h1>");
			expect(t.calls.marker).toBe(0);
		});
	}

	test("serve.statuses: HEAD gets the copy's headers with no body and stores nothing", async () => {
		const s = switchable(530);
		const t = setup(s.origin);
		await handle(req("anon.viktorbarzin.me"), t.deps);
		await t.settle();
		s.state.down = true;
		const before = t.store.size;
		const res = await handle(req("anon.viktorbarzin.me", "/x", { method: "HEAD" }), t.deps);
		await t.settle();
		expect(res.status).toBe(200);
		expect(res.headers.get("x-failover")).toBe("saved");
		expect(res.body).toBeNull();
		expect(t.store.size).toBe(before);
	});

	test("serve.outage-page: unreachable with no copy gives 503 with the site's name and description, escaped", async () => {
		for (const fail of [530, 521, 522, 523, "throw"]) {
			const s = switchable(fail);
			s.state.down = true;
			const t = setup(s.origin);
			const res = await handle(req("anon.viktorbarzin.me", "/never-seen"), t.deps);
			expect(res.status, String(fail)).toBe(503);
			expect(res.headers.get("x-failover")).toBe("outage");
			expect(res.headers.get("retry-after")).toBe("120");
			expect(res.headers.get("content-type")).toContain("text/html");
			const body = await res.text();
			expect(body).toContain("Recipes &lt;Tandoor&gt;");
			expect(body).toContain("Cook &amp; &quot;eat&quot; $&amp; more");
			expect(body).not.toContain("<Tandoor>");
			expect(body).not.toContain("{{");
			expect(t.calls.marker).toBe(0);
		}
	});

	test("serve.outage-page: a host without a name gets the shared page", async () => {
		const t = setup(() => new Response("x", { status: 530 }));
		const res = await handle(req("plain.viktorbarzin.me"), t.deps);
		expect(res.status).toBe(503);
		const body = await res.text();
		expect(body).toContain("viktorbarzin.me");
		expect(body).not.toContain("{{");
		expect(body).not.toContain("mx2");
	});

	test("serve.outage-page: the page keeps the live status script from mx2's gatus", async () => {
		const t = setup(() => new Response("x", { status: 530 }));
		const body = await (await handle(req("plain.viktorbarzin.me"), t.deps)).text();
		expect(body).toContain("https://status.viktorbarzin.me/api/v1/endpoints/statuses");
	});

	test("serve.outage-page: HEAD gets the outage status with no body", async () => {
		const t = setup(() => new Response("x", { status: 530 }));
		const res = await handle(req("anon.viktorbarzin.me", "/x", { method: "HEAD" }), t.deps);
		expect(res.status).toBe(503);
		expect(res.body).toBeNull();
	});

	test("serve.5xx-passthrough: 502-504 with no copy pass through when no window is open", async () => {
		for (const status of [502, 503, 504]) {
			const t = setup(() => new Response("app error", { status, headers: { "x-app": "1", ...FROM_CLUSTER } }));
			const res = await handle(req("anon.viktorbarzin.me", "/never-seen"), t.deps);
			expect(res.status).toBe(status);
			expect(res.headers.get("x-app")).toBe("1");
			expect(await res.text()).toBe("app error");
			expect(t.calls.marker).toBe(1);
		}
	});

	test("serve.5xx-passthrough: 502-504 with no copy give the outage page while the marker is set", async () => {
		for (const status of [502, 503, 504]) {
			const t = setup(() => new Response("app error", { status, headers: FROM_CLUSTER }), { marker: "true" });
			const res = await handle(req("anon.viktorbarzin.me", "/never-seen"), t.deps);
			expect(res.status).toBe(503);
			expect(res.headers.get("x-failover")).toBe("outage");
			expect(t.calls.marker).toBe(1);
		}
	});

	test("serve.edge-5xx-unreachable: a 502-504 without the cluster header gives the outage page, with no marker read", async () => {
		for (const status of [502, 503, 504]) {
			const t = setup(() => new Response("<title>502: Bad gateway</title>", { status, headers: { "content-type": "text/html" } }));
			const res = await handle(req("anon.viktorbarzin.me", "/never-seen"), t.deps);
			expect(res.status, String(status)).toBe(503);
			expect(res.headers.get("x-failover")).toBe("outage");
			expect(await res.text()).toContain("Recipes &lt;Tandoor&gt;");
			expect(t.calls.marker).toBe(0);
		}
	});

	test("serve.edge-5xx-unreachable: a 502 without the cluster header still gets the stored copy", async () => {
		const s = switchable(502);
		const t = setup(s.origin);
		await handle(req("anon.viktorbarzin.me"), t.deps);
		await t.settle();
		s.state.down = true;
		const res = await handle(req("anon.viktorbarzin.me"), t.deps);
		expect(res.status).toBe(200);
		expect(res.headers.get("x-failover")).toBe("saved");
	});

	test("serve.edge-5xx-unreachable: machine clients still get the 502 as it was", async () => {
		const t = setup(() => new Response("bad gateway", { status: 502 }));
		const res = await handle(req("anon.viktorbarzin.me", "/x", { headers: { accept: "application/json" } }), t.deps);
		expect(res.status).toBe(502);
		expect(await res.text()).toBe("bad gateway");
	});

	test("serve.5xx-passthrough: a failed marker read passes the origin response through", async () => {
		const t = setup(() => new Response("app error", { status: 502, headers: FROM_CLUSTER }), { markerThrows: true });
		const res = await handle(req("anon.viktorbarzin.me", "/never-seen"), t.deps);
		expect(res.status).toBe(502);
		expect(await res.text()).toBe("app error");
	});

	test("serve.5xx-passthrough: the marker is read on no other path", async () => {
		const paths = [
			[() => html(), req("anon.viktorbarzin.me")],
			[() => new Response("x", { status: 500 }), req("anon.viktorbarzin.me")],
			[() => new Response("x", { status: 404 }), req("anon.viktorbarzin.me")],
			[() => new Response("x", { status: 530 }), req("anon.viktorbarzin.me")],
			[() => new Response("x", { status: 502 }), req("anon.viktorbarzin.me")],
			[() => new Response("x", { status: 502 }), req("anon.viktorbarzin.me", "/x", { headers: { accept: "application/json" } })],
			[() => new Response("x", { status: 502 }), req("anon.viktorbarzin.me", "/x", { method: "POST" })],
		];
		for (const [origin, request] of paths) {
			const t = setup(origin, { marker: "true" });
			await handle(request, t.deps);
			await t.settle();
			expect(t.calls.marker).toBe(0);
		}
	});

	test("serve.machine-passthrough: non-browsable failures get the origin response or a synthesized 530", async () => {
		const t = setup(() => new Response("tunnel down", { status: 530 }));
		const api = await handle(req("anon.viktorbarzin.me", "/api", { headers: { accept: "application/json" } }), t.deps);
		expect(api.status).toBe(530);
		expect(await api.text()).toBe("tunnel down");
		const post = await handle(req("anon.viktorbarzin.me", "/x", { method: "POST" }), t.deps);
		expect(post.status).toBe(530);
		const ws = await handle(req("anon.viktorbarzin.me", "/x", { headers: { upgrade: "websocket" } }), t.deps);
		expect(ws.status).toBe(530);

		const thrown = setup(() => {
			throw new Error("network");
		});
		const res = await handle(req("anon.viktorbarzin.me", "/api", { headers: { accept: "*/*" } }), thrown.deps);
		expect(res.status).toBe(530);
		expect(res.headers.get("x-failover")).toBe("none");
	});

	test("serve.machine-passthrough: healthy and app-error responses pass through untouched", async () => {
		for (const status of [200, 404, 500]) {
			const t = setup(() => new Response("body", { status, headers: { "content-type": "application/json" } }));
			const res = await handle(req("anon.viktorbarzin.me", "/x", { headers: { accept: "application/json" } }), t.deps);
			expect(res.status).toBe(status);
			expect(res.headers.get("x-failover")).toBeNull();
		}
	});
});

/** The page a host gets when its origin is unreachable and it has no copy. */
async function outageBody(host, method = "GET") {
	const t = setup(() => new Response("x", { status: 530 }));
	const res = await handle(req(host, "/never-seen", { method }), t.deps);
	return { res, body: method === "HEAD" ? "" : await res.text() };
}

describe("error page", () => {
	test("look.one-template: the outage page is the shared template with its tokens filled", async () => {
		const { body } = await outageBody("anon.viktorbarzin.me");
		const style = page.match(/<style>[\s\S]*?<\/style>/)?.[0] ?? "";
		const script = page.match(/<script>[\s\S]*?<\/script>/)?.[0] ?? "";
		expect(style.length).toBeGreaterThan(100);
		expect(body).toContain(style);
		expect(body).toContain(script);
		expect(body).not.toMatch(/\{\{\w+\}\}/);
	});

	test("words.per-cause: the outage page has the Outage headline, body and red dot", async () => {
		const { res, body } = await outageBody("anon.viktorbarzin.me");
		expect(res.status).toBe(503);
		const headline = "Recipes &lt;Tandoor&gt; can&#39;t be reached right now";
		expect(body).toContain(`<title>${headline}</title>`);
		expect(body).toMatch(new RegExp(`<h1><span class="pulse red"></span>${headline}</h1>`));
		expect(body).toContain("Try again in a few minutes. Pages you opened before may still load from a saved copy.");
		expect(body).toContain('<p class="about">Cook &amp; &quot;eat&quot; $&amp; more</p>');
	});

	test("look.code-and-time: the outage page names its status code and the time it was made", async () => {
		const before = Date.now();
		const { body } = await outageBody("anon.viktorbarzin.me");
		const after = Date.now();
		expect(body).toMatch(/<small[^>]*>Error 503/);
		const made = body.match(/datetime="([^"]+)"/)?.[1] ?? "";
		expect(made).toMatch(/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$/);
		expect(Date.parse(made)).toBeGreaterThanOrEqual(before);
		expect(Date.parse(made)).toBeLessThanOrEqual(after);
	});

	test("words.no-homelab-claim: the outage page does not say the homelab, a server or the cluster is down", async () => {
		for (const host of ["anon.viktorbarzin.me", "plain.viktorbarzin.me"]) {
			const { body } = await outageBody(host);
			expect(body.toLowerCase()).not.toMatch(/homelab|server|cluster/);
		}
	});

	test("site.fallback: a host with no name, or missing from the map, gets the shared name and no description", async () => {
		for (const host of ["plain.viktorbarzin.me", "desc-only.viktorbarzin.me", "missing.viktorbarzin.me"]) {
			const { body } = await outageBody(host);
			expect(body, host).toContain("<title>viktorbarzin.me can&#39;t be reached right now</title>");
			expect(body, host).toContain('<p class="about"></p>');
			expect(body, host).not.toContain("Unnamed but described");
		}
	});

	test("site.fallback: a name or description holding a token is shown as typed, never expanded", async () => {
		const { body } = await outageBody("tokens.viktorbarzin.me");
		expect(body).toContain("<title>{{body}} {{host}} can&#39;t be reached right now</title>");
		expect(body).toContain('<p class="about">{{headline}}</p>');
		expect(body).not.toContain("tokens.viktorbarzin.me");
	});

	test("status.list-on-5xx: the outage page shows the live service list", async () => {
		const { body } = await outageBody("plain.viktorbarzin.me");
		expect(body).toContain('<main data-status-list="1">');
		expect(body).toContain("https://status.viktorbarzin.me/api/v1/endpoints/statuses");
	});
});

const PAGE = '<!doctype html><html lang="en"><head><title>Tandoor</title></head><body class="app"><h1>Hello</h1></body></html>';

/** Store PAGE for host, take the origin down, and load it again. */
async function savedLoad(host, { headers = {}, method = "GET", copyHeaders = {} } = {}) {
	const s = switchable(530, () => html(PAGE, copyHeaders));
	const t = setup(s.origin);
	await handle(req(host), t.deps);
	await t.settle();
	s.state.down = true;
	const res = await handle(req(host, "/x", { method, headers }), t.deps);
	return { res, t };
}

/** SHA-256 CSP source of the bar's one <tag> block. */
function barHash(tag) {
	const text = savedBar.match(new RegExp(`<${tag}>([\\s\\S]*?)</${tag}>`))?.[1] ?? "";
	return `'sha256-${new Bun.CryptoHasher("sha256").update(text).digest("base64")}'`;
}

describe("saved page bar", () => {
	test("saved.bar: a Saved page starts with the bar right after <body> and the rest is unchanged", async () => {
		const { res } = await savedLoad("anon.viktorbarzin.me");
		expect(res.status).toBe(200);
		expect(res.headers.get("x-failover")).toBe("saved");
		const body = await res.text();
		const open = '<body class="app">';
		const start = body.indexOf(open) + open.length;
		const rest = body.indexOf("<h1>Hello</h1>");
		const bar = body.slice(start, rest);
		expect(bar.length).toBeGreaterThan(100);
		expect(body.slice(0, start) + body.slice(rest)).toBe(PAGE);
		expect(bar).toContain("Recipes &lt;Tandoor&gt; can't be reached right now, so this page may be out of date and its buttons may not work.");
		expect(bar).not.toMatch(/\{\{\w+\}\}/);
	});

	test("saved.bar: the bar carries the time the copy was stored", async () => {
		const before = Date.now();
		const { res } = await savedLoad("anon.viktorbarzin.me");
		const stored = res.headers.get("x-saved-at") ?? "";
		expect(Date.parse(stored)).toBeGreaterThanOrEqual(before);
		expect(await res.text()).toContain(`data-at="${stored}"`);
	});

	test("saved.bar: a copy stored without x-saved-at gets the bar with no time", async () => {
		const t = setup(() => new Response("x", { status: 530 }));
		t.store.set("https://anon.viktorbarzin.me/x?__saved=shared", html(PAGE));
		const res = await handle(req("anon.viktorbarzin.me"), t.deps);
		const body = await res.text();
		expect(body).toContain('data-at=""');
		expect(body).toContain("Saved copy.");
	});

	test("saved.bar: a host with no name gets the shared name in the bar", async () => {
		const { res } = await savedLoad("plain.viktorbarzin.me");
		expect(await res.text()).toContain("viktorbarzin.me can't be reached right now, so this page");
	});

	test("saved.bar: HEAD gets the Saved page headers with no body", async () => {
		const { res } = await savedLoad("anon.viktorbarzin.me", { method: "HEAD" });
		expect(res.status).toBe(200);
		expect(res.headers.get("x-failover")).toBe("saved");
		expect(res.body).toBeNull();
	});

	test("saved.bar: the copy's CSP gains the bar's style and script hashes, and nothing else changes", async () => {
		const script = barHash("script");
		const style = barHash("style");
		const cases = [
			[
				"default-src 'self'; script-src 'self' 'nonce-abc'",
				`default-src 'self'; script-src 'self' 'nonce-abc' ${script}; style-src 'self' ${style}`,
			],
			["script-src 'none'; style-src 'none'", `script-src ${script}; style-src ${style}`],
			// 'unsafe-inline' already lets the bar run; a hash would turn it off for the app.
			["script-src 'self' 'unsafe-inline'; style-src 'unsafe-inline'", "script-src 'self' 'unsafe-inline'; style-src 'unsafe-inline'"],
			// A directive the bar is not governed by is left alone, and so is a policy with none.
			["frame-ancestors 'none'", "frame-ancestors 'none'"],
			[
				"script-src-elem 'self'; style-src-elem 'self'; img-src *",
				`script-src-elem 'self' ${script}; style-src-elem 'self' ${style}; img-src *`,
			],
			[
				"default-src 'self', script-src 'sha256-app'",
				`default-src 'self'; script-src 'self' ${script}; style-src 'self' ${style}, script-src 'sha256-app' ${script}`,
			],
		];
		for (const [policy, expected] of cases) {
			const { res } = await savedLoad("anon.viktorbarzin.me", {
				copyHeaders: { "content-security-policy": policy, "content-security-policy-report-only": policy },
			});
			expect(res.headers.get("content-security-policy"), policy).toBe(expected);
			expect(res.headers.get("content-security-policy-report-only"), policy).toBe(expected);
		}
	});
});

describe("privacy", () => {
	test("outcome.no-private-leak: a forward-auth copy is served only to the same cookie value", async () => {
		const s = switchable(530, () => html("<p>secret of alice</p>"));
		const t = setup(s.origin);
		await handle(req("fa.viktorbarzin.me", "/me", { headers: { cookie: "authentik_proxy_x=alice" } }), t.deps);
		await t.settle();
		s.state.down = true;

		const same = await handle(req("fa.viktorbarzin.me", "/me", { headers: { cookie: "authentik_proxy_x=alice; tsgate=1" } }), t.deps);
		expect(same.headers.get("x-failover")).toBe("saved");
		expect(await same.text()).toContain("secret of alice");

		for (const headers of [{ cookie: "authentik_proxy_x=bob" }, {}, { cookie: "tsgate=1" }]) {
			const res = await handle(req("fa.viktorbarzin.me", "/me", { headers }), t.deps);
			expect(res.headers.get("x-failover"), JSON.stringify(headers)).toBe("outage");
			expect(await res.text()).not.toContain("secret of alice");
		}
	});

	test("outcome.no-private-leak: a forward-auth host never reads the shared key", async () => {
		const t = setup(() => new Response("x", { status: 530 }));
		t.store.set("https://fa.viktorbarzin.me/me?__saved=shared", html("<p>planted</p>"));
		const res = await handle(req("fa.viktorbarzin.me", "/me?__saved=shared"), t.deps);
		expect(res.headers.get("x-failover")).toBe("outage");
	});
});

describe("maintenance marker probe", () => {
	const probe = (host = "test-failover.viktorbarzin.me") =>
		new Request(`https://${host}/.well-known/maintenance-window`, { headers: { accept: "*/*" } });

	test("ops.window-alert: 200 while the marker is set, without calling the origin", async () => {
		const { deps, calls } = setup(() => {
			throw new Error("origin must not be called");
		}, { marker: "true" });
		const res = await handle(probe(), deps);
		expect(res.status).toBe(200);
		expect(await res.text()).toContain("open");
		expect(calls.marker).toBe(1);
	});

	test("ops.window-alert: 404 while the marker is absent", async () => {
		const { deps } = setup(() => html(), { marker: null });
		const res = await handle(probe(), deps);
		expect(res.status).toBe(404);
	});

	test("ops.window-alert: 503 when Workers KV cannot be read", async () => {
		const { deps } = setup(() => html(), { markerThrows: true });
		const res = await handle(probe(), deps);
		expect(res.status).toBe(503);
	});

	test("serve.5xx-passthrough: the probe path on any other host goes to the origin and reads no marker", async () => {
		const { deps, calls } = setup(() => html("<p>app</p>"), { marker: "true" });
		const res = await handle(probe("anon.viktorbarzin.me"), deps);
		expect(res.status).toBe(200);
		expect(await res.text()).toBe("<p>app</p>");
		expect(calls.marker).toBe(0);
	});
});
