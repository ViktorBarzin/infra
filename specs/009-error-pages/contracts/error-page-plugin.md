# Contract: `error-page` Traefik plugin

## Config (Middleware `spec.plugin.error-page`)

| Key | Type | Meaning |
|---|---|---|
| mode | `swap` or `unknown-host` | `swap` on the websecure entrypoint; `unknown-host` on the catch-all route |
| template | string | `modules/error_page` HTML |
| causes | list | `modules/error_page` causes |
| sites | map host to {name, description, networkOnly} | The site list (data-model.md) |
| includeHosts | list of hosts | Empty means every host. Rollout only (research R8) |
| statusURL | string | gatus API for the service list |

## Page load (swap.page-loads-only)

A request is a page load when its method is GET or HEAD and either `Sec-Fetch-Mode` is `navigate`, or `Sec-Fetch-Mode` is absent and `Accept` names `text/html`. A WebSocket upgrade is never a page load.

## Swap (mode `swap`)

| Response from the router | Page load | Result |
|---|---|---|
| 500, 502, 503, 504 | yes | Error page for that cause, same status |
| 403, host `networkOnly` | yes | Network-block Error page, 403 |
| anything else | yes | unchanged |
| anything | no | unchanged: status, headers and body as the app sent them |

A swapped answer: `Content-Type: text/html; charset=utf-8`, `Cache-Control: no-store`, no `Content-Encoding`, `Content-Length`, `Content-Security-Policy`, `ETag` or `Set-Cookie` from the app. `x-homelab-origin` is added by `origin-stamp`, which runs first. HEAD gets the headers and no body.

## Unknown host (mode `unknown-host`)

Every request gets 404 with the unknown-host Error page for a page load, and `404 page not found` as text otherwise.

## Worker (spec 004, `worker_failover.js`)

Renders the `outage` cause from the same template and causes. Serving a Saved page prepends the bar (saved.bar) and keeps status 200 and `x-failover: saved`.
