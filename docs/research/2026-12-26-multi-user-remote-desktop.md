# Multi-user remote desktops for people and their agents

Date: 2026-12-26. Question from Viktor: give several people, and each person's agents, their own desktop at the same time, so that GUI apps can be clicked in parallel without anyone being signed out. Apps that still need clicks: Bambu Studio (Sofia P2S), and on Windows VM 300: iVMS-4200, Paradox BabyWare, Viber Desktop. Web apps are out of scope (in-cluster Chrome covers them).

## Short answer

**Recommended: split by app.** Give each person a Linux desktop pod for Bambu Studio, and keep the three Windows-only apps on VM 300 with the console lock that exists today. Bambu Studio ships official Linux builds, the cluster already reaches the P2S, and per-user Linux desktops cost $0 and give every person and agent their own X display, so the one app that two people want at once runs in parallel without a licence.

**Runner-up: Windows Server 2025 Standard + RDS per-user CALs on one VM.** This is the only licensed way to run several Windows desktops at once on one VM on this host. It costs about $2,259 for 2 users or $2,580 for 3 users at Microsoft list prices, and it also replaces VM 300's Windows 10, which last got a security update in October 2025.

What "t3os" is: a real project, released on 2026-12-25 by the T3 Code team (pingdotgg). It is an installer that turns a spare PC into an Ubuntu 26.04 box for agents, with one private X display per agent session. It does not fit as a product here (it wipes a whole machine, it has one OS user, and it runs no Windows apps), but its design is the right one to copy for the Linux part.

## Comparison

| Option | Parallel users | Agents per session | Apps covered | One-time / monthly cost | Effort | Risks |
|---|---|---|---|---|---|---|
| 1a. termsrv.dll patch (RDP Wrapper, TermsrvPatcher) on VM 300 | Several RDP sessions | Yes, one Windows-MCP per session, if each session stays connected | All 4 | $0 | Low | Breaks the Windows 10 licence terms (clauses quoted below); third-party patch of a system DLL; Windows 10 is out of support |
| 1b. Windows Server 2025 Standard + RDS on one VM | Several RDP sessions | Yes, as 1a | All 4, if each installs on Server (not tested) | ~$2,259 (2 users), ~$2,580 (3 users); $0 for a 180-day evaluation | High: new VM, move apps, RD Licensing | Spend; app installers may refuse Server; agents need a connected session each |
| 1c. Windows 10/11 Enterprise multi-session | n/a | n/a | n/a | Azure only | n/a | Not allowed outside Azure Virtual Desktop |
| 1d. One Windows VM per person | 1 per VM | Yes, one Windows-MCP per VM | All 4 (each VM needs its own installs) | $199.99 per Windows 11 Pro licence; 90-day Enterprise evaluation free | Medium | Host CPU is not on the Windows 11 supported list; about 6 to 8 GiB RAM and 2+ vCPU per VM |
| 2. Linux desktops on one Linux VM (xrdp or Xvnc per user) | Many | Yes, xdotool on each `DISPLAY` | Bambu Studio, Viber (native Linux); iVMS under Wine | $0 | Medium | Shares RAM with whatever else the VM runs; Wine apps per app |
| 3. Per-user desktop pods in Kubernetes (linuxserver `bambustudio`, Selkies, existing `wine_app` module) | One pod per person | Yes, xdotool in each pod | Bambu Studio; iVMS via `wine_app` (worked 2026-10) | $0 | Medium | Worker memory requests are already 88 to 99% committed; iVMS in-cluster needs the camera route re-added |
| 3b. Kasm Workspaces Community Edition | Up to 5 concurrent sessions | Yes, X11 per session | Linux apps | $0 for non-commercial use | High: own control plane | 5-session cap; KasmVNC was slower than TigerVNC in our benchmark |
| t3os | Agents of one OS user | Yes, built in | Linux apps only | $0 | Needs a spare PC that it wipes | Alpha 0.0.6, one day old |

## Measured capacity (2026-12-26, read-only)

Proxmox node `pve` (Sofia), from the Proxmox API:

| Measure | Value |
|---|---|
| CPU | Xeon E5-2699 v4, 44 threads; 74.5% busy; load average 33.1 / 28.0 / 28.0 |
| RAM | 267.3 GiB total, 212.7 used, 32.5 free, 54.6 available (KSM shares 36.9 GiB) |
| Allocated to the 11 running VMs | 248.1 GiB and 124 vCPUs, so 19.2 GiB of RAM is not promised to any VM |
| VM 300 | 12 GiB allocated, 11.6 GiB in use, 16 vCPUs |

Kubernetes workers (from `kubectl describe node`): memory requests are 88% (node2, node3, node5), 90% (node4) and 99% (node1) of allocatable; actual use is 43% to 62%. A new desktop pod has room on actual use, but the scheduler sees about 3 to 4 GiB of unrequested memory per worker.

VM 300 (over SSH, read-only): Windows 10 Pro 22H2, build 19045.6456, `termsrv.dll` 10.0.19041.6456, licence channel `VOLUME_KMSCLIENT` activated against `vlmcs.viktorbarzin.me`. `quser` showed `wizard` Active on the console and `emo` Disconnected (session 4).

Printer reach: at 10:27 UTC the P2S (192.168.1.110) did not answer from the devvm or from the Bambuddy pod ("No route to host"), so it was probably off. `docs/architecture/bambuddy.md` records that the Bambuddy pod normally talks to it on MQTT 8883, FTPS 990 and camera 322.

## Option 1: several people on Windows

### 1a. termsrv.dll patches on Windows 10 Pro 22H2

Technical state:
- RDP Wrapper (stascorp/rdpwrap) last released v1.6.2 on 2017-12-27; it does not patch `termsrv.dll` itself but loads per-build offsets from an INI file ([README](https://github.com/stascorp/rdpwrap)). The community INI at [sebaxakerhtc/rdpwrap.ini](https://github.com/sebaxakerhtc/rdpwrap.ini) was updated 2026-11-16 and has a `[10.0.19041.6456]` section, which matches VM 300's `termsrv.dll`. So it would very likely work on VM 300 today (not tried).
- TermsrvPatcher ([fabianosrc/TermsrvPatcher](https://github.com/fabianosrc/TermsrvPatcher)) patches the DLL in place. Its README marks it "legacy" in favour of RDPControl and says "A matching pattern, in turn, does not confirm that concurrent RDP sessions work on that build." It restarts Remote Desktop Services, which would drop the current sessions.
- The RDP Wrapper README lists known faults: antivirus removing it, and Terminal Service failing to start after some updates.

Licence: the Windows 10 licence terms ([OEM terms PDF](https://www.microsoft.com/content/dam/microsoft/usetm/documents/windows/10/oem-pre-installed/UseTerms_OEM_Windows_10_English.pdf), section 2) say:
- 2.a: "we grant you the right to install and run one instance of the software on your device (the licensed device), for use by one person at a time".
- 2.c(iv): you may not "work around any technical restrictions or limitations in the software".
- 2.d(v) Remote access: "No more than once every 90 days, you may designate a single user who physically uses the licensed device as the licensed user. The licensed user may access the licensed device from another device using remote access technologies. Other users, at different times, may access the licensed device from another device using remote access technologies, but only on devices separately licensed to run the same or higher edition of this software."

A patch that lets two people use one Windows 10 Pro install at the same time conflicts with 2.a, 2.c(iv) and 2.d(v). I read the OEM text; the retail page returned 404 and its PDF returned 403, so I did not compare the retail wording. VM 300 activates on the KMS client channel, so the governing terms are whatever licence Viktor holds for it; the earlier session's finding that `stacks/kms` (vlmcsd) is an emulator and not a licence applies to VM 300's own activation and to Office 2024 on it (`playbooks/vm300.yml`, "Windows and Office 2024 + Project 2024 activate against the homelab KMS").

Windows 10 itself: support ended on 2025-10-14, and after that only paid ESU devices get security updates; for organisations ESU is $61 per device for year one, doubling each year ([Microsoft Learn, ESU](https://learn.microsoft.com/en-us/windows/whats-new/extended-security-updates)). VM 300's build 19045.6456 is the 2025-10-14 update KB5066791 ([Microsoft Support](https://support.microsoft.com/ru-ru/servicing/os/windows-10/2025/10/october-14-2025-kb5066791-os-builds-19044-6456-and-19045-6456)); later ESU builds exist (19045.6575 in November 2025, 19045.6691 in December 2025), so VM 300 has had no Windows security update for about 14 months.

### 1b. Windows Server 2025 + Remote Desktop Services

Facts:
- Core licensing: all physical cores must be licensed, minimum 16 per server; Standard then covers two OSEs ([Windows Server 2025 licensing guidance](https://www.microsoft.com/licensing/guidance/Windows-Server-2025)). Standard is "Suggested MSRP: $1,176" for 16 cores ([Windows Server pricing](https://www.microsoft.com/en-us/windows-server/pricing)). The host has 22 physical cores, so 22 core licences: $1,176 x 22/16 = about $1,617 at MSRP (16-pack plus three 2-core packs; the 2-core pack price is my pro-rata assumption).
- RDS CAL: Microsoft Store US lists "Windows Server 2025 Remote Desktop Services CAL - 1 User CAL" at $264.00 and the 5-user pack at $1,314.00 (fetched 2026-12-26, [store page](https://www.microsoft.com/en-us/d/windows-server-2025-remote-desktop-services/dg7gmgf0pwhb)).
- An RDS CAL is on top of the Windows Server CAL: "CALs are required for every user or device accessing a server" (pricing page footnote 2). Microsoft does not list a Windows Server CAL price; resellers list about $50 to $57 per user (see Unverified).
- Total per the above: 2 users about $1,617 + 2 x $264 + 2 x $57 = **$2,259**; 3 users about **$2,580**. The earlier "~$2,500+" figure holds for 3 users.
- Grace period: "There's a licensing grace period of 120 days during which no license server is required" ([Learn, RDS CALs](https://learn.microsoft.com/en-us/windows-server/remote/remote-desktop-services/rds-client-access-license)). Per-user CALs "Can't be tracked within a workgroup" and "licensing isn't enforced", so compliance is on the owner.
- Without the RDS role, Windows Server allows two concurrent remote connections for administration with no RDS CALs ([Learn troubleshooting article](https://learn.microsoft.com/en-us/troubleshoot/windows-server/remote/troubleshoot-remote-desktop-disconnected-errors), section "Remote connections for administration"). These are for administering the server, not for daily app use.
- Evaluation: "This evaluation edition expires in 180 days" and must be activated online within 10 days; it can be converted to retail ([Evaluation Center](https://www.microsoft.com/en-us/evalcenter/evaluate-windows-server-2025)). Together with the 120-day RDS grace, a free trial of the whole design is possible.
- Hardware: Server 2025 needs SSE4.2 and POPCNT ([Learn, hardware requirements](https://learn.microsoft.com/en-us/windows-server/get-started/hardware-requirements)); the E5-2699 v4 has both, and unlike Windows 11 there is no processor list.

### 1c. Windows 10/11 Enterprise multi-session

"We don't allow customers to run Windows Enterprise multi-session in production environments outside of the Azure Virtual Desktop service ... Windows multi-session also won't activate against on-premises Key Management Services (KMS)." ([Learn, multi-session FAQ](https://learn.microsoft.com/en-us/azure/virtual-desktop/windows-multisession-faq)). Not an option on Proxmox.

### 1d. One Windows VM per person

- Windows 11 Pro is $199.99 on the Microsoft Store US (download or USB, fetched 2026-12-26, [store page](https://www.microsoft.com/en-us/d/windows-11-pro/dg7gmgf0d8h4)). One licence per VM: the terms allow "one instance of the software for use on one device, whether that device is physical or virtual" (Windows 10 OEM terms 2.d(iv)).
- Windows 11 Enterprise evaluation: 90 days, no key; on expiry "the desktop background will turn black", a "not genuine" notice shows, and "the PC will shut down every hour" ([Evaluation Center](https://www.microsoft.com/en-us/evalcenter/evaluate-windows-11-enterprise)).
- Sizing: Windows 11 VMs need 4 GB RAM, two or more vCPUs, 64 GB disk, Secure Boot and vTPM, and "The VM host processor must also meet Windows 11 processor requirements" ([Learn, Windows 11 requirements](https://learn.microsoft.com/en-us/windows/whats-new/windows-11-requirements)). VM 300 uses 11.6 of its 12 GiB with iVMS, SQL Server and two sessions, so 6 to 8 GiB per new VM is my estimate for one person.
- **Blocker found:** the host CPU (Xeon E5-2699 v4, Broadwell) is not on Microsoft's [Windows 11 24H2 supported Intel processors](https://learn.microsoft.com/en-us/windows-hardware/design/minimum/supported/windows-11-24h2-supported-intel-processors) list, which starts at Xeon E-2100 and Xeon Scalable. Microsoft says such devices "aren't guaranteed to receive updates, including but not limited to security updates" ([Microsoft Support](https://support.microsoft.com/en-us/windows/installing-windows-11-on-devices-that-don-t-meet-minimum-system-requirements-0b2dc4a2-5933-4ad4-9c09-ef0a331518f1)). The earlier plan of a Windows 11 Pro VM per person therefore runs on unsupported hardware here.
- Capacity: 19.2 GiB of host RAM is not allocated to any VM, so two more 8 GiB VMs fit on paper. The host CPU is 74.5% busy with load 28 to 33 on 44 threads, so CPU is the tighter resource.

### Agents on Windows sessions

Each user already runs Windows-MCP 0.9.1 as an HTTP server in their own session (`docs/architecture/t3-windows.md`). With several real sessions (1a, 1b) each agent would drive its own user's session, with no console lock. The condition: the session must have a live, unminimised remote display. Microsoft lists "a locked desktop" and "a minimized RDP window" as causes of UI automation failure and documents the client registry value `RemoteDesktop_SuppressWhenMinimized` = 2 ([Learn, Power Automate](https://learn.microsoft.com/en-us/troubleshoot/power-platform/power-automate/desktop-flows/ui-automation/uipi-issues)). Microsoft's own unattended robot solves this by opening its own RDP session per run: "Power Automate creates a remote desktop (RDP) session on the machine", and on Windows 10 and 11 it cannot run "if any active Windows user sessions are present" ([Learn, unattended flows](https://learn.microsoft.com/en-us/power-automate/desktop-flows/run-unattended-desktop-flows)). So an agent whose human is away needs a headless RDP client on the devvm holding that user's session open (for example FreeRDP under Xvfb); I did not test this.

## Option 2: Linux desktops on one VM

- Bambu Studio publishes official Linux AppImages for Ubuntu 22.04 and 24.04 in every release; the latest is v02.09.02.65, 2026-12-08 ([releases](https://github.com/bambulab/BambuStudio/releases)). Flathub has `com.bambulab.BambuStudio` 2.9.2.65, developer "Bambu Lab", verified (Flathub API).
- Reaching the P2S across subnets: since v1.10.0, "Users can now bind printers across different subnets by directly entering the printer's IP address and Access Code" ([v01.10.00.74 release notes](https://github.com/bambulab/BambuStudio/releases/tag/v01.10.00.74)). Wizard's Bambu Studio on VM 300 uses emo's Bambu cloud account (`docs/architecture/t3-windows.md`), which works from any network.
- xrdp: `MaxSessions` "0, unlimited session are allowed" and `Policy=Default` gives each user their own session ("U - Sessions are separated per user"), per the [sesman.ini man page](https://github.com/neutrinolabs/xrdp/blob/devel/docs/man/sesman.ini.5.in); v0.10.8 was released 2026-12-25.
- Viber has official Linux packages: `download.cdn.viber.com/desktop/Linux/viber.deb`, `.rpm` and `.AppImage` all answer 200, last modified 2026-12-01 (HEAD requests). Moving Viber would mean redoing the Viber relays, which run on VM 300 (`docs/architecture/viber.md`).
- iVMS-4200 under Wine worked in the cluster in October 2026 (ADR-0035, recipe `git show ec0ecbdd3:stacks/ivms/app/install.sh`); Emo moved it back to Windows for feel, clipboard and file transfer (memory #16021). BabyWare under Wine was never tried (memory #15955).
- Where: the devvm already has one OS account per person and runs their agents, but it has 31 GiB RAM shared with every Claude session, and it has no Xvnc, xrdp or xdotool installed today (Xvfb only). A separate small VM is the other choice. Either way it is an Ansible change (`playbooks/devvm.yml`).

## Option 3: per-user desktop pods in Kubernetes

- `linuxserver/bambustudio` exists, tracks Bambu Studio (latest tag v02.09.02.62-ls183, 2026-12-04), and is "based on Docker Baseimage Selkies"; "A GPU is optional, the CPU pipeline is fast enough"; "By default there is no authentication" and the web UI includes "a terminal with passwordless sudo" ([README](https://github.com/linuxserver/docker-bambustudio)). It must sit behind Authentik like every other app here. One container is one desktop; per-person means one pod per person.
- `linuxserver/webtop` is the full-desktop variant (active, last release 2026-12-21).
- Our own `modules/kubernetes/wine_app` already does "one Windows desktop app in its own pod: Wine, an X display, and noVNC" with sleep-when-idle and backups; it has no app today. A second call per person (for example `ivms-emo`) gives per-person displays. In-cluster iVMS needs the camera route back: on 2026-10-19 the pod-to-camera path was removed (memory #16021).
- Display protocol: ADR-0036 measured TigerVNC + noVNC at 29 ms p50 click-to-pixel, KasmVNC at 55 ms and neko at 144 to 164 ms; Selkies (now used by linuxserver images) was not measured.
- neko is one shared desktop that several people watch and pass control of ([README](https://github.com/m1k1o/neko)), so it does not give per-person desktops.
- Kasm Workspaces Community Edition: "Free for testing, nonprofit, and eligible non-commercial use", "Up to 5 concurrent sessions" ([Kasm docs](https://docs.kasm.com/docs/reference/license)). It brings its own manager, database and agent.
- Bambu Studio memory: a 160 mm lithophane slice peaks at about 3.4 GiB in the Bambuddy slicer (`docs/architecture/bambuddy.md`), so a desktop pod wants a 4 GiB limit. With worker requests at 88 to 99%, two or three such pods need either lower requests or freed room.
- Bambuddy already lets Viktor and Emo preview, slice and print in the browser at the same time; the desktop pod is only for work that needs the full Bambu Studio UI.

### Agents on Linux desktops

Each X display is independent, so agents drive them in parallel with `DISPLAY=:N xdotool ...` and a screenshot tool. Anthropic's reference [computer-use demo](https://github.com/anthropics/claude-quickstarts/tree/main/computer-use-demo) does exactly this: it runs xdotool against `DISPLAY=:{display_num}` on an X11 + VNC desktop. t3os's `desktop_mcp.py` (MIT, standard library only) is an off-the-shelf MCP server that gives each agent session its own display ([source](https://github.com/pingdotgg/t3os/blob/main/stick/root/usr/local/lib/t3os/desktop_mcp.py)).

## t3os

From the [repo](https://github.com/pingdotgg/t3os) and its `docs/daily-use.md`:
- "normal Ubuntu 26.04 Server with Claude Code, Codex, T3 Code and the settings that agents need. It is not a new Linux distribution." Alpha 0.0.6; MIT; latest commit 2026-12-26.
- "It erases the disk." It needs a spare x86 PC with 8 GB RAM and 128 GB disk; `sudo` needs no password.
- "An agent gets a private screen when it first needs one. It goes away when the session ends." Each screen is an Xvnc display in a systemd slice with `MemoryMax=6G`; people watch at VNC port 5999 (main screen) and 5910+N.
- All agents share one OS user. No Windows apps.

Fit: not a product for Viktor and Emo, because it wants its own bare-metal PC and has one user. Its per-session Xvnc + xdotool MCP is the pattern to copy for option 2 or 3.

## Unverified

- Windows Server CAL price: resellers list $50 to $57 per user (CDW $56.99 for EP2-25261; o365hq CSP $50), seen only in search results; CDW returned 403.
- Whether iVMS-4200, BabyWare and Viber Desktop install and run on Windows Server 2025. Viber and iVMS have no silent install (`docs/architecture/t3-windows.md`).
- Whether Windows-MCP 0.9.1 screen tools work in a second, non-console RDP session that is held open by a headless client.
- Whether Windows 11 setup refuses the E5-2699 v4 in a Proxmox VM or only warns; Microsoft's position on updates is quoted above.
- Whether the Windows Server evaluation licence terms forbid production use; the Evaluation Center page does not say.
- The 2-core pack price for Windows Server Standard; $1,617 assumes a pro-rata price.
- Whether RDP Wrapper with the 2026-11-16 INI actually starts concurrent sessions on VM 300; the INI has the build, but nothing was run.
- P2S reachability from the devvm or a new pod: the printer was not answering at 10:27 UTC.
