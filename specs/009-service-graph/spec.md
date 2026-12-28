# Feature Specification: Service dependency graph

**Feature Branch**: `wizard/service-graph`

**Created**: 2026-12-27

**Status**: Approved (design settled with Viktor in the grilling session of 2026-12-27; "yes, go build it", with the refresh tied to CI instead of a 5-minute timer). Built and live 2026-12-28; the eval scored 4 with the graph and 6 without, and 4 against 4 after the graph fix, so under **hook.gated** the hook is off (`docs/benchmarks/service-graph-eval/verdict.md`)

**Input**: User description: "Let's design it first. Ideally agents get this for free without having to know about it explicitly." Decision record: ADR-0065. Terms: `GLOSSARY.md`, section "Service dependency graph".

Agents change shared services (pg-cluster, the NFS server, Vault, Authentik) without seeing which Services depend on them. Observed Edges already exist in `homelab edges`, but no agent uses them, and dependencies that are not pod traffic are recorded nowhere. This feature records Declared and Live Edges, merges them with Observed Edges, and puts each Service's Blast radius in front of an agent at the moment it acts, with no step by the agent.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - An agent sees the Blast radius before it changes a Service (Priority: P1)

An agent runs a mutating command against a Service. Before the command runs, the agent's context gets a short note that lists the Service's Dependents.

**Why this priority**: This is the "for free" part. Every other story feeds it or checks it.

**Independent Test**: Feed the hook recorded tool calls with a fixed graph file and compare its output.

**Acceptance Scenarios**:

1. **Given** a graph where immich, forgejo and 21 more Services depend on `dbaas`, **When** an agent runs `kubectl -n dbaas rollout restart statefulset/mysql`, **Then** its context gets one note that names `dbaas`, lists at most 15 Dependents with their edge kinds, says how many more there are, gives the number of second-hop Dependents and the graph's age, and the command runs.
2. **Given** `homelab tf apply immich` or `scripts/tg apply immich`, **When** the hook runs, **Then** the note covers each Service of the namespaces that stack owns.
3. **Given** a read-only command such as `kubectl get pods -n dbaas` or `homelab tf plan immich`, **When** the hook runs, **Then** it adds nothing.
4. **Given** the graph endpoint does not answer, **When** the hook runs, **Then** it uses its last saved copy and says the copy's age. With no saved copy, it adds nothing and the command still runs.
5. **Given** the target Service has no Dependents, **When** the hook runs, **Then** it adds nothing.

### User Story 2 - The alert fixer starts with the neighbours (Priority: P1)

alert-fixer gets each alerting Service's Dependents and dependencies, one hop each, in its first prompt.

**Why this priority**: The fixers run unattended. Knowing upstream first is how they find the cause instead of the symptom.

**Independent Test**: Build a prompt from a recorded alert and a fixed graph and compare it with the expected text.

**Acceptance Scenarios**:

1. **Given** an alert labelled `namespace="immich"` and a graph where immich depends on `dbaas`, `redis` and the NFS server, **When** claude-agent-service builds the alert-fixer prompt, **Then** the prompt lists those dependencies and immich's Dependents, each with its edge kind, and the graph's age.
2. **Given** an alert with no `namespace` label, or a namespace that is not in the graph, **When** the prompt is built, **Then** it has no dependency section and nothing else changes.
3. **Given** the graph endpoint fails, **When** the prompt is built, **Then** the prompt is built without the section and the failure is logged.

### User Story 3 - An agent or Viktor asks for a Blast radius (Priority: P2)

`homelab edges --dependents <service>` prints the Dependents of a Service across all three edge kinds.

**Independent Test**: Run it against the live database.

**Acceptance Scenarios**:

1. **Given** the live graph, **When** Viktor runs `homelab edges --dependents dbaas`, **Then** it prints one row per Dependent with its edge kinds, and `--json` prints the same as JSON.
2. **Given** `--hops 2`, **When** it runs, **Then** it also prints the second-hop Dependents, each with the hop it was reached at.
3. **Given** an agent runs `homelab how "what depends on dbaas"`, **When** the catalogue answers, **Then** it names `homelab edges --dependents`.

### User Story 4 - CI keeps Declared and Live Edges current (Priority: P1)

After every master apply and every nightly drift-detection run, the graph holds the Declared and Live Edges of the stacks that run covered.

**Independent Test**: Run the extractor on a saved plan JSON and a saved cluster read, and compare the edges it writes.

**Acceptance Scenarios**:

1. **Given** a plan JSON with an NFS volume, an ExternalSecret that reads `database/static-creds/pg-immich`, and an ingress with Authentik forward-auth, all in namespace `immich`, **When** the extractor runs, **Then** it records Declared Edges from immich to `nfs:192.168.1.127`, to `vault`, to `dbaas` and to `authentik`, each with the resource address it came from.
2. **Given** the master apply pipeline applied stacks `immich` and `forgejo`, **When** its graph step runs, **Then** it replaces the Declared Edges of those two stacks only, and replaces all Live Edges.
3. **Given** the nightly run, **When** its graph step runs, **Then** it replaces the Declared Edges of every stack it planned and all Live Edges.
4. **Given** a stack whose plan failed in that run, **When** the graph step runs, **Then** that stack keeps its previous Declared Edges.

### User Story 5 - Edge drift shows up as drift (Priority: P2)

A Live Edge with no Declared Edge, or the reverse, appears in the nightly drift report and keeps the drift alert firing until it is fixed.

**Independent Test**: Feed the comparison a Declared set and a Live set that differ by one edge.

**Acceptance Scenarios**:

1. **Given** an ExternalSecret in `immich` that no stack declares, **When** the nightly run compares, **Then** the drift report lists that edge as live-only, with the object that made it.
2. **Given** a Declared Edge with no Live Edge, **When** the run compares, **Then** the report lists it as declared-only, with its resource address.
3. **Given** Edge drift, **When** the run ends, **Then** the drift gauge counts it, so the existing `DriftUnaddressed` path alerts.
4. **Given** an Observed Edge with no Declared or Live Edge, **When** the run compares, **Then** nothing is reported.

### User Story 6 - The hook proves it helps before it is turned on (Priority: P2)

Before the hook is switched on for every user, a blind evaluation shows that the graph helps.

**Independent Test**: The evaluation itself.

**Acceptance Scenarios**:

1. **Given** 20 blast-radius questions drawn from past post-mortems, each with a known answer, **When** a blind agent answers each one with the graph's note and once without, **Then** the results are written down with each question, both answers and the verdict.
2. **Given** the graph answers at least 4 more questions correctly than the run without it, **When** the result is read, **Then** the hook is switched on. Otherwise it stays off and only the CLI and the prompt section ship.

### Edge Cases

- A namespace that holds several apps, such as `monitoring`, is one Service; the graph does not split it.
- A stack that owns no namespace, such as `vault` policies or Cloudflare DNS: `apply` on it adds nothing unless the plan's resources name a Service.
- `p-*` namespaces belong to Cloud and do not go into Declared Edges, which come from this repo's stacks. They may appear as Observed and Live Edges.
- A Dependent reached by several edge kinds is listed once, with every kind.
- A cycle (A depends on B, B on A) does not loop: second-hop counting excludes the target and the direct Dependents.
- An app that gets its database password some other way than an ExternalSecret on `vault-database` has its database dependency only as an Observed Edge. On 2026-12-27 forgejo, freshrss and roundcube (in `mailserver`) all read theirs from `vault-database`.
- A command with several targets, such as `kubectl delete ns a b`: the note covers each target.
- `kubectl drain <node>` and `kubectl cordon <node>`: the targets are the Services with pods on that node at the time.

## Requirements *(mandatory)*

### Functional Requirements

- **service.key**: A Service MUST be named by its namespace, the key Goldmane edges already use, so that all three edge kinds join on one key. A dependency outside the cluster MUST be named `<kind>:<address>`, such as `nfs:192.168.1.127`.
- **edge.kinds**: Every Dependency edge MUST have one kind: `observed`, `declared` or `live`. An edge MUST record its source Service, its target Service, its kind, what it was derived from (the resource address for `declared`, the object `kind/namespace/name` for `live`), and when it was last written.
- **edge.observed-source**: Observed Edges MUST come from the existing Goldmane edge table, unchanged, counting only `allow` flows.
- **edge.observed-window**: The graph MUST list a namespace pair as an Observed Edge only when its last allowed flow is within a configured window (30 days by default). Older pairs are namespaces that stopped talking; on 2026-12-28, 286 names in the graph were namespaces that no longer existed, 274 of them among the 343 Dependents of dbaas.
- **edge.observed-ignore**: The graph MUST drop the Observed Edges whose source is a namespace on a configured list of routers, scrapers and probers (traefik, monitoring, uptime-kuma, verify on 2026-12-27). Their traffic reaches nearly every Service and would make them a Dependent of everything. Their Declared and Live Edges, and Observed Edges to them, still count.
- **declared.from-plan**: Declared Edges MUST come from the plan JSON that CI produces for each stack, without parsing HCL.
- **declared.kinds**: The extractor MUST derive a Declared Edge for each: persistent volume on an NFS server (target `nfs:<server>`), ExternalSecret reading Vault (target `vault`), ExternalSecret reading `database/static-creds/pg-*` (target `dbaas`), and ingress with Authentik forward-auth (target `authentik`).
- **declared.no-cloud**: The extractor MUST NOT record Declared Edges whose source is a `p-*` namespace.
- **live.from-cluster**: Live Edges MUST come from the running cluster's objects of the same four kinds as **declared.kinds**, read in the same CI run.
- **refresh.apply**: After the master apply pipeline applies stacks, it MUST replace the Declared Edges of exactly those stacks and all Live Edges.
- **refresh.nightly**: The nightly drift-detection run MUST replace the Declared Edges of every stack whose plan succeeded and all Live Edges, and MUST keep the previous Declared Edges of a stack whose plan failed.
- **refresh.no-poll**: Nothing MUST refresh Declared or Live Edges outside those two CI runs.
- **refresh.never-blocks-ci**: A failure in the graph step MUST be reported in the run's output and MUST NOT fail the apply or change the drift verdict of a stack.
- **drift.compare**: The nightly run MUST compare Declared and Live Edges by (source, target, kind of derivation) and report each live-only and declared-only edge in the drift report, with its provenance.
- **drift.alert**: Edge drift MUST raise the drift gauge that `DriftUnaddressed` reads, so it alerts on the same terms as Terraform drift.
- **drift.observed-exempt**: Observed Edges MUST never count as Edge drift.
- **graph.ingest**: The edge aggregator MUST accept Declared Edges, Live Edges and stack ownership from CI over an authenticated request, and MUST be the only writer of those tables. A request without the right token MUST be refused with 401 and change nothing.
- **graph.endpoint**: The edge aggregator MUST serve the merged graph as JSON on a host that resolves only inside the homelab, with an `ETag` and a `generated_at` time for Declared and Live Edges, and MUST answer a matching `If-None-Match` with 304.
- **cli.dependents**: `homelab edges --dependents <service>` MUST list each Dependent once with all its edge kinds; `--hops N` (1 to 3, default 1) MUST add Dependents up to that hop, each marked with its hop; `--json` MUST print the same as JSON.
- **hook.triggers**: The hook MUST fire before these commands, and only these: `homelab tf apply|destroy <stack>` and `scripts/tg apply|destroy <stack>`; `kubectl delete`, `kubectl rollout restart`, `kubectl scale`, `kubectl drain`, `kubectl cordon`; `helm install|upgrade|uninstall`; `homelab restart hold|release` and `homelab maintenance start|end`.
- **hook.targets**: The hook MUST map a stack to the namespaces its Terraform creates, as recorded by the extractor; a `kubectl` command to its `-n`/`--namespace` value or the named namespace; and `drain` or `cordon` to the Services with pods on that node.
- **hook.note**: The note MUST name each target, list at most 15 direct Dependents with their edge kinds, give the count of the rest, give the count of second-hop Dependents not already listed, and give the graph's age.
- **hook.inform-only**: The hook MUST never block, deny or ask for confirmation, and MUST let the command run when it fails in any way.
- **hook.cache**: The hook MUST fetch the graph with `If-None-Match` and keep the last good copy in the user's own cache. When the fetch fails or takes longer than 2 s, it MUST use that copy; with no copy, it MUST add nothing.
- **hook.harnesses**: The hook MUST be defined once in the agent-hooks source and rendered for Claude Code and Codex like the existing hooks. Pi is out of scope: its PreToolUse path can only block, not add context.
- **hook.gated**: The hook MUST ship switched off and be switched on only under **eval.threshold**.
- **prompt.neighbours**: claude-agent-service MUST add to the alert-fixer prompt each alerting Service's dependencies and Dependents, one hop each, with their edge kinds and the graph's age, when the alert's `namespace` label names a Service in the graph. issue-responder and post-mortem get the graph through **docs.agents** and the hook: an issue names no Service as a label, and post-mortem has no prompt builder in the service.
- **prompt.fail-open**: When the graph is unreachable or the namespace is absent, the prompt MUST be built without the section, and the failure MUST be logged.
- **docs.how**: `homelab how` MUST have an entry that routes "what depends on X" and "blast radius" to `homelab edges --dependents`.
- **docs.agents**: The alert-fixer, issue-responder and post-mortem agent definitions MUST each name `homelab edges --dependents` for follow-up questions.
- **eval.threshold**: The hook MUST be switched on only after a blind evaluation of 20 blast-radius questions from past post-mortems shows the graph answering at least 4 more questions correctly than the run without it. The questions, answers and verdicts MUST be committed.

### Key Entities

- **Service**: a namespace, or a namespace and its `service-identity`.
- **Dependency edge**: source Service, target Service, kind, provenance, last written time.
- **Stack ownership**: which namespaces each stack's Terraform creates; written by the extractor, read by the hook.
- **Graph snapshot**: every edge plus `generated_at` and an `ETag`, as served by the endpoint and cached by the hook.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **outcome.eval-wins**: In the blind evaluation, the agent with the graph answers at least 4 of 20 blast-radius questions more correctly than the agent without it.
- **outcome.hook-fast**: The hook adds less than 200 ms to a mutating command when the cached copy is current, and never more than 2.2 s.
- **outcome.no-noise**: The hook adds nothing to read-only commands: zero notes across a replay of 200 recorded read-only tool calls.
- **outcome.declared-coverage**: After the first nightly run, every stack that mounts an NFS volume (57 on 2026-12-27) has at least one Declared Edge to `nfs`.
- **outcome.drift-visible**: An ExternalSecret created by hand appears in the next nightly drift report.

## Assumptions

- CI reaches the aggregator inside the cluster and reads its ingest token from Vault with the `ci` role it already has.
- Plan JSON resolves the values the extractor needs (NFS server address, Vault path, ingress middlewares); a value that is unknown until apply is read from the Live side instead and noted.
- The graph is not secret, but it maps the homelab's internals, so the endpoint stays internal-only.
- Second-hop counts use Declared and Live Edges plus Observed Edges, the same as direct Dependents.
