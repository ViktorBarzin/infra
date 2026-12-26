# Mac for iOS/macOS testing and local LLMs

**Date:** 2026-12-26. **Status:** research only. Nothing is bought; Viktor decides (zero-spend rule).
**Question:** which Mac to buy as an always-on home machine that (1) runs iOS Simulators, Xcode builds and up to 2 macOS VMs, and (2) runs local LLMs, and keeps doing both for 5 to 10 years.
**Related:** [2026-07-16 local LLM research](2026-07-16-local-llm-sota-and-upgrade.md) (what the Tesla T4 can and cannot run).

UK prices marked "Apple UK" were read from the live Apple UK configurator on 2026-12-26. Every other number carries its own source and date. "Est." means my estimate from bandwidth arithmetic, not a measurement.

## Recommendation

| | Config | Price (Apple UK, new) | What it runs | Why |
|---|---|---|---|---|
| **1. Cheapest that works** | Mac mini M6, 32GB, 1TB | **£1,799** (£899 + £400 RAM + £500 SSD) | Xcode, simulators, 2 macOS VMs. LLMs only with the VMs off: 30B-class MoE models (Qwen3.6-35B-A3B, gpt-oss-20b, Gemma 4 26B-A4B) at 45 to 69 tok/s | Newest chip, fastest single core for builds, 4 W idle. 32GB is the M6 ceiling, so it is a test box first. |
| **2. Best value for testing + mid LLMs** | Mac Studio M5 Max (40-core GPU), 64GB, 1TB | **£3,499** (£3,099 + £400) | Testing and 2 VMs and a 35B MoE model at the same time. 70B dense at ~13 tok/s with the VMs off | Same 64GB as the M5 Pro mini (£2,999), but 614 vs 307 GB/s, so twice the token speed and roughly twice the prefill, plus a bigger cooler, for £500 more. |
| **3. Max LLM (my pick)** | Mac Studio M5 Max (40-core GPU), 128GB, 1TB | **£5,099** (£3,099 + £2,000) | Everything at once: 2 VMs, simulators, and gpt-oss-120b (76 to 110 tok/s) or a 70B dense model (12.5 to 13.6 tok/s) | The only tier where testing and a 100B-class model fit together with headroom, and memory is the part that can never be added later. |

**My pick is option 3**, because the brief is "last 5 to 10 years, memory runs out first", and 128GB is the cheapest new Mac where testing plus a large model do not compete for memory. If local LLMs stay a side interest (today the homelab's LLM consumers mostly call Claude, and the T4 serves one paperless job), option 1 plus cloud models is the rational buy, and it costs £3,300 less.

Do not buy: the M5 Ultra 96GB (£5,499: more money than option 3 for 32GB less memory), the base M5 Max 36GB (£2,499: 36GB only, 460 GB/s), a 16GB M6 (153 GB/s and no room for an LLM next to Xcode), or a used M1/M2 Ultra (older GPU without per-core neural accelerators, so prefill is 3 to 4 times slower, and the 128GB units cost about the same as new; see [used market](#used-and-refurbished-market)).

A cheaper split that also works: M6 mini 32GB/512GB (£1,499) for testing plus a 128GB Ryzen AI Max+ 395 mini PC (£2,813) for LLMs, £4,312 total. It is £787 under option 3 and the Linux box could join the cluster, but its prefill is 3 to 5 times slower than an M5 Max and it is two machines.

## Comparison tables

### Price, memory, bandwidth

| Machine | Memory | Bandwidth (GB/s) | Price | £ per GB of memory | Source |
|---|---|---|---|---|---|
| Mac mini M6, 16GB/256GB | 16 | 153 | £899 new | £56 | Apple UK; [mini specs](https://www.apple.com/uk/mac-mini/specs/) |
| Mac mini M6, 32GB/512GB | 32 | 170 | £1,499 new | £47 | Apple UK |
| Mac mini M6, 32GB/1TB | 32 | 170 | £1,799 new | £56 | Apple UK |
| Mac mini M5 Pro 15C/16G, 64GB/1TB | 64 | 307 | £2,999 new | £47 | Apple UK |
| Mac Studio M5 Max 18C/32G, 36GB/512GB | 36 | 460 | £2,499 new | £69 | Apple UK; [Studio specs](https://www.apple.com/uk/mac-studio/specs/) |
| Mac Studio M5 Max 18C/40G, 64GB/1TB | 64 | 614 | £3,499 new | £55 | Apple UK |
| Mac Studio M5 Max 18C/40G, 128GB/1TB | 128 | 614 | £5,099 new | £40 | Apple UK |
| Mac Studio M5 Ultra 30C/64G, 96GB/1TB | 96 | 1,228 | £5,499 new | £57 | Apple UK |
| Mac Studio M5 Ultra, 256GB/1TB | 256 | 1,228 | £9,499 (64-core GPU) or £10,799 (80-core) new | £37 to £42 | Apple UK |
| Mac mini M4 Pro, 64GB (used) | 64 | 273 | £2,500 to £2,900 eBay UK asking | £39 to £45 | eBay asking prices, 2026-12-26 |
| Mac Studio M2 Max, 64GB/1TB (refurb) | 64 | 400 | £1,945 | £30 | [Hoxton Macs](https://www.hoxtonmacs.co.uk/collections/refurbished-mac-studio), 2026-12-26 |
| Mac Studio M2 Ultra, 128GB/2-4TB (refurb) | 128 | 800 | £5,245 to £5,495 | £41 to £43 | Hoxton Macs, 2026-12-26 |
| Mac Studio M2 Ultra, 192GB/1TB (refurb) | 192 | 800 | £7,095 | £37 | Hoxton Macs, 2026-12-26 |
| Mac Studio M1 Ultra, 128GB (used/refurb) | 128 | 800 | £3,800 to £4,400 | £30 to £34 | [eBay UK listing](https://www.ebay.co.uk/itm/168880503636), [RefurbMac](https://www.refurbmac.co.uk/refurbished-apple-mac-studio-13-1-m1-ultra-128gb-ram-1tb-ssd-a-early-2022.html) |
| Mac Studio M3 Ultra, 96GB/1TB (used) | 96 | 819 | £4,000 to £4,900 eBay UK asking | £42 to £51 | [eBay UK](https://www.ebay.co.uk/itm/137462354300) |
| GMKtec EVO-X2, Ryzen AI Max+ 395, 128GB/2TB | 128 | 256 | £2,813 (Amazon UK, 2026-12-09) | £22 | [GMKtec search summary](https://www.ratake.com/uk/mini-pc/gmktec-evo-x2-ai-mini-pc/128gb-2tb) |
| NVIDIA DGX Spark (GB10) | 128 | 273 | £5,199 to £6,499 | £41 to £51 | [Overclockers UK](https://www.overclockers.co.uk/pc-systems/business-computers-workstations/nvidia-dgx-spark), [CyberPower UK](https://www.cyberpowersystem.co.uk/page/nvidia/dgx-spark/) |
| RTX 5090 card only | 32 | 1,790 | £5,351 to £6,500 street (FE £1,799, sold out) | £167 to £203 | [specprice.co.uk](https://www.specprice.co.uk/cheapest/rtx-5090/), Dec 2026 |
| Used RTX 3090 card only | 24 | 936 | ~£1,170 (eBay UK sold, Nov 2026) | £49 | [pathau.co.uk](https://pathau.co.uk/prices/graphics-cards/rtx-3090/) |

Bandwidth for M4 Pro (273), M4 Max (410/546), M3 Ultra (819), M2 Ultra and M1 Ultra (800) and M2 Max (400) is from Apple's tech-spec pages ([Mac mini 2024](https://support.apple.com/en-gb/121555), [Mac Studio 2025](https://support.apple.com/en-gb/122211), [Mac Studio 2023](https://support.apple.com/en-gb/111835), [Mac Studio 2022](https://support.apple.com/en-gb/111900)), fetched 2026-12-26. Apple lists only 307 GB/s for the M5 Pro mini, so I assume 48GB and 64GB run at the same speed.

### Expected generation speed and support

Generation speed at short context. "No fit" means the weights exceed the default GPU memory limit. Prefill (reading the prompt) is in the next section.

| Machine | Qwen3.6-35B-A3B (MoE, ~20GB at 4-bit) | 27-32B dense, 4-bit | 70B dense, 4-bit (~40GB) | gpt-oss-120b (~63GB) | macOS support, est. |
|---|---|---|---|---|---|
| M6 32GB | 63 to 69 (MLX) [1] | 11 to 12 (Qwen3.8-27B, llama.cpp) [1] | no fit | no fit | to ~2033 |
| M5 Pro 64GB | 105 (MLX) [2] | 15.7 (Qwen3 32B, MLX) [2] | 7.3 (MLX) [2] | no fit at default limit | to ~2032 |
| M5 Max 64GB | est. 150+ | est. 28 to 33 | 12.5 to 13.6 [3] | no fit | to ~2032 |
| M5 Max 128GB | est. 150+ | est. 28 to 33 | 12.5 to 13.6 [3] | 76 to 110 [4] | to ~2032 |
| M5 Ultra (80-core) | not found | 48 (Qwen3.8-27B, MLX) [5] | ~25 (second-hand figure) [3] | not found | to ~2032 |
| M4 Pro 64GB, used | est. 75 | est. 11 | est. 6 | no fit | to ~2031 |
| M1/M2 Ultra 128GB, used | not found | not found | ~12 (M2 Ultra, second-hand) [6] | not found | M1 family is 6 years in already; est. ends 2027 to 2029 |
| Ryzen AI Max+ 395 128GB | 72 to 75 (Qwen3-30B-A3B) [7] | not found | ~5 [7] | 45 to 55 [8] | n/a (Linux/Windows) |
| DGX Spark | not found | not found | est. ~5 | 58.7 [9] | n/a |
| RTX 5090 32GB | 345 (Qwen3-30B-A3B) [10] | 59 (Qwen3.8-27B) [5] | no fit | no fit | n/a |
| 2x used RTX 3090 | not found | not found | 16 to 19.5, 31.9 with tensor split (one test) [11] | no fit | n/a |

[1] [HDZucht M6 benchmarks](https://github.com/HDZucht/Mac-Mini-M6-LLM-benchmarks), Oct 2026. [2] [Zenn M5 Pro 64GB test](https://zenn.dev/unchox/articles/mac-mini-m5-pro-64gb-local-llm-bench?locale=en), 2026-10-08. [3] [llmcheck.net index](https://llmcheck.net/models/llama-33-70b-on-m5-max/) citing tbreak and Vse Smart reviews; second-hand. [4] [oMLX run](https://omlx.ai/benchmarks/performance/g7tkuzat) (92 tok/s), [llmcheck.net](https://llmcheck.net/models/gpt-oss-120b-on-m5-max/) (76 to 110). [5] [MacStories M5 Ultra review](https://www.macstories.net/stories/m5-ultra-mac-studio-review-the-dream-mac-for-local-ai-agents/). [6] XiongjieDai's suite via [runaihome](https://www.runaihome.com/blog/dual-rtx-3090-vs-used-rtx-4090-local-ai-2026/). [7] [llamaperf Llama 3.3 page](https://llamaperf.com/model/llama-3-3), [hardware-corner](https://www.hardware-corner.net/strix-halo-llm-optimization/). [8] [Petronella Tech](https://petronellatech.com/ai/llm-benchmarks/hardware/ryzen-ai-max-pro-395/). [9] [llama.cpp DGX Spark bench](https://github.com/ggml-org/llama.cpp/blob/master/benches/dgx-spark/dgx-spark.md). [10] [gpubattle](https://gpubattle.com/guides/qwen3-30b-a3b-gpu-benchmarks). [11] [computingforgeeks](https://computingforgeeks.com/build-dual-rtx-3090-llm/).

For scale: the homelab's Tesla T4 runs qwen3-8b at 33 tok/s and could not run Qwen3.8-27B usefully (8 tok/s with co-tenants evicted) ([July research](2026-07-16-local-llm-sota-and-upgrade.md)). Even option 1 runs a 35B MoE model at about twice that speed.

## Reviews and known issues

**Mac mini M6** (announced 2026-08-25, on sale 2026-09-22, Apple's first 2nm chip per the [Apple newsroom](https://www.apple.com/newsroom/2026/08/apple-introduces-m6-and-m5-ultra-for-a-big-leap-in-performance-and-ai-compute/)).
- [AppleInsider](https://appleinsider.com/articles/26/10/02/m6-mac-mini-review-excellent-hardware-badly-hampered-by-too-small-ssd) (2026-10-02): "excellent hardware badly hampered by too-small SSD"; Geekbench 7 single-core 4,034, 23% over M4. Hard to recommend the 256GB base.
- [Techsponential](https://www.techsponential.com/reports/macminim6): highest single-core score the reviewer had seen; fan not audible.
- [Pokde](https://pokde.net/review/apple-mac-mini-m6-review): "right place, wrong time", because memory-shortage pricing hurts value.
- Community: the [HDZucht benchmark](https://github.com/HDZucht/Mac-Mini-M6-LLM-benchmarks) logged voltage regulators near 95 °C at minimum fan speed during long LLM runs and wrote a fan-control tool. Forum reports, each from a handful of users and none acknowledged by Apple: a startup date/time bug that 27.2 may fix, rear Thunderbolt ports ignoring a USB KVM switch, and front USB-C not powering a bus-powered hard drive ([MacRumors forums](https://forums.macrumors.com/forums/mac-mini.146/)).
- Bandwidth is 153 GB/s on the 16GB model and 170 GB/s on 24GB and 32GB ([Apple specs](https://www.apple.com/uk/mac-mini/specs/)). Ports are Thunderbolt 4.

**Mac mini M5 Pro.**
- [Macworld](https://www.macworld.com/article/3239233/mac-mini-m5-pro-review-killer-performance-at-a-lethal-price.html): "killer performance at a lethal price"; small and quiet, but the small enclosure gets loud under sustained heavy GPU load such as games.
- [Fstoppers](https://fstoppers.com/gear/mac-mini-m5-pro-review-fast-silent-desktop-photo-and-video-work-904700): silent under an hour of sustained load, 3.5% drift across repeated runs, multi-core 30.6% over M4 Pro.
- Thunderbolt 5, 10GbE option.

**Mac Studio M5 Max and M5 Ultra.**
- [Macworld M5 Max](https://www.macworld.com/article/3238319/mac-studio-m5-max-review.html) (4.5/5): Geekbench 7 multi-core 22% over M4 Max; the SSD speed jump is the headline; otherwise a chip update.
- [tbreak M5 Max](https://tbreak.com/mac-studio-m5-max-review-local-ai/): "remarkably quiet"; 128GB beat a DGX Spark-class GX10 on four models.
- [Engadget M5 Ultra](https://www.engadget.com/2263184/apple-mac-studio-m5-ultra-review/) (8.9/10): 20 to 30% over M3 Ultra, only ~10% over M5 Max in Geekbench AI; $5,499 start "out of touch" for individuals.
- [MacStories M5 Ultra](https://www.macstories.net/stories/m5-ultra-mac-studio-review-the-dream-mac-for-local-ai-agents/): fan inaudible while serving a model continuously; the RTX 5090 PC peaked at 567 to 577 W and warmed the room.
- No defect pattern found for either Studio in the sources I read.

**Power (Apple's own figures, [Mac mini](https://support.apple.com/en-gb/103253) and [Mac Studio](https://support.apple.com/en-gb/102027) pages, published 2026-09-22):**

| Machine (as measured by Apple) | Idle | Max |
|---|---|---|
| Mac mini M6, 16GB | 4 W | 70 W |
| Mac mini M5 Pro, 64GB | 6 W | 145 W |
| Mac Studio M5 Max 32-core GPU, 36GB | 7 W | 200 W |
| Mac Studio M5 Ultra 80-core GPU, 512GB | 9 W | 385 W |
| Mac Studio M1 Ultra 48-core, 64GB | 13 W | 215 W |

At idle, all of these cost under 80 kWh a year. Under sustained LLM load a Studio is well under a 5090 PC's 570 W.

## Upcoming releases and timing

- **No M6 Pro, M6 Max or M6 Ultra.** Gurman reported on 2026-06-25 that Apple stopped work on them to move faster to M7, and repeated on 2026-10-15 that Apple is "pretty much done" with M6 ([MacRumors](https://www.macrumors.com/2026/10/15/macbook-pro-m7-late-2027/)). The base M6 goes into the mini, an iMac and the entry 14-inch MacBook Pro.
- **Why the mini mixes M6 and M5 Pro:** with no M6 Pro coming, the newest Pro-tier chip is the M5 Pro from March 2026. Apple did the same in 2025 with an M4 Max and M3 Ultra Mac Studio. Gurman reported the mixed mini on 2026-07-22 ([MacRumors](https://www.macrumors.com/2026/07/22/mac-mini-m6-m5-pro-chips-rumor/)). So the M5 Pro mini is the newest Pro chip Apple has; it is not old stock.
- **Next Pro/Max chips:** M7 Pro and M7 Max reach the high-end MacBook Pro "at the end of next year" (late 2027). **M7 Ultra:** first half of 2028. MacRumors infers no new Mac Studio in 2027. No date for an M7 Mac mini ([MacRumors, 2026-10-15](https://www.macrumors.com/2026/10/15/macbook-pro-m7-late-2027/); Gurman's 2026-12-13 newsletter repeats it).
- **MacRumors Buyer's Guide** rates both the Mac mini and Mac Studio "buy now" as of late December 2026 ([guide](https://buyersguide.macrumors.com/)).
- **Prices:** Apple raised Mac prices on 2026-06-25 citing memory costs ([MacRumors Mac mini roundup](https://www.macrumors.com/roundup/mac-mini/)). TrendForce expects PC memory supply to fall in 2027 ([createpcs summary](https://www.createpcs.co.uk/blog/news/rtx-5090-uk-shortage-rtx-5080-november-2026/)). Waiting is more likely to cost money than save it.

Verdict: now is not a bad time. Every option above is at the start of a 15 to 24 month cycle, and the next Pro-tier desktop chip is at least a year out.

## Used and refurbished market

Checked 2026-12-26. eBay and CeX block plain curl from the devvm, so eBay figures are asking prices from search results, not sold prices.

- **Apple Certified Refurbished UK:** one Mac mini (M4 24GB/512GB, £1,019), no Mac Studio ([Apple refurb](https://www.apple.com/uk/shop/refurbished/mac/mac-mini)).
- **Hoxton Macs** (live product feed): M6 16GB/256GB £795, M5 Pro 24GB/512GB £1,485, M4 32GB/1TB £1,325 to £1,345, M2 Max 64GB £1,945, M2 Ultra 64GB £2,945 to £3,195, M2 Ultra 128GB £5,245 to £5,495, M2 Ultra 192GB £7,095 to £7,995. No M4 Pro above 24GB and no M3/M4 Ultra or Max above 36GB in stock.
- **eBay UK asking:** M4 Pro mini 48GB £2,100 to £2,600, 64GB £2,500 to £2,900; M1 Ultra 64GB £2,240 to £2,700; M1 Ultra 128GB £3,800 to £4,400; M2 Max 64GB £2,250 to £2,600; M3 Ultra 96GB £4,000 to £4,900.
- **M4 Max 128GB UK:** no UK listing found. US refurbished $7,350 to $7,850 ([eBay US](https://www.ebay.com/itm/257749297097)).

Reading: at 64GB and above, used costs £30 to £50 per GB, against £40 to £57 for new. The saving is real only for the M2 Max 64GB (£30/GB, 400 GB/s) and the M1 Ultra 128GB (£30 to £34/GB). Both are pre-M5 GPUs: on the same 7B test the M1 Ultra prefills at 1,030 tok/s against the M5 Max's 3,220 ([llama.cpp #4167](https://github.com/ggml-org/llama.cpp/discussions/4167)), and M1-family macOS support will likely be the first Apple-silicon support to end. A refurbished M2 Ultra 128GB at £5,245 costs more than a new M5 Max 128GB at £5,099. For 32GB or more, buy new.

## Local LLMs on Apple silicon

### Why unified memory helps, and where it stops

- The GPU reads the same memory as the CPU, so a 128GB Mac can hold a 60 to 90GB model that would need several NVIDIA cards.
- **Default GPU limit:** about 2/3 of RAM on machines up to 36GB and about 3/4 above that (community-documented; one measurement on a 128GB M3 Max under macOS 26.3 found 84%) ([openclawdc](https://openclawdc.com/mac-gpu-memory-limit/), [llamaperf](https://llamaperf.com/blog/m5-ultra-mac-studio-local-llm)). `sudo sysctl iogpu.wired_limit_mb=<MiB>` raises it until reboot. The Zenn tester saw the default at about 48GB on a 64GB M5 Pro.
- **The real limit is bandwidth.** Each generated token reads every active weight once, so generation speed is at most bandwidth divided by active model size. A 70B dense model at 4-bit is ~40GB: 307 GB/s gives a ceiling near 7.7 tok/s (measured 7.3), 614 GB/s near 15 (measured 12.5 to 13.6). That is why MoE models matter: Qwen3.6-35B-A3B reads ~3B active parameters per token and runs at 63 to 105 tok/s on chips that crawl on dense 27B models.

### Prefill is the Mac's weak spot, much less so on M5

Prefill is the time to read the prompt before the first token. It is compute-bound, where NVIDIA leads. The M5 generation added a neural accelerator to each GPU core and closed much of the gap.

| Test | Mac | NVIDIA / AMD |
|---|---|---|
| Llama 2 7B Q4_0, pp512, llama-bench ([#4167](https://github.com/ggml-org/llama.cpp/discussions/4167)) | M6 989; M5 Pro 1,340 to 1,621; M5 Max 3,220; M5 Ultra 4,945; M4 Max 886; M4 Pro 440; M1 Ultra 1,030 | not in this thread |
| Qwen3.8-27B, 6,091-token prompt ([MacStories](https://www.macstories.net/stories/m5-ultra-mac-studio-review-the-dream-mac-for-local-ai-agents/)) | M5 Ultra 1,701 (4.0 s to first token); M3 Ultra 414 (15.4 s) | RTX 5090 3,031 (2.0 s) |
| gpt-oss-120b | M5 Max 923 at 1k context, 2,022 at 4k (oMLX, two runs disagree) | DGX Spark 2,444 at pp2048, 1,567 at 32k depth ([llama.cpp bench](https://github.com/ggml-org/llama.cpp/blob/master/benches/dgx-spark/dgx-spark.md)); Strix Halo 340 to 685 ([Petronella](https://petronellatech.com/ai/llm-benchmarks/hardware/ryzen-ai-max-pro-395/)) |
| Qwen3-30B-A3B Q4_K_M | M5 Pro 1,459 (MLX) [Zenn] | RTX 5090 10,737 ([gpubattle](https://gpubattle.com/guides/qwen3-30b-a3b-gpu-benchmarks)) |

The M1-M4 rows used a 2023 llama.cpp build and the M5/M6 rows a 2026 build. On the newer build an M2 Ultra's pp512 rose from 1,238 to 1,489, so about 20% of any old-versus-new gap in this row is software. The M5 jump (M4 Max 886 to M5 Max 3,220) is far larger than that.

In practice: an agent or coding tool that sends 30k-token prompts waits ~15 to 30 s on an M5 Max per uncached prompt, ~10 s on a DGX Spark, and over a minute on M1-M4 Macs or Strix Halo (est. from the rates above).

### What fits at each memory tier

Reserve for the testing workload, my estimate: ~12 to 16GB for macOS, Xcode building and two simulators, plus ~8.2GB per running macOS VM (Tart's macOS images default to 8GB; [computingforgeeks](https://computingforgeeks.com/install-tart-macos-linux-vms-apple-silicon/) measured 8.2GB resident each). So about 30 to 34GB with both VMs up. Model sizes below are 4-bit unless noted; all models exist on Hugging Face as of 2026-12-26.

| RAM | LLM alone (testing idle) | LLM while testing with 2 VMs up |
|---|---|---|
| 16GB | 8-9B dense (Qwen3.5-9B, ~31 tok/s on M6 MLX) | nothing useful |
| 24GB | gpt-oss-20b (~13GB) with a raised limit | nothing useful |
| 32GB | Qwen3.6-35B-A3B, Gemma 4 26B-A4B, gpt-oss-20b, Qwen3.8-27B (slow) | nothing useful |
| 48GB | 35B MoE at 8-bit, 27B dense at 8-bit | 35B MoE at 4-bit (~20GB), tight |
| 64GB | Llama 3.3 70B (~40GB), Qwen3-Next 80B-A3B (45GB; swapped at default limit in the Zenn test) | 35B MoE at 4-bit with ~10GB spare |
| 96GB | gpt-oss-120b (59 GiB GGUF) with modest context | 70B dense at 4-bit |
| 128GB | gpt-oss-120b with long context, Nemotron 3.5 Bolt 74B-A9B | gpt-oss-120b (~60GB) with ~30GB spare |
| 256GB | Qwen3.8-Flash-Next (125B + 51B n-gram embeddings; 155 to 179GB peak at 4-5 bit per MacStories), GLM-5.3-Flash (320B/18B active) mixed 4/8-bit | same |

Not reachable under 256GB: GLM-5.3 (753B), DeepSeek-V4.1-Flash (763B per its Hugging Face metadata). Quality reference from the Zenn test (100 questions, ±9 points): Qwen3.6-35B-A3B scored 79 on MMLU-Pro against Claude Haiku 4.5's 84 and Sonnet 5's 86. Models a 32-64GB box runs are roughly Haiku-class, not frontier.

### Against non-Apple options at similar money

| Option | Strengths | Weaknesses |
|---|---|---|
| Mac Studio M5 Max 128GB, £5,099 | 128GB at 614 GB/s, quiet, 7 W idle, also the macOS test host | Prefill 2 to 3 times slower than NVIDIA; MLX/Metal software lags CUDA for new architectures |
| Ryzen AI Max+ 395 128GB, ~£2,813 | Cheapest 128GB (£22/GB), Linux, could join the k8s cluster | 256 GB/s: 70B at ~5 tok/s; prefill 340 to 685 on gpt-oss-120b; ROCm/Vulkan choice matters; still needs a separate Mac |
| DGX Spark, £5,199 to £6,499 | CUDA, best prefill of the 128GB boxes (2,444) | 273 GB/s, so generation equals Strix Halo; UK street price is 40 to 75% above its £3,700 May-2026 price |
| RTX 5090 PC, £5,351+ card alone | Fastest on anything under ~28GB (345 tok/s 30B MoE, 59 tok/s dense 27B, 10x the Mac's prefill) | 32GB only; spills to RAM drop to single digits; 570 W under load; card prices 3x launch |
| 2x used RTX 3090, ~£2,340 cards + est. £800 to £1,200 host | 48GB, 70B at 16 to 32 tok/s | ~700 W, noise, used cards, 48GB cap |

The Mac wins on memory per pound among new machines that are quiet and low-power, and it is the only option that also does the iOS testing. It loses to NVIDIA on prefill and on anything that fits in 32GB, and loses to Strix Halo on price per GB.

### LLMs and VMs on the same box

- **Memory is the conflict.** A macOS VM holds its full allocation, and GPU memory wired for a model is not swappable. On 32GB, a 20GB model plus two 8GB VMs does not fit; macOS will swap to the SSD, which wears it on an always-on machine. The Zenn tester ran an 80B model past the default limit on 64GB and the machine "couldn't run other work".
- **Bandwidth is shared.** Xcode builds and simulators draw on the same memory bus a model needs for every token, so expect slower tokens during builds. I found no measurement of this; it is an inference from how generation works.
- **Thermals:** fine on the Studio per every review read. On the minis, a long LLM run plus builds pushes the M6 regulators near 95 °C at minimum fan and makes the M5 Pro mini loud.
- **Licence:** macOS allows two macOS VMs on one Mac for development and testing (SLA section 2B(iii)); the Virtualization framework refuses a third ([computingforgeeks](https://computingforgeeks.com/utm-macos-vm-apple-silicon/)). Linux VMs do not count. Tart moved from `cirruslabs/tart` to [`openai/tart`](https://github.com/openai/tart) (GitHub redirect; release 2.43.0 on 2026-12-10).

## Lifespan

**macOS support history:**
- The newest Intel Macs (2019 16-inch MacBook Pro, 2019 Mac Pro, 2020 iMac) ran macOS 10.15 or 11 through macOS 26 Tahoe (2025), about 6 to 7 years of major upgrades. The 2018 Mac mini stopped at macOS 15 (2024) ([production-expert](https://www.production-expert.com/production-expert-1/intel-mac-users-apple-gives-12-month-countdown), [Wikipedia, macOS Sequoia](https://en.wikipedia.org/wiki/MacOS_Sequoia)). Apple then patches the last version for about 2 to 3 more years.
- macOS 27 (2026-09-14) supports every Apple-silicon Mac back to the 2020 M1 ([techlila](https://www.techlila.com/macos-27-golden-gate/)): 7 major versions so far for M1.
- So a Mac bought in late 2026 can expect major macOS upgrades to about 2032-2033. That is an estimate from history; Apple publishes no end dates.

**Xcode cadence** (from [Apple's Xcode system requirements](https://developer.apple.com/xcode/system-requirements/)): Xcode 15 needed macOS 13.5, Xcode 16 needed 14.5, Xcode 26 needed 15.6, Xcode 27 needs 26.6. Each September's Xcode requires the previous year's macOS, and the spring point release requires the current one (Xcode 16.3 needed 15.2, Xcode 26.4.1 needs 26.2).
- A Mac whose last macOS ships in September of year Y runs the year Y+1 Xcode until about spring Y+2, and can upload to the App Store until about April Y+3, when Apple starts requiring the next SDK. Xcode 27 SDK becomes mandatory in April 2027 ([appranker](https://appranker.net/blog/xcode-27-requirement)).
- Net: about 2 years of current-iOS testing after the last macOS upgrade. For a 2026 Mac that is roughly 2034 to 2035 (estimate). macOS support will not end its useful life inside 8 years; memory and model sizes are the tighter limit, as Viktor suspected.

## What I could not verify

- UK prices for a used M4 Max 128GB or M4 Pro mini 64GB on Back Market, CeX and Music Magpie (none listed or blocked). eBay UK figures are asking prices, not sold prices.
- Any measurement of the M5 Max on a 35B MoE or dense 27B model, the 64-core M5 Ultra, or the M5 Ultra on gpt-oss-120b. Those cells are estimates or blank.
- The M5 Ultra 70B figure (~25 tok/s) and the M5 Max 70B figures are second-hand through llmcheck.net; I did not read the original Vse Smart review.
- The default GPU wired limit percentage under macOS 27 (sources say 66 to 84%).
- Memory used by Xcode plus simulators; my 12 to 16GB reserve is an estimate.
- Whether the 256GB M5 Ultra option needs the 80-core chip (Apple's own spec page contradicts itself).
- Tom's Hardware's M5 Ultra numbers (page truncated) and AppleInsider's full M6 review (HTTP 403); I used search summaries for those.
- How much slower token generation gets during Xcode builds on the same machine.
- The future: Gurman's M7 timing and Apple's support length are reports and history, not commitments.
