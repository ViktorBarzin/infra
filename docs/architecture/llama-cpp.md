# llama-cpp / llama-swap

## Overview

In-cluster, OpenAI-compatible LLM endpoint. A single
`mostlygeek/llama-swap:cuda` Deployment fronts GGUF models served by
`llama.cpp`'s `llama-server` subprocesses, hot-swapped on demand by
`llama-swap`. One Service, one `/v1` endpoint, model selected by the
request body `model` field.

**Since 2026-10-11 it serves one model, `qwen3-8b`, for one consumer.**
Since 2026-10-12 that consumer is paperless-ngx's native AI
(`PAPERLESS_AI_LLM_BACKEND=openai-like`, tool calling, prompt budget
`PAPERLESS_AI_LLM_CONTEXT_SIZE=2048` so the whole prompt stays under `-c` 8192;
the reasoning is in `stacks/paperless-ngx/main.tf`); paperless-ai, which used it before, was removed on 2026-11-10 (data archived at `/srv/nfs/archive/paperless-ai-2026-11-10/`).
Viktor kept document enrichment local because it reads Emo's
financial and medical documents, and moved every other caller (tripit,
nextcloud-todos, and fire-planner and lesson-harvester until they retired
on 2026-11-26 and 2026-12-22) to claude-agent-service's
no-tools mode. recruiter-responder still points here but has been at 0
replicas since 2026-08-21. The history below describes how the endpoint
grew to its earlier, larger model set.

Initial use case: vision-LLM benchmark on a curated Immich album,
choosing between **Qwen3-VL-8B**, **MiniCPM-V-4.5**, and
**Qwen3-VL-4B** for instagram-poster's candidate-scoring path.
Future consumers (Home Assistant, agentic tooling) can hit the same
endpoint via LiteLLM at the cluster gateway.

First benchmark run (2026-05-10): see
`infra/docs/benchmarks/2026-05-10-vision-llm.md`. Verdict: **qwen3vl-4b**
for the request path (3.55 s p50, 100% parse, decisive top-N
distribution). qwen3vl-8b for caption polish on top picks.

## Why llama.cpp + llama-swap (not Ollama)

Verified across 7+7 research/challenger subagents (2026-05-10):

- **Broader OpenAI-compat surface** — `tool_choice`, `image_url`
  remote URLs, native bearer auth via `--api-key`, `/reranking`,
  Anthropic `/v1/messages` shim.
- **Native observability** — `/metrics`, `/health` returns 503 during
  model load (proper K8s startup-probe semantics), `/slots` per-slot
  tracking. Ollama still has the `/metrics` issue
  [#3144](https://github.com/ollama/ollama/issues/3144) open.
- **Stricter structured output** — native GBNF on `/completion`,
  JSON-schema-to-GBNF converter, optional `LLAMA_LLGUIDANCE=ON`.
- **Vision coverage for our targets** — llama.cpp ≥ b9095 supports
  Qwen3-VL and MiniCPM-V-4.5 natively; Ollama needs the official
  `qwen3-vl` tag (community GGUFs broken — split-mmproj
  [#14575](https://github.com/ollama/ollama/issues/14575)) and the
  `openbmb/minicpm-v4.5` Ollama tag is 8 months stale.

Ollama still wins for Llama-3.2-Vision (`mllama` cross-attention) and
ecosystem polish (Go/JS SDKs, langchain-ollama, n8n nodes, HA built-in)
— the latter is mooted by fronting llama.cpp with **LiteLLM** at the
gateway.

**2026-08-21 — a sharper version of the same reason.** Asked whether we
could just use Ollama to try Qwen3.8-27B, the answer turned out to be a
concrete instance of the staleness pattern above rather than a preference.
Qwen3.8's Gated DeltaNet layers only compute correctly on llama.cpp from
about **b10450**, and an older build fails by emitting fluent-but-wrong
tokens rather than by erroring ([llama.cpp
#27164](https://github.com/ggml-org/llama.cpp/discussions/27164)). Ollama
vendors its own llama.cpp fork, so on a new architecture it is behind
upstream by an amount you cannot read off the model page — and the failure
you would get is a silent quality one that looks like a bad quant. We run
b10524 pinned by digest, which is newer than we would have got, and
llama-swap serves its own web UI, which covers the "just try it by hand"
use case that prompted the question — it was exposed for that trial and
taken down afterwards (see Endpoints). Ollama's ecosystem-polish advantage is unchanged;
it is simply not what was needed here.

## Components

| Component | Resource | Purpose |
|-----------|----------|---------|
| llama-swap Deployment | `kubernetes_deployment.llama_swap` | One pod, one OpenAI-compat endpoint, hot-swaps model subprocesses |
| llama-swap ConfigMap | `kubernetes_config_map.llama_swap_config` | YAML model entries (cmd, ttl, checkEndpoint) |
| llama-swap Service | `kubernetes_service.llama_swap` | ClusterIP `:8080` → `llama-swap.llama-cpp.svc.cluster.local` |
| Models PVC | `module.nfs_models` (NFS-RWX `/srv/nfs-ssd/llamacpp`) | Shared GGUF store, 30Gi |
| Download Job | `kubernetes_job_v1.download_models` | Pulls Q4_K_M GGUF + mmproj per model, creates stable `model.gguf` / `mmproj.gguf` symlinks, warms page cache |

## Storage

NFS-SSD on the Proxmox host (`192.168.1.127:/srv/nfs-ssd/llamacpp`).
Cold model load is ~40s × 3 startups ≈ 2 min in a 25-30 min benchmark
run (<10%). The download Job warms the kernel page cache after pulling
GGUFs so first inference reads from warm cache.

If steady-state cold-load latency becomes a problem, **Path B**: carve
~50Gi from a Proxmox SSD as an LV, attach as a vdisk to k8s-node1,
mount on-host, expose via a static `kubernetes_persistent_volume` with
`local` source + node1 affinity. NVMe-class load times. Out of scope
for the initial deployment.

## GPU allocation

The llama-swap pod requests `nvidia.com/gpu: 1`, but the T4 is
**time-sliced** by the NVIDIA device plugin — several pods on k8s-node1
each hold a `nvidia.com/gpu: 1` slice and run **concurrently**:
`llama-swap`, `immich.immich-machine-learning`, `immich.immich-worker`
(NVENC transcode; ex `immich-server` — worker split 2026-07-12), and `frigate`. Time-slicing shares *compute* but
**not memory** — the 16 GB VRAM is a single unpartitioned pool, so one
greedy tenant can starve all the others.

This is a real failure mode, not theoretical: on 2026-06-02 immich-ml
(running with `MACHINE_LEARNING_MODEL_TTL=0`, so nothing ever unloaded)
let its onnxruntime CUDA arena balloon to 10.7 GB during an OCR-heavy
library job and held it, leaving only ~2 GB free. llama-swap then
couldn't allocate qwen3-8b (~4.5 GB) → `cudaMalloc` OOM → `llama-server`
exited → 502s → recruiter-responder triage failed silently for ~5 h.
Fix: immich `MODEL_TTL=600` so idle models unload and return VRAM. See
`docs/post-mortems/2026-06-02-immich-ml-ttl-gpu-oom-recruiter.md`.

Budget the T4 accordingly: with immich-ml idle (~2 GB CLIP) + frigate
(~2 GB) there is ample room for an 8 B model. For a heavy benchmark you
can still evict immich-ml entirely to guarantee headroom:

```bash
kubectl scale -n immich deploy/immich-machine-learning --replicas=0
# ... benchmark ...
kubectl scale -n immich deploy/immich-machine-learning --replicas=1
```

## Models served

| ID | HF repo | Quant | Ctx | mmproj |
|----|---------|-------|-----|--------|
| `qwen3-8b` | `unsloth/Qwen3-8B-GGUF` | Q4_K_M | 8192 | no (text-only) |

Removed models:

| ID | Removed | Why |
|----|---------|-----|
| `qwen3vl-8b` | 2026-10-11 | Its only consumer, tripit, moved to claude-agent-service (tripit ADR-0067) |
| `qwen3vl-4b` | before 2026-10-11 | Retired from the config earlier; its leftover 3.6 GB on the PVC was deleted 2026-10-11 |
| `qwen38-27b` | 2026-08-21 | Interactive trial only, see below |
| `minicpm-v-4-5` | 2026-07-16 | Unused, "nothing special" in the 2026-05-10 benchmark |

`qwen38-27b` was **interactive-only, and no consumer pointed at it.** It
needed immich-ml scaled to 0 to fit (~9670 MiB resident; with frigate and
immich-ml up, free VRAM lands under the ADR-0016 watchdog floor and the
watchdog recycles llama-swap mid-conversation). It runs at 8.2 tok/s
against qwen3-8b's 33, so it is a curiosity rather than an upgrade — see
the round-3 row in
`docs/research/2026-07-16-local-llm-sota-and-upgrade.md` §0.1. `ttl = 600`
means it unloads 10 minutes after the last message, so a forgotten immich
pause stops mattering on its own.

`qwen3-8b` (text-only) is the suggestion model for paperless-ngx's native
AI (title, tags, correspondent, document type), and was the enrichment model
for `paperless-ai` until 2026-10-12. It was also the Tier-0 triage model for
`recruiter-responder`, which is switched off.

**`qwen3-8b` runs with `--reasoning off`** (2026-07-13). Qwen3 defaults
to thinking under `--jinja`, which returns an *empty* `message.content`
(all output lands in `reasoning_content`), usually exhausts `max_tokens`
mid-thought, and makes every call ~50x slower — paperless-ai's JSON
enrichment failed outright on it. The flag is scoped to `qwen3-8b` in
the `stacks/llama-cpp/main.tf` cmd builder (gated on `text_only`, currently
just `qwen3-8b`); vision models keep default reasoning. Per-request `chat_template_kwargs: {enable_thinking:false}`
is the deprecated equivalent (recruiter-responder still sends it —
harmless). If a future consumer genuinely needs chain-of-thought from
this model, add a separate llama-swap model alias rather than flipping
the shared default.

llama.cpp build pinned via the `llama-swap:cuda` image (ships a
recent llama.cpp ≥ b9095, which includes Qwen3-VL projection fix
[#20899](https://github.com/ggml-org/llama.cpp/issues/20899) and
mtmd Flash-Attention regression fix
[#16962](https://github.com/ggml-org/llama.cpp/issues/16962)).

### Text-model upgrade evaluation (2026-07-16 — all rejected)

qwen3-8b was benchmarked on-card against five candidates across two rounds (the
second from a deep HF-survey workflow); all lost on this **Turing (SM 7.5) T4**,
so qwen3-8b stays (33 tok/s gen, f16 KV, the fastest usable text model this GPU
supports today):

- **q8_0 KV cache** — ~40–70× slower *generation* (Turing has no quantized-KV
  fused flash-attn kernel, so even symmetric q8_0/q8_0 falls off the fast path;
  prefill stayed fine). Do **not** re-enable KV-quant on the T4.
- **qwen3.5-9b** — ~0.5 tok/s generation regardless of KV; the `qwen3_5`
  architecture loads and runs on b9879 but has no performant CUDA path on
  SM 7.5 yet. Revisit if/when upstream optimizes it.
- **gemma-4 12b / e4b** — 12b too big for the contended card (partial CPU
  offload → slow prefill); e4b was faster + ~⅓ the VRAM but weaker on
  paperless-ai enrichment (mislabeled correspondent) and wraps JSON in
  ` ```fences `.
- **granite-4.1-8b + qwen3-4b-2507** (round 2, deep HF survey) — granite's DENSE
  arch IS fast on Turing (35 tok/s) but only **tied** qwen3-8b on a 5-doc
  real-document correspondent A/B (incl. Bulgarian) while still fencing JSON +
  a ~64 s cold-prefill warmup; qwen3-4b mislabeled correspondent. Neither a
  clear win. (Aside confirmed here: paperless-ai's `SYSTEM_PROMPT` already says
  *"correspondent = the sender, never the recipient"* — extraction is already
  correct in prod; no prompt change was needed.)

Method, numbers, and the broader SoTA survey:
`docs/research/2026-07-16-local-llm-sota-and-upgrade.md`.

## Endpoints

- `GET /v1/models` — list configured models
- `POST /v1/chat/completions` — standard OpenAI chat (vision via
  `image_url` content parts, base64 or remote URL)
- `POST /completion` — llama.cpp native completion (preferred for
  GBNF-constrained structured output to avoid 2026 regression magnet
  on `/v1/chat/completions`)
- `GET /metrics` — Prometheus
- `GET /health` — 200 once a model is fully loaded; 503 during load
- `GET /ui/` — llama-swap serves its own web UI here (`/` 302-redirects to
  it). **Not exposed.** It was published at `llm.viktorbarzin.me` behind
  Authentik on 2026-08-21 for the Qwen3.8-27B trial and removed the same day
  once that finished. Two reasons it is not worth leaving up by default: the
  UI can load and *unload* models, so browsing it while a consumer job runs
  can evict that job's model; and llama-swap holds one model at a time, so
  every interactive use competes with paperless-ngx's AI suggestions. To use it
  again, re-add an `ingress_factory` module (`auth = "required"`, service
  `llama-swap`, port 8080) or port-forward the Service.

## Known issues / decisions

- **Cluster-wide GPU contention** — the T4 is time-sliced across
  llama-swap, immich-ml, immich-worker, and frigate; compute is shared
  but the 16 GB VRAM is **not** isolated, so any tenant can OOM the
  others (see "GPU allocation" + the 2026-06-02 post-mortem). No hard
  memory partitioning is wired in (T4 has no MIG; MPS memory limits are
  overkill). Mitigation is keeping each tenant's resident footprint
  bounded — for immich-ml that means `MACHINE_LEARNING_MODEL_TTL > 0`.
- **Filename-agnostic config** — the download Job creates stable
  `model.gguf` / `mmproj.gguf` symlinks per model dir so the
  llama-swap config doesn't need to track exact HF filenames (which
  change between releases).
- **CUDA kernel cache on the models volume** — llama.cpp's release
  builds carry only PTX for the T4 (`75-virtual` in ggml-cuda's
  CMakeLists), so the driver compiles about 85 MB of kernels the first
  time a model runs. `CUDA_CACHE_PATH=/models/.cuda-cache` keeps that
  cache on the NFS-SSD volume. Before 2026-12-26 it lived in the
  container's own layer and was lost at every restart: the first prompt
  after a restart took 127 s. With the cache it takes 0.22 s. CUDA
  rebuilds the cache once after a driver upgrade. Upstream will not ship
  Turing SASS (ggml-org/llama.cpp#29513), so this stays while we run a T4.
- **TF schema** — `llama-cpp` (PG backend on dbaas).

## Why qwen3-8b runs at 8192 and not 16384

Lowered 2026-09-16. At 16384 the model stopped loading: it needs 6986 MiB
resident, and after the seated GPU tenants (7069 MiB) and the watchdog's 1536
MiB emergency floor, only 6755 MiB of the T4's 15360 is available to
llama-swap. Short by 231 MiB.

Being short is not a soft failure. llama-swap holds no `gpumem` seat by design,
so the gpu-vram-watchdog reads it as the largest over-budget tenant and
recycles it the moment it loads, which is the non-converging loop first seen on
2026-09-04. A seat cannot fix it either: seats already total 13300 of the 14000
the node advertises, so a 7000 seat would never schedule.

At 8192 resident is ~5900 MiB, leaving ~2400 above the floor.

The reduction costs nothing measurable. Over the seven days to 2026-09-16 the
largest prompt any consumer sent was **1993 tokens**, so 8192 is still four
times the observed maximum. The consumers at the time (paperless-ai,
recruiter-responder, nextcloud-todos) were short-prompt classifiers; only
paperless-ngx's native AI remains. Note that
llama.cpp clamps an oversized `max_tokens` and returns HTTP 200 rather than
erroring, so a consumer that outgrows the window will truncate silently instead
of failing loudly.

Before raising it again, re-do that arithmetic with live numbers. The binding
constraint is the emergency floor rather than the seats, and claude-memory's
CUDA arena ratchets roughly 260 MiB/day between restarts, so the headroom
shrinks on its own.

## The liveness probe is deliberately patient

`timeout_seconds` is 10 with `failure_threshold` 10, giving a cold model load
300s of grace against a typical ~90s load. It was unset until 2026-09-16, which
meant Kubernetes' 1s default: `GET /` costs ~15ms with a model resident but
blocks while llama-swap spawns a llama-server child and reads several GB off
the models PVC, so the pod was killed on a ~150s cycle during any cold load.
Callers saw `httpx RemoteProtocolError`, and because pods were **replaced**
rather than restarted in place, `RESTARTS` stayed 0 and it did not read as a
crash loop.

Patience costs nothing this probe was detecting. It cannot catch the documented
wedge where llama-swap accepts `/v1/chat/completions` and never spawns a child,
because a wedged instance still answers `GET /`. It only detects a dead
listener, and a refused connection fails immediately rather than waiting out
the timeout.
