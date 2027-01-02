# ADR-0071: The Precision is a Linked environment, switched on for agent work

- Status: accepted
- Date: 2027-01-01
- Amends: ADR-0054 (the rejected option "Dell Precision"), ADR-0053 (planned maintenance: "Off by default", "`end` switches it off")
- Related: ADR-0045 (Physical nodes), `docs/architecture/t3-precision.md`, `GLOSSARY.md` (Linked environment, Agent screen, Physical node, Opportunistic worker, State volume)

## Context

Viktor's agents on the devvm share one machine with every other user, and it has no GPU and no desktop an agent can own. The Dell Precision 5530 in London (Kubernetes node `dell-worker`) has 48 GB of memory and a GPU, and it is idle outside Maintenance windows. ADR-0054 rejected it for Windows work because it was shelved and powered off and only someone in London could boot it. Since 2026-12-31 an HA London plug (`switch.laptop_dock`) and BIOS WakeOnAc boot it from anywhere.

## Decision

- **A Linked environment on its worker Ubuntu.** The Precision keeps every role it has: Physical node, Opportunistic worker, the Island of a Maintenance window. When on, it joins the cluster as before. The account `wizard-agent` (no sudo) runs the upstream per-user T3 service on port 3773, and wizard's devvm T3 links to it as "Precision" through `t3-precision.viktorbarzin.me`. The host was devvm-only at first, as the Windows environments are; it is now published like wizard's own T3 host, so wizard's T3 apps add it as another machine (amendment below).
- **t3os ideas ported, not t3os installed.** t3os's installer erases whole disks, and the disk also holds Fedora, Windows and the State volume. The playbook installs the parts we need from a pinned t3os release: the desktop MCP server, `t3os-space` and its daemon, the per-screen memory limit and the sysctls browser sandboxes need. Each agent session gets its own **Agent screen**.
- **Full credentials on an encrypted home.** `wizard-agent` gets wizard's devvm credential set, a Vault token and a Pool key. Its home is on the State volume (ADR-0045), so a laptop taken from London cannot read them, and T3 does not start while the volume is closed.
- **Off by default; agents switch it off.** `homelab precision on` and `off` drive the plug. `off` refuses while a T3 turn runs there or a window is open or closing. No idle timer: the agent that switched it on switches it off when done.
- **A window's ending keeps it on during a running turn.** `end`, `abort` and every Drill ending skip the power-off when a T3 turn runs on the Precision, or when they cannot tell.

## Considered options

- **Install t3os.** Rejected: its installer takes the whole disk.
- **An agent account with no credentials, fed per task.** Rejected: agents there do the same work as on the devvm and need the same access. The encrypted home covers the theft case.
- **An idle timer that powers it off.** Rejected: a timer cannot see an agent between turns. The turn check guards `off`, and agents own the switch.

## Consequences

- The plug is switched outside Maintenance windows. A window's `start` can find the Precision already on.
- A laptop left on by an agent that forgot costs power until someone runs `homelab precision off`; `homelab precision status` shows it.
- The Precision holds admin credentials. A theft response includes revoking `wizard-agent`'s Vault token and the devvm keys it holds (`docs/runbooks/physical-node.md`, "After a theft").
- During the outage Drill the Precision's cut drops the devvm's traffic (the devvm is in `10.0.0.0/8`), so the link is down until the cut ends.
- t3os bumps arrive as a weekly Renovate pull request and are applied by running the playbook.

## Amendment, 2027-01-02: wizard's T3 apps connect directly

Viktor wanted the Precision in his T3 apps' "Run on" list, which takes a machine by URL and pairing code. `t3-precision.viktorbarzin.me` is now published like each user's T3 host (`stacks/t3code/main.tf`): Cloudflare-proxied, browsers through Authentik (wizard only), native apps through the Authentik-less carve-outs with T3's own pairing. The devvm's link keeps a route of its own, matched on its address, because it calls OAuth paths the carve-outs do not match. T3 on the laptop needed no change: its firewall already admits Traefik's nodes. Every route answers 502 while the laptop is off.
