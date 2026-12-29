# Contract: `error-page` Traefik plugin

Source: `stacks/traefik/modules/traefik/error-page-plugin/` (README there).

## Config (Middleware `spec.plugin.error-page`)

| Key | Type | Meaning |
|---|---|---|
| mode | `swap` or `unknown-host` | `swap` (default) on the websecure entrypoint; `unknown-host` on the catch-all route |
| template | string | `modules/error_page` output `template` |
| causes | string | `modules/error_page` output `causes_json`, the causes as JSON |
| sites | string | The site list as a JSON object: host to `{"name","description","networkOnly"}` (data-model.md). Empty: every host gets the shared name |
| includeHosts | list of hosts | Swap mode only. Empty means every host. Rollout only (research R8) |

`causes` and `sites` are JSON strings on purpose. Traefik decodes plugin config with mapstructure, which matches keys to field names and would change nested lists and maps; a string reaches the plugin as written.

`New()` fails, with an error that starts `error-page:`, on: an unknown mode, an empty template, causes that are empty or not JSON, a cause missing from `500`, `502`, `503`, `504`, `403`, `404`, a duplicated cause key, a numeric key whose `status` differs, a `dot` other than `red`, `amber` or `grey`, an empty headline, sites that are not a JSON object, an `includeHosts` entry that is not a host name or `*.` plus one, and `includeHosts` in unknown-host mode. A request never meets a config fault.

## Page load (swap.page-loads-only)

A request is a page load when its method is GET or HEAD, it is not a WebSocket upgrade (no `Upgrade` header, no `Connection: upgrade`), and either `Sec-Fetch-Mode` is `navigate`, or `Sec-Fetch-Mode` is absent and `Accept` names `text/html`. Only a page load gets a wrapped writer; every other request reaches the router with the original writer.

## Swap (mode `swap`)

| Response from the router | Page load | Result |
|---|---|---|
| 500, 502, 503, 504 | yes | Error page for that cause, same status |
| 403, host `networkOnly` | yes | Network-block Error page, 403 |
| anything else, 501 included | yes | unchanged, streamed with no buffering |
| anything | no | unchanged: status, headers and body as the app sent them |

A 1xx other than 101 passes through and the final status decides. An unchanged answer with no `Content-Length`, or with `Content-Type: text/event-stream`, is flushed after each write, the answers `httputil.ReverseProxy` flushes at each write: under Yaegi the proxy cannot see `Flush` on the wrapped writer, and without this a streamed page would wait in buffers until it ends. A host outside a non-empty `includeHosts` is not wrapped. Host matching ignores case, a port and a trailing dot.

A swapped answer: `Content-Type: text/html; charset=utf-8`, `Cache-Control: no-store`, `Content-Length` of the page, and no `Content-Encoding`, `Content-Security-Policy`, `ETag`, `Last-Modified` or `Set-Cookie` from the app. Other headers stay, and the plugin never clears the header map, so `x-homelab-origin` from `origin-stamp`, which runs first, stays (swap.keeps-status). The app's body is discarded. HEAD gets the headers and no body.

## Render

The shared render rule in `modules/error_page/main.tf`: site is the entry's name, or `viktorbarzin.me` with no description when the host has no entry or no name; `{{site}}` and `{{host}}` (the request host without its port, as typed) go into the cause words in one pass, which are then HTML-escaped as the Worker does (`&amp; &lt; &gt; &quot; &#39;`); then every template token is replaced in one pass. `{{rendered_at}}` is the server's UTC time, `YYYY-MM-DDTHH:MM:SSZ`. `{{status_list}}` is `1` for 500-504 and empty for 403 and 404.

## Unknown host (mode `unknown-host`)

The next handler never runs. A page load gets 404 with the unknown-host Error page (`No site at <host>`). Any other request gets 404, `Content-Type: text/plain; charset=utf-8` and the body `404 page not found` plus a newline, the text Traefik sends itself. Both carry `Cache-Control: no-store`; HEAD gets no body.

## Worker (spec 004, `worker_failover.js`)

Renders the `outage` cause from the same template and causes. Serving a Saved page adds the closable notice card (saved.bar) and keeps status 200 and `x-failover: saved`.
