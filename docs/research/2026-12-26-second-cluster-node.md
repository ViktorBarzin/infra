# A second physical node for the Sofia server room

**Date:** 2026-12-26. **Status:** research only. Nothing is bought; Viktor decides (zero-spend rule).
**Question:** which machine gives the best value as a second physical server in Sofia, to extend the Kubernetes cluster and maybe run local LLMs; where the price sweet spot is; and how Macs compare as cluster nodes. The Mac mini M6 32GB (£1,499) for iOS/macOS testing is decided and out of scope, except where it changes the AI question.
**Related:** [Mac and LLM host](2026-12-26-mac-test-and-llm-host.md) (Mac and AI-box prices and tok/s, reused here, not redone), [local LLM on the T4](2026-07-16-local-llm-sota-and-upgrade.md), [SSD upgrade](2026-11-12-ssd-upgrade-cost-benefit.md), [multi-site Kubernetes](2026-12-21-multi-site-kubernetes.md), [maintenance window](../architecture/maintenance-window.md).

Shop prices were read on 2026-12-26 and include VAT unless marked. Exchange rate: ECB reference of 2026-12-24, 1 EUR = 0.83718 GBP, so £1 = €1.1945 ([ECB](https://www.ecb.europa.eu/stats/policy_and_exchange_rates/euro_reference_exchange_rates/html/index.en.html)). Bulgaria uses the euro since 2026-01-01 ([BNB](https://www.bnb.bg/AboutUs/AUEurosystem/AUAccessionToTheEuroArea/AUAEFIQuestionsAndAnswers/index.htm)). "Est." marks my estimate; "secondary" marks a price quoted by a third party that I could not load myself.

## Recommendation

| | Machine | Price to Sofia | Why |
|---|---|---|---|
| **Pick** | **Ryzen AI Max+ 395 mini PC, 128GB, 2TB.** Cheapest good copy: **Bosgame M5, €2,994** (pre-order, ships from Germany about 15 Jan). In stock today: **GMKtec EVO-X2, €3,600**. With 2x 10GbE and a PCIe slot: **Minisforum MS-S1 Max, €4,319** | €2,994 to €4,319 | Newest generation, 16 Zen 5 cores, 128GB, 2 NVMe slots, 9 to 12 W idle (€11 to €14 a year). The only box under €4,500 that adds both cluster RAM and a 100B-class LLM (gpt-oss-120b at 51 to 56 tok/s). At €23 to €34 per GB it is cheaper per GB than a new mini PC filled with retail DDR5, because RAM costs 3 to 4 times 2025 prices |
| **Runner-up** | **Used Dell R740xd, 2x Xeon Gold 6252 (48 cores), 256GB**, eBay.de, seller in Poland | **€2,251**, free shipping, inside the EU | Cheapest RAM by far (€8.8/GB), 24 DIMM slots, Intel like the R730. Choose it if the goal is k8s capacity and a Proxmox partner for the R730, not AI. Costs about €115 to €175 a year more in power than the pick (est.), and is a 2019 platform |
| **Avoid** | **NVIDIA GB10 boxes (DGX Spark, ASUS GX10, Lenovo PGX)**, and **a mini PC filled with retail DDR5** | €5,699+; MS-A2 + 128GB €3,659 | GB10: arm64, and this cluster's first-party images are amd64 only; same generation speed as Strix Halo for twice the price. MS-A2 + retail 2x64GB: costs more than a Strix Halo box and has no AI GPU |

**What a second box in the same room does and does not fix.** It adds k8s RAM and CPU, a place for NVMe-backed workloads, and an AI GPU. It does **not** keep the cluster up during R730 maintenance by itself: the control plane, the VLAN 20 gateway (OPNsense VM), NFS, every Proxmox CSI volume and the Tang server that unlocks physical nodes all live on the R730 ([ADR-0053](../adr/0053-planned-maintenance-runs-listed-apps-on-an-island.md), "Considered options"). It does not help a site power cut at all. See [what each adds](#what-a-second-node-adds-to-the-cluster).

**Cheaper alternatives that solve part of it.** If only capacity matters, the R730 itself is the cheapest RAM: a second E5-2699 v4 (US$125 to $250 used, memory #19655) unlocks the 12 B-side slots, and 32GB DDR4 RDIMMs are £180 each (memory #13597), so +256GB is about £1,440 plus the CPU. If only the disk stalls matter, the [SSD research](2026-11-12-ssd-upgrade-cost-benefit.md) prices two used U.2 NVMe drives in the R730 at $650 to $880. Neither adds a second host or AI.

**On AI:** the Mac mini M6 32GB that is already decided runs 30B-class MoE models (Qwen3.6-35B-A3B) at 63 to 69 tok/s when it is not testing ([sibling note](2026-12-26-mac-test-and-llm-host.md)). So the AI case for the second node is the 100B-class tier (gpt-oss-120b) and keeping a model loaded 24/7 next to cluster work.

## Comparison

Idle cost uses €0.1335/kWh, so 1 W running all year costs €1.17 ([electricity](#running-cost)).

| Option | Price (€) | RAM | € per GB | CPU | AI capability | Idle W | Idle €/yr | Network | NVMe | Upgradeable |
|---|---|---|---|---|---|---|---|---|---|---|
| R730 in place: 2nd CPU + 8x 32GB | ~1,720 + CPU ~€120-240 (est.) | +256GB | ~6.7 + CPU | +22C/44T Broadwell | none | n/a (adds to 280 W today) | n/a | 1GbE today | via PCIe adapters | to 768GB on 2 CPUs (32GB RDIMM max) |
| **Bosgame M5** (395, 128GB/2TB) | **2,994** (pre-order) | 128 | 23 | 16C/32T Zen 5 | gpt-oss-120b 51-56 tok/s, 70B ~5 | 12 | 14 | 1x 2.5GbE, 2x USB4 | 2 | none (soldered) |
| GMKtec EVO-X2 (395, 128GB/2TB) | 3,600 (de.gmktec.com); 4,609 eMAG.bg | 128 | 28 | same | same | 6.6-14 | 8-16 | 2.5GbE (1 or 2 ports), 2x USB4 | 2 | none |
| Minisforum MS-S1 Max (395, 128GB/2TB) | 4,319 | 128 | 34 | same | same | 9-12 | 11-14 | **2x 10GbE**, 4x USB4 | 2 (one x1) | half-height PCIe slot |
| Framework Desktop board (395, 128GB) | 3,539 board; ~4,536 full DIY (est.) | 128 | 28-35 | same | same | 10.5-12 | 12-14 | 5GbE, 2x USB4 | 2 | PCIe x4 slot |
| Minisforum MS-A2 9955HX, 64GB/1TB bundle | 1,959 | 64 | 31 | 16C/32T Zen 5 (HX) | none; + RTX 2000 Ada 16GB €828 | 25-36 | 29-42 | **2x 10G SFP+**, 2x 2.5G | 3 (one U.2) | 2 SODIMM, 128GB unofficial; PCIe x8, low-profile 70 W |
| MS-A2 barebone + retail 2x64GB | 859 + 2,800 = 3,659 | 128 | 29 | same | same | same | same | same | 3 | same |
| Minisforum MS-02 Ultra 285HX, 192GB ECC bundle | 3,099 (**out of stock**); barebone 1,269 | 192 | 16 | 24C Arrow Lake | none; fits RTX 4000 SFF class | 19-28 | 22-33 | **2x 25G SFP28**, 10G, 2.5G | 4 | 4 SODIMM to 256GB ECC; PCIe Gen5 x16 |
| **Used R740xd 2x Gold 6252, 256GB** | **2,251** (eBay.de, PL) | 256 | 8.8 | 48C/96T Cascade Lake | none as bought | 100-150 (est.) | 117-176 | NDC, 10GbE options | via PCIe / U.2 | 24 DIMM slots, 1.5TB+ |
| Used HPE DL380 Gen10 2x Gold 6248, 256GB | 2,840-3,080 (ServerShop24) | 256 | 11-12 | 40C/80T | none | not found | n/a | | | yes |
| Used Lenovo P620 + 128GB + 2x used RTX 3090 | ~4,660 (est., parts summed) | 128 + 48 VRAM | 36 | 32C Threadripper PRO 3975WX | 70B at 16-19.5 tok/s; gpt-oss-120b no fit in VRAM | 120-160 (est.) | 140-190 | 1-10GbE | yes | yes |
| Lenovo ThinkStation PGX (GB10) | 5,699 (secondary) | 128 | 45 | 20C Arm | gpt-oss-120b 58.7 tok/s, prefill 2,444 | 22-45 (Spark FE) | 26-53 | 10GbE + 2x 200G QSFP | 1 | none |
| GMKtec EVO-X5 Pro (Ryzen AI Max PRO 495, 192GB) | 6,599 | 192 | 34 | 16C Zen 5 | ~gpt-oss-120b + room for long context (est.) | not found | n/a | not checked | not checked | none |
| Mac Studio M5 Max 128GB (endpoint only) | £5,099 UK (~€6,091) | 128 | 48 | 18C Apple | gpt-oss-120b 76-110 tok/s, 70B 12.5-13.6 | 7 | 8 | 10GbE | internal only | none; **not a k8s node** |

The sweet spot is **€3,000 to €3,600**: that buys 128GB, 16 new cores and a 100B-class LLM in one 12 W box. Below it, only used servers (€2,250 for 256GB, no AI, 10 times the idle power) or a 64GB mini PC. Above it, money buys AI speed (GB10 prefill, Mac Studio bandwidth, NVIDIA cards), not more cluster capacity. If the MS-02 Ultra 192GB ECC bundle (€3,099) comes back in stock, it is the best new box for pure k8s RAM (€16/GB, ECC, 25G, 4 NVMe), but it has no AI GPU.

## Macs as cluster nodes

**Verdict: a Mac is not a cluster node; it is a good AI endpoint that cluster apps call over HTTP.**

- **No native Linux on M4, M5 or M6.** Asahi supports M1 and M2, with "initial support" for M3 since 2026-09 and no M3 GPU yet ([Fedora Asahi Remix](https://asahilinux.org/fedora/), fetched 2026-12-26; [Asahi, 2026-09-06](https://asahilinux.org/2026/09/m2-episode-1/)). M4 and M5 boot only "to a TTY" ([progress report 7.3, 2026-11-07](https://asahilinux.org/2026/11/progress-report-7-3/)). The [M5](https://asahilinux.org/docs/platform/feature-support/m5/) and [M6](https://asahilinux.org/docs/platform/feature-support/m6/) support pages list the installer as "no" and GPU, PCIe and Ethernet as TBA (fetched 2026-12-26).
- **A Linux VM node on macOS is arm64 and needs network workarounds.** Rosetta for Linux runs amd64 binaries in VMs ([Lima multi-arch](https://lima-vm.io/docs/config/multi-arch/), 2026-11-19), and Apple says Intel binaries "in Linux VMs" keep Rosetta support after macOS 27 ([macOS 26.4 release notes](https://developer.apple.com/documentation/macos-release-notes/macos-26_4-release-notes)). One forum report says Rosetta for Linux lacks AVX/AVX2 ([Apple forums](https://developer.apple.com/forums/thread/769486), 2024-2025), which matters for images built for x86-64-v3. Joining a VM to an outside cluster needs bridged networking (Lima's socket_vmnet, root) ([Lima #1181](https://github.com/lima-vm/lima/discussions/1181)); the one working example with Calico routed the VM subnet through the Mac by hand ([llmkube, 2026-12-05](https://llmkube.com/blog/mac-gpu-from-inside-a-linux-pod)).
- **GPU in a Linux VM exists only as prototypes or fragile recipes.**
  - Stock Virtualization.framework and Apple's `container` give no GPU ([apple/container #62](https://github.com/apple/container/discussions/62)); Docker says "there is no GPU passthrough for Metal in containers" ([Docker, 2026-02-26](https://www.docker.com/blog/docker-model-runner-vllm-metal-macos/)).
  - krunkit/libkrun with Venus (Vulkan to MoltenVK): M2 Max llama 7B at 57% of native prefill and 50% of native generation ([llama.cpp #12985](https://github.com/ggml-org/llama.cpp/discussions/12985), 2025-04-16); Red Hat measured 74 to 80% of Metal on an M4 Pro ([Red Hat, 2025-06-05](https://developers.redhat.com/articles/2025/06/05/how-we-improved-ai-inference-macos-podman-containers)). On M5 Pro it needed patches merged in Sept and Oct 2026 and the author calls it "a bit fragile" ([gruchalski, 2026-10-30](https://gruchalski.com/posts/2026-10-30-gpu-in-a-vm-on-apple-silicon/)).
  - llama.cpp's API-remoting backend (GGML-VirtGPU) is "mostly on par with native Metal" but caps RAM + VRAM at 64 GB and lists macOS 26 as "Not tested" ([VirtGPU.md](https://raw.githubusercontent.com/ggml-org/llama.cpp/master/docs/backend/VirtGPU.md), fetched 2026-12-26).
  - macOS 27 lets apps implement their own virtio devices ([WWDC26 session 224](https://developer.apple.com/videos/play/wwdc2026/224/)). The metal-virtio prototype measured Qwen3.8-27B at 25.15 tok/s in a VM against 25.45 native on an M5 Max ([defilantech/metal-virtio](https://github.com/defilantech/metal-virtio), Dec 2026), with an 8 GiB default shared region and no isolation between pods ([llmkube](https://llmkube.com/blog/mac-gpu-from-inside-a-linux-pod)). Promising, not production.
- **As an endpoint it works today.** llama.cpp's `llama-server` has an OpenAI-compatible API, continuous batching, `--api-key` and Prometheus `--metrics` ([server README](https://raw.githubusercontent.com/ggml-org/llama.cpp/master/tools/server/README.md)); vllm-metal adds paged KV and batching for 2 to 16 concurrent clients ([vLLM, 2026-09-22](https://vllm.ai/blog/2026-09-22-vllm-metal-v0-28-0)); `mlx_lm.server` says "not recommended for production" ([SERVER.md](https://raw.githubusercontent.com/ml-explore/mlx-lm/main/mlx_lm/SERVER.md)). Run it as a LaunchDaemon, not a LaunchAgent, so it starts with nobody logged in ([zonca, 2026-10-13](https://www.zonca.dev/posts/2026-10-13-macmini-local-llm-setup)). FileVault blocks that after a power loss until someone unlocks it over SSH ([Apple security guide](https://support.apple.com/guide/security/managing-filevault-sec8447f5049/web)). Set "Start up automatically after a power failure" ([Apple](https://support.apple.com/guide/mac-help/change-energy-settings-mchlp1168/mac)).
- **No ECC and no BMC** on Mac mini or Studio: Apple's spec pages list neither (my reading of [Mac mini specs](https://www.apple.com/mac-mini/specs/) and [Mac Studio specs](https://www.apple.com/mac-studio/specs/)).

So the M6 mini that is already decided can also be the cluster's small-model endpoint when it is idle. A Mac Studio would only make sense as a dedicated large-model endpoint, at about twice the price of a Strix Halo box, and it adds nothing to k8s capacity.

## What a second node adds to the cluster

### Today's numbers (measured 2026-12-26 unless noted)

| Measure | Value | Source |
|---|---|---|
| Worker memory requests / allocatable | 159.7 / 164.0 GiB (97%); per node 88-99% | Prometheus `kube_pod_container_resource_requests`, `kubectl describe node` |
| Worker memory actually used | 95 GiB (`kubectl top`: node1 24.4, node2 18.7, node3 12.8, node4 18.2, node5 18.7 GiB) | `kubectl top nodes` |
| R730 MemAvailable | 33.6 GiB now, 27.5 GiB minimum over 7 days, of 267 GiB | node-exporter `pve-node-r730` |
| R730 swap | 24 of 24 GiB used at the 7-day peak (the host was restarted this morning) | same |
| R730 CPU busy | 52.5% average, 75% p95 over 7 days, 44 threads | same |
| R730 wall power | 277 W average over 7 days (iDRAC), 307 W now | `r730_idrac_idrac_power_control_*` |

Memory #20058 (2026-12-10) found CPU, not RAM, to be the binding resource then: 64% average, 87% p95. A second box adds 16 to 48 cores as well as RAM.

### By goal

- **RAM for k8s.** A 128GB Strix Halo node gives about 100 GiB allocatable with no model loaded, or about 56 GiB with a 64GB model resident (est.: the iGPU borrows system RAM through GTT; AMD and kyuz0 document raising the limit to about 124 GB, [strix-halo-toolboxes](https://strix-halo-toolboxes.com/)). Either clears the `ClusterCannotTolerateNonGpuNodeLoss` condition on paper: with ~100 GiB more allocatable, losing any 32 GiB worker fits. The big node then becomes the largest single loss; with requests at ~160 GiB it still fits on the rest (est.).
- **The HDD IO problem.** A second node's NVMe helps only the workloads that run there. The R730's `sdc` stays the bottleneck for everything that stays. Repo detail that differs from the brief: since 2026-11-03 the Postgres and MySQL volumes sit on a second pool, `sas` (2x 600GB 10k RAID1), not on `sdc` ([SSD research](2026-11-12-ssd-upgrade-cost-benefit.md), "What the disks do today"). Moving etcd to fast disk is what ends the fsync stalls; that means a control-plane member on the new box, or NVMe in the R730.
- **Storage on a bare-metal node.** A bare-metal Physical node ([ADR-0045](../adr/0045-physical-nodes-tang-state-volume-pxe-ansible.md)) cannot mount Proxmox CSI volumes, which are Proxmox disks attached to VMs (inference from how the driver works; not tested here). It runs stateless pods, NFS pods and `local-path` volumes, as `dell-worker` does. Installing Proxmox on the new box instead keeps Proxmox CSI, with volumes local to each host.
- **Surviving R730 maintenance.** Not by itself. The control plane is one VM (`k8s-master`), the VLAN 20 gateway is the OPNsense VM, NFS is served by the Proxmox host, and Proxmox CSI volumes are LVM on the R730. A physical node also stops kubelet and closes its State volume when it cannot reach Tang for 10 minutes, and Tang runs in the Sofia cluster ([ADR-0045](../adr/0045-physical-nodes-tang-state-volume-pxe-ansible.md), "Tether"). To run through a window you need three etcd members with the majority off the R730 (the [HA control plane plan](../plans/2026-05-21-ha-control-plane-plan.md) is drafted, not approved), a gateway and API endpoint not on the R730, a second Tang, and replicated or moved storage. A smaller step: the Island host is a setting (`precision.node` and `node_ip` in `maintenance-apps.yaml`), so a Sofia node on the same LAN could host the Island instead of the London Precision. I have not checked whether the code assumes anything else about the Precision (the CLI has 31 references to `dell-worker`, mostly in tests).
- **Site power cut.** No help: same room, same UPS and inverter.
- **Proxmox 2-node cluster.** Proxmox supports a QDevice for exactly this and "recommend[s] it for 2 node clusters"; the `corosync-qnetd` daemon runs on any outside Linux host and is not bound by corosync's latency rule ([Proxmox Cluster Manager](https://pve.proxmox.com/wiki/Cluster_Manager), fetched 2026-12-26). Corosync needs under 5 ms between nodes (same page). Live migration between hosts is limited twice: online migration "is only supported when nodes have CPUs from the same vendor" (same page), and every VM here uses CPU type `host` (`modules/create-vm/main.tf` line 192, `stacks/opnsense/main.tf` line 89), which needs identical CPUs. So even the Intel R740 needs a VM CPU-type change and a restart of each VM before live migration works (est., not tested).
- **AI.** Strix Halo: gpt-oss-120b 51 to 56 tok/s generation and ~770 tok/s prefill on Vulkan ([hogeheer499 benchmarks](https://github.com/hogeheer499-commits/strix-halo-guide/blob/main/BENCHMARKS.md), 2026-09-26; [bogdanvarlamov](https://www.bogdanvarlamov.com/guides/strix-halo/gpt-oss-120b-mxfp4/), 2026-11-16); 70B dense Q4 4.6 to 5.3 tok/s ([Level1Techs](https://forum.level1techs.com/t/strix-halo-llm-inference-notes/249466), 2026-05-02); Qwen3-30B-A3B ~103 tok/s. The T4 runs qwen3-8b at 33 tok/s and nothing above ~9GB usefully ([July research](2026-07-16-local-llm-sota-and-upgrade.md)).

## Running cost

Electrohold Prodazhbi, Sofia, regulated household tariff from 2026-07-01 (KEVR decision Ts-13): day €0.12854 and night €0.07660 per kWh including network charges, before 20% VAT; €0.15425 and €0.09192 with VAT ([Electrohold](https://electrohold.bg/sales/za-doma/veche-sum-klient/tseni-i-tarifi), fetched 2026-12-26). Night is 8 of 24 hours all year. A constant load on a two-rate meter averages (2 x 0.15425 + 0.09192) / 3 = **€0.1335/kWh**, which matches Eurostat's €0.1341 for Bulgaria in 2026-S1 ([Eurostat news, 2026-10-30](https://ec.europa.eu/eurostat/web/products-eurostat-news/w/ddn-20261030-2); 4-digit figure via [agentdatahub](https://api.agentdatahub.de/datasets/f.eu-electricity-prices-by-country.BG.household)). 1 W all year = 8.766 kWh = **€1.17**. On a single-rate meter it is €1.35. Excise and fixed fees are left out.

For scale, the R730 at 277 W costs about €324 a year.

| Machine | Idle W (source) | €/yr at idle |
|---|---|---|
| Strix Halo boxes | 6.6-14 ([Notebookcheck](https://www.notebookcheck.net/Framework-Desktop-runs-more-efficiently-than-the-GMK-EVO-X2-with-the-exact-same-Ryzen-AI-Max-395-processor.1116958.0.html), [STH EVO-X2](https://www.servethehome.com/gmktec-evo-x2-review-an-amd-ryzen-ai-max-395-powerhouse/4/), [TechPowerUp Bosgame M5](https://www.techpowerup.com/review/bosgame-m5/16.html), [STH MS-S1 Max](https://www.servethehome.com/minisforum-ms-s1-max-review-the-best-ryzen-ai-max-mini-pc-yet/4/)) | 8-16 |
| MS-A2 | 25, up to 45 in heavier configs ([STH](https://www.servethehome.com/minisforum-ms-a2-review-an-almost-perfect-amd-ryzen-intel-10gbe-homelab-system/4/)) | 29-53 |
| MS-02 Ultra | 19-21 ([STH](https://www.servethehome.com/minisforum-ms-02-ultra-review-intel-new-home-lab-king/4/)); 27.8 on Linux ([LinuxLinks](https://www.linuxlinks.com/minisforum-ms-02-ultra-285hx-running-linux-power-consumption/)) | 22-33 |
| R740 dual socket | 50 in a tuned SPECpower config ([SPEC](https://www.spec.org/power_ssj2008/results/res2019q2/power_ssj2008-20190409-00952-power.html)); 100-150 typical homelab (est., no dated measurement found) | 117-176 |
| DGX Spark | 22-25 after the NIC firmware update ([Tom's Hardware](https://www.tomshardware.com/tech-industry/artificial-intelligence/nvidia-dgx-spark-update-cuts-idle-power-by-32-percent-or-more-hot-plug-detection-on-connectx-nic-makes-for-a-more-efficient-ai-workstation)); Dell GB10 35-37 | 26-43 |
| RTX 3090, each | 21 ([STH](https://www.servethehome.com/nvidia-geforce-rtx-3090-review-a-compute-powerhouse/7/)); Linux bugs can push it to 80-115 ([NVIDIA forum](https://forums.developer.nvidia.com/t/bug-report-idle-power-draw-is-astronomical-with-rtx-3090/155632)) | 25 |

Over five years the R740's extra idle power (about €500 to €800, est.) closes most of its price gap to the €2,994 Bosgame.

## Options in detail

### a. Ryzen AI Max+ 395 128GB mini PCs (Strix Halo)

Common: LPDDR5X-8000 soldered, 256-bit, 256 GB/s ([Framework specs](https://frame.work/desktop?tab=specs)).

| Model | EU price | UK price | NICs | M.2 | Power | Notes |
|---|---|---|---|---|---|---|
| Bosgame M5 | €2,993.95, 2TB, pre-order, ships ~15 Jan from DE ([bosgamepc.com](https://www.bosgamepc.com/products/bosgame-m5-ai-mini-desktop-ryzen-ai-max-395)) | £3,099.99 Amazon UK | 1x 2.5GbE, 2x USB4 | 2 | 12.0 W idle (24 h average), 200 W peak | VAT inclusion not confirmed on the page |
| GMKtec EVO-X2 | €3,599.99 2TB, €3,449.99 1TB ([de.gmktec.com](https://de.gmktec.com/products/gmktec-evo-x2-amd-ryzen%E2%84%A2-ai-max-395-mini-pc-1)); €4,608.91 on [eMAG.bg](https://www.emag.bg/evo-x2-amd-ryzen-ai-max-395-128gb-ram-2tb-ssd-079912/pd/D15JLC3BM/) | £3,299.96 Amazon UK (was £2,813 on 2026-12-09 per the sibling note) | 2.5GbE; one or two ports, sources disagree | 2 | 6.6-14 W idle, ~188 W stress | |
| Minisforum MS-S1 Max | €4,319 2TB, €4,599 4TB ([minisforumpc.eu](https://minisforumpc.eu/products/minisforum-ms-s1-max-mini-pc), re-read 2026-12-26) | not found | 2x 10GbE (RTL8127), 2x USB4 40G, 2x USB4 v2 80G | 2 (Gen4 x4 + Gen4 x1) | 9-12 W idle, ~120 W inference, 320 W internal PSU | Best server fit: 10GbE and a half-height PCIe slot |
| Framework Desktop board | €3,539 ([frame.work/de](https://frame.work/de/en/products/framework-desktop-mainboard-amd-ryzen-ai-max-300-series)); DIY kit €3,889, out of stock | £3,149 board | 5GbE, 2x USB4, PCIe x4 slot | 2 | 10.5-12 W idle ([Phoronix](https://www.phoronix.com/review/framework-desktop-power/5)) | Fits a standard case or rack shelf |
| Beelink GTR9 Pro | US$4,199 EU warehouse | £3,899 Amazon UK | 2x 10GbE (Intel E610), with NIC crashes under load only partly fixed ([STH](https://www.servethehome.com/beelink-gtr9-pro-review-amd-ryzen-ai-max-395-system-with-128gb-and-dual-10gbe/4/)) | 2 | 16-25 W idle | Skip for the NIC history |
| HP Z2 Mini G1a 128GB | €5,315.96 (secondary, billiger.de 2026-12-13) | not found | 2.5GbE + Flex IO slots | 2 | 18-24 W idle per HP QuickSpecs | Business support, twice the price |
| Corsair AI Workstation 300 | €4,399.99 (list €4,999.99) | not checked | 2.5GbE | 2 | not found | |

Linux: gfx1151 first worked in ROCm 7.0.2 ([ROCm #5339](https://github.com/ROCm/legacy-rocm-build/issues/5339)); ROCm 7.14 still lists "lower-than-expected LLM inference performance" on Ryzen AI Max ([release notes](https://rocm.docs.amd.com/en/docs-7.14.0/about/release-notes.html)). kyuz0's toolboxes recommend Vulkan RADV as "most stable" ([repo](https://github.com/kyuz0/amd-strix-halo-toolboxes)). ROCm usually wins prefill and Vulkan wins generation (Qwen3-Coder Q4_K_S: ROCm 1,345 / 73.7, Vulkan 1,115 / 97.7 tok/s, [hogeheer499](https://github.com/hogeheer499-commits/strix-halo-guide/blob/main/BENCHMARKS.md)).

Trade-offs: memory is soldered, so 128GB is final; it is shared between pods and the GPU; no ECC; 2 M.2 slots and no hot-swap bays.

### b. Upgradeable-RAM mini servers

- **MS-A2 9955HX** ([minisforumpc.eu](https://minisforumpc.eu/products/ms-a2-mini-pc), re-read 2026-12-26): barebone €859; 32GB/1TB €1,479; 64GB/1TB €1,959; 96GB/2TB €2,359 (out of stock). Officially 96GB; 2x 64GB works in tests, with 2-3 minute first memory training ([STH](https://www.servethehome.com/minisforum-ms-a2-review-an-almost-perfect-amd-ryzen-intel-10gbe-homelab-system/2/), [William Lam](https://williamlam.com/2025/02/128gb-memory-mini-pcs-is-now-a-reality-with-64gb-ddr5-sodimm.html)); one unit needed DDR5-4800 ([Devyn Harrington](https://devynharrington.com/homelab/getting-128gb-ddr5-working-on-the-minisforum-ms-a2-9955hx/)). 2x 10G SFP+ (X710), 2x 2.5G, 3x M.2 (slot 1 takes U.2), PCIe Gen4 x8 in an x16 slot, low-profile single-slot, 70 W ([CFG, Oct 2026](https://computingforgeeks.com/minisforum-ms-03-vs-ms-01-vs-ms-a2/), [Geeky Gadgets](https://www.geeky-gadgets.com/minisforum-ms-a2-review/)). An RTX 2000 Ada 16GB is €828 in Bulgarian shops and needs a single-slot cooler (~US$99, [n3rdware](https://n3rdware.com/gpu-coolers/single-slot-rtx-2000-ada-cooler)); that is a T4-class card, not an AI upgrade.
- **MS-02 Ultra 285HX** ([minisforumpc.eu](https://minisforumpc.eu/products/minisforum-ms-02-ultra-workstation), re-read 2026-12-26): barebone €1,269; 96GB/2TB €2,199 and 192GB ECC/2TB €3,099, both out of stock. 4x SODIMM to 256GB with ECC, 2x 25G SFP28, 10G, 2.5G with vPro, 4x M.2, PCIe Gen5 x16, fits an RTX 4000 Blackwell SFF ([STH, 2026-03-03](https://www.servethehome.com/minisforum-ms-02-ultra-review-intel-new-home-lab-king/4/)).
- **DDR5 SODIMM now:** Crucial 2x 64GB DDR5-5600 from €2,799.99 and 2x 48GB from €2,599.99 on [Amazon.de](https://www.amazon.de/dp/B0DSQWZ5G2); Kingston 48GB single from €1,018.98 in Bulgarian shops ([pazaruvaj](https://www.pazaruvaj.com/CategorySearch.php?st=SO-DIMM+DDR5+48GB)). About €22/GB. The same 2x 48GB kit cost US$195 in May 2025 ([Slickdeals](https://slickdeals.net/f/18328273-194-89-96gb-crucial-5600mhz-ddr5-so-dimm-laptop-memory-kit-2x48gb-at-amazon)). Minisforum's factory bundles price RAM well below retail (64GB+1TB adds €1,100 to the barebone).
- **4TB NVMe now:** Samsung 990 Pro from €775 and 990 EVO Plus from €700 in Bulgarian shops ([pazaruvaj](https://www.pazaruvaj.com/CategorySearch.php?st=4TB+NVMe+990+PRO)); used Samsung PM9A3 7.68TB U.2 €1,658 + €84 shipping from the US on eBay.de (import VAT on top).

### c. Second used enterprise server

| Listing | Price | Source |
|---|---|---|
| R740xd 24SFF, 2x Gold 6252, 256GB | €2,250.69, free shipping, from Poland | [eBay.de search](https://www.ebay.de/sch/i.html?_nkw=Dell+R740+256GB&_sop=15&LH_BIN=1) |
| R740 8SFF, 2x Silver 4208, 256GB, 2x 960GB SSD | €2,390.34, from Poland | same |
| R740xd 24SFF, 2x Gold 6238, 256GB, H740P | €1,991.99 + €20, from the UK (import VAT may apply) | same |
| HPE DL380 Gen10, 2x Gold 6248, 256GB | €2,839.98 (LRDIMM) to €3,079.98 (RDIMM) | [ServerShop24](https://www.servershop24.de/hpe-dl380-gen10-v2-rack-server/a-130370/) |
| R740 chassis + 2x Gold 6248, built up with 4x 64GB LRDIMM at £264 | ~£1,398 (€1,670) before PSUs, rails, boot disk and shipping (est.) | [Bargain Hardware CTO](https://www.bargainhardware.co.uk/dell-poweredge-r740-2u-rack-server-configure-to-order) |
| Supermicro H12SSL-i + EPYC 7402, plus 4x 64GB and a case | ~€3,300+ (est.) | [eBay.de](https://www.ebay.de/sch/i.html?_nkw=Supermicro+H12SSL-i&LH_BIN=1&_sop=15&LH_PrefLoc=1) |

R750, R7515 and R6525 were out of stock or above £2,700 at Bargain Hardware. Used DDR4 RDIMM is about €5 to €7 per GB, against €22 for DDR5 SODIMM; that is the whole case for this option. The R740xd also has drive bays for U.2/SATA SSDs, a BMC (iDRAC 9) and ECC, which the mini PCs lack (the MS-02 Ultra has ECC). Against it: Viktor's newest-generation preference, 2U of noise and heat, and 100 to 150 W idle (est.).

### d. Used workstation + RTX 3090s

- Lenovo P620, Threadripper PRO 3975WX, 32GB, B-grade: €1,599.99 ([ServerShop24](https://www.servershop24.de/lenovo-p620-tower-workstation/a-138398/)). Dell Precision 7820 from €379 to €767 on eBay.de.
- Used RTX 3090 in Sofia: €1,100 (ASUS TUF) to €1,300 (FE), €1,200 each for a pair of ASUS Turbo blowers that fit adjacent slots, €1,370 to €1,450 with a 1-year warranty ([OLX.bg](https://www.olx.bg/ads/q-rtx-3090/)).
- Two 3090s give 48GB VRAM: 70B at 16 to 19.5 tok/s, 31.9 with tensor split in one test ([computingforgeeks](https://computingforgeeks.com/build-dual-rtx-3090-llm/)), and NVIDIA-class prefill. gpt-oss-120b does not fit in VRAM. Draw is about 700 W under load ([sibling note](2026-12-26-mac-test-and-llm-host.md)). The PSU (1000 W+) and slot spacing are general knowledge, not checked against a source today.
- Total for P620 + 4x 32GB + 2x 3090: about €4,660 (est.). It beats Strix Halo on dense 70B and prefill and loses on 100B-class MoE, idle power and noise.

### e. Newer and coming hardware

- **Ryzen AI Max PRO 400 ("Gorgon Halo", 495/490/485):** announced May 2026, shipping since autumn, a minor refresh of Strix Halo with up to **192GB** ([Tom's Hardware via StarryHope](https://www.starryhope.com/minipcs/gorgon-halo-strix-halo-rename-wait-or-buy/)). GMKtec EVO-X5 Pro 192GB/2TB €6,599 (de.gmktec.com); Framework PRO 400 from €7,659 (pre-order); Minisforum MS-S1 MAX-495 €7,359, ships Jan 2027 (secondary, [videocardz](https://videocardz.com/newz/minisforum-launches-ryzen-ai-max-495-mini-pc-with-192gb-memory-for-6599)). Bandwidth about 256 to 273 GB/s, so token speed barely moves; you pay €3,000+ more for 64GB.
- **Medusa Halo (reportedly renamed "Siren Halo"):** not announced. Rumours say LPDDR6 at about 460 GB/s and no new Halo chip in 2027 ([Tom's Hardware](https://www.tomshardware.com/pc-components/cpus/amds-future-medusa-halo-apus-could-use-lpddr6-ram-new-leak-suggests-ryzen-ai-max-500-series-could-have-80-percent-more-memory-bandwidth), [TechSpot](https://www.techspot.com/news/114548-amd-rebrands-medusa-halo-siren-halo-leak-points.html)). Waiting for it means waiting a year or more on rumour.
- **GB10 boxes:** 128GB at 273 GB/s, 10GbE plus ConnectX-7 2x QSFP 200G, DGX OS on arm64 ([NVIDIA](https://www.nvidia.com/en-us/products/workstations/dgx-spark/)). Lenovo PGX from €5,699 and ASUS GX10 from €5,990 in Germany (secondary); GX10 £6,499.99 at Overclockers UK; DGX Spark FE £6,679 at Scan; eMAG.bg €8,338 and up. llama.cpp's own bench: gpt-oss-120b tg 58.7, pp2048 2,444 ([dgx-spark.md](https://github.com/ggml-org/llama.cpp/blob/master/benches/dgx-spark/dgx-spark.md)). Prefill is 3 times Strix Halo; generation is the same.
- **NVIDIA N1X ("RTX Spark"):** Windows-on-Arm laptops since 2026-10-16 from US$2,599 (secondary, [physicalailab](https://physicalailab.io/en/nvidia-rtx-spark-laptop-price-n1x-asus-surface-dell-hp-lenovo-msi/)). Not a cluster node.
- **Intel Panther Lake:** 96GB at about 154 GB/s on LPDDR5X, or 128GB on DDR5 SODIMM at about 115 GB/s ([freakyjolly](https://freakyjolly.com/intel-panther-lake-for-ai/)). Not competitive for LLMs.

## Repo docs that disagree with the live system

- `docs/agents/infrastructure.md` says the R730 has 142GB RAM and nodes node1-4. Live: 267 GiB MemTotal (272GB installed), workers node1-5.
- The brief's "almost every VM disk and all PVCs on `sdc`" predates the `sas` pool, which holds the databases since 2026-11-03.

## What I could not verify

- Bulgarian shops desktop.bg, ardes.bg, plasico.bg and Geizhals returned 403; Ozone.bg had no matching products. Bulgarian prices come from eMAG.bg, JAR and pazaruvaj.com only.
- Amazon.de prices in EUR for delivery to a Bulgarian address; the fetch showed UK-delivery pricing.
- Whether the Bosgame, GMKtec DE and Beelink prices include VAT (Corsair, Framework and Minisforum EU state they do), and Bargain Hardware's VAT or customs treatment for Bulgaria.
- Measured idle power for an R740/R740xd in a stated config, the DL380 Gen10, an EPYC H12SSL build, the P620, the Corsair box, the EVO-X5 Pro and most GB10 OEM boxes. The R740 100-150 W is an estimate.
- Whether the EVO-X2 has one or two 2.5GbE ports.
- Gorgon Halo memory speed (8,533 vs 8,000 MT/s) and any llama.cpp benchmark on it.
- A 70B llama.cpp result for Strix Halo with a stated build and ROCm version (the Level1Techs post gives neither).
- That a bare-metal node cannot use Proxmox CSI volumes, and that the maintenance-window code can target a node other than `dell-worker`: both are inferences, not tested.
- Whether the R730's network daughter card has 10GbE ports; it runs on 1GbE links today ([networking.md](../architecture/networking.md)).
- The used-CPU price for a second E5-2699 v4 is from memory #19655 (2026-12-06), not re-checked today.
- Rosetta for Linux AVX support on macOS 26/27; the newest report is from macOS 15.4.
- Apple's own statement on ECC for Mac mini and Mac Studio.
