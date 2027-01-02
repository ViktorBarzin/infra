# ADR-0053: Planned maintenance runs listed apps on an island on the Dell Precision

- Status: accepted
- Date: 2026-12-21
- Amended by: ADR-0055 (what moves), ADR-0071 (the Precision is switched outside windows, and a window's end keeps it on while a T3 turn runs there)
- Related: `docs/plans/2026-12-21-planned-maintenance-failover.md` (plan page), `docs/plans/2026-12-21-planned-maintenance-failover-design.md` (build details), ADR-0045 (Physical nodes), `docs/research/2026-12-21-degraded-mode-offload-targets.md`, `docs/research/2026-12-21-multi-site-kubernetes.md`, `GLOSSARY.md` (Maintenance window, Listed app, Island, Twin, Saved page)

## Context

One Dell R730 in Sofia runs every Kubernetes node, the control plane, OPNsense, NFS, Vault, the shared Postgres, Garage, Authentik and DNS. Maintenance on it takes every service down. Viktor wants a short list of public apps, Vaultwarden and the shop first, to keep running read-write through a planned window, with no per-app failover code and no new spend. The only other machine able to run them is the Dell Precision 5530 in London, a Physical node that is off most of the time.

## Decision

- **Planned windows only.** `homelab maintenance start` and `end` move the listed apps to the Precision and back. An unplanned outage gets saved pages from the outage Worker and nothing more.
- **One list.** `maintenance-apps.yaml` names each Deployment, its hosts and the names it may lose. Only apps with small state qualify: the shared Postgres, PVCs under 1 GiB and small Garage buckets.
- **An island, not a stretched cluster.** The Precision runs its own Postgres and Garage, a Caddy proxy and one cloudflared per existing tunnel, all on the host network, and needs nothing from Sofia once the R730 is off. Each listed app runs as a twin generated from its live Deployment, with the same image and config. `hostAliases` point the twin's original data names at the island, so no app config changes.
- **The existing tunnels.** Island connectors join the `sof` and `com` tunnels with their existing tokens. Sofia's connectors scale to 0 before power-off, because Cloudflare sends each request to the closest connector and cannot be told to prefer one.
- **Off by default.** An HA London smart plug and BIOS WakeOnAc wake the Precision for a window. `end` switches it off.
- **Copy there, copy back.** `start` dumps and copies each app's data to the island. `end` restores into a new database, compares row counts and swaps it in. A failed check leaves the app on its twin.
- **Proof first.** A 2 h drill with the R730 up and the Precision cut off from `10.0.0.0/8` comes before the first real window.

## Considered options

- **A standby in OCI's free tier.** We rejected it. A1 capacity was out in all three Frankfurt zones on 2026-12-21, and a cloud copy needs its own data sync to stay current.
- **Free app hosts such as Render, Koyeb and Neon.** We rejected them. Each free tier runs one 512 MB app that sleeps when idle, so every app needs its own account, port and data home.
- **A stretched cluster: a second control plane, Patroni or etcd members in London.** We rejected it. Every node would depend on a Wi-Fi link with 42 ms to Sofia, and the change touches the whole cluster to cover planned windows.
- **Drain Sofia and let Kubernetes reschedule onto the Precision.** We rejected it. The control plane, Calico IPAM and the Tang unlock all live on the R730, so no pod can be created or restarted once it is off.
- **An always-on Precision with continuous replication.** We rejected it. It costs power every day for a need that comes only with planned windows.
- **Tags on ingresses or Deployments to mark critical apps.** We rejected them in favour of one list file. A list is easier to read and explain.
- **A separate island tunnel and `*.island` hostnames behind the Worker.** We rejected it. It adds a tunnel, DNS records and a secret header, where joining the existing tunnels needs none.

## Consequences

- During a window, listed hosts have no Traefik middlewares and no Authentik sign-in, and lose the names the list allows: Vaultwarden mail, the shop's Listmonk, Rybbit, GlitchTip and telemetry.
- The kubelet restarts a crashed twin container, but a deleted pod or a Precision reboot stays down until the R730 returns.
- From `start` to `end` a marker in Vault and Workers KV makes `scripts/tg` and the first-party deploy workflow refuse listed stacks and images. They fail closed when the marker cannot be read.
- Each listed app is down for about a minute at `start` and at `end`.
- A new app joins by a list entry. An app whose state does not fit the rules stays in Sofia and gets saved pages.

## Amendment, 2027-01-01: the Precision is also switched outside windows

"Off by default" still holds, but the plug is no longer a window's alone. The Precision is a T3 Linked environment (ADR-0071): `homelab precision on` and `off` switch it for agent work, and `off` refuses while a window is open or closing. `end`, `abort` and every Drill ending skip the power-off while a T3 turn runs on the Precision, or when they cannot tell, and say that it stays on; its agents switch it off when their work is done.
