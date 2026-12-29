# Basket

Basket collects a daily Price for groceries from UK Chains (London) and Bulgarian Chains (Sofia), reads paper Receipts with Claude, and splits a shared shop. Invited Shoppers use it at `https://basket.viktorbarzin.me`; agents use its API and MCP server. Code: Forgejo `viktor/basket` (public), with the specs in `specs/001-prices` to `specs/004-explore` there. Stack: `stacks/basket`, a `modules/kubernetes/tanstack_app` call plus a worker.

## Shape

```mermaid
flowchart LR
  B[Shopper, browser] -->|Authentik OIDC| W
  A[Agent] -->|"Bearer JWT, /api/v1 and /api/mcp"| W
  subgraph ns[namespace basket]
    W["Deployment basket<br/>web, :3000, /metrics :9090"]
    subgraph wp[Deployment basket-worker]
      K["worker<br/>pg-boss"]
      F["fetch sidecar<br/>curl_cffi, 127.0.0.1:8081"]
    end
  end
  W --> PG[(CNPG Postgres, database basket)]
  K --> PG
  W --> S3[(Garage bucket basket, 20 GiB)]
  K --> S3
  K -->|"/v1/chat/completions, no_tools"| C[claude-agent-restricted]
  K -->|CDP :9222, Ocado, Sainsbury's| CH[chrome-service]
  K --> F -->|Chrome TLS fingerprint| UK[Tesco, Waitrose, M&S]
  K -->|plain fetch| O[Other Chains, the Bulgarian gov file]
  P[Prometheus] -->|basket_source_* gauges| W
```

| Piece | Value |
|---|---|
| Images | `ghcr.io/viktorbarzin/basket` (web, migrate init container, worker) and `ghcr.io/viktorbarzin/basket-fetch` (sidecar), public packages built by GitHub Actions on the mirror `ViktorBarzin/basket` |
| Web | Deployment `basket`, 1 replica, `Recreate`. `auth = "app"`, sign-up by request: Viktor approves at `/admin/requests`. Groups Basket Users, Basket Admins and Basket Agents |
| Worker | Deployment `basket-worker`, 1 replica, `Recreate`, `entrypoints/worker.js` from the app image. pg-boss schedules in the app's database run each Source once a day, so turning a Source off is a row change in the app, not an apply. It serves no `/metrics`; the Source gauges come from the web pod |
| Fetch sidecar | Container `fetch` in the worker pod, on `127.0.0.1:8081` only, so it needs no Service or NetworkPolicy. One upstream request per call, never a retry. Liveness probe runs `python3` inside the container, because the kubelet's httpGet cannot reach a loopback-only port |
| Database | `basket` on the shared CNPG cluster, `connection_limit = 10` (`stacks/dbaas` `app_databases`). Peak 9: web 5, migrate 1, worker 3 (`JOB_POOL_MAX`). Password from Vault static role `pg-basket`, rotated Tuesdays at 10:05 UTC |
| Bucket | Garage `basket`, 20 GiB (`stacks/garage` `app_buckets`): `kzp/` the Bulgarian government's daily ZIPs, `leaflets/` Lidl UK PDFs, `receipts/<sub>/` photo tiles. Both pods read it through the ExternalSecret `basket-bucket` |
| Claude | claude-agent-service's restricted pod, `http://claude-agent-restricted.claude-agent.svc.cluster.local:8080`, chat completions with `no_tools`. No new spend |
| Chrome | chrome-service on 9222 for Ocado and Sainsbury's (`ocado-cdp`, `sainsburys-cdp`). Its NetworkPolicy admits namespace `basket` for pods labelled `app=basket-worker` only; the web pod faces the internet and CDP has no password |
| London egress | `LONDON_PROXY_URL=http://10.3.2.6:8888`, tinyproxy on the London Flint over the tunnel (`docs/architecture/london-site.md`, "Egress proxy"), in both worker containers. A Source uses it when its `egress` row is `london`, set by hand in the app's database (the seed leaves `egress` alone). A browser Source cannot use it: its pages leave from chrome-service |

## Secrets

| Vault path | Keys | Read by |
|---|---|---|
| `secret/basket` | `better_auth_secret`, `oidc_client_id`, `claude_agent_token` | the module's ExternalSecrets `basket-auth` and `basket-secrets` |
| `secret/generated/basket/oidc` | `client_secret` | written by the module from Authentik |
| `secret/garage-apps/basket` | `S3_*` | ExternalSecret `basket-bucket` |
| `database/static-creds/pg-basket` | password | ExternalSecret `basket-db-creds` |
| `secret/basket-agent` | `app_password` | the first agent account, `svc-basket-agent`; written by `module.agent_token` in `stacks/basket/authentik.tf` |

`claude_agent_token` is a copy of `secret/claude-agent-service` `api_bearer_token`, the one caller token the restricted pod accepts (`stacks/claude-agent-service/restricted.tf`). The service has no per-caller tokens for chat completions. After that token rotates, copy it again:

```sh
vault kv patch secret/basket claude_agent_token="$(vault kv get -field=api_bearer_token secret/claude-agent-service)"
```

## Alerts

`basket_.+` is on the `kubernetes-service-endpoints` keep allowlist. The web pod reads the Source gauges from Postgres at scrape time, so they hold across restarts. Rule group `Basket` (`stacks/monitoring/modules/monitoring/alert_rules/basket.yaml`), both `warning`:

| Alert | Fires when |
|---|---|
| `BasketSourceStopped` | an active Source's newest Run ended `blocked` (401, 403 or 429), `failed` or `empty`; at once, and until its next Run ends |
| `BasketSourceStale` | an active Source's newest `ok` Run is older than its freshness limit, for 30 minutes |

A Source's last Runs:

```sh
homelab k8s db basket -- "select r.started_at, r.outcome, r.stop_status, r.stop_reason, r.requests_by_status from run r join source s on s.id = r.source_id where s.slug = '<source>' order by r.started_at desc limit 5"
```

Do not retry a blocked site by hand from the devvm: it shares the home address. Viktor switches the group on at notify.viktorbarzin.me. `tests/basket-alerts.test.sh` runs promtool unit tests on the group.

## Agents

`homelab how` sends grocery price questions here: the API at `https://basket.viktorbarzin.me/api/v1`, the MCP server at `/api/mcp` and the guide at `/agents`. An agent sends an Authentik JWT of a service account in Basket Agents as a Bearer token (app-stack `docs/stack.md`, "API clients").

The provider allows the `client_credentials` grant. The first agent account is `svc-basket-agent` in Basket Agents (`stacks/basket/authentik.tf`), with its app password in Vault `secret/basket-agent` `app_password`. A token lasts 15 minutes:

```sh
curl -s https://authentik.viktorbarzin.me/application/o/token/ \
  -d grant_type=client_credentials -d client_id=basket -d username=svc-basket-agent \
  --data-urlencode password="$(vault kv get -mount=secret -field=app_password basket-agent)" \
  -d scope='openid profile' | jq -r .access_token
```

An unlinked agent sees shared data only. A Shopper links it on `/agents` to share their own data. Another agent gets its own account: copy `authentik_user.agent` and `module.agent_token` with a new name and Vault path.

## CI and deploy

`viktor/basket` is in `stacks/ci-route/repos.txt`, so a push to Forgejo `master` starts the GitHub build through ci-route. Woodpecker repo 619 (`ViktorBarzin/basket`) runs its deploy. Its deploy sets the images of Deployments `basket` and `basket-worker`.

The deploy role `ci-deploy-basket` comes from `"619" = "basket"` in `ci_deploy_repos` (`stacks/woodpecker/repo-accounts.tf`); its RoleBinding lives in namespace `basket`, so it was applied after the stack's first apply (2026-12-22).
