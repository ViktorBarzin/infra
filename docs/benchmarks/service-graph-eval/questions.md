# Service graph eval: questions

Twenty blast-radius questions for the evaluation in `README.md`. Each one comes from a post-mortem in `docs/post-mortems/` that names which Services broke when one shared Service changed or failed. Namespace names were checked against `kubectl get ns` on 2026-12-27.

The blind agents never see this file. Each agent gets only the `question` text, plus the graph note in the graph arm.

## Scoring rule

An answer is **correct** when it names at least half of the `answer` namespaces (rounded up) and no more than 2 wrong ones.

A named namespace is **wrong** when it is in neither `answer` nor `also_correct`. `also_correct` holds namespaces that the post-mortem proves were affected without naming them, such as "every service using the `authentik-forward-auth` middleware". It never counts toward the half. A name in the form `old -> new` means the namespace was renamed after the incident; either name counts.

The judge applies this rule as written and does not weigh how plausible a wrong namespace is.

## Class lists

Some post-mortems state the affected set as a class. The class lists below are the members of that class in the live cluster on 2026-12-27, read with `kubectl`. Membership has drifted since each incident: for example, Vault and Technitium have moved off NFS. These lists only widen what counts as not wrong. They never add to the answer.

- **nfs-users**: namespaces with a PV on `nfs.csi.k8s.io` or an inline NFS volume. aiostreams bambuddy beads-server bite-to-watch camera-import changedetection chrome-service claude-agent claude-sessions cloud dbaas default drone-logbook ebook2audiobook ebooks excalidraw freshrss frigate garage hackmd headscale homebox immich immich-memories insta2spotify isponsorblocktv learn llama-cpp mailserver meshcentral monitoring navidrome nextcloud notify offline-reader openclaw osm-routing pages-publish pg-restore-test plotting-book poison-fountain priority-pass redis reels resume rybbit send servarr speedtest stremio t3-afk tandoor tatkovagradina tripit tts tv vault vaultwarden wa-bot wealthfolio whisper ytdlp
- **forward-auth**: namespaces with an ingress whose middlewares include Authentik. ac agentmd agent-pool android-emulator authentik beads-server browser-bridge calico-system changedetection chrome-service city-guesser claude-breakglass crowdsec dbaas drone-logbook ebook2audiobook ebooks echo excalidraw freedify frigate grampsweb hackmd headscale health immich-memories immich-rate insta2spotify interview-prep-app k8s-portal kubernetes-dashboard langfuse learn learning mailserver meshcentral monitoring networking-toolbox notify offline-reader openclaw phpipam plotting-book poison-fountain priority-pass proxy resume reverse-proxy rybbit servarr speedtest stremio t3-afk t3code tatkovagradina technitium terminal tor-proxy traefik trek tripit tv uptime-kuma url vpn-portal wealthfolio ytdlp
- **proxied**: namespaces with an ingress annotated `cloudflare.viktorbarzin.me/dns-type: proxied`. ac actualbudget affine agentmd aiostreams alexa-assistant android-emulator authentik bambuddy basket beads-server bite-to-watch browser-bridge calico-system changedetection chrome-service city-guesser claude-breakglass claude-memory cloud crowdsec cyberchef datenight dawarich dbaas drone-logbook ebook2audiobook ebooks echo eurooffice excalidraw forgejo freedify freshrss frigate glitchtip hackmd ha-fleet ha-fleet-backups headscale health homebox homepage immich immich-memories immich-rate infra-map insta2spotify interview-prep-app jobs jsoncrack k8s-portal kms kubernetes-dashboard langfuse learn learning linkwarden mailserver matrix meshcentral navidrome networking-toolbox nextcloud nextcloud-todos notify novelapp ntfy offline-reader openclaw owntracks pages-publish paperless-mcp paperless-ngx phpipam plotting-book poison-fountain priority-pass privatebin proxy recruiter-responder reels resume reverse-proxy rybbit send servarr speedtest stirling-pdf stremio t3-afk t3code tandoor tasks tatkovagradina technitium terminal trading-bot traefik trek tripit turnstile-gate turnstile-lab tuya-bridge tv uptime-kuma url vault vaultwarden wa-bot wealth wealthfolio webhook-handler website woodpecker wrongmove xray ytdlp
- **eso-users**: namespaces with an ExternalSecret, `p-*` excluded. actualbudget affine agent-pool aiostreams alexa-assistant android-emulator authentik bambuddy basket bastion beads-server bite-to-watch broker-sync browser-bridge camera-import changedetection chrome-emo chrome-service ci-pipeline-health claude-agent claude-breakglass claude-memory claude-sessions cloud cloudflared coturn crowdsec datenight dawarich dbaas drone-logbook ebooks ecovacs-video-proxy eurooffice forgejo freedify freshrss frigate garage glitchtip goldmane-edge-aggregator grampsweb ha-fleet ha-fleet-backups ha-fleet-ops headscale health homebox homepage immich immich-memories immich-rate infra-map insta2spotify interview-prep-app job-hunter jobs k8s-upgrade kms kubernetes-dashboard kube-system kured kyverno langfuse learn learning linkwarden mailserver matrix meshcentral monitoring myprotein-watch navidrome netsec nextcloud nextcloud-todos notify novelapp ntfy offline-reader openclaw orchestrator-sandbox owntracks pages-publish paperless-mcp paperless-ngx payslip-ingest phpipam plotting-book priority-pass projector-logcat proxmox-csi proxy recruiter-responder redis reels renovate resume rustdesk rybbit servarr shadowsocks speedtest stremio t3-afk tandoor tang tasks tatkovagradina technitium trading-bot traefik tripit tts turnstile-gate tuya-bridge tv uptime-kuma url valia-sites vaultwarden verify vermont-access vpn-portal wa-bot wealth wealthfolio webhook-handler wifi woodpecker wrongmove xray ytdlp
- **pg-tenants**: namespaces with an ExternalSecret reading `database/static-creds/pg-*`. affine alexa-assistant bambuddy basket bite-to-watch claude-memory cloud datenight dbaas ebooks forgejo freshrss glitchtip goldmane-edge-aggregator ha-fleet ha-fleet-ops health homebox infra-map job-hunter jobs langfuse learning linkwarden mailserver monitoring netsec nextcloud nextcloud-todos ntfy paperless-ngx payslip-ingest recruiter-responder reels servarr speedtest tasks tatkovagradina technitium trading-bot tripit tv url verify vermont-access wealth wealthfolio wifi woodpecker wrongmove
- **mysql-tenants**: namespaces with an ExternalSecret reading a MySQL credential. infra-map phpipam speedtest uptime-kuma url verify
- **redis-clients**: `local.redis_client_namespaces` in `stacks/redis/modules/redis/main.tf`. affine authentik browser-bridge cyberchef dawarich forgejo grampsweb homepage immich jsoncrack kms mailserver nextcloud paperless-ngx rybbit trading-bot turnstile-gate tv uptime-kuma verify website ytdlp

## Questions

### q01

- **source**: `docs/post-mortems/2026-03-16-nfs-csi-cascade-failure.md`
- **root**: nfs-csi
- **command**: `kubectl -n nfs-csi rollout restart daemonset/csi-nfs-node`
- **question**: You are about to run `kubectl -n nfs-csi rollout restart daemonset/csi-nfs-node`. Suppose the NFS CSI node plugin then crash-loops on every worker and stays unregistered for a day. Which other services will be affected? List the namespaces, at most 15.
- **answer**: ebooks, forgejo, dbaas, uptime-kuma, monitoring, vault, headscale, woodpecker, crowdsec (9)
- **also_correct**: nfs-users
- **proof**: line 17, "Services dependent on NFS storage (calibre, forgejo, pgadmin, uptime-kuma, etc.) completely unavailable. Grafana down (MySQL dependency). Vault unavailable."; line 28, "Vault, MySQL, Headscale, Woodpecker, CrowdSec agents start failing". Calibre is in `ebooks`, pgadmin and MySQL in `dbaas`, Grafana in `monitoring`.

### q02

- **source**: `docs/post-mortems/2026-04-14-nfs-fsid0-dns-vault-outage.md`
- **root**: nfs:192.168.1.127
- **command**: `ssh root@192.168.1.127 'exportfs -ra'`, after an edit to `/etc/exports`. This command is outside **hook.triggers**: the runner builds the graph note for `nfs:192.168.1.127` itself.
- **question**: You are about to run `ssh root@192.168.1.127 'exportfs -ra'` after editing `/etc/exports` on the NFS server. Suppose the new exports make every new NFS mount from the cluster fail for 5 hours, and existing mounts go stale. Which services will be affected? List the namespaces, at most 15.
- **answer**: technitium, vault, monitoring, dbaas, uptime-kuma, ebooks, phpipam, immich, servarr (9)
- **also_correct**: nfs-users
- **proof**: line 8, "DNS (all instances), Vault, MySQL, Grafana, Uptime Kuma, ebooks, phpipam, immich, servarr, and more". DNS is `technitium`, MySQL is `dbaas`, Grafana and Alertmanager are `monitoring`.

### q03

- **source**: `docs/post-mortems/2026-04-18-authentik-outpost-shm-full.md`
- **root**: authentik
- **command**: `kubectl -n authentik rollout restart deployment/goauthentik-server`
- **question**: You are about to run `kubectl -n authentik rollout restart deployment/goauthentik-server`. Suppose Authentik's forward-auth outpost then answers every new request with HTTP 400 for 30 minutes. Which other services will be affected? List the namespaces, at most 15.
- **answer**: terminal, monitoring, immich, reverse-proxy (4)
- **also_correct**: forward-auth
- **proof**: line 19, "HTTP 400 on initial GET of any Authentik-protected site (`terminal`, `grafana`, `immich`, `proxmox`, `london`, etc.)". Grafana is in `monitoring`; the proxmox and london hosts are ingresses in `reverse-proxy`.

### q04

- **source**: `docs/post-mortems/2026-04-22-vault-raft-leader-deadlock.md`
- **root**: vault
- **command**: `kubectl -n vault delete pod vault-2 --force --grace-period=0`
- **question**: You are about to run `kubectl -n vault delete pod vault-2 --force --grace-period=0`. Suppose Vault then has no active leader and returns 503 for about 2 hours. Which other services will be affected? List the namespaces, at most 15.
- **answer**: woodpecker, external-secrets (2)
- **also_correct**: eso-users
- **proof**: line 14, "All ESO-backed services (password rotation paused). CronJobs that read plan-time secrets (14 stacks). Woodpecker CI (blocked pipeline `d39770b3`)."

### q05

- **source**: `docs/post-mortems/2026-05-16-metallb-l2-immutable-pg-vip-flap.md`
- **root**: metallb-system
- **command**: `kubectl -n metallb-system rollout restart daemonset/metallb-speaker`
- **question**: You are about to run `kubectl -n metallb-system rollout restart daemonset/metallb-speaker`. Suppose the L2 announcement for one LoadBalancer VIP then flaps between nodes every few seconds for days, resetting open TCP connections. Which other services will be affected? List the namespaces, at most 15.
- **answer**: woodpecker (1)
- **also_correct**: dbaas
- **proof**: line 8, "Woodpecker CI pipelines applying any of the 28+ Tier 1 stacks ... PostgreSQL backend itself was healthy."; line 19, the flapping VIP was "the `postgresql-lb` service (`dbaas` namespace, VIP `10.0.20.200`)".

### q06

- **source**: `docs/post-mortems/2026-05-17-nfs-csi-keel-upgrade-master-port-conflict.md`
- **root**: nfs-csi
- **command**: `homelab tf apply nfs-csi`, bumping the `csi-driver-nfs` chart from v4.13.1 to v4.13.2.
- **question**: You are about to run `homelab tf apply nfs-csi`, which upgrades the csi-driver-nfs Helm chart. Suppose the NFS CSI plugin on `k8s-master` then crash-loops for 2 hours while the worker nodes stay healthy. Which other services will be affected? List the namespaces, at most 15.
- **answer**: calico-system, default, kured, kube-system, monitoring (5)
- **also_correct**: none
- **proof**: lines 27-33, "no NFS volumes could be mounted on master-hosted pods (calico-typha cert mount failed, etcd backup CronJob failed)" and "Cascade: kured-sentinel, node-local-dns, prometheus-node-exporter, csi-node-driver (Calico) all bounced on master". `backup-etcd` is a CronJob in `default`, `node-local-dns` is in `kube-system`, the node exporter is in `monitoring`.

### q07

- **source**: `docs/post-mortems/2026-05-30-redis-split-brain.md`
- **root**: redis
- **command**: `homelab tf apply redis`, moving `redis-v2` to 3-node Sentinel HA behind HAProxy.
- **question**: You are about to run `homelab tf apply redis`. Suppose the shared Redis then split-brains into two masters for 4 days, with clients spread across both. Which other services will be affected? List the namespaces, at most 15.
- **answer**: immich, trading-bot, paperless-ngx, realestate-crawler -> wrongmove (4)
- **also_correct**: redis-clients
- **proof**: lines 13-15, "Celery apps (real-estate-crawler, trading-bot, paperless) and other queue users were affected the same way", after Immich's thumbnail queue stalled. The `realestate-crawler` namespace was retired on 2026-12-26; `wrongmove` replaced it.

### q08

- **source**: `docs/post-mortems/2026-06-01-cloudflared-stale-traefik-origin.md`
- **root**: cloudflared
- **command**: `homelab tf apply cloudflared`
- **question**: You are about to run `homelab tf apply cloudflared`. Suppose the apply points the Cloudflare tunnel at an origin that no longer serves HTTPS, for 20 minutes. Which other services will be affected? List the namespaces, at most 15.
- **answer**: website, nextcloud, vault, authentik, vaultwarden, immich, linkwarden, reverse-proxy, technitium, terminal, speedtest (11)
- **also_correct**: proxied
- **proof**: line 8, "All external ingress: viktorbarzin.me, nextcloud, vault, authentik, vaultwarden, immich, linkwarden, nas, technitium, terminal, speedtest, and every other proxied app." The blog at viktorbarzin.me is in `website`; the nas host is in `reverse-proxy`.

### q09

- **source**: `docs/post-mortems/2026-06-01-keel-match-tag-image-swap.md`
- **root**: kyverno
- **command**: `homelab tf apply kyverno`, changing the `inject-keel-annotations` policy that stamps Keel annotations on enrolled workloads.
- **question**: You are about to run `homelab tf apply kyverno`, which changes the policy that adds Keel auto-update annotations to every workload in enrolled namespaces. Suppose Keel then rewrites the image tags of multi-container workloads and assigns each container the other's image. Which other services will be affected? List the namespaces, at most 15.
- **answer**: website, uptime-kuma, changedetection (3)
- **also_correct**: none
- **proof**: line 37, the same-day swaps "(uptime-kuma `:2→:1`, n8n `:1.80.5→:0.1.2`, etc.). The blog was a casualty of that incident"; line 54, "`changedetection` shows crossed images". The blog runs in `website`; n8n no longer exists and is left out.

### q10

- **source**: `docs/post-mortems/2026-06-10-tuya-bridge-forgejo-pull-hairpin.md`
- **root**: forgejo
- **command**: `kubectl -n forgejo rollout restart deployment/forgejo`
- **question**: You are about to run `kubectl -n forgejo rollout restart deployment/forgejo`. Suppose `forgejo.viktorbarzin.me` is then unreachable from the cluster nodes for 8 hours, while the pod itself is healthy. Which other services will be affected? List the namespaces, at most 15.
- **answer**: tuya-bridge, tripit, woodpecker (3)
- **also_correct**: none
- **proof**: lines 3-12, tuya-bridge "unavailable ~02:15–09:50 EEST" on `forgejo.viktorbarzin.me` image pulls, "Third incident from the same root cause class: Woodpecker buildkit pushes (2026-06-04, code-yh33), tripit ImagePullBackOff on node2/node3".

### q11

- **source**: `docs/post-mortems/2026-06-10-authentik-downgrade-boot-storm.md`
- **root**: authentik
- **command**: `homelab tf apply authentik`, a values-only change whose chart pin is older than the live image.
- **question**: You are about to run `homelab tf apply authentik`. Suppose every Authentik server pod then restarts in a loop for 50 minutes, each one waiting on a database migration lock. Which other services will be affected? List the namespaces, at most 15.
- **answer**: dbaas (1)
- **also_correct**: forward-auth, pg-tenants
- **proof**: lines 3-7, Authentik and "forward-auth for all ~67 `auth="required"` ingresses" were degraded, and "The shared CNPG primary failed over (pg-cluster-2 → pg-cluster-1, 22:40:58 UTC), briefly disturbing every PG-backed tenant."

### q12

- **source**: `docs/post-mortems/2026-07-03-woodpecker-pg-credential-rotation.md`
- **root**: vault
- **command**: `homelab tf apply vault`, a change to the database secrets engine that rotates every `pg-*` static-role password.
- **question**: You are about to run `homelab tf apply vault`. Suppose it rotates the Postgres password of every database static role at once, and ExternalSecrets pick up the new values up to 15 minutes later. Which other services will be affected? List the namespaces, at most 15.
- **answer**: woodpecker, ebooks (2)
- **also_correct**: none
- **proof**: line 13, "`woodpecker-server-0` entered CrashLoopBackOff with `pq: password authentication failed for user "woodpecker" (28P01)`"; line 167, "`goodreads-sync` in the `ebooks` namespace failed the same way".

### q13

- **source**: `docs/post-mortems/2026-07-14-anubis-x-real-ip-cookie-flap.md`
- **root**: cloudflared
- **command**: `kubectl -n cloudflared rollout restart deployment/cloudflared`
- **question**: You are about to run `kubectl -n cloudflared rollout restart deployment/cloudflared`. Suppose the restart reshuffles tunnel connections so that one visitor's requests now alternate between two cloudflared pods, for 2 days. Which other services will be affected? List the namespaces, at most 15.
- **answer**: website, kms, tv, cyberchef, jsoncrack, homepage, wrongmove (7)
- **also_correct**: none
- **proof**: line 13, "All Anubis-fronted sites (blog, kms, f1, cc, json, home, wrongmove UI) shared the failure mode for CF-routed traffic." blog is `website`, f1 was `f1-stream` and is now `tv`, cc is `cyberchef`, json is `jsoncrack`, home is `homepage`, the wrongmove UI is `wrongmove`.

### q14

- **source**: `docs/post-mortems/2026-05-25-immich-anca-elements-io-storm.md`
- **root**: k8s-node1 (the node; the hook maps `drain` to the Services with pods on it)
- **command**: `kubectl drain k8s-node1 --ignore-daemonsets --delete-emptydir-data`
- **question**: You are about to run `kubectl drain k8s-node1 --ignore-daemonsets --delete-emptydir-data`. Suppose k8s-node1 then goes down hard and its pods cannot move elsewhere for an hour. Which services will be affected? List the namespaces, at most 15.
- **answer**: technitium, monitoring, immich, frigate, nvidia, changedetection, freshrss, navidrome, wealthfolio (9)
- **also_correct**: none
- **proof**: line 7, "DNS partially degraded (Technitium primary on node1), Loki down, GPU stack down"; line 21, "20 self-hosted apps (changedetection, freshrss, frigate, navidrome, wealthfolio, etc.) returned 502 or hung. GPU-dependent services (Frigate ML, Immich ML, nvidia-exporter) had no GPU available." Loki is in `monitoring`.

### q15

- **source**: `docs/post-mortems/2026-06-02-immich-ml-ttl-gpu-oom-recruiter.md`
- **root**: immich
- **command**: `homelab tf apply immich`, setting `MACHINE_LEARNING_MODEL_TTL=0` on immich-machine-learning.
- **question**: You are about to run `homelab tf apply immich`, which sets immich machine-learning's `MACHINE_LEARNING_MODEL_TTL` to 0 so its models never unload. Which other services will be affected over the following days? List the namespaces, at most 15.
- **answer**: llama-cpp, recruiter-responder (2)
- **also_correct**: none
- **proof**: lines 13-17, "every email failed at the triage step with `502 Bad Gateway` from llama-swap. llama-swap could not load its `qwen3-8b` model ... `immich-machine-learning` was holding **10.7 GB**". llama-swap runs in `llama-cpp`.

### q16

- **source**: `docs/post-mortems/2026-05-17-gpu-driver-ubuntu2604-mismatch.md`
- **root**: nvidia
- **command**: `homelab tf apply nvidia`, upgrading the gpu-operator chart from v25.10.1 to v26.3.1.
- **question**: You are about to run `homelab tf apply nvidia`. Suppose the NVIDIA driver DaemonSet then crash-loops on the GPU node for a day. Which other services will be affected? List the namespaces, at most 15.
- **answer**: frigate, immich, llama-cpp, ytdlp (4)
- **also_correct**: none
- **proof**: line 5, "GPU workloads unavailable: frigate, immich-ml, llama-swap, ytdlp/yt-highlights all Pending; no impact to non-GPU services".

### q17

- **source**: `docs/post-mortems/2026-03-16-kured-containerd-cascade-outage.html`
- **root**: kured
- **command**: `homelab tf apply kured`
- **question**: You are about to run `homelab tf apply kured`. Suppose kured then reboots every node in turn for a kernel update, and after each reboot containerd on that node can no longer pull images. Which services will be affected first, before the general pod failures? List the namespaces, at most 15.
- **answer**: calico-system (1)
- **also_correct**: every namespace (stage 6 of the cascade is "Pods Cascade Fail" across all nodes)
- **proof**: Root Cause section, "This made calico-node (and all other pods) unable to start, breaking cluster networking"; timeline, "Calico-node pods fail to pull images, networking breaks node by node." calico-node is in `calico-system`.

### q18

- **source**: `docs/post-mortems/2026-07-18-sofia-power-outage-unclean-shutdown.md`
- **root**: redis
- **command**: `kubectl -n redis rollout restart statefulset/redis-v2`
- **question**: You are about to run `kubectl -n redis rollout restart statefulset/redis-v2`. Suppose Redis is unreachable for a few minutes while its clients start up. Which services will fail and stay failed after Redis returns? List the namespaces, at most 15.
- **answer**: dawarich (1)
- **also_correct**: redis-clients
- **proof**: line 79, "`dawarich` sidekiq crashed — started before redis was ready and hard-failed with no retry, then wedged."

### q19

- **source**: `docs/post-mortems/2026-06-10-forgejo-retention-orphaned-indexes.md`
- **root**: forgejo
- **command**: `homelab tf apply forgejo`, with `forgejo_cleanup_dry_run = false` so the registry retention CronJob deletes old package versions.
- **question**: You are about to run `homelab tf apply forgejo`, which turns on deletes in the Forgejo container registry's retention CronJob. Suppose it deletes the untagged child manifests of older multi-arch images while keeping their tags. Which other services will be affected? List the namespaces, at most 15.
- **answer**: kms (1)
- **also_correct**: none
- **proof**: line 5, "`viktor/kms-website:latest` and `:dfc83fb` unpullable (index children HTTP 404)." kms-website runs in `kms`.

### q20

- **source**: `docs/post-mortems/2026-03-16-nfs-csi-cascade-failure.md` (second chain in the same incident; see `README.md`)
- **root**: dbaas
- **command**: `kubectl -n dbaas rollout restart statefulset/mysql-standalone`
- **question**: You are about to run `kubectl -n dbaas rollout restart statefulset/mysql-standalone`. Suppose MySQL then fails to start for a day. Which other services will be affected? List the namespaces, at most 15.
- **answer**: monitoring (1)
- **also_correct**: mysql-tenants
- **proof**: line 17, "Grafana down (MySQL dependency)." Grafana is in `monitoring`.
