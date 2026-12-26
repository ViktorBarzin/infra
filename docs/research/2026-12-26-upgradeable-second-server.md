# An upgradeable second server for the Sofia server room

**Date:** 2026-12-26. **Status:** research only. Nothing is bought; Viktor decides (zero-spend rule).
**Question:** which physical server to put next to the Dell R730 as a second Proxmox host, so that either host can reboot while the other carries the workloads, with room to grow RAM, GPUs (including double-width cards for local AI) and NVMe for years, at the cheapest good used price.
**Related:** [second cluster node](2026-12-26-second-cluster-node.md) (prices and electricity reused from it, not redone), [SSD upgrade](2026-11-12-ssd-upgrade-cost-benefit.md), [local LLM on the T4](2026-07-16-local-llm-sota-and-upgrade.md). The software side of the two-host design is a sibling task and is out of scope here.

Prices were read on 2026-12-26 unless marked, and include VAT unless marked "net". £1 = €1.1945 (ECB, 2026-12-24, as in the sibling note). Electricity: €0.1335/kWh, so **1 W all year costs €1.17** (sibling note, "Running cost"). "Est." marks my estimate. "Secondary" marks a figure from a search-result summary or another write-up that I could not load myself.

## Recommendation

| | Machine | Price to Sofia | Why, against the three requirements |
|---|---|---|---|
| **Pick** | **Used Dell R740xd 24x 2.5", 2x Xeon Gold 6252 (48 cores), 256GB DDR4**, eBay.de, seller in Poland | **€2,251**, free shipping inside the EU (sibling note, read 2026-12-26). Add ~€36 for a 2x 25GbE network daughter card now and €550 to €650 (est.) for the GPU kit when a GPU comes | (1) Intel, like the R730, so VMs can live-migrate on a common CPU type. (2) 24 DIMM slots to 3TB, three 300 W double-width GPUs per Dell on this 24-bay chassis, up to 24 NVMe bays with the NVMe backplane. (3) The 256GB comes with the server at €8.8/GB, cheaper than loose DDR4 (€10.9/GB) and five times cheaper than DDR5 (€47/GB) |
| **Runner-up** | **Supermicro H12SSL-i + EPYC 7532 (32 cores) + 8x 32GB DDR4 in a 4U or tower case** | **~€4,700 to €5,200 (est.)** | (2) PCIe Gen4, 8-channel DDR4-3200, 5 x16 slots, and a 4U or tower case takes consumer 3-slot cards that do not fit a 2U lid. (3) Twice the pick's price because the RAM is bought loose. (1) AMD: live migration with the R730 has "no guarantee", so the mixed-vendor years use offline migration or HA restarts |
| **Avoid** | **Any DDR5 platform today** (R760, Sapphire Rapids, EPYC Genoa), and the **R750** at current prices | R760 with 256GB DDR5: US$22,873 refurbished; R750 24x 2.5" with 32GB: €7,400 before RAM | Newest generation fails requirement 3: 256GB of DDR5 RDIMM alone costs about €12,000 at ServerShop24's €47/GB. The R750 is the right shape (Gen4, 32 DIMMs) but 3 to 5 times the pick's price once filled with RAM |

**One correction to the brief.** The R740xd does take double-width GPUs. Dell's technical guide gives the R740xd "up to three 300W or six 150W GPUs", "available only on 24 x 2.5-inch drive chassis", with "up to two GPUs" on NVMe configurations ([R740/R740xd Technical Guide, Rev. A09, Dec 2021](https://i.dell.com/sites/csdocuments/shared-content_data-sheets_documents/en/aa/poweredge_r740_r740xd_technical_guide.pdf), Table 4). The older R730xd is the one with no GPU support (same guide, Table 2: "Not supported on R730xd"). So the xd costs nothing in GPU room, as long as the chassis is the 24x 2.5" one.

**A sizing rule that matters more than the model.** "Either host can reboot" means each host alone must carry everything. The R730 today has 272GB, uses about 233 GiB (267 GiB MemTotal less 33.6 GiB available) and runs at 75% CPU p95 over 7 days (sibling note, "Today's numbers"). So two hosts in that mode hold no more than the smaller host can carry alone: buying a 256GB box adds redundancy, not capacity, until the R730 also grows (a second E5-2699 v4 unlocks 12 more DIMM slots and PCIe slots 1 to 4) or the planned-maintenance mode sheds the lower restart groups. Buy the new host at least as large as the R730's load, 256GB or more.

## Comparison

Totals are for a box with at least 256GB, so the rows compare like with like. Bandwidth is theoretical: channels x MT/s x 8 bytes, my arithmetic from the channel counts in each vendor document.

| Option | Price, 256GB (€) | Cores | DIMM slots / max RAM | Memory channels, bandwidth | Double-width GPUs (vendor) | NVMe | Network | Idle W | Idle €/yr | Live-migrates with R730 |
|---|---|---|---|---|---|---|---|---|---|---|
| **R740xd 24SFF, 2x Gold 6252** | **2,251** (+GPU kit ~550-650 est.) | 48C/96T Cascade Lake | 24 / 3TB | 6 per socket DDR4-2933, 281.6 GB/s (2 sockets) | 3x 300 W; 2 with NVMe backplane | up to 24 front with NVMe backplane | rNDC: 4x1G, 2x10G+2x1G, 4x10G or 2x25G | 100-150 (est.); 50 tuned floor | 117-176 | Yes, same vendor |
| R740 8SFF, 2x Silver 4208, 256GB + swap to 2x Gold 6248 | 2,390 + ~186 = ~2,576 (est.) | 40C/80T after swap | 24 / 3TB | same | 3x 300 W | none in front (Rev. A09); PCIe adapters | same | 100-150 (est.) | 117-176 | Yes |
| R740 CTO at Bargain Hardware + 8x 32GB from ServerShop24 | ~824 + 2,800 = ~3,624 (est.) | 40C/80T | 24 / 3TB | same | 3x 300 W | PCIe adapters | 2x 25G rNDC £25 net | 100-150 (est.) | 117-176 | Yes |
| HPE DL380 Gen10 V2, 2x Gold 6248, + 7x 32GB | 1,299.99 + 2,450 = ~3,750 (est.) | 40C/80T | 24 / 3TB | 6 per socket, 281.6 GB/s | 3, needs 2 CPUs and GPU risers; 1 with NVMe | per drive cage | FlexibleLOM 4x1G as sold | 81 measured (review config) | 95 | Yes |
| **Supermicro H12SSL-i + EPYC 7532 + 8x 32GB, 4U case** | **~4,700-5,200 (est.)** | 32C/64T Rome | 8 / 2TB | 8 DDR4-3200, 204.8 GB/s | 5 x16 Gen4 slots; 2-3 double-width depending on case (est.) | 2 M.2 + 2 via SlimSAS; bifurcation cards | 2x1G onboard + PCIe | 68-99 | 80-116 | No guarantee (AMD) |
| Lenovo P620, Threadripper PRO 3975WX, + 8x 32GB | 1,599.99 + 2,800 = ~4,400 (est.) | 32C/64T | 8 / 1TB | 8 DDR4-3200, 204.8 GB/s | 2 (1000 W PSU) | 2 M.2 Gen4 | 10G RJ45 onboard | ~70 | 82 | No guarantee (AMD) |
| Dell Precision 7920 tower, 2x Gold 6230 + RAM | US$833 barebone (US, import extra) + 2,800 | 40C/80T | 24 / 3TB (L SKUs) | 6 per socket | 3x 300 W, "excluding the 3080/3090" | M.2 and U.2 options | 1G onboard | not found | n/a | Yes |
| Dell R750 24SFF, 2x Gold 6330, + 4x 64GB DDR4-3200 | 7,400 + 4,000 = ~11,400 | 56C/112T Ice Lake | 32 / 8TB LRDIMM | 8 per socket DDR4-3200, 409.6 GB/s | 2x 300 W (R750xa: 4) | up to 24 Gen4 | OCP 3.0 + 2x1G LOM | not found | n/a | Yes |
| Dell R760, 2x Gold 6430, 256GB DDR5 | US$22,873 (Newegg, refurbished) | 64C | 32 / DDR5 | 8 per socket DDR5-4800 | not checked | Gen4/Gen5 | OCP 3.0 | not found | n/a | Yes |

The R730 for reference: 1x E5-2699 v4, 272GB in 12 usable slots (CPU2 empty), 4 channels DDR4-2400 = 76.8 GB/s, 277 W average at the wall over 7 days (sibling note), 4x 1GbE.

## 1. Live migration with the R730

**What Proxmox says.**
- "Online migration of virtual machines is only supported when nodes have CPUs from the same vendor" (Proxmox admin guide, quoted in a [search summary](https://pve.proxmox.com/pve-docs/pve-admin-guide.pdf), secondary). The current VM chapter says the hosts should have "CPUs from the same vendor with similar capabilities" and that a "different vendor **might** work depending on the actual models and VMs CPU type configured, but it cannot be guaranteed" ([qm chapter](https://pve.proxmox.com/pve-docs/chapter-qm.html), fetched 2026-12-26). The same page: "Live migrations between Intel and AMD host CPUs have no guarantee to work."
- Proxmox staff on the forum say the same: "even when using a generic CPU type, live migration between hosts with CPUs from different vendors is not guaranteed to work... please test before deploying such a setup in production" (fiona, May 2024, [thread 147990](https://forum.proxmox.com/threads/live-migration-between-intel-and-amd.147990/)); "Migration between CPU vendors (Intel <-> AMD) is not supported in general" (Stefan_R, Aug 2021, [thread 94978](https://forum.proxmox.com/threads/vms-not-surviving-migrations.94978/)). Both via search summary, secondary.
- For a single-vendor cluster, the guide says "choose the lowest generation CPU model of your cluster"; `x86-64-v3` is "compatible with Intel CPU >= Haswell, AMD CPU >= EPYC", and `x86-64-v4` (AVX-512) needs Skylake or later, so the Broadwell R730 rules it out ([qm chapter](https://pve.proxmox.com/pve-docs/chapter-qm.html)). Broadwell to Cascade Lake, Ice Lake or Sapphire Rapids therefore works on `x86-64-v3` or a Broadwell model, at the cost of AVX-512 inside the guests.

**How much it matters here.**
- Every VM here uses CPU type `host` today (sibling note, "Proxmox 2-node cluster"). Live migration of any kind needs a switch to a common type first, which is one restart per VM, whichever server is bought.
- "PCI or USB devices that are passed through currently block live-migration" ([qm chapter](https://pve.proxmox.com/pve-docs/chapter-qm.html)). The GPU node (VMID 201, T4 passthrough) never live-migrates, on any hardware.
- Kubernetes workers do not need live migration at all: drain the nodes on one host and the pods start on the other host's workers. Live migration matters for the single-copy VMs: OPNsense (VLAN 20 gateway), `k8s-master` until the control plane is HA, the devvm and the Windows VMs.
- Offline migration and Proxmox HA restarts work across vendors. With ZFS replication the move sends only "changes since the last replication" ([pvesr chapter](https://pve.proxmox.com/pve-docs/chapter-pvesr.html)), so an AMD host costs each single-copy VM a restart of seconds to a minute or two per move (est.), not a long outage.

**Verdict:** Intel is worth a real but bounded premium while the R730 is in service. If the R730 is replaced within a year, vendor stops mattering, because the replacement can match the new host. With no replacement date set, I weighted it as a tie-breaker, not a veto, which is why the AMD build stays runner-up.

## 2. GPU room

### What each chassis takes (vendor documents)

| Chassis | Double-width GPUs | What it needs | Source |
|---|---|---|---|
| R740 | 3x 300 W double-width or 6x 150 W single-width | Both CPUs; GPU kit with "Two 1U processor and heat sink modules", risers 1A or 1D, 2A, 3A with their GPU cables, GPU air shroud, "Six high performance cooling fans"; "PSUs with 1100 W or higher, and set the PSU configuration to non-redundant mode"; all GPUs the same model | [R740 Installation and Service Manual](https://www.gotomojo.com/wp-content/uploads/2019/07/Dell-PowerEdge-R740-Owners-Manual.pdf), "GPU card installation guidelines" (2019 mirror of Dell's manual) |
| R740xd | 3x 300 W, only on the 24x 2.5" chassis; 2 on NVMe configurations | same kit; the Dell R740xd manual adds that double-width A-series cards (A16, A30, A40, A100) need risers 1A+2E+3B | [Technical Guide Rev. A09](https://i.dell.com/sites/csdocuments/shared-content_data-sheets_documents/en/aa/poweredge_r740_r740xd_technical_guide.pdf) Table 4; R740xd ISM riser table via search summary (secondary, dell.com returned 403) |
| R750 | "Up to 2 x double width, FH, FL (300 W each)" | GPU riser kit, per-GPU power cable | [R750 Technical Guide Rev. A03, Nov 2022](https://i.dell.com/sites/csdocuments/Product_Docs/en/poweredge-r750-technical-guide.pdf) |
| R750xa | "up to 4 double-wide and 8 single-wide GPUs" | purpose-built GPU chassis, 8 front bays only | [R750xa Technical Guide Rev. A04](https://i.dell.com/sites/csdocuments/product_docs/en/poweredge-r750xa-technical-guide.pdf) |
| R7525 | 3x 300 W double-width or 6x 75 W single-width | "GPU is not supported in 12 x 3.5-inch hard drive and 24 x 2.5-inch NVMe configuration systems" | [R7525 Technical Guide Rev. A10, Aug 2022](https://i.dell.com/sites/csdocuments/Product_Docs/en/dell-emc-poweredge-r7525-technical-guide.pdf) |
| HPE DL380 Gen10 | 3 double-wide or 5 single-wide | one GPU riser per double-wide card; risers 2 and 3 need the second CPU; performance fans and high-performance heatsinks; "With NVMe support only 1x Double Wide Graphics card is supported" | [HPE QuickSpecs a00008180enw](https://www.hpe.com/us/en/collaterals/collateral.a00008180enw.html) via search summary (secondary) |
| Supermicro H12SSL-i | 5x PCIe 4.0 x16 + 2x x8 on an ATX board; double-width count set by the case and PSU | any 4U or tower case; ATX PSU with enough PCIe cables | [Supermicro H12SSL-i](https://www.supermicro.com/en/products/motherboard/h12ssl-i) |
| Lenovo P620 | 2 double-width; Lenovo's power configurator allows "230W (Dual Slot) x 2" on the 1000 W PSU | fixed 1000 W PSU, 2x 8-pin + 6-pin GPU cables | [P620 PSREF spec](https://psref.lenovo.com/syspool/Sys/PDF/ThinkStation/ThinkStation_P620/ThinkStation_P620_Spec.pdf), [power configurator v1.4](https://download.lenovo.com/pccbbs/thinkcentre_pdf/ts_p620_power_configurator_v1.4.pdf) via search summary (secondary) |
| Dell Precision 7865 | 2x double-width up to 300 W each in Gen4 x16 slots | 1350 W PSU | [7865 Technical Guidebook](https://www.delltechnologies.com/asset/en-us/products/workstations/technical-support/precision-7865-tower-technical-guidebook.pdf.external) via search summary (secondary) |
| Dell Precision 7920 | 3 double-width "(excluding the 3080/3090 graphics cards)", second CPU required | 1400 W PSU at 181-240 VAC | [7920 spec sheet](https://i.dell.com/sites/doccontent/shared-content/data-sheets/en/documents/precision-7920-tower-spec-sheet.pdf) via search summary (secondary) |

### Consumer cards in a 2U server

The PCIe card standard caps a full-height card at 111.15 mm tall and 312 mm long (PCIe CEM, via [search summary](https://en.m.wikipedia.org/wiki/PCI_Express_Mini_Card), secondary). A 2U lid closes over that and nothing taller. NVIDIA's own figures:

| Card | Height | Length | Slots | Power | Fits a 2U Dell? | Source |
|---|---|---|---|---|---|---|
| RTX 3090 FE | 138 mm | 313 mm | 3 | 350 W, 2x 8-pin | No: 27 mm too tall, 1 mm too long, over 300 W | [NVIDIA](https://www.nvidia.com/en-us/geforce/graphics-cards/30-series/rtx-3090-3090ti/) |
| RTX 4090 FE | 137 mm | 304 mm | 3 | 450 W | No | [NVIDIA](https://www.nvidia.com/en-us/geforce/graphics-cards/40-series/rtx-4090/) |
| RTX 5090 FE | 137 mm | 304 mm | 2 | 575 W | No: too tall and almost twice the slot's power | [NVIDIA](https://www.nvidia.com/en-us/geforce/graphics-cards/50-series/rtx-5090/) |
| Gigabyte RTX 3090 Turbo (blower) | 111.16 mm | 266.7 mm | 2 (39.8 mm) | 350 W, connectors on the card's end | Fits physically; cap it to 300 W with `nvidia-smi -pl 300` (est., no test found) | [Notebookcheck](https://www.notebookcheck.net/Gigabyte-releases-a-blower-and-dual-slot-NVIDIA-GeForce-RTX-3090-with-a-350-W-TDP.494705.0.html) via search summary (secondary) |

Two more 2U details. A GeForce card takes PCIe 8-pin plugs, so the R740 needs the 0TR5TP cable (8-pin Micro-Fit on the riser to 6-pin and 6+2-pin), not the 4VPD3 EPS-12V cable that Tesla and A-series cards use (sellers and a [Dell community thread](https://www.dell.com/community/en/conversations/poweredge-hardware-general/poweredge-r740-gpu-cable/647f7dd6f4ccf8a8dec44fd2), secondary). And a card that is not on Dell's list counts as a third-party card: in one thread the fan floor rose from 7% to 29% ([Dell community](https://www.dell.com/community/en/conversations/poweredge-hardware-general/r740-gpus/669898868e75fa46cbe79aa0), secondary), which means more noise and about 10 to 20 W more fan power (est.).

**What fits a 2U:** blower 2-slot consumer cards (3090 Turbo class, power-capped) and datacenter or workstation cards: used RTX A6000 48GB about US$4,200 to $4,600 from US sellers in Dec 2026 ([GPUDojo](https://gpudojo.com/a6000), secondary), RTX PRO 6000 Blackwell Max-Q 96GB 300 W from €16,390 in Europe ([GPUPrix](https://gpuprix.com/eu/gpus/rtx-pro-6000-blackwell), secondary). Triple-slot 3090, 4090 and 5090 cards need a 4U case or a tower (H12SSL build, P620, 7865); Dell's 7920 explicitly excludes the 3080/3090.

**GPU kit prices for the R740/R740xd** (eBay listings via search summary, secondary): riser 1 GPU kit with shroud and cable US$149 to $169; riser 2 GPU with cage €89 (German seller); high-performance fans about US$40 to $46 each, six needed; 1100 W PSUs £20 net each at Bargain Hardware (read 2026-12-26). About **€550 to €650 in parts (est.)**. Dell's boxed kit 490-BEIX was listed on eBay.de at €1,499.95.

## 3. Memory path

### Price per GB now

| Memory | Price | €/GB | Source |
|---|---|---|---|
| DDR4-2400 32GB RDIMM | €259.99 incl. DE VAT (the English page shows €218.48 net) | 8.1 | [ServerShop24](https://www.servershop24.de/en/components/memory/) |
| DDR4-2400 32GB RDIMM | £180 incl. VAT (2026-09-20) | 6.7 | Bargain Hardware, memory #13597 |
| DDR4-2933 32GB RDIMM | €349.99 | 10.9 | [ServerShop24](https://www.servershop24.de/komponenten/arbeitsspeicher/ddr4/pc4-2933/32gb/) |
| DDR4-2933 64GB RDIMM or LRDIMM | €699.99 | 10.9 | [ServerShop24](https://www.servershop24.de/komponenten/arbeitsspeicher/ddr4/pc4-2933/64gb/) |
| DDR4-3200 64GB RDIMM | €999.99 | 15.6 | [ServerShop24](https://www.servershop24.de/komponenten/arbeitsspeicher/ddr4/pc4-3200/64gb/) |
| DDR4 64GB LRDIMM | £264 each (sibling note; not offered in the R740 configurator today) | ~4.9 | Bargain Hardware |
| DDR5-4800 32GB RDIMM | €1,499.99 | 46.9 | [ServerShop24](https://www.servershop24.de/komponenten/arbeitsspeicher/ddr5/) |
| DDR5-4800 64GB RDIMM | US$1,700 to $2,755; refurbished median US$44.06/GB on 2026-12-11 | ~36-43 | [MemoryClearance](https://www.memoryclearance.com/prices/ddr5-rdimm-64gb), [NEMIX, 2026-11-30](https://nemixram.com/blogs/news/ddr5-rdimm-price-per-gb), secondary |
| **RAM inside a used server** | R740xd 256GB for €2,251 including the server | **8.8** | sibling note |

ServerShop24's German pages show prices with 19% German VAT; its English pages show the same items about 16% lower (€699.99 versus €588.23), so read the German page for gross prices. TrendForce put server DRAM contract prices up 53 to 58% quarter on quarter in 2Q26 ([computingforgeeks, 2026-12-03](https://computingforgeeks.com/first-rackmount-server-homelab/), secondary). **Conclusion: DDR5 is 4 to 5 times DDR4 per GB today, and RAM that ships inside a used server is the cheapest RAM there is.** That is the main reason the pick is a 2019 platform.

### Slots, ceilings and speed

- **R740/R740xd:** 24 slots, 6 channels per CPU, RDIMM or LRDIMM, "3TB max", up to 2933 MT/s; "two DIMMs per channel at 2933 MT/s with select" 2nd-gen CPUs; 64GB RDIMM 2933 at 1 DPC ([Technical Guide](https://i.dell.com/sites/csdocuments/shared-content_data-sheets_documents/en/aa/poweredge_r740_r740xd_technical_guide.pdf)). Gold 6252 and 6248 are 2nd-gen parts. RDIMM and LRDIMM cannot be mixed, so the upgrade path follows what the box ships with.
- **R750:** 16 DIMMs per CPU, DDR4-3200, RDIMM, LRDIMM or 3DS ([R750 guide](https://i.dell.com/sites/csdocuments/Product_Docs/en/poweredge-r750-technical-guide.pdf)).
- **R7525:** 32 DIMMs, "4 TB of memory, and speeds up to 3200MT/s", 8 channels per socket, 2 DPC ([R7525 guide](https://i.dell.com/sites/csdocuments/Product_Docs/en/dell-emc-poweredge-r7525-technical-guide.pdf)).
- **H12SSL-i:** 8 slots, 8 channels, DDR4-3200 RDIMM, "Up to 2TB" ([Supermicro](https://www.supermicro.com/en/products/motherboard/h12ssl-i)).
- **P620:** 8 slots, 8 channels, 512GB at launch, 1TB with 128GB RDIMMs in later PSREF versions (secondary).
- **R730 today:** 12 usable slots (CPU2 empty), 4 channels per CPU; a second E5-2699 v4 doubles both (memory #5903, #19655).

**For CPU inference,** token speed scales with memory bandwidth. One socket of the pick has 140.8 GB/s, 1.8 times the R730's 76.8 GB/s; both sockets together reach 281.6 GB/s on paper, but llama.cpp across two NUMA nodes does not double (est.). An 8-channel DDR4-3200 socket (EPYC, Threadripper PRO, Ice Lake) has 204.8 GB/s. None of these is close to a GPU; the GPU slots are the real AI path.

## 4. Storage for replication between two hosts

- **Two hosts means ZFS replication, not Ceph.** Proxmox Ceph wants "at least three (preferably) identical servers" and "Avoid RAID controllers. Use host bus adapter (HBA) instead" ([pveceph](https://pve.proxmox.com/pve-docs/chapter-pveceph.html)). Proxmox storage replication works only on local ZFS, at intervals of one minute to a week, and a hard node failure can lose data written since the last sync ([pvesr](https://pve.proxmox.com/pve-docs/chapter-pvesr.html)). Planned migrations lose nothing.
- **Hardware consequence:** both hosts need disks that ZFS can see directly (an HBA330, or a PERC in HBA mode) and similar fast capacity on both sides. The R730's four PERC H730 virtual disks are all spinning disks today (`lsblk`, 2026-12-26), so the R730 needs NVMe too.
- **R740xd:** "Up to 24 x 2.5" SAS/SSD/NVMe" front bays, plus mid and rear bays ([Technical Guide](https://i.dell.com/sites/csdocuments/shared-content_data-sheets_documents/en/aa/poweredge_r740_r740xd_technical_guide.pdf)). NVMe bays depend on the backplane: ask the seller which one the €2,251 unit has. With an NVMe configuration, the GPU limit drops to two.
- **R740 (non-xd):** Rev. A09 lists only SAS/SATA front bays, so NVMe goes on PCIe cards, which compete with the GPU slots.
- **R750 and R7525:** Gen4 NVMe front bays, up to 24.
- **H12SSL-i:** 2x M.2 Gen4 x4 and "2 NVMe via single SlimSAS x8", plus x16 slots for bifurcation adapters ([Supermicro](https://www.supermicro.com/en/products/motherboard/h12ssl-i)).
- **R730 slots for NVMe:** with one CPU only slots 5, 6 and 7 work; "To use PCIe slots 1 through 4 on the risers 1 and 2, both the processors must be installed" ([R730 Owner's Manual](https://dl.dell.com/topicspdf/poweredge-r730-dsms_owners-manual_en-us.pdf) via search summary, secondary). Slot 5 holds the T4 (`dmidecode`, bus 06:00.0). That leaves slots 6 and 7 for both an NVMe adapter and a fast NIC, unless the network goes on the daughter card (next section).

Used U.2 drive prices are in the [SSD research](2026-11-12-ssd-upgrade-cost-benefit.md) and the sibling note (Samsung PM9A3 7.68TB €1,658 + €84 shipping from the US).

## 5. Networking

- **R730 today: no 10GbE.** The network daughter card is a Broadcom BCM5720 4x 1GbE (`lspci`, `ethtool`: all four ports top out at 1000 Mb/s; read 2026-12-26). eno1 carries vmbr0, eno2 the camera VLAN, eno3 and eno4 are free (memory #7070). Dell offered the R730 with "4x 1GbE, 4x 10GbE, or 2x 10GbE + 2x 1GbE" daughter cards (Technical Guide Table 2).
- **Two ways to give the R730 a fast link:**
  - A PCIe card in slot 6 or 7 (x8 Gen3, enough for 2x 25G). Bargain Hardware's configurator, read 2026-12-26, net prices: Intel X520-DA2 2x 10G £20, X710-DA2 2x 10G £40, Supermicro AOC-S25G-m2S 2x 25G £35. With VAT, about €30 to €58.
  - Swap the daughter card for a 2x 10G SFP+ + 2x 1G one (Dell X520+I350 or X710+I350; £15 and £12 net in the R740 configurator). This keeps two 1G ports for eno1 and eno2 and leaves slots 6 and 7 free for NVMe. I did not confirm that the 14th-generation part numbers fit the R730's 13th-generation slot.
- **R740/R740xd:** daughter cards "4 x 1GbE, 2 x 10GbE + 2 x 1GbE, 4 x 10GbE, 2 x 25GbE" (Technical Guide Table 3). The QLogic QL41262 2x 25G SFP28 daughter card is £25 net at Bargain Hardware (2026-12-26), so the R740xd needs no PCIe slot for networking.
- **R750 / R7525:** OCP 3.0 slot (Gen4) plus 2x 1G LOM (Dell guides). **H12SSL-i:** 2x 1G onboard; fast NICs take a PCIe slot. **P620:** 10G RJ45 onboard (ServerShop24 listing).
- **Topology:** a direct DAC cable between the two hosts carries replication, migration and a second corosync link, with no switch. Proxmox Ceph would want 10 Gbps or more for its own traffic; for ZFS replication of two hosts, 2x 10G or 2x 25G is plenty (est.). Cable price not checked.

## 6. Power and noise at idle

| Machine | Idle W | Source | Idle €/yr |
|---|---|---|---|
| R730 (as is, average, not idle) | 277 | iDRAC, 7-day average (sibling note) | 324 |
| R740 / R740xd, dual socket | 50 tuned floor; 100-150 typical (est.) | [SPECpower R740, 2x 8280](https://www.spec.org/power_ssj2008/results/res2019q2/power_ssj2008-20190409-00952-power.html) 49.8 W active idle; no dated homelab wall reading found by me or by [computingforgeeks](https://computingforgeeks.com/first-rackmount-server-homelab/) | 117-176 |
| HPE DL380 Gen10 | 81 in a review; 49.3 SPECpower floor | ITPro review via search summary, secondary; [SPECpower](https://open.spec.org/power_ssj2008/results/res2018q3/power_ssj2008-20180828-00850.html) | 95 |
| H12SSL-i + EPYC (7302 measured) | 68 (2 DIMMs, wall) to 99 (8 DIMMs, 1U, performance mode) | [STH forum](https://forums.servethehome.com/index.php?threads/xeon-scalable-vs-epyc-idle-power-consumption.39037/), [STH 7302P review](https://www.servethehome.com/amd-epyc-7302p-review-a-category-killer/), secondary | 80-116 |
| Lenovo P620 3975WX | ~70 (HEXUS); 145 with a 3995WX (STH); cold-boot idle bug reports up to 260 | search summary, secondary | 82-170 |
| A GPU at idle | RTX 4090 19 W (NVIDIA); RTX 3090 21 W, Linux bugs 80-115 W (sibling note) | [NVIDIA](https://www.nvidia.com/en-us/geforce/graphics-cards/40-series/rtx-4090/) | 22-25 each |

When the two hosts share the load, the second host's idle cost is the extra: about €120 to €180 a year for the pick (est.). Noise: Dell's 14th-generation paper gives the R740 5.0 to 5.2 bels of sound power at idle, and HPE gives the DL380 Gen10 4.4 to 4.8 bels ([computingforgeeks](https://computingforgeeks.com/first-rackmount-server-homelab/), secondary); a GPU and the high-performance fan kit raise both. The R730 already sets the room's noise level, so a second 2U server of the same family adds about the same again.

## 7. Shortlist, buyable now for Sofia

1. **Dell R740xd 24x 2.5", 2x Gold 6252, 256GB** (the pick). €2,251 on eBay.de from a Polish seller, free shipping (sibling note). Day-one extras: QL41262 2x 25G daughter card £25 net; an HBA330 if the unit has a RAID controller (not priced). Later: GPU kit €550 to €650 (est.), then up to three 300 W double-width GPUs, or two with an NVMe backplane. **Ceiling:** 3TB RAM, 3 GPUs, 24 NVMe. Check before buying: 24x 2.5" chassis (GPUs need it), backplane type, PSU wattage (1100 W or more for GPUs), riser set.
2. **Dell R740 8x 2.5", 2x Silver 4208, 256GB**, €2,390, Poland (sibling note), plus 2x Gold 6248 at £65 net each from Bargain Hardware (2026-12-26), about €2,576 total (est.). Same GPU ceiling, fewer bays, no front NVMe. Choose it only if the xd listing is gone. Bulgarian alternative: OutletPC.bg R740, 2x Gold 6132, 128GB, 4x 10G, 2x 1100 W, €1,549 incl. VAT, 3-month warranty, **out of stock** on 2026-12-26 ([outletpc.bg](https://outletpc.bg/dell-poweredge-r740-44418/)). Kvantservice.bg lists R740xd units from €1,500 with 128GB (search summary, secondary; the site returned 403).
3. **Bargain Hardware R740 build-to-order**, shipped with "any duties" included for Bulgaria (product page): chassis with 8 PCIe slots £140, 2x Gold 6248 £130, 2x 1100 W PSU £40, 25G daughter card £25, BOSS-S1 2x 240GB £140, new rails £100, all net, about €824 with VAT (est.). The configurator showed no RAM in stock today, so add 8x 32GB DDR4-2933 from ServerShop24 (€2,800) for about €3,624 (est.). 3-year return-to-base warranty; it costs €1,400 more than option 1.
4. **Supermicro H12SSL-i + EPYC 7532 build** (the runner-up). Board and CPU US$1,520 to $1,720 from Chinese sellers on eBay (listings 3 to 9 months old, search summary, secondary), plus 20% import VAT (est.), 8x 32GB DDR4 €2,800, 4U case, ATX PSU of 1,300 W or more and SP3 cooler €400 to €600 (est.): about **€4,700 to €5,200**. **Ceiling:** 2TB RAM, 5 x16 Gen4 slots, consumer 3-slot cards in a 4U or tower case. IPMI BMC onboard. AMD, so no guaranteed live migration with the R730.
5. **Lenovo P620, Threadripper PRO 3975WX**, B-grade, €1,599.99 at ServerShop24 with 32GB, 6 in stock ([listing](https://www.servershop24.de/lenovo-p620-tower-workstation/a-138398/)); about €4,400 with 256GB (est.). Quietest and lowest idle of the list, 10G onboard, 2 double-width GPUs, 1TB ceiling. Against it: a workstation with no BMC (no remote console or power control found in Lenovo's spec; not verified), AMD, 8 slots only, and the 1000 W PSU caps two GPUs at about 230 W each.
6. **Newer Intel, for the record:** ServerShop24 sells the R750 24x 2.5" with 2x Gold 6330 (56 cores) and 32GB for €7,400 incl. VAT ([category](https://www.servershop24.de/en/server/dell/poweredge-r-series/r750/24x-2-5-sff-chassis/); the English page shows €6,218.48 net); with 256GB of DDR4-3200 that is about €11,400. Bargain Hardware lists an R750 chassis from £2,718 incl. VAT (search summary, secondary). Newegg lists a refurbished R760 with 2x Gold 6430 and 256GB DDR5 at US$22,873 (search summary, secondary). Both are the newest-generation shape, at 5 to 10 times the pick's price.

Considered and dropped: **HPE DL380 Gen10** (€1,299.99 at [ServerShop24](https://www.servershop24.de/hpe-dl380-gen10-v2-rack-server/a-130370/) with 32GB and only the primary riser; about €3,750 with 256GB plus GPU risers; HPE's own pages disagree on whether firmware packs need an active warranty, per a [search summary](https://support.hpe.com/hpesc/public/docDisplay?docId=a00026884en_us&docLocale=en_US) of HPE's documents); **R7525** (EU refurbished chassis €5,600 at Renewtech on a page about 479 days old, secondary); **Precision 7920** (Intel and 3 double-width GPUs, but Dell excludes the 3080/3090, and I found no EU price).

## What I could not verify

- eBay.de blocked every search from this network ("Error Page", 2026-12-26, headless and headful browsers), so I could not re-read the €2,251 R740xd or €2,390 R740 listings; they come from the sibling note read earlier today. Their backplane, PSU wattage and riser set are unknown.
- Bargain Hardware's R750 and category pages stayed behind a Cloudflare check; the R750 chassis price is from a search summary. Its R740 configurator showed no RAM options today, so the £264 64GB LRDIMM price from the sibling note is unconfirmed. How Bargain Hardware charges VAT to a private buyer in Bulgaria is not confirmed.
- No dated wall-meter idle measurement of an R740 or R740xd in a stated configuration exists in what I found; 100 to 150 W is an estimate. No idle figure for the R750, R7525, Precision 7920 or 7865.
- Whether a 14th-generation Dell X520+I350 or X710+I350 daughter card works in the R730.
- Whether a power-capped RTX 3090 Turbo runs stable in an R740 with Dell's fan control; no first-hand report found.
- Live migration between Broadwell and Cascade Lake on `x86-64-v3` is from Proxmox's documentation, not tested here; the AMD restart time per VM is an estimate.
- The Dell R740xd Installation and Service Manual riser table (dell.com returned 403); I saw it only through a search summary. The GPU counts above come from the Technical Guide's R740xd table, which I read in full.
- Whether the Precision 7920 and the P620 have any out-of-band management.
- Import VAT and customs handling for the Chinese H12SSL-i bundles into Bulgaria; the USD to EUR conversion of those listings.
- How many double-width cards fit on the H12SSL-i in a given 4U case; it depends on slot spacing and the case, which I did not check.
