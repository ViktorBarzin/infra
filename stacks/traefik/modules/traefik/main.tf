variable "tier" { type = string }
variable "restart_group" {
  type = object({ group = string, class = string, gpu_class = string, hub = bool, ns_labels = map(string), ns_annotations = map(string) })
}
variable "tls_secret_name" {}
variable "kube_config_path" { type = string }
resource "kubernetes_namespace" "traefik" {
  metadata {
    name = "traefik"
    labels = merge({
      "app.kubernetes.io/name"     = "traefik"
      "app.kubernetes.io/instance" = "traefik"
      tier                         = var.tier
    }, var.restart_group.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# What each local plugin ships into Traefik: go.mod, .traefik.yml and every
# .go file except tests, read from the plugin's directory. Built from the
# directory so a new source file cannot be left out: on 2026-11-23 a file
# missing from a hand-written list stopped the crowdsec plugin from loading,
# which disabled every plugin and took all websecure hosts down for 12 minutes.
# scripts/yaegi-plugin-gate loads the whole directory, so it now checks
# exactly what ships.
locals {
  plugin_source = {
    for dir in ["sablier-plugin", "analytics-inject-plugin", "real-ip-plugin", "crowdsec-bouncer-plugin", "api-token-plugin", "error-page-plugin"] :
    dir => merge(
      {
        "go.mod"       = file("${path.module}/${dir}/go.mod")
        ".traefik.yml" = file("${path.module}/${dir}/.traefik.yml")
      },
      {
        for f in fileset("${path.module}/${dir}", "*.go") :
        f => file("${path.module}/${dir}/${f}") if !endswith(f, "_test.go")
      },
    )
  }
}

# The live error-page Middleware (spec 009), read every plan. stacks/cloudflared
# owns it (error_page_middleware.tf), and the websecure entrypoint below names
# it for every router. No Terraform or CI ordering makes cloudflared apply
# before this stack: on a push that touches both, CI applies traefik with the
# platform stacks and cloudflared after the app stacks. The precondition on
# helm_release.traefik reads this, so a traefik apply that would name a
# missing Middleware fails at plan instead of breaking every websecure router.
# The failed stack stays pending, and the next pipeline applies it once
# cloudflared has created the Middleware.
# Spec 009 rollout switch: true puts the error-page plugin on the websecure
# entrypoint. Flip it only after stacks/cloudflared has created the Middleware;
# the precondition on helm_release.traefik checks that whenever this is true.
locals {
  error_page_on_entrypoint = true
}

data "kubernetes_resources" "error_page_middleware" {
  api_version    = "traefik.io/v1alpha1"
  kind           = "Middleware"
  namespace      = "traefik"
  field_selector = "metadata.name=error-page"
}

resource "helm_release" "traefik" {
  namespace        = kubernetes_namespace.traefik.metadata[0].name
  create_namespace = false
  name             = "traefik"
  repository       = "oci://ghcr.io/traefik/helm"
  chart            = "traefik"
  # Pinned so a refreshed helm repo index never upgrades the chart implicitly.
  # Bump deliberately, with a values migration and a re-vendor of crds/.
  # 41.7.0 (app v3.7.14) since 2026-10-09, for CVE-2026-88879 (affected range
  # 3.0.0-3.7.11). That bump moved logs.access to accessLog (41.0.0 changed the
  # logs syntax) and added aliasHeadersStrategy on websecure. 41.7.1 since
  # 2026-10-10: same app and templates, it only adds Traefik Hub version
  # support (Hub is not enabled here). 42.0.0 since 2026-10-17: same app
  # v3.7.14; its breaking changes (Kubernetes >= 1.30, Hub Secret RBAC, Hub
  # transparency-log witnesses) do not touch this install, and the rendered
  # manifest differs only in the helm.sh/chart label. No image.tag pin: the
  # chart default image is the version.
  version         = "43.4.0"
  atomic          = true
  cleanup_on_fail = true
  timeout         = 600
  # Keep at most 10 release records. With no cap this release had 58 records
  # of about 860 KiB each (50 MB) by 2026-12-26, the largest share of the
  # cluster's 173 MB of Secrets. Every controller that lists all Secrets
  # (sealed-secrets) pays for them in memory. Helm prunes on the next upgrade.
  # See docs/agents/monitoring.md, helm-unstick.
  max_history = 10

  values = [yamlencode({
    priorityClassName = var.restart_group.class
    deployment = {
      replicas                      = 3
      terminationGracePeriodSeconds = 60
      lifecycle = {
        preStop = {
          exec = {
            command = ["/bin/sh", "-c", "sleep 15"]
          }
        }
      }
      podAnnotations = {
        # Traefik reads localPlugins ONLY at startup, and a source change only
        # rewrites the plugin ConfigMap, so without this a plugin edit sat
        # unloaded until some unrelated restart picked it up, on whichever pod
        # restarted first. Hashing the shipped sources rolls the Deployment
        # (maxUnavailable 0, maxSurge 1) as part of the apply that changes them.
        # Tests are not shipped, so they do not count.
        "checksum/local-plugins" = sha1(join(",", [
          for f in sort(fileset(path.module, "*-plugin/**")) : filesha1("${path.module}/${f}")
          if !endswith(f, "_test.go")
        ]))
      }
      # QUIC socket telemetry. Traefik terminates HTTP/3 on ONE shared UDP
      # socket per pod, and when that socket's receive buffer overflows the
      # kernel drops packets, quic-go loses ACKs, and large downloads truncate
      # while still reporting HTTP 200 — the 2026-08-29 grey-photo incident
      # (see playbooks/k8s-node-tuning.yml for the buffer fix itself).
      #
      # WHY A SIDECAR AND NOT THE EXISTING node-exporter DAEMONSET: the counter
      # that moves is Udp RcvbufErrors in the POD's network namespace. The
      # DaemonSet runs hostNetwork=true, so it reads the HOST namespace, which
      # sat at 0 for the entire incident while the Traefik pod's own counter was
      # at 449. It is structurally blind to this and no amount of scraping it
      # would help. Containers in a pod share a network namespace, so a sidecar
      # reading its own /proc/net/snmp sees exactly the right counters.
      #
      # DO NOT REMOVE as "duplicate node-exporter" — it is not duplicate, it is
      # a different namespace. Alert: TraefikQUICSocketDropping.
      additionalContainers = [{
        name  = "quic-socket-metrics"
        image = "quay.io/prometheus/node-exporter:v1.13.1"
        args = [
          # netstat is the only collector we want; the defaults would export
          # filesystem/cpu/etc for a namespace where they are meaningless.
          # Its default field allowlist already includes Udp_(InDatagrams|
          # OutDatagrams|NoPorts|RcvbufErrors|SndbufErrors), so no override.
          "--collector.disable-defaults",
          "--collector.netstat",
          "--web.listen-address=:9101",
        ]
        ports = [{
          name          = "quicmetrics"
          containerPort = 9101
        }]
        securityContext = {
          runAsNonRoot             = true
          runAsUser                = 65534
          allowPrivilegeEscalation = false
          readOnlyRootFilesystem   = true
          capabilities             = { drop = ["ALL"] }
        }
        # No CPU limit: the strip-cpu-limits Kyverno policy removes them anyway.
        resources = {
          requests = { cpu = "5m", memory = "16Mi" }
          limits   = { memory = "64Mi" }
        }
      }]
    }

    updateStrategy = {
      type = "RollingUpdate"
      rollingUpdate = {
        maxUnavailable = 0
        maxSurge       = 1
      }
    }

    # Probes tolerate stalls on the shared Proxmox HDD sdc (docs/architecture/
    # storage.md, "Why etcd Stays on the Shared HDD": clients are made tolerant
    # instead of moving disks). Traefik restarted 28 times on 14 days in the
    # 90 days to 2026-12-11; 11 of those days had etcd WAL fsync p99 peaks of
    # 1.9-8.2 s (10-07 and 11-11 did not, 09-18 has no data). The restarts of
    # 12-05 15:44, 12-06 00:24, 12-06 16:54 and 12-11 00:04 each sat inside a
    # 5-minute window at the 8.192 s ceiling or at 1.9 s (12-11: nightly
    # backup chains). The chart default liveness
    # (2 s timeout x 3) killed a pod that was only waiting on disk, and the
    # cold start under the same stall then printed nothing for 77 s and was
    # killed again (exit 137, 12-11 00:07). Restarting cannot help a pod that
    # waits on IO; it adds image and binary reads to the same disk.
    # Readiness stays at the chart default (failureThreshold 1): a stalled pod
    # leaves the Service within ~10 s and the other replicas serve.
    # Liveness now needs 2 min of failed /ping before a kill, and startupProbe
    # gives a cold start up to 5 min. TraefikRestarting still fires on crashes,
    # OOM kills and a hang that outlasts the stall.
    livenessProbe = {
      failureThreshold    = 12
      initialDelaySeconds = 2
      periodSeconds       = 10
      successThreshold    = 1
      timeoutSeconds      = 5
    }
    startupProbe = {
      httpGet          = { path = "/ping", port = 8080, scheme = "HTTP" }
      failureThreshold = 60
      periodSeconds    = 5
      timeoutSeconds   = 5
    }

    ingressClass = {
      enabled        = true
      isDefaultClass = true
    }

    providers = {
      kubernetesIngress = {
        enabled                   = true
        allowExternalNameServices = true
        publishedService          = { enabled = true }
      }
      kubernetesCRD = {
        enabled                   = true
        allowExternalNameServices = true
        allowCrossNamespace       = true
      }
    }

    # Enable dashboard API (accessible on port 8080 internally)
    api = {
      insecure = false
    }

    # Entrypoints
    ports = {
      web = {
        port        = 8000
        exposedPort = 80
        protocol    = "TCP"
        http = {
          redirections = {
            entryPoint = {
              to     = "websecure"
              scheme = "https"
            }
          }
        }
        proxyProtocol = {
          trustedIPs = ["10.0.20.1"]
        }
      }
      websecure = {
        port        = 8443
        exposedPort = 443
        protocol    = "TCP"
        # NUMERIC on purpose, and it is load-bearing. Left unset, the chart
        # points both Services' 443 entries at the port NAME `websecure`
        # (svc/traefik) and `websecure-http3` (svc/traefik-udp), and a named
        # targetPort only resolves if a container declares that name. The UDP
        # name never can: `websecure`/8443/TCP and `websecure-http3`/8443/UDP
        # collide on `containerPort`, the strategic-merge key for
        # Container.ports, exactly as the two Service entries collided on
        # `port`. So helm renders the UDP container port, cannot patch it in,
        # and svc/traefik-udp ends up with endpoint addresses but `ports: null`,
        # which is HTTP/3 silently dead. Measured live 2026-09-11.
        #
        # A numeric targetPort needs no container port at all, so both Services
        # resolve regardless of that collision. This is what the single Service
        # was already doing for the UDP entry before the split, which is why
        # HTTP/3 worked then.
        targetPort = 8443
        http = {
          tls = {
            enabled = true
          }
          # Entrypoint middlewares are PREPENDED to every router on websecure, so
          # this covers all ~195 Ingresses, the 10 IngressRoutes and the catchall
          # — including the hand-rolled ingresses that never go through
          # ingress_factory. That reach is the point: doing it per-ingress via the
          # factory would fan a modules/ change out over 33 platform + ~95 app
          # stacks applied serially, and lock-contended stacks are SKIPPED rather
          # than failed, which would leave some ingresses on the old chain.
          #
          # crowdsec comes first so a banned client is rejected before any
          # compression work. It only gates HTTP on this entrypoint: the
          # api/dashboard/ping routers live on the `traefik` entrypoint (:8080),
          # the two IngressRouteTCPs have their own entrypoints, and there is no
          # ACME/HTTP-01 path through Traefik at all (no certResolver anywhere —
          # certs come from the renew-tls Woodpecker cron).
          #
          # ORDERING: never leave a router referencing a Middleware that does not
          # exist. The `crowdsec` Middleware (middleware.tf) is created before
          # this reference is added, and `entryPoints` is STATIC config — changing
          # it is a helm upgrade plus a 3-replica roll, not an annotation edit, so
          # a rollback here costs minutes rather than seconds.
          middlewares = concat([
            # First, so every answer carries X-Homelab-Origin, crowdsec's and
            # Traefik's own 502-504 included; the outage Worker treats a
            # 502-504 without it as an unreachable cluster (middleware.tf
            # origin-stamp, spec 004 serve.edge-5xx-unreachable). The
            # Middleware was created by an earlier apply.
            "traefik-origin-stamp@kubernetescrd",
            "traefik-crowdsec@kubernetescrd",
            # Drops client-sent X-Authentik-* (and X-Auth-Fallback) before any
            # router, so only forward auth can set them (2026-11-12 audit,
            # middleware.tf strip-client-identity). Created by an earlier apply.
            "traefik-strip-client-identity@kubernetescrd",
            ], local.error_page_on_entrypoint ? [
            # Spec 009: swaps a 500-504, and the network-block 403, for the
            # shared Error page on browser page loads (error-page-plugin/).
            # After crowdsec, so a CrowdSec ban (403) never reaches it and is
            # never swapped. Before compress, so compress sits inside it: the
            # plugin drops the app's body and its Content-Encoding and writes
            # its page uncompressed (a few KB), and analytics-inject never
            # edits that page. The Middleware lives in stacks/cloudflared
            # (error_page_middleware.tf, with the site list) and must exist
            # before this reference is applied, or every websecure router
            # breaks; the precondition on this helm_release enforces that.
            "traefik-error-page@kubernetescrd",
            ] : [], [
            "traefik-compress@kubernetescrd",
            # After compress: compress reads the browser's Accept-Encoding on
            # the way in, then analytics-inject drops it for HTML pages it may
            # change, and compress compresses the changed page on the way out
            # (analytics-inject-plugin/README.md). Host filters live on the
            # Middleware (middleware.tf). The Middleware was created by an
            # earlier apply; it must exist before this reference does.
            "traefik-analytics-inject@kubernetescrd",
          ])
          # CVE-2026-88879: a header whose name aliases another one (X_Foo vs
          # X-Foo) could slip past header-based checks. delete drops any request
          # header whose name holds a character other than a letter, digit or
          # dash; hyphenated names are untouched. The fixed versions default to
          # keep, which leaves the bypass open, so this must stay set. Static
          # config: v3.7.11 and older reject the key outright.
          aliasHeadersStrategy = "delete"
        }
        # DO NOT set enabled = false to "turn off QUIC". It takes the whole
        # site down, and the reason is not obvious from this file.
        #
        # websecure/TCP:443 and websecure-http3/UDP:443 share a port NUMBER, and
        # Kubernetes uses `port` as the strategic-merge key for
        # Service.spec.ports. Two entries on 443 collide on that key, so a patch
        # that removes the UDP entry removes the TCP one with it. Measured
        # 2026-08-31: helm rendered websecure/TCP:443 correctly in the very
        # revision that took every ingress down (`helm get manifest --revision
        # 72` lists it), the live Service lost it anyway, and websecure's
        # nodePort moved 31049 -> 30703, showing the entry was deleted and
        # recreated rather than patched. Traefik stayed healthy on :8443 the
        # whole time with nothing mapping 443 to it.
        #
        # The same collision means helm cannot heal the drift afterwards: with
        # the port identical in the old and new manifests there is no diff to
        # patch, so the missing entry was restored by hand with an additive JSON
        # patch (`kubectl patch --type=json`), which bypasses merge keys.
        #
        # THIS IS NOW ALERTED. TraefikPathDown (critical, for 2m, group
        # "Traefik Ingress" in the monitoring stack) probes the LB IP on 443,
        # which is what a lost 443 mapping breaks. It exists because the
        # drift is silent from every other angle: Traefik's pods stay Ready so TraefikDown cannot
        # fire, and the websecure entrypoint's request rate does not drop
        # either, since in-cluster clients reach the ClusterIP directly. A
        # backtest over the 7 days to 2026-09-03 found THREE occurrences, each
        # within ~2 min of a helm revision here (rev 72 -> 3 min, rev 75 -> 169
        # min unnoticed, rev 76 -> 1 min because someone was watching). Treat
        # any apply of this stack as capable of taking all ingress down, and
        # check the mapping afterwards:
        #   kubectl get svc -n traefik traefik -o json | jq '.spec.ports'
        #
        # FIXED 2026-09-11, after a 4th occurrence: `service.single = false`
        # below moves websecure-http3/UDP:443 into its own svc/traefik-udp, so
        # nothing shares port 443 with websecure/TCP:443 and the merge key has
        # nothing to collide on. The history above is kept because it explains
        # why the split exists and what to look for if 443 ever goes missing
        # again. The check command is still the right first thing to run after
        # an apply here.
        #
        # To disable HTTP/3 for real, do it at the Cloudflare edge for proxied
        # hosts (stacks/cloudflared), and for origin-direct hosts strip the
        # alt-svc response header with a middleware rather than touching this
        # entrypoint. Verify any change here by rendering the Service first:
        #   helm template traefik traefik/traefik --version 42.0.0 -f <values>
        # and confirm websecure/TCP:443 is still in the output.
        http3 = {
          enabled        = true
          advertisedPort = 443
        }
        # Accept PROXY-v2 ONLY from the pfSense HAProxy IPv6 bridge (10.0.20.1)
        # so IPv6 clients (forwarded [2001:470:6e:43d::2] -> here) get their real
        # IP for CrowdSec. Real IPv4 clients arrive with their own source IP
        # (ETP=Local, not 10.0.20.1) and are unaffected.
        proxyProtocol = {
          trustedIPs = ["10.0.20.1"]
        }
      }
      whisper-tcp = {
        port        = 10300
        exposedPort = 10300
        protocol    = "TCP"
        expose      = { default = true }
      }
      piper-tcp = {
        port        = 10200
        exposedPort = 10200
        protocol    = "TCP"
        expose      = { default = true }
      }
    }

    service = {
      # No service.type: the chart never read it (LoadBalancer comes from the
      # chart default service.spec.type), and chart 42.3.1 rejects the key.
      # single = false puts the UDP entrypoint in its OWN Service, which is the
      # fix for the 443 merge-key drift documented at the websecure http3 block
      # above. With a single Service, websecure/TCP:443 and
      # websecure-http3/UDP:443 collide on `port`, the strategic-merge key for
      # Service.spec.ports, so any patch touching one could delete the other and
      # take every ingress down. It happened four times between 2026-08-31 and
      # 2026-09-10. Splitting removes the collision rather than repairing it:
      # svc/traefik is then the only holder of 443/TCP and has nothing to
      # collide with. The chart ships this for exactly this reason and cites
      # kubernetes/kubernetes#47249 for the underlying limitation.
      #
      # Names: the TCP Service KEEPS the name `traefik`, so cloudflared's
      # traefik.traefik.svc target and the ClusterIP that woodpecker dials are
      # both unaffected. The UDP half arrives as the new svc/traefik-udp.
      single = false
      annotations = {
        # Dedicated IP + ETP=Local so direct-app clients keep their real source
        # IP (CrowdSec) and QUIC handshakes pin to one pod. Proxied apps are
        # unaffected — cloudflared targets the in-cluster Traefik Service
        # (traefik.traefik.svc), not this LB IP, so the LB IP can move freely.
        # IPv6 ::203 added for cluster dual-stack (2026-11-03,
        # docs/plans/2026-11-02-cluster-dual-stack.md phase 6): IPv6 clients
        # reach Traefik natively through the HE tunnel, HTTP/3 included.
        "metallb.io/loadBalancerIPs" = "10.0.20.203,2001:470:5a7f:20::203"
        # Both Services share 10.0.20.203. MetalLB allows this when the sharing
        # key matches and the services either use ETP=Cluster or select the same
        # pods. We keep ETP=Local and qualify on the second clause: the chart
        # gives both Services an identical selector. MetalLB's own worked
        # example is DNS on TCP 53 and UDP 53, the same shape as 443 here.
        # Checked before landing: the default L2Advertisement selects by
        # ipAddressPools only, and serviceSelectors would have blocked
        # announcement of a shared IP.
        "metallb.io/allow-shared-ip" = "traefik-443"
      }
      # The chart has no ipFamilyPolicy key, so it goes through the spec
      # passthrough, which both Services (TCP and UDP) receive. Changing the
      # policy in place keeps the ports and ClusterIP.
      spec = {
        externalTrafficPolicy = "Local"
        ipFamilyPolicy        = "RequireDualStack"
      }
    }

    # Plugins
    experimental = {
      # Scale-to-zero wake middleware (ADR-0022). Vendored as a LOCAL plugin —
      # source pinned in-repo at ./sablier-plugin/ (upstream tag v1.3.0,
      # sablierapp/sablier-traefik-plugin; ~13KB, zero deps) — so Traefik
      # startup never depends on plugins.traefik.io (traefik#13005 class) and
      # a chart bump can never silently change the plugin. Upgrading the
      # plugin = deliberately re-vendoring these files + re-verifying against
      # the running Traefik version. The chart builds the ConfigMap and mounts
      # it at /plugins-local (inlinePlugin). Consumed by per-ingress
      # Middleware CRs emitted by ingress_factory's `sablier` variable
      # (plugin key `sablier` in Middleware.spec.plugin.sablier).
      # NOTE: one BROKEN plugin disables ALL plugins at startup (Traefik logs
      # "Plugins are disabled because an error has occurred.") including every
      # other entry in this map — after any change here verify plugin load in
      # the logs AND that paperless-mcp still gates. Since 2026-09-21 there is
      # no remote plugin left, so that failure can no longer be caused by
      # something outside this repo; see api-token-middleware below.
      # `go build` + `go test` do NOT catch that class: a plugin can compile and
      # pass its tests while Yaegi rejects it at import. BEFORE applying a change
      # to any plugin below, run `scripts/yaegi-plugin-gate` (it loads the
      # vendored files under the same yaegi version this Traefik embeds — see its
      # README for the invocations and for the variadic-struct-field panic that
      # motivated it).
      localPlugins = {
        sablier = {
          moduleName = "github.com/sablierapp/sablier-traefik-plugin"
          mountPath  = "/plugins-local/src/github.com/sablierapp/sablier-traefik-plugin"
          type       = "inlinePlugin"
          source     = local.plugin_source["sablier-plugin"]
        }
        # Rewrites X-Real-Ip to the true client for Cloudflare-tunneled
        # traffic (Cf-Connecting-Ip / first public XFF entry / else leave the
        # existing X-Real-Ip untouched). Vendored as a LOCAL plugin, same
        # rationale as sablier above. NOT YET ATTACHED to any route/Middleware
        # — this only registers it with Traefik; a later task wires it in.
        # Adds the Rybbit script for the `hosted` Analytics site to HTML pages
        # of the third-party apps we host (ADR-0041,
        # analytics-inject-plugin/README.md). Wired as the Middleware
        # `analytics-inject` (middleware.tf); attached to the websecure
        # entrypoint after compress, with its own host filters. The same
        # plugin in identify mode is the Middleware `analytics-identify`,
        # used only by the /_t/id.js route (stacks/rybbit/ingest_path.tf).
        analytics-inject = {
          moduleName = "github.com/viktorbarzin/analytics-inject-plugin"
          mountPath  = "/plugins-local/src/github.com/viktorbarzin/analytics-inject-plugin"
          type       = "inlinePlugin"
          source     = local.plugin_source["analytics-inject-plugin"]
        }
        # Spec 009 Error pages (error-page-plugin/README.md). Wired as the
        # Middleware `error-page`, owned by stacks/cloudflared
        # (error_page_middleware.tf) because the site list lives there;
        # attached to the websecure entrypoint between strip-client-identity
        # and compress.
        error-page = {
          moduleName = "github.com/viktorbarzin/error-page-plugin"
          mountPath  = "/plugins-local/src/github.com/viktorbarzin/error-page-plugin"
          type       = "inlinePlugin"
          source     = local.plugin_source["error-page-plugin"]
        }
        realip = {
          moduleName = "github.com/viktorbarzin/real-ip-plugin"
          mountPath  = "/plugins-local/src/github.com/viktorbarzin/real-ip-plugin"
          type       = "inlinePlugin"
          source     = local.plugin_source["real-ip-plugin"]
        }
        # CrowdSec ban enforcement, in-process. Vendored as a LOCAL plugin, same
        # rationale as sablier and realip above.
        #
        # This is where CrowdSec bans are enforced for public web traffic.
        # `cloudflare_proxied_names = []` means every HTTP host rides the
        # zone-wide wildcard and is proxied, so proxied traffic arrives from the
        # in-cluster cloudflared pod and the nftables bouncer sees 10.10.x.x
        # rather than the client. Enforcement previously lived at the Cloudflare
        # edge for that reason, until the Lists API turned out to hold a hard 72h
        # floor between successful writes (the edge list disagreed with LAPI for
        # 107 of 216 observed hours). In-process, a decision lands within one
        # poll interval, and the plugin can trust the real TCP peer the way
        # realip does — a ForwardAuth backend cannot, since its peer is always a
        # Traefik pod and Traefik's forwardedheaders does not manage
        # Cf-Connecting-Ip.
        #
        # Consumed by the `crowdsec` Middleware CR in middleware.tf (plugin key
        # `crowdsec` in Middleware.spec.plugin.crowdsec), attached to the
        # websecure entrypoint so it covers every router on it.
        crowdsec = {
          moduleName = "github.com/viktorbarzin/crowdsec-bouncer-plugin"
          mountPath  = "/plugins-local/src/github.com/viktorbarzin/crowdsec-bouncer-plugin"
          type       = "inlinePlugin"
          source     = local.plugin_source["crowdsec-bouncer-plugin"]
        }
        # Static-token bearer/header auth for gateways with no app-layer
        # auth (paperless-mcp; repowise's MCP gate used it until that endpoint was
        # removed on 2026-10-02). Plugin key
        # `api-token-middleware` is the inner key in
        # `Middleware.spec.plugin.<key>` on consuming Middleware CRDs and MUST
        # keep that name: paperless-mcp/bearer-auth references it.
        #
        # VENDORED LOCALLY on 2026-09-21, and that is the whole point of this
        # change. It was the last REMOTE plugin, fetched from
        # plugins.traefik.io on every pod start, and Traefik disables EVERY
        # plugin when any one of them fails to load. A fetch timeout therefore
        # took the local crowdsec, realip and sablier plugins down with it,
        # which made traefik-crowdsec@kubernetescrd -- a websecure ENTRYPOINT
        # middleware, so every router references it -- unresolvable, which
        # invalidated every router on the entrypoint, which left that pod with
        # an empty routing table answering a bare 404 for every host on the
        # estate. Twice in three days: 2026-09-19T01:17:44Z and
        # 2026-09-21T02:30:24Z, the second for ~4h and ~2,700 requests, one
        # replica in three each time, while /ping kept the pod Ready and in
        # the Service endpoints.
        #
        # The download-plugins initContainer that used to guard this is GONE
        # because it never worked. It staged the archive under
        # /plugins-storage/archives/ and exited 0 having verified 1,424,602
        # bytes, and Traefik then cleaned that directory and fetched from
        # plugins.traefik.io anyway. Measured on the failed pod: its archives/
        # was empty, while a healthy pod's state.json was pretty-printed by
        # Traefik rather than written by the initContainer's compact printf.
        # Pre-seeding that path does not work. Vendoring does, which is what
        # the three plugins below have always done.
        #
        # Source pinned in-repo at ./api-token-plugin/ from upstream tag
        # v0.1.4, copied byte-for-byte out of a running pod's unpacked plugin
        # source (plugin.go 15673 B, go.mod 67 B, .traefik.yml 654 B; the
        # 1.4 MB release zip is images and docs). Stdlib only, no require
        # block. Upgrading = deliberately re-vendoring these files and
        # re-running scripts/yaegi-plugin-gate.
        api-token-middleware = {
          moduleName = "github.com/Aetherinox/traefik-api-token-middleware"
          mountPath  = "/plugins-local/src/github.com/Aetherinox/traefik-api-token-middleware"
          type       = "inlinePlugin"
          source     = local.plugin_source["api-token-plugin"]
        }
      }
    }

    # Prometheus metrics
    metrics = {
      prometheus = {
        entryPoint           = "metrics"
        addEntryPointsLabels = true
        addServicesLabels    = true
        addRoutersLabels     = true
        buckets              = "0.01,0.05,0.1,0.2,0.5,1.0,2.0,5.0,10.0,30.0"
      }
    }

    # Access logs, JSON since 2026-09-01. Headers default to DROP; the six
    # named below are kept.
    #
    # Sec-Fetch-Dest / Sec-Fetch-Mode (added 2026-10-31) let the Immich
    # download-truncation detector tell a photo-viewer image load (dest
    # "image") from a real download. Both hit the same URL through the same
    # service worker, and the viewer cancels its loads by design when a person
    # swipes on or closes it, which the detector was counting as partial
    # files. Browsers set these headers; scripts usually do not, so a missing
    # value is treated as a download.
    #
    # WHY JSON AND NOT CLF: CLF has fixed positions for Referer and User-Agent
    # and nowhere to put anything else, so the authenticated principal — which
    # forward-auth already puts on the request and every backend already sees —
    # could not be logged at all. It is now a field. That is the recording half
    # of docs/plans/2026-09-01-service-identity-and-request-attribution-design.md
    # (step 5b); without it "which user made this request" is unanswerable for
    # the ~90 forward-auth routers.
    #
    # X-Authentik-Username is stamped by the Authentik forward-auth middleware
    # and cannot be set by a client (middleware.tf strips and replaces every
    # X-authentik-* header). Verified against traefik:v3.7.1 on 2026-09-01: a
    # header injected by forward-auth DOES reach the access log, because the
    # accesslog handler holds the same http.Header map the middleware mutates.
    #
    # X-Auth-Fallback is logged here but will be EMPTY until the header is added
    # to authResponseHeaders in middleware.tf (design step 1). The nginx auth
    # fallback stamps it when the Authentik outpost 5xxs, but forward-auth only
    # copies headers on that list, so today it never reaches the request. The
    # field is declared now so the format does not have to change again.
    #
    # MEASURED COST (2026-09-01, 8,876 real access-log lines over five 10-minute
    # windows): 402 bytes/line CLF -> 1,266 bytes/line JSON, a 3.15x raw growth.
    # gzip'd, which is how Loki stores it, the growth is only 1.58x — JSON's
    # repeated key names compress from 7.9x to 15.8x. At the measured 23.0 MB/h
    # of access log that is 0.55 GB/day -> 1.7 GB/day raw, and roughly
    # 70 MB/day -> 110 MB/day on disk.
    #
    # HEADER NAME CASING DOES NOT MATTER HERE, output casing is always
    # canonical: the fields.headers.names lookup is case-insensitive, and the
    # emitted keys are request_X-Authentik-Username / request_X-Auth-Fallback
    # whatever case is written below (verified 2026-09-01).
    #
    # CONSUMERS — anything parsing these lines was ported in the same commit:
    #   - CrowdSec: no change needed. crowdsecurity/traefik-logs already has a
    #     JSON node alongside its CLF grok, verified with `cscli explain` on the
    #     live agent: parser green, all five http-* scenarios still fire, and
    #     evt.Parsed.status stringifies so the local http-403/429-abuse
    #     overrides ('403' string compare) keep matching.
    #     ONE BEHAVIOUR DIFFERENCE between the two parser paths, measured and
    #     currently harmless: the CLF grok takes the first token of ClientHost
    #     as the client IP, while the JSON node takes Split(ClientHost,',')[-1],
    #     the RIGHTMOST entry. ClientHost is the whole X-Forwarded-For header
    #     when one is present, so a multi-entry XFF would make the two disagree
    #     about which address gets banned. Zero of 11,953 real access-log lines
    #     sampled on 2026-09-01 carried a comma there — Cloudflare and the
    #     pfSense HAProxy path both send a single entry — so source_ip is the
    #     real client either way (spot-checked: `cscli explain` on a JSON line
    #     resolved evt.Meta.source_ip correctly). If a multi-entry XFF ever
    #     appears, the JSON path picks the nearest proxy rather than the client:
    #     safer against spoofing, wrong for attribution. Watch for it if an
    #     upstream proxy is ever chained in front of Cloudflare.
    #   - Immich share-link recording rules + share-link-geo CronJob
    #     (stacks/monitoring) and the download-truncation CronJob
    #     (stacks/immich): re-anchored from CLF byte positions to the JSON key
    #     names.
    # The old CLF quote-escaping trade-off is GONE: the CrowdSec grok that
    # %%{NOTDQUOTE} could not span is no longer on the JSON path, so a
    # quote-bearing User-Agent no longer makes a line unparsed.
    #
    # Anything consuming these lines still must NOT trust UA/Referer content.
    # JSON makes that easier, not harder — a header value cannot contain a bare
    # `"`, so an extraction anchored to a `"FieldName":"` prefix cannot be
    # reached from a header value. See the guards in stacks/monitoring/loki.tf.
    # Chart 41.0.0 renamed logs.access to the top-level accessLog key, matching
    # upstream's static config. The rendered --accesslog.* flags are unchanged.
    accessLog = {
      enabled = true
      format  = "json"
      fields = {
        headers = {
          names = {
            "User-Agent"           = "keep"
            "Referer"              = "keep"
            "X-Authentik-Username" = "keep"
            "X-Auth-Fallback"      = "keep"
            # Response-only, set by the auth-proxy @fallback_auth (none|sent);
            # CrowdSec tells outage 401s from password guesses with it.
            "X-Auth-Fallback-Credentials" = "keep"
            "Sec-Fetch-Dest"              = "keep"
            "Sec-Fetch-Mode"              = "keep"
          }
        }
      }
    }

    additionalArguments = [
      "--global.checknewversion=false",
      "--global.sendanonymoususage=false",
      # Skip TLS verification for self-signed backend certs (proxmox, idrac, etc.)
      "--serversTransport.insecureSkipVerify=true",
      # Increase timeouts for services like Immich
      "--serversTransport.forwardingTimeouts.dialTimeout=60s",
      "--serversTransport.forwardingTimeouts.responseHeaderTimeout=30s",
      "--serversTransport.forwardingTimeouts.idleConnTimeout=90s",
      # Increase backend connection pool (default maxIdleConnsPerHost=2 is too low)
      "--serversTransport.maxIdleConnsPerHost=100",
      # Entrypoint transport timeouts. NOTE: Traefik respondingTimeouts are HARD caps on
      # total request/response duration (unlike nginx proxy_*_timeout, which reset per read).
      # A finite writeTimeout therefore caps total *download* time regardless of progress —
      # a prior writeTimeout=60s silently truncated large downloads at 60s (HTTP/2 reset).
      #   writeTimeout=0  -> unlimited download size/duration (Traefik's own default; Immich's
      #                      reverse-proxy guidance assumes it — it never sets writeTimeout).
      #   readTimeout=3600s -> one upload may take up to 1h. NOT 0: an unbounded request read
      #                      is the slow-loris vector (hence Traefik's 60s default). Immich has
      #                      no resumable upload, so the window must exceed real upload times.
      "--entryPoints.websecure.transport.respondingTimeouts.readTimeout=3600s",
      "--entryPoints.websecure.transport.respondingTimeouts.writeTimeout=0s",
      "--entryPoints.websecure.transport.respondingTimeouts.idleTimeout=600s",
      # Use forwarded headers from trusted proxies
      "--entryPoints.websecure.forwardedHeaders.insecure=false",
      "--entryPoints.web.forwardedHeaders.insecure=false",
      # fd62:f088:7d06::/48 = the cluster ULA (pods and Services, dual-stack since 2026-11-03).
      "--entryPoints.websecure.forwardedHeaders.trustedIPs=173.245.48.0/20,103.21.244.0/22,103.22.200.0/22,103.31.4.0/22,141.101.64.0/18,108.162.192.0/18,190.93.240.0/20,188.114.96.0/20,197.234.240.0/22,198.41.128.0/17,162.158.0.0/15,104.16.0.0/13,104.24.0.0/14,172.64.0.0/13,131.0.72.0/22,10.0.0.0/8,192.168.0.0/16,fd62:f088:7d06::/48",
      "--entryPoints.web.forwardedHeaders.trustedIPs=173.245.48.0/20,103.21.244.0/22,103.22.200.0/22,103.31.4.0/22,141.101.64.0/18,108.162.192.0/18,190.93.240.0/20,188.114.96.0/20,197.234.240.0/22,198.41.128.0/17,162.158.0.0/15,104.16.0.0/13,104.24.0.0/14,172.64.0.0/13,131.0.72.0/22,10.0.0.0/8,192.168.0.0/16,fd62:f088:7d06::/48",
    ]

    resources = {
      requests = {
        cpu    = "100m"
        memory = "768Mi"
      }
      limits = {
        # Raised 1536Mi -> 2560Mi on 2026-09-06: it was OOM-killed again on
        # 2026-09-05 at the 1536Mi ceiling. The cgroup high-water mark reads
        # exactly 1536 MiB, so it reached the cap; a [30d:1h] sample says only
        # 433 MiB, which is why the sampled figure must not be used to size
        # this. 5-minute resolution over 7d catches 1,389 MiB. The namespace
        # LimitRange allows 8Gi. Request stays 768Mi (Burstable on purpose,
        # see below).
        # Raised 768Mi -> 1536Mi during a live incident on 2026-09-02: all three
        # pods were OOMKilled repeatedly (exit 137) and ALL ingress flapped.
        # Trigger was a crawler swarm on forgejo's expensive commit/src/blame
        # pages — hundreds of distinct IPv6 clients with real browser
        # user-agents, ~5s per request, most ending 499. forgejo alone was 3.8
        # of 8.2 cluster req/s and it OOMKilled forgejo too. Traefik sat at
        # 681Mi of 768Mi between restarts, i.e. permanently at the ceiling.
        #
        # The request deliberately stays at 768Mi (so this is now Burstable, not
        # Guaranteed): node2/node3 have only ~2.2-2.7GiB of free memory REQUESTS,
        # and raising the request on three replicas would cost +2.3GiB of
        # reservation and eat the N-1 headroom that ClusterCannotTolerateNonGpuNodeLoss
        # watches. Actual node usage is ~40%, so the headroom to absorb a spike
        # is real even though the reservation is not.
        memory = "2560Mi"
      }
    }

    nodeSelector = {
      "kubernetes.io/os" = "linux"
    }

    tolerations = []

    topologySpreadConstraints = [{
      maxSkew           = 1
      topologyKey       = "kubernetes.io/hostname"
      whenUnsatisfiable = "DoNotSchedule"
      labelSelector = {
        matchLabels = {
          "app.kubernetes.io/name" = "traefik"
        }
      }
    }]

    podDisruptionBudget = {
      enabled      = true
      minAvailable = 2
    }
  })]

  lifecycle {
    # Spec 009: the websecure entrypoint names traefik-error-page@kubernetescrd.
    # An entrypoint middleware that does not resolve invalidates every router
    # on websecure, Vault and Forgejo included, so refuse to apply until
    # stacks/cloudflared has created it with its plugin config
    # (data.kubernetes_resources.error_page_middleware above).
    precondition {
      condition = !local.error_page_on_entrypoint || anytrue([
        for m in coalesce(try(data.kubernetes_resources.error_page_middleware.objects, null), []) :
        can(m.spec.plugin["error-page"].mode)
      ])
      error_message = "Middleware traefik/error-page with spec.plugin.error-page does not exist yet. Apply stacks/cloudflared first (error_page_middleware.tf), then this stack: the websecure entrypoint names it for every router."
    }
  }
}

# Dashboard resources

resource "kubernetes_service" "traefik_dashboard" {
  metadata {
    name      = "traefik-dashboard"
    namespace = kubernetes_namespace.traefik.metadata[0].name
    labels = {
      "app" = "traefik-dashboard"
    }
  }

  spec {
    selector = {
      "app.kubernetes.io/name" = "traefik"
    }
    port {
      name        = "http"
      port        = 8080
      target_port = 8080
      protocol    = "TCP"
    }
  }
}

module "ingress" {
  source          = "../../../../modules/kubernetes/ingress_factory"
  dns_type        = "non-proxied"
  namespace       = kubernetes_namespace.traefik.metadata[0].name
  name            = "traefik"
  service_name    = "traefik-dashboard"
  host            = "traefik"
  port            = 8080
  tls_secret_name = var.tls_secret_name
  auth            = "required"
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Traefik"
    "gethomepage.dev/description"  = "Reverse proxy & ingress"
    "gethomepage.dev/icon"         = "traefik.png"
    "gethomepage.dev/group"        = "Core Platform"
    "gethomepage.dev/pod-selector" = ""
  }
}

# Bot-block resilience proxy: nginx reverse proxy in front of Poison Fountain
# Forward-auth target for the ai-bot-block middleware. The poison-fountain bot
# trap is intentionally scaled to 0 (stacks/poison-fountain), so /auth is a
# clean no-op returning 200 (allow-all) rather than proxying to an absent
# upstream. Reloader (annotation on the Deployment below) rolls the pods when
# this ConfigMap changes — openresty does not reload on its own.
resource "kubernetes_config_map" "bot_block_proxy_config" {
  metadata {
    name      = "bot-block-proxy-config"
    namespace = kubernetes_namespace.traefik.metadata[0].name
  }

  data = {
    "default.conf" = <<-EOT
      server {
          listen 8080;

          # Browsers accumulate one authentik_proxy_<random> cookie per Authentik
          # Proxy Provider on the parent domain. With 30+ services under
          # viktorbarzin.me the combined Cookie header exceeds nginx's default
          # 4 x 8k large_client_header_buffers and the ai-bot-block forward-auth
          # rejects it with 400 (and error-pages then shows "Too big request
          # header" 431). NOTE the *binding* limit for browsers is Traefik's
          # HTTP/2 header cap (~64KB, Go maxHeaderListSize, not configurable) —
          # bigger piles are rejected upstream of here regardless. This 256k
          # only keeps bot-block from being a *tighter* bottleneck (and covers
          # HTTP/1.1 clients). poison-fountain (the bot check) ignores cookies.
          # Real fix for >64KB piles = reduce authentik_proxy_* accumulation.
          client_header_buffer_size 8k;
          large_client_header_buffers 8 256k;

          location /auth {
              # Traefik's forwardAuth copies the client's request headers onto
              # this GET. nginx's not_modified filter then judges a client's
              # If-Match / If-Unmodified-Since against THIS 200 response and
              # answers 412, which Traefik hands back to the client. That broke
              # every conditional write behind ai-bot-block: Nextcloud desktop
              # updates to existing files and CalDAV edits. Clear them first.
              access_by_lua_block {
                  ngx.req.clear_header("If-Match")
                  ngx.req.clear_header("If-None-Match")
                  ngx.req.clear_header("If-Modified-Since")
                  ngx.req.clear_header("If-Unmodified-Since")
              }
              # poison-fountain (the bot trap) is intentionally scaled to 0
              # (stacks/poison-fountain, replicas=0). With no upstream to
              # consult we short-circuit to allow-all here -- the SAME effective
              # behaviour as the prior proxy_pass + error_page-5xx-to-200
              # fail-open (poison-fountain down => 200 allowed), minus the
              # per-request connect attempt that logged ~51k errors/hr once pod
              # logs shipped to Loki (2026-06-05) and cost up to 100ms/req. To
              # re-enable the trap: restore the upstream + proxy_pass (git
              # history) and scale poison-fountain up.
              #
              # The answer MUST come from a content handler, not `return`:
              # `return` ends the request in the rewrite phase, before the
              # access phase, so the header clearing above never ran and every
              # conditional request got 412 (June to 2026-11-22).
              content_by_lua_block {
                  ngx.print("allowed")
              }
          }
          location /healthz {
              access_log off;
              return 200 "ok";
          }
      }
    EOT
  }
}

resource "kubernetes_deployment" "bot_block_proxy" {
  metadata {
    name      = "bot-block-proxy"
    namespace = kubernetes_namespace.traefik.metadata[0].name
    labels = {
      app = "bot-block-proxy"
    }
    annotations = {
      # openresty does not hot-reload its ConfigMap-mounted default.conf, so a
      # config change needs a pod roll. Reloader watches the named ConfigMap and
      # rolls this Deployment on change (the missing piece that let stale config
      # run for days before 2026-06-05).
      "configmap.reloader.stakater.com/reload" = "bot-block-proxy-config"
    }
  }

  spec {
    replicas = 2
    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_unavailable = 0
        max_surge       = 1
      }
    }
    selector {
      match_labels = {
        app = "bot-block-proxy"
      }
    }
    template {
      metadata {
        labels = {
          app = "bot-block-proxy"
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        topology_spread_constraint {
          max_skew           = 1
          topology_key       = "kubernetes.io/hostname"
          when_unsatisfiable = "DoNotSchedule"
          label_selector {
            match_labels = {
              app = "bot-block-proxy"
            }
          }
        }
        container {
          name  = "nginx"
          image = "openresty/openresty:1.31.9.1-alpine@sha256:604c8c67ac5531f564c4ad282a8c3bb137c5a5ecb6caefb6e4354fae9d96b637"

          port {
            container_port = 8080
          }

          volume_mount {
            name       = "config"
            mount_path = "/etc/nginx/conf.d"
            read_only  = true
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            initial_delay_seconds = 3
            period_seconds        = 10
          }
          readiness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            initial_delay_seconds = 2
            period_seconds        = 5
          }

          resources {
            requests = {
              cpu    = "5m"
              memory = "64Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }
        }

        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map.bot_block_proxy_config.metadata[0].name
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
      # The tier label is stamped on the live object by resource governance.
      metadata[0].labels["tier"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "bot_block_proxy" {
  metadata {
    name      = "bot-block-proxy"
    namespace = kubernetes_namespace.traefik.metadata[0].name
    labels = {
      app = "bot-block-proxy"
    }
  }

  spec {
    selector = {
      app = "bot-block-proxy"
    }
    port {
      name        = "http"
      port        = 8080
      target_port = 8080
    }
  }
}

# x402 payment gateway — shared forwardAuth target for every ingress that
# wants to issue HTTP 402 to declared AI-bot UAs / accept X-PAYMENT for paid
# access. One deployment serves all hosts; each consumer ingress just adds
# `traefik-x402@kubernetescrd` to its middleware chain.
#
# DRY_RUN until WALLET_ADDRESS (secret/viktor x402_wallet_address) is set. While dry-run, every
# auth call returns 200 (allow) so traffic is unaffected.
resource "kubernetes_deployment" "x402_gateway" {
  metadata {
    name      = "x402-gateway"
    namespace = kubernetes_namespace.traefik.metadata[0].name
    labels    = { app = "x402-gateway" }
  }

  spec {
    replicas = 2 # Stateless; HA across two pods is cheap.
    selector {
      match_labels = { app = "x402-gateway" }
    }
    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_surge       = 1
        max_unavailable = 0
      }
    }
    template {
      metadata {
        labels = { app = "x402-gateway" }
      }
      spec {
        priority_class_name = var.restart_group.class
        image_pull_secrets {
          name = "registry-credentials"
        }
        topology_spread_constraint {
          max_skew           = 1
          topology_key       = "kubernetes.io/hostname"
          when_unsatisfiable = "ScheduleAnyway"
          label_selector {
            match_labels = { app = "x402-gateway" }
          }
        }
        container {
          name  = "x402-gateway"
          image = "ghcr.io/viktorbarzin/x402-gateway:latest"
          port {
            name           = "http"
            container_port = 8923
          }
          port {
            name           = "metrics"
            container_port = 9090
          }
          env {
            name  = "MODE"
            value = "forwardauth"
          }
          env {
            name  = "BIND"
            value = ":8923"
          }
          env {
            name  = "METRICS_BIND"
            value = ":9090"
          }
          env {
            name = "WALLET_ADDRESS"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.external_secret["x402-gateway"].manifest.metadata.name
                key  = "WALLET_ADDRESS"
              }
            }
          }
          env {
            name  = "PRICE_LABEL"
            value = "$0.01"
          }
          env {
            name  = "PRICE_USDC_MICROS"
            value = "10000"
          }
          env {
            name  = "NETWORK"
            value = "base"
          }
          env {
            name  = "FACILITATOR_URL"
            value = "https://x402.org/facilitator"
          }
          # Slack incoming-webhook for real-time payment notifications.
          # Reuses the existing Alertmanager channel — payment events appear
          # alongside infra alerts. Reads from secret/viktor.alertmanager_slack_api_url.
          env {
            name = "NOTIFY_WEBHOOK_URL"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.external_secret["x402-gateway"].manifest.metadata.name
                key  = "NOTIFY_WEBHOOK_URL"
              }
            }
          }
          # Local sources are never asked to pay. Our own browsing and our own
          # automation present exactly the UAs BOT_UA_REGEX charges for
          # (python-requests, scrapy, HeadlessChrome, ClaudeBot), so without
          # this the local-browsing bypass would end at Anubis and every local
          # script would get a 402 instead of the app. The gateway matches this
          # against X-Real-Ip, which the real-ip plugin stamps with the
          # unspoofable TCP peer earlier in the chain — a client cannot forge it.
          #
          # MIRRORS the canonical list in
          # modules/kubernetes/anubis_instance/main.tf (var.trusted_local_cidrs).
          # Two copies on purpose: CI fans a modules/ edit out to that module's
          # consuming app stacks, and a stacks/traefik edit re-applies this
          # platform stack — so each copy is applied where it is edited. A single
          # shared definition would leave one side unapplied. CHANGE BOTH.
          #
          # Private + CGNAT only; our public egress IP (176.12.22.76) is
          # deliberately absent, so the skip is unreachable from the internet.
          env {
            name  = "TRUSTED_CIDRS"
            value = "10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,100.64.0.0/10,fc00::/7,fe80::/10"
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "64Mi"
            }
            limits = {
              memory = "128Mi"
            }
          }
          liveness_probe {
            http_get {
              path = "/healthz"
              port = "metrics"
            }
            initial_delay_seconds = 5
            period_seconds        = 30
          }
          readiness_probe {
            http_get {
              path = "/healthz"
              port = "metrics"
            }
            initial_delay_seconds = 1
            period_seconds        = 5
          }
          security_context {
            run_as_non_root            = true
            run_as_user                = 65532
            run_as_group               = 65532
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            capabilities {
              drop = ["ALL"]
            }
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
      # CI_SETS_IMAGE: first-party image. The GHA->ghcr build (ADR-0002
      # infra#28) set-images the running :X.Y.Z release tag; don't let terragrunt
      # revert it to :latest.
      spec[0].template[0].spec[0].container[0].image,
      # The tier label is stamped on the live object by resource governance.
      metadata[0].labels["tier"],
    ]
  }
}

resource "kubernetes_service" "x402_gateway" {
  metadata {
    name      = "x402-gateway"
    namespace = kubernetes_namespace.traefik.metadata[0].name
    labels    = { app = "x402-gateway" }
    annotations = {
      "prometheus.io/scrape" = "true"
      "prometheus.io/path"   = "/metrics"
      "prometheus.io/port"   = "9090"
    }
  }

  spec {
    selector = { app = "x402-gateway" }
    port {
      name        = "http"
      port        = 8080
      target_port = 8923
    }
    port {
      name        = "metrics"
      port        = 9090
      target_port = 9090
    }
  }
}

resource "kubernetes_pod_disruption_budget_v1" "x402_gateway" {
  metadata {
    name      = "x402-gateway"
    namespace = kubernetes_namespace.traefik.metadata[0].name
  }
  spec {
    min_available = "1"
    selector {
      match_labels = { app = "x402-gateway" }
    }
  }
}

# Resilience proxy for Authentik ForwardAuth
# Falls back to basicAuth when Authentik is unreachable
resource "kubernetes_config_map" "auth_proxy_config" {
  metadata {
    name      = "auth-proxy-config"
    namespace = kubernetes_namespace.traefik.metadata[0].name
  }

  data = {
    "default.conf" = <<-EOT
      # The scheme the browser used, which the outpost builds the post-login
      # redirect from (X-Forwarded-Proto + -Host + -Uri). Traefik's forwardAuth
      # always sends it, and it is "https" (or "wss" on a WebSocket upgrade)
      # because the web entrypoint redirects plain http before any middleware.
      #
      # This was $scheme until 2026-10-03, which is THIS hop's scheme. Traefik
      # reaches nginx over plain http on :9000, so the outpost was told "http"
      # and every forward-auth host's post-login redirect went to
      # http://<host>/. Measured: the state JWT for health and tasks both
      # carried "redirect":"http://...". A browser tab hides it behind the 301
      # to https. An installed iOS web app opens out-of-scope pages in a
      # sheet and hands the sheet back to the app when a redirect lands inside
      # the app's scope; http://health.viktorbarzin.me/ is outside
      # https://health.viktorbarzin.me/. On 2026-10-03 the health PWA signed in
      # inside the sheet and then stayed there, running the app.
      #
      # Only the two values Traefik actually sends pass through. Anything else,
      # including no header at all, falls back to $scheme. Websecure trusts
      # forwarded headers from 10/8 and 192.168/16, so a LAN or VPN client can
      # set this one, and the outpost answers 500 to a forward URL it cannot
      # parse and records the request headers in a configuration_error Event
      # (src/outpost/proxy/application/handlers/forward.rs, events.rs). nginx
      # also drops a header set to "", which would leave the scheme empty.
      map $http_x_forwarded_proto $client_proto {
          default $scheme;
          https   https;
          wss     wss;
      }

      # Lines written by @fallback_auth carry auth_fallback=1, so the Loki
      # rule AuthentikForwardAuthFallbackActive (stacks/monitoring loki.tf)
      # can tell a break-glass response from a 401 the outpost itself passed
      # through. Same fields as the image's "main" format plus the marker.
      # Whether a request answered by @fallback_auth carried a password. A
      # request with none is a page or poll that was signed in through
      # Authentik and is now challenged because Authentik is down; a request
      # with one that still gets 401 is a wrong Emergency Access password.
      # CrowdSec reads the response header below from Traefik's access log: it
      # ignores the first kind (stacks/crowdsec viktor/auth-fallback-no-
      # credentials whitelist), so an Authentik outage bans nobody, and bans
      # on the second (viktor/auth-fallback-bf). Only presence is exposed,
      # never the value.
      map $http_authorization $fallback_credentials {
          ""      none;
          default sent;
      }

      log_format fallback '$remote_addr - $remote_user [$time_local] "$request" '
                          '$status $body_bytes_sent "$http_referer" '
                          '"$http_user_agent" "$http_x_forwarded_for" auth_fallback=1';

      upstream authentik {
          # Forward-auth MUST be answered by the SAME outpost that answers the
          # OAuth callback. Both are the INLINE outpost inside the
          # goauthentik-server pods as of 2026-09-19, and this Service selects
          # those pods (bead code-osvg). There is one Ingress for
          # authentik.viktorbarzin.me/outpost.goauthentik.io and it points here
          # too, so the two halves cannot drift apart.
          #
          # Keeping them together is not a preference. The Go and Rust proxy
          # outposts issue the SAME cookie name on the SAME domain in mutually
          # unreadable formats:
          #
          #   inline (Rust)      authentik_proxy_34f8da53=<b64 hmac>=<uuid>
          #   standalone (Go)    authentik_proxy_34f8da53=<base32 session id>
          #
          # Split across the two, a logged-in user loops forever: forward-auth
          # cannot read the cookie the callback just set, so it 302s to login,
          # the callback re-issues its own cookie, and round it goes. Nothing
          # reaches the backend -- OriginStatus 0 on every request, XHR
          # included, which is what took terminal.viktorbarzin.me and every
          # other auth="required" host down on 2026-09-02 10:52. An anonymous
          # probe cannot see it: 302-to-login is the CORRECT answer for a
          # request with no session, so the estate looks healthy while every
          # signed-in request is in a loop.
          #
          # nginx OSS resolves this name ONCE at startup and caches the address
          # for the life of the worker, so a Service that comes back with a new
          # ClusterIP leaves nginx dialling a dead one, the 3s connect timeout
          # trips, and error_page hands every forward-auth host to
          # @fallback_auth = Emergency Access basic-auth (the 2026-08-19
          # outage). Closed on 2026-09-19: the Service is Terraform-owned with a
          # pinned cluster_ip and authentik's controller no longer writes it.
          # See stacks/authentik/modules/authentik/outpost-service.tf.
          server ak-outpost-authentik-embedded-outpost.authentik.svc.cluster.local:9000;
          # Reuse connections to the outpost. Without this every forward-auth
          # subrequest (= every request to every auth="required" ingress) opens
          # a fresh TCP connection. Requires HTTP/1.1 + cleared Connection
          # header on the proxy_pass locations below.
          keepalive 32;
      }
      server {
          listen 9000;

          # Browsers accumulate one authentik_proxy_<random> cookie per Authentik
          # Proxy Provider on the parent domain. With 30+ services under
          # viktorbarzin.me the combined Cookie header exceeds nginx's default
          # 4 x 8k large_client_header_buffers and trips "Too big request header"
          # (431). Bump to 8 x 64k so the auth check accepts the pile.
          client_header_buffer_size 8k;
          large_client_header_buffers 8 64k;

          # The outpost's answer carries the user's Authentik attributes (in
          # the ak_proxy claims), and a user with a large `notify` attribute
          # (notify.viktorbarzin.me choices, 2026-11-20) pushed it past the
          # default 4k/8k proxy buffer: "upstream sent too big header", a 502
          # on every forward-auth host for that user.
          proxy_buffer_size 64k;
          proxy_buffers 8 64k;
          proxy_busy_buffers_size 128k;

          # RETRY ONCE BEFORE SURRENDERING THE WHOLE ESTATE TO BASIC AUTH.
          # This location decides, for EVERY request to EVERY auth="required"
          # host, whether the user is signed in. It had a single upstream peer,
          # no proxy_next_upstream and no retry, so ONE refused connect became
          # an Emergency Access challenge everywhere at once.
          #
          # That is not theoretical. On 2026-09-13 the outpost Deployment was
          # rewritten 11 times between 23:59 and 00:57. It carries no readiness
          # probe (and rolls maxUnavailable 25%), so each rewrite put a pod into
          # Service Endpoints seconds before the Go proxy bound :9000. Every one
          # of those windows dropped the estate to Basic auth, at up to 86
          # fallback responses per minute across 45 hosts. The tell that it was a
          # half-up backend rather than a dead one: 200 and 401 interleaved for
          # the same host within the same second.
          #
          # A retry costs one extra connect on a path that is already failing,
          # and the ClusterIP load-balances, so the second attempt lands on the
          # other endpoint in almost every case.
          location /outpost.goauthentik.io/auth/traefik {
              # Without this nginx ignores @retry_auth's own error_page (a
              # second error_page hop), so a refused or unavailable outpost
              # ended in a bare 502 after the retry instead of Emergency
              # Access; only a first-try timeout (504) ever reached the
              # fallback. Measured 2027-01-01 by running this config against
              # a closed port: 2 connects, then 502; with this on, 401.
              recursive_error_pages on;
              proxy_pass http://authentik;
              proxy_http_version 1.1;
              proxy_set_header Connection "";
              proxy_connect_timeout 3s;
              # 5s was too tight for this cluster's worst case. Measured the same
              # night: authentik Postgres took 1.74s for a trivial SET and the
              # login executor 3.71s, while etcd fsync p99 sat at 1.63s on a disk
              # at 80-90% utilisation. A slow outpost tripped the read timeout,
              # 504 was in the same error_page list as a dead backend, and every
              # protected host degraded to Basic auth at 1-2 responses a minute
              # with the outpost perfectly healthy and 2/2 Ready.
              proxy_read_timeout 15s;
              proxy_send_timeout 15s;
              proxy_intercept_errors on;
              # Refused or unavailable is worth one more attempt; a timeout is
              # not, since retrying a slow backend only makes the user wait
              # twice. Both still end at @fallback_auth if they keep failing.
              error_page 502 503 = @retry_auth;
              error_page 504 = @fallback_auth;
              proxy_set_header Host $host;
              proxy_set_header X-Real-IP $remote_addr;
              proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
              proxy_set_header X-Forwarded-Proto $client_proto;
              proxy_set_header X-Original-URL $scheme://$http_host$request_uri;
          }

          # Second and final attempt. Identical to the location above except that
          # every failure here goes to the fallback: no third try, no loop.
          location @retry_auth {
              proxy_pass http://authentik;
              proxy_http_version 1.1;
              proxy_set_header Connection "";
              proxy_connect_timeout 3s;
              proxy_read_timeout 15s;
              proxy_send_timeout 15s;
              proxy_intercept_errors on;
              error_page 502 503 504 = @fallback_auth;
              proxy_set_header Host $host;
              proxy_set_header X-Real-IP $remote_addr;
              proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
              proxy_set_header X-Forwarded-Proto $client_proto;
              proxy_set_header X-Original-URL $scheme://$http_host$request_uri;
          }

          location @fallback_auth {
              auth_basic "Emergency Access";
              auth_basic_user_file /etc/nginx/htpasswd;
              # Marks every response served or challenged here (see log_format
              # fallback above). The outpost's own 401s never reach this location.
              access_log /var/log/nginx/access.log fallback;
              # Set ALL X-authentik-* headers to prevent client-supplied header spoofing.
              # Without this, a client could inject fake X-authentik-groups and backends
              # that trust these headers would grant elevated access.
              add_header X-authentik-username $remote_user always;
              add_header X-authentik-uid "" always;
              add_header X-authentik-email "" always;
              add_header X-authentik-name "" always;
              add_header X-authentik-groups "" always;
              add_header X-Auth-Fallback "true" always;
              add_header X-Auth-Fallback-Credentials $fallback_credentials always;
              root /usr/share/nginx/fallback;
              try_files /ok =403;
          }

          location /outpost.goauthentik.io/ {
              proxy_pass http://authentik;
              proxy_http_version 1.1;
              proxy_set_header Connection "";
              proxy_connect_timeout 3s;
              proxy_read_timeout 10s;
              proxy_set_header Host $host;
              proxy_set_header X-Real-IP $remote_addr;
              proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
              proxy_set_header X-Forwarded-Proto $client_proto;
          }

          location /healthz {
              access_log off;
              return 200 "ok";
          }
      }
    EOT
  }
}

resource "kubernetes_config_map" "auth_proxy_fallback" {
  metadata {
    name      = "auth-proxy-fallback"
    namespace = kubernetes_namespace.traefik.metadata[0].name
  }

  data = {
    "ok" = "authenticated"
  }
}

resource "kubernetes_deployment" "auth_proxy" {
  metadata {
    name      = "auth-proxy"
    namespace = kubernetes_namespace.traefik.metadata[0].name
    labels = {
      app = "auth-proxy"
    }
    annotations = {
      # The emergency-fallback htpasswd is a subPath secret mount, which does
      # NOT auto-update on change: Reloader rolls the pods when it rotates so
      # a regenerated emergency password actually takes effect.
      "secret.reloader.stakater.com/reload" = "auth-proxy-htpasswd"
    }
  }

  spec {
    replicas = 2
    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_unavailable = 0
        max_surge       = 1
      }
    }
    selector {
      match_labels = {
        app = "auth-proxy"
      }
    }
    template {
      metadata {
        labels = {
          app = "auth-proxy"
        }
        annotations = {
          # nginx only reads its config at startup — roll the pods whenever
          # the ConfigMap content changes.
          "checksum/auth-proxy-config" = sha1(kubernetes_config_map.auth_proxy_config.data["default.conf"])
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        topology_spread_constraint {
          max_skew           = 1
          topology_key       = "kubernetes.io/hostname"
          when_unsatisfiable = "DoNotSchedule"
          label_selector {
            match_labels = {
              app = "auth-proxy"
            }
          }
        }
        container {
          name  = "nginx"
          image = "nginx:1.31.11-alpine@sha256:05bbdd396baa23e1a0d84ea5d8794b5fc2ff3f1039570159041fd859d7fec96e"

          port {
            container_port = 9000
          }

          volume_mount {
            name       = "config"
            mount_path = "/etc/nginx/conf.d"
            read_only  = true
          }
          volume_mount {
            name       = "htpasswd"
            mount_path = "/etc/nginx/htpasswd"
            sub_path   = "htpasswd"
            read_only  = true
          }
          volume_mount {
            name       = "fallback"
            mount_path = "/usr/share/nginx/fallback"
            read_only  = true
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = 9000
            }
            initial_delay_seconds = 3
            period_seconds        = 10
          }
          readiness_probe {
            http_get {
              path = "/healthz"
              port = 9000
            }
            initial_delay_seconds = 2
            period_seconds        = 5
          }

          resources {
            requests = {
              cpu    = "5m"
              memory = "64Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }
        }

        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map.auth_proxy_config.metadata[0].name
          }
        }
        volume {
          name = "htpasswd"
          secret {
            secret_name = kubernetes_manifest.external_secret["auth-proxy-htpasswd"].manifest.metadata.name
          }
        }
        volume {
          name = "fallback"
          config_map {
            name = kubernetes_config_map.auth_proxy_fallback.metadata[0].name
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
      # The tier label is stamped on the live object by resource governance.
      metadata[0].labels["tier"],
    ]
  }
}

resource "kubernetes_service" "auth_proxy" {
  metadata {
    name      = "auth-proxy"
    namespace = kubernetes_namespace.traefik.metadata[0].name
    labels = {
      app = "auth-proxy"
    }
  }

  spec {
    selector = {
      app = "auth-proxy"
    }
    port {
      name        = "http"
      port        = 9000
      target_port = 9000
    }
  }
}

# Scrape target for the quic-socket-metrics sidecar (see deployment.additionalContainers).
#
# The kubernetes-pods Prometheus job explicitly DROPS the traefik namespace, so
# pod annotations would be ignored here. Service annotations are the working
# path in this namespace — the x402-gateway Service above is scraped the same
# way, via the kubernetes-service-endpoints job.
#
# TRAP: that job also applies a metric-NAME allowlist. `node_netstat_Udp_.*` was
# added to it in prometheus_chart_values.tpl for this; without that entry the
# target scrapes green and every series is silently dropped.
resource "kubernetes_service" "traefik_quic_socket_metrics" {
  metadata {
    name      = "traefik-quic-socket-metrics"
    namespace = kubernetes_namespace.traefik.metadata[0].name
    labels    = { app = "traefik-quic-socket-metrics" }
    annotations = {
      "prometheus.io/scrape" = "true"
      "prometheus.io/path"   = "/metrics"
      "prometheus.io/port"   = "9101"
    }
  }

  spec {
    # Selects the Traefik pods themselves; each replica becomes its own
    # endpoint, so a single node's overflowing socket is still visible.
    selector = {
      "app.kubernetes.io/name"     = "traefik"
      "app.kubernetes.io/instance" = "traefik-traefik"
    }
    port {
      name        = "quicmetrics"
      port        = 9101
      target_port = 9101
    }
  }
}
