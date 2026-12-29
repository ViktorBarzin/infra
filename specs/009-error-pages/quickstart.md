# Quickstart: check Error pages

Prerequisites: the devvm; `homelab browser as <user> --format playwright --reason ...` for forward-auth hosts. Outside checks pin the host to a Cloudflare edge address (`--resolve host:443:104.21.3.16`), because the devvm resolves our hosts to the cluster.

## Unit tests

```sh
cd stacks/traefik/modules/traefik/error-page-plugin && go test -race ./...
cd scripts/yaegi-plugin-gate && go test -run TestErrorPageUnderYaegi -v .
bun test stacks/cloudflared/modules/cloudflared/worker_failover.test.js
```

## From home (cluster pages)

| Check | Expect |
|---|---|
| `curl -H 'accept: text/html' -H 'x-set-response-status-code: 502' https://failover-canary.viktorbarzin.me/saved-canary` | 502, "isn't answering" page |
| same with `-H 'sec-fetch-mode: cors' -H 'origin: https://x.viktorbarzin.me'` | 502, the app's own body and headers |
| `curl -H 'accept: text/html' https://foo-nothing.viktorbarzin.me/` | 404, "No site at foo-nothing.viktorbarzin.me" |
| a home-only host from outside the home networks | 403, "isn't available from your network" |

## Through Cloudflare

| Check | Expect |
|---|---|
| `test-failover.viktorbarzin.me` | 503, Outage page, shared name |
| primed canary page, origin 502 | 200, `x-failover: saved`, page shows the closable Saved page notice in the bottom corner |

## Screenshots (outcome.one-design)

Screenshot all nine cases in a browser, light and dark, at desktop and phone width, through Cloudflare where it applies, and compare with the cards approved on 2026-12-27.

## Regression (outcome.no-regression)

Record status codes for the same 40 page loads across 20 hosts before the rollout and after each widening; they must match.
