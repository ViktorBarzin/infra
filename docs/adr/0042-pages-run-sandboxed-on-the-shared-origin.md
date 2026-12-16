# ADR-0042: Pages run in a CSP sandbox on the shared origin, and public access is by unguessable link

- Status: accepted
- Date: 2026-11-12
- Related: `docs/plans/2026-11-12-pages-rich-content-design.md` (the design), `stacks/learn` (Caddy, the shell, the ingresses), `stacks/pages-publish` (`app/bundles.py`), ADR-0031 (per-host forward auth), ADR-0041 (Rybbit)

## Context

pages.viktorbarzin.me is now where agents on the devvm publish visual and interactive work: three.js viewers, slide decks, charts. That means scripts written by any user's agent, and libraries pulled from CDNs, run on the site. Every Space (`wizard/`, `emo/`, `shared/`, ...) is served from one origin, `https://pages.viktorbarzin.me`, behind one Authentik forward-auth cookie. A script on one page could therefore `fetch` any other Space with the reader's cookie and read it.

The usual answer is a separate content origin per Space (the githubusercontent pattern). Here that means one host and one Authentik application per Space, with a Caddy routing table for each, and a second public host for links. Viktor chose to keep one host.

Measured on 2026-11-12 (the design doc has the evidence):

- A document with an opaque origin sends no SameSite=Lax cookie on any of its own subresource requests, even to its own host. Its navigation does carry the cookie, including an iframe navigation made by an unsandboxed parent.
- Traefik's shared `csp-headers` middleware replaces whatever CSP a backend sends.
- The Rybbit script throws on its first `localStorage` read inside a sandbox, and Rybbit's API refuses `Origin: null`.

## Decision

1. **Every page is served under a CSP `sandbox` without `allow-same-origin`.** Page scripts run with an opaque origin: no cookies, no storage, and a `fetch` of another Space carries no cookie and gets the login redirect.
2. **A browser navigation gets a shell; the page loads in a frame on the same URL.** Caddy serves the shell (a fixed file from the learn ConfigMap, never from git) when `Sec-Fetch-Dest` is `document`, and the page from git, with the sandbox header, for every other request. The shell is the only document that runs as the real origin. It carries Rybbit, sets the title, and finds a Bundle's Bundle URL. `?raw` and `?print-pdf` skip it for printing.
3. **A multi-file Bundle is also served at an unguessable Bundle URL, `/c/<128-bit cap>/`,** because its relative files load inside the sandbox without the sign-in cookie. The cap rotates on every publish. Single-file pages have no Bundle URL and stay strictly behind Authentik.
4. **Public access is an unguessable link on the same host, `/p/<128-bit token>/`,** with no Authentik and no Turnstile, noindex and the anti-AI headers, and the same shell and sandbox. A link lives until it is revoked, and the page stays in its Space.
5. `/assets/` (the stylesheet and vendored libraries) is public and sends `Access-Control-Allow-Origin: *`. It is the one path outside the sandbox that pages load from.
6. The pages ingresses skip Traefik's shared CSP middleware (`ingress_factory` `skip_default_csp`), and Caddy sets `frame-ancestors` itself. The auth-free carve-outs strip client-sent `X-Authentik-*` headers.

## Consequences

- Isolation between Spaces no longer depends on page authors behaving, **on sandboxed paths**. Pages left unsandboxed on the same origin (five legacy wizard pages, `wizard/reels`, Anca's app, the four public carve-outs) still run with the reader's sign-in cookie, so a script there, or a CDN script they load without SRI, can read other Spaces as before. A Space's content is still readable by everyone the Caddy routing admits.
- Every page, Bundle URL and public link is sent `Cache-Control: private, no-cache`, because Cloudflare caches static file types by URL whatever the cookie. `/assets/` alone is publicly cacheable.
- Anyone holding a Bundle URL can read that one Bundle without signing in. It appears only inside the gated shell's frame, and a viewer can still copy it ("open frame in new tab"). Republishing rotates it.
- Page scripts lose `localStorage`, `sessionStorage`, `IndexedDB`, cookies and service workers. Five legacy pages in `wizard/` that load files from a sibling directory, or call `localStorage` unguarded, are exempt by path in the Caddyfile until they are republished as Bundles. The four older public carve-outs (`/prep`, `/pe-summit-trip`, `/vietnam`, `/homelab`) keep their own handles and are not sandboxed yet.
- Page scripts get no direct geolocation in WebKit, which refuses it to an opaque origin; every iPhone browser is WebKit. The shell bridges it (2026-11-13): a page posts `{type: "pages:geo", op: "watch" | "get" | "stop"}` to its parent and gets the position back by message. The browser still asks the viewer first.
- Rybbit counts the shell, not the page in the frame. Session replay shows the shell with an empty frame.
- A browser that sends no `Sec-Fetch-Dest` gets the raw page directly: still sandboxed, without analytics.
- Printing a page from the shell prints only the visible part of the frame; `?raw` prints the whole page.

## Alternatives considered

- **A separate content origin per Space.** The strongest isolation, and it keeps cookies working for subresources. Rejected by Viktor in the grilling session: one Authentik application and routing table per Space, and a second host for public links.
- **SameSite=None on the Authentik cookie**, so sandboxed subresources carry it. Safari blocks and Firefox partitions third-party cookies, so it would fail for most phones; it would also weaken CSRF protection for every request to the host.
- **Inlining every Bundle file into one HTML page.** Breaks agent-written `fetch("data.json")` and ES module imports, and grows a 25 MiB Bundle by a third.
- **Short-lived signed URLs from a small service.** Narrows the Bundle URL exposure to hours, at the cost of a dynamic component in front of every page. Left as the next step if the trade-off in decision 3 proves too loose.

## Amendment 2026-12-14: an owner secret on a public link

Viktor publishes time-locked Bundles with one public link. Everyone who opens it must see the locked page; only he, signed in, gets the key that offers "open now". A sandboxed page cannot learn who views it, so the shell answers for it, as it already does for location.

- `homelab pages publish <dir>/ --owner-secret <file>` stores the file's text (UTF-8, at most 16 KiB) as `<bundle>/.pages-owner-<space>.json`, `{"secret": "<text>"}`. `<space>` is the publisher's own Space (`wizard`, `emo`). Bundles only. A publish without the flag removes it, because the Bundle dir is rewritten. Users cannot write dotfiles, so nobody can plant one.
- `GET /_owner/<token>` on the gated host, behind forward auth, serves `/p/<token>/.pages-owner-<space>.json`, where Caddy picks `<space>` from `X-Authentik-Username` by a fixed match per identity (`vbarzin` to `wizard`, `emil.barzin` to `emo`). Every other identity, and a signed-out request, gets a 404 or the login redirect.
- A page posts `{type: "pages:owner"}` to its parent. The shell answers once per request, to its own frame only: `{type: "pages:owner", ok: true, secret}` when its own URL is `/p/<token>/...` and `/_owner/<token>` gives a 200; otherwise `{type: "pages:owner", ok: false}`. The token comes from the shell's URL, never from the message. The fetch uses `redirect: "manual"`, so a login redirect is `ok: false`.
- A Caddy handle placed before all others refuses every path containing `/.pages-owner-`. The admin handles fall through `try_files` into the other admin's Space, and `/shared` and Valia's handle serve nested dotfiles, so without it emil.barzin could read Viktor's file. `/p/` and `/c/` also hide dotfiles. `tests/pages-caddy.test.sh` runs the real Caddyfile in the pod's Caddy image and checks every route.

Consequences:

- The secret is only as private as the pages repo: `viktor/pages` on Forgejo, private, no push mirror, no forks, no collaborators, two deploy keys (learn read-only, pages-publish read-write). It stays in git history after a republish removes it.
- Anyone who can reach the learn Service inside the cluster can send the header and read it, the same trust class as every private page.
- The answer goes to whatever document is in the shell's frame at that moment. The shell's `frame-src 'self'` keeps that on this host, so a Bundle that navigates its frame to another page on the site hands that page the secret.

## Amendment 2026-12-16: saved state per public link

Viktor publishes a Bundle with one public link that must remember a reader's progress on every device. A sandboxed page has no storage, so the shell bridges it, as it does for location and the owner secret. The link is the key: anyone holding it may read and write its value, with no sign-in.

- `homelab pages publish <dir>/ --state` writes `"state": true` into the Bundle marker. A publish without the flag turns it off. Bundles only.
- pages-publish answers `GET` and `PUT /_state/<token>` with no auth, routed on `pages.viktorbarzin.me/_state/` by its own ingress. It answers only when `p/<token>` is a symlink to a Bundle inside its clone whose marker has state on; else 404. A value is at most 4096 bytes of UTF-8; a token gets at most 30 writes a minute (in memory, one replica). Answers carry `Cache-Control: no-store` and no CORS header.
- Values are files named by token on the NFS volume `pages-publish-state`, outside the clone. A republish keeps them; unpublish, unshare and the expiry sweep delete them; git never holds them. Caddy 404s `/_state/` in case a request reaches the learn pod.
- A page posts `{type: "pages:state", op: "get"}` or `{type: "pages:state", op: "set", value}`. The shell answers each request once, to its own frame, in order: `{type, op, ok: true, value}` (null when nothing is saved) for get, `{type, op, ok: true}` for set, or `{type, op, ok: false}`. The token comes from the shell's URL, never from the message. The shell refuses a non-string or over-4096-byte value itself.
- `homelab pages state <page>` prints the value and `--clear` deletes it, through `POST /state` with the publisher's API token.

Consequences:

- Whoever holds a link can overwrite its value. That is the same trust as reading the page, and the value is not private from them.
- Any document in the shell's frame on that link can use the value, as with the owner secret.
- A read during a republish of that Bundle can answer 404 for a moment, because the clone's Bundle dir is rewritten then.
