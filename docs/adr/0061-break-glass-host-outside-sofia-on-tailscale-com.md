# ADR-0061: The break-glass host runs outside Sofia and reaches home over tailscale.com

- Status: accepted
- Date: 2026-12-26
- Related: `docs/plans/2026-12-26-home-resilience.md`, `docs/runbooks/breakglass-host.md`, `stacks/breakglass`, ADR-0019, ADR-0054

## Context

Terminal Lobby and T3 both run on the devvm and are published through the cluster. When the R730 is down, Viktor has no Claude that can reach the home network to fix it. On 2026-12-26 the R730 hung at boot until someone power-cycled it by hand.

## Decision

- **A dedicated free OCI E2.1.Micro, `breakglass`, in Frankfurt.** It runs Claude Code on its own 1-year token and a T3 server. It is separate from mx2, so the backup MX and the break-glass host cannot starve each other of memory. A mail-server compromise also does not give root on PVE. It uses the account's last free Micro, and a CPU keepalive stops Oracle reclaiming it as idle.
- **It reaches Sofia through Viktor's tailscale.com tailnet, not Headscale.** Headscale runs in the cluster. A node that restarts during an outage cannot rejoin, and the router rebooted during the 26.12 outage. The home router runs its own tailscaled service and is the subnet router for `192.168.1.0/24`. GL's Tailscale app is not used, because it rewrites dnsmasq and restarts on every interface event. The policy lets only `tag:breakglass` reach the LAN, and Tailnet Lock limits who can add nodes.
- **T3 is served on the tailnet only.** It is not linked to T3 Connect: T3's terminal panel gives a shell, so the T3 account or its relay would be root on PVE. This is the reason ADR-0054 gives.
- **Plain dedicated keys, no SSH certificates.** One root key for PVE and one for the router, a self-test key forced to `true`, and an iDRAC user with Login and System Control only. A login with the PVE key raises an alert, matched on its fingerprint because the router hides the source address.
- **Claude starts only when Viktor opens it.** A daily self-test checks every leg and reports to gatus on mx2.

## Considered options

- **mx2.** Rejected: 462 MB free, and mail keeps priority on that box.
- **rpi-sofia.** Rejected: Claude Code has no 32-bit ARM build, and the Pi dies with the site.
- **A plain WireGuard tunnel that the router dials out to the host.** Viktor preferred Tailscale. tailscale.com also removes the dependency on the control plane in the cluster.
- **A Vault SSH CA with short-lived certificates.** Rejected by Viktor as more than a break-glass path needs.
