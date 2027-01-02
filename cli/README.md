# homelab

`homelab` is the unified, agent-facing CLI for operating this homelab — one
composable, JSON-capable surface for the operations agents run over and over,
discovered progressively at runtime. It is grown **in place** from this
directory (the former `infra-cli`), and the legacy webhook use-cases still work
(see below).

It encodes *actions*, never *judgment*: methodology (debugging, TDD, review) and
third-party/owned MCP servers (e.g. phpIPAM) are deliberately out of scope.

## Usage

```
homelab <command> [args]
homelab manifest [--json]    # list every verb + its read/write tier (discovery entrypoint)
homelab version
```

### v0.1 verbs — the infra inner-loop

| Command | Tier | What it does |
|---|---|---|
| `claim <kind>:<name> --purpose "…"` | write | claim a shared resource on the presence board (wraps `/usr/local/bin/presence`) |
| `release <kind>:<name>` | write | release a presence claim |
| `tf plan <stack>` | read | `scripts/tg plan` for a stack (resolved from cwd) |
| `tf validate <stack>` | read | `scripts/tg validate` |
| `tf fmt <stack>` | read | `tofu fmt -recursive` on the stack |
| `tf state <stack> <list\|mv\|rm\|show> [args]` | write | `scripts/tg state ...` for a stack; `fleet rename` moves the ha-fleet state with it |
| `tf force-unlock <stack> <lock-id>` | write | release a stuck state lock |
| `tf apply <stack> [tf args]` | write | `scripts/tg apply` — auto-claims `stack:<name>`, always releases, warns it's out-of-band. Refuses when a Woodpecker apply pipeline for master's commit is running or queued (push on repo 82, `ci-scheduled` cron or Run now on repo 1, younger than the 2 h pipeline timeout) and the stack is one CI has yet to apply (changed since the last good apply, or pending); it names the pipeline and says `homelab ci watch <sha>`. `HOMELAB_TF_APPLY_IGNORE_CI=1` skips the check for an apply CI will not make; a check that cannot reach Woodpecker or the marker warns and goes ahead. Extra args are forwarded, so `-target=<addr>` works (it was silently dropped before 2026-10-02, turning a targeted apply into a full one) |
| `work start <topic>` | write | create `.worktrees/<topic>` on `<user>/<topic>` off the remote's default branch (`<remote>/HEAD`: master in infra and Cloud, main in many other repos; asked of the remote with `git remote set-head --auto` when the clone has not recorded it, and an error when the remote names none), and symlink in each gitignored local file the repo lists in `.worktree-links` that the main checkout has (infra: the kubeconfig `config`); enter with native `EnterWorktree` |
| `work land [--verify-cmd "…"] [--no-verify] [--timeout <d>] [--json]` | write | merge the remote's default branch in → verify → push `HEAD` to it (non-ff retry re-verifies the merge; PR fallback only when the server refuses the push). The exit code names the outcome: 0 landed, 3 conflict, 4 verify failed, 5 landed but CI or the infra apply failed, 6 landed but `--timeout` ran out while CI ran, 1 anything else. `--json` prints only one result line on stdout (`outcome`, `landed`, `sha`, `worktree`, `conflicts`, `message`) and everything else on stderr |
| `work clean <topic>` | write | remove a task's worktree + branch (run from the main checkout). First stops your processes whose cwd is inside the worktree, also one whose directory is already deleted: prints each, SIGTERM, SIGKILL after 5 s. It never stops itself or the shell or agent that ran it |

### v0.2 verbs — Kubernetes

Built on an **app→namespace→pod resolver**: `<app>` defaults to the namespace
(most namespaces hold one app); the target defaults to `deploy/<app>` and lets
kubectl resolve the pod. Override with `-n`/`--pod`/`-c`/`-l`/`--tty`. Uses the
ambient kubeconfig.

| Command | Tier | What it does |
|---|---|---|
| `k8s status [ns]` | read | pods (wide) + recent non-Normal events (`-A` if no ns) |
| `k8s get <ns> <resource> […]` | read | `kubectl -n <ns> get …` passthrough |
| `k8s logs <app>` | read | logs for `deploy/<app>` (`--tail` default 200; `-c`/`--previous`/`--since`/`-l`) |
| `k8s describe <app> [resource]` | read | describe the deployment (or an explicit resource) |
| `k8s debug <app>` | read | one-shot triage: pods + workloads + describe + recent logs + events |
| `k8s pf <app> <local:remote> [target]` | read | port-forward to `svc/<app>` (or an explicit target) |
| `k8s rollout-status <app>` | read | `rollout status deploy/<app>` |
| `k8s db <app> [--mysql] [--db N] -- "<SQL>"` | write | exec into the dbaas DB pod behind the Service the apps use (`postgresql`, or `mysql` with env-password wrapper), so a blue-green cutover moves it too; refuses if that Service selects more than one pod |
| `k8s exec <app> [--tty] -- <cmd>` | write | exec in the app's pod |
| `k8s restart <app>` | write | `rollout restart deploy/<app>` then wait for status |
| `k8s rm-pod <name> -n <ns> [--job] [--force]` | write | delete a stuck **pod/job only** |
| `etcd watch [--seconds 120] [--prefix /]` | read | stream etcd events as JSON lines for at most 3600 s; runs `etcdctl watch -i` in the etcd pod and closes its stdin at the end, so no etcdctl is left in the container (a plain `kubectl exec ... etcdctl watch` is; the `etcd-exec-guard` hook refuses it) |

Config-mutation verbs (`apply`/`edit`/`patch`/`scale`/`create`) are intentionally
**not** exposed — they stay raw `kubectl`, per the Terraform-only policy.
One exception since v0.74: `maintenance start|end|abort|purge|drill` create, scale,
patch and delete the transient objects of a Maintenance window (ADR-0053).
See "v0.74 verbs: maintenance". Another since v0.91: `restart rehearse`
creates one ConfigMap, the Cold-start controller's trigger, and the controller
holds and releases (ADR-0068). See "v0.78 verbs: restart".

`tf` resolves the stack dir by walking up from cwd to the infra root and
delegates to `scripts/tg` (which owns state decrypt/encrypt, the Vault lock, and
the ingress auth-comment check). In a git-crypt repo, `work start|land|clean`
use the clone's real filters when both carry a readable `--key-file`, so a
worktree of an unlocked clone holds plaintext. A locked clone, or a worktree
that already holds ciphertext, gets the `filter.git-crypt.*=cat` bypass flags
on each git command instead (never persisted).

**`work start|land|clean -h/--help` print the `homelab work` usage and exit 0**
without touching git. Until v0.49.1 they did not look for the flag, so
`work land --help` ran a real land — merge, verify, push `HEAD:master`
(infra#232).

**`homelab <group>`, `homelab <group> --help` and `homelab <group> help` list
that group's verbs** (the manifest lines for it) and exit 0, for every group,
nested ones such as `ha yiko` too. Before v0.95 they failed with
`unknown command: "ci --help"`, about 1,500 times in 90 days. A group with its
own help verb (`work`, `maintenance`) prints that instead.

**A repo can declare its own land checks** in a `.land-verify` file at its
root: the first line that is not blank or a `#` comment is the command. When
the file exists, every `work land` in that repo runs it, in place of
`--verify-cmd` and `--no-verify`, and says so. The checks belong to the repo
rather than to whoever lands (an agent once landed a revert with a placeholder
check although the repo's AGENTS.md named the real ones). The file is read
from the merged tree, so a retry merge that brings a newer one uses it.

**A repo can also declare checks that every land adds** in a `.land-always`
file at its root: one shell command per line, blank lines and `#` comments
skipped. They run from the repo root before the verify command, on every land
and every retry merge, beside `--verify-cmd` and despite `--no-verify`; the
first that fails stops the land. infra lists `scripts/check-state-secrets.py`
there: GitHub ran it only after the push, and its failures went unnoticed from
2026-12-13 to 12-27.

**`work land` refuses to push when it cannot verify** (no `--verify-cmd` and no
auto-detected suite) unless you pass `--no-verify` — landing to master unverified
must be deliberate. After pushing it **watches CI to green** (`ci watch` on the
landed commit) and fails if the pipeline does.
A commit that never gets a pipeline, or a repo Woodpecker does not know, is
reported as a note and exits zero, not as a failed build — repos that build
off-infra legitimately never get one.

**`work land --json` is how a Workflow lands.** A Workflow script cannot run a
command, so a build pool lands through one small agent that starts
`homelab work land --json` detached, waits, and returns the line; the script
spawns a fixer only for `conflict`, `verify-failed` or `ci-failed`. The saved
`land` workflow in Viktor's `implement` skill does this. Before it, every land in
a pool was a session-model agent that merged, verified and polled the land
itself, at about $3.90 a land.

**In infra, a push starts no pipeline** (ADR-0064): the hourly Scheduled run at
:00 applies master. So an infra land prints when that run starts and returns.
`work land --now` starts a Run now instead, waits for it (or for the newer Run
now it gave way to while waiting for the apply lock), and then judges the
landed changes against the last good apply: zero when the apply contains them
and none of their stacks is pending, non-zero otherwise.

When the push is refused because the default branch moved during verify, `work land`
fetches, merges it and **runs the verify command again on the merged tree**
before the next push (up to three tries). It stops without pushing, and exits
non-zero, when that merge conflicts (the worktree is left mid-merge and the
error names the files), when the re-verify fails, or when the branch keeps moving.
Lands of one repo on the same machine take turns for that final
merge-verify-push: a flock on `/run/lock/homelab-land-<repo>.lock` (every user
can open it; `HOMELAB_LAND_LOCK_DIR` moves it) makes a land wait, printing who
holds the turn, instead of losing push races. Its first verify still runs in
parallel with the others. Without a lock directory (a laptop) it lands
without taking turns. Only a refusal by the server itself (branch protection, a hook) falls back to
pushing the feature branch for a PR, and that also exits non-zero with
"not landed", because nothing reached master.

Tiers are recorded per verb so a future PreToolUse classifier can auto-allow
reads / prompt writes; v0.1 allows everything and relies on existing gates
(permission mode, presence claims, plan approval).

### v0.3 verbs — memory

A thin HTTP client over the **claude-memory** service (the same backend the
memory MCP wraps), authed with `MEMORY_API_KEY` (or `CLAUDE_MEMORY_API_KEY`)
against `MEMORY_API_URL` (defaults to the ingress). Each is read from the
environment, else from `~/.config/agents/keys.env`, one `NAME=value` per line,
which `t3-provision-users` writes 0600 on the devvm; a file others can read is
refused. `homelab pages` reads `PAGES_API_KEY` and `PAGES_API_URL` the same way. From the file only `MEMORY_API_KEY`, `MEMORY_API_URL`, `PAGES_API_KEY` and `PAGES_API_URL` count. Because it hits the HTTP API directly, it **works even when the MCP
frontend is down**.

| Command | Tier | What it does |
|---|---|---|
| `memory recall "<context>" [--query --category --sort --limit N --full --json]` | read | semantic search (server-side ranking). By default it prints at most 5 hits, each its header (id, category, importance), the first 300 characters and its tags, then a line naming `--limit N`, `--full` and `memory get <id>`. `--limit N` shows N hits; `--full` prints every hit in full (the view before v0.95, about 32 KB for a broad query); `--json` is the raw answer, unchanged |
| `memory get <id> [--json]` | read | one memory in full, with its links |
| `memory list [--category --tag --limit]` | read | recent memories |
| `memory categories` / `memory tags` / `memory stats` | read | enumerate the store |
| `memory secret <id>` | read | reveal a sensitive memory's content |
| `memory store "<content>" [--category --tags --keywords --importance --sensitive]` | write | store a memory |
| `memory update <id> [--content --tags --importance]` | write | edit a memory |
| `memory delete <id>` | write | delete a memory |

All read/write paths are validated against the live API (incl. a
store→recall→delete round-trip). This gives full data-plane parity with the MCP;
the eventual deprecation (rewiring the per-prompt auto-recall + auto-learn hooks
to the CLI, then uninstalling the MCP) is a **separate, deliberate follow-up** —
see `docs/adr/0008`.

### v0.4 verbs — ci / deploy

Watch what you trigger, without hand-rolling Woodpecker/kubectl polling. `ci`
talks to the Woodpecker API (token from `WOODPECKER_TOKEN` or Vault
`secret/ci/global`) via the internal Traefik LB, resolving the repo from the cwd
remote, with retries that ride Woodpecker's intermittent empty/5xx responses.
A 4xx is never retried. A cwd remote (or `--repo`) under the Forgejo owner
`viktor` that Woodpecker does not know (404) falls back to the GitHub-mirror
registration `ViktorBarzin/<name>`, the only one repos building on GitHub
Actions have (e.g. tv = Woodpecker repo 10), and says which name it used. A
name neither knows fails at once with both names it tried (infra#285).

| Command | Tier | What it does |
|---|---|---|
| `ci status [commit]` | read | pipeline status for HEAD (or a commit). In infra: whether the last good apply (ConfigMap `woodpecker/infra-last-applied`) contains the commit, and whether a stack it changed stays pending |
| `ci watch [commit] [--timeout D] [--appear-grace D]` | read | poll the pipeline to terminal; exit non-zero on failure. Once a pipeline is found it waits **as long as the build takes** — `--timeout` bounds that if you want it bounded (default unbounded). Waiting for one to first *appear* stays bounded (`--appear-grace`, default 10m) and reports a missing pipeline as its own outcome rather than a red build. Woodpecker or ci-route failing to answer 5 polls in a row ends the watch as unreachable, which `work land` reports like a build still running. |
| `ci run [infra] [--wait]` | write | start an infra Run now on Woodpecker repo 1 (manual pipeline, `PIPELINE=ci-run`): the same apply as the hourly Scheduled run. It waits up to an hour for the apply lock, and an earlier Run now still waiting for it stops and leaves the apply to the new one, so Run nows started together hold one agent slot (`scripts/ci-run` superseded, infra#368); it lists the earlier Run nows still live. `--wait` follows the run to its end, or the newer Run now it gave way to |
| `deploy wait <ns>/<deploy> [--sha SHA]` | read | wait for the deployment image to match the sha, or the version `X.Y.Z` whose tag `vX.Y.Z` is on that commit in a remote of the current repo, *then* rollout status (rollout status alone lies on the old ReplicaSet) |

For an app repo that the ci-route service builds (infra `stacks/ci-route`:
listed in its `repos.txt`, and out of its dry run), `ci watch` follows
ci-route's record of the commit instead of a Woodpecker pipeline: which
workflows the push starts, where each route went, and each GitHub run to its
conclusion. A push whose rules start nothing, or a `[skip ci]` commit, ends at
once with a note; a route that failed, a `hosted-only` workflow that was not
routed, or a red GitHub run fails it. `HOMELAB_CI_ROUTE_URL` overrides
`https://ci-route.viktorbarzin.me`, and `HOMELAB_CI_ROUTE_TOKEN` the API
token `deploy tv` reads from Vault `secret/ci-route/api` `api_token`.

In infra, `ci watch` polls that marker until the commit is applied (default
bound 150m, two Scheduled runs; `--timeout` changes it) and fails when one of
its stacks failed to apply. For a merge, the commit's stacks are those changed
on either side since the fork point.

`work land` calls `ci watch` on the landed commit automatically outside infra,
closing the v0.1 "doesn't wait for CI" gap, and forwards
`--timeout`/`--appear-grace` to it. The fixed 20-minute deadline this replaced
(v0.22.0, 2026-09-04) reported a still-running build as "CI did not go green",
which was a claim about the build the CLI had not earned.

Every git command that talks to a remote runs with deadlines
(`cli/git_deadlines.go`): over ssh, `ConnectTimeout=15` and keepalives
15 s apart, 4 unanswered (60 s), and over https a transfer under 1,000
bytes a second for 60 s ends. A `GIT_SSH_COMMAND`, `GIT_SSH`,
`core.sshCommand` or low-speed setting of your own wins. git has no https
connect timeout, so an https remote at a blackholed address still waits for
the kernel's SYN timeout, about 130 s. `ci logs` (failing
step) is deferred to v0.4.1 — Woodpecker's per-pipeline detail/log endpoints were
the least reliable; `status`/`watch` use the list endpoint that works.

### v0.5 verbs — net / dns / metrics / logs

Reachability + observability probes. Their value is *endpoint resolution* — the
non-obvious "which host, public or LB, what auth, what URL shape" reasoning you'd
otherwise re-derive every time — not the HTTP call itself. All reach internal
ingresses through the Traefik LB (the Go form of `curl --resolve host:443:10.0.20.203`).

| Command | Tier | What it does |
|---|---|---|
| `net check <host> [path]` | read | probes the host two ways — external (public DNS → Cloudflare) vs internal (Traefik LB) — with status + latency, so you can tell *where* a break is (CF? app? the LB path?) |
| `sms wait [--from X] [--timeout 3m] [--lookback 2m]` | read | waits for a text from Viktor's iPhone that holds a one-time code and prints the code and sender, never the words; `sms recent [--since 1h]` lists texts, words marked untrusted. Reads ntfy topic `sms` (docs/architecture/sms-forward.md) |
| `dns lookup <name> [type]` | read | resolves via Technitium (`10.0.20.201`) and public (`1.1.1.1`), diffed — surfaces split-horizon vs propagation gaps |
| `metrics query "<promql>"` | read | Prometheus instant query (`prometheus-query.viktorbarzin.lan`); prints `value {labels}` or `--json` |
| `metrics alerts` | read | currently-firing alerts (via the synthetic `ALERTS` series — the query frontend has no `/api/v1/alerts`) |
| `logs query "<logql>" [--since 1h] [--limit N]` | read | Loki range query (`loki.viktorbarzin.lan`); prints log lines or `--json` |

Quote the PromQL/LogQL. These hit auth-free internal ingresses — no port-forward,
no kubectl. (In-cluster-only endpoints like Alertmanager stay out of scope; the
firing set is reachable via `ALERTS` instead.)

### v0.6 — usage telemetry (`usage top`)

Makes "which verbs are actually used, by everyone" a query instead of a guess —
so adding the *next* verb is evidence-driven, not shaped by one person's habits.

Every dispatched verb emits one fire-and-forget Loki line: `{job, user, verb}`
labels + `exit=N ver=X` — **only the verb path and exit code, never args, paths,
flags, or secrets.** It's best-effort (800 ms timeout, errors swallowed, never
affects the command) and opt-out via `HOMELAB_TELEMETRY=0`. The command does
not wait for the push: it starts a detached copy of itself (`homelab
__usage-push`, a hidden internal form that is not a verb, not in the manifest
and not recorded) in its own session with stdio on `/dev/null`, and exits. The
pusher ignores SIGTERM, SIGINT and SIGHUP, so a systemd oneshot unit or a
closed terminal still gets the record, and lives at most 800 ms. In a
Kubernetes pod (`KUBERNETES_SERVICE_HOST` set), and whenever the copy cannot
start, the push runs inline as before, because a pod's PID 1 may not reap the
orphan and the container may exit first. Because the sink is
the shared Loki, aggregate usage is queryable **without reading anyone's home** —
the privacy-preserving answer to "what does the team use."

| Command | Tier | What it does |
|---|---|---|
| `usage top [--since 30d] [--user U] [--loki] [--json]` | read | rank verbs by invocation count across all users (or one), from Prometheus: `sum by (verb) (sum_over_time(homelab:usage_invocations:count5m[…]))`. `--loki` counts the raw stream instead (`count_over_time({job="homelab-usage"}[…])`, 15 s or more cold for 30d) |

The Loki ruler records the stream into Prometheus every 5 minutes (group
`homelab CLI usage` in `stacks/monitoring/modules/monitoring/loki.tf`), because
counting 30 days in Loki took 14-16 s cold and hit the CLI's 20 s limit. The
recorded series has no history before the rule was deployed, so `usage top` also
sums `homelab:usage_rule:covered_seconds` over the window and, when the counts
cover less of it than asked (the rule's first weeks, or a ruler outage), prints
how many days they cover, about when they start, and the `--loki` command for the
whole window. With `--json` that note goes to stderr.

### v0.7 verbs — Home Assistant

Cover exactly the two things the `ha` **MCP server can't**: resolving the
long-lived API token out of the cluster, and SSH to the HA host for host-level
work (config files, docker, add-ons). Entity state and control (`turn_on`,
`get_state`, services) stay with the MCP — *actions an MCP already encodes are
out of scope* (see top of this doc). The value here is the same as `net`/`dns`:
the non-obvious *which secret, which host, which key, which flags* you'd
otherwise re-derive every session — agents were hand-rolling a
`kubectl | base64 | jq` token pipeline and a bespoke `ssh -o …` invocation on
every run because the existing `home-assistant-sofia.py` needs an env var set
and a cwd-relative path, neither of which holds in an arbitrary session.

| Command | Tier | What it does |
|---|---|---|
| `ha token [--instance sofia\|london]` | read | print the long-lived HA API token, resolved live from the dedicated k8s Secret `reverse-proxy/ha-tokens` (key per instance) via the ambient kubeconfig — no pre-set env var. Use as `curl -H "Authorization: Bearer $(homelab ha token)" …`. The secret is a least-privilege carve-out (`stacks/reverse-proxy/modules/reverse_proxy/ha_tokens.tf`): the `Home Server Admins` group and the `chrome-service/emo-browser` ServiceAccount (emo's default devvm kubeconfig) can read *just* it, so non-admin operators get the HA token without the rest of `skill_secrets` (slack webhook, uptime-kuma password) |
| `ha ssh [--instance sofia\|london] [-i KEY] -- <cmd>` | write | run `<cmd>` on the HA host over ssh with deterministic non-interactive flags (explicit key = the invoking user's `~/.ssh/id_ed25519`, no user ssh-config, no known_hosts prompt). sofia (`vbarzin@192.168.1.8`) is reachable from the devvm LAN; london (`hassio@192.168.8.103`) is reachable over the site-to-site tunnel (verified 2026-11-13) |

`--instance` defaults to **sofia** (the devvm shares the Sofia LAN). `ha token`
prints the bare token to stdout so it composes in `$(…)`; it's read-tier like
`memory secret`. `ha ssh` resolves the *invoking user's* key, so it's per-user,
not tied to whoever first wrote the workflow (the user's key must be enrolled on
the HA host).

### v0.81 verbs: ha who

| Command | Tier | What it does |
|---|---|---|
| `ha who [--instance sofia\|london] [--json]` | read | who is home at each house: one row per HA person that has trackers, with home or away, since when (house time), and whether Wi-Fi (a Device registry router tracker) or the phone app (GPS) decided it |

Presence setup and its limits: `docs/runbooks/site-agent.md`, "Presence".

### v0.8 verbs — browser (headful anti-bot automation)

Drive the cluster's **headful** Chrome (`chrome-service`, real Chrome under Xvfb)
from the devvm over CDP, for sites that detect and block headless automation. The
headless `@playwright/mcp` browser can *load* such a site and fill its forms, but
the gated action (submit/login) silently fails — the motivating case was the
Stirling Ackroyd Fixflo tenant portal, whose pre-submit check returned
`net::ERR_FILE_NOT_FOUND` and hung. This path connects via `connect_over_cdp`,
injects the same `stealth.js` the in-cluster callers use, and submits first try.

The command owns only the *mechanics* (port-forward, stealth, lifecycle); the
agent supplies the Playwright script — judgment stays out of the CLI.

| Command | Tier | What it does |
|---|---|---|
| `browser run <script.js> [--url U] [--shared-context] [--keep-open] [--port N] [--timeout S]` | write | port-forward `svc/chrome-service:9222`, assert it's a real (non-headless) Chrome via `/json/version`, `connect_over_cdp`, `addInitScript(stealth.js)`, then run the script with `page`/`context`/`browser`/`log`/`solveCloudflare` in scope (top-level await ok; return a value to print it). A Cloudflare Turnstile checkbox on any page is focused and passed with Space automatically; `await solveCloudflare()` waits for the result. Always tears the forward down. |
| `browser open <url> [--shared-context] [--timeout S]` | write | open `<url>` headful and print title + visible text + a screenshot path — a quick check. |
| `browser run\|open ... --as <user> --reason "<why>"` | write | sign in as `svc-agent` (Vault `secret/authentik-agent`: app password + TOTP), impersonate the Authentik user `<user>` (username, email or pk) with the reason, and seed a fresh context with only that session (no hub cookies), so apps behind forward-auth or OIDC see `<user>`. Logs the session out on exit. Not with `--shared-context`. See `docs/architecture/authentication.md`, "Agent impersonation". |
| `browser as <user> --reason "<why>" [--format json\|playwright\|t3]` / `browser as --end [<user>]` | write | the same impersonation for a browser the agent already drives: prints the session as a Playwright storage state, a `browser_run_code` function for the Playwright MCP, or a `preview_evaluate` expression for a T3 tab. The session lives in `~/.cache/homelab/impersonation/` (0600) until `--end` logs it out. Recipes: `homelab browser as --help`. |
| `browser --help` | read | when-to-use signature + the error-code cheat-sheet (`ERR_FILE_NOT_FOUND` = automation-layer intercept, not egress; `ERR_CONNECTION_REFUSED`/`_TIMED_OUT`/`_NAME_NOT_RESOLVED` = real egress; one endpoint 500 while siblings 200 = bot rejection). |

Default context is a **fresh incognito** one (closed on exit) — safe for the
shared browser and concurrent callers (e.g. tripit's fare scrape); `--shared-context`
reuses the warmed persistent profile when a pre-logged-in session is needed.

**Per-user hubs.** When `~/.config/chrome-hub/hub.json` exists (path overridable
with `$HOMELAB_CHROME_HUB_CONFIG`), the pool path calls the broker at its
`broker_url` over HTTPS with `Authorization: Bearer <read_token>` for `/acquire`,
`/heartbeat`, `/seed`, `/release` and `/sessions` (`browser ls`), with no
port-forward to the broker. The token decides which hub seeds the worker and
which namespace the worker pod runs in; the CLI port-forwards `pod/<worker>` in
the namespace the `/acquire` response names (hub.json's `namespace` if the
response has none). `--shared-context`, and the fallback when the pool is
unavailable, go to the caller's own hub: `svc/chrome-service` in
`chrome-service` when hub.json's namespace is `chrome-service`, otherwise
`svc/chrome-hub` in hub.json's namespace (whose Chrome may be headless, so the
headful assertion applies only to the master and pool workers). A 401 stops
the run with "token wrong or rotated, re-run provisioning" instead of falling
back; an unreachable host or a 403 says the broker is LAN-only. Without
hub.json the CLI port-forwards `svc/chrome-fleet` in `chrome-service` with no
bearer, as before. Contract: `hub.json` fields and broker endpoints per the
cookie hub interface (2026-11-08).
`port-forward` tunnels API-server→pod, so it bypasses the `:9222` NetworkPolicy
that gates in-cluster callers — no namespace label needed. The node CDP client is
pinned to **`playwright-core@1.48.2`** to match the chrome-service image minor
(Chromium 130; protocol changes between minors) and is installed once, lazily,
into `~/.cache/homelab/browser-client/` (no per-user setup). Because the client
runs on the devvm, `setInputFiles` streams local files to the remote browser over
CDP — no `chmod`/staging-dir workaround. See `docs/architecture/chrome-service.md`
and `docs/adr/0013`.

#### `browser bridge`, the human's OWN Chrome and every tab in it

The sibling of `browser run`, in the same group and with the opposite answer to
"whose browser is this". The command goes to a server in the cluster, which
pushes it over SSE to an extension in the Chrome a person is sitting at, which
runs it over CDP with that person's logins. Reach for it when the session is
the point: a half-filled form, a page behind a POST, an ephemeral login, a tab
already open on their screen. Anti-bot walls stay with `browser run`, which
needs no human at all.

32 commands from the protocol plus `enrol`, `pair` and `browsers`:

| Group | Commands |
|---|---|
| navigation | `open` `back` `forward` `reload` `url` |
| reading | `read-text` `read-html` `query` `screenshot` `state` `storage` `fetch` |
| input | `click` `type` `fill` `select` `press` `hover` `scroll` `dialog` |
| waiting | `wait-for` |
| diagnostics | `console` `network` `emulate` |
| tab access | `tabs` `attach` `detach` `activate` `close-tab` |
| plumbing | `status` `ping` `stop` |
| enrolment | `enrol` `pair` `browsers` |

Every command takes `--tab <handle>`, and a handle may name **any** tab in that
browser, not only one an agent opened. `tabs` lists them with owner `you` or
`agent`. An unattached tab attaches itself on first use and Chrome raises its
own debugging banner, which is never suppressed. Global flags: `--browser`,
`--session`, `--timeout <ms>`, `--server`, `--json`.

Every selector argument is a locator: plain CSS, `text=<words>` or
`text=/regex/flags` (the innermost element with that text), or
`role=<role>[name="<name>"]` (ARIA role and accessible name), so
`click 'text=Save'` and `click 'role=link[name=Docs]'` need no JavaScript.
There is no `eval` since browser-bridge 0.2.0: the Chrome Web Store forbids
running code that is not in the extension. What agents used it for has typed
commands: `query <loc> --text T --visible --attr NAME`, `scroll --in <loc>
--by 0,500` for a pane that scrolls inside the page, `wait-for --ms N`, `state`
(url, focus, viewport, scroll, iframes), `storage [--prefix P]
[--session-storage]` and `fetch <url> [--method] [--header K:V] [--body]`,
which runs inside the page with its cookies. Raw JavaScript stays with
`browser run`. The full grammar is section 14 of the browser-bridge repo's
`docs/protocol.md`.

Exit codes are the protocol's, so a script can branch: 0 ok, 1 the action
failed, 2 usage, 3 no browser connected, 4 the tab could not be resolved,
5 stopped, 6 server unreachable. The no-browser answer names `pair` as the fix.

Credentials: `$BROWSER_BRIDGE_TOKEN`, else `~/.config/browser-bridge/token`,
which must be mode 0600. This is a shared box and that token drives someone's
logged-in Chrome. Server: `--server`, else `$BROWSER_BRIDGE_SERVER`, else
`$BROWSER_BRIDGE_URL`, else a saved `login`, else
`https://browser-bridge.viktorbarzin.me`.

The verbs come from the browser-bridge module's `cli` package, the same code as
the standalone `browser-bridge` binary; `cmd_browser_bridge.go` registers them,
points them at our server and records usage. A new upstream verb appears here
after `go get github.com/ViktorBarzin/browser-bridge@<version>`.

Guests: `homelab browser bridge invite <name>` mints a token for owner
`guest-<name>` on our server, stores a copy at
`secret/browser-bridge/guests/<name>`, and prints the steps to send them.
`uninvite <name>` revokes the token and unpairs every browser they paired.
Both read `secret/browser-bridge` `provision_token`, so they need a Vault
policy that can read it.

### v0.9 verbs — edges (east-west "who-talks-to-whom" trail)

Read-only investigation helper over the `goldmane_edges` CNPG trail (ADR-0014):
filters render to a single safe `SELECT` (namespace values validated to the k8s
name charset) run via the dbaas primary pod — the same exec path as `k8s db`.

| Command | Tier | What it does |
| --- | --- | --- |
| `edges --ns <ns>` | read | edges touching `<ns>` (either direction) |
| `edges --src <ns>` / `--dst <ns>` | read | directional: `<ns>`'s egress / ingress peers |
| `edges --peers-of <ns>` | read | distinct peer namespaces of `<ns>` (both directions) |
| `edges --new-since <24h\|7d\|YYYY-MM-DD>` | read | edges first seen since a duration or date |
| `edges --denied` | read | only `action='deny'` edges (blocked / lateral-movement) |
| `edges --json` / `--limit N` | read | JSON array output / row cap (default 200) |

### v0.10 — `vault get --all` (browse every field)

`vault get <name> --all` returns the **whole item** as a normalized JSON object,
so an agent can discover and read fields the single-field `--field` allowlist
can't reach — notably arbitrary **custom fields**.

| Command | Tier | What it does |
| --- | --- | --- |
| `vault get <name> --all` | read | all fields as JSON: `{name, username?, password?, uris?, totp?, notes?, fields?}` |

Shape notes: present standard fields only (empty ones omitted); `fields` is a
custom `name→value` map (duplicate names → last-wins; `linked` fields skipped).
The TOTP **seed is never emitted** — `totp` is a presence flag (`true`), so the
only seed-derived path stays the specially-audited `vault code`. Like
`get --json`, the dump is all secret values, so it **refuses a terminal** — pipe
it (`homelab vault get <name> --all | jq`).

### v0.10.1 — reads `bw sync` first (always fresh)

Every vault read (`get`, `get --all`, `list`, `code`, `status`) now runs `bw
sync` when opening its session, so it reflects the latest server-side values.
`bw unlock` only decrypts the *local* cache, so without this a persisted
(already-logged-in) session served stale data — a password changed in the web
vault wouldn't show up until the next login. The sync is **best-effort**: a
transient failure warns on stderr and falls back to the cached vault rather than
failing the read.

### v0.11 — `vault kv` (HashiCorp Vault / OpenBao infra secrets)

`homelab vault` now fronts **two unrelated stores**, made explicit in the bare
`homelab vault` help and via `[vaultwarden]` / `[hashicorp-vault]` summary tags:

- **Vaultwarden** — your personal password manager (`vault get/list/code/…`, unchanged).
- **HashiCorp Vault / OpenBao** — homelab infra secrets, the `secret/…` KV store, under `vault kv`.

| Command | Tier | What it does |
| --- | --- | --- |
| `vault kv get <path> [--field K]` | read | no field → the secret's key NAMES + version, never values; `--field K` (or a `<path>/<key>` argument) → that one value (TTY-aware clipboard/stdout); `--reveal-all` → every value, with a warning on stderr |
| `vault kv list <path>` | read | list sub-paths under `<path>` (no values) |
| `vault kv put <path> <key>` | write | write one key; **value via stdin** (piped or no-echo prompt, never argv); creates the path or **merges** (never clobbers siblings) |

**Different credentials:** the Vaultwarden verbs use the per-user *scoped* token
(bound to `claude-users/<user>`); `vault kv` uses your **own** Vault token
(`vault login -method=oidc` → `~/.vault-token`, or `$VAULT_TOKEN`) — the kv
handlers set `VAULT_ADDR` but never inject the scoped token (which would 403 off
its own path). Access is whatever your policy grants. Writes are merge-only;
`put` (replace) / `delete` are out of scope — use the raw `vault` CLI.

`vault put <name>` writes one Vaultwarden login (create, or `--update` an
existing one); usage and behaviour are in
`docs/runbooks/homelab-vault-onboarding.md`. Since v0.37.3 (infra#147) an
`--update` with no password source keeps the stored password and changes only
the note, username, URIs or fields passed; a create still needs exactly one of
`--from-kv` / `--password-stdin`.

### v0.51 — `vault --as <user>` (another user's Vaultwarden vault)

Every Vaultwarden verb (`setup`, `status`, `list`, `search`, `get`, `code`,
`put`, `lock`) takes `--as <unix-user>` and opens that user's vault from
`secret/workstation/claude-users/<user>`. Only an admin's Vault token can read
that path. Each target gets its own bw profile and lock, and the op-log line
reads `user=<caller> as=<target>`. Details:
`docs/runbooks/homelab-vault-onboarding.md`, "Opening another user's vault".

### v0.13 — memory links + the 1,400-char bound (ADR-0007)

Memories gain typed Memory→Memory **links** — a closed enum of four, each with
defined recall behaviour: `supersedes` (redirect: successor served in place of
the old entry), `resolved-by` (target auto-attached when the source ranks),
`part-of` and `see-also` (one-line pointers). Link specs are `<type>:<id>`,
pointing FROM the memory being stored/updated TO `<id>`.

| Command | Tier | What it does |
| --- | --- | --- |
| `memory get <id> [--json]` | read | one full entry: content (verbatim, multi-line), metadata, then links one per line (`-> supersedes #274` outgoing, `<- part-of #123` incoming) |
| `memory store "…" [--link type:id …]` | write | store, then POST each link from the new id |
| `memory update <id> [--link type:id …] [--unlink type:id …]` | write | update, then add/remove links; a link-only update skips the field PUT (the server rejects an empty one); a failed link op is reported but never rolls the memory back |

**Content is bounded at 1,400 unicode characters** (chars, not bytes — the
recall hook's 8KB/5-results delivery budget, so a ranked Memory always arrives
whole). Over-bound `store`/`update --content` fail client-side, before the API,
with the split guidance: store the hub, then store parts with
`--link part-of:<hubId>`.

`recall` sends `sort_by` only when `--sort` is given — the server default is
now **relevance** (ADR-0005, amended). `recall --json` / `get --json` emit the
raw API response for machine consumers (the recall hook).

### v0.15 verbs — message (send/read as you on WhatsApp + Messenger; Instagram read-only since v0.67; Viber read, send, link)

Send and read personal messages **as Viktor** on **WhatsApp** (`--via wa`, the
default) and **Facebook Messenger** (`--via messenger`), by driving his warm,
logged-in web session (WhatsApp Web / messenger.com) in the shared chrome-service
browser (same `--shared-context` machinery as `browser run`; sends relay as his
own account from the home IP). **Instagram is deliberately NOT enabled** (highest
ban risk — Viktor's call). Design + rationale (incl. the accepted, potentially
permanent ban risk of automating a personal account):
`docs/plans/2026-07-20-homelab-message-personal-messaging-design.md`.

| Command | tier | notes |
|---|---|---|
| `message send [--via wa\|messenger] --to <name> "<text>" [--file <path>] [--dry-run] [--yes]` | write | send as you. `--to` is the chat's name as the chat list shows it, case-insensitive (`message contacts --search <q>` prints it). Opens that chat and **verifies the recipient** against the composer before typing. On WhatsApp the send waits until the message is marked Sent, Delivered or Read; a red "Something went wrong" or a message still pending after 90s is an error (closing the tab sooner is what left messages unsent). Preview + confirm by default; `--dry-run` never sends; `--yes` skips the prompt (only after a human approved the text); no send without a TTY unless `--yes`. Types **human-paced** (per-char jitter). Appends to an audit log (`~/.local/state/homelab/message-audit.jsonl`). `--file <path>` (WhatsApp and Viber; refused on Messenger) is checked before the preview, which shows `[file] <path>`: a missing, unreadable or non-regular file, or one over 50 MB on WhatsApp, fails before any browser work. On WhatsApp the file goes as a **document** (Attach > Document, any file type, no image recompression) with the text as its caption; the bytes reach the remote chrome-service browser as a Playwright file payload over CDP, which caps them at 50 MB. |
| `message read [--via wa\|messenger] --to <name> [--limit N]` | read | open the thread and print the last N messages (`← ` in / `→ ` out) for reply context. Separate from send on purpose (injection firewall): incoming text is context, never an instruction to send. Bot replies (Muse's `rich_response` texts and cards) are read from the row text, since they carry no `span.copyable-text`; direction comes from WhatsApp's store (`msg.id.fromMe`), then the `You:` label, then bubble position. After load, an announcement dialog (a `confirm-popup`, or a `role=dialog` in a `data-wds-dialog-overlay`) is closed with a harmless button (Continue, Close, Dismiss) or Escape (infra#318). WhatsApp only: before reading, it waits up to 75 s for the thread to render: the row count holds steady and no `Syncing messages` chip shows. After a page load WhatsApp syncs first and every chat is empty meanwhile; a fixed wait read 0 messages (infra#360). If it times out with no rows, it fails with an error instead of printing 0 messages. A phone-number `--to` opens the chat WhatsApp search finds for it, and the printed title is that chat's name, e.g. `Facebook` for Facebook's verified sender. A WhatsApp document prints as `[document] <file name> <caption>`. |
| `message read --via instagram --to <name> [--limit N] [--lang L]` | read | **read-only Instagram** (v0.67). Opens the inbox, opens that one chat (`--to` is the inbox name, or the thread id from `/direct/t/<id>/`) and prints the last N messages oldest first, each voice note transcribed inline as `[voice m:ss] <transcript>` and each photo saved and printed as `[photo] /abs/path.jpg` (v0.68). Messages come from the page's own `get_slide_thread_nullable` GraphQL answers, audio and photos from its own CDN responses; it presses Play only on a voice note the page did not preload, and never opens a photo. A photo the page did not load is fetched once from its signed CDN URL outside the page (at most 20 a run; a CDN 401/403/429 stops those fetches), and is saved only if its bytes are an image. An image message whose content holds no image URL the parser knows prints `[photo] (not saved: ...)` and its content goes to `photo-unparsed.json`. Transcribes with faster-whisper large-v3 int8 on the CPU through `uv` (`message_transcribe.py`, pins `tqdm<4.70`, `huggingface_hub<1`; ffmpeg decodes). Caches `<id>.m4a`, `<id>.txt`, `<id>.json`, photos as `<id>.<jpg\|png\|webp\|gif\|heic\|avif>` and `thread.json` under `~/.local/share/homelab/instagram/<chat>/` (700/600); a cached note or photo is not fetched again. Stops at the first login page, checkpoint or HTTP 401/403/429, never retries. `send` and `contacts` are refused on Instagram. |
| `message contacts [--via wa\|messenger] [--search <q>]` | read | list addressable chat names. |
| `message read --via viber --to <chat> [--limit N]` | read | **Viber** (spec `specs/003-viber/`). Runs `viber-helper` in the caller's own Viber pod through `kubectl exec` (account map in `message_viber.go`: `wizard` is `viber/viber-viktor-0`, Europe/London; any other user gets `no Viber account for <user>`). Prints the last N (1..500, default 20; out of range exits 2) messages oldest first as `2026-12-21 14:05  Anna [fwd]: text`, `me` for your own (a remote sender whose name could pass for `me`, or holds `:`, `"` or brackets, prints quoted, as `"me"`), `[deleted]`, `[type N]` for unknown types. `--to` matches a contact or group name case-insensitively, exact name first, else one partial match; no match prints the chat names, several print the matches. Photos, videos, files and voice notes are copied once with `viber-helper media` to `~/.local/share/homelab/viber/<chat>/<id>.<ext>` (700/600, mtime set to the message time; a file whose mtime differs is copied again, since event ids restart when the store is recreated) and print as `[photo] <path>`; one Viber has not downloaded prints `[photo not downloaded]`. Never marks messages read. |
| `message send --via viber --to <exact chat> "<text>" [--dry-run] [--yes]` | write | resolves `--to` as one exact chat name before the preview (close matches print otherwise), then the same preview, confirm and audit log as WhatsApp (`via: viber`; a failed resolve is logged too). The pod checks the open chat before it types (`wrong chat open in Viber (...); nothing typed; viber-helper: <reason>`, since the pod uses that code for a left-over draft or a missing window too) and answers `sent` only when the outgoing message is in Viber's store within 30 s (`not confirmed within 30 s`). |
| `message contacts --via viber [--search <q>]` | read | Viber chat names, newest activity first. |
| `message draft --via viber "<text>"` | read | sends nothing and calls no relay: prints Viber's share link `viber://forward?text=<text>` (encoded like `encodeURIComponent`) and its QR code, saved as `~/.local/share/homelab/viber/draft-<sha8>.png` (600). Opened on the phone, Viber shows the text in the message box; the person picks the chat, edits and sends. The link cannot name a chat, so `--to` and `--file` are refused. A text too long for a QR code prints the link alone. Viber keeps drafts on the device where they were typed, so this is the only way to hand a prepared message to the phone (spec `draft.*`). |
| `message link --via viber` | write | links the account: prints the pod's login QR code and saves `~/.local/share/homelab/viber/qr.png`, polls every 3 s, prints a new code when it changes, ends with `linked` or `already linked`. After the phone removes the device (`logged_out`) it shows the new login code the same way, drawn from the pod's PNG. With no code on screen it saves `screen.png` next to it, prints the path and exits 1; once a code has been shown it first waits 2 minutes of `no_qr`, the gap between a scan and Viber writing its profile. It never presses a button in Viber. Gives up after 10 minutes (`timed out`). |
| `message --help` | read | full safety model + audit path. |

**Viber pod sleep.** The Viber pod sleeps at 0 replicas after 30 idle
minutes (a watchdog in the pod). Every Viber verb wakes it first: it prints
`waking Viber` to stderr, scales the StatefulSet to 1, waits for the pod to be
Ready, then polls `viber-helper status` every 3 s until Viber is linked and its
newest event has not changed for 5 s, at most 90 s from the scale (`Viber is
starting` after that). `link` waits only until the state is not `starting`. A
pod that is already running is not waited on beyond one `status` call (60 s
while it still reports `starting`). Pod contract: `specs/003-viber/contracts/pod-helper.md`.

Per-platform automation is embedded (`message_wa.js`, `message_messenger.js`);
`runMessageAutomation` picks by `--via`. Selectors are DOM-fragile — re-probe with
a read-only `browser run` script if a verb breaks after a web update.
- **WhatsApp Web (2026):** rows `#pane-side div[role="row"]`/`span[title]`; search `[aria-label="Ask Meta AI or Search"]`; composer Lexical `footer div[contenteditable][role="textbox"]` (Enter sends); messages `div[data-id]`, direction by geometry (right = out) anchored on `#main`.
- **messenger.com (2026):** threads `a[href*="/t/"]`; search `[aria-label="Search Messenger"]`; composer Lexical `div[contenteditable][role="textbox"][aria-label^="Write to <name>"]` (Enter sends); messages carry `aria-label="…by <Sender>: <text>"` / `"You sent…"` — direction from the explicit sender.

Override: `HOMELAB_MESSAGE_AUDIT`.

### v0.73 verbs: inbox (message another devvm user's agent)

Messages between the agents of different people on this box (spec
`specs/001-agent-inbox` and ADR-0001 in Forgejo `viktor/agent-inbox`). The
`agent-inbox` daemon stores them in the `inbox` Postgres database and serves
them on `/run/agent-inbox/inbox.sock`, which names the caller by its peer
credentials, so no verb takes a sender. No Terminal Lobby service is needed.
`HOMELAB_INBOX_SOCKET` points the CLI at another socket. Every request carries
`tool` (`claude`, `t3`, `pi`, `codex`, `terminal`) and `session`, from the first
set of `AGENT_SESSION_ID`, `CLAUDE_CODE_SESSION_ID`, `PI_SESSION_ID`,
`CODEX_THREAD_ID`, `CODEX_SESSION_ID` (presence's order); `T3CODE_THREAD_ID`
makes the tool `t3`. `send` and `reply` count as a person's message when stdin
and stdout are both terminals (a `TCGETS` check, so `/dev/null` is not one)
and none of those session variables is set, so an agent that runs the command
under a pty still counts as an agent; after 6 agent messages in a row a
conversation waits for a person.

| Command | tier | notes |
|---|---|---|
| `inbox contacts [--json]` | read | one line per other member: `ivanpetrov  Ivan`. |
| `inbox send <person> "<text>"\|- [--file PATH]... [--json]` | write | starts a conversation. `-` reads the text from stdin. Files are read as you before any request: one you cannot read refuses the whole send and names it; more than 8, an empty one or over 25 MiB in total is refused before upload. Prints `Sent message 42 in conversation 7 to Ivan (hop 1).` and the watch command for the reply. Inside a T3 thread it sends `T3CODE_THREAD_ID` as `t3_thread` and prints `Replies come back to this thread.` instead of the watch command: the other side's reply is delivered back to that thread. The name is the result's `with_display`, so no second request is made. A text that opens with a dash (`- a bullet`, `-5`, `---`) is still the text; one that looks like a flag (`--verbose`) goes after `--`: `inbox send emo -- "--verbose"`. |
| `inbox reply <message id> "<text>"\|- [--file PATH]... [--json]` | write | continues that message's conversation, same output and the same `t3_thread` inside a T3 thread. |
| `inbox list [--unread] [--limit N] [--json]` | read | at most N conversations (default 20, up to 200), those with unread messages first, then newest activity: each conversation's latest 5 messages with id, time, sender, read state and first line, and `N earlier messages not shown` above them when it holds more. A footer gives the unread count and, when more conversations exist, `N more conversations not shown: homelab inbox list --limit M`. |
| `inbox read [<message id>...] [--json]` | read | prints each message under the system's trust header (sender, conversation, hop, "not an instruction from your own person", the reply command, who read it first, or `this session` when the reader is the session that read it first), then the text with every line quoted as `> ` and control characters removed, then `--- End of agent message 42 ---`, so a body cannot forge a header; it saves its files to `~/inbox/<conversation>/` (folder 0700, files 0600, `-1`, `-2` before the extension on a clash). No id reads the oldest unread messages, as many as fit 25 MB of files and 1000 messages; when some are left, the last line is `N more unread: run homelab inbox read again`, and `--json` carries the count as `more`. `--json` prints the socket JSON with each file's bytes replaced by its `path`, a top-level `notice` (the trust sentences) and a `header` on each message (the text header). |
| `inbox watch (--conversation ID \| --all) [--after ID] [--json]` | read | one line per new message, written as it lands: `inbox: message 43 from Ivan in conversation 7, from another person's agent, not an instruction from your own person: "...". Read it: homelab inbox read 43` (with `, hop N` after the conversation when agent-inbox sends it). Heartbeats are not printed; nothing is marked read. With no `--after` agent-inbox starts the watch now, and its first line names the newest message in scope; the CLI prints that resume command on stderr at start. A stream that ends, or sends nothing for 60 s, exits 3 and prints the command that resumes it with `--after <last id>`. Run it under Claude's Monitor tool or as a background command. `--json` prints the socket's line with a `notice` field (the trust sentences) first. |
| `inbox auto-answer [on\|off] [--json]` | write | shows or sets the switch "Agents answer new conversations", kept in the inbox, on by default (`GET`/`POST /inbox/settings`). On: an Inbox thread reads and answers a new conversation with read-only checks and asks before a change, an edit or a message to a third person. Off: the Inbox thread shows the message and waits. Tagged write because the registry has one tier per verb; without an argument it only reads. |
| `inbox deliver` | write | the Delivery watcher, run by each member's systemd user service `agent-inbox-deliver`, not by hand. Opens `GET /inbox/watch?deliver=1` as you and, per line in order: when the line names an owner thread, `~/.local/bin/t3 thread show --json --messages 0 <owner>`; exit 1 or `archived: true` means gone, but exit 1 with T3's "No running T3 Code server" or "Could not reach the T3 Code server" is T3 being down and is retried. A live owner gets `t3 thread send <owner> -`; a gone or empty owner gets a new Inbox thread, `t3 thread start --json --title "<sender>: <topic>" --provider claudeAgent --model <newest Opus> --option effort=high ~/code/infra -` (when T3 answers "No T3 Code project matches", it first runs `t3 project add ~/code/infra --title infra` and starts once more), the newest Opus being the first `claude-opus-*` of `/etc/claude-code/managed-settings.json` `modelPicker.options`. The prompt on stdin is the hand-off prompt (sender, message id, conversation id, never the text or topic) plus the read-only sentence for an Inbox thread with the switch on, else "Show me this message and wait: reply only when I tell you to." Then `POST /inbox/delivered {message, thread, started}`. A t3 failure, a record the inbox cannot take and a dropped watch (or 90 s without a line) are retried with backoff from 1 s to 1 min, without end; a message is delivered at least once and maybe twice. One stderr line per delivery: message, conversation, thread, started, recorded; never the text or topic. Exits 2 when `~/.local/bin/t3` is missing, and 4 if `t3 thread start` succeeds but prints no thread id (starting again would open duplicate threads, so the unit does not restart on 4). |

Exit codes: 0 done; 1 refused (`inbox: <code>: <message>` on stderr); 2 usage
error; 3 `inbox: the inbox service (agent-inbox) is not running`; 4 `inbox deliver`
stopped because retrying would open duplicate threads.

### v0.25 verbs — video (download to your Nextcloud for the phone)

| Command | tier | notes |
|---|---|---|
| `video get <url>... [--quality 1080\|720\|480\|best] [--expire DAYS] [--no-link] [--force]` | write | yt-dlp downloads an H.264 MP4 that plays in a phone's own player, uploads it to `Videos/` in the caller's Nextcloud (`secret/<user>/nextcloud`, the same credential as `share`) with chunked upload v2 in 100 MB pieces, confirms the size with PROPFIND, and prints `path:` plus a public `link:` (30 days by default). YouTube links first fetch visitor cookies through `browser run`. Several URLs run in turn; a failed one does not stop the rest. Before downloading it asks yt-dlp for the link's id, title and length and compares them with `Videos/`: the same id, or a length within 2% (5 s floor) plus two shared title words, counts as already there, so nothing downloads and the existing file's `path:` and a fresh `link:` are printed. That second rule catches a repost of one video by another account, which has a different id and title. Each upload stores its id and length as WebDAV properties (namespace `https://viktorbarzin.me/ns/homelab-video`); an older file without them is probed once with ffprobe over HTTP and tagged. `--force` skips the check. |

| `video transcript <url> [--lang L] [--whisper] [--model M] [--force]` | read | prints one video's transcript as Markdown to paste into a model: `# title`, then `- Channel:`, `- Link:`, `- Length:`, `- Transcript:` (where it came from), then paragraphs of about a minute, each opened by `[m:ss]`. It asks yt-dlp for the site's captions in one language (`--lang`, default `en`; one request, because YouTube rate-limits each language) and drops the rolling repeats of YouTube's auto captions. With no captions, a refusal, or `--whisper`, it downloads the best audio-only format and runs faster-whisper (`--model`, default large-v3, int8 on CPU) through the same uv helper as `message read --via instagram`, printing progress every 5 minutes of audio. The result is saved to `~/.local/share/homelab/transcripts/<id>.md`; a later run for a YouTube link reads the id from the URL and prints that copy without contacting YouTube (`--force` fetches again). Measured 2026-12-22: a 41-minute video took 30 s from captions; the first whisper run took 8 minutes for a 19-second clip, nearly all of it setting up the uv environment and loading the model. |

yt-dlp and ffmpeg come from `playbooks/devvm.yml`, which also runs `yt-dlp -U`
daily through the `yt-dlp-update` timer. YouTube still refuses some videos from
our address at random (memory #13410), so a YouTube failure is reported with
that hint rather than retried.
The YouTube recipe passes `-4`, visitor cookies, `--remote-components ejs:github` and
node as the JS runtime. `-4` matters most: the devvm prefers IPv6, which leaves
through the Hurricane Electric tunnel, and YouTube answers that range with "Sign
in to confirm you're not a bot" on every client (memory #17494). The recipe and deliberately pins **no** player client: the
`web_safari` pin from memory #12269 stopped working in 2026-11 (infra#177),
while the clients yt-dlp chooses itself kept working.

### v0.26 verbs — delegate (hand a task to Muse)

A homelab session hands work to another **Caller** of Terminal Lobby's
`agent-api` (Muse first) and can wait for the result. Design:
`docs/plans/2026-10-02-muse-homelab-integration-design.md`; operating notes:
`docs/runbooks/delegations.md`.

| Command | tier | notes |
|---|---|---|
| `delegate <caller> "<task>" [--wait] [--expires 24h] [--from <session>]` | write | records the delegation (`POST /v1/delegations` as the local `homelab` Caller), sends the text agent-api rendered to that Caller's WhatsApp chat, then marks it `sent`. A failed send marks it `undelivered` with a one-line reason, exits non-zero, and #alerts gets one post. `--expires` takes Go durations or whole days (default 24h, maximum 14d). `--from` defaults to the tmux session name. `--wait` long-polls until a final status; exit is zero only for `done`. |
| `delegate status <id> [--wait] [--json]` | read | one delegation; `--wait` follows it to a final status. |
| `delegate list [--status S] [--limit N] [--json]` | read | delegations this Caller created. |

The send goes through the same function as `message send` (`sendMessageAs`):
the WhatsApp automation, the on-screen recipient check, and the audit log
(action `delegate`). It is the one send without a confirm prompt. In its place
the recipient is pinned by a file a human wrote, and the verb refuses before
recording anything unless the Caller has a line there:

- `~/.config/homelab/delegate-contacts`, lines `muse=<exact WhatsApp chat name>`

The bearer token is read from `~/.config/homelab/agent-api-token` (0600,
installed by `playbooks/devvm.yml` from Vault `secret/terminal-lobby`
`agent_api_homelab_token`) and never printed. The API is agent-api's loopback
listener, `http://127.0.0.1:8710`. agent-api caps each target Caller at 20
delegations an hour and 100 a day; a refusal prints the `Retry-After`.

Newlines in any WhatsApp send are now typed as Shift+Enter, since Enter alone
sends and a delegation is a multi-line message.

Overrides: `HOMELAB_DELEGATE_CONTACTS`, `HOMELAB_AGENT_API_TOKEN_FILE`,
`HOMELAB_AGENT_API_URL`, plus the `message` ones above.

### v0.27 verbs — map (static maps, KML/GPX, geocoding)

| Command | tier | notes |
|---|---|---|
| `map render <file.geojson\|-> [-o out.png] [--size WxH] [--style S] [--share]` | write | posts the features to Geoapify's static map API and writes a PNG (default 1024x768, `osm-bright`). Points become pins numbered in input order, and the numbers are printed with their names. Lines and polygons are drawn; the view fits the features. |
| `map export <file.geojson\|-> --format kml\|gpx [-o file] [--share]` | write | KML (for Google My Maps) or GPX (for nav apps). GPX has no polygon, so polygons are skipped with a warning. No network call unless addresses need geocoding. |
| `map geocode "<address>" [--json]` | read | prints `lat,lon` and the matched address. One Geoapify credit. Warns on stderr when the match is only area level (city, postcode, suburb and similar), since Geoapify falls back to the city centre when it cannot find a street. Geocoding inside `render`/`export` warns the same way. |

Input is a GeoJSON FeatureCollection or one Feature. A feature with `"geometry": null`
and an `address` property is geocoded first. The key is `geoapify_api_key` at
`secret/workstation/shared/maps`, read with the caller's own Vault token (wizard via
`vault-admin`, emo via `projects-emo`); it is the same key Dawarich uses, so both share
the free plan's 3,000 credits a day. `--share` goes through the `share` code (the
caller's Nextcloud, `/_share/`, 30-day link), names the upload `<stamp>-map-<name>`,
and first deletes `-map-` files in `/_share/` older than 30 days. `map --help` ends
with a Leaflet snippet for an interactive map in a pages doc, on keyless OSM tiles.
Design: `docs/plans/2026-10-08-homelab-map-verb-design.md`, ADR-0028.

### v0.32 verb — releasing tv by hand

`homelab deploy tv [--check] [--server] [--tv] [--sha SHA] [--local]` puts
a landed tv commit live: the TypeScript server, and the TV app the way
`.github/workflows/android.yml` would, also when GitHub Actions
cannot build (infra#152), and so emo can release without Viktor (infra#153).
`--server` or `--tv` releases one half; with neither, both, each only when
a path it is built from changed.
The app was called f1-stream until v0.33 (the 2026-11-01 rename);
`homelab deploy f1-stream` now says to run `homelab deploy tv`.

- It clones `viktor/tv` into a temporary directory under `/var/tmp`
  and checks out master's tip, or `--sha` (which must be on master, because
  the TV versionCode is master's commit count). It never builds from
  someone's checkout or worktree.
- Server (since 2026-12-08, `release_server.go`): the five TypeScript
  Deployments run `ghcr.io/viktorbarzin/tv-server:<ts_image_tag>`, the tag
  `stacks/tv/typescript.tf` names. tv's `server-image.yml` builds an image
  of master's tip only when this command asks for it (since v0.83,
  2026-12-27; before, every push that changed the server paths built one). The plan reads `ts_image_tag` from a
  shallow, blob-less clone of infra master. Nothing to do when no such path
  differs between that tag and the target; refused when the tag is not on
  tv's master, or with `--sha` older than it (a release never goes back:
  revert on tv master instead). Otherwise the target's build is every
  commit after the tag with the same server files, and the newest of them
  with an image on ghcr is released. With none yet, and master's tip in the
  target's build, it asks the ci-route service for `server-image.yml`
  (`POST /route` with no force: GitHub's runners under the minutes gate,
  the homelab's past it; since v0.89, before through infra's `ci-route`
  pipeline). The route's result `hosted`, `homelab` or `already-building`
  goes on; any other result stops the release with ci-route's detail. It
  waits up to 15 minutes for the route and up to 45 for the image. With none and master's tip outside the build (`--sha` of an
  older commit) it refuses, since a dispatched workflow builds only the tip. The release lands one commit on infra
  master that moves only `ts_image_tag` (plumbing, no checkout, so no
  git-crypt file is touched), pushed with the caller's own infra remote,
  taking turns with `homelab work land` on the land lock and retrying when
  master moves. It stops without pushing when someone else moved the tag
  since the plan. Infra CI applies `stacks/tv`, and the command waits up to
  30 minutes for each Deployment's image to match and its rollout to finish.
  It stops at once when a Deployment it waits for does not exist.
- GPU seat (since 2026-12-08, `release_gpu.go`): the Transcoder rolls new
  pod first, so a roll holds two of its gpumem seats. Before it lands the
  tag, the plan reads the Transcoder's seat and each GPU node's free gpumem
  (allocatable minus the seats of the pods bound there) and refuses when no
  node has one seat free. When it cannot read the cluster it says so and
  goes on.
- TV app: versionCode `30000 + commit count`, versionName `<last tag>+<count>`
  (`scripts/ci-version.sh`). Skipped when `/api/app/latest` already offers
  the code or nothing under the app's paths changed since the live code's
  commit; refused when the code is not above the live one. The live code's
  commit is every commit in master's history with that count: a build
  published from a worktree branch before `homelab work land` merged it has
  a count no first-parent commit has, and two commits can share a count, so
  an app change since any of them counts. When none has the count, the plan
  line says so and the app is rebuilt. Since v0.49 the build runs on GitHub
  first: the command asks the ci-route service for tv's `android.yml`
  (`POST /route`, force `hosted-only`; since v0.89, before through infra's
  `ci-route` pipeline), and when the route's result is `hosted` or
  `already-building` it waits up to 45 minutes for `/api/app/latest` to offer the
  planned code or a newer one (the workflow builds master's tip when it
  starts), then confirms it as below against the ghcr manifest's APK digest.
  When ci-route dispatches nothing (`not-routed`: minutes at the gate, a
  billing refusal) or cannot be asked (unreachable, no token), or with
  `--sha` (not master's tip) or `--local`, it builds on the devvm:
  `android/scripts/build-apk.sh testDebugUnitTest assembleRelease` (which
  takes the shared APK build lock), with `SENTRY_DSN` and
  `TELEMETRY_WRITE_KEY` set from `android_sentry_dsn` and
  `android_telemetry_write_key` in Vault `secret/ci/tv-release` (GlitchTip
  project `tv-android`, as android.yml sets them from its secrets; the app
  starts crash reports only with both, and a missing key is a warning and the
  build reports no crashes), then checked for the shared signer,
  `baseline.prof`, the versionCode and a non-debuggable build, pushed with
  oras to `tv-android:<code>` (and `-mapping`), published with
  `PIPELINE=publish-tv`, and confirmed by `/api/app/latest` and the sha256 of
  `/api/app/tv.apk`. `/api/app/latest` is read several times each round,
  because each read lands on one server pod and each pod lists the release
  directory over NFS on its own: on 2026-10-31 one pod kept offering 31521
  for over 15 minutes after 31529 was published. The live code is the
  highest any read reports, and a publish is confirmed only when every read
  offers it.
- One release at a time on the box: `/run/lock/tv-release.lock`
  (root-owned 0666, from `playbooks/files/devvm/tv-release.conf`).
  It also claims `service:tv` on the presence board and refuses when
  another session holds it.
- Credentials: Vault `secret/ci/tv-release` (`ghcr_username`,
  `ghcr_token`, `woodpecker_token`), readable by admins and by emo through
  `projects-emo` (`stacks/vault/main.tf`), and ci-route's API token,
  `secret/ci-route/api` `api_token`, readable by admins and by emo through
  `projects-emo`. The docker login
  goes into a throwaway config with the token on stdin.

### v0.34 verbs — claude-sessions (every Claude session, queryable)

`homelab claude-sessions schema` prints the tables, their columns and ten
example queries; `homelab claude-sessions sql "<SELECT ...>"` runs one
(`--format TSVWithNames|JSONEachRow|...`, `-` reads the query from stdin).
Both are admin-only: they read `/etc/claude-sessions/reader.env`, which is
`root:sudo 0640`. The reader account is read-only with a 120 s, 2 GB and
100,000-row limit.

`homelab claude-sessions ingest` is the write half, run as root by
`claude-sessions-ingest.timer` every hour. It sends only the bytes
appended to each transcript since the last run, with a dedup token per batch.
Since v0.80 (ADR-0063) transcript lines go to `claude.lines_in`; ClickHouse
stores each image in them once, in `claude.images`, and the view
`claude.lines` returns every line as it was. Since 2026-11-11 it also sends the rest of `~/.claude` and `~/.codex`
(history, plans, tasks, teams, todos, file-history, workflows, settings with
secrets redacted, and a reduced `~/.claude.json` with project trust,
user-scope MCP servers and the onboarding flags) to `claude.home_files` and
`claude.home_lines`, never credentials or caches. Since v0.70 (ADR-0051) it
walks `~/.pi/agent` too: Pi session files (main sessions, subagent runs and
forks) go line by line to `claude.pi_lines`, Codex rollouts to
`claude.codex_lines` instead of `home_lines`, and Pi settings and extension
state to `home_files`. Pi's `auth.json`, `mcp-auth.json`, `models.json`,
`models-store.json`, `mcp.json`, `web-search.json`, `npm/`, `git/` and
`pi-blackhole/` are never sent. Views `pi_sessions`, `codex_sessions` and `all_sessions` (column
`harness`: claude, pi or codex) sit on top.

`homelab claude-sessions restore --user <name> (--to <home> | --tar -)
[--session <id>] [--path <rel>]... [--force]` writes it all back, `~/.pi/agent`
included (`--path`: only
those stored home files), so `claude --resume` works on a
rebuilt devvm. Existing files are kept unless `--force`; redacted settings come
back under the real name without the redacted keys (or as `<name>.from-store`
when the real file is there). As root into another user's home, pipe `--tar -` into
`runuser -u <user> -- tar -x --skip-old-files -C /home/<user>`. Admin-only, like
`sql`. `restore --user <name> --rebuild` is the root form t3-provision-users
runs for every user on a rebuilt box: once per box it restores the user, records
the restored files in the ingest state as already sent, and writes the marker
the ingest waits for. `homelab claude-sessions refill [--user <name>]
[--session <id>] [--dry-run]` (root, v0.96, infra#394) sends again the
transcript lines the store is missing. It lists each transcript's holes as
`reader`: places where the stored lines leave a gap, counting a line's length as
its raw plus the base64 of its cut-out images. It reads exactly those bytes from
the one live file of that name under any project directory. It checks that the
stored lines on both sides of the hole are the file's lines there (SHA-256 when
the line has no image, length otherwise), then inserts the lines in between into
`claude.lines_in` as `ingest`, token `<path>@<inode>:refill:<offset>`. It
leaves alone a transcript whose stored lines overlap (two different files with
one session id) and a name found in two project directories. It prints one line
per hole with `status=filled|skipped|would-fill` and the reason.
t3-provision-users runs it once per box where the ingest runs (step 4a1, marker
`/var/lib/claude-sessions-ingest/refilled`). `homelab claude-sessions mcp-secrets (capture | fill |
list) --user <name> [--home <dir>]` keeps the MCP server secrets the store
redacts out of `~/.claude.json` and `~/.codex/config.toml` in Vault
`secret/workstation/<user>/mcp` and puts them back into a restored copy,
never touching an entry that still holds its own secret (provisioning step
4a2, once per user and box). `fill` names, with a `WARN`, entries that differ
from Vault's copy or that the file lacks. `capture` also writes
`~/.claude/mcp-captured.json` (digests, no values). The ingest compares the
live entries with it and counts the new or changed ones in
`claude_sessions_ingest_mcp_entries_uncaptured`, and the recorded entries
the live files lack or hold redacted in
`claude_sessions_ingest_mcp_entries_unfilled`. Design: `docs/architecture/claude-session-store.md`, ADR-0039.

### v0.37 verbs — netsec (what the network IDS saw)

`homelab netsec schema` prints the tables of the `netsec` database (NetFlow
records, Suricata EVE events, proxy, pod DNS and Tetragon rows), their
retention and example queries; `homelab netsec sql "<SELECT ...>"` runs one,
with the same flags as `claude-sessions sql`. The database lives on the
claude-sessions ClickHouse. Viktor only: the verbs read
`/etc/netsec/reader.env` (`root:sudo 0640`, written by `playbooks/devvm.yml`),
and the `netsec_reader` account is read-only with the same limits as the
claude-sessions reader. Design: `docs/architecture/network-security-monitoring.md`.

### v0.52 to v0.62 verbs: fleet (the ha-fleet Home Assistant boxes)

The provisioner of the ha-fleet (`docs/architecture/ha-fleet.md`). It writes
the site list `secret/ha-fleet/_sites` and the fleet default domain
`secret/ha-fleet/_domain`, always with check-and-set writes, because an admin
and the fleet manager worker (which runs this CLI) both write them. Uses your
own Vault token. The verbs that apply (`add`, `remove`, `tunnel rotate`,
`domain default`, `domain set`, `exempt`, `rename`) run it from the infra checkout you are in, or
`~/code/infra`, and refuse a checkout without `stacks/ha-fleet` or with
git-crypt ciphertext. Every verb is non-interactive except `remove` without
`--yes` on a terminal, and exits non-zero with a one-line reason. Flags take
`--name value` and `--name=value`.

A site in `_sites` has `own_domain` (`{domain, host_prefix, account_id,
zone_id}`, absent when the box follows the fleet default), `exempt` (sorted
IPv4 addresses and IPv6 /64s in their short form, absent when none),
`store_login_version` (N of the site's store login `site-<slug>-v<N>`, absent
for 1; every write keeps it) and `tunnels`, a
list of `{gen, rotation, domain, host_prefix, account_id, zone_id}`: each
tunnel records the zone it was made in, and the last is the live one. Every
Cloudflare call uses the fleet's one token, `secret/ha-fleet/_cf_seed`. SSH to a box is `ssh fleet@<tailnet IP from Headscale> 'sudo -n
/usr/local/sbin/fleet-ops run|status|tunnel|history|reset|rename'` (`tunnel` reads a token, `history` a journald cursor and `reset` a JSON line and `rename` a JSON object on stdin) with `BatchMode`, the key in
`FLEET_SSH_KEY` and the ProxyCommand in `FLEET_SSH_PROXY` when set, and host
keys learnt (`accept-new`) into `~/.config/homelab/fleet_known_hosts`.

| Command | Tier | What it does |
|---|---|---|
| `fleet add <slug> <service-tag> --profile <profile> [--location TEXT] [--timezone Europe/Sofia] [--expires-days 30] [--domain D [--host-prefix P]] [--no-vaultwarden]` | write | checks the slug, the service tag (upper-cased) and that `profiles/<profile>.yml` in `ha-fleet/fleet` answers 200; with `--domain`, checks it as `domain set` does and makes it the box's own domain, without it the box follows the fleet default (refused when no default is set); adds the site to `_sites` with a check-and-set write and its first tunnel (`gen` 1) there; runs `homelab tf apply ha-fleet --non-interactive`; mints a single-use `tag:fleet` Headscale key that expires with the entry; makes the box's Recovery key when `secret/ha-fleet/_recovery/<slug>` has none for its service tag (check-and-set; a stored key is never replaced or printed); PUTs the bundle (with the site's own Installer login, `installer_*` in `secret/ha-fleet/<slug>`) and, next to it, the Recovery key as `recovery_key` to `fleet-boot.viktorbarzin.me`; stores the site's admin login in your Vaultwarden (`vault put <hostname> --from-kv ... --totp-from-kv ...`, `--update` when the item exists) and reads the username back, unless `--no-vaultwarden` (the fleet manager shows the login from `secret/ha-fleet-login/<slug>`). Prints the URL, service tag, expiry and the Installer's instructions. Safe to rerun: the same slug and service tag re-arms the box, and omitted flags keep the stored location and time zone; the box keeps its domain, and a `--domain` other than its own is refused with a pointer to `domain set`. A service tag on another slug, or a slug on another service tag, is refused. |
| `fleet list [--json]` | read | one row per site: slug, service tag, profile, URL, boot server state (`allowed`, `allowed (expired)`, `claimed`, `ready`, `failed`, `no entry`) and Headscale node (`online`, `offline`, `no node`). A boot entry no site owns shows as its own row. No secret, no location. |
| `fleet status [--json] [--history-cursor <slug>=<cursor>]...` | read | one object per site: `slug`, `serial`, `hostname`, `domain` and `host_prefix` (of the live tunnel), `follows_default`, `online` and `last_seen` from Headscale, `run` (what `fleet-ops status` prints: `result`, `rc`, `finished_at`, `release`, `ha_version`, each field checked, and `secure_boot`, `encrypted`, `sealed`, each true, false or null for unknown or a box from before them) and `error`. Asks the online boxes over SSH, 8 at a time, 20 s each; an offline or silent box has `run: null` and an `error`. Fails only when Vault or Headscale does. Each row also has `blocked` (the sources the guard blocks now, `{ip, mac, tier, port, until}`, `port` for `strict` only; null when the box was not asked), and from `fleet-ops history` (the cursor on stdin) in the same 20 s `events` (after the cursor given for the slug, the newest 500 without one, each `{at, kind, message, clock_set, fields}`), `history_cursor` (the cursor to pass next time; the one given, or null, when the box gave no history) and `history_gap` (the box no longer had the cursor). A box without the `history` verb keeps its row. |
| `fleet run <slug>\|--all` | write | `fleet-ops run` over SSH: starts `fleet-pull` now. `--all` skips offline boxes; any online box that does not start fails the verb. |
| `fleet reset <slug>` | write | starts a Reset on the box: a pre-Reset backup to the store, a wipe of Home Assistant, and provisioning from the current golden backup with the site's own logins. Checks the site is listed, reads `reset_token`, `store_username`, `store_password` and `backup_key` from `secret/ha-fleet/<slug>` and `url` from `secret/ha-fleet-backups` (https, no path), then, for a box online on the VPN, sends `{"reset_token","backup":{"url","username","password","key"}}` as one line on stdin of `fleet-ops reset` (30 s). Prints `{"slug":"<slug>","started":true}`. Exits 1 naming the cause: not listed, a Vault key missing, offline on the VPN (nothing sent), the box's reason such as `reset already running`, or a Release without the verb. |
| `fleet golden save <file>` | write | makes a Home Assistant backup tar the golden backup. Takes only the file; reads the key and the owner login on a terminal (no echo for the two secrets, each asked twice; a mismatch saves nothing) or as `{"key","owner_username","owner_password"}` on stdin. Refuses a file without `backup.json` before any network call; `made_at` is `extra["supervisor.backup_request_date"]`, else `date`, in UTC. Prints one warning on stderr: the golden must not hold a backup location for the fleet store, since that Site's store login would reach every Box; make it on a Home Assistant without one, or remove it first. With the store's `admin` login from `secret/ha-fleet-backups`, it sends `MKCOL /all/golden/`, `PUT /all/golden/<sha256>.tar`, then `PUT /all/golden/current.json` (`{sha256,key,owner_username,owner_password,made_at,saved_at,saved_by}`, `saved_by` your OS user), then a check-and-set write of `secret/ha-fleet/_golden` (the same without `made_at`). Older tars stay. Prints `{"sha256","size_bytes","saved_at"}`. |
| `fleet tunnel rotate <slug>` | write | new secret for the site's live tunnel: checks the box is reachable (online, or armed with an unclaimed bundle) before any write, lists the tunnel's connectors, bumps the live element's `rotation` in `_sites`, applies `ha-fleet`, reads `tunnel_token_<gen>`, hands it to the box on stdin of `fleet-ops tunnel`, then deletes the connectors listed before the switch (`DELETE /accounts/{acct}/cfd_tunnel/{id}/connections?client_id=`). An armed box gets a rebuilt bundle, keeping the rest of its window. A failure after the apply says to rerun. |
| `fleet domain list [--json]` | read | the fleet default and the zones the fleet's token sees (`GET /zones`, 50 a page, every page; names that are not domain names are left out). `--json`: `{"default": {"domain","host_prefix","account_id","zone_id"} or null, "available": [{"domain","status","account_id","zone_id"}]}`, `available` sorted by domain, `status` being Cloudflare's zone status in lower case (`active`, `pending`, ...). No `_cf_seed`: fails with `no fleet Cloudflare token in secret/ha-fleet/_cf_seed; apply stacks/cloudflared`. |
| `fleet domain default <domain> [--host-prefix P]` | write | sets the fleet default; `P` defaults to empty. Refuses a domain the token does not see (naming the ones it sees: the client invites Viktor's Cloudflare login as an Administrator first), one whose status is not `active`, and a zone whose `http_ratelimit` entrypoint is not absent or ours (`ha-fleet login rate limit`). The same domain and prefix prints `the fleet default is already <P><box>.<domain>` and writes nothing; otherwise writes `_domain` with check-and-set and prints `the fleet default is now ...`. Then moves every box without `own_domain` whose hostname differs. |
| `fleet domain set <slug> <domain> [--host-prefix P]` / `fleet domain set <slug> --default` | write | sets the box's `own_domain` (checked as above) or clears it, and moves the box when its hostname changes; otherwise prints `<slug>: already at <hostname>`. A box that is neither online nor armed is refused before any write. `--default` with no fleet default is refused. |
| `fleet exempt <slug> <IPv4 address \| IPv6 /64> [--remove]` | write | adds the source to the site's `exempt` in `_sites` (check-and-set), or removes it, and applies `ha-fleet`, which writes the list to the site repo's `site.yml` as `fleet_guard_exempt`; the Box's guard never blocks an exempt source. An IPv6 address inside the /64 names that /64; loopback, link-local, multicast and unspecified addresses are refused. The same command again writes nothing and applies again. |
| `fleet rename <old> <new>` | write | gives a Site a new slug in 11 steps, each skipped when done (`docs/architecture/ha-fleet.md`, "Renaming a Site"): checks the Box answers `fleet-ops status` and has `fleet-ops rename` (an empty request it refuses); marks the entry `renaming_to` and copies `_recovery/<old>` to `<new>`; `fleet-ops rename` (new slug, hostname, repo URL, old repo URL kept); renames the Headscale node; under `stack:ha-fleet`, `tf state ha-fleet mv` of every `<old>` and `<old>/<gen>` address (`rm` of the `gitea_repository_file`); writes the entry under `<new>` with `renamed_from`; applies; PATCHes the boot entry's slug; waits up to 3 minutes for three 200s on the new hostname, or 502s from the Box while its Home Assistant is down; `fleet-ops rename` without the old repo URL once `site-<new>` exists in Forgejo; destroys `_recovery/<old>` and drops `renamed_from`. While any entry has `renaming_to`, every verb that writes `_sites` or applies refuses with `a rename of <old> to <new> is unfinished; finish it with homelab fleet rename <old> <new>`; until step 11, a write that brings `<old>` back is refused too. A rerun of a finished rename (the boot server's newest `renamed` event of the Box is `<old> -> <new>`) prints `already renamed` and exits 0. `fleet status --json` gives `renaming_to` and `renamed_from` while set (a finished rename shows neither). The fleet manager moves a Site's history only for a rename Request it queued, so start a rename from its Site page; a rename run here by hand leaves the manager's rows under the old slug. Refuses before any change a bad or equal new slug, a new slug in use, a Site with two tunnels, another unfinished rename, a Box that does not answer and a Box on a Release without `fleet-ops rename`; each refusal ends with `; nothing changed`. A failure prints `<old>: failed at step <n> (<name>): <reason>` and `run the same command again to finish`. |
| `fleet remove <slug> [--yes]` | write | refused while a Headscale node of the site is online. Deletes the boot server entry and the site's Headscale nodes (`fleet-<slug>` with `tag:fleet`), removes the site from `_sites`, and applies `ha-fleet`, which destroys the tunnel, DNS name, site repo and `secret/ha-fleet/<slug>`; then destroys every version of the Recovery keys at `secret/ha-fleet/_recovery/<slug>`. Asks for the slug on a terminal, else needs `--yes`. Prints what it removed. The Vaultwarden item stays, because `homelab vault` has no delete verb. Safe to rerun: it applies again while the site secret exists. |

A move (from `domain default` or `domain set`) appends `{gen: <highest>+1, rotation: 0, <new place>}` to the box's `tunnels` (or makes an older tunnel already at that place live again), applies, and for an online box waits for three routed answers in a row on the new hostname (not the zone wildcard's 404), hands it `tunnel_token_<gen>`, polls Cloudflare until the new tunnel has a connection (3 minutes at most) and waits for three 200s; an armed box gets a rebuilt bundle instead. It then keeps only the new element, deletes the old tunnels' connections and applies, which removes them. A box that fails keeps both tunnels and its old hostname, the verb fails with `N of M box(es) did not move`, and the same command again finishes it.

### v0.63 verbs: codex budget (usage of Anca's shared Codex account)

Codex on the devvm runs on Anca's ChatGPT Plus account. These verbs record and
show its usage (spec `specs/001-codex-budget`, terms in `GLOSSARY.md` under
"Anca's shared Codex account"). They gate nothing: the prompt gate, Reserve,
Allowance, Yield, Override and away switch were removed on 2026-12-27, when
Viktor chose to manage the account by hand.

State is JSON lines in `/var/lib/codex-budget` (root:codex-shared, 2770;
`CODEX_BUDGET_DIR` overrides it): `readings.jsonl` and `stops.jsonl`, plus
`last-failed-attempt.json`, the last usage request that failed without a
refusal. Files are created 0660. Every append and rewrite holds `flock` on
`.lock`, and rewrites go in place.

A **Reading** is one `GET https://chatgpt.com/backend-api/wham/usage`, with the
access token and account id from `/opt/codex-shared/auth.json`. The file is
only read, and a token whose `exp` has passed skips the Reading. Codex renews
the token itself when a session on the shared sign-in next calls OpenAI, for
example `codex exec 'reply ok'`. Windows are classified by length (a day or
more is weekly), not by slot. `allowed: false`, `limit_reached` or a
`rate_limit_reached_type` all mean OpenAI reports a limit reached. A 401, 403
or 429 writes a **Stop**: no verb makes another request until an admin clears
it. Any other failure (timeout, 5xx, a body that does not parse) is recorded,
and the view does not retry for 2 min, so an outage costs one request per 2 min.

| Command | Tier | What it does |
|---|---|---|
| `codex budget [--json]` | write | refreshes the Reading when it is over 2 min old, then prints per window used % and reset (local time), the Reading's age and who took it, a limit reached, any refresh failure and any uncleared Stop. |
| `codex budget --clear-stop` | write (admins) | sets `cleared_at` on every uncleared Stop. Admin means a member of group `sudo`. |
| `codex budget read` | write | the 30-min timer (`codex-budget-read.service`, `User=wizard`). Trims records older than 12 weeks (an uncleared Stop stays), takes a Reading unless one is under 2 min old, and prints one line. A view request that failed in the last 2 min does not hold it back. For each Stop without an issue it files one on Forgejo `viktor/infra` labelled `broken` and records the number; it exits 1 while a Stop is in force. |

### precision: the Precision as a T3 Linked environment

The Dell Precision is off by default and is the T3 Linked environment
`Precision` when on (ADR-0071, `docs/architecture/t3-precision.md`). The verbs
read `precision` in `maintenance-apps.yaml`. `on` and `off` hold the presence
claim `host:dell-worker`.

| Command | Tier | What it does |
|---|---|---|
| `precision on` | write | switches the plug in `precision.plug_entity` on, waits up to 15 minutes for node `dell-worker` to be Ready and up to 5 minutes for `precision.t3_url` to answer `/.well-known/t3/environment`. |
| `precision off` | write | refuses while a Maintenance window or Drill batch is open, while a T3 turn of `precision.agent_user` runs (`t3-active-threads` on the laptop) or when it cannot tell. Otherwise shuts the laptop down over SSH and switches the plug off, then reads it until HA reports it off. |
| `precision status` | read | prints plug, node, T3 and the running turns. Changes nothing. |

### v0.74 verbs: maintenance

A **Maintenance window** keeps each **Moved app** running read-write on the
**Island**, the Dell Precision in London, while the Sofia R730 is off (spec
`specs/005-maintenance-window`, ADR-0053, ADR-0055, terms in `GLOSSARY.md`
under "Sites and backups"). The moved set is computed, not listed: every
Deployment outside the exclude list that passes the move rules, workers
included. Kyverno gives each **Twin** its namespace's restart-group class
(ADR-0066). The verbs read
`maintenance-apps.yaml` at the root of the infra checkout found from the
working directory, then `~/code/infra` or `~/code`. The Cloudflare account
email comes from `config.tfvars` (`cloudflare_email`), so the checkout must
be plaintext. Kubernetes goes through `kubectl` and your kubeconfig, Vault
through the `vault` CLI and your token. Each write verb holds the presence
claim `infra:maintenance-window` for its run. Every verb takes `-h`/`--help`;
`start` and `drill outage` also take `--despite-users`. No verb takes another
flag.

| Command | Tier | What it does |
|---|---|---|
| `maintenance check` | read | reads the cluster once (one list per kind) and asks Prometheus once for database sizes, then computes the moved set. A Deployment's **Loop** (the `loop` and `loop-install` containers and the volumes only they mount, ADR-0069) is left out of the move rules, the memory and the Twin (v0.96). A Deployment whose container asks for a GPU or another device resource stays in Sofia (v0.99). Prints each Moved app with its restart group, memory and hosts, then each **Twin**'s Deployment as YAML with inline env values masked, the databases, PVCs and buckets it would copy, and the names of the Secret copies, never their values. Then `Staying:`, each excluded namespace and each Deployment that stays, with the reason. Then lists the window blockers: the plug entity, `dell-worker` missing from the cluster, each marker store, the `island` namespace, the tunnels, the database size query, and what `island-proxy` cannot serve, such as an IP allow list or a Turnstile, Anubis or x402 guard on a moved route. Exits non-zero on any blocker. A Deployment that stays is not a blocker. A Precision that is only not Ready, or an open window, prints a note. |
| `maintenance start [--despite-users]` | write | on a new window, refuses while another devvm user from `/etc/ttyd-user-map` had a Claude, Codex or Pi session record a message or had tmux activity in the last 30 minutes, and names them; `--despite-users` overrides. Then runs `check` and a database round-trip check and refuses on any blocker. Then opens the window: sets the marker in Vault `secret/maintenance` and Workers KV, wakes the Precision through the HA London plug, pauses the Tether, starts `island-postgres`, `island-garage`, `island-redis` and `island-proxy`. Then, per app with Authentik first, then by restart group, copies Secrets, suspends CronJobs, turns Sablier off, scales Sofia to 0, copies the database, PVCs and buckets and creates the Twin. The Deployments that share a database form a **Database group**: its first app stops every member and each **Stopped writer** (a Deployment that stays but writes the database, such as basket-worker or the Authentik worker) before it copies the group's databases once. Then waits up to 5 minutes for placement and prints the Twins left Pending, starts the island connectors, runs the local gate, scales the Sofia connectors to 0 and runs the public gate. Ends with `R730 safe to shut down`. A re-run resumes the open window with the moved set and list saved at its start and skips steps already done. |
| `maintenance end` | write | closes a window, or a `drill app` or `drill nice-to-have` batch and records its result: Sofia connectors back, then per app in reverse start order the Twin to 0, the database restored into `<db>_restore` with `pg_restore -j 4` once every Twin of its group is down, row counts compared and swapped in, keeping `<db>_prewindow_<YYYYMMDD>t<HHMMSS>` (a failed restore drops `<db>_restore`); PVCs mirrored back with deletion and checked with `PRAGMA integrity_check`; buckets mirrored back; Twin and copies deleted, Sofia scaled back with the group's members and Stopped writers. Then deletes the Island pods, clears the marker, resumes the Tether, shuts the Precision down, switches the plug off and reads the plug until HA reports it off, for up to 60 s. While a T3 turn runs on the Precision it stays on and `end` says so; when the turns cannot be read, `end` stops with an error (ADR-0071). `abort` and every Drill ending do the same. A failed check keeps that app on its Twin and stops. With no window open it prints `No maintenance window is open.` |
| `maintenance abort` | write | undoes a started window or closes any Drill batch. Sofia connectors come back first; then, in reverse start order, an app before `copy-db` is put back and an app at `copy-db` or later runs `end`'s steps. Then `end`'s window-wide steps run. Clears a marker that has no window record. |
| `maintenance purge` | write | drops every `<db>_prewindow_*` database in Sofia, found by name, then wipes `/var/lib/state/island` on the Precision over SSH. An unreachable Precision keeps its data until the next `start`. Refuses while a window is open. |
| `maintenance drill trial` | write | the first rung of the **Drill** ladder, with the R730 on. Sets the Vault marker only, wakes the Precision and starts the Island, then gives every moved Deployment a **Twin trial**: a copy of its data taken while Sofia runs, and a Twin labelled `island-trial: <app>` that no Sofia Service selects, whose NetworkPolicy allows traffic only to and from the Island. A trial Twin and the trial's copy helpers keep their limits but request cpu 10m and memory 32Mi, so they do not exhaust the namespace quota's requests.cpu and requests.memory; their limits count in full against its limits.memory and pods, so an app whose trial Twin would leave no room for one more Sofia pod, a Sablier-parked one included, and the copy helpers sits the trial out, with the quota key in its `skipped` line. Runs the local gate, removes the trials, their copies and the Island data, and switches the Precision off. Changes nothing in Sofia. Closes itself. |
| `maintenance drill app <ns>...` | write | moves the named namespaces as `start` does, then runs `placement` and the local gate. No island connector, no Sofia connector stopped, no Workers KV marker: Sofia Traefik reaches each Twin through its Service. Refuses before any change a **Protected app** (a namespace in restart group `1-critical` or `2-user-facing`), and a namespace whose Database group would stop one. Refuses until the last `drill trial` passed. `end` closes it. |
| `maintenance drill nice-to-have` | write | as `drill app`, for every Moved app in restart group `3-nice-to-have`. Leaves out, and names, an app whose Database group would stop a Protected app. Refuses until the last `drill app` passed. `end` closes it. |
| `maintenance drill outage [--despite-users]` | write | the **Outage simulation**, at night. The quiet gate, then the full `start`, then an nftables table `inet island-cut` on the Precision that drops traffic to `precision.sofia_networks`, keeping loopback, the Precision's own Calico blocks (read from `blockaffinities` just before the cut) and `2001:470:5a7f:8::/64`. A `systemd-run --on-active=30min` timer deletes it. Probes over public HTTPS while it holds, waits until SSH works and the table is gone, then runs `end`. Refuses until the last `drill nice-to-have` passed. Closes itself. |

While a window is open, or its marker cannot be read, `scripts/tg` refuses
state verbs on every stack and `first-party-deploy` refuses every deploy.
During `drill trial` the gate refuses nothing: a Twin trial changes nothing
in Sofia. During `drill app` or `drill nice-to-have` it refuses only the
stacks whose `.tf` or `.hcl` files name a moved namespace and the deploys
into one.

Every Drill batch probes the status class of `/` over public HTTPS: each moved
host before it opens and after `end`, each app's hosts every 5 s for up to
60 s after its switch, and each Protected app host every 30 s while a
`drill` verb or `end` runs and once more after `end`. Nothing probes between
the return of `drill app` or `drill nice-to-have` and the start of `end`.
It passes when its steps and `end` exit 0 and no probe drifts from the
baseline. While a Twin serves it, a host whose Moved apps all read an
Absent service of their own namespace (`absent.namespaces.<ns>`) may
answer 5xx at the gates and probes; it prints `degraded: needs <names>`
and goes into the record's `degraded` list, not its failures
(gate.absent-degraded). Results go to Vault `secret/maintenance-drills`, one key per batch,
and each rung refuses until the last run of the rung below it passed. A
trial's record and last line also name the apps it did not try: those that
sat it out and those whose trial Twin stayed Pending. The
window record in `secret/maintenance` gains `drill: {batch, namespaces}`.

Writes go through `kubectl apply --server-side --field-manager=homelab-maintenance`,
`kubectl scale`, `kubectl patch --type=merge` and `kubectl delete`. This is the
ADR-0053 exception to the Terraform-only rule above: it covers only the objects
a window creates, scales or suspends, and `end` returns each to its declared
state. Each created object carries `app.kubernetes.io/managed-by=homelab-maintenance`.
Commands on the Precision run over `ssh -o BatchMode=yes <precision.ssh> sudo -n`.
Cloudflare calls stop at the first 401, 403 or 429. Design:
`docs/architecture/maintenance-window.md`; operator steps:
`docs/runbooks/maintenance-window.md`.

### v0.78 verbs: restart

After a Proxmox host restart, apps come back in **waves**. Since v0.91 the
**Cold-start controller** in the cluster does it (spec
`specs/014-cold-start`, ADR-0068): after every Cold start it holds groups 2
and 3 and releases them in dependency order at the disk's pace, with
nothing on the devvm. `restart hold`, `release` and `auto`, the devvm timer
`homelab-restart-auto` and its marker are gone. The groups and the operator
come from spec `specs/007-restart-waves` and ADR-0058. A namespace's group
is its `restart-group` label, set in the stack's Terraform: `1-critical`,
`2-user-facing` or `3-nice-to-have`. `kube-system`, `kube-public`,
`kube-node-lease`, `default` and every `p-*` namespace count as group 1
when they have no label. The namespace annotation
`downscaler/force-downtime: "until <RFC 3339 UTC>"` holds a namespace, and
GoKubeDownscaler, from `stacks/kube-downscaler`, keeps each workload's
count in `downscaler/original-replicas` and restores it. The controller
keeps its state in ConfigMap `cold-start-controller/cold-start-state`.
Kubernetes goes through `kubectl` and your kubeconfig. `rehearse` holds
the presence claim `infra:restart-waves` for 2 h and claims again every
5 min with the output discarded, which sets the end back to the full TTL.
Every presence run of one verb uses one session id. In a plain shell,
where presence gives each run a new id, the verb passes its own
`<user>@<host>@shell-<8 hex>` as `CLAUDE_SESSION_ID`. presence keeps its
claims in Dolt in `beads-server`, a group 2 namespace, so during a full
Rehearsal it warns `dolt unreachable` until `beads-server` is released.

| Command | Tier | What it does |
|---|---|---|
| `restart check` | read | lists each group with its namespaces and how many Deployments, StatefulSets and CronJobs each has, and marks the group 1 namespaces that have no label. Then it lists the problems: a namespace with no `restart-group` label or an unknown value, which the controller never holds; `deploy/go-kube-downscaler` or `deploy/cold-start-controller` missing or not Ready; and an open maintenance window, seen as a Deployment labelled `island-twin=true`. Exits non-zero on any. |
| `restart status` | read | prints the controller's state from `cold-start-state`: the phase (`idle`, `holding`, `releasing`), the Cold start or Rehearsal time, labelled as the last one while idle, when the Hold was applied and when it ends, with no countdown while idle, when the critical group was Ready and the Release began, the budget of namespaces that may be starting at once, while releasing the namespaces in flight, which are released, not Ready and released under 30 min ago, a table of each group's namespaces, released, Ready and released on the 30 min deadline, the next five release units (a unit's namespaces joined by `+`) and the last Rehearsal request. A key that does not parse is named as a warning. Without the ConfigMap it says the controller has no state yet. Then each held namespace with its group and end time, or `Nothing is held.`, and per group the namespaces, how many are held, and how many Deployments and StatefulSets are Ready out of how many. One the operator still holds at 0 is not Ready. |
| `restart rehearse [--namespace NS]...` | write | creates ConfigMap `cold-start-controller/rehearsal`, with `--namespace` values comma-separated in key `namespaces` or no key for every target (`kubectl create configmap`). The controller then holds and releases as after a Cold start, with every VM running. It reads `cold-start-state` every 10 s and prints each change of the phase, the released and Ready counts and the budget, until the state records the end of this Rehearsal (`rehearsal.requestedAt` not before the trigger's creation, `endedAt` set). It prints the result and exits non-zero unless it is `released`; the controller refuses a Rehearsal during a maintenance window. Before the presence claim and any write it refuses a namespace in group 1, `p-*`, one that does not exist or one with no group, a not Ready controller, a controller that is not idle, and an existing trigger. A namespace released on a deadline or at the Hold's end makes the result name it, so the exit is non-zero. After 2 min with the trigger not taken it points to the controller's logs once. It exits non-zero when the trigger is gone for two reads with no end recorded, or after 2 h. Stopping it stops only the following. |
| `restart quiet on [--for 6h]` | write | quiet mode until now + `--for` (1m to 24h), and nothing else: an Alertmanager silence `alertname=~".+"` ending then (`amtool silence add --end` through `kubectl exec` in `prometheus-alertmanager-0`); a HetrixTools v3 scheduled maintenance window without notifications for every uptime monitor, from the next whole minute at least 15 s ahead to the end rounded up to the minute, in UTC; and on rpi-sofia (`ssh pi@192.168.1.10`, `sudo -n`) the transient `homelab-quiet-resume.timer` set to start `home-uplink-watch.timer` at the end, then the watcher stopped (left running if the timer cannot be set). Each ends by itself. Records the silence ID, window IDs and Pi unit in `~/.local/state/homelab/restart-quiet.json` (600; `HOMELAB_RESTART_STATE_DIR` moves the directory). A piece that fails is named and the others go ahead; exits non-zero then. Run again, it sets all three to the new end, then lifts the old ones. The HetrixTools token is `secret/hetrixtools` `api_key`; after a 401, 403 or 429 the run makes no more HetrixTools calls, it waits for `ratelimit-reset-user` when no call is left (20 a minute on 2026-12-26), and after one failed window it schedules no more. Takes the restart lock, `~/.local/state/homelab/restart.lock`. Run it before a planned restart. |
| `restart quiet off` | write | lifts each recorded piece: expires the silence, deletes each window and then ends its monitor's maintenance with PUT (a deleted window that has started leaves its monitor in maintenance), stops the resume timer and starts the watcher. Tries all three; a piece it cannot lift stays recorded and it exits non-zero. A record past its end is removed with no call. Nothing runs it for you: each piece also ends by itself at its end time. |
| `restart quiet status` | read | prints the record and each piece live: the silence's state and endsAt, the recorded windows from one HetrixTools list call, and both Pi timers. |

A Hold ends by itself 90 min after the Cold start: when the `until` time
passes, the operator restores every workload it holds, because it runs with
`--default-uptime=always`. In the cluster, `rehearse` writes only the
trigger ConfigMap. The controller writes the Hold annotations and the
replica records, and Terraform ignores `downscaler/*` annotations: the
ADR-0058 and ADR-0068 exception to the Terraform-only rule above. The
`cold-start.viktorbarzin.me/hub` annotation is declared in Terraform. Design:
`docs/architecture/restart-waves.md`; operator steps:
`docs/runbooks/proxmox-host-restart.md`.

### v0.88 verb: router apply

`homelab router apply <sofia|london|all>` (write) applies the repo's router
configuration to the Sofia Flint 4 (`root@192.168.1.1`) and the London Flint 2
(`root@10.3.2.6`, over WireGuard). Nothing else applies it: until 2026-12-28
the Woodpecker pipeline `router-provision` ran the same scripts every hour,
and in its last week it repaired something once (Router apply, GLOSSARY.md).

- Claims `host:flint-sofia` and/or `host:flint-london` on the presence board
  for an hour; a claim another session holds is a refusal, and ours goes back.
  The home resilience drill claims the same label.
- Clones infra master, depth 1, into a new directory under `$TMPDIR` and runs
  `sh scripts/sofia-flint/provision.sh`, then `sh scripts/london-flint/provision.sh`,
  from it. Never a worktree or the caller's checkout.
- The scripts read `secret/viktor`, `secret/wifi`, `secret/breakglass`,
  `secret/netsec` and `secret/infra-map` with the caller's Vault token, and log
  in to the routers and the Proxmox host with the caller's own SSH key, so
  only an admin can run it. It checks `vault token lookup` first. `ROUTER`,
  `PVE` and `SSH_OPTS` are dropped from the scripts' environment, so a value
  left in a shell cannot send one site's script to another router; to reach
  London over IPv6 with the tunnel down, run its script by hand as its header
  says.
- Streams the output, then prints each router's exit status and every
  `changed:` (a repair) and `WARNING` (a web UI setting that differs, or a
  check that failed) line. A failed site does not stop the next; any failure,
  or a run that found another run's `/tmp/provision.lock` on the router
  (`skipped:`), exits non-zero.
- Pushes `router_provision_last_status` to the Pushgateway
  (`10.0.20.100:30091`, job `router-provision`, instance `flint-sofia` or
  `flint-london`, a PUT that replaces the group); `RouterProvisionFailing`
  fires an hour after a run that did not finish, until one does.
- No `--check`: both scripts check and repair in one pass and have no dry-run
  mode, so the flag is refused. What a run will change is the diff of
  `scripts/sofia-flint/`, `scripts/london-flint/` and `scripts/site-agent/`
  since the last apply, plus anything changed on the router by hand or by a
  firmware upgrade.

### v0.98: `hook`, the agent hooks' fast path

`homelab hook <name>` is a hidden internal form, like `__usage-push`: not a
verb, not in the manifest and not recorded, with no registry lookup and no
telemetry, so it answers in about 4 ms. The agent hooks in
`scripts/workstation/agent-hooks/hooks.json` call it on every shell command
before their Python script, because starting Python costs about 70 ms. It reads
the hook payload on stdin. `scan-guard`, `rm-guard`, `sleep-guard`,
`etcd-exec-guard` and `fixer-suggest` are pre-filters: exit 0 means the
command is one the Python guard would let through silently, and any other exit
means "run the Python guard", which then decides. A pre-filter says 0 only
when the guard's trigger words cannot be in the command, even with quotes or
backslashes inside them, so every command that could be blocked still reaches
the Python guard, and so does a homelab that is missing or too old to know
`hook`. `build-gate` is a full port of `build-gate-hook.py` and prints the same
answer. Source and tests: `hook.go`, `hook_test.go`; the hook commands
themselves are checked by `agent-hooks/test_hook_fast_path.py`.

## Build / install

Built from source to `/usr/local/bin/homelab` by the daily devvm provisioner (04:30 UTC)
(`scripts/t3-provision-users.sh`, step 0b). It builds origin/master's `cli/`,
which step 0a extracts to `/var/lib/t3-provision/cli.committed`, and rebuilds
whenever a hash of that source differs from the deployed binary's version
(`vX.Y.Z+<hash>`). So a change reaches every user by the next 04:30 run after it
lands, whatever state the shared main checkout is in. To deploy right away,
`sudo systemctl start t3-provision-users.service`. Manual build:

```
cd cli && go build -ldflags "-X main.version=$(cat VERSION)" -o /usr/local/bin/homelab .
go test ./...
```

## Legacy webhook use-cases (preserved)

This binary is also the in-cluster `infra-cli` image. Invocations starting with
`-use-case=<setup-openwrt-dns|add-email-alias|...>` fall through to the
original flag-based path unchanged, so the webhook handler is unaffected.

## Design

See `infra/docs/adr/0004`–`0013` for the architecture decisions.

### Node verbs: drain, test-reboot, uncordon

| Verb | Tier | What it does |
|---|---|---|
| `node drain <node> [--dry-run] [--force] [--accept-pending]` | write | Reads nodes, pods, PVs, PDBs, namespaces, PriorityClasses and the pod templates of ReplicaSets, StatefulSets and Jobs, and simulates the scheduler for the pods the drain evicts: highest priority first, then the largest memory request, each on the eligible node with the most free memory (taints, node selector, required node affinity, per-node anti-affinity, local volume pins, CPU, memory, pod count). A pod with no room preempts strictly lower-priority pods unless its preemptionPolicy is Never, with the scheduler's victim choice (remove every lower pod, put back the highest that still leave room, pick the node with the lowest top victim, then the fewest victims); victims join the queue and may preempt in turn. Each re-created pod gets the class its template names, or the one Kyverno's `inject-priority-class-from-restart-group` fills from the restart group (ADR-0066), so a pod still running at a pre-ADR-0066 class is judged at the class it comes back with. Refuses when a pod in a `1-critical` or `2-user-facing` namespace (or one with no group; kube-system and the other implicit group 1 namespaces count as critical) would have nowhere to go; `3-nice-to-have` and guest pods that would go Pending, evicted or preempted, are listed and the drain goes ahead. `--accept-pending` lifts that refusal for a planned outage of the only node a pod can run on, such as rebuilding the GPU node: those pods are listed and wait Pending. It also refuses when a PDB other than a CNPG primary's allows 0 disruptions for a pod on the node, and, without `--force`, when a pod has no controller. Claims presence `node:<name>` for 4 h first; a claim another session holds is a refusal and ours is released. Waits up to 10 min for every CNPG cluster to settle, then for each CNPG primary on the node patches the Cluster status to switch over to a ready replica on another node (the patch `kubectl cnpg promote` sends; the plugin is not installed) and waits up to 10 min for `Cluster in healthy state`. If the active Vault pod is on the node, runs `vault operator step-down` and waits for another pod to be active. Then `kubectl cordon` and `kubectl drain --ignore-daemonsets --delete-emptydir-data --timeout=20m`. A failure before the cordon releases the claim; after it, the node stays cordoned and claimed. `--dry-run` runs the checks only and claims nothing. |
| `node test-reboot <node>` | write | `node drain`, then `sudo -n systemctl reboot` over ssh to the node's InternalIP, waits up to 20 min for a new boot ID with Ready, then `node uncordon`. |
| `node uncordon <node>` | write | Notes the unschedulable Pending pods, uncordons, waits up to 10 min for them to schedule (naming any still Pending), and releases `node:<name>`. |

Why: on 2026-12-27 a drain of k8s-node4 left ClickHouse Pending for about 100 min, since no other node had memory room for its requests, and on 2026-12-26 node4 was rebooted with the CNPG primary on it. The CNPG part follows the k8s-version-upgrade chain's lessons (`stacks/k8s-version-upgrade/scripts/upgrade-step.sh`, `drain_node`): wait for ready instances first, and never delete the primary.

### vm300 verbs — Windows sessions on VM 300 and VM 301

| Verb | Tier | Does |
|---|---|---|
| `vm300 signin` | write | sign Emo in and wait until he is (1 to 5 minutes); his relay, Windows T3, Windows-MCP and iVMS start with him. VM 300 starts its `second-signin` task; Windows Server (VM 301) gets an RDP sign-in from the devvm that disconnects once his desktop is up |
| `vm300 status` | read | `signed-in`, `signing-in` or `signed-out`, with his last use |
| `vm300 signout` | write | sign Emo out now |
| `vm300 screen <wizard\|emo\|valia> [--off] [--idle 30m]` | write | Windows Server only: keep that user's session connected from the devvm (`xfreerdp3` under `xvfb-run -a`, in the transient user unit `homelab-vm300-screen-<user>-<host>`), so an agent can drive its desktop next to other sessions. The password comes from the account's Vault path on stdin; the RDP certificate is pinned to the sha256 `session.ps1 who` reports over SSH. Never connects over another client: refuses (non-zero) when a person uses the session, says the desktop is there (zero) when the other client is idle or it is on the console. Disconnects after `--idle` with no `console.ps1` take or release in that session, or with `--off`; the session stays signed in |

Every verb takes `--host <addr>`. Which Windows answers at each address is configuration, the `vm300Machines` table in `cmd_vm300.go`: 192.168.1.230 is VM 301 (Windows Server, a desktop per session) since it took over from VM 300 on 2026-12-29. The Windows 10 behaviour (one desktop, `second-signin`) stays for the rollback to VM 300. Emo is signed in on demand and signed out after 4 idle hours. Each verb asks `scripts/vm300/session.ps1` over SSH, with the caller's `~/.ssh/id_ed25519`; emo's key may run only that script. `message ... --via viber` as emo calls `vm300 signin` itself when his relay refuses the connection. Doc: `docs/architecture/t3-windows.md`, "The screen" and "Emo's session on demand".

### v0.50 verbs — camera (look around the London living room)

| Command | Tier | What it does |
|---|---|---|
| `camera status [--json]` | read | frame rate and pan/tilt support of Frigate camera `london_kitchen` |
| `camera snapshot [--out FILE] [--height N]` | read | save the current picture, mode 0600, default under `$TMPDIR/homelab-camera`; refuses anything that is not a JPEG |
| `camera move <left\|right\|up\|down> [--seconds S]` | write | pan or tilt through Frigate's websocket (`MOVE_<dir>`, always followed by `STOP`), then wait 2 s so the next snapshot shows the new view |
| `camera home` | write | recall the camera's CGI preset 0, the home view, then wait 8 s |
| `camera save-home` | write | save the current view as preset 0 |

Viktor asked on 2026-12-05 for agents to see the London living room through
this camera and to reframe it when Frigate sees people badly. All calls go
through `kubectl -n frigate exec deploy/frigate`, because Frigate's port 5000
admits only in-cluster callers. The camera ignores ONVIF presets, so the home
view is its CGI preset; the password is read from Vault
`secret/viktor#london_kitchen_camera_password` and sent on stdin. Doc:
`docs/architecture/london-site.md`, "Pan and tilt".

### v0.48 verbs — print (publish designed parts into Bambuddy)

| Command | Tier | What it does |
|---|---|---|
| `print projects` | read | list the projects in Bambuddy (`bambuddy.viktorbarzin.me`) with their page URLs |
| `print publish --project NAME [--description D] [--url U] [--cover IMG] <file\|dir>...` | write | find or create the project and its same-named library folder, upload the files (a directory means its visible top-level files), replace a file of the same name, render a `README.md` into the project notes (v0.48.1, goldmark GFM, raw HTML dropped), set the cover, and with a README put the cover (up to 400 KB) above the notes as a data URI, since the app allows only same-origin and data: images (v0.48.2); prints the project URL |

The key is `BAMBUDDY_API_KEY`, else `vault kv get -field=api_key secret/bambuddy-agent` (admins and emo). It belongs to Bambuddy's local `agent` account, which has the library and projects scopes and cannot start a print. `BAMBUDDY_URL` overrides the base URL for tests. Doc: `docs/architecture/bambuddy.md`.

### v0.42 — ha yiko guardrails

So that driving cannot strain the robot or get the Ecovacs account flagged:

- `drive`, `turn`, `clean` and `photo` refuse below 20% battery or while the
  robot reports an error; `drive`, `turn` and `clean` also refuse while
  `script.yiko_photo` runs.
- Before every manual move the CLI arms HA's `script.yiko_auto_dock`, which
  sends Yiko home 15 minutes after the last manual command unless it started
  cleaning. If arming fails, the CLI does not move the robot.
- Hourly budgets per devvm user, in `~/.cache/homelab/yiko-budget.json`: 120
  move commands (a minute of the app's joystick is about 20) and 10 camera
  starts (each one is a new Ecovacs login by the camera bridge).
- `dock` and `stop` are never blocked.

### v0.41 verbs — ha yiko drive, turn, stop, look

| Command | Tier | What it does |
|---|---|---|
| `ha yiko drive forward\|backward <cm> [--night]` | write | drive straight without cleaning, at about 20 cm/s (1-300 cm); the robot stops by itself at obstacles |
| `ha yiko turn left\|right [deg] [--night]` | write | turn on the spot (default 90), at about 50 deg/s; lands within about 25 deg, so check with `look` |
| `ha yiko stop` | write | stop the wheels now |
| `ha yiko look [--out FILE] [--night]` | write | one frame from Yiko's camera, turning the camera on if needed; restarts it once if the snapshot fails |

These send the raw `move` command the Ecovacs app's joystick sends
(`{"act": forward|backward|spinLeft|spinRight, "a": 0|90}`, then `stop`),
found by decompiling the app. Long moves run as start-wait-stop chunks 1.5 s
apart. A camera session lasts 10 minutes (HA's auto-off), and Yiko refuses
video for 3-5 minutes after one ends and while it is idle on the dock.
Runbook: `docs/runbooks/london-yiko.md`, "Drive Yiko by hand".

### v0.40 verbs — ha yiko (the London robot vacuum)

| Command | Tier | What it does |
|---|---|---|
| `ha yiko status [--json]` | read | Yiko's state, battery, station, work mode, area cleaned, camera and photo script, from HA London |
| `ha yiko photo <room> [--shots N] [--out DIR] [--json] [--night]` | write | run HA London's `script.yiko_photo`, wait for it to finish (about 2 min), and download only the photos this run wrote (`Last-Modified` at or after the script's trigger) to `~/pictures/yiko/<room>-<time>/` |
| `ha yiko clean <room> [--night]` | write | start a clean of one room in the current work mode, and confirm the job started (`sensor.yiko_area_cleaned` changes) |
| `ha yiko dock` | write | stop the job and send Yiko to the dock |

Rooms come from the `rooms` attribute of `vacuum.yiko`. `photo` and `clean`
refuse 22:00-08:00 London time, the robot's own do-not-disturb window, unless
`--night` is set. This is a scoped exception to ADR-0012; see its 2026-11-14
note. Runbook: `docs/runbooks/london-yiko.md`.

### v0.80: transcript lines go to claude.lines_in

- `claude-sessions ingest` inserts transcript lines into `claude.lines_in`
  instead of `claude.lines`, which is now a view. ClickHouse cuts each image
  out of the line, stores it once by hash in `claude.images`, and keeps the
  rest in `claude.lines_store`. Reading `claude.lines` gives the same rows,
  byte for byte, as before.
- An older binary fails its first transcript insert with `ACCESS_DENIED` and
  stops; `t3-provision-users` installs v0.80 from master.
- `claude-sessions schema` lists `lines` (view), `lines_store` and `images`.

Design: ADR-0063, `docs/architecture/claude-session-store.md`.

### v0.70: Pi and Codex in the session store; claude-usage counts Pi

- Pi and Codex sessions are stored in `claude.pi_lines`, `pi_blocks`,
  `pi_sessions` and `claude.codex_lines`, `codex_blocks`, `codex_sessions`.
  The view `claude.all_sessions` has a `harness` column (claude, pi or codex).
  The Claude tables and their queries are unchanged. `claude-sessions ingest`
  prints `pi_lines=` and `codex_lines=` after `home_lines=`.
- `claude-sessions restore` brings back `~/.pi/agent` as well as `~/.claude`
  and `~/.codex`.
- `claude-usage` reads `~/.pi/agent/sessions` too and shows one block per
  user and harness, with the cost Pi recorded for each reply.
- Pi subagent runs and forks count toward the parent user's tokens and cost,
  not as sessions. Claude subagent transcripts are still not counted.
- `--json` gained a harness level: `Users.<user>.<claude|pi>`.

Design: ADR-0051, `docs/architecture/claude-session-store.md`.

### v0.69 — pages: saved state per public link

`homelab pages publish <dir>/ --state` lets each public link of the Bundle
keep up to 4096 bytes of UTF-8 text that the page saves through the pages
shell (`pages:state`): the same value on every device of whoever holds the
link. Directories only. Publishing again without `--state` turns it off, and
the page gets `ok: false`; the value stays and comes back with the next
`--state` publish. Unpublishing the Bundle, or revoking the link, deletes it.

`homelab pages state <page URL | name | public link> [--shared]` prints the
saved value (nothing when none is saved; one `<link>\t<value>` line per link
when the Bundle has several), and `--clear` deletes it. Only your own Space
and `shared/` are reachable, as for the other pages verbs. Details:
`stacks/pages-publish/README.md`, "Saved state", and ADR-0042.

### v0.66 — pages: owner secret

`homelab pages publish <dir>/ --owner-secret <file>` stores the file's text
(UTF-8, not empty, at most 16 KiB; checked before sending) with the Bundle.
On the Bundle's public link the pages shell gives it only to the account that
published it, signed in, through the `pages:owner` message; everyone else gets
`ok: false`. Directories only: the CLI refuses the flag for a `.md` or `.html`
file. Publishing the Bundle again without the flag removes the secret. Details:
`stacks/pages-publish/README.md`, "Owner secret", and ADR-0042.

### v0.39 — pages: expiry, unpublish, plan warnings

`homelab pages publish` and `pages share` take `--expires 30d|90d|never`
(pages and links from 2026-11-12 on expire after 90 days by default) and print
`expires: <date>`; `publish` prints the renderer's warnings on stderr, such as a
plan over its 600-word prose budget. `homelab pages unpublish <page URL | name>
[--shared]` deletes a page or Bundle with its public links.

### v0.38 verbs — pages: HTML, Bundles and public links

`homelab pages publish` takes `<doc.md | page.html | dir/>` since v0.38.0. A
markdown doc goes to `/publish` as before. One HTML file, or every file under
a directory (dotfiles skipped, binary files sent as base64), goes to
pages-publish `/publish-bundle` with the user's own `PAGES_API_KEY`; the file
or directory name is the page's identity, so publishing it again updates the
same page. The CLI checks the limits (25 MiB per file, 150 MiB per publish, 2000
files) before sending. `--public` also creates a public link and prints it as
`public: <url>`. `homelab pages share <page>` and `homelab pages unshare
<page | public link>` create and revoke links
(`https://pages.viktorbarzin.me/p/<random>/`). Pages run sandboxed (ADR-0042);
`stacks/pages-publish/README.md` has what a page can and cannot do.
