variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "postgresql_host" { type = string }

locals {
  # Critical: every agent session recalls from it, so after a Cold start it
  # comes up with the core services instead of waiting for the Release. It
  # needs only Postgres (critical) and a GPU. As nice-to-have it was released
  # 55 min after the host power cycle; as user-facing it waited for the whole
  # critical group (2026-12-31 guest restart).
  rg = local.restart_groups.critical
}

resource "kubernetes_namespace" "claude-memory" {
  metadata {
    name = "claude-memory"
    labels = merge({
      tier = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "claude-memory-secrets"
      namespace = "claude-memory"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "claude-memory-secrets"
      }
      dataFrom = [{
        extract = {
          key = "claude-memory"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.claude-memory]
}

# DB credentials from Vault database engine (rotated every 24h)
resource "kubernetes_manifest" "db_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "claude-memory-db-creds"
      namespace = "claude-memory"
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "claude-memory-db-creds"
        template = {
          data = {
            DATABASE_URL = "postgresql://claude_memory:{{ .password }}@${var.postgresql_host}:5432/claude_memory"
            DB_PASSWORD  = "{{ .password }}"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "static-creds/pg-claude-memory"
          property = "password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.claude-memory]
}

# Database init job
resource "kubernetes_job" "db_init" {
  depends_on = [kubernetes_manifest.external_secret]
  metadata {
    name      = "claude-memory-db-init"
    namespace = kubernetes_namespace.claude-memory.metadata[0].name
  }
  spec {
    template {
      metadata {}
      spec {
        container {
          name  = "db-init"
          image = "postgres:19.0-alpine"
          command = [
            "sh", "-c",
            <<-EOT
              set -e
              # The passwords come from the env below (Secret
              # claude-memory-secrets, which ESO copies from Vault
              # secret/claude-memory), so neither the Job spec nor the stack
              # state holds them (ADR-0046).
              # -d postgres: psql defaults database name to username; root user
              # doesn't have a root-named database, so be explicit.
              export PGPASSWORD="$DBAAS_ROOT_PASSWORD"
              psql -h ${var.postgresql_host} -U root -d postgres -tc "SELECT 1 FROM pg_roles WHERE rolname='claude_memory'" | grep -q 1 || \
                psql -h ${var.postgresql_host} -U root -d postgres -c "CREATE ROLE claude_memory WITH LOGIN PASSWORD '$CLAUDE_MEMORY_DB_PASSWORD'"
              psql -h ${var.postgresql_host} -U root -d postgres -tc "SELECT 1 FROM pg_database WHERE datname='claude_memory'" | grep -q 1 || \
                psql -h ${var.postgresql_host} -U root -d postgres -c "CREATE DATABASE claude_memory OWNER claude_memory"
              psql -h ${var.postgresql_host} -U root -d postgres -c "GRANT ALL PRIVILEGES ON DATABASE claude_memory TO claude_memory"
              # pg_prewarm, for warming the HNSW index by hand (infra#86). The
              # autoprewarm background worker that keeps it warm across restarts
              # needs only shared_preload_libraries (set on the CNPG cluster in
              # stacks/dbaas) and not this extension — the extension is what
              # provides the pg_prewarm() function a person or a script calls,
              # e.g. after a restore, or to re-warm pages added since the last
              # buffer dump. Needs superuser, hence -U root.
              psql -h ${var.postgresql_host} -U root -d claude_memory -c "CREATE EXTENSION IF NOT EXISTS pg_prewarm"
              echo "Database init complete"
            EOT
          ]
          env {
            name = "DBAAS_ROOT_PASSWORD"
            value_from {
              secret_key_ref {
                name = "claude-memory-secrets"
                key  = "dbaas_root_password"
              }
            }
          }
          env {
            name = "CLAUDE_MEMORY_DB_PASSWORD"
            value_from {
              secret_key_ref {
                name = "claude-memory-secrets"
                key  = "db_password"
              }
            }
          }
        }
        restart_policy = "Never"
      }
    }
    backoff_limit = 3
  }
  wait_for_completion = true
  timeouts {
    create = "2m"
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno mutates the pod dns_config (ndots) on
    # admission. A Job's pod template is immutable, so Terraform can't update
    # that in place — it would REPLACE the Job and re-run it on every apply.
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,
    ]
  }
}

resource "kubernetes_deployment" "claude-memory" {
  depends_on = [kubernetes_job.db_init]
  metadata {
    name      = "claude-memory"
    namespace = kubernetes_namespace.claude-memory.metadata[0].name
    labels = {
      app  = "claude-memory"
      tier = local.tiers.aux
    }
    annotations = {
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    # 1 replica (trimmed from 2 on 2026-07-12, Viktor — ~680Mi back). The 2nd
    # replica existed to make drains/rotations/deploys zero-downtime; at 1,
    # those events cost a brief recall/store blip for active sessions
    # (accepted). PDB below flipped to max_unavailable=1 accordingly —
    # min_available=1 with a single replica would BLOCK kured node drains.
    replicas = 1

    # Recreate, not the default RollingUpdate (2026-09-01). Once this pod requests a
    # GPU it can only run on k8s-node1, and the pod anti-affinity below forbids two
    # claude-memory pods sharing a node. A rolling update therefore has nowhere to put
    # the new pod while the old one holds node1, and the rollout deadlocks with
    # FailedScheduling ("didn't match pod anti-affinity rules") — observed on the first
    # deploy after the GPU move. Recreate stops the old pod first, which costs the same
    # brief recall/store blip already accepted above for a single replica.
    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = {
        app = "claude-memory"
      }
    }
    template {
      metadata {
        labels = {
          app = "claude-memory"
        }
        annotations = {
          "dependency.kyverno.io/wait-for" = "postgresql.dbaas:5432"
          # Skip descheduler eviction — it bounced this pod every ~5min
          # (LowNodeUtilization). The PDB below keeps drains/Keel/CI safe at
          # 2 replicas; this just stops the needless churn of the MCP backend.
          "descheduler.alpha.kubernetes.io/evict" = "false"
        }
      }
      spec {
        priority_class_name = local.rg.gpu_class
        # GPU-served query embeddings (2026-09-01, docs/plans in claude-memory-mcp:
        # 2026-08-31-gpu-query-embeddings.md). Every recall embeds its query, and on a
        # CPU that cost 0.25-0.9s per call, which put recall p50 at 0.95s, p90 at 4.98s,
        # and pushed 6.5% of recalls past the session hook's 6s deadline — those returned
        # no memories at all. onnxruntime serves the same work on the T4.
        #
        # Requesting nvidia.com/gpu is a hard scheduling constraint, so this pins the pod
        # to k8s-node1, the only GPU node. Accepted deliberately: the template sets the
        # restart group's -gpu class (ADR-0066), here user-facing-gpu, so under node1
        # pressure it preempts the user-facing and lower non-GPU pods that left GPU pods
        # Pending after the 2026-07-18 reboot (code-j3tx) rather than queueing behind them.
        node_selector = { "nvidia.com/gpu.present" = "true" }
        toleration {
          key      = "nvidia.com/gpu"
          operator = "Equal"
          value    = "true"
          effect   = "NoSchedule"
        }
        affinity {
          pod_anti_affinity {
            required_during_scheduling_ignored_during_execution {
              label_selector {
                match_labels = {
                  app = "claude-memory"
                }
              }
              topology_key = "kubernetes.io/hostname"
            }
          }
        }
        container {
          name = "claude-memory"
          # Phase 3 cutover 2026-05-07 — moved off DockerHub to Forgejo as
          # part of the registry consolidation. Old: viktorbarzin/claude-memory-mcp:17
          image = "ghcr.io/viktorbarzin/claude-memory-mcp:latest"

          port {
            container_port = 8000
          }

          env {
            name = "DATABASE_URL"
            value_from {
              secret_key_ref {
                name = "claude-memory-db-creds"
                key  = "DATABASE_URL"
              }
            }
          }
          env {
            name = "API_KEYS"
            value_from {
              secret_key_ref {
                name = "claude-memory-secrets"
                key  = "api_keys"
              }
            }
          }
          env {
            # Who reads whose memories (claude-memory ADR-0008, 2026-12-16). A caller
            # reads own memories, memories shared with them, and memories shared with
            # group:<name> for a group listed here. Members of "admin" read every
            # memory; Viktor chose to include muse and codex. A new user needs no
            # entry: with none they see only their own and what is shared with them.
            # A malformed value yields no groups, so nobody gains access from a typo.
            name = "MEMORY_GROUPS"
            value = jsonencode({
              admin = ["wizard", "muse", "codex"]
            })
          }
          env {
            # Dense (semantic) recall leg — flipped 2026-07-11 after the pgvector
            # operand swap + full embedding backfill (hybrid-recall promotion
            # runbook Phase 5). Read live by embeddings_enabled(); rollback =
            # set to "0" and re-apply (instant lexical-only, schema untouched).
            name  = "MEMORY_EMBEDDINGS_ENABLED"
            value = "1"
          }
          env {
            # Model swap, 2026-09-01: BAAI/bge-large-en-v1.5 -> Qwen/Qwen3-Embedding-0.6B,
            # served by onnxruntime from a graph baked into the image. Native 1024-d, so
            # the halfvec(1024) column and the HNSW index are untouched and the migration
            # is a re-embed rather than a schema change. It is also multilingual, which
            # bge-large is not: 6.1% of the corpus (663 of 10,914, counted in full rather
            # than sampled) carries Cyrillic the English-only model cannot represent, and
            # 16.5% of the 400 most recent do.
            #
            # CUTOVER DONE 2026-09-01. All 10,892 non-sensitive memories were re-embedded
            # on the T4 in 22.8 min at 8.0/s, coverage verified at 10,892 of 10,892 with
            # memory_embeddings_pending back to 0 and zero sensitive rows embedded
            # (ADR-0003). Rows at both ends of the id range reproduce a fresh Qwen embed
            # at cosine 1.00000.
            #
            # The eval gate passed on the preserved 119-query harness: a paired bootstrap
            # against the stored bge baseline puts EVERY metric's 95% CI across zero in
            # every stratum, i.e. statistical parity on English retrieval, no regression.
            # The swap is justified by latency (21ms on CUDA against 250-900ms for
            # bge-large on CPU) and by multilingual coverage, NOT by English quality --
            # and the multilingual gain remains unmeasured, because that eval set contains
            # no Cyrillic queries.
            #
            # Rolling back the model is this flag, not a vector restore: an in-place
            # re-embed leaves no bge vectors behind, and api/recall.py documents
            # MEMORY_EMBEDDINGS_ENABLED=0 as a true no-op to the lexical path that is
            # correct whatever the column holds.
            name  = "MEMORY_EMBEDDING_BACKEND"
            value = "onnx"
          }
          env {
            # CUDA first, CPU as the fallback within the same process and the same graph.
            # A GPU outage (VRAM pressure, a watchdog recycle, a node1 drain) then keeps
            # dense recall alive on CPU instead of dropping it, and
            # memory_embed_fallbacks_total is the signal that it is happening.
            name  = "MEMORY_ONNX_PROVIDERS"
            value = "CUDAExecutionProvider,CPUExecutionProvider"
          }
          env {
            # Cap torch/OpenMP threads (2026-08-15). The container sees all 8 of
            # its node's cores, so torch defaulted to 8 compute + 8 interop
            # threads — for a batch-of-1 bge-large forward pass that is heavy
            # oversubscription, and the sync overhead dominates. Measured: one
            # long recall burned 12.7 CPU-SECONDS for 2.7s of wall time (~4.7
            # cores in parallel) to embed a single ~260-token query, work that
            # should cost a fraction of a core-second. It also meant one memory
            # lookup could take ~60% of the node's CPU for two seconds, and the
            # per-turn recall hook fires on every prompt in every session.
            name  = "OMP_NUM_THREADS"
            value = "4"
          }
          env {
            # Same reason as OMP_NUM_THREADS — MKL keeps its own pool, and
            # leaving it unset lets it re-expand to the node's core count.
            name  = "MKL_NUM_THREADS"
            value = "4"
          }

          startup_probe {
            http_get {
              path = "/metrics"
              port = 8000
            }
            # 10-minute budget (300 x 2s), on the liveness handler. Since 2026-09-01
            # the model ships inside the image as an ONNX graph, so a fresh pod no
            # longer downloads ~1.3GB from HuggingFace before binding :8000 (the
            # cause of the 2026-08-14 crash loop at the old 60s budget). What needs
            # the headroom is the startup warm-up: lifespan runs one embed before
            # serving, and initialising the CUDA context on a contended T4 is not
            # instant. The old 5 minutes killed the pod at 299-336 s on the
            # 2026-12-26 and 2026-12-30 cold starts (first log line at 3m53s, warm
            # start 53 s). Generous on purpose, since the cost of the budget being
            # too small is a pod that can never start.
            failure_threshold = 300
            period_seconds    = 2
            timeout_seconds   = 10
          }
          # Liveness hits /metrics, not /health (infra#311, 2026-12-19). /health is a
          # bare `return ok` that touches neither the asyncpg pool nor the embedder,
          # so it stayed green while the pod was dark: recalls held all 10 pooled
          # connections while their ONNX/CUDA embed_query (no deadline) never
          # returned, and every store/recall blocked on pool.acquire(). /metrics
          # acquires a pooled connection and runs two count(*), so it fails on
          # exactly that wedge. 4 x 30s with a 10s timeout restarts the pod after
          # about 2 minutes, which outlasts a CNPG switchover (seconds). A longer
          # Postgres outage will restart the pod too; that is harmless, since a pod
          # with no database serves nothing anyway. Readiness stays on /health.
          liveness_probe {
            http_get {
              path = "/metrics"
              port = 8000
            }
            initial_delay_seconds = 5
            period_seconds        = 30
            timeout_seconds       = 10
            failure_threshold     = 4
          }
          readiness_probe {
            http_get {
              path = "/health"
              port = 8000
            }
            initial_delay_seconds = 3
            period_seconds        = 10
          }

          resources {
            # Dense-leg sizing (2026-07-11): the local bge-large embedder holds
            # ~1.8Gi resident once the first embed loads it (lazy import; the
            # old 128Mi limit OOM-killed the import). Burstable on purpose —
            # baseline API is ~150Mi; only embed-serving pods grow to the model
            # ceiling. Tier-3/4 burstable precedent.
            #
            # CPU request 10m -> 1000m (2026-08-15). Every recall runs a
            # bge-large forward pass on the CPU, and that pass was measured at
            # 1259-2890m while the pod asked for 10m. Since CFS shares are
            # proportional to the request, on a busy node it got ~1/100th of a
            # core for the one thing it does, which is where the tail came from:
            # of 58 recalls, only 41% finished under 1s, the mean was 2.19s and
            # two took over 10s. Latency tracked context length exactly (5 chars
            # 0.245s, 44 chars 0.373s, 1047 chars 1.874s) — the per-turn recall
            # hook sends the whole user prompt, so the slow case is the normal
            # case. 1000m is the low end of a measured burst, not a ceiling:
            # there are no CPU limits cluster-wide, so it still bursts to ~2.9
            # cores when the node is free, and an unused CPU request costs
            # nothing but scheduling headroom (k8s-node5 sits at 49% of CPU
            # requests; memory, at 87%, is that node's real constraint).
            #
            # NOT changed here, but noted: the memory request (512Mi) is below
            # actual residency (751Mi idle, ~1.8Gi with the model warm), so the
            # scheduler under-counts this pod. Raising it eats into the N-1
            # memory headroom that ClusterCannotTolerateNonGpuNodeLoss watches,
            # so it wants doing deliberately rather than as a side effect.
            requests = {
              memory = "512Mi"
              cpu    = "1000m"
            }
            limits = {
              # 2560Mi -> 6Gi with the ONNX backend (2026-09-01), in two steps. 3Gi was
              # sized for the int8 graph (~600 MiB); int8 was then rejected on vector
              # fidelity and fp16 could not be produced, so the image carries the fp32
              # graph at ~2.4 GiB of weights. onnxruntime reads external tensor data into
              # host memory before handing it to a device, so 3Gi OOM-killed the process
              # (exit 137) the first time an embed loaded the model — on the CPU provider
              # in a verification run, which is the same load path the GPU takes.
              #
              # 4Gi is the CEILING the tier-4-aux LimitRange allows per container. 6Gi was
              # tried first and made every pod unschedulable ("maximum memory usage per
              # Container is 4Gi, but limit is 6Gi") — the service was down until it came
              # back to 4Gi. Raising the ceiling means a namespace-scoped LimitRange
              # override, not a bigger number here. The limit does not affect scheduling
              # (only the request does, unchanged at 512Mi).
              memory = "4Gi"

              # ONE time-slice of the T4 (the operator advertises 100), plus the VRAM
              # contract the scheduler counts and the gpu-vram-watchdog enforces.
              #
              # 1200 -> 3200 MiB (2026-09-01), following the precision the graph ended up
              # at. int8 (~600 MiB) was rejected because it produced vectors scoring
              # cosine 0.16-0.37 against the reference model. fp16 (~1.2 GiB) could not be
              # produced at all: onnxconverter_common cannot serialise a graph this size
              # with shape inference on, and emits a type-inconsistent graph with it off.
              # So the image carries the fp32 graph the fidelity gate accepted at cosine
              # 1.00000, at ~2.4 GiB of weights. 3200 = ~2400 weights + ~300 CUDA context
              # + arena and margin.
              #
              # 3200 -> 4000 -> 5000, each step from a measurement (2026-09-01).
              #
              # A single model load reads 3,260 MiB, which is what 4000 was sized for. But
              # onnxruntime's CUDA arena GROWS under sustained use: during the 14/s
              # re-embed backfill the pod reached 4,236 MiB and the watchdog logged
              # "over budget (used=4236MiB > 4000MiB) but nothing is blocked". That is the
              # same arena-growth pattern ADR-0016 documents for immich-ml, so a
              # declaration taken from one load is structurally too low. 5000 covers the
              # observed sustained peak with margin.
              #
              # Two sampling notes for whoever re-tunes this. The pod reads ~100 MiB, the
              # CUDA context alone, until the model actually loads — sample after the
              # first embed, never before. And the backfill is the heaviest load this
              # workload ever sees (thousands of document embeds back to back); steady
              # recall is one query embed per request, so 5000 is deliberately sized for
              # the worst case rather than the common one.
              #
              # Still fits without a capacity change: declared totals are 12,600 of the
              # 14,000 advertised, leaving 1,400 MiB of headroom. (Was written as
              # 11,684/2,316 — stale once other tenants were re-seated. bead code-n3xl.)
              #
              # 2026-09-02: this seat looked badly under-declared for a day. Resident
              # VRAM held 3,218 MiB for eighteen hours, stepped to 7,314 in one hour
              # and stayed flat there for six more without a restart, so the pod sat
              # 2,314 MiB over this budget with only 1,400 MiB of node headroom to
              # raise it into. The cause was not the workload: onnxruntime's CUDA BFC
              # arena defaults to arena_extend_strategy=kNextPowerOfTwo, so it DOUBLES
              # on demand and never gives memory back — +4,096 exactly, and a flat line
              # rather than a climbing one. Fixed in claude-memory-mcp 62271e36 by
              # pinning kSameAsRequested, as immich's ML container already does.
              # Measured after: 2,466 MiB under ten minutes of active recall, growing
              # in tens rather than doubling.
              #
              # 5000 is now generous, deliberately. It is kept because the burst this
              # was sized for (thousands of back-to-back document embeds) has not been
              # re-measured since the arena change, and an under-seated tenant is worse
              # than an over-seated one — the watchdog recycles offenders. Worth
              # lowering once a re-embed run has been observed under the new strategy.
              #
              # 2026-10-11: 5000 -> 2500 with the fp16 graph and per-run arena
              # shrinkage (claude-memory-mcp c47a32f). The arena still kept every
              # peak under kSameAsRequested: recall embeds the whole prompt, and
              # attention memory grows with the square of its length, so one long
              # prompt left the pod at its high-water mark (daily peaks of 3-4.9 GB).
              # Measured on the T4 with fp16 and shrinkage: 1,272 MiB resident after
              # load, after 357 queries and after the five longest eval documents;
              # +144 MiB at 512 tokens, +340 at 1,024 and +820 at 2,048, returned at
              # the end of each request. 2500 covers prompts to roughly 2,000-2,500
              # tokens (my sessions' p99 over 7 days was 9,655 characters). A longer
              # prompt peaks above it for the length of one request, which is a
              # transient the watchdog only acts on under contention. fp16 vectors
              # match fp32 at cosine >= 0.99997, so stored embeddings stay valid.
              #
              # 2026-11-30: 2500 -> 1600 so the tv Transcoder can take 2400
              # (Viktor: tv is high priority on the GPU). Measured at 1-minute
              # resolution since the fp16 change: 1,448 MiB peak over 49 days,
              # 1,310 at p99.9 over 30. A prompt long enough to pass 1600 does
              # so for one request, and the watchdog acts on that only when the
              # card has under 1,536 MiB really free.
              "nvidia.com/gpu"         = "1"
              "viktorbarzin.me/gpumem" = "1600"
            }
          }
        }
      }
    }
  }
  lifecycle {
    # DRIFT_WORKAROUND: CI pipeline owns image tag (kubectl set image from Woodpecker/GHA). Reviewed 2026-04-18.
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,
      spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

# PDB restored alongside replicas=2 (2026-06-18). The old reason for removing it
# — a 1-replica minAvailable=1 PDB deadlocks node drains — no longer applies at
# 2 replicas: minAvailable=1 lets one pod be drained/evicted while the other
# serves, so voluntary disruptions never take the MCP backend to zero.
resource "kubernetes_pod_disruption_budget_v1" "claude-memory" {
  metadata {
    name      = "claude-memory"
    namespace = kubernetes_namespace.claude-memory.metadata[0].name
  }
  spec {
    # max_unavailable (not min_available): with 1 replica, min_available=1
    # blocks every voluntary eviction — kured drains would hang on this pod.
    max_unavailable = "1"
    selector {
      match_labels = {
        app = "claude-memory"
      }
    }
  }
}

resource "kubernetes_service" "claude-memory" {
  metadata {
    name      = "claude-memory"
    namespace = kubernetes_namespace.claude-memory.metadata[0].name
    labels = {
      app = "claude-memory"
    }
    annotations = {
      # ADR-0007 observability: recall rate/latency/errors, dense-leg
      # contribution, link redirects/attaches, embed-on-write, store gauges.
      "prometheus.io/scrape" = "true"
      "prometheus.io/path"   = "/metrics"
      "prometheus.io/port"   = "8000"
    }
  }
  spec {
    selector = {
      app = "claude-memory"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 8000
    }
  }
}

module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # MCP server — called by Claude Code (and other tools/agents) via app-layer
  # bearer-token auth; forward-auth would break programmatic clients.
  # auth = "none": MCP server called by Claude Code via bearer-token auth; forward-auth would break programmatic clients.
  auth      = "none"
  dns_type  = "proxied"
  namespace = kubernetes_namespace.claude-memory.metadata[0].name
  name      = "claude-memory"
  # No Turnstile gate: machine-only API (docs/plans/2026-10-16-turnstile-sitewide-design.md).
  turnstile       = false
  tls_secret_name = var.tls_secret_name
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Claude Memory"
    "gethomepage.dev/description"  = "Shared persistent memory for Claude sessions"
    "gethomepage.dev/icon"         = "claude-ai.png"
    "gethomepage.dev/group"        = "Core Platform"
    "gethomepage.dev/pod-selector" = ""
  }
}
