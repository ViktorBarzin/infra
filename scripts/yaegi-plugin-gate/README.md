# yaegi-plugin-gate

Loads a vendored Traefik middleware plugin under the **same Yaegi interpreter
version Traefik itself embeds**, the way Traefik loads a `localPlugins`
(`inlinePlugin`) entry: one interpreter per plugin, stdlib symbols only,
`CreateConfig()` then `New()` per middleware instantiation.

## Why this exists

One broken plugin disables **every** Traefik plugin at startup — Traefik logs
`Plugins are disabled because an error has occurred.` and
`api-token-middleware` goes with it, taking paperless-mcp's gate
down. `go build` and `go test` do **not** catch that class: the plugin compiles
and its tests pass, then Yaegi rejects it at import.

That is not hypothetical. `crowdsec-bouncer-plugin` compiled and passed 26 unit
tests while panicking Yaegi at import (`index out of range [2] with length 2` in
`callBin`) because it held a **variadic func in a struct field**. The same
signature is fine as a parameter or a package-level func — only the field
breaks, and nothing but an interpreter run reveals it.

## Use

Run before any apply that changes a vendored plugin:

    go run . -dir ../../stacks/traefik/modules/traefik/crowdsec-bouncer-plugin \
             -import github.com/viktorbarzin/crowdsec-bouncer-plugin \
             -config '{"lapiKey":"gate","lapiUrl":"http://127.0.0.1:1","pollSeconds":3600}'

    go run . -dir ../../stacks/traefik/modules/traefik/real-ip-plugin \
             -import github.com/viktorbarzin/real-ip-plugin

    go run . -dir ../../stacks/traefik/modules/traefik/sablier-plugin \
             -import github.com/sablierapp/sablier-traefik-plugin \
             -config '{"group":"gate","dynamic":{"theme":"ghost"}}'

    go run . -dir ../../stacks/traefik/modules/traefik/analytics-inject-plugin \
             -import github.com/viktorbarzin/analytics-inject-plugin \
             -config '{"siteId":"7"}' -accept text/html \
             -backend-type text/html -backend-body '<html><head></head></html>' \
             -want-body 'data-site-id="7" defer></script></head>' -want-hijacker

    go run . -dir ../../stacks/traefik/modules/traefik/error-page-plugin \
             -import github.com/viktorbarzin/error-page-plugin -accept text/html \
             -config "$(jq -n --rawfile t ../../modules/error_page/error_page.html \
                              --rawfile c ../../modules/error_page/causes.json \
                              '{template: $t, causes: $c}')"

    go test -v .   # analytics_inject_test.go and error_page_test.go under Yaegi

Exit 0 = the plugin loads and serves a request under Yaegi.

The probe writer can hijack, as Traefik's does, and the gate prints whether the
writer the backend receives still implements `http.Flusher` and
`http.Hijacker`. A plugin that wraps the writer keeps only what Yaegi's wrapper
exposes: v0.16.3, the version Traefik v3.8.2 embeds, has a composed wrapper for
ResponseWriter plus Hijacker, none with Flusher. `-want-hijacker` fails the run
if websockets would break. A plugin that wraps page loads must flush streamed
answers itself; `TestErrorPageUnderYaegi` checks that error-page does.

`-accept`, `-backend-type` and `-backend-body` shape the probe request and the
backend's answer, and `-want-body` fails the run unless the response body
contains the given text. Plugins that rewrite responses need them; the others
can ignore them.

Three failure classes, and the output names which one you hit:

* **Load failure** (staging / interpret / import / entrypoint lookup) — this is
  the one that disables every Traefik plugin at startup. Do not apply.
* **`New()` rejected the config** — the plugin loaded; only these values were
  refused. In production that is a per-middleware error, not a fleet-wide
  outage. Usually it means the gate needs a `-config`, as sablier does above.
* **Probe expectation failed** — the plugin loaded and served, but
  `-want-body` or `-want-hijacker` did not hold.

`analytics_inject_test.go` covers what the single probe cannot: gzip
passthrough, the unwrapped writer on non-HTML requests, config rejection,
`excludeHosts` / `includeHosts`, the `X-Analytics: sdk` header and the opt-out
meta table, and a 1 s budget for 5 MiB bodies, since loops in plugin code are
interpreted and a byte-by-byte scan once took 12.6 s. The meta table is there
because interpreted code diverged on it once: `case a, b:` in a tagless switch
evaluated only `a` under Yaegi v0.16.1.

`error_page_test.go` runs error-page-plugin with the real
`modules/error_page` template and causes: each swapped status, the 403 that
swaps only on a `networkOnly` host, the original writer for a `fetch()`,
Hijacker on the wrapped writer, HEAD, `includeHosts`, unknown-host mode,
config rejection, and a 50 ms budget for `New()` with a 200-host site list,
since Traefik builds one instance per router. It also checks that every
Config field's json tag equals its name. Traefik decodes a Middleware with
mapstructure, which ignores json tags and matches field names
case-insensitively, while this gate decodes with encoding/json; the two
agree only while each tag names its own field.

`-config` is JSON overlaid onto whatever `CreateConfig()` returned, exactly as
Traefik overlays a Middleware CRD's `spec.plugin.<key>` block. Pass anything
`New()` refuses to start without.

Keep the pinned `yaegi` version level with the one in Traefik's `go.mod` for the
running chart (check with
`curl -s https://proxy.golang.org/github.com/traefik/traefik/v3/@v/vX.Y.Z.mod`);
a gate on a different interpreter proves less than it appears to. Needs the Go
module proxy on first run.
