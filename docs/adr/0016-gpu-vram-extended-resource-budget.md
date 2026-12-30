# GPU VRAM protection via a scheduler extended-resource budget + a runtime watchdog (HAMi/MPS rejected)

The single Tesla T4 (16 GB, ~15360 MiB usable) on `k8s-node1` is **time-sliced**
(`nvidia.com/gpu` advertised ×100, `migStrategy: none`) and shared by ~9 tenants
(immich-ml, immich-worker, frigate, llama-swap, stremio, tts,
ebook2audiobook, ytdlp, android-emulator; portal-stt decommissioned 2026-07-21
— its slot went to the stremio NVENC transcode server, infra#80). Time-slicing grants a *scheduling
turn, not memory* — the scheduler is blind to VRAM, so the tenants can
collectively overallocate the card. On 2026-06-02 immich-ml's unbounded
onnxruntime OCR arena grew from ~2 GB to **10.7 GB**, starved llama-swap's
qwen3-8b, and silently broke recruiter-responder triage for ~5 h
(`docs/post-mortems/2026-06-02-immich-ml-ttl-gpu-oom-recruiter.md`). The
post-mortem's #1 follow-up — alert/guard on GPU VRAM — was never built.

## Context

- **MIG is impossible.** The T4 is Turing; hardware memory partitioning (MIG)
  only exists on Ampere+. So per-tenant *hardware* isolation is off the table.
- **The card is busy but not steadily oversubscribed.** Measured steady residents
  (2026-06-17, `gpu_pod_memory_used_bytes`): immich-ml ~2.1 GiB, frigate ~1.9 GiB,
  llama-swap ~4.35 GiB peak (one model at a time — it already swaps), immich-server
  ~1.2 GiB, portal-stt ~1.5 GiB, android-emulator ~0.15 GiB → ~11 GiB used, ~4 GiB
  free. **The failure mode is a single tenant's runtime runaway, not a
  scheduling-time pile-on.**
- **Prior art already exists (soft):** a `gpu-workload` PriorityClass (1,200,000)
  is auto-stamped on every GPU pod by the Kyverno `inject-gpu-workload-priority`
  policy (tts excluded → `tier-2-gpu`, evicted first); tts runs behind a
  free-VRAM demand-gate (`stacks/tts`, scales 0↔1 on `sum(gpu_pod_memory_used_bytes)`
  vs a floor); immich-ml is soft-bounded by `MACHINE_LEARNING_MODEL_TTL=600`. What
  was missing is anything that bounds a tenant's VRAM *during active use*.

### Alternatives considered and rejected

- **NVIDIA MPS** (device-plugin `sharing.mps`, hard `CUDA_MPS_PINNED_DEVICE_MEM_LIMIT`):
  caps are **uniform** — slice = `total ÷ replicas`, tenants get integer multiples.
  Nine heterogeneous tenants spanning 0.15→6 GB do not fit uniform slices without
  large rounding waste on a card that has none to spare. Rejected.
- **HAMi vGPU** (per-container `nvidia.com/gpumem` MiB caps, libvgpu CUDA hook):
  the *correct* hard-cap primitive and T4-supported, but it **replaces the
  operator's device plugin** (the operator owns/reconciles it), enforces via an
  `LD_PRELOAD` CUDA hook that is **unproven for our NVENC transcode path**
  (open codec bug), **cannot cap the android-emulator** (QEMU bypasses the CUDA
  hook — KubeVirt/Kata explicitly unsupported), carries a **restart-triggered
  false-OOM bug** (#1181) directly in our blast radius (kured reboots node1
  regularly), and its reservation-based scheduling would **supersede the working
  demand-gate** and **strand the ~4 GB of steady headroom**. Too much risk and
  behavioral change for the single proven failure mode. Rejected for now; this
  ADR is the record of *why*, so a future "let's just use HAMi" re-opens with the
  trade-offs already on the table.

## Decision

Make the scheduler VRAM-aware and add runtime teeth — entirely with repo-native
pieces, **no device-plugin/driver change, time-slicing untouched**:

1. **Budget (schedule-time).** Advertise a custom node-level **extended resource
   `viktorbarzin.me/gpumem`** on the GPU node (= ~14000 MiB; ~15.4 GB physical
   minus ~1.4 GB driver/CUDA-context/exporter slack), via a reconcile Job +
   CronJob that `kubectl patch node --subresource=status` (dynamic over
   `nvidia.com/gpu.present=true` nodes; re-asserts after node re-register).
   Every GPU tenant declares `resources.limits."viktorbarzin.me/gpumem"` (live
   2026-07-21: immich-worker 3000, llama-swap 5000, frigate 2300, immich-ml 1800,
   stremio 1500 = 13600 ≤ 14000 advertised — stremio took the 1500 slot freed by
   decommissioning portal-stt, so no node-budget bump was needed; infra#80). Extended
   resources are **non-overcommittable** (request==limit,
   integer), so the scheduler refuses to co-schedule past the card → overflow
   `Pending`. On-demand batch tenants (tts/ebook2audiobook/ytdlp) keep the
   free-VRAM demand-gate and fill the real slack rather than holding a reserved seat.
2. **Watchdog (runtime).** A `gpu-vram-watchdog` CronJob (every minute, nvidia ns)
   reads per-pod `gpu_pod_memory_used_bytes` (the host-PID exporter) and each GPU
   pod's *declared* `gpumem`, and **only when actual free VRAM < floor (~1536 MiB)**
   recycles the biggest **over-budget** offender (used > declared). Contract
   enforcement, not priority (immich-ml and llama-swap share `gpu-workload`, so
   priority can't distinguish them). Acting only under pressure lets a tenant burst
   into genuine slack; the recycle clears its arena (exactly what the TTL=600
   Recreate does for immich-ml when idle). This is what would have caught 2026-06-02.
3. **Alerting** (the never-built follow-up): GPU free-VRAM below floor, GPU pod
   `Pending` on `gpumem`, and pod-over-budget → the `#alerts` digest.

This is **soft enforcement**: the scheduler reserves on paper and the watchdog
corrects at runtime with a detection lag (seconds–minute), so a brief physical
overshoot is possible before a recycle. Accepted, given the failure mode is a
slow arena drift, not an instantaneous spike, and the alternative (HAMi) carries
disproportionate risk for this hardware.

## Consequences
- **A first-party service putting onnxruntime on CUDA must pass
  `{"arena_extend_strategy": "kSameAsRequested"}` in the provider options**, not
  the bare `providers=[provider]` string. The CUDA BFC arena defaults to
  `kNextPowerOfTwo`, so it doubles whenever inference asks for more than it
  holds and never returns the memory. On 2026-09-02 that put claude-memory at
  7,314 MiB against a 5,000 MiB seat — a step of exactly +4,096 followed by a
  flat line, which is the signature: a power-of-two step is the arena, and a
  flat line is not a leak. Pinning `kSameAsRequested` took it to 2,466 MiB.
  Both upstream ONNX tenants already do this — immich at
  `/usr/src/immich_ml/sessions/ort.py:130`, frigate at
  `/opt/frigate/frigate/util/model.py:310` — so the gap was only ever in our own
  code. Deliberately no `gpu_mem_limit`: a hard cap turns an over-large batch
  into an inference failure, which is worse than a large arena, and the seat
  plus the watchdog are what bound a tenant. `GPUTenantOverSeatSustained`
  (infra#85) is the guardrail that now catches the next one.


- **The 2026-06-02 class is bounded** without touching the pinned driver, the GPU
  operator, or time-slicing. immich-ml can no longer silently grow into
  llama-swap's VRAM: it either schedules within its budget or, on a true runaway
  under pressure, gets recycled (its heavy library job is the intended loser).
- **The card has a seating chart now.** Sum of declared budgets ≤ ~14 GB, so a new
  always-on GPU tenant requires re-budgeting; an over-budget on-demand tenant sits
  `Pending`. This is the intended, legible back-pressure.
- **Small/on-demand tenants (android-emulator, ytdlp, tts, ebook2audiobook) were
  NOT budgeted in v1** — they filled *actual* slack rather than holding a scheduler
  seat (tts via its existing free-VRAM demand-gate), covered by the ~1.4 GiB
  physical reserve plus budget headroom.
- **Superseded 2026-09-04 (bead code-0twf): declaring a budget is now mandatory,
  and the exemptions are explicit.** The Kyverno `require-gpumem-declaration`
  policy moved from Audit to **Enforce**, so a pod requesting `nvidia.com/gpu` in
  a non-excluded namespace and declaring no `gpumem` is rejected at admission.
  android-emulator (300), f1-stream (500) and claude-memory (5000) had already
  taken seats; tts/chatterbox-tts (5200) and the three ebook2audiobook
  deployments (400 each) were seated in the same change. Four namespaces are
  excluded rather than seated, each holding a deliberately seatless tenant:
  `nvidia` (gpu-pod-exporter, a DaemonSet that reads NVML and holds no VRAM),
  `llama-cpp` (llama-swap, the opportunistic tenant this ADR describes),
  `stremio` and `ytdlp` (both measured at zero VRAM). The exclude list and its
  reasons live in `local.gpumem_excluded_namespaces`,
  `stacks/kyverno/modules/kyverno/resource-governance.tf`.
- **The rule was inert from 2026-08-31 until 2026-09-04, and the flip to Enforce
  is what exposed it.** Its `pattern` nested the requirement inside two
  CONDITIONAL anchors, `(resources)` then `(limits)`. A conditional anchor treats
  a sub-pattern that does not match as a SKIP, so a GPU container missing
  `gpumem` made the inner map fail, `(limits)` call itself unmatched and skip,
  and `(resources)` skip in turn: the rule passed everything, in Audit and in
  Enforce alike. Verified live on the day of the flip, by server-dry-running the
  real frigate pod with its `gpumem` stripped and watching it be admitted. Both
  anchors are now EXISTENCE anchors, `=(resources)` and `=(limits)`, which mean
  "if this key is present its value must match" and let the failure propagate.
  Measured with kyverno-cli 1.18.2 over every live pod in the cluster: 6 pass
  (the six seated tenants), 0 fail, 368 skip. **A validate `pattern` that reports
  nothing is not evidence that nothing violates it** — check it against a
  deliberately-violating resource before believing a clean result.
- **The seating chart as of 2026-09-04** (running tenants, node advertises
  14000 MiB): claude-memory 5000, frigate 2800, immich-ml 2500, immich-worker
  1500, f1-stream 500, android-emulator 300 = **12600**, leaving 1400
  unallocated. tts and ebook2audiobook hold seats but sit at `replicas=0`, so
  they reserve nothing today. Chatterbox's 5200 does not fit against that 1400,
  which is deliberate and recorded next to the seat: its scheduling has been off
  since 2026-08-16, and turning it back on means re-budgeting the card first.
- **New RBAC:** the reconcile SA patches `nodes/status`; the watchdog SA lists pods
  cluster-wide and deletes pods in GPU tenant namespaces. Far less privileged than
  existing cluster-admin tooling (woodpecker-agent).
- **Apply order matters:** advertise `gpumem` (nvidia stack) **before** the
  consumer stacks declare it, or a pod requesting an unadvertised extended
  resource is unschedulable. The reconcile runs as a Job (immediate) for this.
- **Fully reversible:** delete the CronJobs/Job + the `gpumem` stanzas, and
  `kubectl patch node --subresource=status` to remove the capacity key. Nothing
  structural; no driver/operator state to unwind.
- The `gpumem` numbers are first estimates; tune from `gpu_pod_memory_used_bytes`.

## Amendment, 2026-09-26

The advertised budget on the GPU node went from 14000 to 14200 MiB so
f1-stream could declare 2048 MiB (was 1200): a 4K HDR replay ladder measured
1707 MiB and the watchdog recycled the pod during a contention event. The
declared total on node1 is now 14148 of 14200, which leaves less unallocated
room above the watchdog's 1536 MiB free floor than before.

## Amendment, 2026-10-10

android-emulator no longer requests a GPU and gives up its 300 MiB seat. It
renders on the CPU (SwiftShader) after `-gpu host` turned out to send only
Vulkan to the T4 and was the mode that segfaulted; details in the ADR-0001
amendment of the same date. Before this change the declared total on node1
was 14,948 of 15,000 MiB.

## Amendment, 2026-10-12

android-emulator requests the GPU again, now rendering GLES and Vulkan on the
T4 headless (ADR-0001 amendment of the same date). Its seat is 800 MiB, from
a measured 693 MiB peak over 10 minutes of Chrome scrolling. The declared
total on node1 is 13,950 of 15,000 MiB.

## Amendment (2026-11-30): one tenant ranks above the rest

Viktor said tv is high priority on the GPU when the tv Transcoder's channel
ladder slots went from 2 to 4. Its seat went from 1850 to 2400 MiB, and
claude-memory's from 2500 to 1600 (49-day peak 1,448 MiB at 1-minute
resolution) so a Transcoder rollout's surge pod still fits once the Android
emulator sleeps: 13,100 of 15,000 declared with the emulator awake.

- A PriorityClass `gpu-workload-first` (1,300,000) sits above `gpu-workload`.
  Only the tv Transcoder sets it; `inject-gpu-workload-priority` skips a pod
  that does. On a short budget the scheduler evicts a lower-priority GPU pod
  to seat it.
- The Android emulator leaves the GPU priority injection, as tts did, and
  runs at `tier-1-cluster` (800,000). It is the first GPU pod evicted on a
  short budget, ahead of frigate, immich and claude-memory.


## Amendment (2026-12-30): NFD advertises the budget

The reconcile Job and the hourly `gpumem-reconcile` CronJob are gone. A
NodeFeatureRule, `gpumem-budget` in `stacks/nvidia`, now advertises
`viktorbarzin.me/gpumem` on any node with a Tesla T4 (PCI 10de:1eb8), and the
Node Feature Discovery master that the GPU operator runs writes it to node
status.

- **Why the CronJob went.** In 180 days of 1-minute samples the capacity was
  never missing or 0, across 6 NotReady periods of k8s-node1, so the hourly
  patch never had work to do. The kubelet keeps a foreign extended resource
  across restarts. It loses it in two cases only: a deleted and re-registered
  Node object, and a kubelet whose device-manager checkpoint is gone (it then
  zeroes every extended resource). Both happen on a node rebuild.
- **Why NFD.** It already runs on every node and owns node labels, taints and
  extended resources from declared rules. It re-applies the rule when the
  node's NodeFeature object changes, which a new nfd-worker pod on a rebuilt
  node does within a minute, when the rule changes, and on its 1-hour resync.
  It also records the resource in `nfd.node.kubernetes.io/extended-resources`
  and removes it when no node matches the rule any more.
- **Scope.** The rule matches the T4 by PCI ID, because 15,000 MiB is sized
  for that card. A different card advertises no seats until it is budgeted,
  and its gpumem tenants stay Pending.
- `stacks/nvidia/verify.sh` checks that the node advertises 15k and that NFD
  owns it.
