# error-page-plugin

A Traefik local plugin that shows the shared Error page (spec
`specs/009-error-pages`) when an app fails a browser page load. It replaces
an app's 500, 502, 503 or 504, and the 403 of the home-network allow-list,
with the page from `modules/error_page`, and keeps the status. API calls,
`fetch()`, WebSockets, POSTs and every other status get the app's answer
unchanged, so an app's own code still sees its real errors.

It replaces tarampampam/error-pages and the `errors` middlewares
`error-pages` and `error-pages-403`. Those swapped every request, API calls
included, and dropped their CORS headers, which is why nine ingresses had
turned them off with `skip_error_pages`.

The contract, kept in step with this code, is
`specs/009-error-pages/contracts/error-page-plugin.md`.

## What it does

A request is a **page load** when all of these hold:

- the method is `GET` or `HEAD`;
- it is not a WebSocket upgrade (no `Upgrade`, no `Connection: upgrade`);
- `Sec-Fetch-Mode` is `navigate`, or there is no `Sec-Fetch-Mode` and
  `Accept` names `text/html`.

Only a page load gets a wrapped writer. The wrapper decides at the final
status line:

| Status | Result |
|---|---|
| 500, 502, 503, 504 | the Error page for that cause, same status |
| 403 on a host whose site entry has `networkOnly` | the network-block page, 403 |
| anything else, 501 included | the app's answer, streamed, nothing held |

501 Not Implemented is an app's answer to a method it does not support, and
`causes.json` has no words for it, so it passes unchanged.

A swapped answer gets `Content-Type: text/html; charset=utf-8`,
`Cache-Control: no-store` and the page's `Content-Length`. It loses the app's
`Content-Encoding`, `Content-Security-Policy` (which would block the page's
inline style and script), `ETag`, `Last-Modified` and `Set-Cookie`. Every
other header stays: the plugin deletes only those, so `X-Homelab-Origin`
from `origin-stamp` is still on the answer. The app's body is discarded as
it arrives, so nothing is buffered. `HEAD` gets the headers and no body.

Mode `unknown-host` answers every request itself and never calls the next
handler: a page load gets 404 with the page "No site at <host>", anything
else gets 404 with the text `404 page not found`, as Traefik's own answer.
It is meant for the catch-all route of hosts that have no router.

## Config

| key | default | meaning |
|---|---|---|
| `mode` | `swap` | `swap` or `unknown-host` |
| `template` | none, required | `modules/error_page` output `template` |
| `causes` | none, required | `modules/error_page` output `causes_json`, a JSON string |
| `sites` | empty | a JSON string: host to `{"name","description","networkOnly"}` |
| `includeHosts` | empty | swap mode only; when non-empty, the only hosts touched |

`causes` and `sites` are JSON strings, not YAML lists and maps. Traefik
decodes plugin config with mapstructure (weak typing, comma-split strings
into lists, keys matched to Go field names case-insensitively, json tags
ignored), and nested lists and maps of objects are where that goes wrong. A
string arrives as written, and the plugin parses it in `New()`. Each Go field
is named after its key so Traefik fills it; the Yaegi gate checks that each
json tag names its own field.

The page is rendered by the shared rule in `modules/error_page/main.tf`,
the same as the outage Worker:

1. The site name is the host's entry name. A host with no entry, or with an
   empty name, shows `viktorbarzin.me` and no description.
2. `{{site}}` and `{{host}}` go into the cause's headline and body in one
   pass, and the result is HTML-escaped (`&amp; &lt; &gt; &quot; &#39;`, the
   Worker's forms). `{{host}}` is the request host without its port.
3. Every template token is replaced in one pass, so token text inside a name
   or description is shown as typed. `{{rendered_at}}` is the server's UTC
   time; the page's script shows it in the visitor's time zone.
   `{{status_list}}` is `1` for 500-504 and empty for 403 and 404.

Hosts are compared in lower case with the port and a trailing dot removed.
`includeHosts` takes exact names or `*.` plus a name (subdomains only).

`New()` rejects a bad config with an error that starts `error-page:`: an
unknown mode, an empty template, causes that are not JSON, a missing cause
(`500`, `502`, `503`, `504`, `403` and `404` are required; `outage` is the
Worker's), a duplicated key, a numeric key whose status differs, a dot other
than `red`, `amber` or `grey`, an empty headline, sites that are not a JSON
object, a bad `includeHosts` entry, and `includeHosts` in unknown-host mode.
No config fault waits until a request.

Pages are rendered per swapped answer, not held: Traefik builds one instance
of an entrypoint middleware per router, about 300, and a page per site and
cause in each would cost megabytes.

## Wiring

- **Code**: `../main.tf` ships this folder through `local.plugin_source` and
  registers it under `experimental.localPlugins` as `error-page`, module
  `github.com/viktorbarzin/error-page-plugin`. Traefik reads local plugins
  only at startup; the checksum annotation on the Deployment rolls the pods
  when a source file changes.
- **Middleware** `error-page` in namespace `traefik` is owned by
  `stacks/cloudflared` (`error_page_middleware.tf`), because the site list
  is built there (`host_classes.tf`) and CI already re-applies that stack
  after every routing change. It is a `kubectl_manifest`:
  `kubernetes_manifest` breaks on `spec.plugin.<name>`.
- **Entrypoint**: `../main.tf` names `traefik-error-page@kubernetescrd` on
  websecure, after `crowdsec` (a CrowdSec ban is a 403 that must never be
  swapped) and `strip-client-identity`, and after `origin-stamp`, which is
  outermost and stamps `X-Homelab-Origin` on what this plugin writes.
- **Unknown hosts** (plan stage 4, not wired yet): the catch-all route will
  use a second Middleware with `mode: unknown-host` and the service
  `noop@internal`. Until then `error-pages.tf` serves the catch-all 404.

The Middleware must exist before the entrypoint names it: an entrypoint
middleware that does not resolve invalidates every router on websecure. One
plugin that fails to load under Yaegi disables every plugin, so run the gate
before any apply that changes this folder.

## Rollout

1. Apply `stacks/cloudflared` with `includeHosts` set to
   `failover-canary.viktorbarzin.me` and `echo.viktorbarzin.me`, then apply
   `stacks/traefik` for the plugin code and the entrypoint reference.
2. Check both hosts from home with the rows of
   `specs/009-error-pages/quickstart.md`, and the 40-load regression set.
   Before step 3, add one first-party host that streams server-rendered HTML
   (`tv.viktorbarzin.me`) to `includeHosts` and check that its shell still
   paints before its slow loader: `curl -N` shows the first chunk at once.
3. Set `includeHosts` to `[]` (every host), retire the old `errors`
   middlewares, and move the catch-all route to unknown-host mode (plan
   stages 4 and 6).

## Yaegi notes

The code is stdlib only, has no `case a, b:` in a tagless switch, and no
variadic func in a struct field (both broke plugins under Yaegi before; see
`../analytics-inject-plugin/README.md` and `scripts/yaegi-plugin-gate`).

Compiled code that receives the wrapped writer sees `http.Hijacker` but not
`http.Flusher`: Yaegi v0.16.3, the version Traefik v3.8.2 embeds, has a
composed wrapper for ResponseWriter plus Hijacker only
(`stdlib/wrapper-composed.go`). The proxy and `compress`, both inside this
plugin, call `Flush` through that assertion, so their flushes stop at the
wrapper. Every page load gets the wrapper, and a server-rendered page that
sends its shell first and a slow loader's chunk later (the TanStack Start
apps, terminal, proxmox) would then paint only when the answer ends.

So the wrapper flushes on its own for the answers `httputil.ReverseProxy`
flushes at each write: an unchanged answer with no `Content-Length`, or with
`Content-Type: text/event-stream`, is flushed after every write. `compress`
drops `Content-Length` from what it compresses, so a compressed page counts as
streamed and each block it emits goes out at once. An answer with a
`Content-Length` is not flushed per write; net/http sends it as its buffer
fills. The gate test `a streamed page reaches the client at each write` checks
this under Yaegi. Remove the per-write flush once the Yaegi that Traefik
embeds has a Flusher wrapper: the gate logs `compiled code sees Flusher on the
wrapped writer: true` then.

This restores timing at this plugin only. `analytics-inject`, further in, has
the same Yaegi limit for the HTML pages it wraps, and its README records it.

`New()` with a 200-host site list takes about 5 ms under Yaegi.

## Tests

```sh
# unit tests, compiled; module_test.go renders the real modules/error_page files
cd stacks/traefik/modules/traefik/error-page-plugin && go test -race ./...

# the same source under Yaegi, loaded the way Traefik loads it
cd scripts/yaegi-plugin-gate && go test -run TestErrorPageUnderYaegi -v .
```

Every test name starts with the spec requirement it covers, such as
`swap.page-loads-only:`.
