# ci-route

ci-route starts each listed repo's GitHub workflows when Forgejo reports a push. It replaced the relay pipelines on 2026-12-28: an app push used to start the app's `.woodpecker/build.yml`, which started infra's `.woodpecker/ci-route.yml`. Design: `docs/architecture/ci-cd.md`, "ci-route". Code: `ci/route/` (`service.py`, `rules.py`, `ci_route.py`). Stack: `stacks/ci-route`.

```
Forgejo push ──system webhook──> ci-route ──workflow_dispatch──> GitHub Actions (runner=ubuntu-latest)
                                    │                         └─> GitHub Actions (runner=homelab)
                                    │                               + Woodpecker gha-runner pipeline
                                    └── backstop every 20 min: Forgejo tips vs GitHub runs
```

## State

| Setting | Where | Now |
|---|---|---|
| Dry run (decide and log, dispatch nothing) | `stacks/ci-route/main.tf` `local.dry_run` | off since 2026-12-28: the service starts every build |
| Repos that build | `stacks/ci-route/repos.txt` | 53 Forgejo repos; none keeps a relay `.woodpecker/build.yml` |
| GitHub tokens | Vault `secret/ci-route` `github_token_<owner>` | `github_token_viktorbarzin` set (fine-grained, no expiry); every listed repo mirrors to ViktorBarzin, so `github_token_immovika` stays empty |
| Woodpecker token for gha-runner | Vault `secret/ci-route` `woodpecker_token` (user `ci-route-bot`), repo id in `local.runner_woodpecker_repo` (621, `viktor/gha-runner`) | set; starts repo 621 and gets 404 on repos 1 and 82 |

## What happened to a commit

```sh
curl -s "https://ci-route.viktorbarzin.me/routes?repo=viktor/<repo>&sha=<sha>" | jq
```

`pushes[].decisions` says which workflows the push starts and why (`match`, `unknown-files`, or the reason it skips: `branch`, `tag`, `paths`). `pushes[].ignored` is set for a push that builds nothing (`not-listed`, `skip-ci`, `deleted`, `no-github-mirror`, `rules-error`). `routes[]` holds each route's `result` (`hosted`, `homelab`, `already-building`, `not-routed`, `mirror-timeout`, `failed`; `would-*` in a dry run) and, once asked, the GitHub `run`.

Logs: `homelab logs query '{namespace="ci-route"}' --since 1h`. Each push is one `"event": "push"` line, each route one `"event": "route"` line.

## Start a build by hand

```sh
curl -s -X POST https://ci-route.viktorbarzin.me/route \
  -H "Authorization: Bearer $(vault kv get -field=api_token secret/ci-route)" \
  -d '{"repo":"ViktorBarzin/<repo>","workflow":"build.yml","ref":"master","force":""}'
```

`force` is `""`, `homelab`, `hosted` or `hosted-only`. The call returns when the route is done; `result` `not-routed` means a `hosted-only` workflow was not dispatched.

## Add a repo

1. The repo needs a GitHub push mirror on Forgejo and its workflows need `workflow_dispatch` with the `runner` input (app-template has both).
2. Add `owner/name` to `stacks/ci-route/repos.txt` and land it; the service re-reads the file when the ConfigMap changes.
3. If the repo builds anything other than `build.yml` on its default branch, commit `.ci-route.yml` to its root (format in `ci/route/rules.py`). A bad file builds nothing and posts to Slack.

`scripts/offinfra-onboard` does steps 1 and 3 for a new app and prints step 2: its `ci/route/migrate.py` turns each workflow's `on.push` into `workflow_dispatch` with the `runner` input and writes the push filters to `.ci-route.yml`, or writes no file when `build.yml` on `master` is the only build. A repo needs no Woodpecker token to build.

## Alerts

| Alert | Meaning | First step |
|---|---|---|
| `CIRouteDown` | the pod is not serving | `kubectl -n ci-route get pods`; its backstop builds missed pushes when it starts |
| `CIRouteRoutesFailing` | a route raised, or a `.ci-route.yml` does not parse | the Slack message names the repo; logs `|= "route-error"` |
| `CIRouteMissedBuild` | the backstop found a tip with no run and started it | no `push` log line for the commit: Forgejo did not deliver the hook |
| `CIRouteMirrorBehind` | GitHub lacks the Forgejo tip | the push mirror's `last_error`; `POST /api/v1/repos/<repo>/push_mirrors-sync` |
| `CIRouteBackstopStale` | no backstop pass in an hour | logs `|= "backstop"`; an API or token failure |
| `CIRouteGitHubTokenExpiring` | a GitHub token expires in under 14 days | make a new one (Tokens, below) |

## Tokens

Each GitHub owner whose repos build has one fine-grained token in `secret/ci-route` `github_token_<owner, lower case>`:

- Resource owner: the owner. Repository access: All repositories (the minutes check lists the owner's private repos).
- Repository permissions: Actions read and write (dispatch, runs, jobs), Contents read (commits, compare), Metadata read.
- Account permissions (user owners): Plan read, for the billing usage the minutes gate reads. An organisation owner needs Organization Administration read instead.

Put a new value with `vault kv patch secret/ci-route github_token_<owner>=<token>`; the ExternalSecret refreshes hourly and Reloader restarts the pod (`kubectl -n ci-route annotate externalsecret ci-route force-sync=$(date +%s) --overwrite` to go now).

## Restart

`kubectl -n ci-route rollout restart deploy/ci-route` is safe. Routes waiting for a mirror are dropped; the backstop pass one minute after start builds every listed tip GitHub has no run for.

## Woodpecker token

ci-route starts the gha-runner pipeline (Forgejo `viktor/gha-runner`, Woodpecker repo 621) as `ci-route-bot`, a restricted Forgejo account with Write on that repo only. Woodpecker mints no token for another user, so a new token comes from signing in as the bot: open `https://ci.viktorbarzin.me` in a private window, sign in with Forgejo as `ci-route-bot` (password: `vault kv get -field=bot_password secret/ci-route`), open `/user/cli-and-api`, copy the token, then `vault kv patch secret/ci-route woodpecker_token=<token>`. Check it: `curl -s -H "Authorization: Bearer <token>" https://ci.viktorbarzin.me/api/user | jq .login` prints `ci-route-bot`, and `POST /api/repos/1/pipelines` with it answers 403.

## Cut-over from the dry run

Steps 0 to 6 are done (2026-12-28); step 7 is left.

0. Gate: `python3 ci/route/dry_run_report.py <since>` (dry run started 2026-12-28T16:37Z) lists every push to a listed repo with the workflows ci-route would start next to the relay's, and where each would build. Done: 17 of 18 live pushes and 238 of 247 replayed ones matched; the rest are designed differences, such as app-stack's release tags, which build nothing now.
1. Viktor makes the fine-grained token for each owner whose repos build (Tokens, above; today only `ViktorBarzin`) and puts it in `secret/ci-route`. Done.
2. In `stacks/ci-route/main.tf` set `local.dry_run = false` and `local.runner_woodpecker_repo = "621"`, and drop the `GITHUB_TOKEN_FALLBACK` entry. Done.
3. Dropped: no caller needs `.woodpecker/ci-route.yml` as a thin client, since `homelab deploy tv` calls `POST /route` itself (homelab v0.89).
4. Each listed repo's `.woodpecker/build.yml` was deleted after its steps were checked against ci-route's rules for the repo. kms-website, crowdsec_web and immich-rate built end to end through ci-route on the deletion push; the rest were deleted with `[skip ci]`. terminal-lobby's release tests and tv's build filter test read the relay and read `.ci-route.yml` now.
5. `woodpecker_api_token` in `ci_repo_secrets` (`stacks/woodpecker/main.tf`) holds only repo 1 and the two GitHub-only relays below, and the other copies are deleted; tripit's second registration (Woodpecker repo 165) is gone; app-stack's template, `ci/route/migrate.py` and `scripts/offinfra-onboard` add a repo to `repos.txt` instead of writing a relay.
6. realestate-crawler (GitHub only, no Forgejo repo) builds on GitHub push triggers: `build-web.yml` and `build-openrent.yml` on `paths: [web/**, '!web/floorplan-ocr/**']`, `build-floorplan-ocr.yml` on `paths: [web/floorplan-ocr/**]`. Its relay, its `web-catchup` pipeline and Woodpecker cron 71 are deleted.
7. `homelab deploy tv` calls `POST /route` since homelab v0.89. Delete `.woodpecker/ci-route.yml`, `ci/route/dry_run_report.py` and infra's `.woodpecker/gha-runner.yml`, and drop repo 1 from `gha_runner_repo_ids` (`stacks/woodpecker/gha_runner_scratch.tf`). Two GitHub-only repos with no Forgejo repo still have a relay that starts `.woodpecker/ci-route.yml`: ViktorBarzin/infra-onboarding (Woodpecker repo 79) and ViktorBarzin/council-complaints (585), each with one `build-and-deploy.yml` step on its default branch. Move them to GitHub push triggers as in step 6 first; then `woodpecker_api_token` leaves `ci_repo_secrets`, and its copies on repos 1, 79 and 585 go.
