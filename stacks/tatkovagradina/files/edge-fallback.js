/**
 * The shop's outage Worker (stacks/tatkovagradina/edge-worker.tf), on the
 * storefront paths of the shop's hosts in Ivan's tatkovagradina.com zone.
 *
 * Every request goes on to Cloudflare's cache and the server as before. A
 * page or server-function read the server marks shared (Cache-Control
 * public with s-maxage, viktor/tatkovagradina spec 001 cache.edge-pages)
 * is also copied into this colo's cache for 30 days, under its own key. A
 * purge of the shop's Cache-Tag does not touch these copies: Cloudflare
 * strips Cache-Tag before the Worker sees the answer.
 *
 * When the server cannot answer (a 5xx from the server or Traefik, a
 * Cloudflare 52x or 530 such as a tunnel with no connector, or a fetch that
 * threw), the request gets its copy: an HTML page with a banner that orders
 * are paused, a read as it was. Without a copy a browser gets the shop's
 * unavailable page (503, Retry-After), and any other client the failure as
 * it was, so the shop's reload-once (cache.unreachable-reload) asks for
 * the page itself. Measured 2026-12-18 (infra#307): with the tunnel down,
 * Cloudflare served its fresh copies and answered 530 once a catalog edit's
 * purge dropped them. Its docs list only an origin 500-504 for
 * stale-if-error, not the 530 a tunnel with no connector gives.
 *
 * A page served from its copy also gets a small script that turns a click
 * on a same-site link, and a GET form, into a full page load. A client-side
 * step would call server functions the Worker may hold no copy of (the
 * outage test showed one crash the page); a full load asks for a page,
 * which has a copy or gets the unavailable page. The shop's CSP is only
 * frame-ancestors, so the inline script runs.
 *
 * Ad-click tags (fbclid, gclid, utm_* and the like) are taken off a GET's
 * address before the edge and the server see it, and off the copy's key:
 * each click carries a unique tag, so every ad visitor missed Cloudflare's
 * cache and had no copy in an outage (measured 2026-12-18). The shop's
 * server never reads them; the browser keeps its address, so the
 * analytics and the pixel still read them there.
 *
 * Requests with a personal cookie (English, a signed-in admin or Customer)
 * are never copied nor answered from a copy, as the shop's own edge rules
 * say (cache.personal-requests).
 */

export const KEEP_SECONDS = 30 * 86_400;
export const BANNER_TEXT =
	"Магазинът работи в ограничен режим: можете да разглеждате, но в момента не приемаме поръчки. Моля, опитайте отново след малко.";

const UNAVAILABLE_HTML = `<!doctype html>
<html lang="bg"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Таткова Градина - временно недостъпно</title>
<style>body{margin:0;font-family:system-ui,sans-serif;background:#f6f1e7;color:#2f3a2f;display:flex;min-height:100vh;align-items:center;justify-content:center;text-align:center}main{max-width:32rem;padding:2rem}h1{font-size:1.6rem}a{color:#2f5d34}</style>
</head><body><main><h1>Таткова Градина</h1>
<p>Сайтът е временно недостъпен. Моля, опитайте отново след няколко минути.</p>
<p><a href="/">Към началната страница</a></p></main></body></html>`;

const BANNER_HTML = `<div role="status" style="position:relative;z-index:2147483647;background:#7a4b00;color:#fff;padding:.6rem 1rem;font:600 15px/1.4 system-ui,sans-serif;text-align:center">${BANNER_TEXT}</div>`;

/**
 * Runs before the shop's own code: a capture listener on window, which an
 * event reaches before the document React listens on.
 */
export const FULL_LOAD_SCRIPT = `<script>(function(){function plain(e){return !(e.defaultPrevented||e.button!==0||e.metaKey||e.ctrlKey||e.shiftKey||e.altKey)}addEventListener("click",function(e){if(!plain(e))return;var a=e.target instanceof Element?e.target.closest("a[href]"):null;if(!a||(a.target&&a.target!=="_self")||a.hasAttribute("download"))return;var u=new URL(a.href,location.href);if(u.origin!==location.origin)return;e.preventDefault();e.stopImmediatePropagation();location.assign(u.href)},true);addEventListener("submit",function(e){var f=e.target;if(!(f instanceof HTMLFormElement)||(f.method||"get").toLowerCase()!=="get")return;var u=new URL(f.action||location.href,location.href);if(u.origin!==location.origin)return;u.search=new URLSearchParams(new FormData(f)).toString();e.preventDefault();e.stopImmediatePropagation();location.assign(u.href)},true)})()</script>`;

/** A shared answer: the server's Cache-Control says public with an s-maxage. */
function isShared(response) {
	const cc = response.headers.get("cache-control") ?? "";
	return /(^|,)\s*public\s*(,|$)/i.test(cc) && /s-maxage=\d+/i.test(cc);
}

/** English, or any signed-in session (`*.session_token`). */
function isPersonal(request) {
	const cookie = request.headers.get("cookie");
	if (!cookie) return false;
	return cookie.split(";").some((part) => {
		const [name, value] = part.split("=", 2).map((s) => s?.trim() ?? "");
		return (name === "lang" && value === "en") || name.endsWith(".session_token");
	});
}

function isFailure(response) {
	return response === null || response.status >= 500;
}

function isBrowsable(request) {
	return (
		(request.method === "GET" || request.method === "HEAD") &&
		(request.headers.get("accept") ?? "").includes("text/html")
	);
}

/** Ad and mail click tags; any name starting with utm_ counts too. */
const AD_TAGS = new Set([
	"fbclid",
	"gclid",
	"gbraid",
	"wbraid",
	"dclid",
	"msclkid",
	"ttclid",
	"twclid",
	"igshid",
	"li_fat_id",
	"mc_cid",
	"mc_eid",
	"_gl",
	"yclid",
]);

/** The address without ad-click tags, the shop's own parameters kept in order. */
export function withoutAdTags(url) {
	const clean = new URL(url);
	for (const name of [...clean.searchParams.keys()]) {
		const lower = name.toLowerCase();
		if (AD_TAGS.has(lower) || lower.startsWith("utm_")) clean.searchParams.delete(name);
	}
	return clean;
}

/** The copy's key: the page's own URL with a marker no page uses. */
export function lastGoodKey(url) {
	const key = new URL(url);
	key.searchParams.set("__tg_last_good", "1");
	return key.toString();
}

function keepable(request, response) {
	return (
		request.method === "GET" &&
		response.status === 200 &&
		!response.headers.has("set-cookie") &&
		isShared(response) &&
		!isPersonal(request)
	);
}

/**
 * Headers the copy leaves out: caching and validators (the copy has its
 * own), Cloudflare's, and the body's encoding and length, which the Worker's
 * fetch has already undone. The rest stay, such as TanStack Start's
 * x-tss-serialized, without which the browser cannot read a read's copy.
 */
const DROPPED = new Set([
	"cache-control",
	"cdn-cache-control",
	"cloudflare-cdn-cache-control",
	"cache-tag",
	"age",
	"expires",
	"etag",
	"last-modified",
	"set-cookie",
	"content-encoding",
	"content-length",
	"date",
]);

async function keep(cache, key, response) {
	const headers = new Headers();
	for (const [name, value] of response.headers)
		if (!DROPPED.has(name) && !name.startsWith("cf-")) headers.set(name, value);
	headers.set("cache-control", `public, max-age=${KEEP_SECONDS}`);
	await cache.put(key, new Response(response.body, { status: 200, headers }));
}

function served(copy) {
	const headers = new Headers(copy.headers);
	headers.set("cache-control", "no-store");
	headers.set("x-tg-fallback", "last-good");
	const response = new Response(copy.body, { status: 200, headers });
	if (!(headers.get("content-type") ?? "").includes("text/html")) return response;
	return new HTMLRewriter()
		.on("body", {
			element: (el) => el.prepend(FULL_LOAD_SCRIPT + BANNER_HTML, { html: true }),
		})
		.transform(response);
}

/** The Worker's logic, with its runtime passed in for tests. */
export async function handle(incoming, deps) {
	const readOnly = incoming.method === "GET" || incoming.method === "HEAD";
	const url = readOnly ? withoutAdTags(new URL(incoming.url)) : new URL(incoming.url);
	const request = url.toString() === incoming.url ? incoming : new Request(url, incoming);
	let response = null;
	try {
		response = await deps.fetch(request);
	} catch {
		response = null;
	}
	if (!isFailure(response)) {
		if (keepable(request, response))
			deps.waitUntil(keep(deps.cache, lastGoodKey(url), response.clone()));
		return response;
	}
	if ((request.method === "GET" || request.method === "HEAD") && !isPersonal(request)) {
		const copy = await deps.cache.match(lastGoodKey(url));
		if (copy) return served(copy);
	}
	if (isBrowsable(request))
		return new Response(UNAVAILABLE_HTML, {
			status: 503,
			headers: {
				"content-type": "text/html; charset=utf-8",
				"cache-control": "no-store",
				"retry-after": "120",
				"x-tg-fallback": "unavailable",
			},
		});
	return (
		response ??
		new Response("origin unreachable", {
			status: 530,
			headers: { "cache-control": "no-store", "x-tg-fallback": "none" },
		})
	);
}

export default {
	fetch(request, _env, ctx) {
		return handle(request, {
			fetch: (req) => fetch(req),
			cache: caches.default,
			waitUntil: (promise) => ctx.waitUntil(promise),
		});
	},
};
