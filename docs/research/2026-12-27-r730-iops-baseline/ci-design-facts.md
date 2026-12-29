# CI design facts: relay pipelines, web-catchup, router-provision (2026-12-27)

Read-only. Nothing was changed. Source of truth is `forgejo/master` at `371d009f6` (20:18 UTC), read with `git show`; the local infra checkout is behind it. Live reads: Woodpecker API (repos, pipelines, crons, logs), Forgejo API (hooks, mirrors, raw files), one GitHub API read (app-template's hooks), Prometheus (`router_provision_*`), Vault key names only, and SSH `true` logins to the two routers and the PVE host. Scratch: `/tmp/node-iops/design/` (`repos.tsv`, `relay/<wp-id>.yml`, `repo7.json`, `repo1cron.json`). 7-day pipeline counts are from `/tmp/node-iops/ci-trace/pipelines7d.json` (12-20 19:10 to 12-27 19:10).

State after today's other-thread commits: `997c572f9` (infra push starts nothing; router-provision lost its push trigger, keeps its :17 cron), `9eb53abf9` (ci-route gates each repo on its owner's minutes), `29159d225` (ci-route skips a dispatch when a run already builds the tip), `bc486e21e`/`f6da8d128` (CI pod priority). None of them changed the relay shape, web-catchup or the router scripts.

---

## A. Relay pipelines

### The chain today, step by step

| # | Where | What happens | Credential |
|---|---|---|---|
| 1 | Forgejo `viktor/<repo>` | push; push mirror (`sync_on_commit: true`, interval 8h backstop) copies it to GitHub `ViktorBarzin/<repo>` | Forgejo mirror creds |
| 2 | GitHub mirror | GitHub's repo webhook (events push, PR, deployment; `content_type: form`) POSTs `https://ci.viktorbarzin.me/api/hook?access_token=<JWT>` | JWT in the hook URL (Woodpecker made it) |
| 3 | Woodpecker, GitHub forge (forge 1) | reads `.woodpecker/*.yml` and the changed files from GitHub, evaluates each step's `when` (event, branch, path include/exclude) | Woodpecker's GitHub OAuth |
| 4 | Relay pod (app `build.yml`) | `infra-ci:latest` (`pull: true`), `skip_clone`. Runs `ci-route --request <wf>` per matching step: `POST /api/repos/1/pipelines` with `{"branch":"master","variables":{"PIPELINE":"ci-route","ROUTE_REPO":CI_REPO_NAME,"ROUTE_WORKFLOW":wf,"ROUTE_REF":CI_COMMIT_TAG or CI_COMMIT_BRANCH,"ROUTE_FORCE":""}}`, 3 tries 15 s apart | repo secret `woodpecker_api_token`: the **admin** Woodpecker token (`/api/user` says `admin: true`), synced to 59 app registrations |
| 5 | Infra `ci-route.yml` (repo 1, manual event) | `ci-route` (`ci/route/ci_route.py`, 407 lines, tests `test_ci_route.py`): (a) waits while an earlier route of the same repo/workflow/ref started in the last 300 s still runs (reads repo 1's manual pipeline list); (b) `GET /repos/{o}/{r}/commits/{ref}` then `actions/workflows/{wf}/runs?head_sha=` and skips if a run is queued or in progress at the tip; (c) force, else `GET /repos/{o}/{r}` private flag, else billing: `/users/ViktorBarzin/settings/billing/usage` or `/orgs/<owner>/...` plus the owner's private repo list, gate 1,950 weighted minutes; (d) hosted: `POST .../dispatches {"ref":ref,"inputs":{"runner":"ubuntu-latest"}}`, then polls 180 s for a billing refusal; (e) homelab or refused: dispatch with `runner=homelab` and `POST /api/repos/1/pipelines {"PIPELINE":"gha-runner","RUNNER_REPO":repo}`; (f) Slack on failure unless `hosted-only` | `github_ci_token` (Vault `secret/ci/global`, a copy of `secret/viktor` `github_pat`, every scope; repo 1 only) and `woodpecker_api_token` |
| 6 | GitHub Actions | `workflow_dispatch` builds the **tip** of the ref, pushes ghcr, then POSTs the app's own Woodpecker registration (`deploy.yml`, manual) | GitHub repo secret `WOODPECKER_TOKEN` |
| 7 | gha-runner (only when routed homelab) | `.woodpecker/gha-runner.yml` on `woodpecker-agent-builder`: registers JIT runners labelled `homelab` until no job of `RUNNER_REPO` waits 15 s; DinD service, buildkitd for images | `github_ci_token` |

What the in-cluster build path needs from routing: one dispatch with `runner=homelab` and one `POST /api/repos/1/pipelines` with `PIPELINE=gha-runner`, `RUNNER_REPO=<name or owner/name>`. gha-runner finds the waiting jobs itself.

### Volume and reach

| Fact | Value |
|---|---|
| Relay pipelines, 7 d | 207 in 40 repos; 198 success; p50 17 s, p90 50 s |
| ci-route pipelines, 7 d | 245 (54 repo/workflow/force combos); 242 success; p50 26 s, p90 52 s, max 500 s |
| gha-runner pipelines, 7 d | 101 (tatkovagradina 15, cloud 14, tv 13, crawler 8, ...) |
| Pods/day | relay 92, ci-route 105 incl. workspace helpers; ~200k guest disk ops/day (ci-waste.md) |
| Repos with a relay file | 53 on Forgejo (`.woodpecker/build.yml`) plus `immovika/realestate-crawler`, which lives on **GitHub only** (no Forgejo repo) |
| Route steps | 68 distinct (65 Forgejo + 3 crawler); 44 are `build.yml` |
| Rules beyond "push to master" | path filters in 7 repos (tv, tripit, offline-reader, cloud, infra-map, terminal-lobby, crawler); tag events in 5 (agentmd, app-kit, portal-immich-frame, telemetry, browser-bridge); other branches in 3 (broker-sync `main`/`phase-0-scaffold`, beadboard `main`, priority-pass `main`); one force flag (tv `android.yml --hosted-only`) |
| Double registration | tripit is registered twice (165 Forgejo forge, 167 GitHub forge); both run the relay, so each tripit push routes twice (dedupe in step 5b stops the second build) |
| Token holders without a relay file | audiblez-web (archived), infra-onboarding, audiobook-search, council-complaints |
| Non-push callers of the ci-route pipeline | `homelab deploy tv`: `cli/release_server.go` (server-image.yml, no force) and `cli/release_github.go` (android.yml, `hosted-only`, reads exit 3); 20 of 245 routes in 7 d were forced `homelab` from somewhere other than a relay file (not traced) |
| New repos | app-kit `template/.woodpecker/build.yml`, app-template, `ci/route/migrate.py` and `scripts/offinfra-onboard` all create the relay |

### Facts a webhook service depends on

- **Forgejo can send it.** Forgejo 17.0.3. Per-repo webhooks are already in Terraform: `stacks/forgejo-acl` `forgejo_repository_webhook.fixer` posts to `http://claude-agent-service.claude-agent.svc.cluster.local:8080/hooks/forgejo` with an HMAC secret from Vault. Forgejo also has org and instance-wide (system) webhooks; `GET /api/v1/admin/hooks` returns `[]` today. Terraform provider support for system hooks: not checked.
- **Allowed targets:** `FORGEJO__webhook__ALLOWED_HOST_LIST = *.svc.cluster.local,ci.viktorbarzin.me,*.viktorbarzin.me`. `DELIVER_TIMEOUT = 30` s.
- **Auth:** each hook has a secret; Forgejo sends `X-Forgejo-Signature` = HMAC-SHA256 of the body, and can also send an `Authorization` header. Delivery id in `X-Forgejo-Delivery`.
- **Payload:** `ref`, `before`, `after`, `commits[]` (newest 15, `PAYLOAD_COMMIT_LIMIT`), `repository.full_name`, `private`, `default_branch`, `pusher`. Commits carry added/modified/removed lists: Woodpecker got changed files from 542 of 543 Forgejo push hooks on repo 82. More than 15 commits or a force push needs `GET /repos/{o}/{r}/compare/{before}...{after}`.
- **Mirror race:** a Forgejo hook fires at push time, before GitHub has the commit. Measured on viktor/jobs: Forgejo push to Woodpecker relay start 2 s, 2 s, 7 s. `workflow_dispatch` builds whatever GitHub's tip is, so the service must wait until GitHub's `commits/{ref}` equals `after` (or newer). Mirror errors show in `GET /repos/{o}/{r}/push_mirrors` `last_error`.
- **Ack fast, route later:** a route takes p50 26 s, p90 52 s, up to 500 s (earlier-route wait plus the 180 s refusal watch). With a 30 s delivery timeout the routing must run after the 2xx.
- **Retries:** Forgejo does not re-send a failed delivery by itself as far as I know (Gitea lineage; not verified on 17.0.3); the UI can replay one. GitHub does not either. Missed deliveries happen: the crawler lost two pushes (12-02 Woodpecker 400, 12-07 no pipeline).
- **Idempotency today:** GitHub-side "run active at tip" check plus the wait on earlier routes, which reads Woodpecker's pipeline list. A single service can hold that per (repo, workflow, ref) itself. Because dispatch builds the tip, coalescing a burst of pushes to one dispatch loses nothing.
- **Rules must leave `.woodpecker/`.** While `.woodpecker/build.yml` exists, Woodpecker keeps running it on GitHub's webhook. Woodpecker path semantics to copy: include matches any file; exclude skips only when every changed file matches; no changed files passes.
- **Reach from the cluster:** Woodpecker API at `http://woodpecker-server.woodpecker.svc.cluster.local/api` (used by `vault-woodpecker-sync`); GitHub API egress exists (ci-route pods use it).
- **Token scope:** `github_ci_token` has every scope and today lives only in short-lived repo-1 pods. The 2026-11-26 plan had proposed fine-grained `Actions: rw, Contents: r, Plan: r` for routing; Viktor chose to reuse the PAT. A long-running service would hold it continuously.
- **Removing the relay drops the admin Woodpecker token from 58 app registrations** (`ci_repo_secrets` in `stacks/woodpecker/main.tf`); the crawler's web-catchup is the only other user.
- **Woodpecker registrations stay** for `deploy.yml`; GitHub keeps posting pushes to Woodpecker, which creates no pipeline when no workflow matches.

### Design choices and the facts each depends on

| Choice | Options | Facts |
|---|---|---|
| Where it runs | new small Deployment; a route in claude-agent-service (already takes Forgejo hooks with HMAC, restart group 2-user-facing); webhook-handler (Go, HMAC check, FB/WhatsApp, 3-nice-to-have); a Cloudflare Worker | in-cluster URL avoids the NAT hairpin that dropped repo-82 hooks; route logic is Python with tests; it needs GitHub egress, the Woodpecker API and both tokens; infra and cloud-builder keep GitHub push triggers, so app builds already depend on the cluster |
| How Forgejo reaches it | 53 per-repo hooks in Terraform (pattern exists) or one system hook | system hook would also see infra, Cloud and every other repo, so the service filters by rules; provider support unverified |
| Where trigger rules live | per-repo file read at `after` through the Forgejo API, or one map in infra | 68 steps; 7 path-filtered, 5 tag, 3 non-master |
| GitHub/Woodpecker access | reuse `github_ci_token` + admin Woodpecker token, or narrower tokens | admin Woodpecker token is needed only to start gha-runner |
| Failure handling | queue in memory, durable queue, or a reconcile loop (each repo's master sha vs runs on GitHub) | no automatic redelivery; 2 known missed pushes; Slack-on-failure exists today |
| Callers other than pushes | keep `ci-route.yml` for `homelab deploy tv`, or an authenticated HTTP endpoint that returns the route result | `release_github.go` needs the `hosted-only` exit 3 |
| The crawler | GitHub webhook to the service, or GitHub `on: push` with `paths` | its canonical repo is GitHub immovika; its `build-api.yml` and `build-frontend.yml` already use GitHub `on: push` |
| Migration | service live and deduping first, then delete 53 relay files in one tagged batch, update app-kit template, app-template, migrate.py, offinfra-onboard, `ci_repo_secrets`, drop tripit's second registration | a deleted file before the service works means pushes build nothing; both running means double routes (dedupe catches most) |

---

## B. realestate-crawler `web-catchup`

- **What it is:** `.woodpecker/web-catchup.yml` + `web_catchup.py` in `immovika/realestate-crawler` (GitHub, Woodpecker repo 7). Hand-made cron id 71, `40 * * * *`, not in Terraform. Clones depth 500 with full trees (105 MB), lists the newest 200 push/manual pipelines, and if none started a build whose `web/` equals master's, starts `build.yml` as a manual `PIPELINE=web-build` pipeline.
- **Why (commit `2faf7c19`, 2026-12-04, bead wm-o73s):** on 12-02 Woodpecker 3.19.0 answered GitHub's push of `4b0282b` with 400 "failure to parse hook" (its call to GitHub's compare API failed); GitHub does not resend, so a `web/` change sat unbuilt.
- **Record since 12-04:** 549 cron runs: 544 success, 4 failed (Woodpecker API timeouts, last 12-27 00:40). It started a build **once**: 12-07 19:41 (#699) for `bfe41b95`, a merge pushed about 18:42 that got no push pipeline. The other three `web-build` runs (12-08, 12-10 x2) were started by hand. Every other run printed "is built".
- **ADR-0064 phase 5** only dropped `--force-homelab` (crawler commit `078a87df`); the plan does not mention web-catchup. The relay still routes through Woodpecker, so the missed-hook risk it guards still exists.
- **If it stops:** a `web/` push that Woodpecker never turns into a pipeline stays unbuilt and undeployed until the next `web/` push or a manual web-build. Nothing else covers that: no other repo has a catch-up, and the A service as specified (Forgejo hooks) would not see this GitHub-only repo.
- **Cheaper ways to cover the same case:** GitHub `on: push` with `paths: web/**` on the three web workflows removes both the relay and the gap (loses only the homelab fallback; immovika used 43 of 2,000 minutes in December); or a reconcile in the A service that also polls GitHub. Dropping it: also delete cron 71 by API; repo 7's other cron `nightly` (id 3, @daily) matches no workflow.

---

## C. router-provision

- **Today:** `.woodpecker/router-provision.yml`, repo 1 only, cron `router-provision` (id 72, `17 * * * *`) or a manual run. Clones infra depth 1 (70 MB), two parallel `infra-ci` steps running `scripts/ci/router-provision.sh sofia|london`, Slack on failure.
- **Routers:** Sofia GL.iNet Flint 4 `root@192.168.1.1` (perimeter firewall); London Flint 2 `root@10.3.2.6` over WireGuard (fallback: LAN IPv6 with `HostKeyAlias`). Sofia's script also logs in to the PVE host `root@192.168.1.127`.
- **Tool:** POSIX sh over SSH (dropbear): copy files to the router's `/tmp`, then an idempotent `sh -s` heredoc. Local `python3` renders `forwards.py` (Sofia) and builds an `.ipk` (London). Lock `/tmp/provision.lock` on each router (15 min stale).
- **Reads from the repo:** `scripts/sofia-flint/`, `scripts/london-flint/`, `scripts/site-agent/`, `playbooks/files/opnsense/nat_port_forwards.yml`, `stacks/{phpipam,infra-map,netsec}/files/*.sh`, `scripts/ci/router-known-hosts`.
- **Writes:** Sofia: dropbear `authorized_keys` pins (backup, phpIPAM, infra-map, netsec, break-glass, `router-provision@ci`), init scripts, firewall includes, sysctls, dnsmasq servers, AdGuard config, WireGuard and Tailscale keys, site-agent and Mosquitto, cron lines, `sysupgrade.conf`; PVE `known_hosts`. London: opkg packages, drop-probe ipk, site-agent and Mosquitto, firewall and brute-force bans, masquerade fix.
- **Secrets:** CI path: Vault k8s role `ci`, `secret/woodpecker/router_provision_ssh_key`, `secret/woodpecker/pve_ssh_key`. Inside the scripts: `secret/viktor` (phpipam key, `sofia_breakglass_wg_*`), `secret/infra-map`, `secret/netsec`, `secret/breakglass`, `secret/wifi` (router tokens, MQTT).
- **Drift check:** no separate mode and no dry-run flag in either script (830 and 690 lines). A run repairs and prints `changed:`; UI-owned settings print `WARNING`. The wrapper pushes status, changes (cron runs only), warnings and timestamps to the Pushgateway; alerts `RouterProvisionFailing` (90m), `Stale` (no success in 3 h), `Reverted`, `Warnings` (2 h).
- **What the hourly run caught:** 7 days: Sofia once (12-26 08:41, `dnsmasq wrote /etc/dnsmasq.servers` + restart, with a DNS-upstream WARNING); London never. Since 12-19: London 5 consecutive hours on 12-19, the day the job started.
- **From the devvm (checked):** TCP 22 open and `ssh -o BatchMode=yes ... true` succeeds as wizard to all three hosts with his own key; `vault`, `python3`, `ssh-keygen`, `curl`, `jq` present; wizard's token (`vault-admin`) reads all seven paths. The Pushgateway is reachable outside the cluster on NodePort 30091 (PVE host uses it). Only an admin can run it: the scripts read `secret/viktor`.
- **Retiring the cron:** `local.woodpecker_crons` leaves unlisted crons alone, so it needs `enabled = false` or an API delete. With no hourly run, `RouterProvisionStale` fires 3.5 h after each hand run unless changed. The Sofia script keeps pinning `router-provision@ci`; London's copy of that key sits in LuCI. `docs/runbooks/site-agent.md` relies on the CI run to install site-agent; `resilience-drill.sh` avoids :12 to :25 for it. Docs to update: `ci-cd.md` (both), `networking.md`, `london-site.md`, `site-agent.md`, the alert file.
- **Verbs to copy:** `homelab tf apply` (presence claim, release on signal, streams a repo script); `homelab deploy tv` (fresh clone of landed master in a temp dir, `--check` plan mode, one-at-a-time lock in `/run/lock`); `homelab restart hold --dry-run`; `homelab ha ssh` (non-interactive ssh with the user's `~/.ssh/id_ed25519`); `scripts/ci-jobs` (records `job.<name>` last good commit in ConfigMap `woodpecker/infra-last-applied`, a ready record of "repo applied up to"). Or keep the yml manual-only and have the verb start it through the API, as `deploy tv` starts `publish-tv`.
