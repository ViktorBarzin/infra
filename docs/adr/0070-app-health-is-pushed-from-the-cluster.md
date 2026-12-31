# App health is pushed from the cluster; Probes test only the internet path

Each layer has one check. An app's health is its Kubernetes readiness probe, which calls the app directly, and Prometheus alerts on it (`PodStuckNotReady`, the 5xx rules) and on GlitchTip bursts. One blackbox probe through the internal Traefik address proves Traefik works, so a failing app with a passing Traefik check is the app's fault. Outside **Probes** (Gatus on mx2, HetrixTools) test only that the internet reaches us: the edge sentinels, the pages paths and four key apps. In December 2026, Probes were 233k of the 622k weekly Cloudflare requests for viktorbarzin.me, and Uptime Kuma's 154 `[External]` monitors added about 50k Origin requests a day. Those monitors resolved to 10.0.20.203, so they never tested Cloudflare and alerted nobody.

## Considered options

- **Keep one outside Probe per public app**: it tests the full path, but it repeats what the readiness probe and the Traefik check already show, and it costs Cloudflare and Origin requests around the clock.
- **Retire Uptime Kuma**: out of scope for this change. Kuma keeps its internal monitors; its notifications cover only failures that no Prometheus alert covers.

## Consequences

- Every Deployment behind an Ingress needs an HTTP readiness probe. A workload without one is reported by an alert; the few that cannot have one carry an annotation with the reason.
- An app that answers its readiness path but fails real requests shows only through the 5xx rules or GlitchTip.
