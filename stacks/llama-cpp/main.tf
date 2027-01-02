locals {
  namespace = "llama-cpp"
  labels    = { app = "llama-cpp" }

  # llama-swap fronts per-model llama.cpp instances. The :cuda image
  # ships a recent llama-server inside, which is what gets spawned per
  # model. One Service, one /v1 endpoint, model selected by the
  # OpenAI `model` field. mostlygeek/llama-swap is production-grade
  # (3.9k★, v211, May 2026).
  # PINNED tag@digest. v250-cuda-b10524 is the 2026-08-20 :cuda rebuild
  # (llama.cpp b10524) that was pinned digest-only on 2026-08-21; the tag was
  # added 2026-10-12 with the same digest, so Renovate can now see the pin.
  # Terraform owns this field (no ignore_changes on the image), because
  # nothing else could select a build: imagePullPolicy is Kyverno-owned, and
  # :cuda + a node-cached layer had this pod serving llama.cpp b9879 from
  # 2026-07-06 for six weeks of rollouts.
  #
  # Pinning an inference ENGINE is the safer default regardless of this probe.
  # Qwen3.8's Gated DeltaNet CUDA path was only correct from ~b10450 and a
  # wrong build fails by emitting GARBAGE TOKENS rather than erroring
  # (llama.cpp discussion #27164) — so an engine that changes under us presents
  # as a model/quant quality regression, which is expensive to diagnose and
  # reaches real consumers (paperless-ngx's native AI).
  # A digest also makes IfNotPresent safe.
  #
  # Upgrades: Renovate proposes newer vNNN-cuda-bNNNNN tags (a packageRule in
  # renovate.json5 reads the llama-swap release as major and the llama.cpp
  # build as minor). After a bump, check generation output on each model.
  llamaswap_image = "ghcr.io/mostlygeek/llama-swap:v280-cuda-b13043@sha256:b9c720d12d5d43858c4c268cd7d52937cb2641ce8fa0ed254db4915d4caca247"

  # Model set: one text-only LLM (qwen3-8b), for paperless-ngx's native AI
  # (paperless-ai until 2026-10-12, now scaled to 0). Since 2026-10-11
  # every other caller (tripit, nextcloud-todos, and fire-planner until it
  # retired on 2026-11-26)
  # uses claude-agent-service instead, so the qwen3vl-8b vision model that only
  # tripit used was removed (qwen3vl-4b had already gone).
  # All Apache-2.0, GGUF Q4_K_M (T4 has no FP8/BF16 — INT4 is the right knob).
  # Image long-edge capped at 1024 px to keep prefill <2s on the T4.
  # 2026-07-16 cleanup/eval (docs/research/2026-07-16-local-llm-sota-and-upgrade.md):
  # dropped unused minicpm-v-4.5. Five text-model upgrade candidates were
  # evaluated ON-CARD across two rounds and ALL REJECTED, so qwen3-8b (33 tok/s,
  # f16 KV) stays as the best text model this hardware supports today:
  #   - q8_0 KV cache: ~40-70x slower generation on Turing (no quantized-KV
  #     fused FA kernel on SM7.5). Reverted.
  #   - qwen3.5-9b: ~0.5 tok/s generation (qwen3_5 arch has no performant CUDA
  #     path on SM7.5 in b9879). Removed.
  #   - gemma-4 12b + e4b: 12b too big; e4b fast+small but weaker enrichment
  #     (mislabeled correspondent) + fenced JSON. Removed.
  #   - granite-4.1-8b + qwen3-4b-2507 (round 2, deep HF survey): granite's dense
  #     arch IS fast on Turing but only TIED qwen3-8b on a 5-doc correspondent
  #     A/B (incl. Bulgarian) while still fencing JSON + carrying a cold-prefill
  #     warmup; qwen3-4b mislabeled correspondent. Neither a clear win. Removed.
  #   Real finding: a clear "sender not recipient" prompt fixes correspondent for
  #   qwen3-8b itself — no migration needed.
  # 2026-08-21 — the interactive qwen38-27b entry was REMOVED again once the
  # hands-on test finished. It could not safely stay once immich-ml was back:
  # resident 9670 MiB leaves ~1000 MiB free, under the ADR-0016 watchdog's
  # 1536 MiB floor, so one click on it in the web UI would have had llama-swap
  # recycled — possibly mid-job for paperless-ngx. To use it again, re-add the
  # entry AND scale immich-ml to 0 for the session; the numbers are below.
  # 2026-08-21, round 3 — Qwen3.8-27B (dense 27B, the same Gated DeltaNet hybrid
  # family as the rejected qwen3.5-9b) tested on-card at UD-IQ1_S and UD-Q2_K_XL
  # under llama.cpp b10524, then REMOVED. It genuinely runs now — Q2_K_XL gave
  # 8.2 tok/s decode / 113 tok/s prefill with coherent, accurate output, where
  # the same architecture managed 0.5 tok/s on b9879 — but 8 tok/s against
  # qwen3-8b's 33, needing 9670 MiB (immich-ml must scale to 0 for it to fit),
  # is not a trade worth making for triage and enrichment work. The DeltaNet
  # CUDA path is correct on Turing now but still unfused, reaching only ~16% of
  # the card's bandwidth ceiling. Full numbers in
  # docs/research/2026-07-16-local-llm-sota-and-upgrade.md §0.1.
  #
  # Filenames are matched by glob in the download Job (huggingface_hub
  # snapshot_download with allow_patterns). Stable symlinks model.gguf /
  # mmproj.gguf are created after download so llama-swap config can be
  # filename-agnostic.
  # `text_only = true` skips mmproj download + --mmproj flag (text-only LLM).
  # Vision models keep `text_only = false` (default).
  models = {
    # Text-only enrichment model for paperless-ngx's native AI (originally the
    # triage / drafting model for recruiter-responder, now switched off).
    # Q4_K_M, ~4.7GB, 32k native context (capped at 8192 here, see ctx_size;
    # paperless-ngx's PAPERLESS_AI_LLM_CONTEXT_SIZE must match it).
    # Unsloth's GGUF: well-maintained, includes Q4_K_M. Qwen3 is a
    # thinking-capable model; thinking is force-disabled server-side for
    # qwen3-8b via `--reasoning off` in the cmd builder below (2026-07-13 — see
    # that comment). recruiter-responder also sends enable_thinking=false
    # per-request; the server flag makes it the default for all consumers.
    qwen3-8b = {
      hf_repo      = "unsloth/Qwen3-8B-GGUF"
      gguf_pattern = "*Q4_K_M*.gguf"
      # 16384 did not fit on the shared T4 and the model simply stopped
      # loading. Arithmetic on 2026-09-16, with every figure measured live
      # rather than estimated:
      #
      #   T4 physical                        15360 MiB
      #   seated tenants, real resident       7069   (claude-memory 2400,
      #                                              frigate 2571,
      #                                              immich-ml 1964, emulator 134)
      #   gpu-vram-watchdog emergency floor   1536
      #   => left for llama-swap              6755
      #   qwen3-8b @ ctx 16384                6986   -> short by 231
      #
      # Being short by 231 MiB is not a soft failure here. llama-swap holds no
      # gpumem seat by design, so the watchdog reads it as the largest
      # over-budget tenant and recycles it the instant it loads. Observed
      # doing exactly that, one tick after a successful load:
      #   CONTENTION (free 1305MiB below emergency floor 1536MiB):
      #     recycling llama-cpp/llama-swap-... (used=6986MiB, SEATLESS,
      #     largest holder on the card)
      # That is the unwinnable loop recorded on 2026-09-04 (44 recycles in one
      # hour), and no seat can fix it: seats already total 13300 of the 14000
      # advertised, so a 7000 seat for llama-swap would never schedule.
      #
      # 8192 costs nothing measurable. Over the 7 days to 2026-09-16 the
      # largest prompt any consumer sent was 1993 tokens (paperless-ai,
      # recruiter-responder and nextcloud-todos are short-prompt classifiers),
      # so 8192 is still 4x the observed maximum. Resident drops to ~5900 MiB
      # (measured on this card, memory #7049), leaving ~2400 free, comfortably
      # above the floor.
      #
      # Raising it back is one line, but re-do the arithmetic above first with
      # live numbers: the binding constraint is the floor, not the seats, and
      # claude-memory's footprint ratchets ~260 MiB/day between restarts.
      ctx_size       = 8192
      mmproj_pattern = ""
      gpu_layers     = 99
      text_only      = true
    }
  }

  # YAML config rendered into the ConfigMap. llama-swap reads /app/config.yaml.
  # ${PORT} is substituted by llama-swap; ${MODEL_ID} is the model key.
  llama_swap_config = yamlencode({
    healthCheckTimeout = 180 # 60-90s is typical model load on NFS-SSD
    logLevel           = "info"
    logToStdout        = "both"
    startPort          = 5800

    macros = {
      llama_server_base = "/app/llama-server --host 0.0.0.0 --port $${PORT} --jinja -fa -np 1"
    }

    models = {
      for mid, cfg in local.models : mid => {
        cmd = join(" ", concat([
          "/app/llama-server",
          "--host 0.0.0.0",
          "--port $${PORT}",
          "-m /models/${mid}/model.gguf",
          ], cfg.text_only ? [] : [
          "--mmproj /models/${mid}/mmproj.gguf",
          ], [
          "-ngl ${cfg.gpu_layers}",
          "-c ${cfg.ctx_size}",
          "-np 1",
          "--jinja",
          "-fa on",
          ],
          # NB: q8_0 KV-cache quant was tried here 2026-07-16 and REVERTED. On
          # the T4 (Turing SM7.5) it collapsed generation to ~0.58 tok/s
          # (~40-70x slower) for BOTH qwen3-8b and qwen3.5-9b — the fused
          # flash-attn kernel has no quantized-KV path on Turing, so even
          # symmetric q8_0/q8_0 falls back to a crawl (prefill stayed fast at
          # ~143 tok/s; generation was the casualty). KV stays f16.
          # See docs/research/2026-07-16-local-llm-sota-and-upgrade.md.
          # Thinking-capable Qwen text models: force reasoning OFF. Qwen3/Qwen3.5
          # default to thinking under --jinja, returning EMPTY message.content
          # (all output -> reasoning_content) + blowing the token budget:
          # paperless-ai got no JSON, every enrichment failed, ~50x slower.
          # `--reasoning off` is llama.cpp's supported control (deprecates the
          # enable_thinking chat-template kwarg recruiter-responder sends).
          # Scoped to text models via text_only; vision keeps default reasoning.
        cfg.text_only ? ["--reasoning off"] : []))
        ttl           = 600 # unload after 10 min idle
        checkEndpoint = "/health"
      }
    }
  })
}

locals {
  # Restart group of this stack's namespace (ADR-0066); its pods' PriorityClass comes from the same entry.
  rg = local.restart_groups.nice_to_have
}

resource "kubernetes_namespace" "llama_cpp" {
  metadata {
    name = local.namespace
    labels = merge({
      tier              = local.tiers.gpu
      "istio-injection" = "disabled"
    }, local.rg.ns_labels)
  }
  lifecycle {
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# Shared model store. NFS-RWX so the download Job can write while
# the llama-swap Deployment mounts it. Path /srv/nfs-ssd/llamacpp on
# the Proxmox host (SSD-backed for fast model load — Q4_K_M 8B mmaps in
# ~2s vs ~10s on HDD NFS). Page-cache is warmed by the download Job so
# first inference reads from warm cache.
module "nfs_models" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "llama-cpp-models"
  namespace          = kubernetes_namespace.llama_cpp.metadata[0].name
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs-ssd/llamacpp"
  storage            = "30Gi"
  storage_class_name = "nfs-pve"
}

# Download Job. Pulls Q4_K_M GGUF + mmproj for every model in locals.models
# into /models/<id>/, creates stable model.gguf / mmproj.gguf symlinks, then
# warms the page cache. Idempotent — huggingface_hub's snapshot_download skips
# files that already exist with matching size; symlinks are recreated each run.
#
# NO ttl_seconds_after_finished, deliberately (2026-08-15). It used to be 86400,
# which deleted the finished Job after a day — so Terraform found it missing and
# planned to create it again, every day, forever. The Job body was never the
# problem; the TTL was, because a self-deleting resource can't be reconciled.
#
# Letting the finished Job persist costs one completed object in the namespace
# and keeps locals.models honest: it feeds llama-swap's server config too
# (-m /models/<id>/model.gguf), so adding a model there changes this Job's spec,
# Terraform replaces it, and the new model is actually fetched. Deleting the Job
# instead would have left that half-wired — the server would reference a model
# nothing had downloaded.
resource "kubernetes_job_v1" "download_models" {
  metadata {
    name      = "download-models"
    namespace = kubernetes_namespace.llama_cpp.metadata[0].name
    labels    = local.labels
  }
  spec {
    backoff_limit = 2
    template {
      metadata { labels = local.labels }
      spec {
        restart_policy = "OnFailure"

        container {
          name  = "download"
          image = "python:3.15-slim"
          command = ["/bin/bash", "-c", <<-EOT
            set -euo pipefail
            pip install --quiet --no-cache-dir 'huggingface_hub>=0.24'
            python - <<'PY'
            import json, os, glob
            from huggingface_hub import snapshot_download
            models = json.loads(os.environ["MODELS_JSON"])
            for mid, cfg in models.items():
                local_dir = f"/models/{mid}"
                os.makedirs(local_dir, exist_ok=True)
                text_only = cfg.get("text_only", False)
                patterns = [cfg["gguf_pattern"]]
                if not text_only and cfg.get("mmproj_pattern"):
                    patterns.append(cfg["mmproj_pattern"])
                print(f"==> downloading {mid} from {cfg['hf_repo']} -> {local_dir} (text_only={text_only})", flush=True)
                snapshot_download(
                    repo_id=cfg["hf_repo"],
                    local_dir=local_dir,
                    allow_patterns=patterns,
                    token=os.environ.get("HF_TOKEN") or None,
                    # Single-threaded download — multi-worker buffers
                    # multi-GB chunks per worker and OOMs the Job at 2Gi.
                    max_workers=1,
                )
                # Resolve actual filenames and create stable symlinks so
                # llama-swap config is filename-agnostic.
                # Glob by the model's OWN gguf_pattern. This was hardcoded to
                # *Q4_K_M* until 2026-08-21, which worked only because every
                # model happened to be Q4_K_M: any other quant downloaded fine
                # and then failed the symlink step with "no GGUF found".
                ggufs = [p for p in glob.glob(f"{local_dir}/{cfg['gguf_pattern']}") if "mmproj" not in p.lower()]
                if not ggufs:
                    raise SystemExit(f"no GGUF found in {local_dir}")
                gguf_link = f"{local_dir}/model.gguf"
                if os.path.islink(gguf_link) or os.path.exists(gguf_link):
                    os.unlink(gguf_link)
                os.symlink(os.path.basename(ggufs[0]), gguf_link)
                if not text_only:
                    mmprojs = glob.glob(f"{local_dir}/*mmproj*.gguf")
                    if not mmprojs:
                        raise SystemExit(f"no mmproj found in {local_dir}")
                    mmproj_link = f"{local_dir}/mmproj.gguf"
                    if os.path.islink(mmproj_link) or os.path.exists(mmproj_link):
                        os.unlink(mmproj_link)
                    os.symlink(os.path.basename(mmprojs[0]), mmproj_link)
                print(f"==> done {mid}", flush=True)
                for f in sorted(os.listdir(local_dir)):
                    full = os.path.join(local_dir, f)
                    if os.path.isfile(full) and not os.path.islink(full):
                        print(f"   {f} ({os.path.getsize(full):,} bytes)", flush=True)
            print("==> warming page cache", flush=True)
            PY
            # Warm the kernel page cache so first inference reads warm.
            # Wrapped in bash (not the Python heredoc) to keep the cat
            # output out of stdout buffering.
            find /models -type f -name '*.gguf' ! -name 'model.gguf' ! -name 'mmproj.gguf' \
              -exec sh -c 'cat "$1" > /dev/null' _ {} \;
            echo "ALL DONE"
          EOT
          ]
          env {
            name  = "MODELS_JSON"
            value = jsonencode(local.models)
          }
          env {
            name  = "HF_HUB_ENABLE_HF_TRANSFER"
            value = "0"
          }
          # Optional: HF token from Vault (rate-limit avoidance). Sourced
          # from the existing `viktor` Vault path which holds personal
          # creds. Empty string is acceptable (anonymous downloads).
          env {
            name = "HF_TOKEN"
            value_from {
              secret_key_ref {
                name     = "hf-token"
                key      = "token"
                optional = true
              }
            }
          }
          volume_mount {
            name       = "models"
            mount_path = "/models"
          }
          resources {
            requests = { cpu = "100m", memory = "256Mi" }
            # 4Gi covers the worst-case huggingface_hub buffer (single
            # 5GB GGUF chunked over HTTP) plus interpreter overhead.
            # 2Gi was hit by the previous run.
            limits = { memory = "4Gi" }
          }
        }

        volume {
          name = "models"
          persistent_volume_claim {
            claim_name = module.nfs_models.claim_name
          }
        }
      }
    }
  }
  wait_for_completion = false
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations,
    ]
  }
}

resource "kubernetes_config_map" "llama_swap_config" {
  metadata {
    name      = "llama-swap-config"
    namespace = kubernetes_namespace.llama_cpp.metadata[0].name
    labels    = local.labels
  }
  data = {
    "config.yaml" = local.llama_swap_config
  }
}

# Single Deployment running llama-swap. Spawns per-model llama-server
# subprocesses on demand and unloads them after `ttl` seconds idle.
# nvidia.com/gpu=1 buys ONE time-slice (a scheduling turn, NOT the card's
# memory) — the T4 is shared with immich-ml/frigate/immich-worker/stremio.
# VRAM is bounded per-tenant by the gpumem budget + watchdog (ADR-0016), not by
# scaling co-tenants to 0. llama-swap loads ONE model at a time (no `groups` =
# swap mode, ttl=600 unloads idle), so its footprint is the largest single model.
resource "kubernetes_deployment" "llama_swap" {
  metadata {
    name      = "llama-swap"
    namespace = kubernetes_namespace.llama_cpp.metadata[0].name
    labels    = merge(local.labels, { tier = local.tiers.gpu })
  }
  # Don't block apply on rollout — the GPU is shared with immich-ml and
  # the pod stays Pending until the operator scales immich-ml=0 for a
  # benchmark window. Apply is "create the desired state, don't wait
  # for it to be reachable".
  wait_for_rollout = false
  spec {
    # Restored to 1 on 2026-05-29 (was 0 during 2026-05-25 IO-storm recovery —
    # see docs/post-mortems/2026-05-25-immich-anca-elements-io-storm.md). The
    # immediate trigger was fire-planner's examples ingest needing qwen3-8b for
    # bulk Reddit-post extraction; only frigate is currently on the GPU on
    # k8s-node1 so contention is minimal.
    replicas = 1
    strategy { type = "Recreate" }

    selector {
      match_labels = { app = "llama-cpp", component = "llama-swap" }
    }

    template {
      metadata {
        labels = { app = "llama-cpp", component = "llama-swap" }
        annotations = {
          # Bounce the pod whenever the configmap content changes.
          "checksum/config" = sha256(local.llama_swap_config)
        }
      }
      spec {
        priority_class_name = local.rg.gpu_class
        node_selector       = { gpu = "true" }
        toleration {
          key      = "nvidia.com/gpu"
          operator = "Equal"
          value    = "true"
          effect   = "NoSchedule"
        }

        container {
          name  = "llama-swap"
          image = local.llamaswap_image
          # ulimit -c 0: a crashing llama-server (CUDA OOM under VRAM squeeze)
          # dumps a ~536MiB core into the writable layer every few seconds —
          # 2026-07-07 that filled node1 (~148GiB in 50min) and the DiskPressure
          # eviction storm took out the DNS primary. Crash logs go to stdout.
          # imagePullPolicy is deliberately NOT set here: the Kyverno
          # ClusterPolicy `set-image-pull-policy` mutates it at admission
          # (Always for :latest, IfNotPresent otherwise), so a value set here is
          # silently rewritten — the apply reports OK and the Deployment
          # generation never changes. IfNotPresent is correct anyway now that
          # the image is a digest: a digest names exactly one build, so "if not
          # present" can only ever pull the build we asked for.
          command = ["/bin/sh", "-c", "ulimit -c 0 && exec /app/llama-swap -config /app/config.yaml -listen :8080"]
          port {
            container_port = 8080
            name           = "http"
          }
          # llama.cpp's release builds carry only PTX for the T4 (75-virtual in
          # ggml-cuda's CMakeLists), so the driver JIT-compiles about 85 MB of
          # kernels on the first request. In the container's own layer that
          # cache died with every restart and cost about 2 minutes each time.
          # On the models volume (nfs-ssd) it survives; CUDA rebuilds it once
          # per driver version. Upstream will not ship Turing SASS
          # (ggml-org/llama.cpp#29513), so this stays while we run a T4.
          env {
            name  = "CUDA_CACHE_PATH"
            value = "/models/.cuda-cache"
          }
          volume_mount {
            name       = "models"
            mount_path = "/models"
          }
          volume_mount {
            name       = "config"
            mount_path = "/app/config.yaml"
            sub_path   = "config.yaml"
          }
          # llama-swap returns 200 on / once running; per-model readiness
          # is gated by the model's own /health endpoint (configured in
          # the YAML as checkEndpoint).
          readiness_probe {
            http_get {
              path = "/"
              port = 8080
            }
            initial_delay_seconds = 5
            period_seconds        = 10
            failure_threshold     = 6
          }
          liveness_probe {
            http_get {
              path = "/"
              port = 8080
            }
            initial_delay_seconds = 30
            period_seconds        = 30
            # timeout_seconds was unset, so it took Kubernetes' default of 1s,
            # and that killed llama-swap on every cold model load. GET / costs
            # ~15ms once a model is resident but blocks while llama-swap spawns
            # a llama-server child and reads several GB off the models PVC, so
            # each probe failed instantly and 5 x 30s put the pod on a ~150s
            # kill cycle: 50 "cleaning up before exit" lines in 24h, and 9 of
            # 10 extraction requests failing during cold loads. Callers see
            # httpx RemoteProtocolError; pods are REPLACED with RESTARTS 0, so
            # it does not read as a crash loop. Measured 2026-09-10, confirmed
            # again 2026-09-16 when a deliberate load request replaced the pod
            # in 43s.
            #
            # 10s per probe with 10 failures allowed = 300s of grace for a load
            # (a healthy cold reload is ~90s). A genuinely dead process is
            # still caught quickly, because a refused connection fails at once
            # rather than waiting out the timeout.
            #
            # Note what this probe can and cannot do: it does NOT catch the
            # documented wedge where llama-swap accepts /v1/chat/completions
            # and never spawns a child, because a wedged instance still serves
            # GET /. It only catches a dead listener, so it should be patient.
            timeout_seconds   = 10
            failure_threshold = 10
          }
          resources {
            requests = {
              cpu                 = "200m"
              memory              = "2Gi"
              "ephemeral-storage" = "1Gi"
            }
            limits = {
              memory = "12Gi"
              # Blast-radius bound (2026-07-07): runaway writable-layer growth
              # evicts THIS pod at 10Gi instead of tipping the whole node into
              # DiskPressure (models live on the PVC; normal usage is <100Mi).
              "ephemeral-storage" = "10Gi"
              "nvidia.com/gpu"    = "1"
              # NO gpumem seat, deliberately (2026-08-31 — this is the
              # ADR-0016 budget retune the previous comment here deferred).
              # qwen3-8b @16k needs ~6996 MiB when loaded (4.68 GiB Q4_K_M
              # weights + ~2.25 GiB KV) and llama-swap is idle almost all the
              # time, so a reserved 7000 seat would sit unused all day and would
              # not fit alongside the other residents. It cannot be scaled to
              # zero by Sablier either: no ingress, and paperless-ngx reaches the
              # ClusterIP directly, so Traefik middleware never sees the request.
              # So it is an OPPORTUNISTIC tenant — it bursts into real slack,
              # which exists now that immich-ml is budgeted at its fresh
              # footprint instead of its arena plateau. The trade is visibility,
              # not silence: a failed model load raises LlamaSwapModelLoadFailed
              # and feeds the watchdog's CUDA-OOM contention signal, so a
              # starved load recycles whoever is over budget.
            }
          }
        }

        volume {
          name = "models"
          persistent_volume_claim {
            claim_name = module.nfs_models.claim_name
          }
        }
        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map.llama_swap_config.metadata[0].name
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }

  depends_on = [kubernetes_job_v1.download_models]
}

resource "kubernetes_service" "llama_swap" {
  metadata {
    name      = "llama-swap"
    namespace = kubernetes_namespace.llama_cpp.metadata[0].name
    labels    = local.labels
  }
  spec {
    type = "ClusterIP"
    selector = {
      app       = "llama-cpp"
      component = "llama-swap"
    }
    port {
      name        = "http"
      port        = 8080
      target_port = 8080
    }
  }
}
