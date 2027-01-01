# ci-route

ci-route starts each listed repo's GitHub workflows when Forgejo reports a push. Until 2026-12-28 a Woodpecker relay pipeline in each app did this, one pod per push. Design: `docs/architecture/ci-cd.md`, "ci-route". Code: `ci/route/` (`service.py`, `rules.py`, `ci_route.py`). Stack: `stacks/ci-route`.

```
Forgejo push ──system webhook──> ci-route ──workflow_dispatch──> GitHub Actions (runner=ubuntu-latest)
                                    │                         └─> GitHub Actions (runner=homelab)
                                    │                               + Woodpecker gha-runner pipeline
                                    ├── homelab sweep every 60 s: a queued homelab job with no
                                    │   gha-runner pipeline of its repo gets one
                                    └── backstop every 20 min: Forgejo tips vs GitHub runs
```

## State

| Setting | Where | Now |
|---|---|---|
| Dry run (decide and log, dispatch nothing) | `stacks/ci-route/main.tf` `local.dry_run` | off since 2026-12-28: the service starts every build |
| Repos that build | `stacks/ci-route/repos.txt` | 50 Forgejo repos |
| API token for `POST /route` | Vault `secret/ci-route/api` `api_token` | set; admins and emo (`projects-emo`) read it, for `homelab deploy tv` |
| GitHub tokens | Vault `secret/ci-route` `github_token_<owner>` | `github_token_viktorbarzin` set (fine-grained, no expiry); every listed repo mirrors to ViktorBarzin, so `github_token_immovika` stays empty |
| Woodpecker token for gha-runner | Vault `secret/ci-route` `woodpecker_token` (user `ci-route-bot`), repo id in `local.runner_woodpecker_repo` (621, `viktor/gha-runner`) | set; starts repo 621 and gets 404 on repos 1 and 82 |

## What happened to a commit

```sh
curl -s "https://ci-route.viktorbarzin.me/routes?repo=viktor/<repo>&sha=<sha>" | jq
```

`pushes[].decisions` says which workflows the push starts and why (`match`, `unknown-files`, or the reason it skips: `branch`, `tag`, `paths`). `pushes[].ignored` is set for a push that builds nothing (`not-listed`, `skip-ci`, `deleted`, `no-github-mirror`, `rules-error`). `routes[]` holds each route's `result` (`hosted`, `homelab`, `already-building`, `not-routed`, `mirror-timeout`, `failed`; `would-*` in a dry run) and, once asked, the GitHub `run`.

Logs: `homelab logs query '{namespace="ci-route"}' --since 1h`. Each push is one `"event": "push"` line, each route one `"event": "route"` line.

## A homelab job waits with no runner

The gha-runner pipeline started at dispatch exits once no homelab job of the repo has waited for 15 s, and GitHub sometimes creates a job later than that. The homelab sweep covers it: every 60 s it lists the unfinished runs of each repo the service sent to the homelab runner and, for a queued job labelled `homelab`, starts the pipeline when Woodpecker repo 621 has none created, pending or running for that repo. Logs: `|= "homelab-job-waiting"` (started one), `|= "homelab-job-stuck"` (3 pipelines did not take the job; Slack has the run link). For a stuck job, read the last repo 621 pipelines' logs before starting another by hand.

## Start a build by hand

```sh
curl -s -X POST https://ci-route.viktorbarzin.me/route \
  -H "Authorization: Bearer $(vault kv get -field=api_token secret/ci-route/api)" \
  -d '{"repo":"ViktorBarzin/<repo>","workflow":"build.yml","ref":"master","force":""}'
```

`force` is `""`, `homelab`, `hosted` or `hosted-only`. The call returns when the route is done; `result` `not-routed` means a `hosted-only` workflow was not dispatched.

## Add a repo

1. The repo needs a GitHub push mirror on Forgejo and its workflows need `workflow_dispatch` with the `runner` input (app-template has both).
2. Add `owner/name` to `stacks/ci-route/repos.txt` and land it; the service re-reads the file when the ConfigMap changes.
3. If the repo builds anything other than `build.yml` on its default branch, commit `.ci-route.yml` to its root (format in `ci/route/rules.py`). A bad file builds nothing and posts to Slack.

`scripts/offinfra-onboard` does steps 1 and 3 for a new app and prints step 2: its `ci/route/migrate.py` turns each workflow's `on.push` into `workflow_dispatch` with the `runner` input and writes the push filters to `.ci-route.yml`, or writes no file when `build.yml` on `master` is the only build. A repo needs no Woodpecker token to build.

## Remove a repo

When an app retires, delete its line from `repos.txt` in the same change, and its line in `stacks/renovate/files/config-apps.js` or `not-renovated.txt` (`scripts/check-renovate-coverage.sh` fails on a `not-renovated.txt` line for a repo that no longer builds). A listed repo keeps building on every push, and its Woodpecker deploy fails on the missing namespace.

## Alerts

| Alert | Meaning | First step |
|---|---|---|
| `CIRouteDown` | the pod is not serving | `kubectl -n ci-route get pods`; its backstop builds missed pushes when it starts |
| `CIRouteRoutesFailing` | a route raised, or a `.ci-route.yml` does not parse | the Slack message names the repo; logs `|= "route-error"` |
| `CIRouteMissedBuild` | the backstop found a tip with no run and started it | no `push` log line for the commit: Forgejo did not deliver the hook |
| `CIRouteMirrorBehind` | GitHub lacks the Forgejo tip | the push mirror's `last_error`; `POST /api/v1/repos/<repo>/push_mirrors-sync` |
| `CIRouteBackstopStale` | no backstop pass in an hour | logs `|= "backstop"`; an API or token failure |
| `AppBuildRedOnMaster` | a listed repo's master build has failed for over a day, so the app deploys nothing (gauge `ci_route_default_branch_failing_since_seconds`, set by each backstop pass) | `gh run view <id> -R <github repo> --log-failed`; fix it in the app repo, often a Renovate update it needs to follow |
| `CIRouteGitHubTokenExpiring` | a GitHub token expires in under 14 days | make a new one (Tokens, below) |

The alerts other than `CIRouteDown` read `ci_route_*` series, which reach Prometheus only because `ci_route_.+` is on the keep allowlist of the `kubernetes-service-endpoints` scrape job (`stacks/monitoring/modules/monitoring/prometheus_chart_values.tpl`). A new ci-route metric needs no change there; a rename outside that prefix leaves its alert with no series.

## Tokens

Each GitHub owner whose repos build has one fine-grained token in `secret/ci-route` `github_token_<owner, lower case>`:

- Resource owner: the owner. Repository access: All repositories (the minutes check lists the owner's private repos).
- Repository permissions: Actions read and write (dispatch, runs, jobs), Contents read (commits, compare), Metadata read.
- Account permissions (user owners): Plan read, for the billing usage the minutes gate reads. An organisation owner needs Organization Administration read instead.

Put a new value with `vault kv patch secret/ci-route github_token_<owner>=<token>`; the ExternalSecret refreshes hourly and Reloader restarts the pod (`kubectl -n ci-route annotate externalsecret ci-route force-sync=$(date +%s) --overwrite` to go now).

## Restart

`kubectl -n ci-route rollout restart deploy/ci-route` is safe. Routes waiting for a mirror are dropped; the backstop pass one minute after start builds every listed tip GitHub has no run for, and gives the homelab sweep each repo with an unfinished run.

## Woodpecker token

ci-route starts the gha-runner pipeline (Forgejo `viktor/gha-runner`, Woodpecker repo 621) as `ci-route-bot`, a restricted Forgejo account with Write on that repo only. Woodpecker mints no token for another user, so a new token comes from signing in as the bot: open `https://ci.viktorbarzin.me` in a private window, sign in with Forgejo as `ci-route-bot` (password: `vault kv get -field=bot_password secret/ci-route`), open `/user/cli-and-api`, copy the token, then `vault kv patch secret/ci-route woodpecker_token=<token>`. Check it: `curl -s -H "Authorization: Bearer <token>" https://ci.viktorbarzin.me/api/user | jq .login` prints `ci-route-bot`, and `POST /api/repos/1/pipelines` with it answers 403.

## Repos ci-route does not see

A repo with no Forgejo repo sends no webhook, so its GitHub workflows build on their own `on: push` triggers and need no Woodpecker pipeline:

| Repo | Builds on push to | Deploys |
|---|---|---|
| ViktorBarzin/realestate-crawler | `master`: `build-web.yml` and `build-openrent.yml` on `web/**` except `web/floorplan-ocr/**`, `build-floorplan-ocr.yml` on `web/floorplan-ocr/**` | Woodpecker deploy pipeline |
| ViktorBarzin/infra-onboarding | `master`: `build-and-deploy.yml` | Woodpecker repo 79 (k8s-portal) |

A repo that moves to Forgejo goes in `repos.txt` and turns its `on: push` into `workflow_dispatch` with `ci/route/migrate.py`.
