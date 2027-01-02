variable "nfs_server" { type = string }

# Loki + Alloy — re-enabled 2026-05-18 for wave 1 security audit logging
# (beads code-8ywc + code-146x). Original disable rationale was "operational
# overhead vs benefit after node2 incident" — re-evaluated because the wave 1
# detection layer (K8s audit, Vault audit, source-IP anomaly rules) needs Loki.
# Resource budget: SingleBinary mode, 1Gi request and 8Gi limit, proxmox-lvm PVC that
# autoresizes from 50Gi to 200Gi, 26-week retention (30 days for Claude
# telemetry), ruler enabled pointed at prometheus-alertmanager.
resource "helm_release" "loki" {
  namespace        = kubernetes_namespace.monitoring.metadata[0].name
  create_namespace = true
  name             = "loki"

  # grafana-community repository since 2026-10-12: grafana.github.io stops at
  # loki 7.3.0 (Loki 3.6.x, tracks Grafana Enterprise Logs); the maintained
  # chart moved to grafana-community, like the grafana chart did on 2026-10-10.
  repository = "oci://ghcr.io/grafana-community/helm-charts"
  chart      = "loki"
  # Pin to the deployed chart version (same rationale as the traefik pin):
  # unpinned, a refreshed helm repo index silently upgrades to the latest
  # chart on the next apply. Pinned 2026-07-06 while fixing the inert
  # `loki.ruler` values key (chart consumes `loki.rulerConfig`). Bump
  # deliberately, with values migration. 2026-10-10: 7.0.0 -> 7.3.0 (Loki
  # 3.6.11, canary 3.6.12), rendered manifests differ only in image tags and
  # labels. 2026-10-12: grafana/loki 7.3.0 -> grafana-community/loki 18.15.1
  # (Loki 3.7.8). The community README "Upgrading" notes for majors 8-18 touch
  # nothing we set; the StatefulSet keeps its name, selector, serviceName and
  # the `storage` volumeClaimTemplate, so helm patches it in place and
  # storage-loki-0 keeps its data. 2026-10-17: 18.15.1 -> 18.17.0, rendered
  # manifests differ only in the chart label. 2026-11-10: chart 20.0.0 made
  # the values schema reject unknown top-level keys, so loki.yaml dropped the
  # inert minio and bloomCompactor keys (21.0.0 and 21.1.0 had failed on them).
  version = "21.6.7"

  values = [
    templatefile("${path.module}/loki.yaml", {}),
    # ADR-0066: the namespace's class, also when Kyverno is down at pod creation.
    yamlencode({ singleBinary = { priorityClassName = var.restart_group.class } }),
  ]
  atomic          = true
  cleanup_on_fail = true
  timeout         = 600
  max_history     = 10 # see helm_release.prometheus for why history is capped

  depends_on = [kubernetes_config_map.loki_alert_rules]
}

# pvc-autoresizer annotations on Loki's data volume, set on the live PVC
# rather than through singleBinary.persistence because StatefulSet
# volumeClaimTemplates are immutable and a changed template fails the helm
# upgrade (same pattern as audit_vault_autoresizer in stacks/vault).
# Retention went from 30 days to 26 weeks on 2026-11-09: ~90-120 GB at
# steady state, so 50Gi -> 100Gi -> 200Gi as it fills.
resource "kubernetes_annotations" "loki_autoresizer" {
  api_version = "v1"
  kind        = "PersistentVolumeClaim"
  metadata {
    name      = "storage-loki-0"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }
  annotations = {
    "resize.topolvm.io/threshold"     = "10%"
    "resize.topolvm.io/increase"      = "100%"
    "resize.topolvm.io/storage_limit" = "200Gi"
  }
  force      = true
  depends_on = [helm_release.loki]
}

resource "helm_release" "alloy" {
  namespace        = kubernetes_namespace.monitoring.metadata[0].name
  create_namespace = true
  name             = "alloy"

  repository = "oci://ghcr.io/grafana/helm-charts"
  chart      = "alloy"
  # Pinned 2026-10-10 (was unpinned, so any apply floated to the newest chart).
  # Keep in step with helm_release.alloy_syslog below.
  version = "1.17.0"

  values = [
    file("${path.module}/alloy.yaml"),
    # ADR-0066: the namespace's class, also when Kyverno is down at pod creation.
    yamlencode({ controller = { priorityClassName = var.restart_group.class } }),
  ]
  atomic          = true
  cleanup_on_fail = true
  timeout         = 900 # 5-pod DS rolling update + occasional runc-stuck-Terminating on k8s-master needs >300s default
  max_history     = 10  # see helm_release.prometheus for why history is capped

  depends_on = [helm_release.loki]
}

# Syslog from devices outside the cluster (London Flint 2) on 10.0.20.208:514.
# Separate one-replica release so the log-shipping DaemonSet's rolling updates
# never interrupt it. Chart pinned to the version the DaemonSet runs today.
resource "helm_release" "alloy_syslog" {
  namespace = kubernetes_namespace.monitoring.metadata[0].name
  name      = "alloy-syslog"

  repository = "oci://ghcr.io/grafana/helm-charts"
  chart      = "alloy"
  version    = "1.17.0"

  values = [
    file("${path.module}/alloy-syslog.yaml"),
    # ADR-0066: the namespace's class, also when Kyverno is down at pod creation.
    yamlencode({ controller = { priorityClassName = var.restart_group.class } }),
  ]
  atomic          = true
  cleanup_on_fail = true
  timeout         = 300
  max_history     = 10

  depends_on = [helm_release.loki]
}

# Machine-wide sysctls, set with `sysctl -w` on every node each time the pod
# starts, a node boot included. fs.* and vm.* are not namespaced, so the
# privileged init container writes the node's own values.
#
# - inotify limits, for Alloy's pod log tailing (one watch per container).
# - vm.dirty_writeback_centisecs 500 -> 3000 (2026-12-29). On the 6.8 and 6.12
#   kernels (k8s-node1, the Flatcar workers) each cgroup's writeback starts a
#   background pass after every periodic wakeup, and that pass writes every
#   dirty inode whatever its age: container logs and ext4 metadata went to the
#   HDD every 5 s. At 3000 the wakeup comes every 30 s, the same as
#   dirty_expire_centisecs. k8s-master's 7.0 kernel already wrote them every
#   25-60 s. Cost: up to 30 s more unsynced data from writers that never fsync.
#   docs/research/2026-12-29-r730-host-io/nodes.md, "Candidate cuts" item 1.
#   The same value is persisted in the Flatcar Butane sysctl file
#   (stacks/k8s-flatcar-workers) and in playbooks/k8s-node-tuning.yml.
resource "kubernetes_daemon_set_v1" "sysctl-inotify" {
  metadata {
    name      = "sysctl-inotify"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
    labels = {
      app = "sysctl-inotify"
    }
  }
  spec {
    selector {
      match_labels = {
        app = "sysctl-inotify"
      }
    }
    template {
      metadata {
        labels = {
          app = "sysctl-inotify"
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        init_container {
          name  = "sysctl"
          image = "busybox:1.38@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4"
          command = [
            "sh", "-c",
            "sysctl -w fs.inotify.max_user_watches=1048576 && sysctl -w fs.inotify.max_user_instances=8192 && sysctl -w fs.inotify.max_queued_events=1048576 && sysctl -w vm.dirty_writeback_centisecs=3000"
          ]
          security_context {
            privileged = true
          }
          # Without its own resources the init container took the namespace
          # LimitRange default (256Mi, 100m), and the scheduler reserves the
          # largest init request for the pod's whole life: 256Mi on each of
          # the 6 nodes for three sysctl calls (infra audit 2026-12-26).
          resources {
            requests = {
              cpu    = "10m"
              memory = "16Mi"
            }
            limits = {
              memory = "32Mi"
            }
          }
        }
        container {
          name  = "pause"
          image = "registry.k8s.io/pause:3.10.2"
          # 16Mi, not the pause process's few hundred KiB: the limit must also
          # hold runc's init process, which runs in the container's cgroup
          # before it execs pause. On the Flatcar workers that takes about
          # 6 MB, so a 4Mi limit had the OOM killer end every start
          # (k8s-node6, 2026-12-28).
          resources {
            requests = {
              cpu    = "1m"
              memory = "16Mi"
            }
            limits = {
              cpu    = "1m"
              memory = "16Mi"
            }
          }
        }
        host_pid = true
        toleration {
          operator = "Exists"
        }
        dns_config {
          option {
            name  = "ndots"
            value = "2"
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,
      metadata[0].labels["tier"], # tier stamped live by tier-labeling; TF doesn't declare it here
    ]
  }
}

# resource "helm_release" "k8s-monitoring" {
#  namespace = kubernetes_namespace.monitoring.metadata[0].name
#   create_namespace = true
#   name             = "k8s-monitoring"

#   repository = "oci://ghcr.io/grafana/helm-charts"
#   chart      = "k8s-monitoring"

#   values = [templatefile("${path.module}/k8s-monitoring-values.yaml", {})]
#   atomic = true
# }

# 2026-06-28: trivial touch to re-trigger a clean `terragrunt apply monitoring`
# so TF state is persisted after CI pipeline #414 (the pfSense egress-monitoring
# apply, commit 7fe2d978) was cancel-raced by a newer push and SIGKILLed
# mid-helm-upgrade: the live resources applied but the state write + helm-release
# finalize were lost (the stuck pending-upgrade release was manually unstuck).
# See docs/runbooks/opnsense-egress.md and the Woodpecker cancel-previous gotcha.
resource "kubernetes_config_map" "loki_alert_rules" {
  metadata {
    name      = "loki-alert-rules"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }
  data = {
    "rules.yaml" = yamlencode({
      groups = [
        {
          # site-agent on a site router records a version only once its
          # reservations reach dnsmasq, and retries a failed apply on every
          # poll (backing off to once a minute), logging "reservations not
          # applied" each time. The retries are polls, so the registry's last
          # sync stays fresh and SiteAgentSyncStale stays quiet: this is the
          # only signal. One failure logs one or two lines; a stuck router
          # logs about 30 in 30 minutes.
          name = "Site agents"
          rules = [
            {
              alert  = "SiteAgentReservationsNotApplied"
              expr   = "sum by (host) (count_over_time({job=\"syslog\", app=\"site-agent\"} |= `reservations not applied` [30m])) > 5"
              for    = "0m"
              labels = { severity = "warning", subsystem = "site-agent" }
              annotations = {
                summary     = "{{ $labels.host }} keeps failing to apply the registry's reservations"
                description = "site-agent on {{ $labels.host }} retries the same reservations and they do not reach dnsmasq, so name and address changes from devices.viktorbarzin.me stop there; DHCP keeps serving the old ones. The log line after \"not applied:\" names the step (the plan failed, staging them failed, refused by dnsmasq --test). Read it with {job=\"syslog\", host=\"{{ $labels.host }}\", app=\"site-agent\"} |= \"reservations\"."
                runbook     = "docs/runbooks/site-agent.md#checks"
              }
            },
          ]
        },
        {
          # Network IDS plan decision 15 (docs/runbooks/network-ids.md). The one
          # camera on VLAN 30 (vtnet3) may reach only NTP on the firewall, so
          # any default-deny block of traffic it STARTS means it is trying to go
          # somewhere new: tampering or new firmware phoning home. Its RTSP and
          # HTTP replies to Frigate and ha-sofia (source port 554 or 80) are
          # blocked too when they arrive after the firewall closed the state,
          # which happens on every filter reload, so those are excluded.
          name = "Network IDS"
          rules = [
            {
              alert  = "CameraVlanBlockedTraffic"
              expr   = "sum(count_over_time({job=\"syslog\", host=\"opnsense\", app=\"filterlog\"} |~ `,vtnet3,match,block,in,` !~ `,tcp,[0-9]+,10\\.0\\.30\\.[0-9]+,(10\\.0\\.20\\.[0-9]+|192\\.168\\.1\\.8),(80|554),` [10m])) > 0"
              for    = "0m"
              labels = { severity = "warning", lane = "security" }
              annotations = {
                summary     = "The firewall blocked traffic started by a device on the camera VLAN"
                description = "OPNsense's default deny dropped a connection the VLAN 30 camera started. It may only reach NTP on 10.0.30.1. Blocked lines: {job=\"syslog\", host=\"opnsense\", app=\"filterlog\"} |= \",vtnet3,match,block,in,\"."
                runbook     = "docs/runbooks/network-ids.md#camera-vlan-blocked-traffic"
              }
            },
          ]
        },
        {
          name = "Node Health"
          rules = [
            {
              # ANY fallback-served response is already an incident: it means
              # forward-auth is down and every protected host is asking for a
              # shared password instead of authenticating properly. So this
              # alerts on presence, not on a rate. Bead code-c4b1.
              #
              # REPLACES a Prometheus rule of the same name that could not fire.
              # It wanted a websecure 401 rate above 5/s sustained 5 minutes; the
              # 2026-09-13 outage peaked at 1.4/s in windows 3 to 4 minutes long,
              # so it missed on both the threshold and the duration while the
              # whole estate sat behind a basic-auth prompt. Viktor found that
              # outage himself.
              #
              # THE SIGNATURE, measured rather than assumed. @fallback_auth in
              # the auth-proxy nginx config serves /usr/share/nginx/fallback/ok
              # behind auth_basic "Emergency Access". That file is exactly 13
              # bytes, containing "authenticated". So:
              #   " 200 13 "  the fallback SERVED, someone used the shared password
              #   " 401 "     the fallback CHALLENGED, someone was prompted
              # Replaying 2026-09-13 00:30-00:57 gives 198 of the first and 107
              # of the second. Over 24h of healthy operation both are ZERO, and
              # the auth-proxy emits no 401 of any kind, which is why the 401
              # half needs no byte-size match and so survives an nginx upgrade
              # changing its error page.
              #
              # Do NOT match on the string "Emergency Access". That is the
              # basic-auth realm, it appears only in a WWW-Authenticate response
              # header, and it is never written to the access log. Grepping the
              # log for it returns 0 whether or not the fallback is serving.
              #
              # Nor on $remote_user alone. A browser that once answered an
              # Emergency Access prompt keeps sending the Authorization header,
              # so nginx logs a username on ordinary allows too: 36 such lines in
              # the last 24h, all " 200 0 ", none of them the fallback.
              #
              # THE 401 HALF IS NOW A MARKER, NOT A STATUS (2026-12-16). Not every
              # 401 in this log is the fallback: with proxy_intercept_errors only
              # 502/503/504 are diverted, so a 401 the outpost answers itself
              # passes straight through. It did on 2026-12-16 04:53-04:54 UTC,
              # when kured drained k8s-node3, CNPG switched the primary over and
              # the outpost's session lookups failed for about 35s: three
              # "401 582" lines (the outpost's body) and the alert called it
              # Emergency Access, with the fallback never touched. The fallback's
              # own challenge is nginx's default page, 180 bytes ("401 180", one
              # line in the 7 days before). Rather than pin that size,
              # @fallback_auth now logs with a format ending auth_fallback=1
              # (stacks/traefik auth_proxy_config), so every line it writes, 401
              # or 200, carries the marker. " 200 13 " stays as a second match
              # because that body is unambiguous and it covers the auth-proxy
              # rollout in which the marker lands.
              #
              # Validated: fires on 231 of 231 samples across the real outage
              # window, min 1 max 302, and produces no series at all when healthy.
              #
              # for: 0m because the bead asks for detection within a minute, and
              # the ruler evaluates every minute. The 5m window keeps a
              # continuing incident as ONE alert rather than flapping, and clears
              # 5m after the last fallback response.
              #
              # Deliberately absent from every inhibit_rules target list. A node
              # drain or a traefik restart is exactly when this can happen, so it
              # must not be muted by NodeMaintenanceInProgress or TraefikDown.
              alert = "AuthentikForwardAuthFallbackActive"
              expr  = "sum(count_over_time({namespace=\"traefik\", pod=~\"auth-proxy.*\"} |~ \"auth_fallback=1|\\\" 200 13 \" [5m])) > 0"
              for   = "0m"
              labels = {
                severity = "critical"
              }
              annotations = {
                summary = "THE ESTATE IS ON EMERGENCY BASIC AUTH. {{ $value | printf \"%.0f\" }} fallback responses in 5m from the auth-proxy, baseline 0. Forward-auth is down and every protected host is prompting for the shared password. Check `kubectl -n authentik get endpoints ak-outpost-authentik-embedded-outpost` and `kubectl -n authentik get pods`. Runbook: https://pages.viktorbarzin.me/2026-09-13-authentik-outage-recovery.html"
              }
            },
            {
              # The direct, user-visible signature of a traefik pod whose router
              # table is gone: a 404 served with NO RouterName and no
              # ServiceName, meaning nothing matched at the router layer.
              #
              # Pairs with the Prometheus rule TraefikRouterTableMissing, which
              # watches the same failure from the metrics side. Two angles on
              # purpose: on 2026-09-19 the estate served 404s for seven and a
              # half hours and NOTHING named it. The one rule written for it
              # read a metric that does not exist, and HighService4xxRate
              # deliberately excludes the catchall router whose whole job is
              # returning 404 for unmatched hostnames, which is exactly where
              # those requests landed.
              #
              # WHY A LINE FILTER RATHER THAN | json. On these lines the
              # RouterName key is ABSENT, not empty, so a label filter has
              # nothing to test. A 404 line not containing the string
              # RouterName is precisely the case wanted.
              #
              # PER POD, AS A SHARE OF THAT POD'S TRAFFIC (reworked 2026-09-23).
              # The first version summed routerless 404s across the cluster and
              # fired above 50 in 15m. It assumed the catchall IngressRoute
              # absorbs all scanner traffic, and it does for every hostname
              # under our domain. It does not for a request whose Host is our
              # bare WAN IP (176.12.22.76), which matches no router at all. One
              # scanner, 94.154.46.0/24 on a Turkish hosting ASN with a fake
              # Googlebot user-agent, sends exactly that: 300 requests for
              # /secrets.json, /database.yml and the like, about once a day. It
              # tripped this critical alert on 2026-09-21 21:14, 2026-09-22
              # 00:44 and 2026-09-23 15:06. Its keep-alive connection pins it to
              # one pod, so it even looks like a one-pod fault by volume.
              #
              # The difference that does hold is proportion. A pod that has lost
              # its router table 404s everything it is sent; a scanner is a
              # sliver of a busy pod's traffic. Backtested against Loki with
              # this exact expression:
              #
              #   window                       worst pod's routerless share
              #   2026-09-19 incident (gsphv)  100%  (siblings 0%)
              #   2026-09-21 incident (lwx7t)  100%  (siblings 0%)
              #   the three scanner bursts     7%, 9%, 8%
              #   a quiet hour                 0%
              #
              # 0.5 sits in the middle of that gap. The floor of 50 routerless
              # 404s keeps a near-idle pod, such as one just starting, from
              # reading 100% off a handful of internal probes; steady state is
              # 3 per 15m (probes to names with no router, such as
              # traefik-dashboard.traefik.svc.cluster.local). What it would
              # still catch from outside: a flood of bare-IP requests larger
              # than a pod's own real traffic, which is worth hearing about.
              #
              # Grouping by pod also means the alert names the pod to delete,
              # which is the whole remedy.
              #
              # The 15m window exceeds the gap between these lines during an
              # incident, so a continuing fault reads as one alert instead of
              # flapping, and clears 15m after the last one.
              alert = "TraefikNoRouterMatch404s"
              expr = join(" ", [
                "(",
                "  sum by (pod) (count_over_time({namespace=\"traefik\", pod=~\"traefik-.*\"} |= \"\\\"DownstreamStatus\\\":404\" != \"RouterName\" [15m]))",
                "  /",
                "  sum by (pod) (count_over_time({namespace=\"traefik\", pod=~\"traefik-.*\"} |= \"\\\"DownstreamStatus\\\"\" [15m]))",
                ") > 0.5",
                "and",
                "sum by (pod) (count_over_time({namespace=\"traefik\", pod=~\"traefik-.*\"} |= \"\\\"DownstreamStatus\\\":404\" != \"RouterName\" [15m])) > 50",
              ])
              for = "5m"
              labels = {
                severity = "critical"
              }
              annotations = {
                summary = "{{ $labels.pod }} answered {{ $value | humanizePercentage }} of its requests in 15m with a 404 that matched no router. It has lost its router table and is 404ing every host sent to it. Remedy: kubectl -n traefik delete pod {{ $labels.pod }}. Cross-check TraefikRouterTableMissing."
              }
            },
            {
              # Re-scoped 2026-07-27 (Viktor): fire ONLY on a REAL OOM — a
              # container/app OOM-kill OR a global node OOM — never on the
              # kured-sentinel-gate's benign memcg churn. On a pending-reboot
              # node the gate reaps its OWN (kubectl)/(bash) children ~14x/hr
              # against the gate's own cgroup limit (verified 2026-07-27: node5
              # at 83% free, ZERO containers OOMKilled cluster-wide, ~28 flap
              # msgs/6h). Excluding those two victim comms drops the gate to 0
              # (validated live) while still firing on any real process the
              # OOM-killer takes: a real container OOM (which also fires
              # ContainerOOMKilled) or a global node OOM (which only happens
              # when the node is at its memory limit). See memory #8811 / #10378.
              # Names the killed process. The old rule aggregated by node only,
              # so the alert said "killed a real container/app on k8s-node3"
              # and you had to go read the journal to learn what died. The
              # journal line is
              #   Memory cgroup out of memory: Killed process 3185742 (kubectl) \
              #   total-vm:... anon-rss:...
              # so `proc` comes straight out of the parenthesised comm field.
              #
              # The 5m window is widened to 2h because this alert fires per
              # OOM EVENT: with `for: 0m` it went firing -> resolved as soon as
              # the 5m lookback emptied, then fired again on the next kill.
              # Measured 2026-08-10: 21 fire/resolve pairs in 7 days = 42 Slack
              # posts, every firing duration <= 5m, driven by ONE leaking pod
              # (f1-stream, now tv, OOMKilled roughly hourly). A 2h window spans that
              # cadence so a repeating OOM loop reads as one continuous alert
              # and resolves 2h after the last kill.
              alert = "KernelOOMKiller"
              expr  = "sum by (node, proc) (count_over_time({job=\"node-journal\"} |~ \"(?i)Out of memory.*Killed process\" != \"(kubectl)\" != \"(bash)\" | regexp \"Killed process [0-9]+ \\\\((?P<proc>[^)]+)\\\\)\" [2h])) > 0"
              for   = "0m"
              labels = {
                severity = "critical"
              }
              annotations = {
                summary = "OOM killer killed {{ $labels.proc }} on {{ $labels.node }}"
              }
            },
            {
              # The Proxmox CSI node plugin runs `fstrim` in NodeUnstageVolume
              # and holds its single volume lock for the whole call, so a slow
              # trim blocks every volume mount on that node. v0.23.0 also
              # trimmed the node's root disk for a staging path left from the
              # old boot (held k8s-node2 for 60 min on 2026-12-23); upstream
              # #728 / PR #729 skips that path, but a trim of a real mount
              # still runs under the lock, so this alert stays.
              #
              # Signal: kubelet re-sends an unstage call that has not returned,
              # every 2-4 min. A healthy unstage is called once, so a path seen
              # 3 or more times in 15 min is stuck. Measured 2026-12-23: the
              # stuck path reached 3 about 10 min in and stayed at 3-5; every
              # healthy path stayed at 1 or 2.
              #
              # A volume that is staged and unstaged several times in a row
              # also reaches 3, with every call returning: a pg-restore-test
              # run (full-recovery job, then the instance pod,
              # then its restart, all on one PVC) did 3 complete unstages in
              # 90 s on 2027-01-01, as did a path on 2026-12-28. So the rule
              # drops any path that reached `unmounting "<path>"`: the plugin
              # logs that only after the trim returns, and a stuck call never
              # does. Replayed over 2026-12-22..2027-01-01: the 2026-12-23
              # stuck paths still fire (14:53-15:25), both false positives do
              # not. A path stuck right after a clean unstage fires once the
              # clean one leaves the 15m window.
              #
              # Loki has no node label on these streams, so the alert names
              # the plugin pod; `kubectl -n proxmox-csi get pod <pod> -o wide`
              # gives the node.
              alert = "ProxmoxCsiUnstageStuck"
              expr  = "sum by (pod, path) (count_over_time({namespace=\"proxmox-csi\", container=\"proxmox-csi-plugin-node\"} |= \"NodeUnstageVolume: called\" | regexp `staging_target_path\\\\\":\\\\\"(?P<path>[^\\\\]+)` [15m])) >= 3 unless sum by (pod, path) (count_over_time({namespace=\"proxmox-csi\", container=\"proxmox-csi-plugin-node\"} |= \"unmounting \\\"\" | regexp `unmounting \"(?P<path>[^\"]+)\"` [15m]))"
              for   = "5m"
              labels = {
                severity = "warning"
              }
              annotations = {
                summary = "Proxmox CSI unstage stuck in {{ $labels.pod }}: volume mounts on its node are blocked, likely a long fstrim on a stale path"
                runbook = "docs/runbooks/proxmox-host-restart.md#when-the-recovery-stalls"
              }
            },
            {
              # Contention signal for the gpu-vram-watchdog (ADR-0016,
              # docs/plans/2026-08-31-gpu-vram-admission-and-oom-observability.md).
              #
              # The tenants most likely to be starved of VRAM carry no gpumem
              # seat, so they never appear to the scheduler as Pending: llama-swap
              # declares no budget by design and fails inside an already-running
              # pod, and frigate's ffmpeg decoders fail the same way. Their only
              # externally visible symptom is a CUDA allocation error in the log.
              # The watchdog reads this alert from Alertmanager and treats an
              # ACTIVE instance as "somebody wants the card", which is what lets
              # it reclaim a ratcheted arena instead of waiting for free VRAM to
              # hit the emergency floor.
              #
              # THREE spellings, because the two this rule shipped with never
              # matched the failure it exists to catch. ggml's buffer allocator
              # reports a starved model load as
              #   ggml_backend_cuda_buffer_type_alloc_buffer: allocating
              #   2304.00 MiB on device 0: cudaMalloc failed: out of memory
              # i.e. "cudaMalloc failed: out of memory" — not the "CUDA error:
              # out of memory" this rule looked for, which ggml uses on a
              # different path. Measured 2026-09-16 while llama-swap could not
              # load qwen3-8b at all: over 100 lines of the real spelling in
              # under 8 hours, and zero matches for either spelling this rule
              # had, so GpuCudaOom never fired and the watchdog never saw the
              # contention. ffmpeg's CUDA hwcontext is the "CUDA_ERROR_OUT_OF_
              # MEMORY" one and is kept. Check a log line against the regex
              # before trusting a quiet CUDA alert.
              #
              # 5m window: long enough that a load failure is still visible on
              # the watchdog's next tick, short enough that the signal clears
              # once the starvation is resolved rather than pinning the guard on.
              # It is a first estimate; tune from observed behaviour.
              alert = "GpuCudaOom"
              expr  = "sum by (namespace) (count_over_time({namespace=~\"llama-cpp|frigate|immich|tts|ytdlp|tv|stremio|android-emulator\"} |~ \"CUDA_ERROR_OUT_OF_MEMORY|CUDA error: out of memory|cudaMalloc failed: out of memory\" [5m])) > 0"
              for   = "0m"
              labels = {
                severity = "warning"
              }
              annotations = {
                summary     = "CUDA out-of-memory reported by {{ $labels.namespace }} on the shared T4"
                description = "A GPU tenant could not allocate VRAM. The gpu-vram-watchdog uses this as its contention signal and will recycle the biggest over-budget tenant, so this normally self-heals within a minute or two. If it persists, either every tenant is within its declared gpumem budget (in which case the card is genuinely oversubscribed and the budgets need retuning) or the watchdog is not running (see GPUVRAMWatchdogDown)."
              }
            },
            {
              # The guard's interventions should be visible, not inferred from a
              # cold Immich search. The watchdog logs one line per recycle:
              #   CONTENTION (<reason>): recycling <ns>/<pod> (used=...) 
              # so this reports what it did and why. Expected cadence is low; a
              # steady stream means a budget is set below a tenant's real
              # working set and should be retuned rather than enforced harder.
              alert = "GpuVramWatchdogRecycled"
              expr  = "sum by (reason) (count_over_time({namespace=\"nvidia\", app=\"gpu-vram-watchdog\"} |~ \"CONTENTION\" != \"DRY_RUN\" | regexp \"CONTENTION \\\\((?P<reason>[^)]+)\\\\)\" [15m])) > 0"
              for   = "0m"
              labels = {
                severity = "info"
              }
              annotations = {
                summary     = "gpu-vram-watchdog reclaimed VRAM ({{ $labels.reason }})"
                description = "The watchdog recycled an over-budget GPU tenant because something else needed the card. Immich smart search and face recognition are unavailable for roughly 2.5 minutes after an immich-ml recycle. Check the watchdog log for which pod and by how much it was over."
              }
            },
            {
              # llama-swap holds no gpumem seat by design, so a starved model
              # load produces no Pending pod and no scheduler event. Without
              # this, paperless-ai simply gets 500s and nothing says why.
              # llama.cpp logs "starting <model> failed: upstream command exited
              # prematurely" whichever way the load fails, so this covers VRAM
              # starvation and non-VRAM causes (bad GGUF, OOM-killed process)
              # alike; GpuCudaOom distinguishes the VRAM case.
              alert = "LlamaSwapModelLoadFailed"
              expr  = "sum by (namespace) (count_over_time({namespace=\"llama-cpp\"} |~ \"starting .* failed\" [15m])) > 0"
              for   = "0m"
              labels = {
                severity = "warning"
              }
              annotations = {
                summary     = "llama-swap could not start a model"
                description = "A model load failed, so paperless-ai (the only consumer since 2026-10-11) gets HTTP 500 and skips documents until the next scan. If GpuCudaOom is also firing this is VRAM starvation and the watchdog should clear it; if not, look at the model files on the NFS-SSD PVC and the llama-swap log."
              }
            },
            {
              alert = "KernelPanic"
              expr  = "sum by (node) (count_over_time({job=\"node-journal\"} |~ \"(?i)Kernel panic\" [5m])) > 0"
              for   = "0m"
              labels = {
                severity = "critical"
              }
              annotations = {
                summary = "Kernel panic on {{ $labels.node }}"
              }
            },
            {
              alert = "KernelHungTask"
              expr  = "sum by (node) (count_over_time({job=\"node-journal\"} |~ \"blocked for more than\" [5m])) > 0"
              for   = "0m"
              labels = {
                severity = "warning"
              }
              annotations = {
                summary = "Hung task detected on {{ $labels.node }}"
              }
            },
            {
              alert = "KernelSoftLockup"
              expr  = "sum by (node) (count_over_time({job=\"node-journal\"} |~ \"(?i)soft lockup\" [5m])) > 0"
              for   = "0m"
              labels = {
                severity = "critical"
              }
              annotations = {
                summary = "Soft lockup on {{ $labels.node }}"
              }
            },
            {
              alert = "ContainerdDown"
              expr  = "sum by (node) (count_over_time({job=\"node-journal\", unit=\"containerd.service\"} |~ \"(?i)(dead|failed|deactivating)\" [5m])) > 0"
              for   = "1m"
              labels = {
                severity = "critical"
              }
              annotations = {
                summary = "containerd service unhealthy on {{ $labels.node }}"
              }
            },
          ]
        },
        {
          # Image pull & GC (added 2026-09-02, Phase 0 of
          # docs/plans/2026-09-02-node1-large-image-handling.md).
          #
          # On 2026-09-01 kubelet on k8s-node1 discarded 130 images and
          # 56.8567 GiB of warm image cache in one 4m38s pass, and nothing
          # alerted. That cache wipe is what turns the next reschedule of a
          # 3 GB GPU image into a 6m24s cold pull instead of a 405 ms warm one.
          # There was no alert on an image-GC pass anywhere in this repo before
          # this group.
          #
          # These are Loki-ruler rules because the signal is a journal line, not
          # a metric: kubelet exposes no counter for "images discarded". They
          # read the node-runtime-journal job that alloy.yaml ships (see the
          # long comment there) — NOT job="node-journal", which drops these
          # lines because they are journal priority 6.
          #
          # Message strings verified against the running binary rather than
          # remembered: `strings /usr/bin/kubelet` on k8s-node1 (v1.35.7,
          # 2026-09-02) contains "Removing image to free bytes",
          # "Disk usage on image filesystem is over the high threshold",
          # "Attempting to delete unused images" and "Eviction manager:
          # attempting to reclaim" (capital E, a space, no underscore — the
          # underscore form some notes use is the eviction_manager.go source
          # filename klog prints, not the message). The (?i) guards the casing
          # either way.
          #
          # Why 30m windows and for=0m: these fire per EVENT, and the known pass
          # emitted its 131 lines inside 4m38s. A 5m window would have gone
          # firing -> resolved -> firing across one incident. Same reasoning as
          # KernelOOMKiller's 2h window above.
          name = "Image pull & GC"
          rules = [
            {
              # The threshold crossing itself, one line per pass. This is the
              # line the plan wanted and could not read, because it states the
              # observed usage against imageGCHighThresholdPercent — the
              # 2026-09-01 crossing is still INFERRED (the sampled trough was
              # 83.57%, 3.86 GB short of the 85% threshold) purely because this
              # line had already rotated out of node1's volatile journal.
              #
              # Emitted only by the threshold path in image_gc_manager.go, so it
              # stays correct after Phase 3 gives imageMaximumGCAge a finite
              # value and age-based collection starts running routinely.
              alert = "NodeImageGCThresholdCrossed"
              expr  = "sum by (node) (count_over_time({job=\"node-runtime-journal\", unit=\"kubelet.service\"} |= \"Disk usage on image filesystem is over the high threshold\" [30m])) > 0"
              for   = "0m"
              labels = {
                severity = "warning"
              }
              annotations = {
                summary     = "kubelet crossed the image-GC disk threshold on {{ $labels.node }} — warm image cache is being discarded"
                description = "imageGCHighThresholdPercent is 80 on all six nodes (low 75) since 2026-12-30, 5 points below evictionHard imagefs.available 15%, so this marks routine GC trimming the least recently used images to 75%. Until then both sat at 85 and fired together, and eviction's reclaim deleted every unused image at once (k8s-node1, 2026-12-30). If NodeEvictionManagerReclaiming fires for imagefs as well, GC did not keep up. The line itself carries the observed usage and the amount kubelet intends to free: homelab logs query '{job=\"node-runtime-journal\", unit=\"kubelet.service\"} |= \"high threshold\"' --since 1h. Headroom to the GC threshold per node: kubectl get --raw /api/v1/nodes/<node>/proxy/stats/summary | jq '.node.runtime.imageFs.availableBytes - .node.runtime.imageFs.capacityBytes*0.20'."
              }
            },
            {
              # Volume signal: how much cache actually went. 130 lines in the
              # 2026-09-01 pass. Threshold 20 in 30m.
              #
              # Gated on the threshold line (2026-12-17) because kubelet logs
              # "Removing image to free bytes" on BOTH GC paths, and the
              # age path (imageMaximumGCAge=168h) is not a "routine handful":
              # its clock starts at image detection after kubelet start, so
              # every image unused since a kubelet restart ages out in one
              # pass exactly 168h later. Measured 2026-11-17..12-17, all six
              # nodes: 9 passes of 42-462 removals (node1 93 on 11-22 and 89
              # on 12-17 at 07:16 UTC, kubelet up 168.1h; node4 462, node5
              # 360, node3 320, node2 304), every one 7 days after a kubelet
              # restart, and ZERO "over the high threshold" lines on any
              # node. node1 was at 46% imagefs during its pass. Those are the
              # declared 7-day retention working, removing images nothing ran
              # for a week, and they fired this alert each time. The case
              # this alert exists for — warm cache shed under disk pressure,
              # as on 2026-09-01 — always logs the threshold line first, so
              # the `and on(node)` keeps it.
              alert = "NodeImageCacheMassEviction"
              expr  = "sum by (node) (count_over_time({job=\"node-runtime-journal\", unit=\"kubelet.service\"} |= \"Removing image to free bytes\" [30m])) > 20 and on(node) sum by (node) (count_over_time({job=\"node-runtime-journal\", unit=\"kubelet.service\"} |= \"Disk usage on image filesystem is over the high threshold\" [30m])) > 0"
              for   = "0m"
              labels = {
                severity = "warning"
              }
              annotations = {
                summary     = "{{ $value }} cached images discarded on {{ $labels.node }} in 30m"
                description = "Fires only when the removals come with an image-GC high-threshold crossing on the same node; the 168h age sweep that follows every kubelet restart is excluded on purpose. Every image removed here is a future cold pull. The 2026-09-01 pass on k8s-node1 removed 130 images / 56.8567 GiB in 4m38s and left the node with 52 unique digests, the fewest of any worker. WHICH images: homelab logs query '{job=\"node-runtime-journal\", unit=\"kubelet.service\"} |= \"Removing image to free bytes\"' --since 1h. Pull cost that will be paid back later: kubelet_image_pull_duration_seconds_sum by image_size_in_bytes (restored to Prometheus in the same phase)."
              }
            },
            {
              # The eviction manager's own reclaim attempt. Broader than the two
              # above — it also covers memory and nodefs pressure, so it is the
              # earlier and less specific signal. One line appeared in the
              # 2026-09-01 pass, ahead of the 130 removals.
              alert = "NodeEvictionManagerReclaiming"
              expr  = "sum by (node) (count_over_time({job=\"node-runtime-journal\", unit=\"kubelet.service\"} |~ `(?i)Eviction manager: attempting to reclaim` [30m])) > 0"
              for   = "0m"
              labels = {
                severity = "warning"
              }
              annotations = {
                summary     = "kubelet eviction manager is reclaiming node resources on {{ $labels.node }}"
                description = "Which resource is in the line's resourceName field (ephemeral-storage / memory / imagefs): homelab logs query '{job=\"node-runtime-journal\", unit=\"kubelet.service\"} |~ `(?i)attempting to reclaim`' --since 1h. This precedes pod eviction; on 2026-09-01 it preceded 130 image removals on k8s-node1 instead, and DiskPressure flipped 5m later when evictionPressureTransitionPeriod expired."
              }
            },
            {
              # CRI-O on a worker tried to delete a layer that lives in the
              # read-only shared image store (/var/mnt/image-store over 9p).
              # containers-storage resolves a layer dir that is missing from
              # the node's own store to the shared store's copy, then renames
              # it into a staging dir on local disk: EXDEV. While the broken
              # layer record stays in the node's layers.json, loading the
              # primary layer store fails and CRI-O creates no new sandbox.
              # Seen on k8s-node2, 2026-12-31. Upstream issue:
              # github.com/podman-container-tools/container-libs/issues/1496;
              # drop this rule once a fixed containers-storage ships in the
              # bakery's CRI-O sysext. Recovery is in
              # docs/runbooks/flatcar-workers.md, "A worker's CRI-O cannot
              # load its layer store".
              alert = "CrioSharedStoreLayerDelete"
              expr  = "sum by (node) (count_over_time({job=\"node-runtime-journal\", unit=\"crio.service\"} |= \"deleting layer\" |= \"invalid cross-device link\" [15m])) > 0"
              for   = "0m"
              labels = {
                severity = "critical"
              }
              annotations = {
                summary     = "CRI-O on {{ $labels.node }} cannot delete a layer that sits in the shared image store; no new pods start there"
                description = "The node's /var/lib/containers/storage/overlay-layers/layers.json holds a layer record whose directory exists only in the shared store, so containers-storage targets the read-only 9p copy and the rename fails. Recovery: docs/runbooks/flatcar-workers.md, \"A worker's CRI-O cannot load its layer store\". Lines: homelab logs query '{job=\"node-runtime-journal\", unit=\"crio.service\"} |= \"invalid cross-device link\"' --since 1h."
              }
            },
            {
              # Liveness guard for the three rules above. Without it they read
              # as green when alloy stops shipping the runtime journals, which
              # is the exact failure mode this phase exists to close — the
              # 2026-09-01 event was invisible because these lines reached
              # nothing, not because nothing happened.
              #
              # `or vector(0)` is load-bearing: when the streams disappear
              # entirely, sum(count_over_time(...)) returns NO series and a
              # bare `< 1` never evaluates, so the alert goes silent in exactly
              # the case it exists to catch. Same shape as DevvmJournalSilent.
              #
              # Threshold: cluster-wide, measured 2026-09-02 at 23,674 lines/hr
              # from these two units (kubelet 2,793 + containerd 20,881), with
              # the quietest single node at ~20 lines/hr. `< 1` over 1h means
              # total silence, not a quiet node. A per-node version would need
              # its own calibration, because k8s-master's kubelet emits 2
              # lines/hr and would trip a naive threshold.
              #
              # for=30m covers the alloy DaemonSet rollout: the rules ConfigMap
              # and the DS apply in the same terragrunt run and the DS has a
              # 900s helm timeout, so the ruler can start evaluating before the
              # first line arrives.
              alert = "RuntimeJournalSilent"
              expr  = "(sum(count_over_time({job=\"node-runtime-journal\"}[1h])) or vector(0)) < 1"
              for   = "30m"
              labels = {
                severity = "warning"
              }
              annotations = {
                summary     = "No kubelet/containerd journal lines in Loki for >1h — NodeImageGCThresholdCrossed and its two siblings are blind"
                description = "Check the alloy DaemonSet: kubectl get ds -n monitoring alloy; kubectl logs -n monitoring ds/alloy | grep -i journal. The two loki.source.journal blocks named kubelet_journal and containerd_journal in stacks/monitoring/modules/monitoring/alloy.yaml are the source of truth. Also check Loki-side stream limits: a 429 means the global 5000 active-stream cap is saturated. Expected steady state is ~23,674 lines/hr cluster-wide as measured 2026-09-02."
              }
            },
          ]
        },
        {
          # Bastion (2026-09-28): one Slack post per successful login to the
          # SSH-on-443 jump pod (stacks/bastion), at Viktor's request. sshd
          # sees Traefik's pod IP, not the client's, so the post names the
          # client account and key fingerprint. drop_id is the per-connection
          # source port, which gives each login its own alert on the event
          # lane (posted once, never RESOLVED).
          # Design: docs/plans/2026-09-28-ssh-bastion-443-design.md.
          name = "Bastion"
          rules = [
            {
              alert  = "BastionLogin"
              expr   = "sum by (client, fingerprint, drop_id) (count_over_time({namespace=\"bastion\"} |= \"Accepted publickey\" | regexp \"Accepted publickey for (?P<client>\\\\S+) from \\\\S+ port (?P<port>\\\\d+) ssh2: \\\\S+ (?P<fingerprint>\\\\S+)\" | label_format drop_id=`bastion-{{.port}}` [2m])) > 0"
              for    = "0s"
              labels = { severity = "warning", subsystem = "bastion", lane = "event" }
              annotations = {
                summary = "Bastion login: client {{ $labels.client }} ({{ $labels.fingerprint }}) via ssh.viktorbarzin.me:443"
              }
            },
          ]
        },
        {
          # London site (2026-09-27). Drop events are pushed by the Flint's
          # probe and the Mac's probe AFTER the path returns, each line stamped
          # with its push time, so a 10m window catches every one exactly once.
          # One alert per drop_id on the event lane: Alertmanager posts it once
          # and never sends RESOLVED. The Flint reports upstream drops; the Mac
          # reports only the layers the router cannot see (its Wi-Fi, its DNS).
          # Drops tagged layer="rehearsal-*" (probe run with REHEARSAL=1) are
          # stored but never alert.
          # Design: docs/plans/2026-09-27-london-flint-main-router.md.
          name = "London site"
          rules = [
            {
              alert = "LondonInternetDrop"
              # layer=dns posts as LondonDnsFailure below; layer=ipv6 (probe
              # 0.5.0) is IPv6 failing while IPv4 works.
              expr   = "sum by (source, drop_id, layer, duration_s) (count_over_time({job=\"london-drops\", source=\"flint\", layer!~\"rehearsal-.*|dns\"} | json duration_s=\"duration_s\" [10m])) > 0"
              for    = "0s"
              labels = { severity = "warning", subsystem = "london", lane = "event" }
              annotations = {
                summary = "London internet drop: {{ $labels.layer }} for {{ $labels.duration_s }}s, seen by the {{ $labels.source }} ({{ $labels.drop_id }})"
              }
            },
            {
              # The Flint probe resolves a fresh name through dnsmasq every
              # 30 s; this fires when lookups failed for 30 s or more while
              # HTTP worked. Split from LondonInternetDrop on 2026-10-02
              # (docs/plans/2026-10-02-london-dns-block-monitoring.md).
              alert  = "LondonDnsFailure"
              expr   = "sum by (source, drop_id, layer, duration_s) (count_over_time({job=\"london-drops\", source=\"flint\", layer=\"dns\"} | json duration_s=\"duration_s\" [10m])) > 0"
              for    = "0s"
              labels = { severity = "warning", subsystem = "london", lane = "event" }
              annotations = {
                summary = "London DNS failure: lookups through the Flint's dnsmasq failed for {{ $labels.duration_s }}s while the internet worked ({{ $labels.drop_id }}). Check dnsmasq and the AdGuard upstreams; the Flint's log is {job=\"syslog\", host=\"flint-london\"}."
              }
            },
            {
              # MediaTek Wi-Fi firmware self-recovery (SER): clients stay
              # associated but traffic pauses. Signature from the 2026-09-23
              # events: mt7986_dump_ser_stat followed by warp_woctrl RESET.
              alert  = "LondonFirmwareReset"
              expr   = "sum by (host) (count_over_time({job=\"syslog\", host=\"flint-london\"} |= \"mt7986_dump_ser_stat\" [10m])) > 0"
              for    = "0s"
              labels = { severity = "warning", subsystem = "london", lane = "event", drop_id = "ser" }
              annotations = {
                summary = "London Flint Wi-Fi firmware reset (SER): clients paused while staying associated. If these line up with internet drops, send the kernel log to GL.iNet support."
              }
            },
          ]
        },
        {
          # Hosts outside the cluster that upload their whole journal to the
          # alloy-journal receiver (alloy_journal.tf): ha-london since
          # 2026-11-19, ha-sofia, and rpi-sofia since 2027-01-01 (its stock
          # systemd-journal-upload, playbooks/rpi-sofia-netmap.yml), so the
          # OOM rule covers all three.
          name = "Off-cluster host journals"
          rules = [
            {
              # ha-london (Pi 3, 903 MB) hit global OOM kills every ~6 h on
              # 2026-11-19 (04:47, 10:43, 17:12 UTC); the victims were add-ons
              # (oom_score_adj 200), so Home Assistant stayed up and nothing
              # noticed until a light went unavailable. One alert per host and
              # killed process name.
              alert  = "HostOutOfMemoryKill"
              expr   = "sum by (host, process) (count_over_time({job=\"systemd-journal\", app=\"kernel\"} |= \"Out of memory: Killed process\" | regexp `Killed process [0-9]+ \\((?P<process>[^)]+)\\)` [10m])) > 0"
              for    = "0s"
              labels = { severity = "warning" }
              annotations = {
                summary     = "{{ $labels.host }}: the kernel ran out of memory and killed {{ $labels.process }}."
                description = "Read the kill and the memory report around it: {job=\"systemd-journal\", host=\"{{ $labels.host }}\", app=\"kernel\"}. The largest rss lines in the task list name what was holding memory. On ha-london an add-on is usually the victim, not the cause: check Home Assistant (container=\"homeassistant\") first."
              }
            },
            {
              # No lines for 30 min means the uploader, the tunnel or the host
              # is down. ha-london writes well over one line a minute (the
              # Supervisor alone logs every API call). Staleness plumbing, so
              # it does not page; IngressUpstreamDown covers HA being down.
              alert  = "HostJournalSilent"
              expr   = "(sum(count_over_time({job=\"systemd-journal\", host=\"ha-london\"} [30m])) or vector(0)) < 1"
              for    = "15m"
              labels = { severity = "warning", host = "ha-london" }
              annotations = {
                summary     = "No journal lines from ha-london for 30+ minutes."
                description = "Check the journal_upload add-on on ha-london (Settings > Add-ons > Journal upload, or its log via the Supervisor API), the alloy-journal pod in monitoring (kubectl -n monitoring logs deploy/alloy-journal -c journal-remote), and the London tunnel. Runbook: ha-addons/journal_upload/README.md."
              }
            },
            {
              # ha-sofia's journal is in RAM too (2026-12-12), so a silent
              # uploader means its logs are only on the box until the 256M
              # RAM journal wraps. It writes several lines a minute.
              alert  = "HostJournalSilent"
              expr   = "(sum(count_over_time({job=\"systemd-journal\", host=\"ha-sofia\"} [30m])) or vector(0)) < 1"
              for    = "15m"
              labels = { severity = "warning", host = "ha-sofia" }
              annotations = {
                summary     = "No journal lines from ha-sofia for 30+ minutes."
                description = "Check the journal_upload add-on on ha-sofia (Settings > Add-ons > Journal upload, or its log via the Supervisor API) and the alloy-journal pod in monitoring (kubectl -n monitoring logs deploy/alloy-journal -c journal-remote). Runbook: ha-addons/journal_upload/README.md."
              }
            },
            {
              # rpi-sofia's journal and upload cursor are in RAM, so a silent
              # uploader means its logs are only on the box until the 50M RAM
              # journal wraps. journal-upload-watchdog.timer restarts an
              # uploader that stops making progress; this is the net under it.
              # It writes several lines a minute (cron, NetworkManager).
              alert  = "HostJournalSilent"
              expr   = "(sum(count_over_time({job=\"systemd-journal\", host=\"rpi-sofia\"} [30m])) or vector(0)) < 1"
              for    = "15m"
              labels = { severity = "warning", host = "rpi-sofia" }
              annotations = {
                summary     = "No journal lines from rpi-sofia for 30+ minutes."
                description = "On the Pi (pi@192.168.1.10): systemctl status systemd-journal-upload journal-upload-watchdog.timer; journalctl -u systemd-journal-upload -u journal-upload-watchdog. Then the alloy-journal pod in monitoring (kubectl -n monitoring logs deploy/alloy-journal -c journal-remote). Config: playbooks/rpi-sofia-netmap.yml, tag journal_upload."
              }
            },
          ]
        },
        {
          # Site routers (2026-10-16). Every OpenWrt router shipping syslog to
          # Loki: today flint-london, flint-sofia and mladost3-openwrt.
          name = "Site routers"
          rules = [
            {
              # The Mladost 3 router runs from a USB stick (extroot). On
              # 2026-10-07 the stick dropped off the bus and came back under a
              # new name; the router ran from page cache with every overlay read
              # failing for 8.5 days before anyone noticed. The kernel lines
              # (EXT4-fs error/warning, I/O error) catch that within minutes.
              # The router-watchdog lines (scripts/mladost3-openwrt) report its
              # own decisions: a reboot, a reboot it held back because uptime was
              # under 10 min (a misfire), or a stick that never came back.
              # Replayed 2026-10-07 18:20-18:45 UTC: 18 matches in 15 min.
              # Matches nothing on either router over the 2 days after.
              # The kernel's USB lines (2026-11-27) catch a stick that resets
              # or drops off the bus even when it recovers before any disk
              # error: 3 resets and 26 disconnects on Mladost 3 in the 14 days
              # before, none on flint-london.
              alert  = "SiteRouterDiskOrWatchdog"
              expr   = "sum by (host) (count_over_time({job=\"syslog\"} |~ \"EXT4-fs (error|warning)|I/O error, dev sd|^rebooting: |^would reboot \\\\(|^stick dropout: |the stick has not come back|usb [0-9.-]+: (USB disconnect|reset (full|high)-speed|device descriptor read|device not accepting address)\" [15m])) > 0"
              for    = "0s"
              labels = { severity = "warning" }
              annotations = {
                summary = "{{ $labels.host }}: disk errors on its USB stick, or its watchdog acted ({{ $value | printf \"%.0f\" }} lines in 15m). Read them: {job=\"syslog\", host=\"{{ $labels.host }}\"} |~ \"EXT4-fs|I/O error|rebooting|would reboot|stick|usb \". Do not run heavy commands on a router whose stick is gone: docs/architecture/vpn.md, Mladost 3 self-heal."
              }
            },
            {
              # Dead-man for router-watchdog (2026-11-27). It logs "healthy"
              # every hour, also while it waits for 04:00 after a dropout, so 3
              # hours without a line means it stopped. Fires only while the
              # router's other lines still arrive: a router that is down or off
              # the tunnel is Mladost3TunnelDown's job.
              alert  = "SiteRouterWatchdogSilent"
              expr   = "sum(count_over_time({job=\"syslog\", host=\"mladost3-openwrt\"} [3h])) unless sum(count_over_time({job=\"syslog\", host=\"mladost3-openwrt\", app=\"router-watchdog\"} [3h]))"
              for    = "15m"
              labels = { severity = "warning", host = "mladost3-openwrt" }
              annotations = {
                summary = "mladost3-openwrt: router-watchdog has logged nothing for 3h while the router's other logs arrive. Check it: ssh root@10.3.2.7 'pgrep -fl router-watchdog; logread -e router-watchdog | tail'; restart with /etc/init.d/router-watchdog restart. docs/architecture/vpn.md, Mladost 3 self-heal."
              }
            },
            {
              # A CPU stuck in the kernel on a GL Flint (2026-12-22). On the
              # Sofia Flint a CPU hung for 21 minutes in GL's closed module
              # gl_sdk4_tertf; flows on that CPU died, about 30% of new
              # connections. The kernel reports such a stall every 3 minutes.
              # The Sofia Flint's sofia-stall-watchdog reboots it after two
              # reports and logs "stall reboot: ..." or, within 10 minutes of
              # boot, "stall reboot held back: ...". The London Flint 2 runs the
              # same module without a watchdog. Replayed 2026-12-22 09:00-09:23
              # UTC: fires 09:01:48-09:37 on flint-sofia. No report before it on
              # flint-sofia (installed 2026-12-15) or in 14 days of flint-london.
              alert  = "FlintKernelStall"
              expr   = "sum by (host) (count_over_time({job=\"syslog\", host=~\"flint-sofia|flint-london\"} |~ \"self-detected stall on CPU|^stall reboot\" [15m])) > 0"
              for    = "0s"
              labels = { severity = "warning" }
              annotations = {
                summary = "{{ $labels.host }}: a CPU is stuck in the kernel, so a share of the router's traffic is dropped ({{ $value | printf \"%.0f\" }} lines in 15m). Read them: {job=\"syslog\", host=\"{{ $labels.host }}\"} |= \"stall\". On flint-sofia, sofia-stall-watchdog reboots it; reboot flint-london by hand. docs/architecture/networking.md, Sofia home router."
              }
            },
            {
              # AdGuard Home on the Sofia Flint answers household DNS (since
              # 2026-12-26). When it misses 3 probes in a row (30 s),
              # sofia-agh-watchdog turns it off, dnsmasq answers with public
              # upstreams, and it logs "failover: ...". Household DNS keeps
              # working without ad blocking or the per-device query log; the
              # watchdog logs "failback: ..." once AGH answers again. While the
              # failover lasts, a router apply also prints a WARNING. Tested
              # 2026-12-26 by stopping AGH.
              alert  = "FlintDnsFailover"
              expr   = "sum by (host) (count_over_time({job=\"syslog\", host=\"flint-sofia\", app=\"sofia-agh-watchdog\"} |~ \"^failover: \" [15m])) > 0"
              for    = "0s"
              labels = { severity = "warning" }
              annotations = {
                summary = "{{ $labels.host }}: AdGuard Home stopped answering, so the watchdog handed household DNS to dnsmasq with public upstreams (no ad blocking, no per-device query log). Read: {job=\"syslog\", host=\"{{ $labels.host }}\", app=~\"AdGuardHome|sofia-agh-watchdog\"}. It turns AGH back on by itself once it answers. docs/architecture/dns.md, LAN Client."
              }
            },
          ]
        },
        {
          # Egress / pfSense (added 2026-06-28 after the 2026-06-27 WAN/egress
          # incident). Cloudflared edge-connection failures are the log canary
          # that fired FIRST + most reliably — the cloudflared *deployment*
          # replica metric stays GREEN during a tunnel-connection outage (pods
          # Running, tunnels failing), so a metric alert is blind to this.
          # Routed via Loki ruler → Alertmanager → slack by severity; inhibited
          # under WANGatewayUnreachable/InternetEgressDown so it doesn't
          # double-page. Calibrated against live Loki 2026-06-28: steady-state
          # ~2 matches/6h; the incident ran 37-85 matches/5m, so >20/5m sits
          # well clear of noise. Runbook: docs/runbooks/opnsense-egress.md.
          name = "Egress / pfSense"
          rules = [
            {
              alert  = "CloudflaredTunnelConnLoss"
              expr   = "sum(count_over_time({namespace=\"cloudflared\"} |~ \"(?i)(lost connection with the edge|failed to dial|register tunnel error|failed to serve quic)\" [5m])) > 20"
              for    = "2m"
              labels = { severity = "warning", subsystem = "pfsense" }
              annotations = {
                summary     = "cloudflared losing edge/tunnel connections (>20/5m) — possible egress/WAN trouble"
                description = "cloudflared edge-connection failures exceeded 20 in 5m (steady-state ~2/6h; the 2026-06-27 egress incident hit 37-85/5m). Pods usually stay Running so the replica-health alert is blind — this log canary is the early egress signal. Correlate with InternetEgressDown / EgressOnlyDivergence. Runbook: docs/runbooks/opnsense-egress.md."
              }
            },
          ]
        },
        {
          # Nextcloud's office start hook (stacks/nextcloud/office-hooks.sh)
          # never stops the container, so Nextcloud keeps serving sync and
          # calendars when it fails. It prints this line instead, and this rule
          # is what notices it: until the next good start, Authentik sign-in or
          # the Documents folders on the office hosts may be missing.
          name = "Nextcloud office hosts"
          rules = [
            {
              alert  = "NextcloudOfficeHooksFailed"
              expr   = "sum(count_over_time({namespace=\"nextcloud\"} |= \"office-hooks: FAILED\" [30m])) > 0"
              for    = "0m"
              labels = { severity = "warning" }
              annotations = {
                summary     = "Nextcloud office start hook failed"
                description = "The Nextcloud container started without its office settings (user_oidc provider, Documents folders). The error is on the lines before 'office-hooks: FAILED' in the nextcloud pod log. The hook runs again on the next start. See docs/agents/service-notes.md, Nextcloud."
              }
            },
          ]
        },
        {
          # Crawls that REACH the Forgejo backend (2026-11-09). Forgejo is where
          # crawlers land, and the ones worth knowing about are the ones the
          # Turnstile gate and Anubis let through. The rule counts only
          # requests Traefik handed to forgejo-forgejo-80, so traffic already
          # refused at the gate or by CrowdSec never counts.
          #
          # WHY LOKI AND NOT PROMETHEUS. The crawler that prompted this
          # (from 2026-11-01, UA "X11; Linux x86_64 ... Chrome/157") uses one
          # residential IP per page and adds about 0.03 req/s to a backend
          # baseline of 0.175 req/s that internal clients dominate.
          # ForgejoCrawlSurge (removed in the same change), EdgeBlockSurge and
          # DistributedCrawlDetected all stayed silent through it. What
          # separates it is per-request detail only the access log has.
          #
          # 6h WINDOWS, interval 5m. Root route repeat_interval is 8760h, so
          # each firing episode notifies once. A 1h count swung between 5 and
          # 175 during the crawl and would have notified every time it crossed
          # the line. 6h holds steady through a crawl and resolves about 6h
          # after it stops. The 5m interval keeps a 6h scan of the traefik
          # stream (~700k lines, about 1s) from running every minute.
          #
          # Private, CGNAT (tailnet) and ULA sources are excluded: the gate
          # trusts those networks, and our own browsing is not a crawl.
          name     = "Forgejo crawl"
          interval = "5m"
          rules = [
            {
              # The filter-permutation crawl: /<owner>/<repo>/issues? and
              # /pulls? with query strings, served a real page. Backtested every
              # 6h from 2026-10-15 to 2026-11-09: 0 on every quiet window until
              # 2026-10-30, at most 8 on 10-30/31, then 217 to 764 on every
              # window from 2026-11-01 06:00 on.
              alert  = "ForgejoFilterCrawlReachingBackend"
              expr   = "sum(count_over_time({namespace=\"traefik\", container=\"traefik\"} |= \"forgejo-forgejo-80@kubernetes\" |~ `\"RequestPath\":\"/[^/\"]+/[^/\"]+/(issues|pulls)\\?` | json ServiceName, DownstreamStatus, ClientHost | ServiceName=\"forgejo-forgejo-80@kubernetes\" | DownstreamStatus=\"200\" | ClientHost!~`(10\\.|127\\.|192\\.168\\.|172\\.(1[6-9]|2[0-9]|3[01])\\.|100\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\\.|f[cd]|fe80:).*` [6h])) > 50"
              for    = "15m"
              labels = { severity = "warning" }
              annotations = {
                summary     = "{{ $value | printf \"%.0f\" }} filtered issue/PR list pages served to outside clients in 6h, baseline under 10. A crawler is getting past the Turnstile gate and Anubis."
                description = "Outside clients are walking Forgejo's issue and PR filter permutations and receiving real pages from the backend. Identify the user agent and the gate route it takes (verify_ok means it solves Turnstile, decision reason fallback or turnstile-down means it went through Anubis). Runbook: docs/runbooks/forgejo-crawl.md."
              }
            },
            # ForgejoExternalClientSurge (distinct outside addresses served a
            # page) was removed 2026-12-30. A JS crawler with one IP per page
            # gets past the gate, so it fired for days on crawls that cost
            # Forgejo under 0.3 cores. Crawls are now judged by what they cost:
            # ForgejoCpuHigh in alert_rules/scrape-and-traffic-anomalies.yaml.
          ]
        },
        {
          # Immich worker split (2026-07-12): the job tier (immich-worker) has
          # no HTTP surface, so its death is invisible to HTTP probes. Each
          # api pod's checkWorkers() polls Redis for a registered microservices
          # worker, but it logs only on a CHANGE of state (immich v3.4.3,
          # server/src/repositories/job.repository.ts checkWorkers): one
          # "No microservices worker is connected" line when the worker goes,
          # one "Microservices worker connected." line when it comes back.
          #
          # SHAPE. True while some api pod reported the worker gone in the
          # last hour and none has reported it back since (no "connected" line
          # in the same hour); for 5m. The old shape, "any warning in [5m]" for
          # 5m, held true for 5m after every single one-shot line, so it fired
          # on any gap at all (Keel's v3.4.3 rollout on 2026-12-16: 2.5 min,
          # 18:30:18-18:33:06) and cleared itself 5m later however long the
          # worker stayed away.
          #
          # BACKTESTED 2026-12-09..12-16 (Loki, ~20s steps): fires on the two
          # real gaps, 2026-12-10 03:59-04:20 (20 min) and 07:19-07:28 (8 min);
          # silent on the 2.5 min rollout of 12-16 and the ~1 min restarts of
          # 12-13 02:57, 12-13 19:43 and 12-15 04:18.
          #
          # LIMITS. The lines age out after 1h, so an outage longer than that
          # clears the alert; ImmichThumbnailsLagging and the immich-worker
          # Redis liveness probe (stacks/immich) cover that case. A second
          # outage within 1h of a reconnect waits for the "connected" line to
          # age out before it fires.
          #
          # WORKER START COUNTS AS A RECONNECT (2027-01-01). The "connected"
          # line comes only from an api process that logged the warning
          # itself; a freshly started api process begins with no state and
          # stays silent when it finds the worker there. On the 2027-01-01
          # cold start an old api pod warned at 01:31:39, all api pods
          # restarted at 01:46, the worker started at 01:47:25 with 60 Redis
          # connections, and no "connected" line ever came, so the alert held
          # on a healthy worker until the warning aged out at 02:31. The
          # worker's "Immich Microservices is running" line (logged after
          # BullModule is up, so after it reached Redis) now clears it too.
          # A worker that starts and later dies is caught as before, after
          # that line ages out, or by the Redis liveness probe.
          name = "Immich"
          rules = [
            {
              alert  = "ImmichNoJobWorker"
              expr   = "sum(count_over_time({namespace=\"immich\"} |= \"No microservices worker is connected\" [1h])) unless sum(count_over_time({namespace=\"immich\"} |~ \"Microservices worker connected|Immich Microservices is running\" [1h]))"
              for    = "5m"
              labels = { severity = "warning", subsystem = "immich" }
              annotations = {
                summary     = "Immich job tier down — thumbnails/transcodes/ML jobs silently paused"
                description = "An immich-api pod logged 'No microservices worker is connected' and neither has an api pod logged 'Microservices worker connected.' nor the worker logged 'Immich Microservices is running' since, for 5m+: the single immich-worker (GPU job tier) is dead or can't reach Redis. Photo viewing keeps working; background jobs buffer in Redis until the worker returns. Check: kubectl -n immich get pods -l app=immich-worker. Design: docs/plans/2026-07-12-immich-horizontal-scaling-design.md §7. Worker gaps under 5m (rollouts, restarts) do not fire it."
              }
            },
          ]
        },
        {
          # The outcome check for Vault database credential rotation
          # (docs/runbooks/db-credential-rotation.md). The db-rotation-watcher
          # alerts in Prometheus say whether the watcher did its job; this one
          # says whether an app actually kept failing to log in, whatever the
          # cause.
          #
          # SHAPE. A failure in the last 2m AND a failure in the 2m window
          # ending 5m ago, per Postgres user. That needs failures at least 3
          # minutes apart, so the expected burst while a pod restarts onto the
          # new password (11-100s measured) never fires it, and a crash-looping
          # app whose retries are minutes apart still does.
          #
          # BACKTESTED 2026-10-24..10-30: fired on exactly the four real
          # rotation outages (paperless_ngx 10-27, goldmane_edges 10-28,
          # technitium 10-29 for ~3.5h, linkwarden 10-30 from 14:37, six
          # minutes after its 14:31:48 rotation) and on nothing else.
          name = "Database credentials"
          rules = [
            {
              alert  = "DbAuthFailuresAfterRotation"
              expr   = "sum by (user) (count_over_time({namespace=\"dbaas\"} |= \"password authentication failed\" | json user=\"record.user_name\" [2m])) > 0 and sum by (user) (count_over_time({namespace=\"dbaas\"} |= \"password authentication failed\" | json user=\"record.user_name\" [2m] offset 5m)) > 0"
              for    = "0m"
              labels = { severity = "warning", subsystem = "vault" }
              annotations = {
                summary     = "Postgres user {{ $labels.user }} has been failing password authentication for 3+ minutes"
                description = "An app is logging in to pg-cluster with a password Postgres no longer accepts, most likely a Vault static-role rotation its pod has not picked up. Compare `vault read database/static-roles/pg-<role>` (last_vault_rotation) with the ExternalSecret's status.refreshTime, and check the db-rotation-watcher Job logs in the vault namespace. Runbook: docs/runbooks/db-credential-rotation.md."
              }
            },
          ]
        },
        {
          # Terminal Lobby API (terminal-api.viktorbarzin.me, stacks/terminal/
          # terminal_api.tf). Moved here from a Prometheus rule on Traefik's
          # 401 count on 2026-10-07, when the host's source-IP allowlist was
          # removed: from then on scanners reach the services and get a 401 for
          # sending no token, which a 401 count cannot tell apart from a caller
          # whose token stopped working. authuser logs this exact line only
          # when a bearer WAS presented and matched no digest; a missing token
          # logs "no bearer credential" instead and is ignored here. Calibrated
          # against Loki 2026-10-07: 44 matches across the five units in 30d,
          # all from token rotation and testing on 2026-10-02/03.
          name = "Terminal Lobby API"
          rules = [
            {
              alert  = "TerminalApiAuthFailure"
              expr   = "sum by (unit) (count_over_time({job=\"devvm-journal\", unit=~\"agent-api.service|tmux-api.service|session-events.service|file-api.service|skills-api.service\"} |= \"auth: invalid bearer token\" [10m])) > 0"
              for    = "0m"
              labels = { severity = "warning", lane = "security" }
              annotations = {
                summary     = "{{ $labels.unit }} refused {{ $value }} bearer token(s) in 10m: a caller presented a wrong or stale token"
                description = "A bearer token was presented and matched no entry in /etc/terminal-lobby-tokens. Usually a caller (Muse, the homelab CLI) still holding a rotated token; repeated from one address it is guessing, which CrowdSec's viktor/terminal-api-auth-bf bans after 5 in about a minute. Route: homelab logs query '{unit=\"agent-api.service\"} |= \"invalid bearer\"' --since 1h. Source address: the 401s for that route in the Traefik access log. Runbook: docs/runbooks/terminal-api.md."
              }
            },
          ]
        },
        {
          # t3 session-auth + update health (devvm host scripts → journald and
          # each user's T3 log → Loki). The dispatch logs every real-user pairing
          # outcome (success endpoint + fallback); these catch a release that
          # broke pairing for real users — the 2026-06-09 failure class
          # (mint/bootstrap broke, all users on the pair prompt). Route: Loki
          # ruler → Alertmanager → default #alerts Slack.
          # Runbook: docs/runbooks/t3-user-service.md.
          name = "t3 Auth & Upgrades"
          rules = [
            {
              # Real users failing to pair: mint error, exchange transport error, or
              # a non-2xx from the instance pairing API. Threshold >3/10m rides out a
              # benign single-instance restart race; sustained = pairing is broken.
              alert  = "T3PairingBroken"
              expr   = "sum(count_over_time({job=\"devvm-journal\", unit=\"t3-dispatch.service\"} |~ \"mint for .* failed|pairing exchange for .* failed|pairing for .* returned [0-9]\" [10m])) > 3"
              for    = "5m"
              labels = { severity = "critical" }
              annotations = {
                summary     = "t3 dispatch pairing is failing for real users (>3/10m)"
                description = "t3-dispatch is failing to mint/exchange session cookies — users land on the t3 pair prompt instead of their workspace. Likely a bad t3 release broke the pairing API/schema (2026-06-09 class). Stop t3-update.timer so no other user takes the release, and move the affected users back with `t3 update --allow-downgrade <version>` per the runbook."
                runbook     = "docs/runbooks/t3-user-service.md"
              }
            },
            {
              # The dispatch fell back off its first-preference pairing endpoint
              # (browser-session) to the legacy one — the running build moved/renamed
              # the pairing API. Pin-compatible today (the fallback works), but it
              # signals contract drift that a future build could break entirely.
              alert  = "T3PairFallbackHigh"
              expr   = "sum(count_over_time({job=\"devvm-journal\", unit=\"t3-dispatch.service\"} |~ \"paired .* fallback=true\" [30m])) > 0"
              for    = "0m"
              labels = { severity = "warning" }
              annotations = {
                summary     = "t3 dispatch is using the FALLBACK pairing endpoint — t3 moved the pairing API"
                description = "A t3 build is pairing via the legacy /api/auth/bootstrap because the preferred /api/auth/browser-session 404s. Still works via fallback, but add the new endpoint to pairEndpoints in scripts/t3-dispatch/main.go before a future build drops the legacy one."
                runbook     = "docs/runbooks/t3-drop-attribution.md"
              }
            },
            {
              # The wedge watchdog detected a dead/unresponsive T3 server listener
              # and restarted it (2026-07-08 class: OOMPolicy=continue keeps
              # the main proc alive but it drops its listener after a cgroup OOM).
              # Self-healed — skim why it wedged (cgroup OOM is the usual suspect).
              alert  = "T3WatchdogRestarted"
              expr   = "sum(count_over_time({job=\"devvm-journal\", identifier=\"t3-watchdog\"} |~ \"WATCHDOG: restarted\" [15m])) > 0"
              for    = "0m"
              labels = { severity = "warning" }
              annotations = {
                summary     = "t3-watchdog auto-restarted a wedged T3 server"
                description = "A user's T3 server (t3code.service) stopped answering its local port while its unit stayed active; the watchdog restarted it. Self-healed. Check the devvm journal (identifier=t3-watchdog) for which user and the failure reason."
                runbook     = "docs/runbooks/t3-watchdog.md"
              }
            },
            {
              # The watchdog hit its flap cap (default 3 restarts/30m) and stood
              # down while the instance is still unhealthy — restarting isn't
              # curing it. That user's t3 is DOWN until a human intervenes.
              alert  = "T3WatchdogExhausted"
              expr   = "sum(count_over_time({job=\"devvm-journal\", identifier=\"t3-watchdog\"} |~ \"WATCHDOG-EXHAUSTED\" [15m])) > 0"
              for    = "0m"
              labels = { severity = "critical" }
              annotations = {
                summary     = "t3-watchdog EXHAUSTED — a T3 server keeps wedging and stays down"
                description = "The watchdog restarted the same user's T3 server to its flap cap within the window and it is still failing probes, so it stood down. Investigate: cgroup OOM kills (journalctl -k), state.sqlite size, the running build; restart manually once the cause is addressed."
                runbook     = "docs/runbooks/t3-watchdog.md"
              }
            },
            {
              # The T3 user service (docs/architecture/t3-user-service.md):
              # upstream's launcher trial-started a new release, the trial
              # failed, and it restored the pre-update database and went back
              # to the previous release. Self-healed, but that release is bad
              # for this user and t3-update will try it again next run.
              # Source: each user's ~/.t3/userdata/logs/boot-service.log
              # (Alloy component loki.source.file.t3_user_service).
              alert  = "T3LauncherRolledBack"
              expr   = "sum by (user) (count_over_time({job=\"devvm-t3\"} |= \"[service-launcher] Update failed\" [30m])) > 0"
              for    = "0m"
              labels = { severity = "warning" }
              annotations = {
                summary     = "T3 for {{ $labels.user }} rolled back a failed update"
                description = "T3's launcher started a new release for {{ $labels.user }}, the release failed its trial start, and the launcher restored the database copy it took before the update and went back to the previous release. {{ $labels.user }}'s T3 runs, on the old release. Read why: homelab logs query '{job=\"devvm-t3\", user=\"{{ $labels.user }}\"} |= \"service-launcher\"' --since 1h. The kept database copy is in ~/.t3/runtime/db-backup/<id>.retained until the next update."
                runbook     = "docs/runbooks/t3-user-service.md"
              }
            },
            {
              # t3-update logs behind=<n> for every user every 15 minutes: the
              # stable releases newer than the one that user's T3 runs. Above 1
              # for a whole day means updates keep failing or keep rolling back,
              # since a busy user is forced after 24 h.
              alert  = "T3ServerBehind"
              expr   = "min by (user) (min_over_time({job=\"devvm-journal\", identifier=\"t3-update\"} |= \" behind=\" | regexp \"user=(?P<user>\\\\S+) .* behind=(?P<behind>\\\\d+)\" | unwrap behind [24h])) > 1"
              for    = "0m"
              labels = { severity = "warning" }
              annotations = {
                summary     = "T3 for {{ $labels.user }} has been more than one release behind for 24 h"
                description = "t3-update has seen {{ $labels.user }}'s T3 at least two stable releases behind on every run for a day. Read its decisions: homelab logs query '{job=\"devvm-journal\", identifier=\"t3-update\"} |= \"user={{ $labels.user }}\"' --since 24h. result=failed lines carry the output of `t3 update`; T3LauncherRolledBack fires when the new release failed its trial."
                runbook     = "docs/runbooks/t3-user-service.md"
              }
            },
            {
              # DEAD-MAN switch for the devvm log pipeline. Every rule in this
              # group is blind if the devvm journal stops reaching Loki — which
              # happened SILENTLY 2026-06-30..07-09 (journald went Storage=volatile,
              # promtail kept tailing the now-empty /var/log/journal; found only
              # because the t3-watchdog drill's alert never arrived). The devvm
              # logs every minute (t3 timers), so 30m of absence = pipeline dead.
              alert  = "DevvmJournalSilent"
              expr   = "absent_over_time({job=\"devvm-journal\"}[30m]) == 1"
              for    = "15m"
              labels = { severity = "critical" }
              annotations = {
                summary     = "devvm journal has stopped reaching Loki — ALL devvm alerts are blind"
                description = "No {job=\"devvm-journal\"} lines for >45m. Every t3/claude-auth alert in this group is non-functional until fixed. Check on the devvm: systemctl status alloy; curl -s 127.0.0.1:12345/metrics | grep -E 'loki_write_(sent|dropped)_entries|loki_source_journal'; journalctl -u alloy. Config source-of-truth: scripts/devvm-alloy.alloy, deployed by playbooks/devvm.yml (journald is Storage=volatile — the journal lives in /run/log/journal; the journal source must NOT pin path to /var/log/journal). Loki-side: 429 stream-limit = global 5000 active-stream cap saturated."
              }
            },
            {
              # DEAD-MAN switch for the PVE host log pipeline, the same shape
              # as DevvmJournalSilent above and added for the same reason,
              # after the same failure.
              #
              # On 2026-09-13 the host journal was moved to Storage=volatile
              # to stop 4.5 GB a day of writes. That deleted /var/log/journal,
              # which the hand-deployed promtail was reading, and shipping
              # stopped at 21:26:41Z. Nothing alerted. It was found two days
              # later only because someone went looking for a host journal
              # line and Loki had nothing within 36 hours of it. Two days of
              # history are unrecoverable, and the pvestatd stall counts that
              # the IO plan now depends on have a hole in them.
              #
              # devvm had the identical failure on 2026-06-30 and was blind
              # for nine days, which is what DevvmJournalSilent exists to
              # catch. That alert was never given a sibling for this host.
              #
              # The host is never quiet: 653 lines in five minutes measured
              # 2026-09-15, driven by snoopy execve logging, the fan-control
              # loop and a nut-driver restart loop. 30m of silence is dead.
              #
              # Since 2026-12-26 (spec 008) the journal is on disk again and
              # snoopy's lines come from the shipper's file job, not the journal,
              # under the same job label. identifier!="snoopy" keeps this
              # alert on the journal itself: otherwise snoopy's file would keep
              # the selector alive while the journal shipped nothing. The
              # journal without snoopy is about 5,700 lines an hour.
              alert  = "PveJournalSilent"
              expr   = "absent_over_time({job=\"pve-journal\", identifier!=\"snoopy\"}[30m]) == 1"
              for    = "15m"
              labels = { severity = "critical" }
              annotations = {
                summary     = "PVE host journal has stopped reaching Loki"
                description = "No {job=\"pve-journal\"} journal lines (snoopy aside) for >45m, so the host's journal and its sshd auth feed are blind. Check on 192.168.1.127: systemctl status alloy; curl -s 127.0.0.1:12345/metrics | grep -E 'loki_write_(sent|dropped)_entries|loki_source_journal'; journalctl -u alloy. Config source-of-truth: scripts/pve-alloy.alloy, deployed by playbooks/pve-host.yml. The journal is persistent here (/var/log/journal) since 2026-12-26, and the journal source must leave path UNSET, which follows both /run/log/journal and /var/log/journal; Alloy needs a restart to see a journal directory created after it started. The snoopy command audit comes from /run/snoopy/snoopy.log through Alloy's snoopy file source."
              }
            },
            {
              # Sibling of PveJournalSilent for snoopy's file (spec 008,
              # 2026-12-26). The file path has its own ways to break: no
              # /run/snoopy after a boot, a bad /etc/snoopy.ini, or Alloy's
              # snoopy source. Silence here is never real quiet: snoopy-rotate.timer
              # alone runs logrotate every 5 min, and the fan-control loop
              # makes about 700 lines a minute (measured 2026-12-26).
              alert  = "PveSnoopySilent"
              expr   = "absent_over_time({job=\"pve-journal\", identifier=\"snoopy\"}[30m]) == 1"
              for    = "15m"
              labels = { severity = "warning" }
              annotations = {
                summary     = "PVE host command audit (snoopy) has stopped reaching Loki"
                description = "No snoopy lines from the PVE host for >45m, so the root command audit is blind. Check on 192.168.1.127: ls -l /run/snoopy/ (tail snoopy.log; tmpfiles.d/snoopy.conf recreates the directory at boot); cat /etc/snoopy.ini (output = file:/run/snoopy/snoopy.log); systemctl status alloy and its loki.source.file.snoopy component (127.0.0.1:12345). Sources: scripts/pve-snoopy.ini and scripts/pve-alloy.alloy, deployed by playbooks/pve-host.yml."
              }
            },
            {
              # Per-user Claude refresh/backup/restore exhausted its automatic
              # recovery path. This is actionable: that user needs interactive SSO,
              # or the scoped Vault token/bootstrap needs repair.
              # Groups by the USER, which is the whole point of the alert.
              # It used to `sum by (unit)`, but this stream carries no `unit`
              # label (its labels are host, identifier, job, service_name,
              # detected_level), so the group key was always empty: every user
              # collapsed into one series and the summary rendered as
              # "...recovery failed on" with nothing after it. Verified against
              # live Loki 2026-08-10. The user is in the line body instead —
              #   user=ancamilea FAIL no recoverable Claude OAuth credential...
              # — so it is extracted with regexp. (logfmt would choke on the
              # bare FAIL/WARN token that follows.)
              #
              # Window widened 15m -> 7h. The per-user timer runs every ~6h, and
              # with a 15m lookback the alert resolved 15m after each run and
              # re-fired at the next one: 24 fire/resolve pairs in 7 days = 48
              # Slack posts, every single firing duration exactly 15m, for one
              # standing condition (a user who has never completed interactive
              # SSO). 7h spans the timer interval, so a persistent failure stays
              # one continuous alert and clears once a run succeeds.
              alert  = "WorkstationClaudeAuthInvalid"
              expr   = "sum by (user) (count_over_time({job=\"devvm-journal\", identifier=\"claude-auth-sync\"} |~ \"FAIL\" | regexp \"user=(?P<user>[a-zA-Z0-9_.-]+)\" [7h])) > 0"
              for    = "0m"
              labels = { severity = "warning" }
              annotations = {
                summary     = "Claude authentication recovery failed for user={{ $labels.user }}"
                description = "The Workstation renewal agent could not validate Claude auth, renew its scoped Vault token, or recover from the Vault backup. Follow the per-user SSO recovery runbook."
                runbook     = "docs/runbooks/claude-auth-renew-workstation.md"
              }
            },
            {
              # The Codex usage Readings (specs/001-codex-budget) are the
              # history behind `homelab codex budget` and the burndown; a dead
              # reader leaves gaps. The reader timer runs every 30 min and prints
              # "reading: ..." on success. An expired shared sign-in prints
              # "skipped: the shared sign-in expired ..." and counts as healthy:
              # it only happens while nobody uses Codex, and Codex renews it on
              # next use. 2h with neither line covers a stopped timer and a Stop
              # (which also files its own issue).
              alert  = "CodexBudgetReadingsStale"
              expr   = "absent_over_time({job=\"devvm-journal\", unit=\"codex-budget-read.service\"} |~ \"reading: |skipped: the shared sign-in expired\" [2h]) == 1"
              for    = "0m"
              labels = { severity = "warning" }
              annotations = {
                summary     = "Codex budget reader has run no healthy Reading for 2h"
                description = "codex-budget-read.service on the devvm has not logged a successful Reading in 2h, so the Codex usage history has a gap. On the devvm: homelab codex budget; journalctl -u codex-budget-read.service; systemctl list-timers codex-budget-read.timer. After a 401/403/429 Stop, fix the cause and run homelab codex budget --clear-stop."
                runbook     = "docs/architecture/codex-budget.md"
              }
            },
          ]
        },
        {
          # Agent pool Fallback proxy (specs/003-agent-pool, fallback.alert and
          # fallback.canary). Each switched devvm user runs
          # agent-pool-fallback@<user>.service, which sends their harnesses'
          # requests to the Pool and goes direct to Anthropic only when the
          # Pool cannot be reached. Design: docs/architecture/agent-pool.md,
          # "Fallback proxy". info: the Pool path still works while either fires.
          name = "Agent pool fallback (devvm)"
          rules = [
            {
              # systemd writes "<unit>: Failed with result '<reason>'." once per
              # failed run, under unit="init.scope" (PID 1), not under the
              # unit's own label; checked against live Loki on 2026-12-24.
              # Restart=always brings the proxy back after 1 s, so 3 in 10m is
              # a crash loop, not one bad exit. The pattern needs "@" right
              # after "fallback", so the canary unit's own failures, which
              # AgentPoolFallbackCanaryFailed covers, do not count here.
              alert  = "AgentPoolFallbackUnitFailing"
              expr   = "sum by (user) (count_over_time({job=\"devvm-journal\", unit=\"init.scope\"} |~ \"agent-pool-fallback@[a-zA-Z0-9_-]+[.]service: Failed with result\" | regexp \"agent-pool-fallback@(?P<user>[a-zA-Z0-9_-]+)[.]service\" [10m])) >= 3"
              for    = "0m"
              labels = { severity = "info" }
              annotations = {
                summary     = "The Fallback proxy of {{ $labels.user }} failed {{ $value }} times in 10m"
                description = "agent-pool-fallback@{{ $labels.user }}.service keeps exiting. While it is down, that user's Claude Code, T3 and pi cannot connect, because they point at it. Why: homelab logs query '{job=\"devvm-journal\", unit=\"agent-pool-fallback@{{ $labels.user }}.service\"}' --since 1h, and on the devvm systemctl status agent-pool-fallback@{{ $labels.user }}. After 5 starts in 10m the unit stays failed and OnFailure runs the provisioner, which points the user at the Pool, with no fallback. To recover: fix the cause, then sudo systemctl reset-failed agent-pool-fallback@{{ $labels.user }} and sudo systemctl start t3-provision-users.service. The provisioner starts the unit and moves the user back to the proxy once /healthz answers and the listener is the user's own. A plain systemctl restart is refused until the reset or the end of the 10m, and it does not move the clients back."
                runbook     = "docs/architecture/agent-pool.md"
              }
            },
            {
              # The daily canary sends one Haiku request with max_tokens 1 on
              # the direct path (the user's setup-token to Anthropic), so a
              # change on Anthropic's side to what a setup-token needs shows up
              # before the Pool next fails. The timer runs once a day, so a 25h
              # window keeps one failure firing until after the next day's
              # run. A passing run by hand does not clear it early.
              alert  = "AgentPoolFallbackCanaryFailed"
              expr   = "sum by (unit) (count_over_time({job=\"devvm-journal\", unit=~\"agent-pool-fallback-canary@.+[.]service\"} |= \"canary FAILED\" [25h])) > 0"
              for    = "0m"
              labels = { severity = "info" }
              annotations = {
                summary     = "{{ $labels.unit }}: the Fallback proxy's direct path failed its daily canary"
                description = "One request with the user's setup-token straight to Anthropic did not get 200, so if the Pool goes down now, that user's harnesses get an error instead of a direct answer. The Pool path is not affected. The line, with the status: homelab logs query '{job=\"devvm-journal\", unit=\"{{ $labels.unit }}\"} |= \"canary\"' --since 25h. A 401 or 403 means the setup-token in ~/.config/claude-auth-sync/claude-oauth.env is expired or revoked (docs/runbooks/claude-auth-renew-workstation.md). A 400 that names a header or the system prompt means Anthropic changed what a setup-token request needs: change scripts/workstation/agent_pool_fallback.py to match. Run it again as the user: sudo systemctl start {{ $labels.unit }}."
                runbook     = "docs/architecture/agent-pool.md"
              }
            },
          ]
        },
        {
          # Claude session loss on the devvm. Until this group existed, a session
          # dying was found by looking at the sidebar and counting — which is how
          # the 2026-09-01 05:55 kill was noticed, hours later.
          #
          # Two producers. The kernel writes the oom-kill line itself; everything
          # else comes from tl-session-watch, which ships in the terminal-lobby
          # package and logs logfmt under SyslogIdentifier=tl-session-watch. That
          # identifier MUST stay in the allowlist in scripts/devvm-alloy.alloy:
          # the label is what these selectors match, and without it they match
          # nothing and say nothing about it.
          #
          # All three group by USER over a wide window, so a burst reads as one
          # continuous alert rather than one Slack post per kill. Replaying the
          # 2026-08-16 event (~21 kills in two minutes) gives one message per
          # affected user. severity=warning means notify once, no re-ping while
          # firing, with the daily digest carrying standing state.
          #
          # Design: docs/plans/2026-09-01-devvm-session-loss-alerting.md
          name = "Claude Session Loss (devvm)"
          rules = [
            {
              # The cap doing its job, on the wrong victim. constraint=MEMCG means
              # the PANE hit its own 6G ceiling, which is independent of box
              # memory: this fires with 20 GiB free on the box, and
              # DevvmMemoryPressure does not fire with it. Measured over the 7
              # days before this rule: 3 panes hit the cap, 2 of them killing a
              # claude.
              #
              # Grouped by uid because that is what the kernel line carries
              # (1000=wizard, 1002=emo); tl-session-watch's own lines carry the
              # username.
              # The OTHER killer on this box, and the one that acts when the
              # BOX is short rather than a single pane. earlyoom runs with
              # -m 5,3: SIGTERM at 5% MemAvailable, SIGKILL at 3%. It picks by
              # badness, which on a workstation full of Claude sessions
              # usually means a claude. Measured on 2026-09-01 18:49-18:51,
              # the last event before this rule: 90 kill signals against uid
              # 1000 in one 2h window, taking claude processes, a vitest run
              # and python3; uid 1002 lost 1.
              #
              # Matched on "to process" deliberately. earlyoom prints its
              # thresholds at startup as "sending SIGTERM when mem <= 5.00%",
              # which a bare /sending SIGTERM/ matches, so that filter would
              # have paged on every restart of the service (3 in the 397h to
              # 2026-09-03). This version of earlyoom never prints "Killing
              # process" at all. Both signals are counted: earlyoom escalates
              # SIGTERM to SIGKILL for the same victim, so one stubborn process
              # can contribute two, and it also SIGKILLs directly once below
              # the lower threshold.
              #
              # 2h window grouped by uid, matching ClaudeOOMKilled, so a burst
              # is one Slack line per affected user rather than ninety. uid
              # 1000=wizard, 1002=emo, 0=root. Distinct from ClaudeOOMKilled,
              # which reads the KERNEL's memcg oom-kill line: that one is a
              # pane hitting its own 6G cap with the box otherwise healthy,
              # this one is the box itself running out.
              alert  = "EarlyoomKilledProcess"
              expr   = "sum by (uid) (count_over_time({job=\"devvm-journal\", identifier=\"earlyoom\"} |~ \"sending SIG(TERM|KILL) to process\" | regexp \"uid (?P<uid>[0-9]+)\" [2h])) > 0"
              for    = "0m"
              labels = { severity = "warning" }
              annotations = {
                summary     = "earlyoom killed {{ $value }} processes on the devvm (uid={{ $labels.uid }})"
                description = "The box ran out of memory and earlyoom started picking victims, which on this machine usually means Claude sessions. WHAT DIED: homelab logs query '{job=\"devvm-journal\", identifier=\"earlyoom\"} |~ \"to process\"' --since 2h. uid 1000=wizard, 1002=emo, 0=root. A SIGTERM that escalated counts twice. DevvmMemoryPressure should have fired first at 8% available; if it did not, the box crossed from healthy to 5% inside one 2-minute scrape. Containment design: docs/post-mortems/2026-06-22-devvm-mem-io-overload-containment.md."
              }
            },
            {
              alert  = "ClaudeOOMKilled"
              expr   = "sum by (uid) (count_over_time({job=\"devvm-journal\", identifier=\"kernel\"} |= \"oom-kill:\" |= \"task=claude\" | regexp \"uid=(?P<uid>[0-9]+)\" [2h])) > 0"
              for    = "0m"
              labels = { severity = "warning" }
              annotations = {
                summary     = "A claude was OOM-killed on the devvm (uid={{ $labels.uid }})"
                description = "The kernel killed a claude process to satisfy a memory limit. constraint=CONSTRAINT_MEMCG means the pane hit its own 6G cap, not that the box ran out. Which pane and which victim: homelab logs query '{job=\"devvm-journal\", identifier=\"kernel\"} |= \"oom-kill:\" |= \"task=claude\"' --since 2h. uid 1000=wizard, 1002=emo. Cap design: docs/plans/2026-08-16-devvm-pane-memory-cap.md."
              }
            },
            {
              # The effect, from the watcher rather than the kernel, so it covers
              # every cause and not just OOM. session_died = the session left tmux
              # with no tmux-persist TOMBSTONE written in the last 90s, which means
              # nobody ended it on purpose. claude_died = the session survived and
              # the conversation in it did not.
              #
              # The tombstone, not the manifest row: tmux-persist-forget appends to
              # <user>.forgotten.tsv and leaves the manifest row alone until the
              # next 5-minute save. The first version of this read an orphaned row
              # and so called every deliberate kill a death for up to five minutes.
              #
              # A clean /exit used to land here too, and paged emo on
              # 2026-09-03 for tidying up. tmux-api's DELETE handler writes the
              # tombstone, which covers a kill from the lobby and a T3 thread
              # deletion, since t3-sync goes through that endpoint. It never saw
              # a user typing /exit: claude ends, its pane exits, the session
              # closes, and tmux-api is not involved. The SessionEnd hook now
              # records that ending itself, in /run/user/<uid>/tl-clean-exit.tsv,
              # and the watcher reads it alongside the tombstones. A hook cannot
              # run when the process is SIGKILLed or OOM-killed, so this narrows
              # the rule without blinding it (terminal-lobby 239324c).
              #
              # Remaining false positive: `tmux kill-session` typed at a CLI.
              # It tombstones nothing and fires no hook, so it still reads as a
              # death.
              alert  = "ClaudeSessionDied"
              expr   = "sum by (user) (count_over_time({job=\"devvm-journal\", identifier=\"tl-session-watch\"} |~ \"event=(session_died|claude_died)\" | logfmt [2h])) > 0"
              for    = "0m"
              labels = { severity = "warning" }
              annotations = {
                summary     = "{{ $value }} of {{ $labels.user }}'s Claude sessions died in the last 2h"
                description = "A session disappeared without being deliberately killed, or its claude died inside a pane that survived. WHICH ONES: homelab logs query '{job=\"devvm-journal\", identifier=\"tl-session-watch\"} |~ \"event=(session_died|claude_died)\"' --since 2h. Correlate with ClaudeOOMKilled for the memory cause; a death with no OOM line beside it was something else. A CLI `tmux kill-session` that skipped tmux-persist-forget also lands here."
              }
            },
            # PaneNearMemoryCap, a pre-warning at a pane's memory level, was here
            # from 2026-09-01 to 2026-09-26 and was removed on purpose. It posted
            # about 51 times in 26 days, and all 5 claude kills in that time went
            # ahead despite a 26-54 minute warning, so it prevented none. A killed
            # conversation resumes from its transcript (claude --resume), so the
            # alerts that fire after a kill are enough. tl-session-watch stopped
            # emitting pane_near_cap in terminal-lobby 0.74.0; tl_pane_memory_bytes
            # and tl_pane_unreclaimable_bytes still export pane memory for history.
            {
              # DEAD-MAN switch for the watcher, mirroring DevvmJournalSilent one
              # level down: that one catches the pipeline dying, this one catches
              # the producer dying. It exists because DevvmJournalSilent was itself
              # added only after a t3-watchdog drill's alert never arrived, and a
              # watcher whose whole job is preventing silent failure is the worst
              # possible thing to lose silently.
              #
              # The watcher heartbeats every 30s whether or not it found anything,
              # so 30m of absence is unambiguous. Its /health on 127.0.0.1:7689
              # reports stale rather than up once ticks stop, which covers the
              # running-but-wedged case at release time.
              alert  = "SessionWatchSilent"
              expr   = "absent_over_time({job=\"devvm-journal\", identifier=\"tl-session-watch\"}[30m]) == 1"
              for    = "10m"
              labels = { severity = "warning" }
              annotations = {
                summary     = "tl-session-watch has gone quiet — nothing is reporting lost Claude sessions"
                description = "No heartbeat for >40m, so ClaudeSessionDied is blind. On the devvm: systemctl status tl-session-watch; curl -s 127.0.0.1:7689/health; journalctl -u tl-session-watch -n 50. If the journal pipeline is the problem instead, DevvmJournalSilent fires alongside this."
              }
            },
          ]
        },
        {
          # Wave 1 security alerts (beads code-8ywc). Routed via Loki ruler →
          # prometheus-alertmanager → #security Slack receiver. Allowlist CIDRs:
          # 10.0.20.0/22, 192.168.1.0/24, K8s pod CIDR 10.10.0.0/16, K8s service
          # CIDR 10.96.0.0/12. Identity allowlist: me@viktorbarzin.me only.
          # NOTE: K1 (cluster-admin grant) intentionally skipped.
          name = "Security Wave 1"
          rules = [
            # V1: Root token created (Vault audit, vault-tail sidecar stream)
            {
              alert  = "VaultRootTokenCreated"
              expr   = "sum(count_over_time({namespace=\"vault\",container=\"audit-tail\"} | json | request_path=\"auth/token/create\" |~ \"\\\"policies\\\":\\\\[\\\"root\\\"\\\\]\" [5m])) > 0"
              for    = "0m"
              labels = { severity = "critical", lane = "security" }
              annotations = {
                summary     = "Vault root token created"
                description = "A token with policies=[root] was issued via auth/token/create. Verify this is a planned bootstrap or break-glass; otherwise treat as critical compromise."
                runbook     = "docs/runbooks/security-incident.md#v1-root-token-created"
              }
            },
            # V2: Audit device disabled/modified
            {
              alert  = "VaultAuditDeviceModified"
              expr   = "sum(count_over_time({namespace=\"vault\",container=\"audit-tail\"} | json | request_path=~\"sys/audit/.+\" | operation=~\"(create|delete|update)\" [5m])) > 0"
              for    = "0m"
              labels = { severity = "critical", lane = "security" }
              annotations = {
                summary = "Vault audit device modified — attacker may be silencing visibility"
                runbook = "docs/runbooks/security-incident.md#v2-audit-device-disabledmodified"
              }
            },
            # V3: Seal status changed
            {
              alert  = "VaultSealChanged"
              expr   = "sum(count_over_time({namespace=\"vault\",container=\"audit-tail\"} | json | request_path=\"sys/seal\" | operation=\"update\" [5m])) > 0"
              for    = "0m"
              labels = { severity = "critical", lane = "security" }
              annotations = {
                summary = "Vault seal status changed via API — confirm planned operation"
                runbook = "docs/runbooks/security-incident.md#v3-seal-status-changed"
              }
            },
            # V4: Policy modified
            {
              alert  = "VaultPolicyModified"
              expr   = "sum(count_over_time({namespace=\"vault\",container=\"audit-tail\"} | json | request_path=~\"sys/policies/acl/.+\" | operation=~\"(create|update|delete)\" [5m])) > 0"
              for    = "0m"
              labels = { severity = "warning", lane = "security" }
              annotations = {
                summary = "Vault policy modified — verify Terraform-driven change"
                runbook = "docs/runbooks/security-incident.md#v4-policy-modified"
              }
            },
            # V5: Auth failure spike
            {
              alert  = "VaultAuthFailureSpike"
              expr   = "sum(count_over_time({namespace=\"vault\",container=\"audit-tail\"} | json | type=\"response\" |~ \"\\\"error\\\":\\\"permission denied\\\"\" [1m])) > 10"
              for    = "1m"
              labels = { severity = "warning", lane = "security" }
              annotations = {
                summary = "Vault permission-denied spike >10/min — possible brute force or CI rotation glitch"
                runbook = "docs/runbooks/security-incident.md#v5-auth-failure-spike"
              }
            },
            # V7: Viktor identity from non-allowlist source IP
            # XFF trust enabled, so request.remote_address is the real client IP.
            # Allowlist regex covers: 10.0.20.x, 192.168.1.x, pod CIDR 10.10.x.x,
            # service CIDR 10.96-111.x.x, Headscale tailnet 100.64-127.x.x.
            {
              alert  = "VaultViktorFromUnexpectedIP"
              expr   = "sum(count_over_time({namespace=\"vault\",container=\"audit-tail\"} | json | auth_metadata_username=\"me@viktorbarzin.me\" | request_remote_address!~\"^(10\\\\.0\\\\.2[0-3]\\\\.|192\\\\.168\\\\.1\\\\.|10\\\\.10\\\\.|10\\\\.(9[6-9]|1[01][0-9]|111)\\\\.|100\\\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\\\\.).*\" [5m])) > 0"
              for    = "0m"
              labels = { severity = "critical", lane = "security" }
              annotations = {
                summary = "Vault auth as me@viktorbarzin.me from non-allowlist source IP — possible stolen OIDC token"
                runbook = "docs/runbooks/security-incident.md#v7-viktors-vault-identity-from-unexpected-source-ip"
              }
            },
            # K2: ServiceAccount token used from outside cluster.
            # Allowlist = pod CIDR + LAN + devvm VLAN 10 + Headscale tailnet.
            # Anything else = likely stolen SA token used externally.
            # NOTE: sourceIPs is a JSON *array*; Loki's no-arg `| json` flattens
            # nested objects but does NOT index arrays, so it never populates
            # `sourceIPs_0` (always empty -> matched every event). Use an
            # explicit array expression + a non-empty guard. (fixed 2026-07-06)
            # One exempt pair: HA London switches the Yiko camera with the
            # ecovacs-video-proxy/camera-switch token (get/patch on one
            # Deployment), and its calls arrive from 192.168.8.103, ha-london's
            # own address (docs/runbooks/london-yiko.md); until 2026-11-22 the
            # Flint masqueraded them as 10.3.2.6. That fired 15 times in
            # 2026-11-01..05. The same token from any other IP, or any other
            # token from 192.168.8.103, still alerts. 192.168.8.20 is the Dell
            # worker node (ADR-0045): its pods reach the API from the node IP.
            {
              alert  = "K8sSATokenFromUnexpectedIP"
              expr   = "sum(count_over_time({job=\"kubernetes-audit\"} | json user_username=\"user.username\", sourceIPs_0=\"sourceIPs[0]\" | user_username=~\"system:serviceaccount:.+\" | sourceIPs_0!=\"\" | sourceIPs_0!~\"^(192\\\\.168\\\\.8\\\\.20$|10\\\\.0\\\\.2[0-3]\\\\.|192\\\\.168\\\\.1\\\\.|10\\\\.0\\\\.10\\\\.|10\\\\.10\\\\.|10\\\\.(9[6-9]|1[01][0-9]|111)\\\\.|100\\\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\\\\.).*\" | user_username!=\"system:serviceaccount:ecovacs-video-proxy:camera-switch\" or sourceIPs_0!=\"192.168.8.103\" [5m])) > 0"
              for    = "0m"
              labels = { severity = "critical", lane = "security" }
              annotations = {
                summary = "K8s ServiceAccount token used from non-allowlist source IP — possible stolen SA token"
                runbook = "docs/runbooks/security-incident.md#k2-serviceaccount-token-used-from-outside-cluster"
              }
            },
            # K3: Secret read in sensitive namespace by unexpected actor.
            # Allowlisted readers: ESO controller, sealed-secrets controller,
            # Vault SA, me@viktorbarzin.me. Anyone else = alert.
            {
              alert  = "K8sSensitiveSecretReadByUnexpectedActor"
              expr   = "sum(count_over_time({job=\"kubernetes-audit\"} | json | verb=~\"get|list\" | objectRef_resource=\"secrets\" | objectRef_namespace=~\"vault|sealed-secrets|external-secrets\" | user_username!~\"^(me@viktorbarzin\\\\.me|system:serviceaccount:external-secrets:.+|system:serviceaccount:sealed-secrets:.+|system:serviceaccount:vault:.+)$\" [5m])) > 0"
              for    = "0m"
              labels = { severity = "critical", lane = "security" }
              annotations = {
                summary = "Sensitive Secret read in vault/sealed-secrets/external-secrets by non-allowlisted actor"
                runbook = "docs/runbooks/security-incident.md#k3-secret-read-in-sensitive-namespace-by-unexpected-actor"
              }
            },
            # K4: Exec into pod in sensitive namespace.
            # Excluded alongside Viktor: the vault-audit-rotate CronJob, which
            # stat/gzip/truncates /vault/audit/vault-audit.log inside vault-0/1/2
            # nightly at 03:30. The audit log lives in the container with no volume
            # to mount, so rotation can only go through `kubectl exec` and this rule
            # fired every night from 2026-09-02 (the day the CronJob was applied).
            # Its Role is scoped to resource_names vault-0/1/2, so the exclusion
            # cannot hide an exec into any other pod in the namespace.
            # Also excluded: Ivan's agent (ivanpetrov:ivanpetrov-agent) when
            # RBAC refuses it (403). Ivan owns the tatkovagradina database and
            # reads it through postgresql-lb (docs/agents/databases.md); his
            # agent tried exec psql into dbaas four times on 2026-12-17..21 and
            # each refusal fired this rule. An exec by it that succeeds, or one
            # by any other actor, still fires.
            {
              alert  = "K8sExecIntoSensitiveNamespace"
              expr   = "sum(count_over_time({job=\"kubernetes-audit\"} | json | verb=\"create\" | objectRef_resource=\"pods\" | objectRef_subresource=\"exec\" | objectRef_namespace=~\"vault|kube-system|dbaas|cnpg-system\" | user_username!~\"^(me@viktorbarzin\\\\.me|system:serviceaccount:vault:vault-audit-rotate)$\" | user_username!=\"system:serviceaccount:ivanpetrov:ivanpetrov-agent\" or responseStatus_code!=\"403\" [5m])) > 0"
              for    = "0m"
              labels = { severity = "warning", lane = "security" }
              annotations = {
                summary = "kubectl exec into sensitive namespace (vault/kube-system/dbaas/cnpg-system) by non-Viktor actor"
                runbook = "docs/runbooks/security-incident.md#k4-exec-into-sensitive-pod"
              }
            },
            # K5: Mass delete of pods/secrets/configmaps in 60s by single actor.
            # Excludes legitimate bulk-deleters (2026-07-06, extended 2026-07-07
            # — these fired SECURITY/CRITICAL + RESOLVED on a loop): kubelets
            # (system:node:* reap pods), the kube-system GC + namespace-controller
            # + daemon-set-controller (replaces evicted DS pods during node
            # pressure), woodpecker CI (pipeline-pod cleanup), and the local-path
            # provisioner (deletes its helper pods for every Woodpecker workspace
            # PVC — >5/60s on any busy CI window), and post-boot-reconcile
            # (reboot self-heal: restarts pods that missed Kyverno wait-for
            # injection on a cold boot — capped at 15/run), and the NVIDIA
            # gpu-operator (deletes its ConfigMaps and pods after a GPU node
            # reboot; 2026-10-24, when it also reinstalled the driver there; the
            # driver is on the host since 2026-12-26). A human (me@viktorbarzin.me /
            # kubernetes-admin) or an app-namespace SA doing >5 deletes/60s still
            # fires.
            # chrome-broker deleting its OWN pool pods (chrome-worker-*) is also
            # excluded (2026-12-18): it deletes one bare worker per session
            # release, idle-reap and failed acquire, so a hub with several
            # parallel sessions releases >5 per minute in normal use (emo's pool
            # did 6 successful releases in 60s on 12-18). The exclusion is the
            # pair (actor AND name prefix), so the broker deleting anything else,
            # such as a chrome-hub pod, still fires.
            # The k8s-version-upgrade chain's SA (k8s-upgrade:k8s-upgrade-job)
            # deleting PODS is also excluded (2026-12-20): drain_node's
            # predrain_unstick deletes every pod on the node whose PDB allows
            # 0 disruptions (drain's eviction would loop on them), then repeats
            # every 60s while the drain runs. The v1.35.12 run on 12-20 deleted
            # 7, 9 and 11 pods/60s on node1-3 (vault, authentik, coredns,
            # traefik, immich-api, anubis...) and fired this as critical every
            # weekly upgrade. The exclusion is the pair (actor AND pods), so the
            # SA deleting Secrets or ConfigMaps still fires.
            # system:kube-scheduler deleting PODS is also excluded (2026-12-27):
            # those deletes are preemption, the designed load-shedding step
            # (nice-to-have, ci and guest pods make room for protected pods when a
            # node leaves; see ClusterCannotTolerateNonGpuNodeLoss, which is the
            # capacity alert for it). On 12-27 a manual drain of k8s-node5
            # (10:20-10:40) made the scheduler preempt 6-25 pods/60s across ~30
            # namespaces, all events reason=Preempted. Its per-minute peak went
            # over 5 on 7 of the 14 days to 12-27 (6, 7, 16, 13, 11, 11, 25), so
            # this fired as critical whenever a node drained or rebooted. The
            # scheduler deletes nothing but pods; the pair (actor AND pods)
            # keeps any other delete under that identity firing.
            # The kube-system replicaset-controller deleting PODS is also
            # excluded (2026-12-30): it deletes a pod only when a ReplicaSet
            # scales down, which is every rolling update and every scale-down,
            # so any change to many pod templates at once deletes the old pods
            # of every Deployment it touches. On 12-30 the cold-start waves 2
            # and 3 (priorityClassName in the templates of ~40 namespaces)
            # rolled 6/60s at 10:05-10:16 and fired this as critical. Over the
            # 15 days to 12-30 it went over 5/60s on 10 days, peaks 8, 6, 9,
            # 12, 183 (12-24), 33, 14, 10, 7 and 137 (12-30 03:02), all
            # cluster-wide rollouts and scale-downs. The deletes follow a write
            # to a Deployment or ReplicaSet made under the writer's own
            # identity, like the generic-garbage-collector and
            # daemon-set-controller deletes excluded above. The pair (actor AND
            # pods) keeps any other delete under that identity firing.
            # Deletes answered 404 are not counted (2026-12-27): they removed
            # nothing. When the weekly pg-restore-test cleanup deleted its
            # throwaway Cluster on 12-27, the CNPG operator
            # (cnpg-system:cnpg-cloudnative-pg) sent 13 deletes of
            # pg-restore-test/cnpg-default-monitoring in 51s, 1 answered 200
            # and 12 answered 404, and fired this as critical. That repeats on
            # every weekly restore test. Without the 404s that minute counts 1.
            # Every actor is still counted for a delete that succeeded (200),
            # or one that was refused (403), which can be a probe.
            {
              alert  = "K8sMassDelete"
              expr   = "sum by (user_username) (count_over_time({job=\"kubernetes-audit\"} | json | verb=\"delete\" | objectRef_resource=~\"pods|secrets|configmaps\" | responseStatus_code!=\"404\" | user_username!~\"^system:(node:.+|serviceaccount:(kube-system:(generic-garbage-collector|namespace-controller|daemon-set-controller)|woodpecker:.+|local-path-storage:local-path-provisioner-service-account|kyverno:post-boot-reconcile|nvidia:gpu-operator))$\" | (user_username!=\"system:serviceaccount:chrome-service:chrome-broker\" or objectRef_name!~\"chrome-worker-.+\") | (user_username!=\"system:serviceaccount:k8s-upgrade:k8s-upgrade-job\" or objectRef_resource!=\"pods\") | (user_username!=\"system:kube-scheduler\" or objectRef_resource!=\"pods\") | (user_username!=\"system:serviceaccount:kube-system:replicaset-controller\" or objectRef_resource!=\"pods\") [1m])) > 5"
              for    = "1m"
              labels = { severity = "critical", lane = "security" }
              annotations = {
                summary = "Mass delete (>5 Pod/Secret/ConfigMap in 60s) by {{ $labels.user_username }}"
                runbook = "docs/runbooks/security-incident.md#k5-mass-delete"
              }
            },
            # K6: Audit policy or audit-log path modified — attacker silencing
            # visibility. The audit policy file is /etc/kubernetes/policies/audit-policy.yaml
            # on master; changes go via kubeadm reconfig. Detect via API access
            # to apiserver kubeadm-config ConfigMap.
            # Writes by the kubeadm binary as kubernetes-admin are excluded:
            # `kubeadm upgrade apply` rewrites the CM on every control-plane
            # upgrade (stacks/k8s-version-upgrade runs one per patch release),
            # and `kubeadm init phase upload-config` is how apiserver-oidc.tf
            # reconciles it. On 2026-12-20 the automated v1.35.12 master upgrade
            # made the only 3 writes in 7 days (all kubeadm/v1.35.12, 21:05 UTC)
            # and fired this as critical. Any other client (kubectl edit/patch,
            # a stolen SA token, a non-admin user) still fires.
            {
              alert  = "K8sAuditPolicyModified"
              expr   = "sum(count_over_time({job=\"kubernetes-audit\"} | json | verb=~\"update|patch\" | objectRef_resource=\"configmaps\" | objectRef_name=\"kubeadm-config\" | objectRef_namespace=\"kube-system\" | userAgent !~ \"kubeadm/.*\" or user_username != \"kubernetes-admin\" [5m])) > 0"
              for    = "0m"
              labels = { severity = "critical", lane = "security" }
              annotations = {
                summary = "kubeadm-config ConfigMap modified — could be audit policy change"
                runbook = "docs/runbooks/security-incident.md#k6-audit-policy-modified"
              }
            },
            # K7: New ClusterRole created with verbs=* and resources=*.
            # Allowlist excludes calico-system, kyverno, nvidia, etc. which legitimately
            # create such ClusterRoles via Helm.
            {
              alert  = "K8sClusterRoleWildcardCreated"
              expr   = "sum(count_over_time({job=\"kubernetes-audit\"} | json | verb=\"create\" | objectRef_resource=\"clusterroles\" |~ \"\\\"verbs\\\":\\\\[\\\"\\\\*\\\"\\\\]\" |~ \"\\\"resources\\\":\\\\[\\\"\\\\*\\\"\\\\]\" [5m])) > 0"
              for    = "0m"
              labels = { severity = "warning", lane = "security" }
              annotations = {
                summary = "New ClusterRole with verbs=[*]+resources=[*] created — privilege escalation primitive"
                runbook = "docs/runbooks/security-incident.md#k7-new-clusterrole-with-full-wildcards"
              }
            },
            # K8: Anonymous binding granted — catastrophic.
            {
              alert  = "K8sAnonymousBindingGranted"
              expr   = "sum(count_over_time({job=\"kubernetes-audit\"} | json | verb=\"create\" | objectRef_resource=~\"rolebindings|clusterrolebindings\" |~ \"system:(anonymous|unauthenticated)\" [5m])) > 0"
              for    = "0m"
              labels = { severity = "critical", lane = "security" }
              annotations = {
                summary = "Binding granted to system:anonymous or system:unauthenticated — full cluster compromise risk"
                runbook = "docs/runbooks/security-incident.md#k8-anonymous-binding"
              }
            },
            # K9: Viktor's identity from non-allowlist source IP. 192.168.8.x is
            # the London LAN, which reaches the API without NAT since 2026-11-22.
            # Same sourceIPs array-extraction fix + VLAN 10 allowlist as K2
            # above (no-arg `| json` never populates `sourceIPs_0`). (fixed 2026-07-06)
            {
              alert  = "K8sViktorFromUnexpectedIP"
              expr   = "sum(count_over_time({job=\"kubernetes-audit\"} | json user_username=\"user.username\", sourceIPs_0=\"sourceIPs[0]\" | user_username=\"me@viktorbarzin.me\" | sourceIPs_0!=\"\" | sourceIPs_0!~\"^(192\\\\.168\\\\.8\\\\.|10\\\\.0\\\\.2[0-3]\\\\.|192\\\\.168\\\\.1\\\\.|10\\\\.0\\\\.10\\\\.|10\\\\.10\\\\.|10\\\\.(9[6-9]|1[01][0-9]|111)\\\\.|100\\\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\\\\.).*\" [5m])) > 0"
              for    = "0m"
              labels = { severity = "critical", lane = "security" }
              annotations = {
                summary = "K8s API request as me@viktorbarzin.me from non-allowlist source IP — possible stolen kubeconfig/OIDC token"
                runbook = "docs/runbooks/security-incident.md#k9-viktors-identity-from-unexpected-source-ip"
              }
            },
            # S1: PVE sshd auth success from non-allowlist IP.
            # Fed by the PVE host's log shipper (scripts/pve-alloy.alloy),
            # which moves sshd lines to job=sshd-pve.
            #
            # Allowlist: VLAN 20-23 (nodes and pods, which reach the host over
            # its own VLAN 20 leg 10.0.20.3 since 2026-12-15), the home LAN
            # (192.168.1.x, incl. OPNsense's SNAT address .2), Tailscale CGNAT,
            # and the devvm's own 10.0.10.10 — the one VLAN 10 address the PVE
            # root keys admit (playbooks/pve-host.yml, step 5b of
            # docs/plans/2026-12-15-sofia-network-simplification.md). Until step
            # 6 the devvm arrives as 192.168.1.2 via OPNsense's WAN NAT, but a
            # connection to 10.0.20.3 is routed VLAN 10 -> VLAN 20 without NAT
            # and arrives as 10.0.10.10; after step 6 every devvm login does.
            # Only the exact devvm address is allowed, not all of VLAN 10.
            {
              alert  = "PVEsshLoginFromUnexpectedIP"
              expr   = "sum(count_over_time({job=\"sshd-pve\"} |~ \"Accepted (publickey|password|keyboard-interactive)\" | regexp \"Accepted (?P<method>\\\\S+) for (?P<user>\\\\S+) from (?P<ip>\\\\S+) port\" | ip!~\"^(10\\\\.0\\\\.10\\\\.10$|10\\\\.0\\\\.2[0-3]\\\\.|192\\\\.168\\\\.1\\\\.|100\\\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\\\\.).*\" [5m])) > 0"
              for    = "0m"
              labels = { severity = "critical", lane = "security" }
              annotations = {
                summary = "PVE sshd login from non-allowlist source IP — possible stolen SSH key"
                runbook = "docs/runbooks/security-incident.md#s1-pve-sshd-auth-success-from-unexpected-ip"
              }
            },
            # S2: any PVE login with the break-glass host's root key (Vault
            # secret/breakglass pve_root_ssh_public_key, stacks/breakglass).
            # Matched by key fingerprint, not source: the Sofia router SNATs
            # tailnet traffic to 192.168.1.1, which S1 allowlists. The daily
            # self-test logs in with a separate key forced to `true`
            # (pve_selftest_ssh_public_key), so every hit here is a real use.
            # Rotating the key means changing the fingerprint here.
            {
              alert  = "PVEsshLoginWithBreakglassHostKey"
              expr   = "sum(count_over_time({job=\"sshd-pve\"} |= \"Accepted publickey\" |= \"SHA256:dqZuwwDu+bbhPHahu0QIy+tRS6PA/xZUf5SHESXIBmA\" [5m])) > 0"
              for    = "0m"
              labels = { severity = "critical", lane = "security" }
              annotations = {
                summary = "Root login on the Proxmox host with the break-glass host's key"
                runbook = "docs/runbooks/breakglass-host.md#alerts"
              }
            },
          ]
        },
        {
          # Matrix (tuwunel) — notify on every new signup. Registration was open
          # when this rule was written and is CLOSED as of 2026-08-15, which makes
          # the rule more valuable rather than less: it is now the canary that
          # tells us if the door reopened. tuwunel logs `... New user "@x:..."
          # registered on this server` only on SUCCESS (the disabled path logs
          # "Rejecting ... registration is disabled"), so this matcher never
          # false-fires on the rejected attempts a closed server now produces.
          # lane=security routes it to the existing #security Slack receiver.
          name = "CrowdSec L7 bouncer"
          rules = [
            {
              # The in-process Traefik bouncer (stacks/traefik
              # crowdsec-bouncer-plugin) runs under Yaegi, where Prometheus
              # counters are not cheaply available, so its decisions are
              # structured log lines and this is where they are alerted on.
              # Liveness lives in alert_rules/infrastructure-health.yaml instead
              # (CrowdSecL7BouncerNotPolling, off LAPI's per-bouncer counter).
              #
              # Fail-open means a LAPI outage is NOT an availability incident —
              # traffic keeps flowing on the last known decision set. It is a
              # staleness incident: nothing new is enforced and an unban does not
              # take effect. 30m before firing, since a single failed poll during
              # a LAPI roll is routine and the next one 30s later recovers.
              alert = "CrowdSecL7BouncerRefreshFailing"
              expr  = "sum(count_over_time({namespace=\"traefik\"} |= \"[crowdsec-bouncer] action=refresh-failed\" [15m])) > 0"
              for   = "30m"
              labels = {
                severity = "warning"
              }
              annotations = {
                summary     = "Traefik CrowdSec bouncer cannot reach LAPI — serving a stale ban set"
                description = <<-EOT
                  The bouncer has been failing to refresh decisions for 30m. It
                  fails OPEN on the last known set, so nothing is being blocked
                  that was not already blocked, and legitimate traffic is
                  unaffected — but a new ban will not be enforced and a DELETED
                  ban will keep blocking. The log line carries the underlying
                  error; a connection refused usually means crowdsec-lapi.
                EOT
              }
            },
            # ---- AppSec check (ADR-0027) -----------------------------------
            # The bouncer asks CrowdSec AppSec about each request before it
            # reaches the backend. Everything below is about regressions that
            # check could cause; the kill switch for all of them is
            # appsecEnabled = false in stacks/traefik/modules/traefik/middleware.tf
            # (a dynamic reload, no Traefik restart).
            {
              # The bouncer stops calling AppSec for 30s when at least half of
              # its last 20 checks failed, and logs only the transition. Each
              # open means requests went uninspected for 30s, and before it
              # opened they waited up to the 200ms timeout.
              alert = "CrowdSecAppsecBreakerOpen"
              expr  = "sum(count_over_time({namespace=\"traefik\"} |= \"[crowdsec-bouncer] action=appsec-breaker state=open\" [10m])) > 0"
              for   = "0m"
              labels = {
                severity = "warning"
              }
              annotations = {
                summary     = "Traefik bouncer's AppSec breaker opened — AppSec checks were failing and requests went uninspected"
                description = <<-EOT
                  At least half of 20 consecutive AppSec checks timed out or
                  errored. Traffic is unaffected (fail-open) apart from the
                  wait before the breaker opened. Check the AppSec pods
                  (`kubectl -n crowdsec get pods -l type=appsec`, their logs;
                  401 to everything means they lost LAPI) and
                  CrowdSecAppsecDown.
                EOT
              }
            },
            {
              # The false-positive signature. appsec-vpatch bans an address once
              # it trips two DISTINCT rules within 60s, after which the ban check
              # answers it and no appsec-block line is written; scanners walk many
              # rules, so they produce a handful of appsec-blocks and then go
              # quiet. A false positive is usually ONE rule matching real traffic
              # over and over, which never bans, so the blocks keep coming on
              # that host. The pre-launch replay (2026-10-02: 407,413 inspected
              # unique requests from 7 days) blocked 20,461, every one a probe or
              # exploit, 933 of them on real services.
              #
              # SUSTAINED, not a total: a scanner fires hundreds of requests in
              # the seconds before its ban reaches the bouncer (one 30s poll).
              # Seen on day one: 383 appsec-blocks from 34.186.103.250 in one
              # burst, banned at 05:05:00. A 15m total with for=15m would fire
              # on that burst; blocks in EVERY 5m window for 20m cannot come
              # from one burst.
              alert = "CrowdSecAppsecBlockSurge"
              expr  = "sum by (host) (count_over_time({namespace=\"traefik\"} |= \"[crowdsec-bouncer] action=appsec-block\" | regexp \"host=(?P<host>[^ ]+)\" [5m])) > 5"
              for   = "20m"
              labels = {
                severity = "warning"
              }
              annotations = {
                summary     = "AppSec has blocked requests on {{ $labels.host }} in every 5-minute window for 20 minutes ({{ $value }} in the last 5m) without the clients getting banned — likely a false positive"
                description = <<-EOT
                  Scanners get banned after two distinct rules, so a steady
                  stream of AppSec blocks on one host usually means a single
                  rule is matching real traffic. The blocked paths are in the
                  `[crowdsec-bouncer] action=appsec-block` lines; the rule name
                  is in the crowdsec-appsec pod logs. To unblock users at once,
                  add the host to appsecSkipHosts in
                  stacks/traefik/modules/traefik/middleware.tf (dynamic reload).
                EOT
              }
            },
            {
              # Overhead is the access log's total time minus backend time, so
              # an AppSec call shows up in it. Measured before the check went
              # in (7d to 2026-10-02): per-pod 10m MEDIAN 4.8ms typical, 8.6ms
              # max. The median, not p99: p99 includes streaming a response to
              # a slow client and reached 39s on ordinary days, while a slow
              # AppSec delays EVERY request and moves the median.
              alert = "TraefikOverheadHigh"
              expr  = "max by (pod) (quantile_over_time(0.5, {namespace=\"traefik\", container=\"traefik\"} |= \"\\\"Overhead\\\"\" | json Overhead | __error__=\"\" | unwrap Overhead [10m]) by (pod)) > 30000000"
              for   = "15m"
              labels = {
                severity = "warning"
              }
              annotations = {
                summary     = "Traefik on {{ $labels.pod }} adds a median {{ $value }} ns of its own time per request (baseline ~5,000,000 ns = 5ms)"
                description = <<-EOT
                  Something inside Traefik is slowing every request. The usual
                  suspect since 2026-10-02 is the bouncer's AppSec call (200ms
                  timeout): check AppSec pod health and CPU, then flip
                  appsecEnabled to false to confirm. Other candidates: the
                  Authentik forward-auth or the anti-AI middlewares.
                EOT
              }
            },
            {
              # One broken plugin disables ALL Traefik plugins on that pod
              # (upstream #13005), which leaves it 404ing every host; this is
              # the log line itself, minutes before TraefikNoRouterMatch404s
              # can accumulate enough 404s to fire.
              alert = "TraefikPluginsDisabled"
              expr  = "sum by (pod) (count_over_time({namespace=\"traefik\"} |= \"Plugins are disabled\" [10m])) > 0"
              for   = "0m"
              labels = {
                severity = "critical"
              }
              annotations = {
                summary     = "{{ $labels.pod }} started with every Traefik plugin disabled — it is 404ing every host routed to it"
                description = <<-EOT
                  A plugin failed to load (Yaegi error, or a remote plugin fetch
                  timing out). The pod's log line just before names the cause.
                  If a vendored plugin just changed, revert it; otherwise
                  `kubectl -n traefik delete pod {{ $labels.pod }}` usually
                  recovers a transient failure. Gate any plugin change with
                  scripts/yaegi-plugin-gate first.
                EOT
              }
            },
          ]
        },
        {
          name = "Matrix"
          rules = [
            {
              alert = "MatrixNewUserRegistered"
              # Carries WHO in the alert itself (2026-08-15) rather than telling
              # the reader to go grep the pod. The full tuwunel line is
              # `New user "@x:host" registered on this server from IP <ip> with
              # device name <dev>`, so mxid/client_ip/device are extracted into
              # labels and land in the Slack text — the client name separates a
              # real client (Element, SchildiChat) from a scripted signup at a
              # glance. Backtick-quoted regex so the literal `"` around the mxid
              # needs no second layer of escaping. Verified against every
              # matching line in Loki's 30-day retention (2026-08-15): all parse,
              # and at ~2 signups/month the per-signup label cardinality is
              # negligible. Non-matching lines would aggregate into one
              # empty-label series, which reads as an unnamed signup rather than
              # silently vanishing.
              expr = "sum by (mxid, client_ip, device) (count_over_time({namespace=\"matrix\",container=\"matrix\"} |= \"registered on this server\" | regexp `New user \"(?P<mxid>[^\"]+)\" registered on this server from IP (?P<client_ip>\\S+) with device name (?P<device>.*)` [10m])) > 0"
              for  = "0m"
              # Raised info -> warning on 2026-08-15 when registration was closed.
              # While signups were open this fired on every routine stranger and
              # info was right; on a closed server a signup should only happen
              # when Viktor deliberately runs `!admin users create-user`, so
              # anything else means allow_registration has regressed.
              labels = { severity = "warning", lane = "security" }
              annotations = {
                summary     = "New Matrix signup: {{ $labels.mxid }} from {{ $labels.client_ip }}"
                description = "Client/device name: \"{{ $labels.device }}\". Registration on matrix.viktorbarzin.me has been CLOSED since 2026-08-15, so this is expected only if you just created the account yourself with `!admin users create-user`. If you did not, check that TUWUNEL_ALLOW_REGISTRATION is still false in stacks/matrix (a regression there reopens the server to strangers), then `!admin users deactivate {{ $labels.mxid }}` in the admin room."
              }
            },
          ]
        },
        {
          # Vaultwarden vault CLI (`homelab vault`) traceability. The audit SPINE
          # is the Vault audit device (reads of secret/data/workstation/claude-users/*
          # are already captured in the vault-tail stream above). These add
          # visibility/anomaly alerts off the per-user CLI op-log
          # (`logger -t homelab-vault[-totp]` → devvm-journal). A true "Vault
          # creds-read with NO matching CLI op-log = direct bypass" alert needs
          # cross-stream correlation the Loki ruler can't express — tracked as a
          # follow-up (small correlation CronJob). lane=security → #security.
          name = "Vaultwarden vault CLI"
          rules = [
            {
              alert  = "VaultwardenTOTPFetched"
              expr   = "sum by (user) (count_over_time({job=\"devvm-journal\", identifier=\"homelab-vault-totp\"} | logfmt [5m])) > 0"
              for    = "0m"
              labels = { severity = "info", lane = "security" }
              annotations = {
                summary     = "Vaultwarden TOTP (2nd factor) fetched via homelab vault by {{ $labels.user }}"
                description = "A TOTP code was retrieved with `homelab vault code`. A stored TOTP co-located with its password collapses that downstream account's 2FA to 1FA under a same-UID compromise — confirm this fetch was expected."
              }
            },
            {
              alert  = "VaultwardenFetchVolumeHigh"
              expr   = "sum by (user) (count_over_time({job=\"devvm-journal\", identifier=\"homelab-vault\"} | logfmt | verb=~\"get|code\" [10m])) > 100"
              for    = "0m"
              labels = { severity = "warning", lane = "security" }
              annotations = {
                summary     = "Unusually high homelab vault fetch volume (>100/10m) for {{ $labels.user }}"
                description = "A burst of credential fetches for one user — possible runaway loop or exfiltration. Cross-check the op-log parent process and the Vault audit stream (namespace=vault,container=audit-tail) for reads of secret/data/workstation/claude-users/{{ $labels.user }}."
              }
            },
          ]
        },
        {
          # Mail delivery failures (added 2026-08-21). Calibre-Web's "Send to
          # Kindle" had been failing since the 2025-11-30 migration to
          # calibre-web-automated, and nothing watched postfix's refusals, so it
          # stayed invisible until someone noticed the books never arrived.
          # Background on the credential itself: the init_container comment in
          # stacks/ebooks/main.tf.
          #
          # Thresholds are measured, not guessed — checked against the full 30d
          # Loki retention on 2026-08-21: the in-cluster reject filter matched 13
          # lines in 30 days (all of them that one incident), and status=bounced
          # and status=deferred each matched zero. So >0 really is the noise
          # floor here. Rejecting inbound spam is constant and wanted, which is
          # why none of these rules look at rejects in general.
          #
          # That gap is now closed. When this group shipped, 192.168.1.127
          # (helo=pve.local) was being refused ~100-200x/24h and a rule for it
          # would have fired continuously, so the class was left out. The cause
          # turned out to be in-cluster reverse DNS rather than a missing record
          # (fixed 2026-08-22), and InternalHostCannotSendMail below now covers
          # it against a zero floor.
          #
          # Route: Loki ruler -> Alertmanager -> #alerts.
          name = "Mail delivery"
          rules = [
            {
              # One of our own services was refused relay. Postfix resolves
              # in-cluster clients to *.svc.cluster.local, and an internet
              # sender cannot forge that into the client position, so this
              # separates "a service of ours cannot send mail" from ordinary
              # spam rejection. The usual cause is credentials: mynetworks is
              # deliberately empty, so SASL AUTH is the only relay path, and a
              # service that fails to authenticate lands here.
              alert  = "ClusterServiceCannotRelayMail"
              expr   = "sum(count_over_time({namespace=\"mailserver\"} |= \"NOQUEUE: reject\" |~ `svc\\.cluster\\.local\\[` [15m])) > 0"
              for    = "5m"
              labels = { severity = "warning", subsystem = "mail" }
              annotations = {
                summary     = "An in-cluster service is being refused mail relay"
                description = "A pod tried to send mail through the mailserver and was refused. Find the sender and the reason with: homelab logs query '{namespace=\"mailserver\"} |= \"NOQUEUE: reject\" |~ `svc.cluster.local[`' --since 1h — the line carries from=, to= and the helo, and the helo is the pod IP. A reject line with no sasl_username= means the client never authenticated, which is what happens when its stored password is unusable; check the sending service's SMTP credential against the secret it reads."
              }
            },
            {
              # A host of ours failed SASL AUTH. The constant background of
              # failed logins comes from public IPs guessing usernames; scoping
              # to private client IPs leaves only our own senders, where a
              # failure means a real credential problem (rotated secret, stale
              # copy) that is about to turn into undelivered mail.
              alert  = "InternalMailAuthFailure"
              expr   = "sum(count_over_time({namespace=\"mailserver\"} |~ `SASL (LOGIN|PLAIN) authentication failed` |~ `\\[(10\\.|192\\.168\\.)` [15m])) > 0"
              for    = "5m"
              labels = { severity = "warning", subsystem = "mail" }
              annotations = {
                summary     = "A host on the internal network is failing SMTP authentication"
                description = "SASL AUTH is failing for a client on 10.x or 192.168.x — our own network, not an internet password-guesser. The sasl_username= on the log line names the account. Most likely its password was rotated in Vault while a consumer still holds the old copy. Check the failing service's secret and, for Calibre-Web specifically, that the seed-smtp-password init container ran clean."
              }
            },
            {
              # Permanent delivery failure after we accepted the message.
              # Outbound mail leaves via the Brevo smarthost, so a rejection by
              # the far end (Amazon refusing a Send-to-Kindle address that is no
              # longer approved, for instance) comes back as a bounce rather
              # than an SMTP error the sending app can see.
              alert  = "OutboundMailBounced"
              expr   = "sum(count_over_time({namespace=\"mailserver\"} |= \"status=bounced\" [1h])) > 0"
              for    = "0m"
              labels = { severity = "warning", subsystem = "mail" }
              annotations = {
                summary     = "Mail we accepted has bounced"
                description = "Postfix logged status=bounced, so a message was accepted from a sender and then permanently rejected downstream — the sending application already reported success. Read the reason with: homelab logs query '{namespace=\"mailserver\"} |= \"status=bounced\"' --since 2h. For Send-to-Kindle, a bounce from Amazon usually means the From address is not on that Kindle's approved-sender list, or the @kindle.com address has changed."
              }
            },
            {
              # Sustained queue deferrals. A lone deferral is normal (remote
              # greylisting) and clears itself, so this waits for a handful
              # rather than firing on the first one.
              alert  = "OutboundMailDeferred"
              expr   = "sum(count_over_time({namespace=\"mailserver\"} |= \"status=deferred\" [1h])) > 5"
              for    = "15m"
              labels = { severity = "warning", subsystem = "mail" }
              annotations = {
                summary     = "Mail is piling up deferred in the queue (>5/1h)"
                description = "More than five deferrals in an hour, against a 30d baseline of zero — mail is sitting in the queue rather than being delivered. Check the queue and the reason: kubectl -n mailserver exec deploy/mailserver -- postqueue -p, then homelab logs query '{namespace=\"mailserver\"} |= \"status=deferred\"' --since 2h. Common causes are the Brevo smarthost refusing or throttling us, and DNS resolution failing for the destination."
              }
            },
            {
              # A host on our own network refused relay for a reason other than
              # authentication. In practice that means reverse DNS, since
              # smtpd_sender_restrictions ends in reject_unknown_client_hostname:
              # a client whose PTR is missing, or does not forward-confirm, is
              # turned away with 450 4.7.25 and its mail is retried until the
              # sending host gives up.
              #
              # Left out when this group shipped on 2026-08-21 because the
              # Proxmox host was tripping it 100-217x/24h and the rule would
              # have fired continuously. That was fixed on 2026-08-22 (CoreDNS
              # gained a 1.168.192.in-addr.arpa block so pods can resolve LAN
              # reverse DNS at all), and the floor is now zero, so >0 means
              # something real.
              #
              # for=15m on purpose: a CoreDNS or Technitium blip makes reverse
              # DNS fail for a few seconds and the sending host simply retries,
              # so a shorter window would page for something that heals itself.
              # Fifteen minutes of a host unable to send mail is still caught
              # long before a person would notice.
              alert  = "InternalHostCannotSendMail"
              expr   = "sum(count_over_time({namespace=\"mailserver\"} |= \"cannot find your hostname\" |~ `\\[(10\\.|192\\.168\\.)` [15m])) > 0"
              for    = "15m"
              labels = { severity = "warning", subsystem = "mail" }
              annotations = {
                summary     = "An internal host is being refused mail relay — reverse DNS is failing"
                description = "A host on 10.x or 192.168.x is getting 450 4.7.25 'cannot find your hostname', so its mail is not being accepted and will sit in its queue until it gives up. Find the host: homelab logs query '{namespace=\"mailserver\"} |= \"cannot find your hostname\"' --since 1h. Then check reverse DNS the way postfix does, from inside a pod: dig -x <ip> must return a name, and that name must resolve back to the same address. If the PTR resolves against Technitium (dig -x <ip> @10.96.0.53) but not through CoreDNS, the zone is missing a block in stacks/technitium/modules/technitium/main.tf — that was the 2026-08-22 fault, which had been silently discarding the nightly Proxmox backup report for a month."
              }
            },
          ]
        },
        {
          # Terminal-lobby transport health (added 2026-08-28). ttyd logs one
          # `WS   /ws - <ip>, clients: N` line per SUCCESSFUL WebSocket upgrade,
          # so counting that line counts terminals that actually attached — not
          # page loads, not TCP connections. devvm's journal already ships it;
          # no exporter and no code needed.
          #
          # Why this exists: terminal mode did not connect from any touch device
          # between 25 and 28 Aug 2026 (a temporal-dead-zone ReferenceError in
          # term.html rejected the whole page IIFE before `/token` and
          # `new WebSocket(...)` ever ran, so a phone loaded the lobby and never
          # attached while a desktop was unaffected). The collapse was plainly
          # visible in this exact stream the whole time and nothing was watching,
          # which is what cost three days — the same shape as the Vault
          # audit-volume incident the same week. Fixed by terminal-lobby 89b0ed7.
          # Runbook: docs/runbooks/terminal-lobby-upgrades.md.
          name = "Terminal Lobby"
          rules = [
            {
              # Threshold measured against the real incident, not guessed
              # (verified 2026-08-28 by evaluating this expr at each day's
              # 23:59Z): 22 Aug 227, 23 Aug 259 — healthy; 24 Aug 73, 25 Aug 57
              # — degrading; 26 Aug 1, 27 Aug 11 — dead. `< 50` fires on the two
              # dead days, stays quiet on the healthy baseline, and leaves ~4x
              # headroom for a genuinely quiet day.
              #
              # RE-MEASURED 2026-12-10 -> `< 5`. The August baseline no longer
              # holds: since the per-user T3 hosts went live (2026-11-01) most
              # work moved off the ttyd terminal, and attaches fell with it.
              # Same expr at 13:00Z each day: 11-26 Oct 178-585 (Oct mean
              # ~230); November 16-274, mean ~75; 1-10 Dec 28-186, mean ~74.
              # Lowest healthy day in the 60 days Loki keeps: 10 (29 Nov),
              # then 16, 20, 24. `< 50` held on 13 healthy days in that time and
              # fired on 2026-12-10 (45, ttyd up, every upgrade matched by a
              # started process, zero TLDIAG boot exceptions in 72h). `< 5`
              # still fires on a total outage (0) and on 26 Aug (1), and leaves
              # 2x headroom under the quietest healthy day. The cost: 27 Aug
              # (11) would not fire, and a day nobody opens a terminal (a
              # holiday) can, at warning severity.
              #
              # 24h window, NOT an hourly rate: terminals are driven by a person,
              # so an hourly threshold false-fires every night. A 24h window
              # spans a full usage cycle.
              #
              # Known limit — this catches DEAD, not DEGRADED. 25 Aug sat at 57
              # and would not have fired, because desktop was still connecting
              # normally; only when touch was effectively the only traffic left
              # did the total collapse. Catching it on 26 Aug is still two days
              # earlier than it was actually found. A baseline-ratio rule would
              # also catch the partial regression, but needs a recording rule
              # plus a trailing comparison — worth revisiting if a partial
              # regression recurs, not worth the machinery today.
              #
              # severity=warning deliberately, per the severity hygiene settled
              # this week (QBittorrentDisconnected critical -> warning):
              # `critical` is for things that are down for everyone right now. A
              # transport regression is serious and slow-burning, not a 3am page.
              # Warnings still post to #alerts.
              #
              # `or vector(0)` is LOAD-BEARING, not defensive padding. A bare
              # `sum(count_over_time(...))` returns NO SERIES when nothing
              # matches, so `< 50` yields an empty result and the alert stays
              # SILENT on a total outage — it would have fired on 26 Aug (1) and
              # 27 Aug (11) but said nothing at 0, the worst case. Verified live
              # 2026-08-28 against a filter matching no lines: bare expr empty,
              # `or vector(0)` returns 0 and fires. It also covers the journal
              # shipping stopping entirely (nonexistent unit → 0, verified the
              # same way), which reads as "terminals are dead" — correct enough
              # at warning severity, since both need someone to look.
              alert  = "TerminalUpgradesCollapsed"
              expr   = "(sum(count_over_time({job=\"devvm-journal\", unit=\"ttyd.service\"} |= \"WS   /ws\" [24h])) or vector(0)) < 5"
              for    = "2h"
              labels = { severity = "warning" }
              annotations = {
                summary     = "Terminal upgrades have collapsed ({{ $value }} in 24h, baseline ~75)"
                description = <<-EOT
                  Almost nobody's terminal is attaching. ttyd logs one line per
                  successful WebSocket upgrade and that count has fallen to
                  {{ $value }} over 24h, against a ~75/day healthy baseline (quietest
                  healthy day 10, Nov-Dec 2026).
                  Check ttyd FIRST, because the two branches need different fixes
                  and the interesting one looks like nothing is wrong:
                  `systemctl status ttyd` on the devvm. If ttyd is DOWN it is an
                  ordinary service problem. If ttyd is UP and healthy — which it
                  was throughout the 25-28 Aug outage — the page is failing before
                  it ever opens a socket, so look at the frontend's own boot
                  telemetry rather than the backend. The runbook carries both
                  branches and the exact queries.
                EOT
                runbook     = "docs/runbooks/terminal-lobby-upgrades.md"
              }
            },
          ]
        },
        {
          # agent-api, Terminal Lobby's machine-facing interface, and the one
          # alert its trace needs. Design:
          # docs/plans/2026-09-14-muse-agent-broker-design.md.
          #
          # agent-api serves an external agent (Muse first) over the Headscale
          # tailnet and drives real Claude Code sessions on this box. It has no
          # human approval gate, by decision, and the worker runs as wizard
          # with that account's full access. The trace is the compensating
          # control: one JSON object per line in /var/log/agent-api/trace.jsonl
          # holding the caller's verbatim request and the run it produced,
          # shipped to Loki as {job="agent-api-trace"} by the file job in
          # scripts/devvm-alloy.alloy and bounded on disk by
          # /etc/logrotate.d/agent-api, both declared in playbooks/devvm.yml.
          #
          # A trace that has quietly stopped recording leaves that decision
          # with nothing behind it, and nothing else would say so: the file is
          # written by the service itself, the shipper reports a missing file as
          # no lines rather than an error, and a service answering /health
          # happily writes nothing at all.
          name = "agent-api"
          rules = [
            {
              # TWO clauses, and both earn their place.
              #
              # LEFT: the silence test. `or vector(0)` is load-bearing, the
              # same way it is on TerminalUpgradesCollapsed above. A bare
              # `sum(count_over_time(...))` returns NO SERIES when nothing
              # matches, `< 1` over an empty result is empty, and the rule then
              # says nothing at exactly zero, which is the whole case it
              # exists to catch. Verified live 2026-09-16 against this very
              # selector, which matches nothing today:
              #   sum(count_over_time({job="agent-api-trace"}[1h])) < 1
              #     -> no series
              #   (sum(count_over_time({job="agent-api-trace"}[1h]))
              #      or vector(0)) < 1
              #     -> {} 0
              #
              # RIGHT: the enabled gate, TWO clauses, and the pair is what
              # keeps this rule quiet until there is something to watch.
              # agent-api is step 3 of the design and this is step 5, so the
              # stream does not exist yet; ungated the rule would fire the day
              # it deployed and keep firing until the service shipped.
              #
              # A SINGLE `[28d] > 0` GATE DOES NOT WORK, and this is the second
              # attempt. That form arms on ONE trace line ever written, so the
              # design's own step 4 ("verify by driving a real task end to end
              # and reading the trace back") arms it on day D; if the caller is
              # not yet in regular use, the left clause goes true at D+7 and
              # the rule then stands at warning until D+28. Twenty-one days of
              # a standing alert whose own description says "no action" is the
              # noise the gate was added to prevent, moved 7 days later.
              #
              # Two PRIOR-WEEK clauses instead. A single burst occupies exactly
              # one 7-day window at any evaluation time, so it can never
              # satisfy both `offset 7d` and `offset 14d` — a one-off smoke
              # test cannot arm this. What does arm it is traffic in each of
              # the two weeks before the silent one, i.e. the service was in
              # use and stopped, which is the thing worth a Slack message.
              #
              # MEASURED, not reasoned about (2026-09-16, live Loki, against
              # {job="devvm-journal",unit="session-12689.scope"} — a real login
              # session whose every line falls in the single hour 2026-08-30
              # 18:00Z, so a genuine one-off burst). Evaluated at D+8d, D+10d,
              # D+12d, D+14d and D+16d the committed `[28d]` form FIRED at all
              # five; this form was silent at all five. Paired with gates on a
              # stream that does have traffic it still returns {} 0 and fires,
              # so the regression case is unaffected.
              #
              # THE TRADE, stated: this will not report the very first lapse of
              # a service used for less than two weeks. That is deliberate —
              # for a caller with no track record, silence and idleness are not
              # distinguishable, and the rule should not guess.
              #
              # NO `or vector(0)` ON THE RIGHT, deliberately. It is a `> 0`
              # comparison, so an empty result already means "no activity" and
              # the guard would only make it evaluate 0 > 0, false, changing
              # nothing while inviting the next reader to think the gate can
              # detect silence. Same reasoning the tv rule below spells
              # out at length.
              #
              # WINDOWS. 7 days for the silence test, not 24 hours. The caller
              # is one program driven by a person plus its own cron, so quiet
              # days are ordinary and a 24h window would post on every one of
              # them; TerminalUpgradesCollapsed reaches for 24h for the same
              # reason one notch in, because its traffic is every terminal on
              # the box rather than a single caller. A full week of literally
              # zero calls is either broken or unused, and the description says
              # how to tell those apart. The gate reaches back 21 days in total
              # (a 7-day window at offset 14d), inside Loki's 30-day retention
              # with room to spare.
              #
              # Verified live 2026-09-16, all four against real Loki:
              #   gate closed (today)        -> no series, silent
              #   gate open, traffic present -> returns the 7d count
              #   gate open, trace at zero   -> returns {} 0, fires
              #   one-off burst, D+8..D+16d  -> no series at every step
              # The third was simulated by pairing this rule's left clause with
              # gates on a stream that does have traffic, since agent-api has
              # never written a line; the fourth used the real single-hour
              # session scope named above.
              #
              # KNOWN LIMIT, stated rather than papered over: this cannot tell
              # a broken trace from an unused one. Nothing in the file can —
              # only a heartbeat agent-api does not write could, and adding one
              # is a change to that service, not to this rule. The 7-day window
              # is chosen so the ambiguous case is rare; the description asks
              # the reader to settle it in one command.
              #
              # severity=warning, per the severity hygiene the Terminal Lobby
              # group records: critical is for something down for everyone
              # right now. This is slow-burning and needs someone to look, not
              # a 3am page. `for: 2h` over a 7-day window only guards against a
              # transient Loki read, which is all it needs to do.
              alert  = "AgentApiTraceSilent"
              expr   = "((sum(count_over_time({job=\"agent-api-trace\"}[7d])) or vector(0)) < 1) and (sum(count_over_time({job=\"agent-api-trace\"}[7d] offset 7d)) > 0) and (sum(count_over_time({job=\"agent-api-trace\"}[7d] offset 14d)) > 0)"
              for    = "2h"
              labels = { severity = "warning" }
              annotations = {
                summary     = "agent-api has traced nothing for 7 days ({{ $value }} lines) while it was in use last month"
                description = <<-EOT
                  agent-api wrote trace lines within the last 28 days and none
                  in the last 7, so either nobody has called it or the trace has
                  stopped recording. Settle which in one command, from any
                  session:
                  homelab logs query '{job="agent-api-trace"}' --since 28d
                  Then on the devvm, in this order, because each step rules out
                  the one below it:
                  systemctl status agent-api  (the service itself)
                  ls -l /var/log/agent-api/trace.jsonl  (is it being appended
                  to, and is it owned by the account agent-api runs as)
                  systemctl status alloy  (the shipper; a missing file is
                  silence, not an error)
                  Do NOT expect the alloy journal to explain a bad line.
                  Every json and timestamp stage failure is logged at
                  level=debug and scripts/devvm-alloy.alloy runs at level
                  warn, so the journal is clean whatever the shipper
                  made of the line. A mis-parsed ts shows up in Loki instead,
                  as an entry whose Loki timestamp is far from its own ts
                  field:
                  homelab logs query '{job="agent-api-trace"} | json' --since 1h
                  To see the shipper's own view, raise the logging level to
                  debug in that file and restart the unit.
                  If the file is growing and Loki has nothing, the shipper is
                  the problem. Alloy dead altogether stops the journal too,
                  so DevvmJournalSilent fires beside this; this alert on its
                  own points at the file job specifically. If the file is not
                  growing and the service is up, the caller has simply been
                  idle — no action, and this clears on its own once a call
                  lands or 28 quiet days pass.
                  Trace and its place in the design:
                  docs/plans/2026-09-14-muse-agent-broker-design.md.
                EOT
              }
            },
            {
              # Delegations (2026-10-02, phase 5 of
              # docs/plans/2026-10-02-muse-homelab-integration-design.md). A
              # delegation whose WhatsApp send failed closes as undelivered,
              # and Viktor asked for that to be visible rather than silent:
              # the usual cause is WhatsApp Web logged out in the shared
              # browser, which stops every later delegation too.
              #
              # One post per delegation on the event lane: drop_id is the
              # delegation id, so Alertmanager groups each on its own, posts it
              # once and never sends RESOLVED. The 10m window only has to
              # outlast a ruler evaluation; the line leaves it afterwards and
              # cannot post again.
              #
              # The rule keys on `event`, which agent-api writes only when it
              # accepted the change: the creator moved a pending delegation to
              # undelivered (a 200). A refused request (400, 403 not the
              # creator, 404 no such id, 409 already closed) carries the URL's
              # delegation_id and the caller's request body, but no event and
              # no top-level reason, so it cannot post here. Until the fix on
              # 2026-10-02 this rule matched the route verb plus a non-empty
              # id, and the remote muse token posted its own text to #alerts
              # with a 404 against an id that does not exist. http_status="200"
              # is a second guard on the same fact. The keep-set in
              # scripts/devvm-alloy.alloy ships event, http_status, the id
              # and the accepted reason; scripts/agent_api_trace_observability_test.py
              # runs these filters over what Alloy ships.
              #
              # Parses against live Loki (homelab logs query, 2026-10-02); a
              # broken copy of it returns a 400 parse error.
              alert  = "AgentApiDelegationUndelivered"
              expr   = "sum by (drop_id, reason) (count_over_time({job=\"agent-api-trace\"} | json | event=\"delegation.undelivered\" | http_status=\"200\" | delegation_id!=\"\" | label_format drop_id=`{{.delegation_id}}` [10m])) > 0"
              for    = "0s"
              labels = { severity = "warning", subsystem = "agent-api", lane = "event" }
              annotations = {
                summary = "Delegation {{ $labels.drop_id }} undelivered: {{ $labels.reason }}. Runbook: docs/runbooks/delegations.md"
              }
            },
          ]
        },
        {
          # tv. Until 2026-09-11 no Loki rule matched this namespace at
          # all, which is why a ladder build failing was one of four real
          # failures in two days that produced no Slack message.
          name = "tv"
          rules = [
            {
              # A replay's HLS ladder is what makes the whole caching story
              # work: four rungs of 6-second chunks, each chunk its own edge
              # cache entry, so the Nth viewer costs nothing. Without a ladder
              # the only thing to serve is the 9 GB mp4, which is 18x over
              # Cloudflare's 512 MB cacheable-object cap and so comes off the
              # 32.0 Mbit/s home uplink once per viewer.
              #
              # The build is triggered automatically when a conversion
              # finishes, and that automatic path has never run on a real
              # arrival — five ladders are expected to build on their own over
              # the coming race weekend. Nothing watches it today.
              #
              # One log line covers both trigger paths. `_finish_ladder_inner`
              # (tv/f1/replays/library.py:809) is the single completion path
              # for every build, manual or automatic, and it logs
              #   [library] ladder failed for <info_hash>: <ffmpeg stderr>
              # then `shutil.rmtree`s the half-written directory, so a failure
              # leaves no partial ladder behind and the fix is to build again.
              #
              # BACKTESTED rather than reasoned about, 2026-09-11 against Loki
              # over the 30-day retention. Exactly two lines match, and they are
              # the two real failures:
              #   2026-08-24 04:31:39Z  ...: ffmpeg failed
              #   2026-08-29 04:21:07Z  ...: [hls @ 0x56de89e3e200] Failed to op…
              # Evaluated as an instant query at each of those timestamps the
              # expression returns 1, and at 2026-08-24 03:00Z, 2026-08-24
              # 05:00Z and 2026-09-11 12:00Z it returns no series at all.
              #
              # NO `or vector(0)` HERE, AND THAT IS DELIBERATE — please do not
              # add one. The guard is load-bearing on an ABSENCE rule such as
              # TerminalUpgradesCollapsed above, where the comparison is `< N`:
              # a bare sum returns NO SERIES when nothing matches, `< N` over an
              # empty result yields an empty result, and the alert then stays
              # silent exactly when the outage is total, which is the worst
              # case. This rule has the opposite polarity. It is PRESENCE
              # detection: `> 0` over an empty result is also empty, and empty
              # here means "no ladder has failed", which is the correct silent
              # state. `or vector(0)` would make it evaluate 0 > 0, false, and
              # change nothing — cost without benefit, and it would invite the
              # next reader to think this rule can detect silence. It cannot,
              # and it is not trying to: a ladder that never STARTS is a
              # different alert nobody has written yet.
              #
              # 15m window with `for: 0m` because this fires per EVENT. The line
              # is logged once per failed build, so the window has to outlive
              # the scrape rather than the failure, and 15 minutes is long
              # enough that one failure reads as one alert instead of flapping.
              # severity=warning, not critical: a missing ladder degrades a
              # replay to the mp4 path, which still plays. It needs someone to
              # look, not to wake up.
              alert  = "F1LadderBuildFailed"
              expr   = "sum(count_over_time({namespace=\"tv\"} |= \"[library] ladder failed\" [15m])) > 0"
              for    = "0m"
              labels = { severity = "warning" }
              annotations = {
                summary     = "A tv replay ladder build failed ({{ $value }} in 15m)"
                description = <<-EOT
                  ffmpeg could not build the HLS ladder for a replay, so that
                  session can only be served as the whole mp4 — one full 7-9 GB
                  origin pull per viewer, because the mp4 is far over
                  Cloudflare's 512 MB cacheable-object limit and is deliberately
                  cache-bypassed.
                  The failing directory is deleted on failure, so there is no
                  partial ladder to clean up and re-triggering the build is
                  safe. Get the ffmpeg stderr first, it is on the same log line:
                  homelab logs query '{namespace="tv"} |= "[library] ladder failed"' --since 24h
                  Two known shapes from the 30 days to 2026-09-11: a bare
                  "ffmpeg failed" (non-zero exit with no usable stderr) and an
                  "[hls @ …] Failed to open" write error. Check free space on
                  /data before rebuilding — admission for a conversion is
                  checked against 1.05x the source size while the ladder that
                  follows writes about 2.45x, and the ladder itself checks
                  nothing.
                EOT
              }
            },
          ]
        },
        {
          # Immich share-link analytics (recording rules → Prometheus
          # remote-write, 2026-07-06). Continuous per-slug counters that
          # OUTLIVE Loki's log retention (26w since 2026-11-09; Prometheus keeps 26w): a shared
          # album link lives up to a year, so ad-hoc log sweeps can't answer
          # "total visits" after week 4. Query totals with e.g.
          # sum_over_time(immich:share_link_opens:count1m{slug="x"}[90d]).
          # CARDINALITY / INJECTION GUARDS — all four are load-bearing:
          # (1) slug extraction is ANCHORED to the JSON key `"RequestPath":"`,
          #     because the line also carries attacker-controlled User-Agent and
          #     Referer values — an unanchored regexp would let any client mint
          #     arbitrary slug label values via a crafted header (Prometheus
          #     cardinality bomb). This anchor is STRONGER than the CLF byte
          #     position it replaced (2026-09-01, when the access log became
          #     JSON): Traefik escapes `"` as `\"` inside every string value, so
          #     the literal sequence `"RequestPath":"` cannot appear inside a
          #     header value at all, and `[^"]*` can never cross out of one
          #     field into another. Verified on traefik:v3.7.1 by sending
          #     `User-Agent: x","RequestPath":"/s/EVILSLUG",...` — the log line
          #     carries it as `x\",\"RequestPath\":\"/s/EVILSLUG` and neither
          #     rule matches it.
          # (2) status 2xx/304 required — Immich 404s unknown /s/<slug> and 401s
          #     API calls with a bad ?slug=, so junk-slug probes don't mint
          #     series. Read from the DownstreamStatus field, not a position.
          # (3) the slug charset regex bounds label values.
          # (4) `container="traefik"` keeps the nginx auth-proxy and
          #     bot-block-proxy streams — still CLF, same namespace — out of the
          #     scan entirely. `|= "immich-immich"` (main immich router token;
          #     kiosk immich-frame routers don't match) is only a scan
          #     prefilter — false positives are dropped by the anchors.
          # NOTE ON `\\u0026`: Traefik's JSON encoder HTML-escapes `&` inside
          # values, so a query string reaches Loki as `?size=preview\u0026slug=`.
          # The requests rule must accept both separators; matching a bare `&`
          # alone silently returns zero. Found by capturing a real line rather
          # than reasoning about it.
          # Complemented by the daily share-link-geo CronJob
          # (share_link_analytics.tf) for unique-IP + per-country gauges
          # (exact distincts need IP-level data that doesn't belong in
          # Prometheus labels).
          name     = "Immich Share Link Analytics"
          interval = "1m"
          rules = [
            {
              # Page opens: successful GET/HEAD of the share page /s/<slug>.
              record = "immich:share_link_opens:count1m"
              expr   = "sum by (slug) (count_over_time({namespace=\"traefik\", container=\"traefik\"} |= \"immich-immich\" |~ `\"RequestMethod\":\"(GET|HEAD)\"` |~ `\"RequestPath\":\"/s/` | regexp `\"RequestPath\":\"/s/(?P<slug>[A-Za-z0-9][A-Za-z0-9_-]{0,63})[?/\"]` | slug != \"\" | json status=\"DownstreamStatus\" | status =~ \"2..|304\" [1m]))"
              labels = { source = "loki-ruler" }
            },
            {
              # Browsing volume: successful API/asset requests carrying
              # ?slug=<slug> in the request path (thumbnails, originals, video).
              record = "immich:share_link_requests:count1m"
              expr   = "sum by (slug) (count_over_time({namespace=\"traefik\", container=\"traefik\"} |= \"immich-immich\" |= \"slug=\" | regexp `\"RequestPath\":\"[^\"]*(?:[?&]|\\\\u0026)slug=(?P<slug>[A-Za-z0-9][A-Za-z0-9_-]{0,63})` | slug != \"\" | json status=\"DownstreamStatus\" | status =~ \"2..|304\" [1m]))"
              labels = { source = "loki-ruler" }
            },
          ]
        },
        {
          # `homelab usage top` (cli/cmd_usage.go) reads these from Prometheus.
          # Read from Loki, a 30-day count took 14-16 s cold (2026-12-30): each
          # user and verb pair is its own stream, so 30 days is ~15,000 small
          # chunks, and the CLI gave up at 20 s. Prometheus answers in ~30 ms.
          # The ruler evaluates at aligned timestamps and each run counts the
          # 5 minutes before it, so the windows tile and sum_over_time over
          # count5m gives the same total as count_over_time in Loki.
          # covered_seconds is the 5m window each run covered, so
          # sum_over_time of it says how much of a window has counts: the CLI
          # uses it to say when the window starts before the rule did, or a
          # ruler outage left a gap. Keep vector(300) equal to the interval.
          name     = "homelab CLI usage"
          interval = "5m"
          rules = [
            {
              record = "homelab:usage_invocations:count5m"
              expr   = "sum by (user, verb) (count_over_time({job=\"homelab-usage\"}[5m]))"
              labels = { source = "loki-ruler" }
            },
            {
              record = "homelab:usage_rule:covered_seconds"
              expr   = "vector(300)"
              labels = { source = "loki-ruler" }
            },
          ]
        },
        {
          # Date Night (Forgejo viktor/datenight): the pod runs the Sunday
          # history refresh and scout run itself (src/server/jobs.server.ts)
          # and logs "<job> failed" at ERROR from logger datenight.jobs. A
          # failed scout leaves Monday's shortlist on last week's ideas.
          name = "Date Night"
          rules = [
            {
              alert  = "DateNightJobFailed"
              expr   = "sum(count_over_time({namespace=\"datenight\"} |= `\"logger.name\":\"datenight.jobs\"` |= `\"severity_text\":\"ERROR\"` [1h])) > 0"
              for    = "0m"
              labels = { severity = "warning" }
              annotations = {
                summary     = "A Date Night background job failed"
                description = "The scout run or the history refresh logged an error in the last hour. Read it with homelab logs query '{namespace=\"datenight\"} |= \"datenight.jobs\"' --since 2h, fix the cause, then press Scout now or Refresh history on https://datenight.viktorbarzin.me."
              }
            },
          ]
        },
        {
          # The London projector (Anker Nebula Mars 3 Air). Its kernel logs both
          # fans every ~100 s, and stacks/projector-logcat ships its logcat here.
          # Found 2026-12-08: after some power-ons the CPU fan reads 0 rpm while
          # asked for 1,900-3,800 rpm. The case air then climbs 37 -> 49 C, the
          # LEDs 52 -> 76 C, the light-engine fan maxes out at 6,840 rpm, the
          # projector shows "optical temperature too high" and shuts down
          # (2026-12-06 18:05, 2026-12-07 22:15, 2026-12-08 19:09 UTC). The driver
          # sends the same PWM start in good and bad starts, so it is the fan.
          # tv repo docs/design/device-facts.md, "Heat and the fans".
          #
          # Replayed 2026-12-06..08: the stall line appears only in those three
          # episodes; about 20 normal starts and 10 sleep/wake cycles never read
          # 0. These rules need the bridge to resume rather than replay its
          # buffer (logcat.sh, OVERLAP_S): before that, a reconnect re-sent old
          # lines with a new Loki time and the stall rule fired on 2026-12-08
          # 21:55 with no stall.
          name = "London projector"
          rules = [
            {
              alert  = "ProjectorCpuFanStalled"
              expr   = "sum(count_over_time({namespace=\"projector-logcat\"} |~ `cpufan: temp=.*cur speed=0\\(target=[1-9]` [5m])) > 0"
              for    = "0m"
              labels = { severity = "warning" }
              annotations = {
                summary     = "The London projector's CPU fan is not spinning"
                description = "Its kernel logged the CPU fan at 0 rpm while asked to spin. On the three past stalls it showed 'optical temperature too high' and shut down about 5 minutes later. Turn it off and let it cool, then clean the fan intake. Lines: {namespace=\"projector-logcat\"} |~ \"cpufan: temp=|dlpfan: temp=\"."
              }
            },
            {
              alert  = "ProjectorOpticalOverTemperature"
              expr   = "sum(count_over_time({namespace=\"projector-logcat\"} |= `check_temperature_and_warning: HIGH_TEMPERATURE` [5m])) > 0"
              for    = "0m"
              labels = { severity = "critical" }
              annotations = {
                summary     = "The London projector's light engine is over temperature"
                description = "Its DLP fan driver logged HIGH_TEMPERATURE. The projector shows 'optical temperature too high' and shuts itself down soon after. Check ProjectorCpuFanStalled and the readings: {namespace=\"projector-logcat\"} |~ \"AMB_TEMP=|HIGH_TEMPERATURE\"."
              }
            },
          ]
        },
        {
          # The phone controls of every neko browser (proxy and chrome-service,
          # modules/kubernetes/neko_web/files/touchpad.js) hook into neko's
          # stock web client by its test ids.
          # Renovate's neko 3.1.4 -> 3.2.0 bump (24 Dec 2026) replaced that
          # client, the hooks found nothing, and phones fell back to neko's
          # stock touch input for a day with no signal. The page now reports
          # "no-player" through the browser pod's input-helper log when it
          # has not found the player 30 s after loading on a touch device.
          # The player renders before the connection, so a slow or failed
          # connection does not trip this. It fires only when someone opens
          # a browser on a phone or tablet.
          name = "neko browser phone controls"
          rules = [
            {
              alert  = "ProxyPhoneControlsDetached"
              expr   = "sum by (namespace) (count_over_time({namespace=~\"proxy|chrome-service\", container=\"input-helper\"} |= `\"ev\":\"no-player\"` [1h])) > 0"
              for    = "0m"
              labels = { severity = "warning" }
              annotations = {
                summary     = "A neko browser's phone controls did not attach to neko's page ({{ $labels.namespace }})"
                description = "A phone opened a neko browser in {{ $labels.namespace }} and touchpad.js found no [data-testid=player] textarea, so taps move the remote pointer to the finger again. Usually a neko image upgrade changed its web client. Compare the client source of the running image (local.neko_image in stacks/proxy/main.tf or stacks/chrome-service/main.tf) with the hooks in modules/kubernetes/neko_web/files/touchpad.js (attach, owns, wheel) and touchpad.css, port them, apply both stacks and restart the browsers. Events: {namespace=\"{{ $labels.namespace }}\", container=\"input-helper\"} |= \"kind\\\":\\\"client\"."
              }
            },
          ]
        }
      ]
    })
  }
}

resource "kubernetes_config_map" "grafana_loki_datasource" {
  metadata {
    name      = "grafana-loki-datasource"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
    labels = {
      grafana_datasource = "1"
    }
  }
  data = {
    "loki-datasource.yaml" = yamlencode({
      apiVersion = 1
      datasources = [{
        name = "Loki"
        type = "loki"
        # The uid Grafana derived from the name; dashboards refer to it, so
        # it is fixed here rather than left to a database.
        uid       = "P8E80F9AEF21F6940"
        access    = "proxy"
        url       = "http://loki.monitoring.svc.cluster.local:3100"
        isDefault = false
      }]
    })
  }
}
