# Product analytics: operations

The pipeline from [ADR-0041](../adr/0041-product-analytics-on-rybbit-behind-vector.md), as it runs. The design and the telemetry standard are in [2026-11-09-product-analytics-design.md](../plans/2026-11-09-product-analytics-design.md). Terms (Product event, Ingest path, Write key, Raw events, Analytics site) are defined in `CONTEXT.md`.

## What runs where

| Part | Kubernetes object | Stack |
|---|---|---|
| Rybbit backend and dashboard | `rybbit/rybbit`, `rybbit/rybbit-client`, dashboard at `rybbit.viktorbarzin.me` behind Authentik | `stacks/rybbit/main.tf` |
| ClickHouse (Rybbit events, replays, Raw events) | `rybbit/clickhouse` | `stacks/rybbit/main.tf` |
| Replay TTL and `events_raw` schema | One-shot Job `rybbit/clickhouse-schema-<hash>` per change of the script, the ClickHouse image or the Rybbit backend image, created after the backend rolls out (the apply does not wait for it) | `stacks/rybbit/clickhouse_schema.tf` |
| Event pipeline (Vector 0.61) | `rybbit/event-pipeline`, Service port 80, metrics on 9598 | `stacks/rybbit/event_pipeline.tf`, `stacks/rybbit/files/vector.yaml` |
| Ingest path `/_t/` on every host | IngressRoute `rybbit/ingest-path`, priority 10000 | `stacks/rybbit/ingest_path.tf` |
| GlitchTip | `glitchtip/glitchtip`, dashboard at `glitchtip.viktorbarzin.me` | `stacks/glitchtip` ([architecture](../architecture/glitchtip.md)) |

Ingest path routes:

| Path | Goes to |
|---|---|
| `/_t/r/<x>` | Rybbit `/api/<x>` (script.js, track, identify, session replay) |
| `/_t/e/<x>` | Vector (Segment SDK endpoints: `/v1/batch`, `/t`, `/i`, `/b`, ...) |
| `/_t/x/api/<project>/{envelope,store,minidump}/` | GlitchTip ingest only |

## Third-party pageviews (injection plugin)

The `analytics-inject` local plugin (`stacks/traefik/modules/traefik/analytics-inject-plugin/`) adds `<script src="/_t/r/script.js" data-site-id="2" defer>` to HTML pages, and those pageviews land on the `hosted` Analytics site. It runs on the `websecure` entrypoint after `compress`. Its host filters are in `stacks/traefik/modules/traefik/middleware.tf`:

- `analytics_inject_exclude_hosts`: authentication, secrets, admin consoles, remote browsers, and every first-party app. Add a new first-party app here as well as giving it the `<meta name="analytics" content="sdk">` opt-out.
- `analytics_inject_include_hosts`: empty means every other host. Put one host in it to narrow the plugin while testing a change.

It acts only on `GET` HTML navigations answered with a `text/html` 200, up to 5 MiB, and leaves everything else streaming untouched. Apps with a nonce-based Content Security Policy block the injected script, which costs those apps their pageviews and nothing else.

Changing the plugin: run its tests and the Yaegi gate first (`cd stacks/traefik/modules/traefik/analytics-inject-plugin && go test ./...`, `cd scripts/yaegi-plugin-gate && go test .`). A plugin that fails to load disables every local plugin in Traefik, CrowdSec's bouncer included. After the apply, check the Traefik logs for `Plugins are disabled` and that a gated host such as `paperless-mcp.viktorbarzin.me` still answers 403.

Rolled out on 2026-11-09 in three applies: plugin and Middleware first, then the entrypoint reference with only `cc.viktorbarzin.me` included, then every host. The entrypoint reference must never land before the Middleware exists, because a missing entrypoint middleware breaks every router on `websecure`.

## Settings and secrets

Vault `secret/rybbit`, extracted into the `rybbit-secrets` Secret:

| Key | Meaning |
|---|---|
| `admin_email`, `admin_password` | The Rybbit admin account (`admin@viktorbarzin.me`) |
| `ingest_api_key` | Rybbit API key named `event-pipeline`, scope `ingest:write`. Only Vector holds it |
| `site_id_apps`, `site_id_hosted` | Analytics sites: `apps` is 1, `hosted` is 2 |
| `rybbit_org_id` | The `Viktor` organization |
| `write_keys` | JSON, app name to Write key, e.g. `{"tv": "..."}` |

Vault `secret/glitchtip` holds `secret_key` and one `dsn_<app>` per project. A DSN has the form `https://<key>@<app host>/_t/x/<project id>`.

Vector reads its secrets from files (`/etc/vector/secrets`, the mounted `rybbit-secrets`) through its `directory` secret backend. Vector 0.61 does not expand environment variables in its config unless it is started with `--dangerously-allow-env-var-interpolation`, and it sends an unexpanded reference as literal text. On 2026-11-09 that made ClickHouse answer 401, and made Rybbit treat the pipeline as keyless and drop its events as bots while still answering 200.

Vector's `segment_in` source has end-to-end acknowledgements on: it answers a `/_t/e/` request only after every sink has delivered the request's events, so the SDK retries what was lost. A request therefore takes at least the `raw_events` (ClickHouse) batch timeout, which is 0.5 s; at 5 s, every request took 5-7 s and fired `IngressTTFBCritical` on `rybbit-ingest-path-7aa04bba…`. While ClickHouse or Rybbit is down, requests hang until Traefik answers 504 (seen 2026-12-28 19:00-20:10, when ClickHouse was preempted for memory and Rybbit crashlooped without it); that clears by itself once both are back.

## Add an Instrumented app

1. Add a Write key: `vault kv patch secret/rybbit write_keys='{"tv":"...","<app>":"<openssl rand -hex 16>"}'`. Keep the existing keys in the JSON.
2. Add `<app> = "<app host>"` to `local.analytics_apps` in `stacks/rybbit/event_pipeline.tf`, then land it. CI applies it and Reloader restarts Vector. Server events land on the `apps` site. An app with its own Analytics site (a public site whose pageviews and server events belong together, such as the tatkovagradina shop, site 34) also gets `<app> = <siteId>` in `local.analytics_app_site_ids` there, and passes the same id to its pages as `TELEMETRY_SITE_ID`. Make the site with the admin session: `POST /api/organizations/<rybbit_org_id>/sites` with `{"domain", "name"}`, then `PUT /api/sites/<siteId>/config` with `{"firstPartyProxy": true}`.
3. Create the two GlitchTip projects, `<app>` for the browser and `<app>-server` for the server, and store their DSNs. An app on `modules/kubernetes/tanstack_app` skips this step and the DSN half of step 5: the module does both on its first apply (`error_reports`, module README). For any other app, run these commands. They print no keys, and a second run changes nothing:

   ```sh
   APP=<app> HOST=<app host>
   read -r web_id web_key srv_id srv_key < <(kubectl -n glitchtip exec deploy/glitchtip -c glitchtip -- ./manage.py shell -c "
   from apps.organizations_ext.models import Organization
   from apps.projects.models import Project, ProjectKey
   org = Organization.objects.get(slug='viktor')
   out = []
   for slug in ('$APP', '$APP-server'):
       p, _ = Project.objects.get_or_create(organization=org, slug=slug, defaults={'name': slug})
       k = ProjectKey.objects.filter(project=p).first() or ProjectKey.objects.create(project=p)
       out += [str(p.id), k.public_key.hex]
   print(' '.join(out))" | tail -1)
   vault kv patch -method=rw secret/glitchtip \
     "dsn_$APP=https://$web_key@$HOST/_t/x/$web_id" \
     "dsn_${APP}_server=http://$srv_key@glitchtip.glitchtip.svc.cluster.local/$srv_id"
   unset web_key srv_key
   ```

   The module's `errors.tf` runs the same get-or-create.

4. Wire the app with the shared telemetry library (design, "Client libraries").
5. Give the pod the key and DSN. Most stacks write a `<app>-telemetry` Secret with an ExternalSecret in a `telemetry.tf`, which picks the app's key out of `write_keys` with an ESO template, so no state holds it (`stacks/tripit`). A tenant namespace such as plotting-book cannot read `secret/rybbit`, so its stack first copies its values to `secret/<namespace>/telemetry` (`stacks/plotting-book/telemetry.tf`). An app on `modules/kubernetes/tanstack_app` passes the Write key through the module's `secret_env`, with `TELEMETRY_HOST` and `TELEMETRY_ENVIRONMENT` in `extra_env` (`stacks/tasks/telemetry.tf`); the module itself gives it `SENTRY_DSN` and the public `SENTRY_BROWSER_DSN`. A Python backend with its own web frontend takes the same `SENTRY_BROWSER_DSN` and hands it to the browser with the Write key: health, offline-reader and priority-pass in their `/api/me` answer, tv in the HTML shell (`stacks/tv/telemetry.tf`, a Secret read by the Edge only). The server keeps its own `dsn_<app>_server`.

### An app outside the cluster

terminal-lobby runs on the devvm, which cannot resolve the pipeline's cluster Service. Its services send to the public Ingest path on their own host, `TELEMETRY_HOST=https://terminal.viktorbarzin.me/_t/e`, and report errors through the same-origin DSN. `playbooks/devvm.yml` writes `TELEMETRY_*` and `SENTRY_DSN` into `/etc/terminal-lobby.local.conf` from Vault (`secret/rybbit` `write_keys`, `secret/glitchtip` `dsn_terminal-lobby`) and restarts the lobby services. The lobby's side is its ADR-0048.

## Check that it works

```sh
# script and pipeline answer on an app host
curl -s -o /dev/null -w '%{http_code}\n' https://tv.viktorbarzin.me/_t/r/script.js
WK=$(vault kv get -field=write_keys secret/rybbit | jq -r .tv)
AUTH="authorization: Basic $(printf '%s:' "$WK" | base64)"
curl -s -X POST https://tv.viktorbarzin.me/_t/e/v1/batch -H "$AUTH" -H 'content-type: application/json' \
  -d '{"batch":[{"type":"track","event":"pipeline.checked","anonymousId":"runbook"}]}'

# accepted events, newest first
kubectl -n rybbit exec deploy/clickhouse -- clickhouse-client -q \
  "SELECT received_at, app, type, event FROM events_raw.events ORDER BY received_at DESC LIMIT 5"
kubectl -n rybbit exec deploy/clickhouse -- clickhouse-client -q \
  "SELECT timestamp, event_name, hostname FROM clickhouse.events ORDER BY timestamp DESC LIMIT 5"

# rejected events and the reason
homelab logs query '{job="event-pipeline", outcome="rejected"}' --since 1h
```

Alerts: `EventPipelineDown` (Vector unreachable for 10m) and `EventPipelineDeliveryErrors` (a Rybbit or ClickHouse sink failed requests in the last 30m), both in `stacks/monitoring/modules/monitoring/alert_rules/application-health.yaml`. Rybbit and GlitchTip dashboards have Uptime Kuma monitors through `ingress_factory`.

Vector's own counters are on port 9598 (`kubectl -n rybbit port-forward deploy/event-pipeline 9598`, then `/metrics`): `vector_component_sent_events_total` and `vector_component_errors_total` per component.

Rybbit and ClickHouse write in batches, so a new event can take a few seconds to appear.

## Test the pipeline config

`files/vector.yaml` carries unit tests. Run them before landing a change:

```sh
T=$(mktemp -d); mkdir -p $T/keys $T/secrets $T/data
printf 'write_key,app,hostname,site_id\ntestkey,tv,tv.viktorbarzin.me,1\nshopkey,shop,shop.example,7\n' > $T/keys/keys.csv
printf x > $T/secrets/ingest_api_key; printf x > $T/secrets/clickhouse_password
docker run --rm -v $PWD/stacks/rybbit/files/vector.yaml:/etc/vector/vector.yaml:ro \
  -v $T/keys:/etc/vector/keys:ro -v $T/secrets:/etc/vector/secrets:ro -v $T/data:/var/lib/vector \
  docker.io/timberio/vector:0.63.0-debian test /etc/vector/vector.yaml
```

## Replay events into Rybbit

The sinks buffer in memory. A disk buffer held small writes without the sink ever reading them (seen on 0.61.0, 2026-11-09). Events in flight when Vector restarts can be lost on the way to Rybbit, but `events_raw.events` keeps every event Vector accepted, with the original Segment message in `payload`. To fill a gap, select the rows for the window and post them again to `/_t/e/v1/batch` with the app's Write key. Rybbit does not deduplicate, so take only the missing window.

## Bootstrap (done 2026-11-09)

The Rybbit instance had no users and sign-up was closed. The first admin was created by:

1. A one-off apply with sign-up open, limited to the backend: `scripts/tg apply -var rybbit_signup_open=true -target=kubernetes_deployment.rybbit` from `stacks/rybbit`.
2. `POST /api/auth/sign-up/email` from inside the pod with the Vault credentials.
3. A normal apply to close sign-up again.

The organization, the two sites (both with First-Party Proxy on, `saltUserIds` off) and the `event-pipeline` API key were then created through the API with the admin session. Nobody else has signed up: `SELECT email FROM "user"` in the `rybbit` database returns only the admin.

Repeat this only for a fresh database. Rybbit's API key routes are `POST /api/user/api-keys` (create, body `{"name", "permissions": {"ingest": ["write"]}}`), `GET /api/auth/api-key/list` and `POST /api/auth/api-key/delete`.

## Known gaps

- Rybbit's MCP query user (`rybbit_query`) is not created, because the ClickHouse `default` user has `access_management` off. Rybbit logs this at start. The dashboard does not use that user.
- Funnels in Rybbit count sessions, not Persons (ADR-0041, Consequences).
