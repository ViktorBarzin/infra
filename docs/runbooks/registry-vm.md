# Runbook: Registry VM (docker-registry, 10.0.20.10)

Last updated: 2026-12-29

The registry VM is an Ubuntu 24.04 VM on the cluster LAN subnet
`10.0.20.0/24`, with a static netplan config (no DHCP). Because it
sits on a subnet that only has the OPNsense edge firewall as its gateway, its DNS must
be statically configured.

**As of Phase 4 of forgejo-registry-consolidation 2026-05-07** the VM
no longer hosts the private R/W registry. It hosts pull-through
caches only:

| Port | Upstream |
|---|---|
| 5000 | docker.io (Docker Hub) — auth via dockerhub_registry_password |
| 5010 | ghcr.io; Cloud App images (`viktorbarzin/cloud-<project>_<app>` manifests and blobs by digest, GET and HEAD, k8s nodes only) go to `registry-ghcr-cloud`, which signs in with Cloud's `ghcr_pull` token (`secret/cloud/github-narrow`, cloud B36). nginx resolves that container per request and does not depend on it, so the other mirrors start without it |
| 5020 | quay.io |
| 5030 | registry.k8s.io |
| 5040 | reg.kyverno.io |

All five are wired on all six k8s nodes and serving, verified 2026-09-03.

## Where the files come from

`playbooks/files/registry-cache/` is the declaration of `/opt/registry`.
Two paths copy from it, so they cannot disagree:

- `.woodpecker/registry-config-sync.yml` (`scripts/ci/registry-config-sync.sh`)
  ships every file without a secret when one of them changes on master, and
  restarts only what reads a changed file. The hourly Scheduled run starts it;
  `homelab ci run` starts it now.
- `playbooks/registry-cache.yml` writes everything, including
  `config-dockerhub.yml` and `config-ghcr-cloud.yml`, which it renders from
  Vault. It restarts nothing unless `-e registry_cache_apply_compose=true`.

`modules/docker-registry/` is not one of them. It seeds a rebuilt VM through
cloud-init (`stacks/infra`) and is older than the playbook; run the playbook
after a rebuild. Until 2026-12-29 the CI job shipped that directory, wrote
its `docker-compose.yml` over the declared one on 2026-12-11, and the
2026-12-26 reboot brought the stack up without `registry-ghcr-cloud`.

## Request collapsing is the registry's job; nginx stores nothing

When six nodes pull the same new image, the cache must fetch each blob from
upstream once, not once per node. The registries are `registry:3.1.5`, which
does that itself: the first miss for a blob in a repository downloads it,
verifies its digest, stores it, and only then serves it; every concurrent miss
for the same blob waits on that download and is then served from disk.

nginx used to provide the collapsing with `proxy_cache_lock`, which works only
with `proxy_cache`, so it kept a second copy of every blob in the
`registry_nginx-cache` volume (up to 50 GB, 1.4-2.3 GB written a day, all
read through the VM's 4 GB of page cache beside the registry's own copy).
`registry:2.8.3` could not replace it: it started two upstream fetches per
miss plus one per concurrent request, and streamed bytes before checking them.
Measured on this VM on 2026-12-29 with five concurrent cold GETs of one 32 MB
kyverno blob:

| registry | answers | time | fetched from upstream |
|---|---|---|---|
| 2.8.3 | three 200, two 500 (ghcr.io 429 and 401 under the burst) | 64 s | 98 MB |
| 3.1.5 | five 200 | 2.6 s | 32 MB |

nginx now routes the five ports, guards the Cloud App paths on :5010 and
serves `/healthz`. `proxy_buffering` is off, so a blob never spills to
nginx's temp files either.

The cost of verifying first: a client gets no byte of a cold blob until all
of it is stored. Each registry may take `REGISTRY_PROXY_CACHEWRITETIMEOUT`
(30m, set in `docker-compose.yml` for all six) to download and store one;
the 3.1.5 default of 5m would cut off frigate's 2.85 GB layer, which took
522 s on 2026-11-19. containerd cancels a pull after 5 minutes without
progress, so a layer slower than that fails the first pull while the
download carries on, and kubelet's retry gets it from disk.

3.x reads its config from `/etc/distribution/config.yml` (2.x from
`/etc/docker/registry/config.yml`), honours `proxy.ttl` (2.8.3 ignored it
and always used 168h, so the quay and k8s configs now say 168h instead of 0,
which 3.x reads as never expire), and trusts only the upstream's own token
realm plus Docker Hub's. reg.kyverno.io issues tokens from
`https://ghcr.io/token`, so `config-kyverno.yml` lists it in
`proxy.trustedrealms`; without it every kyverno pull answers 401.

## Expected 500s on :5010: private ghcr images

`registry-ghcr` signs in to nothing, on purpose: a token that reads one
private package of the account reads all of them, and the cache has no
client authentication (`stacks/kyverno/modules/kyverno/ghcr-credentials.tf`
keeps that token on an allowlist of namespaces). A private image such as
`viktorbarzin/wealth` therefore answers 500 with `unauthorized` from
ghcr.io for each blob and manifest by digest, and the node fetches it from
ghcr.io with the pod's pull secret. It costs one round trip of about 160 ms
per blob and the image is never cached. On 2026-12-26 to 12-29 this was
about 930 requests a day, almost every 5xx the cache served once
`registry-ghcr-cloud` was back. Cloud App images are the exception, through
`registry-ghcr-cloud`.

## The node side is declared, and used to be the weak half

`/etc/containerd/certs.d/<registry>/hosts.toml` is what makes a node use
these caches, and until 2026-09-03 nothing reconciled it. Two one-shot
scripts wrote it at different times, so the six nodes held three different
configurations:

| nodes | mirrored |
|---|---|
| master | docker.io, forgejo, ghcr.io |
| node1, node2, node3 | the above, plus two dead entries for the port-5050 registry decommissioned 2026-05-07 |
| node4, node5 | the above, plus quay.io and registry.k8s.io |

Four of six therefore pulled quay.io and registry.k8s.io straight from the
internet while these caches sat unused, and three carried mirrors resolving
to a listener gone since May.

It is now declared in `playbooks/k8s-node-tuning.yml` as a
`registry_mirrors` list of registry, upstream and port, and reconciled
hourly. **Adding a registry to that list is the whole change needed to put
every node behind a new cache.** All six trees are byte-identical; the
check is one line:

```bash
for n in k8s-master k8s-node1 k8s-node2 k8s-node3 k8s-node4 k8s-node5; do
  printf '%-12s ' "$n"
  ssh "$n" 'sudo find /etc/containerd/certs.d -name hosts.toml -not -path "*retired-*" \
    | sort | xargs sudo cat | md5sum | cut -d" " -f1'
done
```

Two properties of those files worth knowing before editing one:

- **certs.d is read per pull, not at containerd startup.** A mirror change
  takes effect on the next pull with no restart, which is what makes hourly
  reconciliation safe.
- **Every entry lists the real registry second, as a fallback.** node5's
  ghcr.io entry once had the cache as its only host, which fails ghcr pulls
  closed whenever this VM is down, and this VM ran out of disk for 45 days
  unnoticed. The fallback costs nothing on a hit and degrades to a direct
  pull instead of an outage.

## Port 5040 was pointed at the wrong registry for an unknown period

The table above has always said `reg.kyverno.io`, and it was right.
`config-kyverno.yml` carried `remoteurl: https://ghcr.io`, which made the
cache look like a duplicate of 5010 and made it useless: this cluster runs
`reg.kyverno.io/kyverno/{kyverno,background-controller,cleanup-controller}`
at v1.18.2, so nothing it could serve was ever asked for. The evidence was
its size, 4.0K, and that no node mirrored `reg.kyverno.io` at all, so every
kyverno pull went to the internet.

Corrected 2026-09-03: `remoteurl` names `reg.kyverno.io`, `ttl` goes 0 to
168h matching the other four, and the registry joins `registry_mirrors`.
Verified with a real pull on node2, 44.4 MB in 2.1 s, with the request
visible in nginx's log and the cache growing 4.0K to 276K.

**The lesson is the reusable part:** a pull-through cache that serves
nothing looks identical to one nothing needs. Size plus a `remoteurl` that
matches an image the cluster actually runs is the check.


The decommissioned private registry (port 5050) is now hosted on
Forgejo at `forgejo.viktorbarzin.me/viktor/<image>`. See
`docs/plans/2026-05-07-forgejo-registry-consolidation-plan.md` for the
migration. Break-glass tarballs of `infra-ci` are still produced on
each build to `/opt/registry/data/private/_breakglass/` — see
`docs/runbooks/forgejo-registry-breakglass.md`.

## No in-memory blob-descriptor cache, on purpose

The five pull-through configs carry no `storage.cache.blobdescriptor`.
The proxy keeps one 168h expiry per **repo and blob** in
`scheduler-state.json`, but stores the blob data **once** for every repo
that shares it. When the first repo's entry expires, the registry deletes
the shared data and the other repos keep their `_layers` links. With
`blobdescriptor: inmemory` the registry still believed the blob existed:
it answered `200` with the right `Content-Length` and then an empty body,
containerd failed with `short read: expected N bytes but got 0: unexpected
EOF`, and nothing repaired it until the 02:00 maintenance restart.
Without the cache the registry stats the filesystem, sees a miss, and
re-fetches from upstream on the next pull.

Blobs shared by many images break this way. The worst is the 32-byte
empty layer `sha256:4f4fb700…acc1`, which had 18 expiry entries on :5000.
It took a vector bump down on 2026-11-16 (infra#199). Diagnose a 0-byte
blob with:

```bash
curl -s -o /dev/null -w '%{http_code} %{size_download}\n' \
  http://10.0.20.10:5000/v2/<repo>/blobs/sha256:<digest>   # 200 0 = broken
ls /opt/registry/data/<cache>/docker/registry/v2/blobs/sha256/<2>/<digest>/   # data missing
```

A `docker restart registry-<cache>` (then `registry-nginx`) clears it.
Do not re-add the cache stanza. The legacy `modules/docker-registry`
templates still carry it. They only seed a rebuilt VM through cloud-init
(`stacks/infra`), so run `playbooks/registry-cache.yml` after a rebuild:
it overwrites them with the declared configs.

At boot, `docker-compose-registry.service` (a oneshot `docker compose up
-d`) fails if a backend is not healthy yet, which happens in the boot storm
after a full host restart. A drop-in, `retry.conf`, retries it every 30 s
until it starts. The unit comes from cloud-init and the drop-in from the
playbook: `ansible-playbook -i playbooks/inventory.ini
playbooks/registry-cache.yml --tags registry-unit` applies it alone. The
full playbook also needs every key in `secret/registry-cache`, and on
2026-12-23 only the two Docker Hub keys were there.

A cold multi-GB blob can fail the first pull. With `registry:2.8.3` the
stream broke mid-way and containerd reported `unexpected commit digest`;
since 3.1.5 the registry verifies the blob before sending any of it, so the
first pull instead waits without progress and containerd gives up after 5
minutes, while the registry finishes the download. Kubelet's retry then gets
the whole blob from disk. Check with `docker logs registry-<cache> --since
1h | grep <digest>`. If a deployment's rollout wait cannot cover a cold pull
plus one retry, give it `timeouts` (frigate's ~2.85 GB `-tensorrt` layer:
30m, infra#204) and a matching `progress_deadline_seconds`: the default
600 s Deployment deadline fires first otherwise, and the provider fails the
apply on it (infra#264).

## DNS configuration

Ubuntu ships `systemd-resolved` and uses netplan to declare per-link
`nameservers`. Netplan writes systemd-networkd or NetworkManager
configs that resolved reads at runtime. There is **no automatic
merging** of netplan DNS with the `[Resolve]` section of
`/etc/systemd/resolved.conf` — per-link settings override the global
ones. So both layers must be in sync:

| Layer | File | Role |
|---|---|---|
| Netplan | `/etc/netplan/50-cloud-init.yaml` | Per-link DNS servers that resolved reports on `Link 2 (eth0)` |
| Resolved global | `/etc/systemd/resolved.conf.d/10-internal-dns.conf` | `Global` scope `DNS=` / `FallbackDNS=` — also shown in `resolvectl status` |

### Current state

`/etc/systemd/resolved.conf.d/10-internal-dns.conf`:

```ini
[Resolve]
DNS=10.0.20.1
FallbackDNS=94.140.14.14
Domains=viktorbarzin.lan
```

`/etc/netplan/50-cloud-init.yaml` (eth0 block, simplified):

```yaml
nameservers:
  addresses:
  - 10.0.20.1
  - 94.140.14.14
  search:
  - viktorbarzin.lan
```

`resolvectl status` output after the change:

```
Global
  resolv.conf mode: stub
  Current DNS Server: 10.0.20.1
  DNS Servers: 10.0.20.1
  Fallback DNS Servers: 94.140.14.14
  DNS Domain: viktorbarzin.lan

Link 2 (eth0)
  Current Scopes: DNS
  Current DNS Server: 10.0.20.1
  DNS Servers: 10.0.20.1 94.140.14.14
  DNS Domain: viktorbarzin.lan
```

| Field | Value | Purpose |
|---|---|---|
| Primary | `10.0.20.1` | OPNsense OPT1 address (Unbound; `.viktorbarzin.lan` from its auth-zone copy of Technitium, see `opnsense-unbound.md`); resolves `.viktorbarzin.lan` |
| Fallback | `94.140.14.14` | AdGuard public DNS, used if the firewall is unreachable, e.g. an OPT1 flap |
| Search | `viktorbarzin.lan` | Unqualified names resolve against the internal zone |

### Why this matters for the registry

Container builds on this VM reference `.lan` hostnames (Technitium,
NFS, etc.) and external hostnames (Docker Hub, GHCR). Before the
hardening the netplan had `1.1.1.1` / `8.8.8.8` only, which meant:

1. Internal hostname lookups silently failed (slow timeout) — the
   VM could not resolve `idrac.viktorbarzin.lan` or any internal
   helper.
2. If Cloudflare's 1.1.1.1 had an outage, the VM would lose DNS
   entirely.

With the new config the VM can resolve both zones and keeps working
if the primary DNS server is unreachable.

## Apply / re-apply

```sh
ssh root@10.0.20.10 '
  netplan generate
  netplan apply
  systemctl restart systemd-resolved
  resolvectl status | head -20
'
```

`netplan apply` is not disruptive when only `nameservers` change — it
does not bounce the link.

## Verification

```sh
ssh root@10.0.20.10 '
  dig +short idrac.viktorbarzin.lan       # 192.168.1.4
  dig +short github.com                   # GitHub A record
  dig +short forgejo.viktorbarzin.me      # split-horizon answer (registry.viktorbarzin.me records were deleted 2026-07-08 — the name retired with the :5050 registry)
'
```

Fallback test — blackhole the primary and confirm external lookups
still succeed through 94.140.14.14:

```sh
ssh root@10.0.20.10 '
  ip route add blackhole 10.0.20.1
  dig +short +time=5 +tries=2 github.com   # should still answer
  ip route del blackhole 10.0.20.1
'
```

Internal lookups do fail during the blackhole (the fallback is a
public resolver and does not know about the internal zone), which is
expected — the fallback buys availability for external pulls, not
internal hostnames.

### Is the cache actually serving? Do not trust /v2/

`/v2/` and a bare `/healthz` are storage-free: they answer 200 while
content requests 500 under ENOSPC. That is the larger half of why this VM
sat 100% full for 45 days with nobody noticing. Each port's `/healthz` is
therefore a **real manifest fetch** of a pinned tag on a repo the cluster
actually pulls, so it fails when storage does:

Until 2026-10-17 the :5020 (quay) and :5030 (registry.k8s.io) probes
fetched an immich image that exists only on GHCR, so they answered 404 on a
healthy disk. They now fetch `prometheus/node-exporter:v1.12.1` and
`external-dns/external-dns:v0.23.0`. When those pins age out of the
cluster, move the probe to a tag still in use.

```sh
for p in 5000 5010 5020 5030 5040; do
  printf ':%s ' "$p"
  curl -s -o /dev/null -w '%{http_code}\n' --max-time 15 "http://10.0.20.10:$p/healthz"
done
```

A content request through a node's own mirror is the end-to-end check, and
it also proves the node-side wiring:

```sh
ssh k8s-node2 'sudo ctr -n cachetest images pull --hosts-dir /etc/containerd/certs.d \
  reg.kyverno.io/kyverno/kyverno:v1.18.2'
ssh 10.0.20.10 'sudo docker logs registry-nginx --since 2m | grep kyverno'   # should show the node's IP
ssh k8s-node2 'sudo ctr -n cachetest images rm reg.kyverno.io/kyverno/kyverno:v1.18.2'
```

### Disk is now watched, which it was not

The VM's node_exporter answers on `:9100` and was scraped by nothing until
2026-09-03. It is now the `registry-cache-host` Prometheus job, so the
existing `LowDiskSpace` rule covers it with no new alert needed: that rule
is `node_filesystem_avail_bytes / node_filesystem_size_bytes * 100 < 5`
with no job selector, so it started covering this host the moment the
series existed. The gap was a missing target, not a missing rule.

```sh
homelab metrics query 'up{job="registry-cache-host"}'
homelab metrics query 'node_filesystem_avail_bytes{job="registry-cache-host",mountpoint="/"}'
```

### How unused images leave the cache

Each pull-through registry deletes a cached manifest or blob 168h
(`proxy.ttl`) after it fetched it from upstream; a cache hit does not extend
that, because the registry adds a schedule entry only when it fetches. Every
night at 02:00 `registry-maintenance.sh` expires the manifests whose schedule
entry the registry lost, then runs `garbage-collect` without `-m` on all six
caches, which deletes the blobs that no remaining manifest references.

- **Lost entries.** The registry keeps the schedule in memory and saves it to
  `scheduler-state.json` every few seconds. If it stops while it cannot save
  (a full disk), the entries since the last save are gone, and those
  manifests keep themselves and their layers forever. `expire-unscheduled.py`
  removes the revision link of each manifest older than `proxy.ttl` that has
  no entry. That is the registry's own expiry action. A manifest fetched
  within the TTL has a newer link, so the script never touches it.
- **No `-m`.** `--delete-untagged` deletes every manifest that pods pull by
  digest only, while they still pull it. The TTL removes those after 168h.
- **Docker Hub's sweep fails until the next registry release.** `garbage-collect`
  in 3.1.5 stops with `Path not found: .../library/hello-world/_layers` on a
  repository that has a manifest but never had a layer (an image index
  fetched alone). Upstream fixed it in distribution PR #5184 (merged
  2026-12-27). Until then only Docker Hub's manifest bodies stay behind
  (about 10 MB); the TTL still deletes its layers. Remove this note once the
  registry runs a release containing distribution#5184, together with the
  alert's exclusion of `garbage-collect-dockerhub` and the note at the image
  pin in `docker-compose.yml`.

**A failed run alerts.** The script ends by writing each step's result and
its finish time to `/var/lib/prometheus/node-exporter/registry_maintenance.prom`,
which node_exporter exports under `job="registry-cache-host"`.
`RegistryMaintenanceStepFailed` fires for a step that failed in the last run
and stays until a run where it succeeds. `RegistryMaintenanceNotRunning` fires
when no run has finished in 26h, and `RegistryMaintenanceMetricMissing` when
the file has been missing for 26h (rules in
`stacks/monitoring/modules/monitoring/alert_rules/registry-cache.yaml`, tests
in `tests/registry-maintenance-alerts.test.sh`). Read the run with
`grep -E 'START|OK|FAIL' /var/log/registry-maintenance.log | tail -20` and
`cat /var/lib/prometheus/node-exporter/registry_maintenance.prom`.

### Freeing disk with the cache's own expiry

Each pull-through registry (`registry:3.1.5`, `proxy.ttl: 168h`) deletes a
cached blob or manifest 7 days after it first fetched it, whether or not it
is still used, and refetches it from upstream on the next request. The
schedule is `/opt/registry/data/<cache>/scheduler-state.json`: one entry per
cached object with `Key` (`repo@sha256:...`), `ExpiryData` and `EntryType`
(0 blob, 1 manifest). On start the registry fires every entry whose expiry
has passed, which removes the repository's link and the blob data
(`registry/proxy/proxyregistry.go`, `OnBlobExpire`).

So when a burst of pulls fills the disk, the content added by that burst can
be expired early, using the registry's own deletion path rather than `rm`:

1. Pick the entries by expiry window, e.g. blobs fetched after 07:30 today
   have `ExpiryData` from 07:30 seven days ahead. Sum their blob sizes first.
2. `docker stop registry-<cache>`, copy `scheduler-state.json` to
   `/dev/shm`, set `ExpiryData` of the chosen entries to a past time, write
   the file back, `docker start registry-<cache>`.
3. Check `df -B1 /`, then a real manifest fetch on every port and a blob
   fetch for one expired digest (it must come back 200 from upstream).

Expire blobs, not manifests: Docker Hub counts manifest GETs against its
pull limit and blob GETs not. Never apply this to `data/private`, which is
authoritative and has no upstream.

Done on 2026-10-10 after the first Trivy scan wrote about 42 GB into the
caches (19 GB used at 02:00, 31 MB free by 15:41): 501 GHCR blob entries
across 47 repositories, every GHCR blob first fetched after 07:30, 19.5 GB.
Free space went from 20 MB to 19.5 GB. Docker Hub's 18.6 GB from the same
scan was kept, because Trivy's next rescan reads those layers through the
cache again; GHCR is no longer mirrored for Trivy
(`stacks/trivy-operator/main.tf`), so it does not refill. The rest of the
burst expires on its own on 2026-10-17.

Done again on 2026-10-13 after the Renovate backlog and first-party image
rebuilds of 10-11 to 10-13 filled the disk (61G used, 440 MB free, alert
`NodeFilesystemFull`): every GHCR blob fetched more than an hour earlier
(627 entries, 17.3 GB) plus the Docker Hub blobs under `viktorbarzin/`
(232 entries, 8.0 GB; our own images, mostly superseded rebuilds). Free
space went from 440 MB to 24 GB. The pre-edit schedules are kept as
`/root/<cache>-scheduler-state.<timestamp>.bak`. A burst of that size
refills about 25 GB, so the 61G root disk leaves little room for two
bursts inside one 168h TTL window.

Done a third time on 2026-10-17, while 22 pending Renovate updates were
landed by hand in one morning. The disk reached 100% and the cache served a
cut-off copy of Frigate's 2,855 MB layer (750 MB, with HTTP 200), which
containerd did not retry against upstream, so Frigate stayed down about
25 minutes until its image was pulled on the node with `ctr ... --hosts-dir ""`.
Expiring the GHCR blob entries fetched more than a few hours earlier (384 of
845 entries) took free space from 413 MB to 16.6 GB. The pre-edit schedule
is `/root/ghcr-scheduler-state.20261017T062852Z.bak`. A full disk here shows
up as a truncated layer and a failed pull, not as an HTTP error, so check
`df` on this VM before landing several large image bumps at once.

Done a fourth time on 2026-10-20 at 05:46 UTC, after a day of first-party
rebuilds, Keel-annotation rollouts and Trivy rescans (97% used, 2.1 GB free,
`NodeFilesystemFull`). Expired every GHCR blob fetched more than 3 hours
earlier (497 entries, 19.4 GB) and the Docker Hub blobs under `viktorbarzin/`
(115 entries, 8.6 GB). Free space went from 2.1 GB to 29 GB. The pre-edit
schedules are `/root/{ghcr,dockerhub}-scheduler-state.20261020T054620Z.bak`.
All five `/healthz` probes answered 200, and pulls of an expired GHCR image
(`advplyr/audiobookshelf:2.37.1`) and an expired Docker Hub image
(`viktorbarzin/book-search`) through k8s-node2's mirror completed from upstream.

Four fills in ten days meant one busy day of rollouts filled the 61G disk
inside a single 168h TTL window. On 2026-10-20 Viktor chose a larger disk
over a shorter GHCR `proxy.ttl`, and the root disk went from 64G to 150G on
the same HDD thin pool (145G filesystem, 116G free afterwards, all five
`/healthz` probes 200). The size is a floor in `playbooks/pve-host.yml`
(tag `registry-disk`, grow-only), and `playbooks/registry-cache.yml` (tag
`disk`) grows the partition and filesystem inside the guest:

```sh
ansible-playbook -i playbooks/inventory.ini playbooks/pve-host.yml --tags registry-disk
ansible-playbook -i playbooks/inventory.ini playbooks/registry-cache.yml --tags disk
```

To grow it again, raise both `150` values in `pve-host.yml` and run the two
commands. The expiry procedure above still applies if a fill recurs.

## Rollback

A pre-change backup of `/etc/resolv.conf`, `/etc/systemd/resolved.conf`,
and `/etc/netplan/` lives at
`/root/dns-backups/dns-config-backup-YYYYMMDD-HHMMSS.tar.gz` on the
VM. To roll back:

```sh
ssh root@10.0.20.10 '
  BACKUP=$(ls -t /root/dns-backups/dns-config-backup-*.tar.gz | head -1)
  tar -xzf "$BACKUP" -C /
  rm -f /etc/systemd/resolved.conf.d/10-internal-dns.conf
  netplan apply
  systemctl restart systemd-resolved
  resolvectl status | head -10
'
```

## Auto-sync pipeline

`.woodpecker/registry-config-sync.yml` runs `scripts/ci/registry-config-sync.sh`
when a file in its `job_paths` changes on master (the hourly Scheduled run,
or `homelab ci run`). The script diffs each file against `/opt/registry`,
copies the changed ones beside their target and renames them into place,
then restarts only what reads them: `docker compose up -d` for a compose
change, a recreate of `registry-<x>` for its `config-<x>.yml`, and a
restart of `registry-nginx` after either or after an nginx.conf change. It
ends by waiting up to 2 minutes for every port's `/healthz` to answer 200,
and fails otherwise.

SSH credentials: Woodpecker repo-secret `registry_ssh_key` (ed25519,
provisioned 2026-04-19). Public key at `/root/.ssh/authorized_keys` on
`10.0.20.10`. Private key mirrored at `secret/woodpecker/registry_ssh_key`
in Vault (subkeys `private_key` / `public_key` / `known_hosts_entry`).

## Bouncing registry containers — the nginx DNS trap

`docker compose up -d` on `/opt/registry/docker-compose.yml` recreates
`registry-*` containers when their image tag changes, which assigns them
new IPs on the `registry` bridge network. **`registry-nginx` resolves its
upstream DNS names (`registry-private`, `registry-dockerhub`, …) ONCE at
startup and caches the results** — it does not re-resolve after a
recreate.

Symptom if you forget: `/v2/_catalog` on `:5050` returns
`{"repositories": []}`, `/v2/` returns 200 without auth, pulls return
the wrong image. nginx is forwarding to a stale IP that now belongs to a
different registry-* backend (commonly the pull-through ghcr or
dockerhub cache, which have empty catalogs from the htpasswd-auth user's
perspective).

**Always follow a registry-* bounce with `docker restart registry-nginx`.**
Or prevent the problem by setting a `resolver` directive in
`nginx_registry.conf` so upstream names are re-resolved per request.

```sh
ssh root@10.0.20.10 '
  cd /opt/registry && docker compose up -d
  docker restart registry-nginx
  sleep 3
  docker ps --format "{{.Names}}\t{{.Image}}\t{{.Status}}" \
    | grep -E "registry-"
'
```

## Related docs

- `docs/architecture/dns.md` — resolver IP assignments per subnet.
- `docs/agents/images.md` — notes on the registries, the pull-through
  caches and the `containerd` redirects.
- `docs/runbooks/registry-rebuild-image.md` — rebuild an image after an
  orphan OCI-index incident (different class of problem than DNS).
- `docs/post-mortems/2026-04-19-registry-orphan-index.md` — root cause
  + detection gaps behind the recurring missing-blob incidents.
