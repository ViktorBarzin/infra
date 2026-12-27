# Helm values
# all values - https://github.com/prometheus-community/helm-charts/blob/main/charts/prometheus/values.yaml
alertmanager:
  replicaCount: 1
  extraSecretMounts:
    - name: alertmanager-secrets
      mountPath: /etc/alertmanager-secrets
      subPath: ""
      secretName: alertmanager-secrets
      readOnly: true
  persistentVolume:
    enabled: true
  persistence:
    storageClass: proxmox-lvm-encrypted
    # Previously on NFS (alertmanager-pv / nfs-truenas). Migrated 2026-04-14 [PM-2026-04-14]
    # to proxmox-lvm-encrypted to eliminate circular alerting dependency.
  strategy:
    type: RollingUpdate
  baseURL: "https://alertmanager.viktorbarzin.me"
  ingress:
    enabled: true
    ingressClassName: "traefik"
    annotations:
      traefik.ingress.kubernetes.io/router.middlewares: "traefik-rate-limit@kubernetescrd,traefik-csp-headers@kubernetescrd,traefik-authentik-forward-auth@kubernetescrd"
      traefik.ingress.kubernetes.io/router.entrypoints: "websecure"
      gethomepage.dev/enabled: "true"
      gethomepage.dev/name: "Alertmanager"
      gethomepage.dev/description: "Alert routing"
      gethomepage.dev/icon: "alertmanager.png"
      gethomepage.dev/group: "Core Platform"
      gethomepage.dev/pod-selector: ""
    tls:
      - secretName: "tls-secret"
        hosts:
          - "alertmanager.viktorbarzin.me"
    hosts:
      # - alertmanager.viktorbarzin.me
      - host: alertmanager.viktorbarzin.me
        paths:
          - path: /
            pathType: Prefix
            serviceName: prometheus-server
            servicePort: 80
  config:
    enabled: true
    global:
      smtp_from: "alertmanager@viktorbarzin.me"
      # smtp_smarthost: "smtp.viktorbarzin.me:587"
      smtp_smarthost: "mailserver.mailserver.svc.cluster.local:587"
      smtp_auth_username: "alertmanager@viktorbarzin.me"
      # The two credentials are files from the alertmanager-secrets
      # ExternalSecret (secrets.tf), mounted through extraSecretMounts below.
      smtp_auth_password_file: /etc/alertmanager-secrets/smtp_auth_password
      slack_api_url_file: /etc/alertmanager-secrets/slack_api_url
      smtp_require_tls: true
    # templates:
    #   - "/etc/alertmanager/template/*.tmpl"
    route:
      # One flow for every alert (docs/plans/2026-11-20-notify-one-flow-
      # design.md): Alertmanager sends each alert to the notify pipe, whose
      # adapter (stacks/notify) delivers it to the people who chose it on
      # https://notify.viktorbarzin.me, on Phone, Email or Slack. No label
      # in a rule decides who hears about it. The child routes only set
      # timings, copied from the Slack receivers they replaced on
      # 2026-11-20, and they apply to every Channel.
      group_by: ["alertname"]
      group_wait: 30s
      group_interval: 5m
      # alert-on-change (2026-06-12): notify once, then only on a membership
      # change or resolve. Criticals re-ping every 6h (child route below).
      repeat_interval: 8760h
      receiver: notify-pipe
      routes:
        # The pipe's own foundations also post straight to #alerts, so they
        # arrive when the pipe cannot (Viktor, 2026-11-20). While the pipe
        # works they post twice.
        - receiver: slack-fallback
          group_wait: 10s
          group_interval: 1m
          repeat_interval: 6h
          matchers:
            - alertname =~ "NotifyPipeDown|NotifyDeliveryFailing|NodeDown|NFSServerUnresponsive|AuthentikDown|PowerOutage"
          continue: true
        # `recipient` (an Authentik username): that person's default
        # Channels only.
        - receiver: notify-pipe
          group_by: ["alertname", "recipient"]
          matchers:
            - recipient =~ ".+"
        # Event lane: one post per drop, never a "resolved".
        - receiver: notify-pipe-noresolve
          group_by: ["alertname", "drop_id"]
          group_wait: 10s
          group_interval: 1m
          repeat_interval: 8760h
          matchers:
            - lane = event
        - receiver: notify-pipe
          group_wait: 10s
          group_interval: 1m
          repeat_interval: 1h
          matchers:
            - lane = security
        # Trivy findings: held for a daily digest-like post.
        - receiver: notify-pipe
          group_wait: 30m
          group_interval: 24h
          repeat_interval: 8760h
          matchers:
            - alertname =~ "TrivyKnownExploitedCVE|UpgradeFixNotLanded|TrivyExposedSecretInImage"
        # Was the email-viktor receiver: repeats every 10 minutes while the
        # Sofia UPS stays on battery.
        - receiver: notify-pipe
          group_wait: 0s
          group_interval: 5m
          repeat_interval: 10m
          matchers:
            - alertname = UPSOnBatteryEmail
        - receiver: notify-pipe
          group_wait: 10s
          group_interval: 1m
          repeat_interval: 6h
          matchers:
            - severity = critical
        - receiver: notify-pipe
          group_wait: 5m
          group_interval: 30m
          repeat_interval: 8760h
          matchers:
            - severity = info
        # Everything else, at the root's timings. Without this, an alert
        # that matched only the slack-fallback route above (a warning such
        # as NotifyPipeDown) would never reach the pipe: Alertmanager skips
        # the root receiver once any child route has matched.
        - receiver: notify-pipe
    inhibit_rules:
      # Node down suppresses workload and service alerts (cascade protection)
      - source_matchers:
          - alertname = NodeDown
        target_matchers:
          - alertname =~ "NodeNotReady|NodeConditionBad|PodCrashLooping|ContainerOOMKilled|DeploymentReplicasMismatch|StatefulSetReplicasMismatch|DaemonSetMissingPods|ScrapeTargetDown|NodeLowFreeMemory|PostgreSQLDown|RedisDown|HeadscaleDown|HeadscaleReplicasMismatch|AuthentikDown|PoisonFountainDown|HackmdDown|PrivatebinDown|MailServerDown|EmailRoundtripFailing|EmailRoundtripStale|ViktorBarzinApexDrift|ViktorBarzinApexProbeDown|NodeExporterDown|DockerRegistryDown|HomeAssistantDown|HomeAssistantCriticalSensorsUnavailable|CloudflaredDown|TechnitiumDNSDown|iDRACRedfishMetricsMissing|iDRACSNMPMetricsMissing|HomeAssistantMetricsMissing|F1MetricsMissing"
      # Planned node maintenance (kured drain-reboot or a manual cordon): the
      # window is announced by NodeMaintenanceInProgress (info — one Slack
      # line), and everything a 3-6 min drain+reboot predictably trips is
      # suppressed for its duration (2026-07-12: node4's routine kured reboot
      # produced ~19 distinct alert notifications). Inhibition is
      # Alertmanager-side only — it DELAYS notifications, never drops state:
      # anything still firing when the node uncordons notifies then, and
      # kured's own alert gate + the sentinel gate read PROMETHEUS, so they
      # still see every alert (incl. the RecentNodeReboot 1h settle window).
      # Forgotten-cordon guard: NodeCordonedTooLong (2h) is deliberately NOT
      # in the target list below.
      - source_matchers:
          - alertname = NodeMaintenanceInProgress
        target_matchers:
          - alertname =~ "NodeDown|NodeNotReady|NodeConditionBad|CalicoNodeNotReady|RecentNodeReboot|TraefikDown|AuthentikDown|AuthentikRootRouter5xxHigh|ForwardAuthFallbackActive|MailServerDown|DaemonSetMissingPods|DeploymentReplicasMismatch|StatefulSetReplicasMismatch|PodCrashLooping|ContainerOOMKilled|KernelOOMKiller|ScrapeTargetDown|HighMemoryUsage|HighSystemLoad|HighPowerUsage|ServerHighPowerUsage|KubeletRunningContainersDrop|GPUVRAMLow|MysqlStandaloneDown|PostgreSQLDown|RedisDown|CloudflaredDown|HeadscaleDown|HeadscaleReplicasMismatch|ClusterCannotTolerateNonGpuNodeLoss|PodStuckPending|PVCStuckPending|NodeExporterDown|NodeLowFreeMemory|WorkerPoolMemoryRequestsHigh|KubeletImagePullErrors|PodsStuckContainerCreating|TechnitiumZoneCountMismatch|TechnitiumDNSDown|EmailRoundtripFailing|TailscaleSubnetRouterDown|TailscaleLanUnreachableViaTailnet"
      # NFS down causes mass pod failures and NFS-dependent service outages
      - source_matchers:
          - alertname = NFSServerUnresponsive
        target_matchers:
          - alertname =~ "PodCrashLooping|ContainerOOMKilled|DeploymentReplicasMismatch|StatefulSetReplicasMismatch|DaemonSetMissingPods|ScrapeTargetDown|PostgreSQLDown|RedisDown|AuthentikDown|PoisonFountainDown|HackmdDown|PrivatebinDown|MailServerDown|EmailRoundtripFailing|EmailRoundtripStale|ViktorBarzinApexDrift|ViktorBarzinApexProbeDown|HomeAssistantDown|HomeAssistantCriticalSensorsUnavailable"
      # Traefik down makes service-level alerts noise
      - source_matchers:
          - alertname = TraefikDown
        target_matchers:
          - alertname =~ "HighServiceErrorRate|HighService4xxRate|HighServiceLatency|TraefikHighOpenConnections|IngressTTFBHigh|IngressTTFBCritical|TvIngressStalled|IngressErrorRate5xxHigh|AnubisChallengeStoreErrors"
      # Traefik down makes ForwardAuth alerts redundant
      - source_matchers:
          - alertname = TraefikDown
        target_matchers:
          - alertname =~ "PoisonFountainDown|ForwardAuthFallbackActive|AuthentikWallingOffPublicPath"
      # Authentik down: every protected ingress behaves oddly (fallback proxies
      # engage). The walling-off probe failing then is a symptom, not a regressed
      # carve-out — suppress it so the root-cause AuthentikDown alert stands alone.
      - source_matchers:
          - alertname = AuthentikDown
        target_matchers:
          - alertname = AuthentikWallingOffPublicPath
      # A stale Traefik replica returns 404 for a fraction of requests; the same
      # bug surfaces as TTFB / 4xx / 5xx / external-divergence symptoms downstream.
      # When TraefikReplicaConfigStale fires, the root cause is identified —
      # suppress the symptom alerts so only the actionable one pages.
      - source_matchers:
          - alertname = TraefikReplicaConfigStale
        target_matchers:
          - alertname =~ "HighServiceErrorRate|HighService4xxRate|HighServiceLatency|TraefikHighOpenConnections|IngressTTFBHigh|IngressTTFBCritical|TvIngressStalled|IngressErrorRate5xxHigh|ForwardAuthFallbackActive|AnubisChallengeStoreErrors|ExternalAccessDivergence"
      # HA down → every sensor goes unavailable. One root-cause alert is enough.
      # HomeAssistantMassUnavailable is listed for a flapping scrape rather than
      # a clean outage: a fully-down HA takes haos_entity_available with it, and
      # count() over an absent metric yields no series, so that rule cannot fire
      # on its own. A scrape that comes and goes is the case that needs this.
      - source_matchers:
          - alertname = HomeAssistantDown
        target_matchers:
          - alertname =~ "HomeAssistantCriticalSensorsUnavailable|HomeAssistantMassUnavailable|HomeAssistantMetricsMissing|HydrawiseControllerOffline"
      # PVFillingUp (95% used) is the immediate critical; PVPredictedFull
      # (linear projection over 6h) is the leading indicator. When the disk
      # is actually full, the prediction is redundant.
      - source_matchers:
          - alertname = PVFillingUp
        target_matchers:
          - alertname = PVPredictedFull
        equal: [namespace, persistentvolumeclaim]
      # EmailRoundtripFailing = active outage right now (probe failed).
      # EmailRoundtripStale = derivative ("haven't seen success in 60min").
      # The Failing alert subsumes the Stale alert.
      - source_matchers:
          - alertname = EmailRoundtripFailing
        target_matchers:
          - alertname = EmailRoundtripStale
      # A stale search probe means its Pushgateway gauges are frozen — don't
      # let the (now meaningless) latency/cache alerts fire off stale data.
      - source_matchers:
          - alertname = ImmichSearchProbeStale
        target_matchers:
          - alertname =~ "ImmichSmartSearchSlow|ImmichClipIndexColdCache|ImmichSmartSearchToastColdCache|ImmichSmartSearchIndexSlow"
      # Same shape for the thumbnail reconciler: its gauges live in the
      # Pushgateway, which keeps serving the last value forever. If the CronJob
      # stops running, "N photos still need repair" is frozen history rather than
      # a current fact, so let the staleness alert speak for them.
      - source_matchers:
          - alertname = ImmichThumbnailReconcileStale
        target_matchers:
          - alertname =~ "ImmichThumbnailRepairNotTaking|ImmichThumbnailRepairUnowned"
      # Third instance of the same Pushgateway shape, for the broker feeds.
      # t212_/ibkr_position_drift_shares keep serving their last pushed value
      # after the CronJob stops running, so a frozen drift reading is history,
      # not a current fact. Let the staleness alert carry the message.
      - source_matchers:
          - alertname = T212SyncStale
        target_matchers:
          - alertname = T212PositionDrift
      - source_matchers:
          - alertname = IBKRSyncStale
        target_matchers:
          - alertname = IBKRPositionDrift
      # The generic ratio alerts and the Immich-specific rate alerts describe the
      # same errors two ways. If the ratio one has already escalated to critical,
      # the warning that saw it first adds nothing — keep the louder one.
      - source_matchers:
          - alertname = IngressErrorRate5xxHigh
        target_matchers:
          - alertname = ImmichHTTP5xxElevated
        equal: [service]
      - source_matchers:
          - alertname = HighService4xxRate
        target_matchers:
          - alertname = ImmichHTTP4xxElevated
        equal: [service]
      # An upstream that answers nothing but failures is down, not slow. Its
      # requests still take seconds (clients wait out connect timeouts and give
      # up as 499), so without this the same outage also pages as slow ingress:
      # ha-london did, 11 critical episodes in 14 days (2026-09-28).
      - source_matchers:
          - alertname = IngressUpstreamDown
        target_matchers:
          - alertname =~ "IngressTTFBHigh|IngressTTFBCritical"
        equal: [service]
      # Power outage makes on-battery alert redundant
      - source_matchers:
          - alertname = PowerOutage
        target_matchers:
          - alertname = OnBattery
      # Power outage suppresses everything downstream
      - source_matchers:
          - alertname = PowerOutage
        target_matchers:
          - alertname =~ "NodeDown|NFSServerUnresponsive|NodeExporterDown|CloudflaredDown|MetalLBSpeakerDown|MetalLBControllerDown|UPSMetricsMissing|iDRACRedfishMetricsMissing|iDRACSNMPMetricsMissing|ATSMetricsMissing|HomeAssistantMetricsMissing|FuseMainMetricsMissing|FuseGarageMetricsMissing|ThermostatHolMetricsMissing|ThermostatMasterBedroomMetricsMissing|ThermostatOfficeMetricsMissing|ThermostatKidsRoomMetricsMissing|ProxmoxMetricsMissing|iDRACSystemUnhealthy|iDRACServerPoweredOff|ProxmoxExporterDown"
      # iDRAC system-level unhealthy suppresses component-level alerts
      - source_matchers:
          - alertname = iDRACSystemUnhealthy
        target_matchers:
          - alertname =~ "iDRACPowerSupplyUnhealthy|iDRACMemoryUnhealthy|iDRACStorageDriveUnhealthy|FanFailure"
      # Fuse panel fault suppresses overcurrent/temp alerts for that panel
      - source_matchers:
          - alertname = FuseMainFault
        target_matchers:
          - alertname = FuseMainMetricsMissing
      - source_matchers:
          - alertname = FuseGarageFault
        target_matchers:
          - alertname = FuseGarageMetricsMissing
      # Tuya Cloud API down suppresses all per-device metrics-missing alerts
      - source_matchers:
          - alertname = TuyaCloudDown
        target_matchers:
          - alertname =~ "ATSMetricsMissing|FuseMainMetricsMissing|FuseGarageMetricsMissing|ThermostatHolMetricsMissing|ThermostatMasterBedroomMetricsMissing|ThermostatOfficeMetricsMissing|ThermostatKidsRoomMetricsMissing"
      # Containerd broken suppresses downstream pod alerts
      - source_matchers:
          - alertname = KubeletImagePullErrors
        target_matchers:
          - alertname =~ "PodsStuckContainerCreating|DeploymentReplicasMismatch|StatefulSetReplicasMismatch|DaemonSetMissingPods"
      # A node under DiskPressure/MemoryPressure/PIDPressure evicts pods and
      # stalls image GC + pulls — the resulting pod-churn alerts are downstream
      # symptoms. The 2026-06-12 midday cascade fired 25 PodCrashLooping + 14
      # PodImagePullBackOff uninhibited because only NodeDown (not node pressure)
      # was a source. NodeConditionBad already matches all three pressures; keep
      # NodeDiskPressure too for redundancy. No `equal` (matches the NodeDown
      # rule above): the pod-churn alertnames carry no `node` label, and a
      # multi-node pressure event is exactly when cluster-wide suppression helps.
      - source_matchers:
          - alertname =~ "NodeConditionBad|NodeDiskPressure"
        target_matchers:
          - alertname =~ "PodCrashLooping|ContainerOOMKilled|PodImagePullBackOff|PodsStuckContainerCreating|ScrapeTargetDown|DeploymentReplicasMismatch|StatefulSetReplicasMismatch|DaemonSetMissingPods"
      # Two t3 path-probe alerts describe one leg-down condition: T3ProbeLegDown
      # (connected==0, root) and T3ProbeDropBurst (>6 disconnects/15m, symptom).
      # A down leg both reads disconnected AND disconnects repeatedly — suppress
      # the burst for that same leg so one alert fires, not two. ~3,400 alert-min
      # of overlap in the 24h before this (the #1 noise source).
      - source_matchers:
          - alertname = T3ProbeLegDown
        target_matchers:
          - alertname = T3ProbeDropBurst
        equal: [leg]
      # pfSense egress cascade (2026-06-28): a WAN-gateway-down or full
      # internet-egress-down is the root cause; the external-DNS, egress-only
      # divergence, cloudflared-tunnel, email-roundtrip and external-divergence
      # alerts are downstream symptoms of the same black-hole. Suppress them so
      # one root alert pages, not a storm (mirrors the NodeDown/PowerOutage
      # cascades). No `equal` — these symptom alerts carry no shared label.
      - source_matchers:
          - alertname =~ "WANGatewayUnreachable|InternetEgressDown"
        target_matchers:
          - alertname =~ "ExternalDNSResolutionDown|EgressOnlyDivergence|CloudflaredTunnelConnLoss|EmailRoundtripFailing|EmailRoundtripStale|ExternalAccessDivergence"
      # Tailscale subnet-router cascade. The router IS pfSense and its clients
      # reach it over DERP/WAN, so a dead pfSense VM, a dead WAN, or a dead
      # Headscale control plane all take the tailnet path down as a SYMPTOM.
      # Suppress the tailnet alerts under any of those root causes.
      - source_matchers:
          - alertname =~ "EdgeFirewallVMDown|WANGatewayUnreachable|InternetEgressDown|HeadscaleDown"
        target_matchers:
          - alertname =~ "TailscaleSubnetRouterDown|TailscaleLanUnreachableViaTailnet|TailscaleSubnetRouterProbeStale"
      # Router unreachable subsumes per-route unreachability — one alert, not
      # one plus one per advertised route.
      - source_matchers:
          - alertname = TailscaleSubnetRouterDown
        target_matchers:
          - alertname = TailscaleLanUnreachableViaTailnet
      # A stale probe means the gauges are frozen: don't let the (now
      # meaningless) reachability alerts fire off stale samples.
      - source_matchers:
          - alertname = TailscaleSubnetRouterProbeStale
        target_matchers:
          - alertname =~ "TailscaleSubnetRouterDown|TailscaleLanUnreachableViaTailnet"
      # sdc disk I/O: when the spindle is already known to be saturated or
      # serving reads slowly, the volume alerts are describing the same event
      # from a different angle rather than adding information. Suppress them so
      # one busy episode is one Slack line, not four. Inhibition only delays
      # notification — if a volume alert is still firing once saturation clears,
      # it notifies then, which is the interesting case (high throughput that
      # the device is nonetheless keeping up with).
      - source_matchers:
          - alertname =~ "HDDSaturated|HDDReadLatencyHigh"
        target_matchers:
          - alertname =~ "HDDHighIOPS|HDDHighReadRate|HDDHighWriteRate|HDDDailyReadVolume|HDDDailyWriteVolume"
        # The symptom alerts also cover sdd since 2026-11-03; a busy sdd must
        # not hide sdc's volume alerts, so only inhibit on the same device.
        equal:
          - device
      # devvm down: the generic scrape alert says the same thing 27 minutes
      # later and more quietly. equal: [job] keeps this surgical — every OTHER
      # target's ScrapeTargetDown still notifies while devvm is unreachable.
      # London tunnel (2026-09-27): the Flint is only reachable through the
      # tunnel, so a down tunnel also fails its scrape. Keep one alert. Sofia's
      # own egress going down looks the same from here, so it hides the tunnel
      # alert. LondonInternetDrop is never an inhibit target: it arrives after
      # recovery and must post.
      # Sofia Flint 4: a router that does not answer ICMP does not answer its
      # scrape either. WANGatewayUnreachable is the critical one; keep it alone.
      - source_matchers:
          - alertname = WANGatewayUnreachable
        target_matchers:
          - alertname = ScrapeTargetDown
          - job = flint-sofia
      - source_matchers:
          - alertname = LondonTunnelDown
        target_matchers:
          - alertname = ScrapeTargetDown
          - job = flint-london
      # London's site-agent sync rides the same tunnel.
      - source_matchers:
          - alertname = LondonTunnelDown
        target_matchers:
          - alertname = SiteAgentSyncStale
          - site = london
      # The device registry cannot push the tailnet policy while Headscale
      # is down; HeadscaleDown already says so.
      - source_matchers:
          - alertname = HeadscaleDown
        target_matchers:
          - alertname =~ "HeadscalePolicyPushStale|HeadscalePolicyPushFailing"
      - source_matchers:
          - alertname =~ "WANGatewayUnreachable|InternetEgressDown|EdgeFirewallVMDown"
        target_matchers:
          - alertname = LondonTunnelDown
      # Mladost 3 (2026-10-03): same shape as London. The router is reachable
      # only through its tunnel, and Sofia's own egress going down looks the
      # same from here.
      - source_matchers:
          - alertname = Mladost3TunnelDown
        target_matchers:
          - alertname = ScrapeTargetDown
          - job = mladost3-router
      - source_matchers:
          - alertname =~ "WANGatewayUnreachable|InternetEgressDown|EdgeFirewallVMDown"
        target_matchers:
          - alertname = Mladost3TunnelDown
      # Valchedrym (2026-12-14): same shape, ICMP only.
      - source_matchers:
          - alertname =~ "WANGatewayUnreachable|InternetEgressDown|EdgeFirewallVMDown"
        target_matchers:
          - alertname = ValchedrymTunnelDown
      - source_matchers:
          - alertname = DevvmDown
        target_matchers:
          - alertname = ScrapeTargetDown
        equal: [job]
      # The two devvm dead-man switches in the Loki ruler go off whenever the
      # box stops shipping journal lines, which a down box does by definition.
      # Both alertnames are devvm-specific, so no `equal` is needed to keep this
      # from reaching anything else.
      - source_matchers:
          - alertname = DevvmDown
        target_matchers:
          - alertname =~ "DevvmJournalSilent|SessionWatchSilent"
    receivers:
      # The notify pipe's adapter. A 503 (Slack, Apprise or Authentik not
      # answering) makes Alertmanager retry; Channels that already got the
      # notification are skipped on the retry.
      - name: notify-pipe
        webhook_configs:
          - url: "http://notify-adapter.notify.svc.cluster.local:8080/alertmanager"
            send_resolved: true
      - name: notify-pipe-noresolve
        webhook_configs:
          - url: "http://notify-adapter.notify.svc.cluster.local:8080/alertmanager"
            send_resolved: false
      # Straight to #alerts for the six root-cause alerts above. Same title
      # shape as the pipe's Slack posts ("[CRITICAL] Name (n)"), which
      # scripts/cluster_healthcheck.sh check 49 parses.
      - name: slack-fallback
        slack_configs:
          - send_resolved: true
            channel: "#alerts"
            color: '{{ if eq .Status "firing" }}{{ if eq (index .Alerts 0).Labels.severity "critical" }}danger{{ else }}warning{{ end }}{{ else }}good{{ end }}'
            fallback: '{{ if eq .Status "firing" }}{{ (index .Alerts 0).Labels.severity | toUpper }}{{ else }}RESOLVED{{ end }}: {{ .GroupLabels.alertname }}'
            title: '{{ if eq .Status "firing" }}[{{ (index .Alerts 0).Labels.severity | toUpper }}]{{ else }}[RESOLVED]{{ end }} {{ .GroupLabels.alertname }} ({{ .Alerts | len }})'
            text: '{{ range .Alerts }}• {{ .Annotations.summary }}{{ "\n" }}{{ end }}_Sent straight from Alertmanager, outside the notify pipe._'
  # web.external-url seems to be hardcoded, edited deployment manually
  # extraArgs:
  #   web.external-url: "https://prometheus.viktorbarzin.me"
  # Requests 128Mi: the 30-day working-set peak was 90 MiB for alertmanager
  # and 50 MiB for its configmap-reload sidecar, which had no resources and
  # took the LimitRange default (infra audit 2026-12-26). Limits stay 256Mi.
  resources:
    requests:
      cpu: 25m
      memory: 128Mi
    limits:
      memory: 256Mi
  configmapReload:
    resources:
      requests:
        memory: 128Mi
      limits:
        memory: 256Mi
# kube-state-metrics idles ~45Mi but briefly spikes past the monitoring-namespace
# LimitRange default (256Mi) during a full object relist (450+ pods, 150+ jobs, all
# secrets/endpoints), so it gets OOMKilled. Each OOM blacks out KSM-derived series
# for ~5min and cascades into a wall of false "<svc>Down" criticals that self-resolve
# (storm 2026-06-26 08:42). Burstable: low request (minimal reservation) + a 512Mi
# limit to absorb the relist peak. No CPU limit (cluster-wide policy).
kube-state-metrics:
  # Recreate, not RollingUpdate, so two KSM pods never serve at once. When the
  # pod changes, the old pod's series and the new pod's met as duplicates, every
  # one-to-one join on KSM series (DaemonSetMissingPods, CloudflaredDegraded,
  # KubeQuotaAlmostFull, ...) failed with "found duplicate series", and
  # PrometheusRuleEvaluationFailing fired. That reverted every prometheus chart
  # bump past 29.42.0 (KSM 8.8.0 -> 9.0.0) eleven times in 2026-11-03..10.
  # The other half of the fix is in the kubernetes-service-endpoints job below:
  # KSM target labels no longer depend on the pod, so the new pod continues the
  # same series. With RollingUpdate those series would get two writers. The
  # gap is ~20 s (the pod is Ready 14 s after start), inside
  # KubeStateMetricsDown's for: 5m.
  updateStrategy: Recreate
  # Only the collectors with at least one metric that the
  # kubernetes-service-endpoints keep list below admits. The chart default
  # also ran certificatesigningrequests, configmaps, endpointslices,
  # horizontalpodautoscalers, leases, limitranges,
  # mutatingwebhookconfigurations, networkpolicies, persistentvolumes,
  # poddisruptionbudgets, replicationcontrollers, secrets, services,
  # storageclasses and validatingwebhookconfigurations, whose whole output
  # (17.4k of 87.5k samples per scrape on 2026-12-26) the relabel rules
  # dropped, so nothing could read it. Turning them off also drops their
  # watches and the chart's RBAC for them (secrets, configmaps).
  # namespaces exports nothing that is kept either, but the
  # kube-state-metrics dashboard's namespace variable names
  # kube_namespace_created, so it stays on.
  # A new rule or panel on a kube_* metric needs its collector listed here
  # AND the metric in the keep list below.
  collectors:
    - cronjobs
    - daemonsets
    - deployments
    - ingresses
    - jobs
    - namespaces
    - nodes
    - persistentvolumeclaims
    - pods
    - replicasets
    - resourcequotas
    - statefulsets
    - volumeattachments
  # Export the sablier.enable Deployment label on kube_deployment_labels so the
  # SablierWakeFailed alert can scope to scale-to-zero-enrolled workloads
  # (ADR-0022). KSM exports NO workload labels unless allowlisted here.
  metricLabelsAllowlist:
    # wine-app: the WineApp* alerts below (modules/kubernetes/wine_app, ADR-0035)
    - deployments=[sablier.enable,wine-app]
    # Opportunistic workers (ADR-0045): kube_node_labels then carries
    # label_node_role_viktorbarzin_me_opportunistic="true" on such a node, and
    # the node-down, DaemonSet and capacity rules use it to leave them out.
    - nodes=[node-role.viktorbarzin.me/opportunistic]
  # Export the dns-type annotation ingress_factory stamps on every ingress
  # (cloudflare.viktorbarzin.me/dns-type = proxied | non-proxied | internal) on
  # kube_ingress_annotations. The Trivy alert rules join on it by namespace to
  # tell internet-reachable workloads (proxied or non-proxied) from the rest.
  # The deployment.kubernetes.io/revision annotation on Deployments and
  # ReplicaSets (kube_deployment_annotations, kube_replicaset_annotations) tells
  # TrivyKnownExploitedCVE and cve-priority.js which ReplicaSet is a Deployment's current
  # one, including for a Deployment scaled to 0 (2026-11-04).
  # resize.topolvm.io/storage_limit on PVCs (kube_persistentvolumeclaim_annotations)
  # is the size pvc-autoresizer may grow a volume to; the
  # pvc:resize_storage_limit:bytes record and PVPredictedFull read it.
  metricAnnotationsAllowList:
    - ingresses=[cloudflare.viktorbarzin.me/dns-type]
    - persistentvolumeclaims=[resize.topolvm.io/storage_limit]
    - deployments=[deployment.kubernetes.io/revision]
    - replicasets=[deployment.kubernetes.io/revision]
  resources:
    requests:
      cpu: 100m
      memory: 64Mi
    limits:
      memory: 512Mi
prometheus-node-exporter:
  enabled: true
  resources:
    requests:
      cpu: 25m
      memory: 100Mi
    limits:
      memory: 100Mi
# NOTE: The parent chart forwards subchart values under `prometheus-pushgateway:`,
# not `pushgateway:` — using the wrong key silently no-ops.
prometheus-pushgateway:
  # Without persistence the pushgateway's in-memory metrics are lost on restart.
  # Once-per-day pushers (offsite-backup-sync) stay invisible until their next run,
  # which is why backup_last_success_timestamp{job="offsite-backup-sync"} vanished
  # after the 2026-04-22 node3 kubelet hiccup.
  # Saved every 5m, not 1m: each save rewrites the whole file (~395 KB), which
  # was 0.57 of the volume's 0.65 GB/day on the sdc HDD (2026-12-10). A crash
  # loses up to 5 minutes of pushes; a pusher reappears on its next run.
  persistentVolume:
    enabled: true
    size: 2Gi
    storageClass: proxmox-lvm-encrypted
    mountPath: /data
  extraArgs:
    - --persistence.file=/data/pushgateway.bin
    - --persistence.interval=5m
  resources:
    requests:
      cpu: 10m
      memory: 64Mi
    limits:
      memory: 256Mi
# prometheus-server's configmap-reload sidecar. It had no resources and took
# the LimitRange default (256Mi); its 30-day working-set peak was 43 MiB
# (infra audit 2026-12-26).
configmapReload:
  prometheus:
    resources:
      requests:
        memory: 128Mi
      limits:
        memory: 256Mi
server:
  # Until the Keel cutover (batch B12, 2026-10-10) this Deployment carried
  # deploymentAnnotations keel.sh/policy: never. Keel patch-bumped the
  # prometheus-backup alpine sidecar, the next apply put the Terraform tag
  # back, and each flip replaced the Prometheus pod (11 ReplicaSets in 14h on
  # 2026-08-16). Keel is parked now. Renovate proposes bumps to the chart
  # version and to the alpine tag below through the CI rails. Each bump
  # replaces the pod, and with the WAL on tmpfs that loses the head block
  # (1 to 3 h of samples; 116 min on 2026-10-14). Every chart bump already
  # does this because the pod template carries the helm.sh/chart label, so
  # the alpine tag has no Renovate hold of its own since 2026-10-15. For a
  # restart without the gap, see docs/runbooks/prometheus-restart-keep-head.md.
  # Halve scrape load on apiserver + cAdvisor + node-exporter without losing
  # alerting fidelity. Per-job overrides (snmp-ups 30s, snmp-idrac 1m, etc.)
  # below keep critical metrics fresh; alert `for:` durations were audited and
  # all 1m alerts were bumped to 3m to stay above the new scrape cadence.
  global:
    scrape_interval: 2m
    evaluation_interval: 1m
  # Enable me to delete metrics
  extraFlags:
    - "web.enable-admin-api"
    - "web.enable-lifecycle"
    # 400GB of the 433Gi volume: 5 years at the 2026-11 rate (~160 MB/day)
    # is ~290 GB, so this cap only bites if series keep growing fast.
    - "storage.tsdb.retention.size=400GB"
    - "storage.tsdb.wal-compression"
    # Accept remote-write from the Loki ruler (share-link recording rules in
    # loki.tf). In-cluster senders only — the service isn't exposed for write
    # externally (ingress is read-path; Authentik gates it).
    - "web.enable-remote-write-receiver"
    # OTLP metric ingest, for Claude Code's native OpenTelemetry export
    # (docs/adr/0025-claude-session-telemetry.md). Claude sessions on the devvm
    # push claude_code.* counters and histograms to
    # /api/v1/otlp/v1/metrics, reached over the LAN-only
    # prometheus-otlp.viktorbarzin.me ingress. Prometheus 3.x replaced the
    # 2.x `--enable-feature=otlp-write-receiver` with this flag; 3.x only
    # warns on the old feature name and the endpoint then returns 404.
    - "web.enable-otlp-receiver"
  persistentVolume:
    # enabled: false
    existingClaim: prometheus-data-proxmox
    # storageClass: rook-cephfs
  # 5 years (Viktor, 2026-11-09): keep the tv and cluster metrics long term
  # in Prometheus itself rather than a separate store. Was 26w; the longer
  # retention adds one compaction level (486h blocks), about one more
  # rewrite of each sample, ~160 MB/day on sdc. The backup below copies only
  # the last 26 weeks, so the NAS copy stays near today's size.
  retention: "5y"
  # NOTE: Memory must be >= 4Gi. The WAL tmpfs (2Gi, medium: Memory) shares
  # the container's cgroup limit. At 3Gi, Prometheus OOM-kills during WAL replay.
  resources:
    requests:
      cpu: 100m
      # Request lowered 4Gi->3Gi 2026-07-26 to free N-1 scheduler headroom
      # (ClusterCannotTolerateNonGpuNodeLoss). Limit stays 4Gi — the ">= 4Gi"
      # note above is about the cgroup LIMIT (WAL-replay OOM), which is preserved;
      # real working-set is 14d median ~1.4Gi / peak ~2.6Gi.
      memory: 3Gi
    limits:
      memory: 4Gi
  livenessProbeInitialDelay: 300
  readinessProbeInitialDelay: 60
  strategy:
    type: Recreate
  baseURL: "https://prometheus.viktorbarzin.me"
  extraVolumes:
      - name: prometheus-wal-tmpfs
        emptyDir:
          medium: Memory
          sizeLimit: 2Gi
      - name: prometheus-backup
        persistentVolumeClaim:
          claimName: monitoring-prometheus-backup-host
      # infra#80: the scrape credentials (HA token, tuya API key, dawarich
      # basic auth), mounted rather than inlined into the rendered ConfigMap
      # (which every power-user can read). Keys: secrets.tf.
      - name: haos-scrape-token
        secret:
          secretName: haos-scrape-token
  extraVolumeMounts:
    - name: prometheus-wal-tmpfs
      mountPath: /data/wal
    - name: prometheus-backup
      mountPath: /backup
    - name: haos-scrape-token
      mountPath: /etc/secrets/haos
      readOnly: true
  sidecarContainers:
    prometheus-backup:
      image: docker.io/library/alpine:3.25
      command:
        - /bin/sh
        - -c
        - |
          echo "Prometheus backup sidecar started (monthly, 1st Sunday 04:00 UTC)"
          while true; do
            # Wait for 1st Sunday of month at 04:00 UTC
            while true; do
              dow=$(date -u +%w)       # 0=Sunday
              dom=$(date -u +%d)       # day of month
              hour=$(date -u +%H)
              if [ "$dow" = "0" ] && [ "$dom" -le 7 ] && [ "$hour" -ge 4 ]; then
                break
              fi
              sleep 3600  # check every hour
            done

            echo "$(date) Starting Prometheus TSDB snapshot"
            # Create TSDB snapshot via admin API (wget is built into BusyBox)
            resp=$(wget -qO- --post-data='' http://localhost:9090/api/v1/admin/tsdb/snapshot 2>&1)
            if [ $? -ne 0 ]; then
              echo "$(date) ERROR: Failed to create snapshot: $resp"
              continue
            fi
            # Parse snapshot name without jq: {"status":"success","data":{"name":"20260322T030000Z-..."}}
            snap_name=$(echo "$resp" | grep -o '"name":"[^"]*"' | head -1 | cut -d'"' -f4)
            if [ -z "$snap_name" ]; then
              echo "$(date) ERROR: Could not parse snapshot name from: $resp"
              continue
            fi
            echo "$(date) Snapshot created: $snap_name"

            # Tar only the blocks that hold data from the last 26 weeks, so the
            # NAS copy (and its nightly mirror to /mnt/backup) stays ~13 GB
            # while Prometheus keeps 5 years. Older blocks live only on the
            # Prometheus volume (Viktor, 2026-11-09).
            cutoff_ms=$(( ($(date +%s) - 26 * 7 * 86400) * 1000 ))
            recent=""
            for meta in /data/snapshots/"$snap_name"/*/meta.json; do
              [ -f "$meta" ] || continue
              max_ms=$(grep -o '"maxTime":[0-9]*' "$meta" | head -1 | cut -d: -f2)
              if [ -n "$max_ms" ] && [ "$max_ms" -ge "$cutoff_ms" ]; then
                recent="$recent $snap_name/$(basename "$(dirname "$meta")")"
              fi
            done
            backup_file="prometheus_$(date +%Y%m%d_%H%M).tar.gz"
            if [ -n "$recent" ]; then
              tar cf - -C /data/snapshots/ $recent | gzip -9 > "/backup/$backup_file"
              echo "$(date) Backup written: $backup_file ($(du -h /backup/$backup_file | cut -f1))"
            else
              echo "$(date) ERROR: no blocks newer than 26 weeks in $snap_name"
            fi

            # Clean up the snapshot from the data dir whatever happened above:
            # a run that stopped before this line left 52.6 GB behind in April.
            rm -rf "/data/snapshots/$snap_name"

            # Rotate: keep 2 most recent backups
            ls -t /backup/prometheus_*.tar.gz 2>/dev/null | tail -n +3 | xargs rm -f 2>/dev/null

            # Push success metric to Pushgateway for alerting
            printf "prometheus_backup_last_success_timestamp %s\n" "$(date +%s)" | wget -qO- --header="Content-Type: text/plain" --post-file=- http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/prometheus-backup 2>/dev/null

            echo "$(date) Backup complete. Files in /backup:"
            ls -lh /backup/prometheus_*.tar.gz 2>/dev/null || echo "  (none)"

            # Sleep 24h to avoid re-triggering within the same Sunday window
            sleep 86400
          done
      volumeMounts:
        - name: storage-volume
          mountPath: /data
          readOnly: false
        - name: prometheus-backup
          mountPath: /backup
      resources:
        requests:
          cpu: 10m
          memory: 32Mi
        limits:
          memory: 128Mi
  ingress:
    enabled: true
    ingressClassName: "traefik"
    annotations:
      traefik.ingress.kubernetes.io/router.middlewares: "traefik-rate-limit@kubernetescrd,traefik-csp-headers@kubernetescrd,traefik-authentik-forward-auth@kubernetescrd"
      traefik.ingress.kubernetes.io/router.entrypoints: "websecure"

      gethomepage.dev/enabled: "true"
      gethomepage.dev/description: "Prometheus"
      gethomepage.dev/icon: "prometheus.png"
      gethomepage.dev/name: "Prometheus"
      gethomepage.dev/group: "Core Platform"
      gethomepage.dev/widget.type: "prometheus"
      gethomepage.dev/widget.url: "http://prometheus-server.monitoring.svc.cluster.local:80"
      gethomepage.dev/pod-selector: ""
    tls:
      - secretName: "tls-secret"
        hosts:
          - "prometheus.viktorbarzin.me"
    hosts:
      - "prometheus.viktorbarzin.me"
  alertmanagers:
    - static_configs:
        - targets:
            - "prometheus-alertmanager.monitoring.svc.cluster.local:9093"
          # - "alertmanager.viktorbarzin.me"
      tls_config:
        insecure_skip_verify: true

# Chart 28+ renders its own default scrape jobs from this map and prepends
# them to serverFiles.prometheus.yml's scrape_configs. Every one of them
# (prometheus, kubernetes-nodes, kubernetes-service-endpoints, ...) is already
# declared below with our own relabels and keep-lists, so leaving the map in
# place produces duplicate job names and Prometheus refuses the config.
# null removes the chart default entirely.
scrapeConfigs: null

serverFiles:
  prometheus.yml:
    scrape_configs:
      - job_name: prometheus
        static_configs:
          - targets:
              - localhost:9090
      - job_name: kubernetes-apiservers
        scheme: https
        bearer_token_file: /var/run/secrets/kubernetes.io/serviceaccount/token
        kubernetes_sd_configs:
          - role: endpoints
        relabel_configs:
          - action: keep
            regex: default;kubernetes;https
            source_labels:
              - __meta_kubernetes_namespace
              - __meta_kubernetes_service_name
              - __meta_kubernetes_endpoint_port_name
        tls_config:
          ca_file: /var/run/secrets/kubernetes.io/serviceaccount/ca.crt
          insecure_skip_verify: true
        metric_relabel_configs:
          - source_labels: [__name__]
            regex: '(apiserver_request_duration_seconds|apiserver_request_sli_duration_seconds|apiserver_request_body_size_bytes|etcd_request_duration_seconds|apiserver_watch_list_duration_seconds|apiserver_watch_cache_read_wait_seconds|apiserver_response_sizes|apiserver_watch_events_sizes|apiserver_admission_controller_admission_duration_seconds|workqueue_queue_duration_seconds|workqueue_work_duration_seconds|apiserver_flowcontrol_request_execution_seconds|rest_client_rate_limiter_duration_seconds|rest_client_request_duration_seconds|rest_client_request_size_bytes|rest_client_response_size_bytes)_bucket'
            action: drop
          - source_labels: [__name__]
            regex: 'kubernetes_feature_enabled|apiserver_longrunning_requests'
            action: drop
          # Whitelist: only keep essential apiserver metrics (prevents regression to 250K samples/scrape)
          - source_labels: [__name__]
            regex: 'apiserver_request_total|apiserver_request_duration_seconds_sum|apiserver_request_duration_seconds_count|apiserver_requested_deprecated_apis|workqueue_depth|up|etcd_request_duration_seconds_sum|etcd_request_duration_seconds_count'
            action: keep
      - job_name: kubernetes-nodes
        scheme: https
        bearer_token_file: /var/run/secrets/kubernetes.io/serviceaccount/token
        kubernetes_sd_configs:
          - role: node
        relabel_configs:
          - action: labelmap
            regex: __meta_kubernetes_node_label_(.+)
          - replacement: kubernetes.default.svc:443
            target_label: __address__
          - regex: (.+)
            replacement: /api/v1/nodes/$1/proxy/metrics
            source_labels:
              - __meta_kubernetes_node_name
            target_label: __metrics_path__
        tls_config:
          ca_file: /var/run/secrets/kubernetes.io/serviceaccount/ca.crt
          insecure_skip_verify: true
        metric_relabel_configs:
          - source_labels: [__name__]
            regex: '(storage_operation_duration_seconds|csi_operations_seconds|volume_operation_total_seconds|kubelet_http_requests_duration_seconds|rest_client_rate_limiter_duration_seconds|rest_client_request_duration_seconds|rest_client_request_size_bytes|rest_client_response_size_bytes|kubelet_pod_worker_duration_seconds|kubelet_volume_metric_collection_duration_seconds|kubelet_cgroup_manager_duration_seconds)_bucket'
            action: drop
          - source_labels: [__name__]
            regex: 'kubernetes_feature_enabled|kubelet_container_log_filesystem_used_bytes'
            action: drop
          # Whitelist: only keep essential kubelet metrics
          # pvc-autoresizer requires all four kubelet_volume_stats metrics
          # (available_bytes, capacity_bytes, inodes_free, inodes); it skips
          # any PVC missing even one. Without inodes_free + inodes the
          # autoresizer's GetMetrics returns empty for every PVC and the
          # reconcile is a no-op cluster-wide.
          #
          # kubelet_image_pull_duration_seconds_(bucket|sum|count) added
          # 2026-09-02 (Phase 0 of docs/plans/2026-09-02-node1-large-image-handling.md).
          # It was excluded twice: named in the _bucket drop rule above AND
          # absent from this list, so sum and count went too and no percentile
          # or per-size-class breakdown of image pulls existed. The plan's own
          # anchor number (node1 spending 2,898 s on 1-5 GB pulls over 36.9
          # days) had to be read off the live kubelet by hand because
          # Prometheus held none of it.
          #
          # Cardinality, measured 2026-09-02 rather than estimated: the metric
          # exposes 21 series per image_size_in_bytes class (19 le buckets +
          # sum + count). Live today that is 105 series on each of the five
          # workers (5 classes) and 21 on k8s-master (1 class) = 546 series,
          # against a 98,926-series head, so +0.55%. The label is
          # image_size_in_bytes with bucketed STRING values ("1GB-5GB",
          # "100MB-500MB"), not image_size_in_gb, and kubelet defines 7 classes
          # in total, so the ceiling as nodes see bigger images is 7 x 21 x 6 =
          # 882 series. Anchored, not open-ended — this stays a whitelist.
          # Regex note: `keep` is fully anchored, so the bare metric name would
          # NOT match the _bucket/_sum/_count children; the group is required.
          - source_labels: [__name__]
            regex: 'kubelet_volume_stats_capacity_bytes|kubelet_volume_stats_used_bytes|kubelet_volume_stats_available_bytes|kubelet_volume_stats_inodes|kubelet_volume_stats_inodes_used|kubelet_volume_stats_inodes_free|kubelet_running_containers|kubelet_runtime_operations_errors_total|kubelet_image_pull_duration_seconds_(bucket|sum|count)|process_cpu_seconds_total|process_resident_memory_bytes|process_start_time_seconds|go_memstats_alloc_bytes|up'
            action: keep
      - job_name: kubernetes-nodes-cadvisor
        scheme: https
        bearer_token_file: /var/run/secrets/kubernetes.io/serviceaccount/token
        kubernetes_sd_configs:
          - role: node
        relabel_configs:
          - action: labelmap
            regex: __meta_kubernetes_node_label_(.+)
          - replacement: kubernetes.default.svc:443
            target_label: __address__
          - regex: (.+)
            replacement: /api/v1/nodes/$1/proxy/metrics/cadvisor
            source_labels:
              - __meta_kubernetes_node_name
            target_label: __metrics_path__
        tls_config:
          ca_file: /var/run/secrets/kubernetes.io/serviceaccount/ca.crt
          insecure_skip_verify: true
        metric_relabel_configs:
          - source_labels: [__name__]
            regex: 'container_tasks_state|container_memory_failures_total'
            action: drop
          - source_labels: [__name__]
            regex: 'container_fs_.*|container_blkio_.*|container_pressure_(cpu|memory)_.*|container_pressure_io_waiting_seconds_total|container_spec_.*|container_ulimits_soft|container_file_descriptors|container_threads|container_threads_max|container_sockets|container_processes|container_last_seen|machine_nvm_.*|machine_swap_bytes|machine_cpu_physical_cores|machine_cpu_sockets|container_network_(receive|transmit)_(errors|packets_dropped)_total|container_cpu_(load_average_10s|load_d_average_10s|system_seconds_total|user_seconds_total)|container_memory_(cache|failcnt|kernel_usage|mapped_file|rss|swap|total_active_file_bytes|total_inactive_file_bytes)'
            action: drop
          # ContainerMemoryThrashing (K8s Health group) reads these two, for
          # containers only. The pod and system-slice cgroups are dropped:
          # about 530 series each instead of about 1,390 (2026-12-27).
          - source_labels: [__name__, container]
            regex: '(container_pressure_io_stalled_seconds_total|container_memory_usage_bytes);'
            action: drop
          # Whitelist: only keep essential cAdvisor metrics
          - source_labels: [__name__]
            regex: 'container_cpu_usage_seconds_total|container_cpu_cfs_throttled_seconds_total|container_memory_working_set_bytes|container_memory_usage_bytes|container_pressure_io_stalled_seconds_total|container_memory_max_usage_bytes|container_network_receive_bytes_total|container_network_transmit_bytes_total|container_oom_events_total|container_spec_memory_limit_bytes|container_start_time_seconds|machine_cpu_cores|machine_memory_bytes'
            action: keep
      - job_name: kubernetes-service-endpoints
        honor_labels: true
        kubernetes_sd_configs:
          - role: endpoints
        relabel_configs:
          - action: keep
            regex: true
            source_labels:
              - __meta_kubernetes_service_annotation_prometheus_io_scrape
          - action: drop
            regex: true
            source_labels:
              - __meta_kubernetes_service_annotation_prometheus_io_scrape_slow
          # Only scrape Ready endpoints. Completed CronJob pods linger in the
          # service's EndpointSlice as NotReady addresses (their labels still
          # match the Service selector) and were scraped as down targets,
          # firing ScrapeTargetDown false positives (tts/tripit/beads, memory
          # id=4895). Dropping NotReady here kills that whole class; a Ready pod
          # whose metrics endpoint is genuinely broken still fires.
          - action: keep
            regex: true
            source_labels:
              - __meta_kubernetes_endpoint_ready
          - action: replace
            regex: (https?)
            source_labels:
              - __meta_kubernetes_service_annotation_prometheus_io_scheme
            target_label: __scheme__
          - action: replace
            regex: (.+)
            source_labels:
              - __meta_kubernetes_service_annotation_prometheus_io_path
            target_label: __metrics_path__
          - action: replace
            regex: (.+?)(?::\d+)?;(\d+)
            replacement: $1:$2
            source_labels:
              - __address__
              - __meta_kubernetes_service_annotation_prometheus_io_port
            target_label: __address__
          - action: labelmap
            regex: __meta_kubernetes_service_annotation_prometheus_io_param_(.+)
            replacement: __param_$1
          - action: labelmap
            regex: __meta_kubernetes_service_label_(.+)
          - action: replace
            source_labels:
              - __meta_kubernetes_namespace
            target_label: namespace
          - action: replace
            source_labels:
              - __meta_kubernetes_service_name
            target_label: service
          - action: replace
            source_labels:
              - __meta_kubernetes_pod_node_name
            target_label: node
          # kube-state-metrics: the same target labels whichever pod serves them.
          # With a 2m scrape interval a gone pod's series stay queryable for up
          # to 5 minutes, so when the pod changes (chart bump, OOM, drain) the
          # old and new series met as duplicates: they differed in instance,
          # node and the chart's service labels (helm_sh_chart,
          # app_kubernetes_io_version), every one-to-one join on KSM series
          # failed, and PrometheusRuleEvaluationFailing fired (2026-11-10, the
          # prometheus 29.47.0 bump). With these labels fixed the new pod
          # continues the old series. Pairs with updateStrategy: Recreate on
          # kube-state-metrics, so two pods never write them at once. An empty
          # replacement removes the target label; honor_labels keeps the node
          # label KSM exports on kube_pod_info and friends.
          - action: replace
            source_labels: [__meta_kubernetes_namespace, __meta_kubernetes_service_name]
            regex: monitoring;prometheus-kube-state-metrics
            target_label: instance
            replacement: kube-state-metrics
          - action: replace
            source_labels: [__meta_kubernetes_namespace, __meta_kubernetes_service_name]
            regex: monitoring;prometheus-kube-state-metrics
            target_label: node
            replacement: ""
          - action: replace
            source_labels: [__meta_kubernetes_namespace, __meta_kubernetes_service_name]
            regex: monitoring;prometheus-kube-state-metrics
            target_label: helm_sh_chart
            replacement: ""
          - action: replace
            source_labels: [__meta_kubernetes_namespace, __meta_kubernetes_service_name]
            regex: monitoring;prometheus-kube-state-metrics
            target_label: app_kubernetes_io_version
            replacement: ""
        metric_relabel_configs:
          - source_labels: [__name__]
            regex: 'kube_replicaset_(?:created|labels|owner|metadata_.*|spec_.*|status_.*)|kube_pod_tolerations|kube_pod_status_scheduled|kube_deployment_status_condition|kube_pod_labels|kube_pod_created|kube_pod_owner|kube_pod_container_info|kube_pod_init_container_.*|kube_endpoint_.*|kube_service_.*|kube_configmap_.*|kube_secret_.*|kube_lease_.*|kube_ingress_(?:info|labels|created|metadata_resource_version|path|tls|status.*)|kube_networkpolicy_.*|kube_certificatesigningrequest_.*|kube_limitrange_.*|kube_mutatingwebhookconfiguration_.*|kube_validatingwebhookconfiguration_.*|kube_verticalpodautoscaler_.*|kube_clusterrole.*|kube_role.*|kube_poddisruptionbudget_.*|coredns_proxy_request_duration_seconds_bucket|node_filesystem_device_error|node_filesystem_readonly'
            action: drop
          # Trivy Operator (stacks/trivy-operator, docs/architecture/trivy.md).
          # trivy_vulnerability_id is one series per CVE per container. Keep only
          # the ones the alerts and the weekly digest use, fixable Critical/High,
          # which cuts it to a few thousand series. Unfixable and lower-severity
          # findings stay countable through trivy_image_vulnerabilities.
          - source_labels: [__name__, fixed_version]
            regex: 'trivy_vulnerability_id;'
            action: drop
          - source_labels: [__name__, severity]
            regex: 'trivy_vulnerability_id;(Medium|Low|Unknown)'
            action: drop
          # Free-text and date labels on trivy_vulnerability_id: long strings that
          # add nothing to uniqueness (series stay unique on name, vuln_id,
          # resource, installed_version, pkg_path and target). No other metric in
          # this job carries these label names.
          - regex: 'vuln_title|vuln_score|published_date|last_modified_date'
            action: labeldrop
          # Whitelist: only keep essential kube-state-metrics, node-exporter, and coredns
          # metrics — PLUS first-party app prefixes. TRAP (found 2026-07-11): this keep
          # applies to the WHOLE kubernetes-service-endpoints job, so an app that adds
          # prometheus.io/scrape annotations still gets every series silently dropped
          # unless its prefix is admitted below (tripit_* had been eaten since its
          # annotations landed; memory_* hit the same wall on day one). New app => add
          # your metric prefix here.
          # reels_.+ is the Reels web app's (worker lane heartbeats and queue age, read
          # by ReelsWorkerDown and ReelsQueueStuck).
          # wealth_.+ is the wealth app's job processes (stacks/wealth jobs.tf): queue
          # state, job runs and connector runs, read by the Wealth alert group.
          # wifi_.+ is the device registry's (stacks/wifi), read by
          # SiteAgentSyncStale and the Device registry tailnet group
          # (HeadscalePolicyPushStale, HeadscalePolicyPushFailing,
          # HeadscalePolicyDrift, HeadscaleApiKeyExpiring).
          # cloud_.+ is Cloud's (stacks/cloud): the reconciler's reconcile, queue and
          # Postgres size series and the console's, read by the Cloud alert group.
          # alert_fixer_.+ is the alert fixer's in claude-agent-service (poll, queue,
          # run and escalation series), read by AlertFixerPollStale and
          # AlertFixerBacklogStuck.
          # wrongmove_.+ is the Wrongmove app's (stacks/real-estate-crawler
          # wrongmove.tf): scrape runs, queue state, jobs, AI spend and stream
          # timings, read by the Wrongmove alert group and dashboard. Its web pods
          # also serve the app template's http_requests_total and
          # http_request_duration_seconds, which the dashboard's API rows read.
          # Those two are kept for namespace wrongmove only: every template app
          # serves them, and admitting them for all would add each app's
          # per-route histograms. So the keep reads "<name>;<namespace>", and
          # every other name is kept whatever its namespace.
          # basket_.+ is the Basket app's (stacks/basket): each price Source's last
          # Run outcome, last good Run and freshness limit, read by the Basket
          # alert group.
          # NB the realtime_* and tasks_ops_total names are the tasks app's (TypeScript
          # build); listed by full name because realtime_ is a generic prefix.
          # NB kube_cronjob_spec_suspend is required by RenovateNotSucceeding (quiet
          # while the renovate CronJob is suspended).
          # NB kube_cronjob_status_last_schedule_time is required by
          # PhpipamImportStale (time since the CronJob last scheduled a run).
          # NB kube_job_status_active is required by the K8sUpgradeStalled live-job
          # guard (stacks/k8s-version-upgrade) — removing it re-opens the sticky-latch
          # false-critical (the guard would evaluate against an empty series).
          # NB kube_persistentvolumeclaim_annotations carries the PVCs'
          # resize.topolvm.io/storage_limit, which PVPredictedFull compares with.
          # NB kube_node_labels carries label_node_role_viktorbarzin_me_opportunistic
          # (allowlisted on kube-state-metrics above), which every node-down and
          # capacity rule uses to leave Opportunistic workers out.
          - source_labels: [__name__, namespace]
            regex: '(?:http_requests_total|http_request_duration_seconds_(?:bucket|sum|count));wrongmove|(?:memory_.+|tripit_.+|reels_.+|wealth_.+|wifi_.+|cloud_.+|notify_.+|alert_fixer_.+|wrongmove_.+|basket_.+|ha_fleet_.+|realtime_listen_connected|realtime_last_notify_age_seconds|tasks_ops_total|sablier_.+|qbittorrent_.+|trivy_.+|kube_ingress_annotations|kube_deployment_annotations|kube_replicaset_annotations|kube_cronjob_status_last_successful_time|kube_cronjob_status_last_schedule_time|kube_cronjob_spec_suspend|kube_deployment_labels|kube_deployment_spec_replicas|kube_deployment_status_replicas_available|kube_deployment_status_replicas_unavailable|kube_job_status_active|kube_job_status_failed|kube_job_status_start_time|kube_node_info|kube_node_labels|kube_node_status_allocatable|kube_node_status_capacity|kube_node_status_condition|kube_persistentvolumeclaim_status_phase|kube_persistentvolumeclaim_annotations|kube_volumeattachment_info|kube_pod_container_resource_limits|kube_pod_container_resource_requests|kube_pod_container_status_restarts_total|kube_pod_container_status_last_terminated_reason|kube_pod_container_status_running|kube_pod_container_status_waiting_reason|kube_pod_info|kube_pod_status_phase|kube_pod_status_ready|kube_pod_status_reason|kube_pod_status_unschedulable|kube_resourcequota|kube_statefulset_replicas|kube_statefulset_status_replicas_ready|kube_daemonset_status_desired_number_scheduled|kube_daemonset_status_number_ready|kube_node_spec_unschedulable|node_cpu_seconds_total|node_disk_io_time_seconds_total|node_disk_read_bytes_total|node_disk_written_bytes_total|node_disk_reads_completed_total|node_disk_writes_completed_total|node_disk_discards_completed_total|node_disk_discarded_sectors_total|node_disk_read_time_seconds_total|node_disk_write_time_seconds_total|node_filesystem_avail_bytes|node_filesystem_size_bytes|node_filesystem_device_error|node_filesystem_readonly|node_hwmon_chip_names|node_hwmon_temp_celsius|node_load1|node_load15|node_load5|node_memory_MemAvailable_bytes|node_memory_MemTotal_bytes|node_memory_Buffers_bytes|node_memory_Cached_bytes|node_memory_MemFree_bytes|node_memory_SwapTotal_bytes|node_memory_SwapFree_bytes|node_network_receive_bytes_total|node_network_transmit_bytes_total|node_nfs_requests_total|node_uname_info|node_vmstat_oom_kill|coredns_cache_entries|coredns_cache_hits_total|coredns_cache_misses_total|coredns_dns_requests_total|coredns_dns_responses_total|coredns_forward_requests_total|coredns_forward_responses_total|coredns_build_info|process_cpu_seconds_total|process_resident_memory_bytes|process_start_time_seconds|up|pve_.*|node_netstat_Udp_.*);.*'
            action: keep
      - job_name: kubernetes-service-endpoints-slow
        honor_labels: true
        scrape_interval: 5m
        scrape_timeout: 30s
        kubernetes_sd_configs:
          - role: endpoints
        relabel_configs:
          - action: keep
            regex: true
            source_labels:
              - __meta_kubernetes_service_annotation_prometheus_io_scrape_slow
          # Only scrape Ready endpoints — see kubernetes-service-endpoints above
          # (drops lingering completed-CronJob NotReady pods → no ScrapeTargetDown FP).
          - action: keep
            regex: true
            source_labels:
              - __meta_kubernetes_endpoint_ready
          - action: replace
            regex: (https?)
            source_labels:
              - __meta_kubernetes_service_annotation_prometheus_io_scheme
            target_label: __scheme__
          - action: replace
            regex: (.+)
            source_labels:
              - __meta_kubernetes_service_annotation_prometheus_io_path
            target_label: __metrics_path__
          - action: replace
            regex: (.+?)(?::\d+)?;(\d+)
            replacement: $1:$2
            source_labels:
              - __address__
              - __meta_kubernetes_service_annotation_prometheus_io_port
            target_label: __address__
          - action: labelmap
            regex: __meta_kubernetes_service_annotation_prometheus_io_param_(.+)
            replacement: __param_$1
          - action: labelmap
            regex: __meta_kubernetes_service_label_(.+)
          - action: replace
            source_labels:
              - __meta_kubernetes_namespace
            target_label: namespace
          - action: replace
            source_labels:
              - __meta_kubernetes_service_name
            target_label: service
          - action: replace
            source_labels:
              - __meta_kubernetes_pod_node_name
            target_label: node
      - job_name: prometheus-pushgateway
        honor_labels: true
        kubernetes_sd_configs:
          - role: service
        relabel_configs:
          - action: keep
            regex: pushgateway
            source_labels:
              - __meta_kubernetes_service_annotation_prometheus_io_probe
      - job_name: kubernetes-services
        honor_labels: true
        metrics_path: /probe
        params:
          module:
            - http_2xx
        kubernetes_sd_configs:
          - role: service
        relabel_configs:
          - action: keep
            regex: true
            source_labels:
              - __meta_kubernetes_service_annotation_prometheus_io_probe
          - source_labels:
              - __address__
            target_label: __param_target
          - replacement: blackbox
            target_label: __address__
          - source_labels:
              - __param_target
            target_label: instance
          - action: labelmap
            regex: __meta_kubernetes_service_label_(.+)
          - source_labels:
              - __meta_kubernetes_namespace
            target_label: namespace
          - source_labels:
              - __meta_kubernetes_service_name
            target_label: service
      - job_name: kubernetes-pods
        honor_labels: true
        kubernetes_sd_configs:
          - role: pod
        relabel_configs:
          - action: keep
            regex: true
            source_labels:
              - __meta_kubernetes_pod_annotation_prometheus_io_scrape
          - action: drop
            regex: traefik
            source_labels:
              - __meta_kubernetes_namespace
          - action: drop
            regex: true
            source_labels:
              - __meta_kubernetes_pod_annotation_prometheus_io_scrape_slow
          - action: replace
            regex: (https?)
            source_labels:
              - __meta_kubernetes_pod_annotation_prometheus_io_scheme
            target_label: __scheme__
          - action: replace
            regex: (.+)
            source_labels:
              - __meta_kubernetes_pod_annotation_prometheus_io_path
            target_label: __metrics_path__
          - action: replace
            regex: (\d+);(([A-Fa-f0-9]{1,4}::?){1,7}[A-Fa-f0-9]{1,4})
            replacement: '[$2]:$1'
            source_labels:
              - __meta_kubernetes_pod_annotation_prometheus_io_port
              - __meta_kubernetes_pod_ip
            target_label: __address__
          - action: replace
            regex: (\d+);((([0-9]+?)(\.|$)){4})
            replacement: $2:$1
            source_labels:
              - __meta_kubernetes_pod_annotation_prometheus_io_port
              - __meta_kubernetes_pod_ip
            target_label: __address__
          - action: labelmap
            regex: __meta_kubernetes_pod_annotation_prometheus_io_param_(.+)
            replacement: __param_$1
          - action: labelmap
            regex: __meta_kubernetes_pod_label_(.+)
          - action: replace
            source_labels:
              - __meta_kubernetes_namespace
            target_label: namespace
          - action: replace
            source_labels:
              - __meta_kubernetes_pod_name
            target_label: pod
          - action: drop
            regex: Pending|Succeeded|Failed|Completed
            source_labels:
              - __meta_kubernetes_pod_phase
          - action: replace
            source_labels:
              - __meta_kubernetes_pod_node_name
            target_label: node
        # Families no alert, recording rule, dashboard or script reads, dropped
        # at ingest to cut TSDB writes (2026-12-10): ~24k Tetragon series
        # (per-namespace, per-binary event and latency breakdowns) and 4.5k
        # Loki shipper histogram buckets. Tetragon's per-node health counters
        # (tetragon_events_exported_total, ringbuf and export errors) stay.
        metric_relabel_configs:
          - action: drop
            source_labels: [__name__]
            regex: 'tetragon_(events_total|handling_latency_(bucket|count|sum)|handler_errors_total|msg_op_total|data_event_size_bucket|event_cache_fetch_failures_total|policy_events_total|policyfilter_operations_total|flags_total)|loki_tsdb_shipper_(query_wait_time|table_sync_latency)_seconds_bucket'
      # Vault. A dedicated job (not the annotation-driven kubernetes-pods one)
      # because VaultRaftLeaderStuck and VaultHAStatusUnavailable both key off
      # job="vault", and because the target is the metrics-only listener on
      # 8202, not the pod's advertised 8200. role: pod so all three replicas are
      # scraped individually — vault_core_active is per-pod and the leader
      # alerts compare across instances, which a Service-level scrape (one
      # random backend per interval) cannot express.
      - job_name: vault
        metrics_path: /v1/sys/metrics
        params:
          format:
            - prometheus
        kubernetes_sd_configs:
          - role: pod
            namespaces:
              names:
                - vault
        relabel_configs:
          - action: keep
            regex: vault
            source_labels:
              - __meta_kubernetes_pod_label_app_kubernetes_io_name
          - action: drop
            regex: Pending|Succeeded|Failed|Completed
            source_labels:
              - __meta_kubernetes_pod_phase
          # 8202 is the metrics-only listener declared in stacks/vault/main.tf.
          # The pod's own 8200 refuses unauthenticated /v1/sys/metrics by design.
          - action: replace
            regex: (.+)
            replacement: $1:8202
            source_labels:
              - __meta_kubernetes_pod_ip
            target_label: __address__
          - action: replace
            source_labels:
              - __meta_kubernetes_pod_name
            target_label: pod
          - action: replace
            source_labels:
              - __meta_kubernetes_pod_name
            target_label: instance
          - action: replace
            source_labels:
              - __meta_kubernetes_namespace
            target_label: namespace
          # Deliberately no `node` label. VaultRaftLeaderStuck joins its two
          # halves with `and on(instance)`, and a vault pod that reschedules
          # keeps its name while changing node — so for the few minutes both
          # series sit inside the lookback window there would be two series
          # sharing an instance, which makes the join fail as a duplicate match
          # rather than fire. Seen live while rolling vault-2 from k8s-node2 to
          # k8s-node5 on 2026-09-03. Which node a pod is on is already in
          # kube_pod_info if anyone needs it.
      # etcd's own disk metrics (code-at4f, 2026-09-03). Until today Prometheus
      # had NONE of these: `count(etcd_disk_wal_fsync_duration_seconds_count)`
      # returned no series, and the only etcd_* metrics present were
      # etcd_request_duration_*, which the apiserver emits about its own calls
      # rather than etcd about its disk. kubeadm binds --listen-metrics-urls to
      # 127.0.0.1:2381, so nothing off the master could reach it;
      # stacks/rbac/modules/rbac/etcd-tuning.tf now adds the node IP alongside
      # loopback.
      #
      # Why it matters: keeping etcd on the shared 7200rpm HDD was explicitly
      # risk-accepted on 2026-09-03 (bead code-oflt), and measurement is the
      # compensating control. wal_fsync and backend_commit p99 are the two
      # numbers that show the spindle hurting, and they are what would explain
      # the ~4 kube-controller-manager restarts a day this cluster sees.
      #
      # role: node rather than a hardcoded address so a renumbered control
      # plane does not silently stop being scraped. Plain HTTP is correct here:
      # :2381 serves /metrics and /health only, never the client API, which
      # stays on https://127.0.0.1:2379 behind mTLS.
      - job_name: etcd
        kubernetes_sd_configs:
          - role: node
        relabel_configs:
          # `labelpresent`, not the label itself. node-role.kubernetes.io/
          # control-plane carries an EMPTY value on the master, and a node
          # without the label also reads as empty, so keeping on the label
          # value would match every node in the cluster and scrape :2381 on
          # five workers that are not running etcd.
          - action: keep
            regex: "true"
            source_labels:
              - __meta_kubernetes_node_labelpresent_node_role_kubernetes_io_control_plane
          - action: replace
            regex: (.+)
            replacement: $1:2381
            source_labels:
              - __meta_kubernetes_node_address_InternalIP
            target_label: __address__
          - action: replace
            source_labels:
              - __meta_kubernetes_node_name
            target_label: node
          - action: replace
            source_labels:
              - __meta_kubernetes_node_name
            target_label: instance
      - job_name: kubernetes-pods-slow
        honor_labels: true
        scrape_interval: 5m
        scrape_timeout: 30s
        kubernetes_sd_configs:
          - role: pod
        relabel_configs:
          - action: keep
            regex: true
            source_labels:
              - __meta_kubernetes_pod_annotation_prometheus_io_scrape_slow
          - action: replace
            regex: (https?)
            source_labels:
              - __meta_kubernetes_pod_annotation_prometheus_io_scheme
            target_label: __scheme__
          - action: replace
            regex: (.+)
            source_labels:
              - __meta_kubernetes_pod_annotation_prometheus_io_path
            target_label: __metrics_path__
          - action: replace
            regex: (\d+);(([A-Fa-f0-9]{1,4}::?){1,7}[A-Fa-f0-9]{1,4})
            replacement: '[$2]:$1'
            source_labels:
              - __meta_kubernetes_pod_annotation_prometheus_io_port
              - __meta_kubernetes_pod_ip
            target_label: __address__
          - action: replace
            regex: (\d+);((([0-9]+?)(\.|$)){4})
            replacement: $2:$1
            source_labels:
              - __meta_kubernetes_pod_annotation_prometheus_io_port
              - __meta_kubernetes_pod_ip
            target_label: __address__
          - action: labelmap
            regex: __meta_kubernetes_pod_annotation_prometheus_io_param_(.+)
            replacement: __param_$1
          - action: labelmap
            regex: __meta_kubernetes_pod_label_(.+)
          - action: replace
            source_labels:
              - __meta_kubernetes_namespace
            target_label: namespace
          - action: replace
            source_labels:
              - __meta_kubernetes_pod_name
            target_label: pod
          - action: drop
            regex: Pending|Succeeded|Failed|Completed
            source_labels:
              - __meta_kubernetes_pod_phase
          - action: replace
            source_labels:
              - __meta_kubernetes_pod_node_name
            target_label: node
  # prometheus.yml:
  # storage:
  # tsdb:
  #   # no_lockfile: true
  #   # max_blocks_in_cache: 100000
  #   # max_lookback_duration: 0s
  #   # min_block_duration: 2h
  #   # retention: 15d
  #   # chunk_encoding: 1
  #   # chunk_range: 1h
  #   # max_chunks_to_persist: 4800
  #   # chunks_to_persist: 4800
  #   cache:
  #     entries: 5000
  #   head:
  #     chunk_bytes: 1048576
  #   # wal:
  #     # compressions: 1
  #     # flush_after_seconds: 30
  #     # segment_size: 1073741824
  #   series_file:
  #     # no_sync: true
  #     # max_concurrent_writes: 256
  #     # block_size: 262144
  #     cache:
  #       max_size: 1073741824

  #   alertingaaa:
  #     alertmanagers:
  #       - static_configs:
  #           targets: "alertmanager.viktorbarzin.lan"
  alerting_rules.yml:
    groups:
      # Opportunistic workers (ADR-0045, GLOSSARY.md): nodes such as dell-worker
      # that are offline for days by design. They carry the label
      # node-role.viktorbarzin.me/opportunistic=true, which kube-state-metrics
      # exports on kube_node_labels and the kubernetes-nodes scrape copies onto
      # its targets. Viktor's decision: no node-down alert for them and no alert
      # for being offline too long. The node rules below leave them out with
      # `unless on(node) kube_node_labels{label_node_role_viktorbarzin_me_opportunistic="true"}`.
      # The record below counts DaemonSet pods that are not Ready on such a node,
      # so the per-DaemonSet rules (DaemonSetMissingPods, CalicoNodeNotReady)
      # can subtract them. DaemonSet pods tolerate the unreachable taint, so
      # they stay bound to an offline node and count as not Ready.
      - name: Opportunistic nodes
        rules:
          - record: opportunistic_node:daemonset_pods_not_ready:count
            expr: |
              count by (namespace, daemonset) (
                label_replace(kube_pod_info{created_by_kind="DaemonSet"}, "daemonset", "$1", "created_by_name", "(.+)")
                and on(node) kube_node_labels{label_node_role_viktorbarzin_me_opportunistic="true"}
                unless on(namespace, pod) (kube_pod_status_ready{condition="true"} == 1)
              )
          # DaemonSet pods not Ready on a node in planned maintenance: cordoned
          # (kured's drain-reboot cordons before shutdown and uncordons once the
          # kubelet is back) or whose kubelet started under 10 min ago. kured
          # uncordons before calico-node finishes its init containers, so the
          # pod stays not Ready for 1-3 min AFTER the uncordon, where the
          # Alertmanager inhibition (source NodeMaintenanceInProgress) no longer
          # covers it. 2026-12-10: node1's kured reboot kept calico-node not
          # Ready 07:08:40-07:15:10 (6.5 min), past CalicoNodeNotReady's 5m.
          # Over 30 days every reboot-day showed 6-18 min of not-ready calico;
          # with this record subtracted only non-reboot episodes remain (one,
          # 6 min, 2026-12-06). Opportunistic nodes are left out here because
          # the record above already counts them. A forgotten cordon is caught
          # by NodeCordonedTooLong (2h).
          - record: maintenance_node:daemonset_pods_not_ready:count
            expr: |
              count by (namespace, daemonset) (
                label_replace(kube_pod_info{created_by_kind="DaemonSet"}, "daemonset", "$1", "created_by_name", "(.+)")
                and on(node) (
                  (kube_node_spec_unschedulable == 1)
                  or on(node) label_replace((time() - process_start_time_seconds{job="kubernetes-nodes"}) < 600, "node", "$1", "instance", "(.+)")
                )
                unless on(node) kube_node_labels{label_node_role_viktorbarzin_me_opportunistic="true"}
                unless on(namespace, pod) (kube_pod_status_ready{condition="true"} == 1)
              )
      # GPU VRAM budget (ADR-0016). The post-mortem 2026-06-02 follow-up — alert
      # on GPU free-VRAM — finally built. Physical T4 = 15360 MiB; free =
      # physical - sum(gpu_pod_memory_used_bytes) (the host-PID exporter gauge).
      - name: GPU VRAM
        rules:
          - alert: GPUVRAMLow
            # keep_firing_for: free VRAM crosses the threshold as tenants load
            # and unload models, producing 4 fire/resolve pairs of exactly 5m
            # each in 7 days (measured 2026-08-10) for one oversubscription
            # episode.
            # Threshold raised 1024 -> 2048 on 2026-08-31: it sat BELOW the
            # watchdog's 1536 MiB emergency floor, so the notification arrived
            # only after the guard had already intervened. Above the floor it is
            # a warning that the card is filling, which is what it was for.
            expr: (15360 * 1024 * 1024 - sum(gpu_pod_memory_used_bytes)) / 1024 / 1024 < 2048 and on() (time() - process_start_time_seconds{job="prometheus"}) > 900
            for: 10m
            keep_firing_for: 1h
            labels:
              severity: warning
            annotations:
              summary: "GPU free VRAM {{ $value | printf \"%.0f\" }} MiB (<2048) — T4 filling up. The gpu-vram-watchdog recycles the biggest over-budget tenant once something is actually blocked (Pending on gpumem, or GpuCudaOom firing). See ADR-0016."
          - alert: GPUVRAMTelemetryDown
            expr: absent(gpu_pod_memory_used_bytes)
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "GPU VRAM telemetry (gpu-pod-exporter) absent 15m — the free-VRAM alert AND the watchdog are blind to per-pod usage."
          - alert: GPUVRAMWatchdogDown
            expr: kube_deployment_status_replicas_available{namespace="nvidia", deployment="gpu-vram-watchdog"} < 1
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "gpu-vram-watchdog has no available replica for 15m — runtime VRAM enforcement (over-budget recycle) is OFF. Budget still scheduler-enforced."
          # A tenant sustained ABOVE its declared viktorbarzin.me/gpumem seat.
          # The gpu-vram-watchdog already sees this and deliberately allows it
          # while nothing is blocked (ADR-0016) — correct behaviour that
          # produces log lines and no signal, which is how claude-memory sat
          # 2,314 MiB over its seat for a day before anyone noticed (infra#85).
          #
          # min_over_time on the LHS means EVERY sample in the window must be
          # over, so a single burst cannot fire it and the watchdog's deliberate
          # burst tolerance is preserved. Summed per POD because
          # gpu_pod_memory_used_bytes is PER-PROCESS and a pod can run several —
          # reading one series is exactly the trap that hid the incident.
          #
          # 1536 MiB, no per-tenant exceptions (Viktor, 2026-09-02): it clears
          # immich-ml's tolerated plateau by 488 MiB and would have caught the
          # claude-memory incident by 778. A tighter threshold needs an
          # exception list, and a stale exception list is how a real alert gets
          # tuned out.
          - alert: GPUTenantOverSeatSustained
            expr: |
              min_over_time(
                (sum by (namespace, pod) (gpu_pod_memory_used_bytes) / 1024 / 1024)[45m:2m]
              )
              - on(namespace, pod) group_left()
              sum by (namespace, pod) (kube_pod_container_resource_limits{resource="viktorbarzin_me_gpumem"})
              > 1536
            for: 5m
            labels:
              severity: warning
              subsystem: gpu
            annotations:
              summary: "{{ $labels.namespace }}/{{ $labels.pod }} has been >1.5 GiB over its gpumem seat for 45m"
              description: "Sustained overshoot of the declared viktorbarzin.me/gpumem budget, so the seating chart no longer describes the card. The watchdog only acts under contention, so this stays invisible until something is starved. Check whether the tenant genuinely needs a bigger seat or whether its allocator is at fault — an onnxruntime CUDA arena left on the default kNextPowerOfTwo strategy doubles on demand and never returns memory, which is what caused infra#85. See docs/adr/0016-gpu-vram-extended-resource-budget.md."
      # Memory recall. Nothing watched this path until 2026-09-01, which is how a
      # 6.5% silent-loss rate ran for seven weeks: the server never errored, the
      # per-turn hook gave up at 6s, and the only record was a log file on one
      # workstation. The histogram had existed since 2026-07-11 with no rule reading it.
      # claude-memory recall. ALL memory alerts live in this one group on purpose:
      # they were split across here and the catch-all group below until 2026-09-01,
      # which is how a duplicate MemoryRecallErrors and MemoryEmbedWriteFailing got
      # added without anyone noticing the originals.
      #
      # Traffic is ~4 recalls/hour, so every latency rule here needs a long window
      # AND a volume guard. A 10m window contains 0-1 requests and its p95 is
      # whatever that one request did.
      - name: Memory recall
        rules:
          - alert: MemoryRecallLatencyHigh
            # The recall hook aborts at 6s; sustained slowness silently drops
            # injected memories from prompts. p90 over 6h, guarded on >=20 samples
            # so a quiet night cannot produce a quantile out of two data points.
            # Measured 2026-09-01 after the GPU migration: p90/6h = 1.05s, of which
            # ~30ms is the embed and ~210ms the lexical OR-broaden.
            expr: histogram_quantile(0.9, sum by (le) (rate(memory_recall_seconds_bucket[6h]))) > 2.5 and on() sum(increase(memory_recall_seconds_count[6h])) >= 20
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "claude-memory recall p90 {{ $value | printf \"%.2f\" }}s over 6h (>2.5s) — approaching the 6s hook timeout, past which sessions lose their memories silently."
          - alert: MemoryEmbedCpuFallback
            # A non-zero rate means the GPU path is degraded and the CPU provider is
            # carrying query embedding. Recall still works, which is the point of the
            # fallback, but nothing else would say the T4 stopped serving.
            expr: sum(rate(memory_embed_fallbacks_total[15m])) > 0
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Memory query embedding is falling back to CPU — the CUDA provider is failing at inference. Recall is degraded, not down. Check the claude-memory pod and GPU VRAM."
          - alert: MemoryRecallErrors
            # The audit's silent-failure class: recall handlers raising (was the
            # tsquery-500 that cost ~11%% of prompts their memories, unnoticed).
            expr: increase(memory_recall_errors_total[15m]) > 0
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "claude-memory recall handlers are raising (see surface label) — sessions silently losing recall"
          - alert: MemoryEmbedWriteFailing
            expr: increase(memory_embed_write_total{status="failed"}[30m]) > 3
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "claude-memory embed-on-write failing repeatedly — new memories invisible to the dense leg"
          - alert: MemoryEmbeddingsPending
            # A memory stored without an embedding is invisible to dense recall FOREVER —
            # nothing retries it, so the row silently stays lexical-only. That is why the
            # threshold is >0 rather than the >100 this rule carried until 2026-09-01: a
            # permanent hole of 20 memories is the same failure as one of 200, and the
            # 6h/>100 form could not see it.
            #
            # embed-on-write is async, so a brief non-zero reading is normal; 2h is not.
            # This gauge is what verified the 2026-09-01 backfill (10,892 of 10,892).
            expr: memory_embeddings_pending > 0
            for: 2h
            labels:
              severity: warning
            annotations:
              summary: "{{ $value | printf \"%.0f\" }} memories have no embedding and are invisible to dense recall. Nothing retries them; re-embed with scripts/reembed.py (dense leg off for the duration) or find why embed-on-write is failing."
          - alert: MemoryRecallTelemetryDown
            # The failure this whole group exists to prevent: losing sight of recall.
            expr: absent(memory_recall_seconds_count)
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "claude-memory recall telemetry absent 30m — the latency and fallback alerts above are blind."
      # Agent pool simulated plan limits (specs/003-agent-pool, limits.*;
      # docs/architecture/agent-pool.md). The Pool's collector prices every
      # request at Anthropic's list price (agent_pool_list_usd_total) and
      # serves the plan limits and each client's plan from
      # stacks/agent-pool/main.tf (local.plans, local.client_plans). Nothing
      # is enforced: the alert only says a client would have hit its plan.
      # increase() is summed over pod series, so a collector restart loses
      # nothing already scraped.
      - name: Agent pool
        rules:
          - record: agent_pool:list_usd:window
            expr: sum by (client) (increase(agent_pool_list_usd_total[5h]))
            labels:
              window: 5h
          - record: agent_pool:list_usd:window
            expr: sum by (client) (increase(agent_pool_list_usd_total[7d]))
            labels:
              window: 7d
          # The limit each client is held to, per window: its plan's limit.
          # A plan without a window (Ultra has no 5h) yields no series there.
          - record: agent_pool:client_limit_usd
            expr: |
              (max by (client, plan) (agent_pool_client_plan) * on(plan) group_left(window) max by (plan, window) (agent_pool_plan_limit_usd{window="5h"}))
              or
              (max by (client, plan) (agent_pool_client_plan) * on(plan) group_left(window) max by (plan, window) (agent_pool_plan_limit_usd{window="7d"}))
          - record: agent_pool:plan_used:ratio
            expr: agent_pool:list_usd:window / on(client, window) group_left(plan) agent_pool:client_limit_usd
          # info: a simulation, not a fault, so the alert fixer leaves it alone.
          - alert: AgentPoolPlanLimit
            expr: agent_pool:plan_used:ratio > 1
            for: 10m
            labels:
              severity: info
            annotations:
              summary: "{{ $labels.client }} would have hit a {{ $labels.plan }} plan's {{ $labels.window }} limit: {{ $value | humanizePercentage }} used (simulated)"
              description: "List-price spend through the Pool over the rolling {{ $labels.window }} window is past the estimated {{ $labels.plan }} limit in stacks/agent-pool/main.tf (local.plans; estimates, +-50%). Nothing was blocked. Per model: homelab claude-sessions sql \"SELECT model, round(sum(list_usd),2) usd FROM claude.pool_requests WHERE client='{{ $labels.client }}' AND ts > now() - INTERVAL {{ if eq $labels.window \"5h\" }}5 HOUR{{ else }}7 DAY{{ end }} GROUP BY model ORDER BY usd DESC\". Dashboard: Grafana, Agent pool limits."
          # The daily agent-pool-model-watch CronJob asks Anthropic, with the
          # Pool's setup token, for each model in local.watch_models
          # (stacks/agent-pool/main.tf) and pushes 1 once it answers. info:
          # news for Viktor, nothing broken.
          - alert: AgentPoolModelAvailable
            expr: max by (model) (agent_pool_model_available) == 1
            labels:
              severity: info
            annotations:
              summary: "{{ $labels.model }} now answers on the Pool's Agent subscription"
              description: "Move {{ $labels.model }} from local.watch_models to local.claude_models in stacks/agent-pool/main.tf (with its thinking block) so the Pool serves it, then apply. Bare 'opus'/'sonnet' callers move to it on their own once it is listed. docs/architecture/agent-pool.md, row Claude models."
          - alert: AgentPoolMetricsAbsent
            expr: absent(up{job="kubernetes-pods", namespace="agent-pool"} == 1)
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "Agent pool collector metrics have been missing for 30m: the plan-limit simulation is blind"
              description: "Prometheus cannot scrape the usage-collector sidecar on :9108. kubectl -n agent-pool logs deploy/agent-pool -c usage-collector; the NetworkPolicy agent-pool-ingress must admit the monitoring namespace on 9108."
      # chrome-service browser pool (broker + FleetView + worker pods). The
      # broker exposes browser_* gauges (job=kubernetes-pods). A CPU-wedged worker
      # is the 6.5h-swiftshader class — the CPU limit caps it at 4 cores and the
      # 60m activeDeadline reaps it; this fires well before that so it's visible.
      - name: Chrome Pool
        rules:
          - alert: ChromePoolBrokerDown
            expr: kube_deployment_status_replicas_available{namespace="chrome-service", deployment="chrome-broker"} < 1
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "chrome-broker has no available replica for 5m — the browser pool can't hand out sessions (homelab browser falls back to the master)."
          - alert: ChromeWorkerWedged
            expr: sum by (pod) (rate(container_cpu_usage_seconds_total{namespace="chrome-service", pod=~"chrome-worker.*"}[5m])) > 3
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Pool worker {{ $labels.pod }} pegging >3 cores for 10m — the wedged-browser signature. CPU limit caps it at 4; the 60m activeDeadline (bare) / broker reaper (warm) will recycle it."
          - alert: ChromePoolSeedExportFailing
            expr: increase(browser_seed_export_errors_total{namespace="chrome-service"}[15m]) > 0
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "chrome-broker storage_state seed export from the master is failing (>0 errors/15m) — pool sessions can't inherit logged-in cookies. Check the master browser + CDP."
          - alert: ChromePoolQuotaExhausted
            expr: kube_resourcequota{namespace="chrome-service", resource="count/pods", type="used"} / kube_resourcequota{namespace="chrome-service", resource="count/pods", type="hard"} > 0.9
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "chrome-service pod quota >90% used for 10m — the pool may be unable to burst new workers. Raise the chrome-pool ResourceQuota or investigate leaked sessions."
      # Added 2026-09-06 alongside retiring the 117-range Meta blocklist. That
      # removed a control that was demonstrably working (it was stopping ~99
      # requests/hour at the moment of removal) before its Cloudflare
      # replacement had been proven, so these exist to make the crawl visible
      # if it returns rather than discovering it from an outage.
      #
      # Thresholds are ratios against each series' own recent baseline, not
      # absolute numbers, because normal volume here varies by two orders of
      # magnitude between hosts.
      - name: Scrape and traffic anomalies
        rules:
          # TerminalApiAuthFailure moved to the Loki ruler (loki.tf, "Terminal
          # Lobby API") on 2026-10-07: with the source-IP allowlist gone,
          # scanners get 401s for sending no token, and only the services' own
          # log line separates those from a caller whose token stopped working.
          - alert: TerminalApiBlockedSurge
            # Requests refused before auth (CrowdSec ban or AppSec, 403) at a
            # sustained rate: someone found the hostname and is hammering it.
            expr: |
              sum(rate(traefik_router_requests_total{router=~"terminal-terminal-api-.*", code="403"}[5m])) > 1
            for: 10m
            labels:
              severity: warning
              lane: security
            annotations:
              summary: "terminal-api is refusing {{ $value | printf \"%.1f\" }} req/s (403) for 10m. CrowdSec is refusing them; check the sources in the traefik access log and `cscli decisions list` in the crowdsec LAPI pod."
          - alert: ScrapeVolumeAnomaly
            # Whole-edge request rate against its own 6h average. The 2026-09-02
            # Meta crawl ran 9,300-11,000 req/hour on top of a ~10 req/s
            # baseline, so a sustained 3x is comfortably above noise while still
            # catching a crawl of that size. The >2 req/s floor stops a quiet
            # night (where 3x of almost nothing is still almost nothing) from
            # paging.
            #
            # 2026-12-19: load-test routes (`*-load-test-*`) and the
            # error-pages service excluded. A load-test route admits only the
            # devvm, for a deliberate test (wrongmove/wrongmove-load-test-devvm,
            # stacks/real-estate-crawler/wrongmove-load-test-window.tf). The
            # 05:13 UTC run sent 52-70 req/s to it against an 8.5 req/s 6h
            # average, half of them 503, and each 503 went through the
            # error-pages middleware as a second request (39 req/s), so the
            # edge read 114 req/s and this fired on the test alone. Error-pages
            # requests always repeat one already counted on its origin
            # service, so a crawl still shows on that service. Over the 7 days
            # to 2026-12-19 the unfiltered expression held in 13 five-minute
            # samples, the filtered one in 5; the filtered peak ratio is 4.6x.
            expr: |
              sum(rate(traefik_service_requests_total{service!~".*-load-test-.*|.*error-pages.*"}[5m]))
                > 3 * avg_over_time(sum(rate(traefik_service_requests_total{service!~".*-load-test-.*|.*error-pages.*"}[5m]))[6h:5m])
              and sum(rate(traefik_service_requests_total{service!~".*-load-test-.*|.*error-pages.*"}[5m])) > 2
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Edge request rate {{ $value | printf \"%.1f\" }}/s is over 3x its 6h average for 15m — possible scrape or crawl. Check `homelab logs query` for a single host or user-agent dominating."
          # ForgejoCrawlSurge was removed 2026-11-09. Since the 2026-10-16
          # Anubis fold its service counter covers only the backend, which
          # internal clients dominate, and a residential-proxy crawl adds about
          # 0.03 req/s to it. Forgejo crawls are now alerted on from the access
          # log: ForgejoFilterCrawlReachingBackend and ForgejoExternalClientSurge
          # in loki.tf, group "Forgejo crawl".
          - alert: EdgeBlockSurge
            # A sustained 403 rate means something is being refused in volume,
            # which is the signature of a crawl meeting CrowdSec or the edge.
            # Useful even when total volume looks normal, because blocked
            # requests are cheap and may not move the aggregate.
            #
            # READS THE ENTRYPOINT COUNTER, NOT THE SERVICE ONE, and that is the
            # whole alert. Until 2026-09-10 this was
            # sum(rate(traefik_service_requests_total{code="403"}[5m])) > 1 and
            # it could never fire: a CrowdSec 403 is issued by the `crowdsec`
            # middleware on the websecure ENTRYPOINT, so the request is refused
            # before any service is selected and the per-service counter never
            # increments. Measured over the 24h that contained the 2026-09-09
            # crawl:
            #   traefik_service_requests_total{code="403"}      max 0.008 req/s
            #   traefik_entrypoint_requests_total{code="403"}   max 147 req/s
            # The old threshold of 1 sat 120x above the service counter's
            # 24-hour maximum, so an alert written to catch bulk blocking read
            # as coverage in the alert list while being structurally incapable
            # of firing.
            #
            # THRESHOLD from the entrypoint counter's own distribution over that
            # same 24h: p50 2.5, p90 10.4, p99 79.1, max 147 req/s. 30 sits
            # about 3x above p90 and well under the crawl, and `for: 10m` keeps
            # a brief burst of auth 403s from paging. Note the entrypoint
            # counter includes ordinary application 403s, which is why the floor
            # is 30 rather than the 1 that suited a counter reading near zero.
            expr: sum(rate(traefik_entrypoint_requests_total{code="403"}[5m])) > 30
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "{{ $value | printf \"%.1f\" }} req/s being refused with 403 for 10m — something is being blocked in bulk. Identify it before deciding whether the block is right."

          - alert: DistributedCrawlDetected
            # The direct signal, added 2026-09-10. Every other crawl alert here
            # infers a crawl from a traffic SHAPE (a rate over its own average,
            # a 403 volume) and therefore needs a threshold that trades misses
            # against false alarms. This one reports that the detector itself
            # fired, so it needs no tuning and does not move when traffic does.
            #
            # (The paragraph that stood here claimed "cs_alerts is a LAPI
            # counter labelled by scenario". That single wrong word was the
            # whole bug — see the correction note below the threshold.)
            #
            # `> 0` is deliberate and is not a placeholder. An overflow of
            # viktor/distributed-crawl-range means 30 distinct addresses inside
            # one registered prefix hit us inside the leak window, which does
            # not happen to legitimate traffic: measured over three windows of
            # real traffic on 2026-09-09, legitimate netblocks showed 2-3
            # distinct addresses and crawler ranges 27-338. `for: 10m` requires
            # the crawl to be sustained rather than a single burst.
            #
            # It stays firing for as long as the crawl runs, which is intended.
            # A crawl in its fourth hour is still a crawl, and the resolve is
            # the useful part: it says the thing stopped.
            # CORRECTED 2026-09-16. The expression below used to be
            #   max by (reason) (rate(cs_alerts{reason=~"viktor/.*crawl.*"}[10m])) > 0
            # and the comment above called cs_alerts a counter. It is not:
            #
            #   # HELP cs_alerts Number of alerts (excluding CAPI).
            #   # TYPE cs_alerts gauge
            #
            # It is a cumulative gauge of the LAPI's lifetime alert count. All
            # three replicas read the same flat value (1,628 when this was
            # found), so rate() over it produces a number with no physical
            # meaning, and `> 0` trips whenever the gauge last stepped rather
            # than while a crawl runs. Measured 2026-09-16: the rule reported
            # 13.60 "alerts/s" and 175,039 alerts over 6h while `cscli
            # decisions list --scope Range` had NO active decisions, the
            # entrypoint 403 rate was 0.08 req/s and the busiest service in the
            # cluster was a Tuya bridge at 1.06 req/s. There was no crawl.
            #
            # THIS IS THE THIRD ALERT IN THIS FAMILY TO READ THE WRONG SERIES.
            # EdgeBlockSurge read the per-service 403 counter when a CrowdSec
            # 403 only ever increments the entrypoint counter, and the captcha
            # remediation diverted four scenarios to a decision nothing
            # enforces. In all three the metrics looked like coverage. When
            # writing a CrowdSec alert, check the metric TYPE at the exporter
            # (`wget -qO- 127.0.0.1:6060/metrics | grep "# TYPE <name>"`) before
            # putting rate() around it; promtool validates syntax, not
            # semantics, so nothing else will catch this.
            #
            # cs_bucket_overflowed_total IS a genuine counter, and it is the
            # agent-side signal — the agent is where detection happens, so an
            # overflow means the scenario actually fired. It became scrapeable
            # on 2026-09-10 (job crowdsec-agent; the pre-existing `crowdsec`
            # job keeps only type=lapi pods).
            #
            # THRESHOLD, from the real distribution rather than a guess. The
            # crawl of 2026-09-13/14 ran for ~38 hours and its hourly overflow
            # counts for viktor/distributed-crawl-range were:
            #     67h..29h before 2026-09-16 17:00: 2,8,16,7,14,14,18,13,6,5,3,
            #                                       1,16,16,13,18,14,18,19,17,
            #                                       17,12,11,7
            # i.e. sustained 13-19/hr with a 19/hr peak, and 0 in every hour
            # outside it. Quiet is a flat zero, so 5/hr sits in an empty gap:
            # it catches the whole window and cannot be reached by background.
            # For contrast crowdsecurity/http-crawl-non_statics, the generic
            # scenario, peaked at 7.5/hr on an ordinary day — which is why this
            # rule scopes to viktor/* and not to every crawl scenario.
            #
            # sum() not max(): cs_bucket_overflowed_total is per-AGENT and each
            # agent parses only the traefik pod on its own node, so the crawl
            # appears on whichever agent holds the access log. Summing is
            # correct here, unlike the LAPI series where all replicas duplicate.
            # job="crowdsec-agent" keeps out the crowdsec-shadow instance
            # (stacks/crowdsec shadow.tf), which counts what the home address
            # would trigger and bans nothing.
            expr: sum(rate(cs_bucket_overflowed_total{job="crowdsec-agent", name=~"viktor/.*crawl.*"}[1h])) * 3600 > 5
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "A distributed crawl is in progress: {{ $value | printf \"%.0f\" }} viktor/*crawl* bucket overflows per hour (background is 0, a real crawl sustains 13-19). `cscli decisions list --scope Range` shows which prefixes are banned."

      - name: R730 Host
        rules:
          - alert: HighCPUTemperature
            expr: node_hwmon_temp_celsius{instance="pve-node-r730"} * on(chip) group_left(chip_name) node_hwmon_chip_names{instance="pve-node-r730"} > 75
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "CPU temp: {{ $value | printf \"%.0f\" }}°C (threshold: 75°C)"
          # sdb is the 1 TB Samsung 850 EVO — a consumer drive at ~28.5% of its
          # rated 150 TBW and effectively idle (0.1 GB written in 24h). This is
          # a WEAR canary, not a performance one: an SSD does not care about
          # 2 MB/s, but 2 MB/s sustained is 173 GB/day, which would consume the
          # remaining endurance in under two years. If it fires, something new
          # started writing here and that is worth knowing before it eats the
          # drive.
          - alert: SSDHighWriteRate
            expr: rate(node_disk_written_bytes_total{job="proxmox-host", device="sdb"}[2m]) / 1024 / 1024 > 2 and on() (time() - process_start_time_seconds{job="prometheus"}) > 900 # sdb is SSD; value in MB
            for: 10m
            labels:
              severity: info
            annotations:
              summary: "SSD write rate: {{ $value | printf \"%.1f\" }} MB/s sustained (threshold 2 MB/s ≈ 173 GB/day — this drive is a wear budget, not a workhorse)"

          # ---------------------------------------------------------------
          # sdc — the 2x12 TB RAID1 spindle that carries pve-root, swap, every
          # VM disk, the whole Proxmox-CSI PVC fleet, etcd and /srv/nfs. It is
          # the shared resource on this host, so its saturation is felt by
          # everything at once.
          #
          # Thresholds are anchored to MEASURED 7-day distributions taken
          # 2026-08-16, each set at or just above p99 so that firing means
          # "unusual" rather than "a busy Tuesday":
          #     write MB/s      p50 2.6   p95 7.9    p99 16.3   max 39.6
          #     read  MB/s      p50 0.3   p95 65.5   p99 88.9   max 114.1
          #     IOPS            p50 254   p95 1198   p99 1515   max 2212
          #     util %          p50 4.8   p95 71.8   p99 81.4   max 88.2
          #     read latency    p50 7.5ms p95 22.9ms p99 92.7ms
          # Re-derive these if the workload changes materially — a threshold
          # copied from someone else's disk is worse than no threshold.
          #
          # Two of these are the SYMPTOM (latency, saturation) and are warnings;
          # the rest are VOLUME and are info. An inhibit rule stops the volume
          # ones notifying while the device is already known to be saturated —
          # they would only be restating the same event.
          # ---------------------------------------------------------------

          # The signal that actually correlates with "the homelab feels slow".
          # Reads are the part the PERC write-back cache cannot absorb, so this
          # is the closest thing to a user-visible latency SLI on this host.
          # Guarded on a real read rate (>20 IOPS) so a single slow read on an
          # otherwise idle device cannot trip it.
          # Also covers sdd, the 600GB 10K SAS RAID1 (VG sas) added 2026-11-03,
          # which takes hot volumes off sdc. Same 50 ms bar: a 10K pair should
          # sit well under it, so firing there means the pair is overloaded.
          - alert: HDDReadLatencyHigh
            expr: |
              (1000 * rate(node_disk_read_time_seconds_total{job="proxmox-host", device=~"sdc|sdd"}[5m])
                / clamp_min(rate(node_disk_reads_completed_total{job="proxmox-host", device=~"sdc|sdd"}[5m]), 1) > 50)
              and (rate(node_disk_reads_completed_total{job="proxmox-host", device=~"sdc|sdd"}[5m]) > 20)
              and on() (time() - process_start_time_seconds{job="prometheus"}) > 900
            for: 15m
            keep_firing_for: 1h
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.device }} read latency {{ $value | printf \"%.0f\" }} ms (threshold 50 ms; sdc's normal p95 is 23 ms) — everything on this array is waiting"

          # Device pinned. Above p99 (81%), so this is genuine saturation
          # rather than the nightly housekeeping window.
          # sdd skips the nightly-chain dump window. Since 2026-11-03 every
          # database (pg-cluster-v18, mysql-v26, immich-pg) and Garage live on
          # sdd, and nightly-chain (scripts/nightly-chain.sh, 00:00 UTC) dumps
          # them three at a time, so sdd is pinned by design for the first
          # ~40 min of every night: avg busy 00:05-00:25 UTC was 0.53 and 0.56
          # on 11-27/12-01, 0.97 on 12-04, 0.93/0.92/0.90 on 12-09/10/11, and
          # the alert fired at 00:19 on 12-11 while postgresql-backup,
          # mysql-backup and garage-backup ran together. The mask needs
          # nightly_chain_running == 1 from the Pushgateway AND a chain start
          # under 2 h ago, so a chain that dies without pushing running=0
          # cannot hide sdd for longer than that. sdc keeps no mask: its
          # threshold already sits above its housekeeping p99. Daytime sdd
          # saturation (wrongmove/dawarich cache misses) still fires, and
          # HDDReadLatencyHigh still covers sdd during the window.
          - alert: HDDSaturated
            expr: |
              (rate(node_disk_io_time_seconds_total{job="proxmox-host", device=~"sdc|sdd"}[5m]) * 100 > 85
                unless on(device) (label_replace(vector(1), "device", "sdd", "", "")
                  and on() (max(nightly_chain_running{job="nightly-chain"}) == 1)
                  and on() (time() - max(nightly_chain_last_start_timestamp{job="nightly-chain"}) < 7200)))
              and on() (time() - process_start_time_seconds{job="prometheus"}) > 900
            for: 15m
            keep_firing_for: 1h
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.device }} {{ $value | printf \"%.0f\" }}% busy (threshold 85%; sdc's p99 is 81%) — no headroom left on this array"

          # IOPS is the binding constraint on a 7200 rpm pair, more than
          # bandwidth is: 1600 random IOPS is far past what the spindles can
          # actually service, so the queue is building somewhere.
          - alert: HDDHighIOPS
            expr: |
              (rate(node_disk_reads_completed_total{job="proxmox-host", device="sdc"}[5m])
                + rate(node_disk_writes_completed_total{job="proxmox-host", device="sdc"}[5m])) > 1600
              and on() (time() - process_start_time_seconds{job="prometheus"}) > 900
            for: 15m
            keep_firing_for: 30m
            labels:
              severity: info
            annotations:
              summary: "sdc {{ $value | printf \"%.0f\" }} IOPS (threshold 1600; p99 is 1515)"

          - alert: HDDHighReadRate
            expr: rate(node_disk_read_bytes_total{job="proxmox-host", device="sdc"}[5m]) / 1024 / 1024 > 90 and on() (time() - process_start_time_seconds{job="prometheus"}) > 900
            for: 15m
            keep_firing_for: 30m
            labels:
              severity: info
            annotations:
              summary: "sdc read rate {{ $value | printf \"%.1f\" }} MB/s (threshold 90 MB/s; p99 is 89)"

          # Was 10 MB/s for 20m, which sat between p95 (7.9) and p99 (16.3) and
          # so needed 20 unbroken minutes in the top few percent — it never
          # fired once in 30 days, through the whole period sdc was the
          # documented bottleneck. Moved to just above p99 with a shorter `for`,
          # so it stays quiet in normal operation but can actually trip.
          - alert: HDDHighWriteRate
            expr: rate(node_disk_written_bytes_total{job="proxmox-host", device="sdc"}[5m]) / 1024 / 1024 > 20 and on() (time() - process_start_time_seconds{job="prometheus"}) > 900 # sdc is 11TB HDD; value in MB
            for: 15m
            keep_firing_for: 30m
            labels:
              severity: info
            annotations:
              summary: "sdc write rate {{ $value | printf \"%.1f\" }} MB/s (threshold 20 MB/s; p99 is 16)"

          # The rate alerts above all use a 5-minute window with a 15-minute
          # `for`, so they are blind to the failure mode that actually cost us:
          # a workload writing or reading steadily, all day, never spiking high
          # enough or long enough to trip a rate threshold. That is exactly how
          # sdc reached 464 GB written and 606 GB read per day with nothing
          # alerting. These two catch the daily total instead.
          #
          # Baselines when written (2026-08-16, 30d): 464 GB/day written,
          # 606 GB/day read. Both should now fall — MySQL, Redis and
          # paperless-ai were cut, and the nightly full vzdump (245 GB of reads)
          # went weekly. Thresholds are set above the EXPECTED post-change
          # steady state so they fire on a regression toward the old behaviour.
          # REVISIT once a full week of post-change data exists; if the new
          # baseline settles far below these, tighten them.
          - alert: HDDDailyWriteVolume
            expr: increase(node_disk_written_bytes_total{job="proxmox-host", device="sdc"}[24h]) / 1e9 > 600 and on() (time() - process_start_time_seconds{job="prometheus"}) > 900
            for: 30m
            labels:
              severity: info
            annotations:
              summary: "sdc wrote {{ $value | printf \"%.0f\" }} GB in 24h (threshold 600 GB; 30d baseline was 464, expected lower now)"

          - alert: HDDDailyReadVolume
            expr: increase(node_disk_read_bytes_total{job="proxmox-host", device="sdc"}[24h]) / 1e9 > 700 and on() (time() - process_start_time_seconds{job="prometheus"}) > 900
            for: 30m
            labels:
              severity: info
            annotations:
              summary: "sdc read {{ $value | printf \"%.0f\" }} GB in 24h (threshold 700 GB; 30d baseline was 606, expected lower now the nightly full image is weekly)"
          # 15-minute load above 80% of the host's CPU threads (Viktor,
          # 2026-12-08; 60% from 2026-10-19, which normal agent work crossed
          # daily). Until 2026-10-19 this read the 1-minute load against 50%,
          # which oscillated across the line (10 fire/clear cycles in 7 days,
          # 2026-08-10). load15 is
          # already smoothed, so a shorter keep_firing_for is enough to keep
          # one busy stretch as one episode. The inner count by (node, cpu)
          # collapses duplicate series left by a node-exporter relabel.
          - alert: HighSystemLoad
            expr: max by (node) (node_load15{instance="pve-node-r730"}) / count by (node) (count by (node, cpu) (node_cpu_seconds_total{instance="pve-node-r730", mode="idle"})) > 0.8
            for: 30m
            keep_firing_for: 1h
            labels:
              severity: info
            annotations:
              summary: "{{ $labels.node }} 15-minute load is {{ $value | humanizePercentage }} of its CPU threads (threshold: 80%)"
          # Host swap-out that reaches the disk. Until 2026-12-06 THP
          # defrag=defer+madvise let huge-page faults on QEMU's madvised guest
          # RAM run direct reclaim, which swapped guest pages to zram and then
          # the sdc spindle: about 10.6 GiB a day, load 50-75, IO pressure
          # 30-37%. THP off (playbooks/pve-host.yml, tag thp) and MemoryHigh=4G
          # on the bulk-copy units (2026-12-12) ended that.
          #
          # This watches writes to the swap LV pve/swap (on sdc) rather than all
          # page-out (node_vmstat_pswpout), since 2026-12-18. The two zram
          # devices (priority 100, 16 GiB) take page-out first, by design: a
          # zram swap-out costs no disk IO and a swap-in is a RAM copy. Only the
          # overflow to the LV stalls guests on sdc seeks. 30 days to 2026-12-18
          # at a 5m step: pswpout > 200 pages/s in 56 episodes (1.48% of the
          # time); LV writes > 200 pages/s (819200 B/s) in 20 (0.47%), and these
          # 20 include every harmful burst (12-12 00:49 at 11.2 MB/s, the
          # nightly 00:10 bursts of 12-02/05/09/10). From 12-13 to 12-18 the LV
          # wrote 0.0-0.01 GB a day while three zram-only bursts (up to 1294
          # pages/s, 2 GiB) ran with memory PSI 0 and swap-in ~0, and the old
          # rule paged for them. The dm-N name of the LV can change at boot, so
          # the join on node_disk_device_mapper_info picks it by name.
          # Swap-in alone stays quiet: it is old pages coming back. Causes to
          # check: zram full (zramctl), THP reverted, a VM added or resized past
          # the RAM KSM can cover, KSM stopped, a host bulk copy without a
          # MemoryHigh cap.
          - alert: ProxmoxHostSwapping
            expr: rate(node_disk_written_bytes_total{instance="pve-node-r730"}[10m]) * on(instance, device) group_left() node_disk_device_mapper_info{instance="pve-node-r730", name="pve-swap"} > 819200
            for: 10m
            keep_firing_for: 1h
            labels:
              severity: warning
            annotations:
              summary: "The Proxmox host is swapping {{ $value | humanize1024 }}B/s to the disk swap LV on sdc (threshold: 800 KiB/s, 200 pages/s). zram is full or bypassed."
              description: "Check zramctl and swapon --show on the host, cat /sys/kernel/mm/transparent_hugepage/enabled (must be [never]), grep -E 'compact_stall|allocstall|pswpout' /proc/vmstat, and KSM in /sys/kernel/mm/ksm/pages_sharing. Runbook: docs/runbooks/proxmox-host.md, zram and THP rows."
          # All host page-out, zram included: the early sign of RAM pressure
          # that ProxmoxHostSwapping (warning) used to page for. Info only, so
          # it shows on the alerts page but nobody is paged while zram has room.
          - alert: ProxmoxHostZramPageOut
            expr: rate(node_vmstat_pswpout{instance="pve-node-r730"}[10m]) > 200
            for: 10m
            keep_firing_for: 1h
            labels:
              severity: info
            annotations:
              summary: "The Proxmox host is paging out {{ $value | printf \"%.0f\" }} pages/s, into zram while it has room (threshold: 200)."
          # Proxmox host patching (Viktor, 2026-10-21). Debian security updates
          # install themselves; Proxmox packages and kernels wait for a monthly
          # supervised run (playbooks/pve-host.yml --tags pve-upgrade), and the
          # reboot that activates a new kernel is scheduled with Viktor. The
          # metrics come from host-patch-status on the host (textfile
          # collector, hourly). The *_since timestamps reset only when the
          # count reaches zero, so these read "30 days since the host was last
          # fully up to date", not "an update has waited 30 days". Runbook:
          # docs/runbooks/proxmox-host.md, "Monthly Proxmox updates".
          - alert: ProxmoxHostUpdatesWaiting
            expr: (time() - host_apt_upgrades_pending_since_timestamp_seconds{job="proxmox-host", origin="proxmox"}) / 86400 > 30
            for: 1h
            labels:
              severity: info
            annotations:
              summary: "Proxmox updates have waited {{ $value | printf \"%.0f\" }} days on the host: run the monthly upgrade (ansible-playbook -i playbooks/inventory.ini playbooks/pve-host.yml --tags pve-upgrade). Runbook: docs/runbooks/proxmox-host.md"
          - alert: ProxmoxHostRebootWaiting
            expr: (time() - host_reboot_required_since_timestamp_seconds{job="proxmox-host"}) / 86400 > 30
            for: 1h
            labels:
              severity: info
            annotations:
              summary: "The host has needed a reboot for {{ $value | printf \"%.0f\" }} days (a newer kernel is installed). Schedule it with Viktor: every VM stops. Runbook: docs/runbooks/proxmox-host.md"
          - alert: ProxmoxHostPatchStatusStale
            expr: (time() - host_patch_status_last_run_timestamp_seconds{job="proxmox-host"}) > 3 * 3600 or absent(host_patch_status_last_run_timestamp_seconds{job="proxmox-host"})
            for: 1h
            labels:
              severity: info
            annotations:
              summary: "host-patch-status has not run on the Proxmox host for 3 hours, so the two patching alerts cannot fire. Check: systemctl status host-patch-status.timer on 192.168.1.127"
          - alert: FanFailure
            expr: r730_idrac_coolingDeviceStatus != 3
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Fan unhealthy on R730 - check iDRAC"
          # Second uplink (infra#142, 2026-10-24): bond0 active-backup, eno1 ->
          # home router port is primary, eno2 -> SW2 P5 -> SW2 P1 -> home router
          # is the standby. Since 2026-12-15 the home router is the Flint 4:
          # eno1 on LAN6, SW2 P1 on LAN7 (the AX6000's ports 1 and 2 before). On standby eno2 transmits nothing (measured 0 packets over
          # 12h), so any eno2 transmit means the host switched to the backup,
          # however briefly. The bond's ARP monitor also catches the 2026-10-23
          # case where eno1 kept carrier but the router port stopped forwarding.
          # Scrape interval is 2m, hence the 5m windows.
          - alert: R730OnBackupUplink
            expr: increase(node_network_transmit_packets_total{job="proxmox-host", device="eno2"}[5m]) > 0
            labels:
              severity: warning
            annotations:
              summary: "R730 is running on its backup uplink eno2 (SW2 P5) - primary eno1 / Flint LAN6 failed"
              description: "eno2 has transmitted packets in the last 5m, so bond0 made it the active slave. Services keep working through SW2 and Flint LAN7. Check Flint LAN6 and cable SRV1; `cat /proc/net/bonding/bond0` on pve shows the active slave and failure counts. Context: infra#142."
              notification_title: "Сървърът R730 мина на резервния линк LAN2"
              notification_body: "Основният линк LAN1 (порт LAN6 на рутера Flint, кабел SRV1) е отпаднал или е спрял да пренася трафик. Всичко продължава да работи през LAN2, SW2 и порт LAN7 на рутера. Провери порт LAN6 на рутера и кабела SRV1."
              notification_resolved_title: "Сървърът R730 се върна на основния линк LAN1"
              notification_resolved_body: "LAN2 не е пренасял трафик през последните 5 минути, тоест сървърът отново работи по LAN1, а LAN2 е в готовност. Нищо не е нужно да се прави. Часът „Край“ е до около 6 минути след реалното връщане, защото алармата гледа последните 5 минути."
          - alert: R730BackupUplinkDown
            expr: |
              node_bonding_active{job="proxmox-host", master="bond0"} < node_bonding_slaves{job="proxmox-host", master="bond0"}
              unless on() increase(node_network_transmit_packets_total{job="proxmox-host", device="eno2"}[5m]) > 0
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "R730 backup uplink eno2 (SW2 P5) is down - the host has no second path"
              description: "bond0 reports fewer live slaves than configured while eno1 is still active, so the standby eno2 failed its link or ARP checks. Nothing is broken yet, but the next failure of Flint LAN6 would take the host off the network. Check the LAN2 cable, SW2 P5 and SW2 itself. Context: infra#142."
              notification_title: "Резервният линк LAN2 на сървъра R730 не работи"
              notification_body: "Сървърът работи нормално по LAN1, но резервата LAN2 (SW2 порт 5) е паднала. При следваща повреда на порт LAN6 на рутера няма да има резервен път. Провери кабела LAN2, порт 5 на SW2 и самия SW2."
              notification_resolved_title: "Резервният линк LAN2 на сървъра R730 отново работи"
              notification_resolved_body: "LAN2 (SW2 порт 5) отново е в готовност. Ако LAN1 отпадне, сървърът пак ще може да мине на него. Нищо не е нужно да се прави."
      # SMART data for every physical drive behind the R730's PERC, written by
      # disk-smart-status on the PVE host (playbooks/pve-host.yml, tag smart)
      # hourly. "Increased" rules compare max_over_time with
      # min_over_time over 24h: no counter extrapolation, and one event keeps
      # the alert up for a day. Thresholds chosen by Viktor on 2026-11-09.
      # Runbook: docs/runbooks/proxmox-host.md, "Drive health".
      - name: R730 Drives
        rules:
          - alert: DiskSmartHealthFailed
            expr: smart_healthy{job="proxmox-host"} == 0
            for: 10m
            labels:
              severity: critical
            annotations:
              summary: "R730 drive in bay {{ $labels.bay }} ({{ $labels.model }} {{ $labels.serial }}) reports SMART health FAILED"
              description: "The drive's own verdict is that it is failing. Order a replacement. Check: ssh root@192.168.1.127 smartctl -a -d megaraid,{{ $labels.bay }} /dev/bus/0"
          - alert: DiskUncorrectedErrors
            expr: max_over_time(smart_uncorrected_errors_total{job="proxmox-host"}[24h]) > min_over_time(smart_uncorrected_errors_total{job="proxmox-host"}[24h])
            labels:
              severity: critical
            annotations:
              summary: "R730 drive in bay {{ $labels.bay }} ({{ $labels.model }} {{ $labels.serial }}) logged a new uncorrected {{ $labels.op }} error in the last 24h"
              description: "The drive could not recover data it was asked for. RAID1 hides it from the host, but the mirror copy is now the only good one for that block. Check: ssh root@192.168.1.127 smartctl -a -d megaraid,{{ $labels.bay }} /dev/bus/0"
          - alert: DiskGrownDefectsIncreased
            expr: max_over_time(smart_grown_defects{job="proxmox-host"}[24h]) > min_over_time(smart_grown_defects{job="proxmox-host"}[24h])
            labels:
              severity: critical
            annotations:
              summary: "R730 drive in bay {{ $labels.bay }} ({{ $labels.model }} {{ $labels.serial }}) reassigned new bad sectors in the last 24h (grown defects now {{ $value }})"
              description: "The grown defect list grows when the drive retires sectors it can no longer use. A steady climb usually precedes failure. Check: ssh root@192.168.1.127 smartctl -a -d megaraid,{{ $labels.bay }} /dev/bus/0"
          - alert: DiskPendingDefects
            expr: smart_pending_defects{job="proxmox-host"} > 0
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "R730 drive in bay {{ $labels.bay }} ({{ $labels.model }} {{ $labels.serial }}) has {{ $value }} sectors waiting to be reassigned"
          - alert: DiskSSDMediaErrors
            expr: max_over_time(smart_ata_attribute_raw{job="proxmox-host",attribute=~"Reallocated_Sector_Ct|Used_Rsvd_Blk_Cnt_Tot|Runtime_Bad_Block|Program_Fail_Cnt_Total|Erase_Fail_Count_Total|Uncorrectable_Error_Cnt|Reported_Uncorrect|CRC_Error_Count|UDMA_CRC_Error_Count"}[24h]) > min_over_time(smart_ata_attribute_raw{job="proxmox-host",attribute=~"Reallocated_Sector_Ct|Used_Rsvd_Blk_Cnt_Tot|Runtime_Bad_Block|Program_Fail_Cnt_Total|Erase_Fail_Count_Total|Uncorrectable_Error_Cnt|Reported_Uncorrect|CRC_Error_Count|UDMA_CRC_Error_Count"}[24h])
            labels:
              severity: critical
            annotations:
              summary: "R730 SSD in bay {{ $labels.bay }} ({{ $labels.model }}): {{ $labels.attribute }} rose in the last 24h (now {{ $value }})"
              description: "The SSD (VG ssd, a single-drive RAID-0, so no mirror) retired blocks or hit errors. Back up what lives on it. A CRC error rise points at the cable or backplane rather than the flash. Check: ssh root@192.168.1.127 smartctl -a -d megaraid,{{ $labels.bay }} /dev/bus/0"
          - alert: DiskSSDWearHigh
            expr: smart_ata_attribute_normalized{job="proxmox-host",attribute="Wear_Leveling_Count"} < 20
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "R730 SSD in bay {{ $labels.bay }} ({{ $labels.model }}) wear indicator is at {{ $value }} of 100"
          - alert: DiskTemperatureHigh
            expr: |
              smart_temperature_celsius{job="proxmox-host"} >= smart_temperature_trip_celsius{job="proxmox-host"} - 5
              or (smart_temperature_celsius{job="proxmox-host"} >= 60 unless smart_temperature_trip_celsius{job="proxmox-host"})
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "R730 drive in bay {{ $labels.bay }} ({{ $labels.model }}) is at {{ $value }} C, within 5 C of its own limit"
              description: "Each SAS drive reports the temperature it treats as its limit (Exos 50 C, the older SAS drives 60 C); the SSD, which reports none, uses 60 C. Check the fans: the IPMI fan actuator follows Home Assistant (docs/runbooks/fan-control.md)."
          - alert: DiskTemperatureCritical
            expr: |
              smart_temperature_celsius{job="proxmox-host"} >= smart_temperature_trip_celsius{job="proxmox-host"}
              or (smart_temperature_celsius{job="proxmox-host"} >= 70 unless smart_temperature_trip_celsius{job="proxmox-host"})
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "R730 drive in bay {{ $labels.bay }} ({{ $labels.model }}) is at {{ $value }} C, at or past its own limit"
              description: "Check the fans first (docs/runbooks/fan-control.md); a drive running past its limit wears fast and may start logging errors."
          - alert: DiskSmartUnreadable
            expr: smart_read_ok{job="proxmox-host"} == 0
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "smartctl cannot read the R730 drive in bay {{ $labels.bay }} (exit status bits 0/1 set)"
              description: "The PERC still lists the drive but SMART reads fail. Check: ssh root@192.168.1.127 smartctl -a -d megaraid,{{ $labels.bay }} /dev/bus/0"
          - alert: DiskSmartDriveMissing
            expr: count(smart_read_ok{job="proxmox-host"}) < count(r730_idrac_physicalDiskComponentStatus)
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "disk-smart-status sees {{ $value }} drives behind the PERC, fewer than the iDRAC reports"
              description: "A drive dropped off the controller's passthrough, or smartctl --scan stopped listing it. Compare: ssh root@192.168.1.127 smartctl --scan, and the iDRAC storage page."
          - alert: DiskSmartCollectorStale
            expr: (time() - smart_collector_last_run_timestamp_seconds{job="proxmox-host"}) > 7200 or absent(smart_collector_last_run_timestamp_seconds{job="proxmox-host"})
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "disk-smart-status has not run on the Proxmox host for 2 hours, so no drive alert can fire"
              description: "Check: systemctl status disk-smart-status.timer disk-smart-status.service on 192.168.1.127"
          # Wear pace (Viktor, 2026-11-09): tell us when a workload, possibly
          # one started by accident, wears a drive faster than intended.
          # 31557600 = seconds per year.
          #
          # SSD: the 850 EVO is rated for 150 TB written (Samsung). Fires when
          # the 7-day write pace would use up what is left of that within 10
          # years. On 2026-11-09 that line was ~29 GB/day; the android
          # emulator's file-backed RAM had pushed the week to 50 GB/day.
          - alert: DiskSSDWearPace
            expr: |
              (150e12 - smart_logical_written_bytes_total{job="proxmox-host",source="ata",model="Samsung SSD 850 EVO 1TB"})
                / (rate(smart_logical_written_bytes_total{job="proxmox-host",source="ata",model="Samsung SSD 850 EVO 1TB"}[7d]) * 31557600)
              < 10
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "R730 SSD: at this week's write pace its remaining rated writes last {{ $value | printf \"%.1f\" }} years (target: 10+)"
              description: "Something is writing to the SSD (VG ssd) much more than usual. Find the volume: rate(node_disk_written_bytes_total{instance=\"pve-node-r730\",device=~\"dm-.*\"}[1h]) and lvs on the host (VG ssd: nfs-ssd-data is dm-0, PVCs vm-9999-pvc-*). Runbook: docs/runbooks/proxmox-host.md, Drive health."
          # HDDs have no write budget; wear follows mechanical duty, which
          # Seagate states as a workload rating counting reads and writes:
          # 550 TB/yr for the Exos X24 and the 10K SAS drives (figure from
          # reseller listings of Seagate's spec, not confirmed in a Seagate
          # datasheet). Per drive of a RAID1 pair: every write lands on both
          # drives, reads are shared, so writes + reads/2 of the virtual disk.
          - alert: DiskHDDWorkloadAboveRating
            expr: |
              (rate(node_disk_written_bytes_total{job="proxmox-host",device=~"sda|sdc|sdd"}[7d])
                + rate(node_disk_read_bytes_total{job="proxmox-host",device=~"sda|sdc|sdd"}[7d]) / 2) * 31557600
              > 550e12
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "R730 {{ $labels.device }}: each drive ran {{ $value | humanize }}B/yr over the last 7 days, above the 550 TB/yr rating"
              description: "Above its workload rating a drive's failure rate is no longer what Seagate specifies. Find what grew: docs/runbooks/disk-wear.md walks host -> VM -> pod."
          # The early warning: a drive doing real work whose last 7 days ran
          # 1.5x the 4 weeks before. Backtested over 90 days to 2026-11-09 it
          # would have fired once, for sdc on 2026-10-13..19 (up to 1.95x).
          # The 200 GB/day per drive floor (~13% of rating) keeps the light
          # backup pair (sda, ~64 GB/day) from firing on small swings.
          - alert: DiskWorkloadJump
            expr: |
              (
                rate(node_disk_written_bytes_total{job="proxmox-host",device=~"sda|sdc|sdd"}[7d])
                  + rate(node_disk_read_bytes_total{job="proxmox-host",device=~"sda|sdc|sdd"}[7d]) / 2
              )
              / (
                rate(node_disk_written_bytes_total{job="proxmox-host",device=~"sda|sdc|sdd"}[28d] offset 7d)
                  + rate(node_disk_read_bytes_total{job="proxmox-host",device=~"sda|sdc|sdd"}[28d] offset 7d) / 2
              ) > 1.5
              and on(device, instance)
              (
                rate(node_disk_written_bytes_total{job="proxmox-host",device=~"sda|sdc|sdd"}[7d])
                  + rate(node_disk_read_bytes_total{job="proxmox-host",device=~"sda|sdc|sdd"}[7d]) / 2
              ) * 86400 > 200e9
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "R730 {{ $labels.device }}: this week's load per drive is {{ $value | printf \"%.1f\" }}x the previous 4 weeks"
              description: "A workload started or grew and is wearing the drives faster. Find it: docs/runbooks/disk-wear.md walks host -> VM -> pod. If the load is intended, the alert clears once the 4-week baseline catches up."
      - name: RPi Sofia
        rules:
          - alert: RpiSofiaDown
            expr: up{job="rpi-sofia"} == 0
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "rpi-sofia node_exporter unreachable for 5m — Pi down or network/SD wedge (cameras + solar feed at risk)"
          - alert: RpiSofiaFilesystemReadonly
            expr: node_filesystem_readonly{instance="rpi-sofia", mountpoint="/"} == 1
            for: 2m
            labels:
              severity: critical
            annotations:
              summary: "rpi-sofia rootfs is READ-ONLY — failing SD card (the silent-journal failure mode from this incident). Reflash/replace the card."
          - alert: RpiSofiaUndervoltage
            # Edge-trigger on the sticky firmware bit (rpi_under_voltage_now is too
            # transient to catch at 1-min sampling — 0 hits in 14d). Fires on a NEW latch
            # and auto-resolves ~1h later instead of latching until reboot; counter-reset
            # handling makes a clean reboot a no-op. Since-boot state + history: Grafana "RPi Sofia".
            expr: increase(rpi_under_voltage_occurred{instance="rpi-sofia"}[1h]) > 0
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "rpi-sofia under-voltage event in the last hour — check PSU/USB power cable + SD card"
              description: "A new under-voltage brown-out latched on rpi-sofia within the last 1h (repeat/sustained events risk SD-card corruption). Sticky since-boot flag + history on Grafana 'RPi Sofia' (Hardware)."
          - alert: RpiSofiaHighTemp
            expr: rpi_soc_temp_celsius{instance="rpi-sofia"} > 75
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "rpi-sofia SoC temp: {{ $value | printf \"%.0f\" }}°C (threshold: 75°C)"
      # The shared workstation VM. Session-loss alerting otherwise lives in the
      # Loki ruler ("Claude Session Loss (devvm)"), because a pane can hit its own
      # 6G cap while the box has 20 GiB free and 30s detection is not reachable
      # from a 2-minute scrape. This group carries the one condition that IS
      # box-wide and IS worth predicting.
      # Design: docs/plans/2026-09-01-devvm-session-loss-alerting.md
      - name: DevVM
        rules:
          - alert: DevvmDown
            # The box being GONE, as opposed to squeezed. Until this rule the
            # only thing that noticed was ScrapeTargetDown at for: 30m/warning,
            # and before that nothing did: the 2026-06-11 QEMU stall ran ~90
            # minutes before a human looked at the sidebar and counted.
            #
            # for: 5m, and the two minutes above 3m are bought deliberately.
            # Calibrated on the 30 days to 2026-09-03: up{job="devvm"} hit 0 in
            # 13 samples, and the longest contiguous run in any 10m window was
            # 2. At a 2m scrape a 2-sample run keeps the rule true across
            # evaluations spanning 4 minutes, so for: 3m WOULD have fired once
            # on a blip that was not an outage. Requiring 3 consecutive failed
            # scrapes never happened in those 30 days. It still catches the real
            # thing: over 180 days the worst run was 6 samples.
            #
            # Cost of the choice: the alert speaks at roughly 6-8 minutes of
            # real downtime instead of 4-6. Against ScrapeTargetDown's 30
            # minutes and the 90 minutes a human took on 2026-06-11, that is
            # cheap, and this is a critical that re-pings every 6h.
            #
            # `or on() vector(0)` mirrors NodeDown: if the target is dropped
            # from the scrape config entirely the series vanishes and a bare
            # up==0 can never fire. In that case the alert carries no job label
            # and the ScrapeTargetDown inhibition below does not apply, which is
            # fine, because ScrapeTargetDown cannot fire on an absent series
            # either.
            expr: (up{job="devvm"} or on() vector(0)) == 0
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "devvm is not being scraped — the shared workstation may be down"
              description: "Every Claude session, t3-serve and agent on this box is gone or unreachable. Check the VM on Proxmox first (qm status on proxmox-1); a QEMU stall looks identical to a reboot from here and was the 2026-06-11 failure. Journal history survives in Loki even while the box is unreachable: homelab logs query '{job=\"devvm-journal\"}' --since 1h. When the box is back, ClaudeSessionDied reports what did not come back with it."
          - alert: DevvmRootDiskFillingFast
            # The devvm's root filesystem fills in bursts: on 2026-12-26 it
            # went from 48 to 22 GB free in 6 hours of agent builds, and on
            # 2026-11-30 it reached 0 bytes. NodeFilesystemFull speaks at 5%
            # (17 GB here), which at that rate is about 4 hours from ENOSPC,
            # and an empty disk stops Terminal Lobby, T3 and every session.
            # This rule speaks on the trend instead: the last 2 hours,
            # extended 4 hours ahead, reach zero.
            #
            # Backtested over the 60 days to 2026-12-26 at a 10m step: 15
            # episodes of 10 minutes or more, all inside the real fill events
            # of 11-16, 11-29 to 12-05, 12-08 and 12-23 to 12-24. It was true
            # from 20:45 on 11-29, hours before the disk ran out on 11-30.
            # for: 20m drops the 10-minute blips (11-18, 12-08, 12-10).
            expr: predict_linear(node_filesystem_avail_bytes{job="devvm", mountpoint="/"}[2h], 4 * 3600) < 0
            for: 20m
            labels:
              severity: warning
            annotations:
              summary: "devvm / will be full within 4 hours at the rate of the last 2 hours"
              description: "An empty root disk stops Terminal Lobby, T3 and every Claude session. Find the writer: homelab metrics query 'topk(5, increase(cgroup_io_write_ios_total{job=\"devvm\"}[2h]))'. Usual causes are Docker images, volumes and build caches from agent builds, and per-user tool caches. devvm-cleanup (playbooks/files/devvm/devvm-cleanup) runs daily at 04:00 and can be started at once with sudo systemctl start devvm-cleanup.service. Runbook: docs/architecture/devvm-io-guard.md warns against du over / or /home while the disk is busy."
          - alert: DevvmMemoryPressure
            # earlyoom SIGTERMs at 5% available and SIGKILLs at 3% (-m 5,3), and
            # when it fires on this box it takes claude processes: the 2026-08-16
            # event killed 14 of wizard's and 7 of emo's in two minutes. 8% is the
            # band between "unusual" and "earlyoom acts": measured over the 30 days
            # to 2026-09-01, MemAvailable p1 was 11.8%, p10 15.9%, p50 27.0%, so
            # this is below the 1st percentile and should be rare rather than
            # standing.
            #
            # It does NOT predict a per-pane cap kill, which is the more common
            # loss and is independent of box memory. ClaudeOOMKilled in the Loki
            # ruler reports that one after the fact.
            #
            # for: 10m is 5 samples at the global 2m scrape interval.
            expr: (node_memory_MemAvailable_bytes{instance="devvm"} / node_memory_MemTotal_bytes{instance="devvm"}) < 0.08
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "devvm has {{ $value | humanizePercentage }} memory available — earlyoom kills claude processes at 5%"
              description: "Close a few sessions or stop a heavy build while there is still room. Each Claude session costs ~659 MB all-in (467 MB the process plus ~192 MB of per-session MCP servers), so three bought back ~2 GB when measured 2026-08-24. Largest panes right now: homelab metrics query 'topk(5, tl_pane_memory_bytes)'. If sessions have already been lost, ClaudeSessionDied and ClaudeOOMKilled will have fired alongside this."
          - alert: DevvmSwapThrashing
            # Added 2026-09-02 with the change that made this reachable: the user
            # slices went from MemorySwapMax=0 to a bounded 4G, so a session can
            # page out instead of being killed. The failure that setting guarded
            # against is thrash — on 2026-06-22 a user runaway swap-thrashed the
            # throttled virtual disk into an I/O storm and the box was hard-killed.
            #
            # Nothing else catches it. earlyoom watches global MemAvailable and
            # ignores swap by design (-s 100,100); systemd-oomd is inert for
            # cgroups holding anon memory. Per-cgroup thrash with healthy global
            # RAM is invisible to both.
            #
            # BOTH directions, each above 500, sustained 15m — not their sum.
            # This took three passes to get right and the first two are worth
            # recording, because each was wrong in a different way.
            #
            # It began at "sum > 2000", reasoning above the 30-day peak of 1392.
            # That is the right question for a noise floor and the wrong one for a
            # trigger: this disk cannot reach 2000. Asking a user slice to reclaim
            # 512 MB on 2026-09-02 took over 120 seconds, about 1100 pages/s. A
            # sustained thrash plateaus at whatever the spindle can do, so the
            # alert would have sat unfirable while the box wedged.
            #
            # Lowering it to "sum > 800" then fired on healthy behaviour. Right
            # after the user slices gained swap, the kernel began parking cold
            # session pages it had previously been forbidden to touch: measured
            # page-out 1001/s against page-in 49/s, a ratio of 0.05, while
            # MemAvailable ROSE from 7.0 to 7.6 GiB and io stall sat at 24%,
            # below its 29% p95. That is a one-way migration and exactly what the
            # change was for, and it would have paged someone for hours.
            #
            # So the signal is page-IN, gated on page-out. Eviction alone is
            # progress; needing back what you just evicted is thrash. Requiring
            # both above 500 for 15m clears a migration (out-only), clears a
            # session waking up after being paged out (a brief in-spike), and
            # still sits ~6x the 30-day page-out p99 of 85 on a box that is
            # normally at zero. The disk is seek-bound and shared, measured 95%
            # busy at 0.19 MB/s of writes (bead code-oflt, open).
            expr: rate(node_vmstat_pswpin{instance="devvm"}[5m]) > 500 and rate(node_vmstat_pswpout{instance="devvm"}[5m]) > 500
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "devvm is swap-thrashing — paging {{ $value | printf \"%.0f\" }} pages/s back IN while still evicting, the 2026-06-22 hard-kill shape"
              description: "Pages are coming back in as fast as they leave, which is churn rather than the one-way eviction that freeing RAM looks like. Normal on this box is 0. Find the source: for d in /sys/fs/cgroup/user.slice/user-*.slice; do echo $d $(cat $d/memory.swap.current); done. A user sitting at their 4G MemorySwapMax ceiling is the likely one. To stop it while investigating, systemctl set-property user-<uid>.slice MemorySwapMax=0 puts that user back to cap-and-kill. The reason paging hurts here at all is the shared seek-bound spindle; bead code-oflt moves devvm's disk to SSD and is still open."
          # ---- the fairness controls, and whether they are actually in force ----
          # Added 2026-09-12 with the multi-user fairness work
          # (docs/plans/2026-09-12-devvm-multiuser-fairness.md). Every rule here
          # answers the same question: is a control we believe in still doing
          # anything? None of them measures how loaded the box is. The load
          # alerts above already do that.
          #
          # They exist because of a measured failure. The per-pane 6 GiB memory
          # cap was inert from 2026-09-02 to 2026-09-12 after a commit deleted
          # the [Scope] header from its drop-in, and nothing noticed for ten
          # days. An ansible --check run was a clean no-op throughout, because
          # the box matched the template and the template was what was wrong.
          # A control that fails silently is worse than no control, because it
          # is still in the runbook.
          - alert: DevvmPaneCapInert
            # tl-session-watch has exported this all along. Backtested over 14
            # days: min(tl_pane_memory_max_bytes) read 0 on every sample from
            # 09-06 through the morning of 09-12, and 6.44e9 after the repair.
            # This rule would have fired on day one of the regression. Nothing
            # was watching the series, which is the whole lesson.
            #
            # 0 rather than a threshold: the exporter writes 0 for an uncapped
            # scope, so this is "the cap is absent", not "the cap is small".
            # for: 30m clears a pane created between the drop-in landing and the
            # user manager reloading.
            #
            # Only panes that are using memory count. A dead pane (its process
            # exited and tmux kept the pane) has no process and no cgroup, so
            # the exporter reports its cap as 0 too, and on 2026-09-27 one dead
            # pane had kept this firing for 156 hours. A live pane always uses
            # some memory, so a cap that really went missing still trips it:
            # the 21-day backtest keeps all six 09-06 to 09-12 regression
            # episodes and drops only the two dead-pane ones since 09-19.
            expr: |
              count(
                (tl_pane_memory_max_bytes{instance="devvm"} == 0)
                and on(user, session)
                (tl_pane_memory_bytes{instance="devvm"} > 0)
              ) > 0
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "devvm per-pane memory cap is not in force — at least one tmux pane is uncapped"
              description: "The 6 GiB per-pane cap is the guard meant to fire first, so a runaway build dies inside its own pane instead of taking the user's whole slice to its 24 GiB ceiling. With it absent, earlyoom becomes the only net and it picks by raw RSS across the box. Check the drop-in has a [Scope] section and a MemoryMax line: cat /etc/systemd/user/scope.d/50-devvm-pane-cap.conf. Then check it took effect rather than just existing, because those differ: systemctl --machine=wizard@.host --user show <scope> -p MemoryMax. A system daemon-reload does not reach user managers; the drop-in needs a per-user reload to reach panes that already exist."
          - alert: DevvmMemoryFloorInert
            # The parent is the one that matters. cgroup v2 hands protection
            # downwards, so user.slice at 0 pins every per-user floor to an
            # effective 0 no matter what the per-user drop-in declares. That is
            # exactly the state the box was in between the first apply attempt
            # and the fix in d87e6377, with every file correct on disk.
            expr: devvm_slice_memory_low_bytes{slice="user.slice"} == 0
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "devvm per-user memory floors are not in force — user.slice has no protection to hand down"
              description: "Reclaim is no longer preferring whoever is over their share, so one user's build can evict another user's idle session and that session then faults its working set back off a 7200rpm spindle. That is the failure emo reported on 2026-09-12, measured at io.pressure 73.93 against cpu.pressure 0.00 in his slice. Check what is live rather than what is on disk: cat /sys/fs/cgroup/user.slice/memory.low. Expect 17G. The drop-in is /etc/systemd/system/user.slice.d/50-devvm-user-slice-floor.conf and it needs systemctl daemon-reload to take effect."
          - alert: DevvmFairnessGuardStale
            # Staleness rather than unit failure, because the failure mode that
            # matters is "stopped running" however it happened: a masked timer,
            # a syntax error, a hung run. The timer fires every 5 minutes, so
            # 30 minutes is six missed runs.
            expr: time() - devvm_fairness_last_run_timestamp_seconds{instance="devvm"} > 1800
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "devvm fairness guard has not run for {{ $value | humanizeDuration }}"
              description: "devvm-pane-swap-guard.timer runs every 5 minutes and does two jobs: it keeps recently used tmux panes out of swap, and it is the only thing exporting the per-slice floor, pressure and swap-failure metrics the other rules in this group depend on. While it is stale those metrics are frozen, so absence of an alert stops meaning anything. Check it: systemctl status devvm-pane-swap-guard.timer and journalctl -u devvm-pane-swap-guard.service -n 20. Run it by hand with DEVVM_PANE_GUARD_DRY_RUN=1 to see what it would do without writing."
          - alert: DevvmIOStalled
            # The alert that was missing on 2026-09-12, when emo could not use
            # his sessions for about three hours and nothing fired. The only
            # devvm alerts that went off that day were ClaudeSessionDied and one
            # PaneNearMemoryCap, both of which report a session that has already
            # died. DevvmMemoryPressure, DevvmSwapThrashing and DevvmDown all
            # stayed silent, because none of them looks at IO.
            #
            # `full` rather than `some`: full means every runnable task was
            # blocked on IO at once, which is the state a person describes as
            # the box being unusable. `some` is true whenever anything waits and
            # is far too common to page on.
            #
            # LOWERED 0.70/15m -> 0.60/10m on 2026-09-12, after 0.70 let a real
            # episode through: the guest sat at 100% disk utilisation at 19:19
            # while io full read 67.3%, just under the line, and nothing fired.
            #
            # Backtested over 14 days, episodes per week by threshold and for:
            #
            #             for:5m   for:10m  for:15m
            #   th=0.50     8.5      7.0      4.5
            #   th=0.60     5.0      4.0      3.0
            #   th=0.70     2.0      1.5      1.0
            #
            # 0.60/10m is ~4 a week on that window, and the window still
            # contains the 120-IOPS cap that caused most episodes, so the real
            # rate should be lower. Re-derive after a week at the new cap
            # rather than guessing a second time.
            #
            # NOT utilisation, deliberately, and this is the part worth keeping.
            # Guest dm-0 utilisation over the same 14 days: p50 3.1%, p75 15.2%,
            # p90 96.3%. The disk sits above 90% for 38.3 hours a fortnight,
            # about 2.7 hours a day. Saturation is NORMAL here, so an alert on
            # utilisation fires constantly and teaches everyone to ignore it.
            # PSI stall asks whether the saturation is actually hurting anyone,
            # which is the only version of the question worth paging on.
            #
            # SHORTENED 10m/10m -> 2m/2m on 2026-09-13, because the rule only
            # described episodes that had already lasted about twenty minutes.
            # Viktor asked for the shorter freezes to alert too. The threshold
            # is unchanged at 0.60 and still sits between p95 (0.52) and p99
            # (0.78) measured over the 7 days to 2026-09-13; what changed is
            # how long the box has to stay there.
            #
            # The 2m rate window depends on the 30s scrape pinned on the devvm
            # job above. At the old 2m scrape a [2m] window holds one sample
            # and evaluates to nothing, so the two changes only work together.
            #
            # Backtested over the 7 days to 2026-09-13, episodes per week
            # (an episode is one Slack pair under alert-on-change):
            #
            #   [10m] rate, 0.60, for 10m   11   the rule as it stood
            #   [5m]  rate, 0.60, for 2m    35   same change, no keep_firing_for
            #   ... with keep_firing_for 5m 28
            #   ... with keep_firing_for 10m 21
            #   ... with keep_firing_for 15m 19   chosen
            #   ... with keep_firing_for 20m 16
            #
            # [5m] is the finest window backtestable against 2m-scraped data,
            # so those counts are a floor: once 30s sampling sharpens the peaks
            # the real rate will be somewhat higher. Re-derive after a week
            # rather than assuming this held.
            #
            # keep_firing_for carries most of the value here. Without it this
            # signal crosses 0.60 repeatedly inside one bad patch and each
            # crossing costs a firing and a resolved message; 15m merges those
            # into one episode and lands close to the old volume while still
            # reacting in about four minutes instead of twenty.
            #
            # GATED ON A STARVED BYSTANDER since 2026-09-24. Box-wide io full
            # only counts tasks that want to run, so one user's heavy IO job
            # drives it to 70-80% while every idle shell on the box, that user's
            # included, answers a keystroke normally. Viktor was told "every
            # session on the box is frozen" at 07:34 that day while his terminal
            # worked fine. Replaying the 7 days to 2026-09-24: all 4 episodes
            # (09-18, 09-19, 09-20, 09-24) had wizard as the ONLY stalled user
            # and no starved bystander, so all 4 were one user's own IO stalling
            # his own slice; emo's slice read 0.00-0.10 during the 09-24 one.
            # With the gate, 0 episodes in those 7 days.
            #
            # The gate is DevvmUserIOStarved's condition: some user stalled over
            # 0.60 while issuing under 50 reads/s over 15m, i.e. waiting on disk
            # without being the one using it. It keeps the case this rule was
            # written for. The per-user exporter only started on 2026-09-13 so
            # the 09-12 incident cannot be replayed, but between 09-13 and 09-16
            # emo was a starved bystander in 8 two-minute samples, 5 of them
            # while the box read over 0.60, which this rule now fires on. The
            # [15m] window is required, not a choice: devvm_slice_io_rios_total
            # only moves every few minutes, so a short rate reads zero.
            expr: |
              rate(node_pressure_io_stalled_seconds_total{job="devvm"}[2m]) > 0.60
              and on()
              count(
                (devvm_slice_pressure_ratio{resource="io", user!=""} > 0.60)
                and on(user)
                (rate(devvm_slice_io_rios_total{user!=""}[15m]) < 50)
              ) > 0
            for: 2m
            keep_firing_for: 15m
            labels:
              severity: warning
            annotations:
              summary: "devvm is stalled on disk {{ $value | humanizePercentage }} of the time, and it is starving a user who is not causing it"
              description: "This is what users report as the machine being unusable, and it is not a CPU problem: on 2026-09-12 the affected user's slice read cpu.pressure 0.00 against io.pressure 73.93. Find who is generating it: homelab metrics query 'devvm_slice_pressure_ratio{resource=\"io\"}' shows it per user slice. Check whether the cap or the device is the limit, and expect the device: the guest has hit 100% utilisation at only 201 reads/s against a 400 cap it reaches in 0.8% of 5-minute samples, so the old advice of raising the cap usually will not apply. Compare the two sides: guest node_disk_io_time_seconds_total{job=\"devvm\",device=\"dm-0\"} against the host dm-217 for the same window. Guest saturated while the host is not means the cap; both saturated means the spindle, and etcd shares it. Compare the two sides: guest read latency in node_disk_read_time_seconds_total{job=\"devvm\"} against the host's own sdc. If the guest is far slower than the host, the cap is the constraint rather than the spindle."
          # DevvmIOSchedulerNotBFQ WAS HERE, and is deleted rather than
          # inverted. BFQ went on sda on 2026-09-12 to make the cgroup IOWeight
          # values do something, and was reverted the same evening because it
          # measurably made the box slower. Four 60-second samples under live
          # load, same workload within a pair:
          #
          #   bfq,        37 vitest:  read 135.66ms  write  59.55ms  27 blocked
          #   mq-deadline, 2 vitest:  read  36.38ms  write  12.67ms  10 blocked
          #   bfq,         2 vitest:  read  89.26ms  write 168.80ms  16 blocked
          #   mq-deadline, 2->36:     read  26.74ms  write   3.87ms  10 blocked
          #
          # The controlled pair is the middle two: same load, 2.5x worse reads
          # and 13x worse writes on BFQ. The last line is the clearest of all,
          # mq-deadline under a rising load still beating BFQ under none.
          #
          # Why: slice_idle=8ms makes BFQ wait for a process to submit more
          # before servicing another queue. That is what buys desktop
          # interactivity with a few processes, and it serialises a box running
          # 47 Claude sessions and parallel test suites.
          #
          # CONSEQUENCE, recorded so it is not rediscovered: with mq-deadline,
          # io.weight on the user slices is inert again. Per-user IO fairness
          # does not exist on this box. blk-iocost is the way to get it back
          # and needs a calibrated cost model, which nobody has measured yet.
          - alert: DevvmUserIOStarved
            # The gap DevvmIOStalled above cannot close. That rule watches the
            # whole guest, so it fires when the box is stalled and says nothing
            # about WHO is stalled or whose work caused it. On 2026-09-12 the
            # per-slice numbers told a different story from the box-wide one:
            # over 24h emo peaked at 0.921 io pressure against wizard's 0.807,
            # while holding 2.6 GB to wizard's 22.0 and issuing a seventh of
            # the reads. The quiet user was suffering more than the loud one,
            # and nothing was watching for it.
            #
            # The conjunction is the whole point. A user stalled on IO while
            # doing plenty of IO is a user running a build, which is fine and
            # is most of wizard's day. A user stalled on IO while issuing
            # almost none is being starved by somebody else, which is the
            # fairness property this box is supposed to have. 50 reads/s is
            # under a quarter of the ~200 riops share a user gets when two are
            # active, so it reads as "not my doing" with room to spare.
            #
            # CALIBRATION IS THIN AND THAT IS STATED ON PURPOSE. The per-slice
            # metric started 2026-09-12, so this was derived from ~100 samples
            # over roughly 8 hours, not the 14 days behind DevvmIOStalled:
            #
            #              for:10m  for:15m       p50     p90     p95
            #   th=0.40  w 7 / e 3  w 4 / e 2
            #   th=0.60  w 3 / e 2  w 2 / e 2   w .308  w .856  w .881
            #   th=0.80  w 2 / e 1  w 1 / e 1   e .031  e .487  e .921
            #
            # 0.60/15m before the conjunction is ~2 episodes each across that
            # window; the read-rate gate is what should take wizard's own
            # builds out of it. Re-derive after a week, the way the sdc rules
            # above were set against measured p99s, and check first whether the
            # gate is silencing real episodes as well as self-inflicted ones.
            #
            # `some` not `full` here, unlike DevvmIOStalled, because this is
            # scoped to one user's slice already. Within a single slice full
            # means every one of that user's ~1000 tasks was blocked at once,
            # which is stricter than the question being asked.
            expr: |
              (devvm_slice_pressure_ratio{resource="io", user!=""} > 0.60)
              and on(user)
              (rate(devvm_slice_io_rios_total{user!=""}[15m]) < 50)
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.user }} is stalled on disk {{ $value | humanizePercentage }} of the time while barely reading — someone else is using their share"
              description: "This is the fairness guarantee failing rather than the box being busy, so do not treat it as ordinary load. Find who is spending the device: homelab metrics query 'topk(3, rate(devvm_slice_io_rios_total[15m]))'. Then check the reconciler actually divided it: devvm_io_active_users and devvm_io_share_riops should show one share per active user, and /sys/fs/cgroup/user.slice/user-*/io.max should carry those numbers. A share of 0 means it decided one person was alone. Its interval is the worst-case reaction time, so a burst shorter than that is expected to slip through and is not a bug in the split. If the reconciler did its job and a user is still starved, the contention is below the guest: check the host's sdc, which etcd and every other VM share."
          - alert: DevvmSessionStoppedForDisk
            # devvm-io-guard stage 3 (2026-12-12): it stopped a T3 thread that
            # read most of the devvm's disk while the disk stayed saturated.
            # The guard keeps each stop in this series for an hour; the event
            # lane posts it once. Info, so the alert fixer leaves it alone.
            expr: devvm_io_guard_session_stop
            labels:
              severity: info
              lane: event
            annotations:
              summary: "devvm-io-guard stopped {{ $labels.user }}'s T3 thread \"{{ $labels.title }}\" to free the disk"
              description: "The thread read most of the devvm's disk while the disk was saturated, so the guard stopped it the way its stop button does. Nothing is lost: send it a message to resume it when the disk is quiet: {{ $labels.link }}. The guard's log line says how much it read: homelab logs query '{job=\"devvm-journal\", unit=\"devvm-io-guard.service\"} |= \"stop-session\"' --since 2h. Turn this off with devvm_io_guard_session_stop: 0 in playbooks/devvm.yml."
          - alert: DevvmCredentialInvalid
            # devvm-credential-expiry (playbooks/devvm.yml) looks each renewed
            # token up in Vault every hour. 0 means the lookup failed: the
            # token is dead, or Vault refused the devvm, which an agent
            # session feels the same way (2026-12-23: a CrowdSec ban on the
            # home WAN address cut the devvm off from Vault). 2h rides over
            # one failed run.
            expr: devvm_credential_valid{instance="devvm"} == 0
            for: 2h
            labels:
              severity: warning
            annotations:
              summary: "devvm {{ $labels.user }}'s {{ $labels.credential }} does not authenticate"
              description: "Agent sessions of {{ $labels.user }} on the devvm cannot use this credential. Check it as the user: vault token lookup (for vault_token), or with VAULT_TOKEN from ~/.config/claude-auth-sync/vault-token (for claude_auth_vault_token). A 403 HTML page or a bare 'Forbidden' is something in front of Vault: check cscli decisions list -i 176.12.22.76 in the crowdsec LAPI pod and that vault.viktorbarzin.me resolves to 10.0.20.203 on the devvm. A 'permission denied' JSON error is the token itself: docs/runbooks/vault-token-renew-devvm.md."
          - alert: DevvmCredentialExpiringSoon
            # Renewed tokens: vault-token-renew and claude-auth-sync renew
            # 32-day periodic tokens daily and every 6h, so less than 29 days
            # left means about three days of renewals have failed, with
            # nearly a month still to fix it. The kube client certificate is
            # not renewed on the devvm: kubeadm renews the cluster's copy at
            # upgrades, so 30 days' notice leaves time to copy it over.
            expr: |
              (devvm_credential_expiry_timestamp_seconds{instance="devvm", credential=~".*vault_token"} - time() < 29 * 86400)
              or
              (devvm_credential_expiry_timestamp_seconds{instance="devvm", credential="kube_client_cert"} - time() < 30 * 86400)
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "devvm {{ $labels.user }}'s {{ $labels.credential }} expires in {{ $value | humanizeDuration }}"
              description: "For a Vault token this means its renewer is failing: read ~/.local/state/vault-token-renew.log (vault_token) or journalctl -u claude-auth-sync@{{ $labels.user }} (claude_auth_vault_token). For kube_client_cert, take a fresh admin.conf from the control plane into ~/.kube/config, then store it again: docs/runbooks/devvm-credentials.md, 'Add or refresh a credential'."
          - alert: DevvmCredentialCheckStale
            # The check runs hourly; 3h is two missed runs. Without it the two
            # rules above go quiet instead of firing.
            expr: time() - devvm_credential_check_last_run_timestamp_seconds{instance="devvm"} > 3 * 3600
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "devvm credential check has not run for {{ $value | humanizeDuration }}"
              description: "While it is stale nothing watches the devvm tokens. Check systemctl status devvm-credential-expiry.timer and journalctl -u devvm-credential-expiry.service -n 20 on the devvm."
      - name: Terminal Lobby
        rules:
          # Added 2026-09-12 with the tmux-api /metrics endpoint. Before it,
          # nothing could answer "is the lobby up": t3-serve, tmux-api and ttyd
          # exposed nothing to Prometheus and node_exporter was the only target
          # on the host. SessionWatchSilent is a dead-man switch on
          # tl-session-watch's journal and T3ProbeLegDown watches the probe leg
          # from inside the cluster, but neither sees the API process itself.
          - alert: DevvmSlowKeystrokes
            # Viktor, 2026-09-13: "as soon as a user presses a key and there's
            # any latency before that key gets typed into their shell. that's
            # one of the most user-visible indicators something is wrong."
            #
            # This is the only signal here measured from the seat rather than
            # the machine. Every other devvm alert reads a counter on the box;
            # this one reads the round trip a person actually waits through,
            # so it can fire while CPU, memory and disk all look fine, and it
            # can stay quiet while the box looks busy but nobody is typing.
            #
            # The measurement is the lobby's own and predates this alert. A
            # sample is taken only for a lone keystroke into a terminal quiet
            # for 300ms, an echo slower than 2s counts as unmatched rather
            # than being guessed at, and a second keystroke arriving before
            # the echo makes the pairing ambiguous and discards it. Those
            # three rules are what make the number mean anything on a TUI that
            # redraws on its own schedule. See terminal-lobby frontend/diag.js.
            #
            # TWO GATES, both load-bearing, both from measurement.
            #
            # samples >= 5: the rollup carries whatever it collected in its
            # 60s window, and wizard's median window holds ONE sample. A p95
            # over one sample is that sample.
            #
            # freshness < 5m: nothing in tmux-api ever clears a gauge, and a
            # browser stops posting the instant its tab is hidden. Measured
            # 2026-09-13, emo's p95 read 527ms unchanged to the millisecond
            # across 29 consecutive scrapes covering 145 minutes: one real
            # measurement and then a frozen number. Without this gate the
            # alert latches onto a stale reading and never resolves. The
            # timestamp ships from tmux-api for exactly this.
            #
            # 400ms against a measured distribution, gated windows only:
            # wizard p50 99ms, p90 316ms, p95 748ms over 14 windows. So this
            # sits just above p90, which is the intent: 100ms feels instant,
            # 400ms is a visible wait. Calibration is thin, 14 gated windows
            # rather than a week, and it is deliberately on the sensitive side
            # because Viktor asked for sensitivity here. Warnings notify once
            # and then stay quiet, so the cost of being early is low. Re-derive
            # once a week of gated windows exists.
            expr: |
              (tl_echo_latency_p95_ms > 400)
              and on(user) (tl_echo_latency_samples >= 5)
              and on(user) (time() - tl_echo_latency_updated_timestamp_seconds < 300)
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.user }} waits {{ $value | printf \"%.0f\" }}ms to see a keystroke appear — typing feels broken to them right now"
              description: "Someone is sitting in front of this and feeling it, so treat it as live. Check whether it is the box or their link: tl_input_latency_p95_ms is keydown to ws.send and never leaves their device, so input high with echo high is their laptop or network, while input low with echo high is us. If it is us, DevvmIOStalled and DevvmUserIOStarved say whether the disk is the cause and whose work is doing it; homelab metrics query 'devvm_slice_pressure_ratio{resource=\"io\"}' breaks it down per user. A quiet board with slow echo points at the pty path rather than the machine: check ttyd and tmux-api in the devvm journal. The metric only exists while a browser is open and posting, so absence means nobody is typing, not that typing is fast."
          - alert: LobbyFirstPromptSlow
            # Viktor, 2026-10-04: "it takes ~20 seconds from me sending the
            # prompt in the composer until i see it in the session and claude
            # working on it." The target agreed then: Send to Accepted under
            # 2s, timed by the New-session composer on the browser's clock
            # (terminal-lobby docs/plans/2026-10-04-warm-slot-at-send-design.md).
            #
            # A daily p90 over 2s is the same as more than 10% of a day's first
            # prompts over 2s, so the lobby exports two counters rather than a
            # histogram whose buckets jump from 1s to 2.5s. Before the fix, 4 of
            # 17 first prompts were slow (24%); a slot that is still booting at
            # Send costs a Claude boot, 3 to 10s.
            #
            # Gated on at least five first prompts in the day, so one slow
            # create on a quiet day does not page anyone. The counters reset
            # when tmux-api restarts on an install, which increase() absorbs.
            # Samples from a tab hidden after Send are not counted at all.
            expr: |
              (
                sum by (user) (increase(tl_first_prompt_slow_total[1d]))
                / sum by (user) (increase(tl_first_prompt_total[1d]))
              ) > 0.1
              and on(user) (sum by (user) (increase(tl_first_prompt_total[1d])) >= 5)
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.user }}'s new sessions are slow to start: {{ $value | humanizePercentage }} of today's first prompts took over 2s to reach Claude"
              description: "Send in the New-session composer should reach Claude in under 2s, because a pre-warmed Claude is waiting. Split by what the claim found: homelab metrics query 'sum by (slot) (increase(tl_first_prompt_slow_total{user=\"{{ $labels.user }}\"}[1d]))'. stale means slots were not replaced after an install (tmux-api's stale-slot sweep, grep 'slots:' in its journal); booting means Send came while the slot's Claude was still starting; none means no slot existed for that directory or model. For one prompt's timeline, homelab logs query '{job=\"devvm-journal\"} |= \"TLEVENT\" |= \"prompt.\"' --since 24h."
          - alert: TerminalLobbyDown
            # The scrape IS the liveness check. /metrics answers 200 with build
            # and uptime even when tmux is unreachable and every session gauge
            # is therefore unknown, precisely so a failed scrape means the
            # process is gone rather than that tmux hiccuped.
            #
            # 5m rather than the 15m used for load rules: this is binary and
            # does not need smoothing. It covers the deb upgrade restart, which
            # is seconds.
            expr: up{job="terminal-lobby"} == 0
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "Terminal Lobby's API is not answering — nobody can open or list a session"
              description: "tmux-api serves every session list, open, rename and kill in the lobby, so while it is down the UI loads and does nothing. Check it: systemctl status tmux-api on devvm, and journalctl -u tmux-api -n 50. It binds 0.0.0.0:7684 and is scraped there directly. If the box itself is gone, DevvmDown fires alongside this and is the one to act on first; if the box is up and stalled on disk, DevvmIOStalled is the better description and this may just be the scrape timing out behind it."
          # The lobby's calls to each user's T3 (terminal-lobby ADR-0046).
          # tmux-api lists and starts T3 threads over the user's T3 MCP
          # endpoint, and agent-api passes Muse's and the WhatsApp bot's /mcp
          # calls through to it. Both count every call as
          # tl_t3_calls_total{service,user,tool,result}.
          #
          # Fires when a (service, user) pair made calls that failed to get an
          # answer from T3 and made no successful call, over the same 15m.
          # tool_error is left out: it means T3 answered and refused that one
          # call (a thread id that does not exist, say), so T3 is reachable.
          # Counters reset when either service restarts on an install, which
          # increase() absorbs.
          - alert: T3LobbyCallsFailing
            expr: |
              sum by (service, user) (increase(tl_t3_calls_total{result!~"ok|tool_error"}[15m])) > 0
              unless on(service, user)
              sum by (service, user) (increase(tl_t3_calls_total{result="ok"}[15m])) > 0
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.service }} cannot reach {{ $labels.user }}'s T3: every call in the last 15m failed"
              description: "The lobby (tmux-api) or agent-api is calling {{ $labels.user }}'s T3 MCP endpoint and getting no answer, so the lobby's T3 thread list and Muse or WhatsApp T3 calls fail for that user. Check the server: systemctl status t3-serve@{{ $labels.user }} on the devvm. If it is running, check the service's token for that user in its state dir (an auth_error result means the token was refused). Which results: homelab metrics query 'sum by (result, tool) (increase(tl_t3_calls_total{service=\"{{ $labels.service }}\",user=\"{{ $labels.user }}\"}[15m]))'. Last success: tl_t3_last_success_timestamp_seconds."
          # The lobby's T3 mode (terminal-lobby spec 002-t3-mode) shows a
          # user's T3 inside the lobby pane, in an iframe. When the pane does
          # not load, the browser reports it and tmux-api counts it as
          # tl_t3_open_failures_total{user,cause}. cause is set by the
          # frontend (frontend-v2 t3pane.logic.ts t3OpenFailure), first match
          # wins: error when the owner's row has no t3.url or the frame fired
          # an error event; timeout when the frame did not fire load within
          # 10s. A row whose MCP poll failed (t3.stale) counts nothing:
          # T3LobbyCallsFailing covers it. A cross-origin frame fires load for
          # any page, so the browser's own error page (DNS, TLS, refused), an HTTP error page,
          # Authentik's denial and a frame that T3's headers block or that
          # shows T3's home page all count nothing: T3PaneContractChanged
          # below covers the T3 ones. There is no count of opens that worked,
          # so a failure ratio cannot be computed; the rule counts failures.
          #
          # Three in 30m: one failure is a user on a bad link or a T3 that
          # was restarting, and the pane offers a retry. Three for the same
          # user and cause means a person kept trying and kept failing.
          # A (user, cause) series exists only from its first failure, and
          # increase() does not count a series' first sample, so for a series
          # born inside the window the rule takes its value instead (all of
          # it is failures from that window). A tmux-api restart resets the
          # counter under the same labels, which increase() absorbs.
          - alert: T3PaneOpensFailing
            expr: |
              sum by (user, cause) (
                  (increase(tl_t3_open_failures_total[30m]) and tl_t3_open_failures_total offset 30m)
                or
                  tl_t3_open_failures_total
              ) >= 3
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.user }}'s T3 does not open in the lobby pane ({{ $labels.cause }}): {{ $value | humanize }} failures in 30m"
              description: "The lobby could not show {{ $labels.user }}'s T3 in the pane. timeout means the frame did not load within 10s: the request hung on the way to T3 or in it. Check t3-serve@{{ $labels.user }}, then t3-dispatch (systemctl status t3-dispatch) and the T3ProbeLegDown legs, then the user's own network. error means the owner's row came without a t3.url, or the frame raised an error event, which browsers rarely do for a cross-origin frame. tmux-api sets t3.url on every row it lists for the owner, so check that tmux-api and the lobby frontend come from the same install (dpkg -s terminal-lobby) and the browser console in the lobby. Not counted at all: a page that answered, even with an error (the browser's DNS or TLS error page, a 502, Authentik's denial, a CrowdSec 403), and a row whose tmux-api MCP poll failed (t3.stale), which T3LobbyCallsFailing covers; the pane shows that as a note above a frame that still works. A T3 release that blocks framing or moves the thread route does not raise this alert; T3PaneContractChanged covers it. Runbook: docs/runbooks/t3-drop-attribution.md section 1a. Trend: homelab metrics query 'sum by (cause) (increase(tl_t3_open_failures_total{user=\"{{ $labels.user }}\"}[1d]))'."
          # t3-probe (stacks/t3code probe.py) checks wizard's t3 serve every
          # 5m for the two things the lobby's T3 pane assumes of each T3
          # release: T3's own CSP is exactly frame-ancestors 'none' (the
          # ingress replaces it, so any other directive would be lost), and
          # T3's client still has the route /$environmentId/$threadId the
          # lobby's deep links open. A broken one makes the pane show a
          # blocked frame or T3's home page; both fire the frame's load
          # event, so T3PaneOpensFailing never sees them.
          #
          # Both gauges are NaN until the first check completes and keep
          # their last value while t3 serve does not answer, so == 0 is a
          # measured change, never an outage (T3ProbeLegDown covers that).
          # 15m is three checks: one release that is still settling is not
          # an alert.
          - alert: T3PaneContractChanged
            expr: |
              t3probe_framing_contract_ok{job="t3-probe"} == 0
              or t3probe_deep_link_route_ok{job="t3-probe"} == 0
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "A T3 release broke what the lobby's T3 pane needs: {{ $labels.__name__ }} is 0"
              description: "t3probe_framing_contract_ok at 0 means T3's own Content-Security-Policy is no longer exactly frame-ancestors 'none': the ingress override would drop the new directives, or framing is blocked another way. t3probe_deep_link_route_ok at 0 means T3's client no longer has the /$environmentId/$threadId route, so lobby deep links open T3's home page. Which build: t3probe_t3_build_info. Hold further T3 releases with sudo touch /etc/t3-autoupdate.freeze, open a T3 thread in the lobby pane to see the failure, then adapt stacks/t3code (t3-frame-headers) or the lobby's deep link. Runbook: docs/runbooks/t3-drop-attribution.md section 1a."
          # The agent inbox (terminal-lobby spec 001-agent-inbox, ADR-0052):
          # agent-api stores agent messages in the inbox database on the shared
          # Postgres (stacks/dbaas inbox_db.tf, through postgresql-lb) and
          # serves them on /run/agent-api/inbox.sock to `homelab inbox`.
          # tl_inbox_up is 1 while the socket serves and agent-api's last ping
          # of the database succeeded. A socket that failed to start leaves /v1
          # serving, so only this gauge shows it.
          - alert: TLInboxDown
            expr: tl_inbox_up{job="agent-api"} == 0
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Agent inbox is down: agents cannot message other people's agents"
              description: "agent-api is running but its inbox is not working: either the socket /run/agent-api/inbox.sock is not serving, or the inbox database does not answer. While it lasts every homelab inbox command fails (exit 3, or store_unavailable for a send). Check agent-api first: journalctl -u agent-api | grep inbox on the devvm (TL_INBOX_DATABASE_URL missing from /etc/terminal-lobby.local.conf, a socket path in use, or a database error). Then the database: the pg-cluster-v18 primary, postgresql-lb 10.0.20.200:5432 from the devvm, and role inbox (password Vault secret/viktor pg_inbox_password, docs/agents/databases.md). Restart with sudo systemctl restart agent-api."
          # NOT ADDED YET, deliberately: error-rate and latency rules on
          # tl_http_requests_total and tl_http_request_duration_ms. Both series
          # start today, so there is no history to set a threshold against, and
          # a guessed threshold is how an alert becomes noise nobody reads.
          # The sdc rules in the R730 group above were set against measured
          # p99s; do the same here after a week, with
          # homelab metrics query 'rate(tl_http_requests_total{outcome="server_error"}[15m])' --since 7d
      - name: Nvidia Tesla T4 GPU
        rules:
          - alert: HighGPUTemp
            # T4 slows ~85°C / shuts down ~95°C. 7-day temp p50=51 / max=66°C, so
            # the old >65 fired on normal warmth with ~20°C of headroom unused.
            # 80°C = genuinely dangerously close to the thermal-throttle limit
            # (retuned 2026-07-06 from >65, calibrated on 7d DCGM data).
            expr: nvidia_tesla_t4_DCGM_FI_DEV_GPU_TEMP > 80
            for: 3m  # bumped from 1m for global scrape_interval=2m
            labels:
              severity: warning
            annotations:
              summary: "GPU temp: {{ $value | printf \"%.0f\" }}°C (threshold: 80°C — throttle ~85°C)"
          - alert: HighPowerUsage
            # T4 TDP ~70W. 7-day power p50=33 / p99=72.75 / max=75W, so the old >50
            # fired on any real load. >73 = at/over the power limit — the only
            # "dangerously close to a limit" band with headroom (retuned 2026-07-06).
            # keep_firing_for: GPU draw crosses the TDP line in bursts, giving 6
            # fire/resolve pairs in 7 days for one sustained-load period
            # (measured 2026-08-10).
            expr: nvidia_tesla_t4_DCGM_FI_DEV_POWER_USAGE > 73
            for: 30m
            keep_firing_for: 2h
            labels:
              severity: info
              subsystem: gpu
            annotations:
              summary: "GPU power: {{ $value | printf \"%.0f\" }}W (threshold: 73W — TDP ~70W)"
          - alert: HighUtilization
            # GPU is usually near-idle (7-day util p50=11%) but bursts to 100% for
            # legit work (frigate/LLM). A single high sample is normal; SUSTAINED
            # saturation is the "something's stuck/runaway" signal. >95% for 4h
            # catches that without firing on normal bursts (retuned 2026-07-06 from
            # >50%/30m). Tune the 4h window if normal heavy jobs run longer.
            expr: nvidia_tesla_t4_DCGM_FI_DEV_GPU_UTIL > 95
            for: 4h
            labels:
              severity: info
            annotations:
              summary: "GPU util sustained {{ $value | printf \"%.0f\" }}% for 4h (threshold: 95%) — possible stuck/runaway workload"
          - alert: HighMemoryUsage
            expr: nvidia_tesla_t4_DCGM_FI_DEV_FB_USED / 1024 > 14
            for: 15m
            labels:
              severity: info
            annotations:
              summary: "VRAM used: {{ $value | printf \"%.1f\" }} GB (threshold: 14 GB)"
          - alert: NvidiaExporterDown
            expr: absent(nvidia_tesla_t4_DCGM_FI_DEV_GPU_TEMP) == 1
            for: 10m
            labels:
              severity: critical
            annotations:
              summary: "NVIDIA GPU exporter is down - no GPU metrics available"
          - alert: GPUNodeUnschedulable
            expr: kube_node_spec_unschedulable{node="k8s-node1"} == 1
            for: 5m
            labels:
              severity: critical
              subsystem: gpu
            annotations:
              summary: "GPU node {{ $labels.node }} is cordoned — Frigate and GPU workloads cannot schedule"
          # The T4 is time-sliced into 100 nvidia.com/gpu slots by the
          # `time-slicing-config` ConfigMap, wired in through the top-level
          # devicePlugin.config block of stacks/nvidia/modules/nvidia/values.yaml.
          # Until 2026-10-09 that block sat under `driver:` and only a manual
          # ClusterPolicy patch kept it live, so a gpu-operator upgrade could
          # drop the node to 1 slot (or 0 while the driver is down).
          # max by (node) collapses the per-kube-state-metrics-pod series.
          # 180d of history: 224 two-minute samples below 100, i.e. real GPU
          # outages, and 1 sample in the last 60d.
          - alert: GPUAllocatableBelowExpected
            expr: max by (node) (kube_node_status_allocatable{resource="nvidia_com_gpu"}) < 100
            for: 10m
            labels:
              severity: warning
              subsystem: gpu
            annotations:
              summary: "GPU node {{ $labels.node }} advertises {{ $value | printf \"%.0f\" }} nvidia.com/gpu slots (expected 100)"
              description: "Time-slicing should give 100 slots. Fewer means the device plugin lost the time-slicing config (ConfigMap nvidia/time-slicing-config, referenced by ClusterPolicy cluster-policy spec.devicePlugin.config name=time-slicing-config default=any) or the driver/device plugin is not running. Check: kubectl get clusterpolicies.nvidia.com cluster-policy -o jsonpath='{.spec.devicePlugin.config}' and the nvidia-device-plugin-daemonset pod in ns nvidia. GPU pods beyond the available slots stay Pending. See docs/architecture/compute.md (GPU Workloads)."
      - name: Immich Smart Search
        rules:
          # Context (smart) search latency. The vchord clip_index must stay
          # resident in PG shared_buffers; if it decays out of cache an ANN
          # probe pays a ~1.8s cold storage read vs ~4ms warm. Since 2026-08-16
          # ONE CronJob does both: immich-search-probe (immich ns, */5) prewarms
          # the index on the :00/:30 ticks, then measures a representative ANN
          # query and pushes these gauges to the Pushgateway. It also carries a
          # warmup sidecar that keeps the CLIP model resident.
          # keep_firing_for: probe latency straddles the 1s line while the
          # clip_index is partially evicted — 6 fire/resolve pairs in 7 days for
          # one cache-cold episode (measured 2026-08-10).
          - alert: ImmichSmartSearchSlow
            # Threshold moved 1s -> 3s on 2026-09-06, because the series changed
            # meaning. db_seconds now times Immich's REAL searchSmart query
            # (asset join, owner filter, and the asset.id tiebreaker that makes the
            # vchordrq index unusable) instead of a bare indexed ANN scan nobody
            # issues. Measured baseline on the largest library: 834-1088 ms over 10
            # samples, median 971 ms. A 1s threshold against that would fire
            # permanently. 3s leaves headroom over the normal range while still
            # catching the cold-TOAST case, which reached 19s.
            expr: immich_smart_search_db_seconds{job="immich-search-probe"} > 3
            for: 15m
            # 2h -> 15m. keep_firing_for is RE-ARMED by every single sample over
            # the threshold, so isolated spikes kept this alert lit for hours after
            # the slowness ended: measured 2026-09-06, fired 00:26 and still firing
            # at 09:06 while the real slowness stopped at 02:32, extended by three
            # daytime samples of 1.05s, 1.17s and 2.91s. 15m bridges a gap between
            # 5-minutely probe runs without turning one spike into a half-day alert.
            keep_firing_for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Immich context search slow: {{ $value | printf \"%.2f\" }}s (>3s). Check BOTH residency gauges, not just clip_index: immich_clip_index_cached_pct (quantized codes) and immich_smart_search_toast_cached_pct (the full-precision vectors the re-rank reads). A hot clip_index next to a cold TOAST is the known shape. Prewarm runs in the immich-search-probe CronJob."
          - alert: ImmichSmartSearchIndexSlow
            # The old ImmichSmartSearchSlow semantic, now pointed at the series it
            # was always describing: a bare ANN scan that DOES use the vchordrq
            # index. Normal is 70-95 ms. This firing means the index or the buffer
            # cache is unhealthy. If this is quiet while ImmichSmartSearchSlow
            # fires, the index is fine and the cost is the query plan.
            expr: immich_smart_search_index_seconds{job="immich-search-probe"} >= 0 and immich_smart_search_index_seconds{job="immich-search-probe"} > 1
            for: 15m
            keep_firing_for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Immich indexed ANN scan slow: {{ $value | printf \"%.2f\" }}s (>1s, normal 0.07-0.095s) — the vchordrq index path itself is degraded, check clip_index and smart_search TOAST residency"
          - alert: ImmichSmartSearchToastColdCache
            # Gauge is emitted by the immich-search-probe CronJob defined in
            # stacks/immich/main.tf — the two move together.
            # Backstop for the half of the read path that went unmeasured until
            # 2026-09-06. pg_prewarm does not descend into TOAST, so warming
            # smart_search warmed a 13MB stub and left ~706MB of vectors cold
            # while immich_clip_index_cached_pct still read 100%.
            # Despite the name, the gauge covers the smart_search heap AND its
            # TOAST: Immich v4.0.0 stores the vectors inline as halfvec, the
            # TOAST is empty, and a TOAST-only gauge read 0% (fired 2026-12-19).
            expr: immich_smart_search_toast_cached_pct{job="immich-search-probe"} >= 0 and immich_smart_search_toast_cached_pct{job="immich-search-probe"} < 50
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Immich smart_search TOAST only {{ $value | printf \"%.1f\" }}% resident (<50%) — the vchordrq re-rank vectors are cold, expect slow context search even if clip_index reads 100%"
          - alert: ImmichClipIndexColdCache
            expr: immich_clip_index_cached_pct{job="immich-search-probe"} >= 0 and immich_clip_index_cached_pct{job="immich-search-probe"} < 50
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Immich clip_index only {{ $value | printf \"%.0f\" }}% resident in PG shared_buffers — smart search will be slow (the prewarm step of immich-search-probe may be failing)"
          - alert: ImmichSearchProbeStale
            expr: time() - immich_smart_search_probe_last_run_timestamp{job="immich-search-probe"} > 1800
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Immich search probe has not reported in {{ $value | printf \"%.0f\" }}s — immich-search-probe CronJob may be broken"
          # The shared Stremio account must carry no raw torrent rows: a London
          # device would torrent from the flat's line, which the ISP objects to.
          # Torrent rows play only through "P2P via Sofia" (stacks/servarr/aiostreams,
          # files/p2p_row.py). The stremio-torrent-guard CronJob (aiostreams ns,
          # hourly, files/torrent_row_guard.py) counts infoHash rows per addon.
          - alert: StremioTorrentRowsOnAccount
            expr: max by (addon) (stremio_torrent_rows{job="stremio-torrent-guard"}) > 0
            for: 0m
            labels:
              severity: warning
            annotations:
              summary: "Stremio addon {{ $labels.addon }} gives the shared account raw torrent rows, so London devices would torrent on the flat's line. Remove the addon, or turn P2P off in Viktor's main AIOStreams config (only variant p2p may have it)."
          - alert: StremioTorrentGuardStale
            expr: (time() - stremio_torrent_guard_last_run_timestamp{job="stremio-torrent-guard"}) > 3 * 3600 or stremio_torrent_guard_success{job="stremio-torrent-guard"} == 0 or absent(stremio_torrent_guard_last_run_timestamp{job="stremio-torrent-guard"})
            for: 2h
            labels:
              severity: warning
            annotations:
              summary: "stremio-torrent-guard has not checked the shared Stremio account for torrent rows in 3 hours, or its session key stopped working (Vault secret/viktor stremio_guard_authkey). kubectl logs -n aiostreams job/<latest stremio-torrent-guard job>"
          # Photos the job pipeline dropped. Immich chains metadataExtraction ->
          # thumbnailGeneration through BullMQ; a job that exhausts its retries or
          # was never enqueued (server died between saving the asset and queueing)
          # is never looked at again, and the photo shows a grey tile forever. The
          # immich-thumbnail-reconcile CronJob (immich ns, 04:40) re-enqueues those
          # nightly, so these alerts fire only when it CANNOT fix something.
          #
          # Repairable = readable original, so a sustained non-zero means the
          # reconciler ran and the repair did not take. Damaged originals are
          # excluded by design (immich_thumbnail_unrepairable_assets tracks those
          # separately and is deliberately NOT alerted — 110 assets lost their
          # bytes in the NFS-migration era and no retry brings them back).
          - alert: ImmichThumbnailRepairNotTaking
            expr: immich_thumbnail_repairable_assets{job="immich-thumbnail-reconcile"} > 0
            for: 26h
            labels:
              severity: warning
            annotations:
              summary: "{{ $value | printf \"%.0f\" }} Immich photos still have no thumbnail after a reconcile run — readable originals, so regenerate-thumbnail is failing; check the immich-thumbnail-reconcile Job logs"
          # An owner we hold no API key for. POST /api/assets/jobs enforces
          # asset.update per asset and admin does not cross users, so the
          # reconciler can only repair owners whose key is in Vault secret/immich
          # (viktor_api_key, anca_api_key). Add one to fix.
          - alert: ImmichThumbnailRepairUnowned
            expr: immich_thumbnail_repair_unowned{job="immich-thumbnail-reconcile"} > 0
            for: 26h
            labels:
              severity: warning
            annotations:
              summary: "{{ $value | printf \"%.0f\" }} repairable Immich photos belong to a user with no API key in Vault — add <user>_api_key to secret/immich so the reconciler can reach them"
          - alert: ImmichThumbnailReconcileStale
            expr: time() - immich_thumbnail_reconcile_last_run_timestamp{job="immich-thumbnail-reconcile"} > 172800
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "Immich thumbnail reconciler has not reported in {{ $value | printf \"%.0f\" }}s (>48h) — the self-heal for dropped thumbnail jobs is not running"
          # Outcome check for the upload -> thumbnail pipeline (added 2026-11-02),
          # fed every 10 min by the immich-thumbnail-freshness CronJob. From
          # 2026-10-23 to 2026-11-02 uploads waited 3-21 hours for a thumbnail
          # (a hung NFS 4.2 copy jammed the storage-template queue, then the
          # worker died) and no existing alert fired. Counts uploads from the
          # last 6h that are older than 15 min and still have no thumbnail; a
          # healthy upload gets one in 2-3 s. Gated on jobs still queued in the
          # upload pipeline (2026-11-03): an undecodable file leaves an upload
          # without a thumbnail but every queue empty, and held this alert 47
          # min after the backlog cleared. Every real delay so far left jobs
          # queued (dead worker, hung move, backlog).
          - alert: ImmichThumbnailsLagging
            expr: |
              immich_thumbnail_pending_assets{job="immich-thumbnail-freshness"} > 0
              and on()
              sum(immich_job_queue_jobs{job="immich-thumbnail-freshness"}) > 0
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "{{ $value | printf \"%.0f\" }} Immich uploads are over 15 min old with no thumbnail — check queue depths in Redis (immich_bull:<queue>:wait/active) and the immich-worker log"
          - alert: ImmichThumbnailFreshnessStale
            expr: time() - immich_thumbnail_freshness_last_run_timestamp{job="immich-thumbnail-freshness"} > 3600
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Immich thumbnail freshness check has not reported in {{ $value | printf \"%.0f\" }}s — ImmichThumbnailsLagging is blind until it does"
          # Immich HTTP error volume — ABSOLUTE RATES, not ratios (added 2026-09-01).
          #
          # Immich is already covered by HighService4xxRate (>30%),
          # HighServiceErrorRate (>10%) and IngressErrorRate5xxHigh (>5%), and it
          # is excluded from none of them. Over the 7 days around the 2026-08-31
          # missing-thumbnail incident all three only ever reached `pending` and
          # none fired, so the event that put 1,139 thumbnail 404s in the access
          # log was invisible to alerting.
          #
          # A ratio does not work for this service. Immich's traffic is bursty and
          # mostly idle (about 5 req/min overnight), so a handful of 404s from
          # someone scrolling past the 110 known-dead photos takes the 4xx ratio to
          # 93% on a 5m window and still 76% on 30m. Raising the traffic floor does
          # not fix it: the ratio is meaningless whenever the denominator is small,
          # which here is most of the day. Absolute rate asks the question actually
          # worth asking — "are errors happening at a rate a person would notice?"
          #
          # 499 is EXCLUDED from the 4xx rule, and that exclusion is what makes the
          # threshold usable. Traefik logs a browser cancelling an in-flight image
          # as 499, which is ordinary behaviour when scrolling a photo grid (718 of
          # them in one day here, and every routine "burst" over 7 days turned out
          # to be scroll-cancels). Counting them made ordinary browsing look like
          # an incident.
          #
          # Thresholds from 7 days of measurement (15m windows):
          #   real 4xx  median 0/min, p95 0.08, p99 0.74, max 63.8
          #             above 5/min in exactly 4 windows, all of them the incident
          #   5xx       median 0/min, p95 0, max 1.17, only one window above 1/min
          # So both fire on the incident and on nothing else in that week.
          #
          # Known permanent contributors, deliberately left inside the numbers
          # because they are small and their absence would be its own signal: the
          # 110 photos with destroyed originals (see the reconciler alerts above),
          # the /share/<key>/photos/<id> deep-link 404 (upstream immich #27786),
          # and about 900/day of `GET /api/map/markers?...&fileCreatedBefore=` 400s
          # from the web UI sending an empty date. Together those are ~0.6/min,
          # well under the 5/min floor.
          - alert: ImmichHTTP4xxElevated
            expr: |
              sum by (service) (
                rate(traefik_service_requests_total{service=~"immich-immich-server-.*",code=~"4..",code!="499"}[15m])
              ) * 60 > 5
              and on() (time() - process_start_time_seconds{job="prometheus"}) > 1800
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Immich 4xx at {{ $value | printf \"%.1f\" }}/min (threshold 5/min, excludes 499 scroll-cancels) — baseline is 0"
              description: "Sustained client errors on immich-server. Find the shape with: homelab logs query '{namespace=\"traefik\"} |= \"immich-immich-immich-viktorbarzin-me@kubernetes\" |~ \"HTTP/[0-9.]+\\\" 4[0-9][0-9] \"' --since 1h — then group by path. A wall of /api/assets/<id>/thumbnail 404s means the generation pipeline dropped work; check immich_thumbnail_stuck_assets and the immich-thumbnail-reconcile CronJob."
          - alert: ImmichHTTP5xxElevated
            expr: |
              sum by (service) (
                rate(traefik_service_requests_total{service=~"immich-immich-server-.*",code=~"5.."}[15m])
              ) * 60 > 1
              and on() (time() - process_start_time_seconds{job="prometheus"}) > 1800
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Immich 5xx at {{ $value | printf \"%.1f\" }}/min (threshold 1/min) — baseline is zero"
              description: "Server-side errors on immich-server, which normally emits none. Fires well below IngressErrorRate5xxHigh's 5% ratio, so treat it as the early warning. Check `kubectl -n immich get pods` and the immich-api logs; a Keel minor-version roll can produce a brief 502 burst, which should clear inside the 10m hold."
          # Downloads that were left partial. Traefik writes its 200 and
          # Content-Length before the body, so a transfer that dies part-way is
          # logged as an ordinary success and the recipient is left with a
          # truncated JPEG — correct on top, flat grey below the cut. That went
          # unnoticed until someone reported the grey photo (2026-08-29).
          #
          # Deliberately NOT alerting on immich_original_downloads_cut: a cut
          # response is routine on a mobile connection and HTTP range requests
          # recover it. In the session that prompted this, 5 of 9 assets were
          # cut and 4 resumed cleanly. `unrecovered` was the 1 that really was
          # broken, which is the number worth a Slack line.
          - alert: ImmichDownloadsLeftPartial
            expr: immich_original_downloads_unrecovered{job="immich-download-truncation"} > 0
            for: 30m
            keep_firing_for: 2h
            labels:
              severity: warning
            annotations:
              summary: "{{ $value | printf \"%.0f\" }} Immich download(s) left partial in the last hour — recipient holds a truncated file (grey below the cut). Check the immich-download-truncation job log for the asset ids and client."
          - alert: ImmichDownloadTruncationProbeStale
            expr: immich_download_truncation_probe_success{job="immich-download-truncation"} == 0 or absent(immich_download_truncation_probe_success{job="immich-download-truncation"})
            for: 3h
            labels:
              severity: warning
            annotations:
              summary: "immich-download-truncation probe failing or absent for 3h — nothing is watching for partial downloads (it needs both Loki and the immich DB)."
      - name: Traefik QUIC socket
        rules:
          # Traefik terminates HTTP/3 on ONE shared UDP socket per pod, sized by
          # the node's net.core.rmem_max. On a node left at the Ubuntu default
          # the socket lands at 425984 bytes, overflows under ACK bursts, and
          # quic-go loses ACKs until transfers stall and die — 55 of 70 large
          # downloads truncated over 7 days (2026-08-29, fixed by
          # playbooks/k8s-node-tuning.yml).
          #
          # This reads the counter from INSIDE the Traefik pod's network
          # namespace, via the quic-socket-metrics sidecar. The node-exporter
          # DaemonSet cannot see it: it runs hostNetwork=true and sat at 0 for
          # the whole incident while the pod's own counter was at 449.
          #
          # Any non-zero rate is worth knowing about — these are packets the
          # kernel threw away, and the failure they cause is silent.
          - alert: TraefikQUICSocketDropping
            expr: increase(node_netstat_Udp_RcvbufErrors{service="traefik-quic-socket-metrics"}[15m]) > 0
            for: 5m
            keep_firing_for: 1h
            labels:
              severity: warning
            annotations:
              summary: "Traefik pod {{ $labels.instance }} dropped UDP packets on its QUIC socket ({{ $value | printf \"%.0f\" }} in 15m) — HTTP/3 downloads will truncate silently. Check net.core.rmem_max on its node against playbooks/k8s-node-tuning.yml."
      - name: Tailscale subnet router
        rules:
          # The OPNsense subnet router (tailnet 100.64.0.17, tag:infra; pfSense's 100.64.0.9 before the cutover) is what
          # lets Tailscale clients reach the Sofia LAN. It sat `Logged out` from
          # ~2026-07-18 to 2026-08-03 with nobody noticing, which is why these
          # exist. Gauges come from the tailscale-subnet-router-probe CronJob
          # (headscale ns, every 6h), which joins the tailnet as an ephemeral
          # tag:probe node and pulls HTTP through the subnet routes.
          # Runbook: docs/runbooks/opnsense-tailscale-subnet-router.md
          - alert: TailscaleSubnetRouterDown
            expr: tailscale_subnet_router_up{job="tailscale-subnet-router-probe"} == 0
            # 6h cadence: a single failed run must alert, so `for` only needs to
            # outlast evaluation jitter, not a second sample.
            for: 10m
            labels:
              severity: warning
              subsystem: vpn
            annotations:
              summary: "Tailscale subnet router (OPNsense 100.64.0.17) did not answer a tailnet ping — Tailscale clients cannot reach the Sofia LAN. Check `tailscale status` on OPNsense; settings come from ansible-playbook playbooks/opnsense.yml --tags tailscale"
          - alert: TailscaleLanUnreachableViaTailnet
            # Route-level: the router answers but traffic does not traverse a
            # subnet route (pf/NAT drift, route un-approved, remote WG leg down).
            expr: tailscale_subnet_route_reachable{job="tailscale-subnet-router-probe"} == 0
            for: 10m
            labels:
              severity: warning
              subsystem: vpn
            annotations:
              summary: "Tailscale clients cannot reach {{ $labels.route }} (probe target {{ $labels.target }}) through the subnet router — route may be unapproved in Headscale, or pfSense NAT/pf rules drifted"
          - alert: TailscaleSubnetRouterProbeStale
            # Backstop for the probe itself: covers a broken CronJob AND the
            # tag:probe pre-auth key expiring. 13h ~= two missed 6h runs.
            expr: time() - tailscale_subnet_router_probe_last_run_timestamp{job="tailscale-subnet-router-probe"} > 46800
            for: 10m
            labels:
              severity: warning
              subsystem: vpn
            annotations:
              summary: "Tailscale subnet-router probe has not reported in {{ $value | printf \"%.0f\" }}s (>2 missed runs) — the probe CronJob or its tag:probe pre-auth key may be broken; LAN reachability is UNVERIFIED, not necessarily broken"
          - alert: TailscaleProbeReachesApiServer
            # The negative check (stacks/headscale/subnet-router-probe.tf):
            # the role-less tag:probe node must not reach the k8s API server.
            # Since the device registry pushes Device role grants into the
            # policy (ADR-0059 phase 2), a 1 means a grant leaked to a node
            # without that role. Tests: tests/device-registry-tailnet-alerts.test.sh.
            expr: tailscale_probe_apiserver_reachable{job="tailscale-subnet-router-probe"} == 1
            for: 10m
            labels:
              severity: critical
              subsystem: vpn
            annotations:
              summary: "A role-less tailnet node reached the k8s API server"
              description: "The tailscale-subnet-router-probe node (tag:probe, no Device role) got an answer from 10.0.20.100:6443 through the tailnet. Either a Device role grant reaches nodes without that role, or the base policy opened the API server to tag:probe. Turn the registry push off (TAILNET_PUSH=off in stacks/wifi), load the base from Vault, then compare the live policy with the base and the role table. Runbook: docs/runbooks/headscale-policy.md."
      # Alerts on Home Assistant sensors at ha-sofia (the Sofia home). emo builds
      # the sensors in Home Assistant; Prometheus scrapes every HA entity as
      # haos_* metrics with an `entity` label (job haos), and the alert rules
      # live here. emo is subscribed to this whole group on his phone at
      # notify.viktorbarzin.me, and a group choice covers rules added later, so a
      # new rule here reaches him with no other step. Rules move here from
      # ha-sofia automations that only notified; automations that also act
      # (reload an integration, set a helper, switch something) stay in Home
      # Assistant. How emo adds one: ha-sofia's AGENTS.md, "Alerts". Text for
      # people: notification_* annotations in Bulgarian, summary in English.
      - name: "Sofia home (Home Assistant)"
        rules:
          # Was the ha-sofia automation "Disk usage alert" (2026-11-21).
          - alert: HaSofiaDiskUsageHigh
            expr: max(haos_sensor_unit_percent{job="haos", entity="sensor.disk_usage_percent"}) > 70
            for: 1m
            labels:
              severity: warning
            annotations:
              summary: "ha-sofia's disk is {{ $value | printf \"%.0f\" }}% full (threshold 70%): check storage and consider a lower recorder purge_keep_days"
              notification_title: "ha-sofia: дискът е {{ $value | printf \"%.0f\" }}% пълен"
              notification_body: "Дискът на Home Assistant в София е запълнен над 70%. Провери мястото; може да намалиш purge_keep_days на recorder."
              notification_resolved_title: "ha-sofia: дискът отново е под 70%"
              notification_resolved_body: "Мястото на диска на Home Assistant в София е нормално."
          # Was the ha-sofia automation "Гараж — прегряване (независим пазач)"
          # (2026-11-21): R730 inlet above 34 °C (its rated ceiling is 35) or the
          # garage above 30 °C. The two readings come by separate paths, so one
          # frozen source does not blind the other: the inlet straight from the
          # iDRAC over SNMP (job snmp-idrac, every 30s, in tenths of a degree),
          # the garage from Tuya through Home Assistant. Home Assistant's own
          # inlet sensor is itself read from this Prometheus series, so going
          # through it only added a round trip. A missing source has its own
          # alerts (iDRACSNMPMetricsMissing, HomeAssistantMetricsMissing).
          - alert: GarageOverheating
            expr: |
              max(r730_idrac_temperatureProbeReading{job="snmp-idrac", temperatureProbeLocationName="System Board Inlet Temp"}) / 10 > 34
              or max(haos_sensor_temperature_celsius{job="haos", entity="sensor.temperatura_vlazhnost_garazh_temperature"}) > 30
            for: 1m
            labels:
              severity: warning
            annotations:
              summary: 'Garage overheating: R730 inlet {{ with query `max(r730_idrac_temperatureProbeReading{job="snmp-idrac", temperatureProbeLocationName="System Board Inlet Temp"}) / 10` }}{{ . | first | value | printf "%.1f" }} °C{{ else }}no reading{{ end }} (limit 34, rated ceiling 35), garage {{ with query `max(haos_sensor_temperature_celsius{entity="sensor.temperatura_vlazhnost_garazh_temperature"})` }}{{ . | first | value | printf "%.1f" }} °C{{ else }}no reading{{ end }} (limit 30)'
              notification_title: "Гаражът прегрява"
              notification_body: 'Вход на R730: {{ with query `max(r730_idrac_temperatureProbeReading{job="snmp-idrac", temperatureProbeLocationName="System Board Inlet Temp"}) / 10` }}{{ . | first | value | printf "%.1f" }} °C{{ else }}няма данни{{ end }} (каталожен таван 35 °C). Гараж: {{ with query `max(haos_sensor_temperature_celsius{entity="sensor.temperatura_vlazhnost_garazh_temperature"})` }}{{ . | first | value | printf "%.1f" }} °C{{ else }}няма данни{{ end }}. Влажност: {{ with query `max(haos_sensor_humidity_percent{entity="sensor.temperatura_vlazhnost_garazh_humidity"})` }}{{ . | first | value | printf "%.0f" }} %%{{ else }}няма данни{{ end }}.'
              notification_resolved_title: "Гаражът вече не прегрява"
              notification_resolved_body: "Входът на R730 е под 34 °C и гаражът е под 30 °C."
          # Sofia Flint 4 router (2026-12-15): when the connection table is
          # full, the router drops new connections and the internet looks down.
          # The limit is 65536 (scripts/sofia-flint/cutover.py); on the day of
          # the swap it peaked at 19,733 against GL's default of 23,768.
          - alert: FlintSofiaConntrackHigh
            expr: max(node_nf_conntrack_entries{job="flint-sofia"} / node_nf_conntrack_entries_limit{job="flint-sofia"}) > 0.85
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Sofia Flint connection table is {{ $value | humanizePercentage }} full: new connections are dropped at 100%. Find the source host in /proc/net/nf_conntrack on 192.168.1.1."
              notification_title: "Рутерът Flint: таблицата с връзки е {{ $value | humanizePercentage }} пълна"
              notification_body: "При 100% рутерът спира нови връзки и интернетът изглежда спрял. Виж кое устройство отваря толкова връзки (табло Мрежа и IT, изглед Flint)."
              notification_resolved_title: "Рутерът Flint: таблицата с връзки е под 85%"
              notification_resolved_body: "Броят връзки през рутера в София е нормален."
      - name: Power
        rules:
          - alert: OnBattery
            expr: ups_upsSecondsOnBattery > 0
            for: 30m
            labels:
              severity: critical
            annotations:
              summary: "UPS on battery: {{ $value | printf \"%.0f\" }}s"
          # Email to Viktor every 10 minutes while on battery (route
          # email-viktor). upsOutputSource 5 = battery; the seconds counter is
          # the second signal. for: 1m needs three 30s scrapes, so a sub-minute
          # transfer, which the NAS already emails about, sends nothing here.
          # Not an OnBattery inhibit target, so it keeps going in a PowerOutage.
          - alert: UPSOnBatteryEmail
            expr: count by (instance) (ups_upsOutputSource == 5 or ups_upsSecondsOnBattery > 0)
            for: 1m
            labels:
              severity: critical
            annotations:
              summary: '{{ with query "ups_upsEstimatedChargeRemaining" }}{{ . | first | value | printf "%.0f" }}{{ end }}% charge, {{ with query "ups_upsEstimatedMinutesRemaining" }}{{ . | first | value | printf "%.0f" }}{{ end }} min left'
              description: 'Sofia UPS (ups.viktorbarzin.lan) is on battery. Input {{ with query "ups_upsInputVoltage" }}{{ . | first | value | printf "%.0f" }}{{ end }}V, load {{ with query "ups_upsOutputPercentLoad" }}{{ . | first | value | printf "%.0f" }}{{ end }}%, on battery for {{ with query "ups_upsSecondsOnBattery" }}{{ . | first | value | humanizeDuration }}{{ end }}. The NAS watchdog shuts the R730 down below 20 min left.'
              notification_title: 'Sofia UPS on battery: {{ with query "ups_upsEstimatedChargeRemaining" }}{{ . | first | value | printf "%.0f" }}{{ end }}% charge, {{ with query "ups_upsEstimatedMinutesRemaining" }}{{ . | first | value | printf "%.0f" }}{{ end }} min left'
              notification_resolved_title: "Sofia UPS is back on mains power"
              notification_resolved_body: "Mains power is back; the UPS has stopped running on battery."
          - alert: LowUPSBattery
            expr: ups_upsEstimatedMinutesRemaining < 25 and on(instance) ups_upsInputVoltage < 150
            for: 3m  # bumped from 1m for global scrape_interval=2m; snmp-ups job pinned to 30s
            labels:
              severity: critical
            annotations:
              summary: "UPS battery low: {{ $value | printf \"%.0f\" }} min remaining (threshold: 25 min)"
          - alert: PowerOutage
            expr: ups_upsInputVoltage < 150
            for: 3m  # bumped from 1m for global scrape_interval=2m; snmp-ups job pinned to 30s
            labels:
              severity: critical
            annotations:
              summary: "Power outage - input voltage: {{ $value | printf \"%.0f\" }}V (threshold: <150V)"
          # --- NAS power watchdog (scripts/server_safe_poweroff, code-xgcg) ---
          # These fire once the fixed watchdog is deployed to the NAS and pushes
          # to Pushgateway job=powercheck. Until it is deployed, only
          # PowercheckWatchdogNeverReported fires (a deploy nudge).
          - alert: PowercheckWatchdogNeverReported
            expr: absent(powercheck_last_run_timestamp_seconds{job="powercheck"})
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "NAS power watchdog has never pushed metrics — binary/Synology-task/pushgateway path not live yet"
          - alert: PowercheckWatchdogStale
            expr: time() - powercheck_last_run_timestamp_seconds{job="powercheck"} > 1800
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "NAS power watchdog silent for {{ $value | humanizeDuration }} (>30m = 6 missed 5-min cycles)"
          - alert: PowercheckUnhealthy
            expr: powercheck_up{job="powercheck"} == 0
            for: 12m
            labels:
              severity: warning
            annotations:
              summary: "NAS power watchdog cannot read iDRAC power-state and/or UPS SNMP — cannot protect the host"
          - alert: PowercheckShutdownPostFailed
            expr: powercheck_last_shutdown_error{job="powercheck"} == 1
            for: 0m
            labels:
              severity: critical
            annotations:
              summary: "NAS watchdog GracefulShutdown POST FAILED — the shutdown safety path is broken"
          - alert: PowercheckPowerOnPostFailed
            expr: powercheck_last_poweron_error{job="powercheck"} == 1
            for: 0m
            labels:
              severity: critical
            annotations:
              summary: "NAS watchdog power-On POST FAILED — the (now sole) power-on path is broken"
          - alert: PowercheckShutdownIneffective
            expr: powercheck_server_power_on{job="powercheck"} == 1 and (time() - powercheck_last_shutdown_attempt_timestamp_seconds{job="powercheck"}) > 300 and (time() - powercheck_last_shutdown_attempt_timestamp_seconds{job="powercheck"}) < 1800
            for: 0m
            labels:
              severity: critical
            annotations:
              summary: "Watchdog issued a GracefulShutdown but the server is STILL ON — shutdown ineffective"
          # Boot watchdog (spec 008): the same binary's boot mode. During a
          # boot window the host's ssh wrapper may be down on purpose; outside
          # one, a silent wrapper means the watchdog is blind to the next boot
          # (key or host key changed, sshd down). Runbook:
          # docs/runbooks/proxmox-host-restart.md, "The NAS watchdog".
          - alert: PowercheckBootWatchdogBlind
            expr: powercheck_boot_wrapper_up{job="powercheck"} == 0 and on() powercheck_boot_window_open{job="powercheck"} == 0
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "NAS boot watchdog cannot reach the R730's ssh wrapper outside a boot window: it would miss the next hung boot"
          - alert: PowercheckBootReportStuck
            expr: powercheck_boot_pending_posts{job="powercheck"} > 0 or powercheck_boot_pending_issues{job="powercheck"} > 0
            for: 3h
            labels:
              severity: warning
            annotations:
              summary: "NAS boot watchdog has held boot report posts or issues for 3h: Slack or Forgejo refuses them (see the NAS log)"
          - alert: PowercheckBootLogBlind
            expr: powercheck_boot_lc_mark_age_seconds{job="powercheck"} > 7200 and on() powercheck_boot_wrapper_up{job="powercheck"} == 1
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "NAS boot watchdog has not read the iDRAC lifecycle log for 2h while the R730 answers: without it a hang before the network comes up gets no ForceRestart (see the NAS log)"
          # Renamed from HighPowerUsage 2026-08-10: the name was shared with the
          # T4 GPU rule in the "Nvidia Tesla T4 GPU" group. Two unrelated alerts
          # under one alertname means Alertmanager (which groups by alertname)
          # can batch them together, the inhibit-rule target lists cannot address
          # one without the other, and a Slack line reading "[INFO]
          # HighPowerUsage" does not say whether the server or the GPU is hot --
          # only the summary text distinguished them. Both were live; the 6
          # fire/resolve pairs in the 7 days to 2026-08-10 were all this one
          # ("Server power: 322W"). Not in kured's alertFilterRegexp, so the
          # rename does not change reboot gating.
          #
          # Threshold (Viktor, 2026-12-08): the hourly average above 320W. The
          # R730's "System Board Pwr Consumption" reads about 294W in normal use,
          # agent work included, so the old instant reading above 300W fired on
          # an ordinary day. The 1h average smooths the 308-322W spikes that
          # made it cross and clear; keep_firing_for holds one episode together.
          - alert: ServerHighPowerUsage
            expr: avg_over_time(r730_idrac_amperageProbeReading{amperageProbeLocationName="System Board Pwr Consumption"}[1h]) > 320
            for: 15m
            keep_firing_for: 2h
            labels:
              severity: info
              subsystem: r730
            annotations:
              summary: "Server power: {{ $value | printf \"%.0f\" }}W averaged over 1h (threshold: 320W)"
          - alert: UsingInverterEnergyForTooLong
            expr: automatic_transfer_switch_power_mode > 0 and on() ups_upsEstimatedChargeRemaining < 80
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "On inverter with battery draining ({{ $value }}% charge) - may be stuck on inverter"
          - alert: UPSAlarmsActive
            expr: ups_upsAlarmsPresent > 0
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "UPS has {{ $value }} active alarm(s)"
          - alert: UPSBatteryDegraded
            expr: ups_upsBatteryStatus != 2
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "UPS battery status abnormal ({{ $value }}, expected 2=normal)"
          - alert: UPSOverloaded
            expr: ups_upsOutputPercentLoad{upsOutputLineIndex="1"} > 80
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "UPS load: {{ $value }}% (threshold: 80%)"
          - alert: UPSOutputVoltageAbnormal
            expr: ups_upsOutputVoltage{upsOutputLineIndex="1"} < 210 or ups_upsOutputVoltage{upsOutputLineIndex="1"} > 250
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "UPS output voltage: {{ $value }}V (expected 210-250V)"
          - alert: ATSFault
            expr: automatic_transfer_switch_fault != 0
            for: 2m
            labels:
              severity: critical
            annotations:
              summary: "ATS fault detected (value: {{ $value }})"
          - alert: ATSPowerFault
            expr: automatic_transfer_switch_power_fault != 0
            for: 2m
            labels:
              severity: critical
            annotations:
              summary: "ATS power fault detected (value: {{ $value }})"
          # UNITS: automatic_transfer_switch_load_power_watts carries DECIWATTS
          # despite its name. tuya_bridge passes the raw Tuya datapoint straight
          # through (metrics_definition.py does `metrics[code].set(float(val))`
          # with no scaling), and this device reports 0.1 W units.
          # Confirmed 2026-08-10: the raw 1d average is 2218. Read as watts that
          # is 2218 W from this one ATS, against a whole-house
          # fuse_main_active_power averaging 0.651 kW (min 0.238 / max 4.061) --
          # 3.4x the entire house, so the raw reading cannot be watts. The
          # dashboards/ups.json "Current Consumption" panel already divides by 10
          # for the same reason; this rule was the one consumer that did not, so
          # it reported "ATS load: 3351W" for a real 335 W load.
          # Dividing here keeps the trip point at the same 300 W of real load it
          # has always had -- the threshold is deliberately unchanged, only the
          # arithmetic and the message are corrected. The device's rated
          # continuous capacity is not recorded anywhere in this repo; revisit
          # the 300 W number once it is known.
          # keep_firing_for: real load sits between p50 (262 W) and p90 (320 W),
          # so 10m excursions crossed and cleared 32 times in 7 days = 64 Slack
          # posts (fire + resolve). One post per episode now.
          # Threshold raised 300W -> 380W on 2026-08-31. The measured load
          # oscillates between ~165W and ~337W on a roughly 4-minute duty cycle,
          # and the DAILY peak was 304-337W on each of the preceding 7 days
          # (08-24 322, 08-25 315, 08-26 308, 08-27 304, 08-28 325, 08-29 328,
          # 08-30 337). 300W therefore sat inside normal operation and the alert
          # fired whenever the cycle happened to stay high for 10 consecutive
          # minutes, which says nothing about the ATS. 380W is above the
          # observed peak with margin, so a fire means the load genuinely grew.
          - alert: ATSOverload
            expr: (automatic_transfer_switch_load_power_watts / 10) > 380
            for: 10m
            keep_firing_for: 2h
            labels:
              severity: warning
            annotations:
              summary: "ATS load: {{ $value | printf \"%.0f\" }}W (threshold: 380W)"
          - alert: ATSInputVoltageAbnormal
            expr: automatic_transfer_switch_voltage_l1_volts < 200 or automatic_transfer_switch_voltage_l1_volts > 260
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "ATS input voltage: {{ $value | printf \"%.0f\" }}V (expected 200-260V)"
      - name: Server Health
        rules:
          - alert: iDRACSystemUnhealthy
            expr: r730_idrac_globalSystemStatus != 3
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "iDRAC system health state: {{ $value }} (expected 3=OK)"
          - alert: iDRACPowerSupplyUnhealthy
            expr: r730_idrac_powerSupplyStatus != 3
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "iDRAC PSU {{ $labels.member_id }} unhealthy (state: {{ $value }})"
          - alert: iDRACMemoryUnhealthy
            expr: r730_idrac_systemStateMemoryDeviceStatusCombined != 3
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "iDRAC memory subsystem unhealthy (state: {{ $value }})"
          - alert: iDRACStorageDriveUnhealthy
            expr: r730_idrac_physicalDiskComponentStatus != 3
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "iDRAC: {{ $labels.physicalDiskDisplayName }} unhealthy (state: {{ $value }}, expected 3=OK)"
          # The PERC's own roll-up: a degraded or failed virtual disk (a RAID1
          # that lost a mirror), a controller fault or a bad PERC battery turns
          # it non-OK. The iDRAC storage page names the virtual disk.
          - alert: iDRACStorageUnhealthy
            expr: r730_idrac_globalStorageStatus != 3
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "iDRAC storage roll-up is not OK (state: {{ $value }}, expected 3=OK): a virtual disk, the PERC or its battery needs attention"
              description: "Check the iDRAC storage page (https://192.168.1.4, Storage > Overview) for which virtual disk or component. A degraded RAID1 is running on one drive."
          - alert: iDRACBatteryUnhealthy
            expr: r730_idrac_systemStateBatteryStatusCombined != 3
            for: 15m
            labels:
              severity: critical
            annotations:
              summary: "iDRAC battery roll-up is not OK (state: {{ $value }}, expected 3=OK): the PERC (ROMB) or CMOS battery"
              description: "A failed PERC battery makes the controller drop to write-through, and sdc write latency goes from ~0.5 ms to spindle speed. Check: ssh root@192.168.1.127 ipmitool sdr type Battery"
          - alert: iDRACServerPoweredOff
            expr: r730_idrac_systemPowerState != 4
            for: 3m
            labels:
              severity: critical
            annotations:
              summary: "R730 server is not powered on (state: {{ $value }}, expected 4=On)"
          - alert: ProxmoxExporterDown
            expr: pve_up{id="node/pve"} == 0
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "Proxmox exporter cannot reach PVE host"
          - alert: FuseMainFault
            expr: fuse_main_fault != 0
            for: 2m
            labels:
              severity: critical
            annotations:
              summary: "Main fuse panel fault detected"
          - alert: FuseGarageFault
            expr: fuse_garage_fault != 0
            for: 2m
            labels:
              severity: critical
            annotations:
              summary: "Garage fuse panel fault detected"
          - alert: FuseMainHighLeakage
            expr: fuse_main_leakage_current > 30
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "Main fuse leakage current: {{ $value }}mA (threshold: 30mA)"
          - alert: FuseGarageHighLeakage
            expr: fuse_garage_leakage_current > 30
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "Garage fuse leakage current: {{ $value }}mA (threshold: 30mA)"
          - alert: FuseMainOvertemperature
            expr: fuse_main_temperature > 70
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Main fuse temperature: {{ $value }}°C (threshold: 70°C)"
          - alert: FuseGarageOvertemperature
            expr: fuse_garage_temperature > 70
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Garage fuse temperature: {{ $value }}°C (threshold: 70°C)"
          - alert: FuseMainVoltageAbnormal
            expr: fuse_main_voltage / 10 < 200 or fuse_main_voltage / 10 > 260
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "Main fuse voltage: {{ $value }}V (expected 200-260V)"
          - alert: FuseGarageVoltageAbnormal
            expr: fuse_garage_voltage / 10 < 200 or fuse_garage_voltage / 10 > 260
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "Garage fuse voltage: {{ $value }}V (expected 200-260V)"
      - name: Thermostats
        rules:
          - alert: ThermostatOverheating
            expr: >
              thermostat_hol_temp_current > 400
              or thermostat_master_bedroom_temp_current > 400
              or thermostat_office_temp_current > 400
              or thermostat_kids_room_temp_current > 400
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Thermostat temperature {{ $value | printf \"%.1f\" }} (x10 °C) exceeds 40°C"
          - alert: ThermostatFreezing
            expr: >
              thermostat_hol_temp_current < 50
              or thermostat_master_bedroom_temp_current < 50
              or thermostat_office_temp_current < 50
              or thermostat_kids_room_temp_current < 50
            for: 15m
            labels:
              severity: critical
            annotations:
              summary: "Thermostat temperature {{ $value | printf \"%.1f\" }} (x10 °C) below 5°C — risk of freezing"
          - alert: ThermostatHumidityHigh
            expr: >
              thermostat_hol_humidity > 80
              or thermostat_master_bedroom_humidity > 80
              or thermostat_office_humidity > 80
              or thermostat_kids_room_humidity > 80
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "Thermostat humidity {{ $value }}% exceeds 80%"
      - name: Metric Staleness
        rules:
          - alert: UPSMetricsMissing
            expr: absent(ups_upsInputVoltage)
            for: 10m
            labels:
              severity: critical
            annotations:
              summary: "UPS metrics missing for 10m - check SNMP exporter and ups.viktorbarzin.lan"
          - alert: iDRACRedfishMetricsMissing
            expr: absent(r730_idrac_powerSupplyCurrentInputVoltage)
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "iDRAC SNMP PSU input voltage metric missing for 10m - check SNMP exporter and idrac.viktorbarzin.lan"
          - alert: iDRACSNMPMetricsMissing
            expr: absent(r730_idrac_globalSystemStatus)
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "iDRAC SNMP health metric (globalSystemStatus) missing for 10m - check SNMP exporter and idrac.viktorbarzin.lan"
          - alert: ATSMetricsMissing
            expr: absent(automatic_transfer_switch_power_mode)
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "ATS metrics missing for 15m - check tuya-bridge pod"
          - alert: FuseMainMetricsMissing
            expr: absent(fuse_main_voltage)
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Fuse main panel metrics missing for 15m - check tuya-bridge pod"
          - alert: FuseGarageMetricsMissing
            expr: absent(fuse_garage_voltage)
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Fuse garage panel metrics missing for 15m - check tuya-bridge pod"
          - alert: ThermostatHolMetricsMissing
            expr: absent(thermostat_hol_temp_current)
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Thermostat hol metrics missing for 15m - check tuya-bridge pod"
          - alert: ThermostatMasterBedroomMetricsMissing
            expr: absent(thermostat_master_bedroom_temp_current)
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Thermostat master bedroom metrics missing for 15m - check tuya-bridge pod"
          - alert: ThermostatOfficeMetricsMissing
            expr: absent(thermostat_office_temp_current)
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Thermostat office metrics missing for 15m - check tuya-bridge pod"
          - alert: ThermostatKidsRoomMetricsMissing
            expr: absent(thermostat_kids_room_temp_current)
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Thermostat kids room metrics missing for 15m - check tuya-bridge pod"
          - alert: TuyaCloudDown
            expr: count(({__name__=~".*_tuya_cloud_up"}) == 0) > 0
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Tuya Cloud rejecting calls for a certain auth/permission/subscription reason ({{ $value }} device(s) affected) — transient 501/5xx errors no longer trip this alert. Find the actual code in the bridge logs: kubectl -n tuya-bridge logs deploy/tuya-bridge | grep auth=true  (28841002 = trial expired, renew at iot.tuya.com; 1106 = permission deny; ERR_CLOUDKEY = bad key/secret, rotate TINYTUYA_API_KEY)."
          - alert: ProxmoxMetricsMissing
            expr: absent(pve_up)
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Proxmox metrics missing for 10m - check proxmox-exporter pod"
          - alert: HomeAssistantMetricsMissing
            expr: absent(up{job="haos"})
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Home Assistant (ha-sofia) metrics missing for 10m - check HA Prometheus integration"
      - name: Storage
        rules:
          - alert: NodeFilesystemFull
            expr: (node_filesystem_avail_bytes{fstype!~"tmpfs|fuse.*"} / node_filesystem_size_bytes) * 100 < 5
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Disk {{ $labels.mountpoint }} on {{ $labels.instance }}: {{ $value | printf \"%.1f\" }}% free (threshold: 5%)"
          # PVAutoExpanding removed — was info-only at >80% used, but
          # pvc-autoresizer's threshold is 10% free (= 90% used), so the
          # alert always fired ~10 percentage points before any action
          # was needed. Real failures are caught by PVFillingUp (autoresizer
          # didn't keep up) and PVPredictedFull (trend toward exhaustion).
          - alert: PVFillingUp
            expr: (kubelet_volume_stats_used_bytes / kubelet_volume_stats_capacity_bytes) * 100 > 95 and kubelet_volume_stats_capacity_bytes < 1099511627776
            for: 10m
            labels:
              severity: critical
            annotations:
              summary: "PV {{ $labels.persistentvolumeclaim }} in {{ $labels.namespace }}: {{ $value | printf \"%.0f\" }}% used — pvc-autoresizer didn't expand in time (storage_limit reached, expansion failing, or no autoresizer annotations)"
          # The `used > 50%` floor (added 2026-12-10): a 6h predict_linear
          # reads the rising half of any sawtooth volume as a trend. Redis
          # rewrites its AOF only at 1gb (43 MB base, ~240 MB/h climb, 5Gi
          # PVC), so every climb projected to ~6.6 GB and fired at 9% used;
          # it can never pass ~1.1 GB. Measured over 26 weeks to 2026-12-10:
          # the rule fired on 20 PVCs, and only 2 ever filled (vault
          # audit-vault-1, technitium primary config). Both fired at >= 98%
          # used. Every firing below 50% (redis 9%, garage-data 14%, rybbit
          # clickhouse 17%, the dbaas pg/mysql PVCs 31-45%, ...) was a WAL,
          # merge or AOF sawtooth that never got past 90%. Above 50%, a
          # volume that really fills within 24h still leaves >= 12h warning.
          #
          # The ceiling is the larger of the volume's size now and its
          # pvc-autoresizer storage_limit (added 2026-12-10). A volume with a
          # limit grows by itself at its threshold, so it is full only when
          # the projection passes the limit. garage-data-encrypted (limit
          # 100Gi, 30Gi now) fired at 59% used on 2026-12-10: a 4 h wrongmove
          # image upload (2.9 GB, ~25k PUTs, then flat) projected 51.6 GB in
          # 24 h against its 31.5 GB size, while the resizer would have taken
          # it to 45Gi at 80%. The two real fills in 26 weeks (vault audit at
          # its 10Gi limit, technitium) and garage-meta at its old 10Gi limit
          # (infra#241) still fire: there size == limit.
          - record: pvc:resize_storage_limit:bytes
            # PromQL cannot turn "100Gi" into a number, so each storage_limit
            # value used in the repo is listed. A PVC whose value is missing
            # here falls back to its current size, the old behaviour; add
            # the value when you use a new one
            # (grep -rh 'resize.topolvm.io/storage_limit' stacks modules).
            expr: |
              max by (namespace, persistentvolumeclaim) (
                kube_persistentvolumeclaim_annotations{annotation_resize_topolvm_io_storage_limit="5Gi"} * (5 * 1073741824)
                or kube_persistentvolumeclaim_annotations{annotation_resize_topolvm_io_storage_limit="8Gi"} * (8 * 1073741824)
                or kube_persistentvolumeclaim_annotations{annotation_resize_topolvm_io_storage_limit="10Gi"} * (10 * 1073741824)
                or kube_persistentvolumeclaim_annotations{annotation_resize_topolvm_io_storage_limit="20Gi"} * (20 * 1073741824)
                or kube_persistentvolumeclaim_annotations{annotation_resize_topolvm_io_storage_limit="30Gi"} * (30 * 1073741824)
                or kube_persistentvolumeclaim_annotations{annotation_resize_topolvm_io_storage_limit="40Gi"} * (40 * 1073741824)
                or kube_persistentvolumeclaim_annotations{annotation_resize_topolvm_io_storage_limit="50Gi"} * (50 * 1073741824)
                or kube_persistentvolumeclaim_annotations{annotation_resize_topolvm_io_storage_limit="60Gi"} * (60 * 1073741824)
                or kube_persistentvolumeclaim_annotations{annotation_resize_topolvm_io_storage_limit="80Gi"} * (80 * 1073741824)
                or kube_persistentvolumeclaim_annotations{annotation_resize_topolvm_io_storage_limit="100Gi"} * (100 * 1073741824)
                or kube_persistentvolumeclaim_annotations{annotation_resize_topolvm_io_storage_limit="120Gi"} * (120 * 1073741824)
                or kube_persistentvolumeclaim_annotations{annotation_resize_topolvm_io_storage_limit="200Gi"} * (200 * 1073741824)
                or kube_persistentvolumeclaim_annotations{annotation_resize_topolvm_io_storage_limit="260Gi"} * (260 * 1073741824)
                or kube_persistentvolumeclaim_annotations{annotation_resize_topolvm_io_storage_limit="500Gi"} * (500 * 1073741824)
              )
          # A storage_limit value the record above does not list makes
          # PVPredictedFull compare with the volume's current size and warn
          # early. garage-data-encrypted moved to 260Gi on 2026-12-26 (Postgres
          # WAL archive bucket) without a line here, and its first WAL base
          # backup (22.7 -> 38 GB in 6h) fired PVPredictedFull at 54% used
          # against a 66Gi volume that may grow to 260Gi. This names the
          # value to add instead of a false alarm.
          - alert: PVCResizeLimitUnmapped
            expr: |
              kube_persistentvolumeclaim_annotations{annotation_resize_topolvm_io_storage_limit!=""}
                unless on(namespace, persistentvolumeclaim) pvc:resize_storage_limit:bytes
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "PVC {{ $labels.namespace }}/{{ $labels.persistentvolumeclaim }} has storage_limit {{ $labels.annotation_resize_topolvm_io_storage_limit }}, which the pvc:resize_storage_limit:bytes record does not list"
              description: "Add a line for this value to the pvc:resize_storage_limit:bytes record in stacks/monitoring/modules/monitoring/prometheus_chart_values.tpl. Until then PVPredictedFull compares this PVC with its current size, not its autoresize limit."
          - alert: PVPredictedFull
            expr: |
              predict_linear(kubelet_volume_stats_used_bytes[6h], 3600*24)
                > on(namespace, persistentvolumeclaim) group_left()
                  max by (namespace, persistentvolumeclaim) (
                    pvc:resize_storage_limit:bytes or kubelet_volume_stats_capacity_bytes
                  )
              and kubelet_volume_stats_capacity_bytes < 1099511627776
              and kubelet_volume_stats_used_bytes / kubelet_volume_stats_capacity_bytes > 0.5
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "PV {{ $labels.persistentvolumeclaim }} in {{ $labels.namespace }}: predicted past its size and its autoresize limit within 24h (projected: {{ $value | humanize1024 }}B)"
          - alert: NFSServerUnresponsive
            expr: |
              (
                count by () (
                  sum by (instance) (changes(node_nfs_requests_total[15m])) > 0
                ) or on() vector(0)
              ) < 2
              and on() (time() - process_start_time_seconds{job="prometheus"}) > 900
            for: 10m
            labels:
              severity: critical
            annotations:
              summary: "Only {{ $value | printf \"%.0f\" }} node(s) have NFS activity — Proxmox NFS (192.168.1.127) may be down (need ≥2)"
      # The PVE host's four big storage targets, a month ahead (infra audit
      # 2026-12-26). The value is days until full on a least-squares line
      # through the last 7 or 28 days: the line's value now divided by its
      # slope. It fires below 30 days on either window, and a target whose
      # free space is flat or growing gives a negative number and stays quiet.
      #   - the thin pools pve/data (sdc, the PVC fleet and /srv/nfs's LV) and
      #     sas/data: lvm_snapshot_thinpool_free_pct is FREE percent (100 -
      #     lvs data_percent), pushed once a day at the end of lvm-pvc-snapshot
      #     (nightly-chain, about 01:30 UTC), after the prune. A pre-prune lvs
      #     reads up to ~3 points fuller on sas, so compare with the journal's
      #     post-prune number, not a midday lvs.
      #   - /srv/nfs (pve/nfs-data) and /mnt/backup (sda), node_filesystem
      #     avail bytes from the host's node_exporter.
      # The group runs every 15m: a 28-day range is ~20k samples per series and
      # the thin-pool gauge moves once a day. keep_firing_for holds one episode
      # through a nightly backup that nudges a borderline trend back over 30d.
      - name: Storage forecast
        interval: 15m
        rules:
          - alert: StorageForecastFull
            expr: |
              label_replace(
                predict_linear(lvm_snapshot_thinpool_free_pct{job="lvm-pvc-snapshot", vg=~"pve|sas"}[7d], 0)
                  / -deriv(lvm_snapshot_thinpool_free_pct{job="lvm-pvc-snapshot", vg=~"pve|sas"}[7d]) / 86400 > 0 < 30,
                "trend", "7-day", "", "")
              or label_replace(
                predict_linear(lvm_snapshot_thinpool_free_pct{job="lvm-pvc-snapshot", vg=~"pve|sas"}[28d], 0)
                  / -deriv(lvm_snapshot_thinpool_free_pct{job="lvm-pvc-snapshot", vg=~"pve|sas"}[28d]) / 86400 > 0 < 30,
                "trend", "28-day", "", "")
              or label_replace(
                predict_linear(node_filesystem_avail_bytes{job="proxmox-host", instance="pve-node-r730", mountpoint=~"/srv/nfs|/mnt/backup"}[7d], 0)
                  / -deriv(node_filesystem_avail_bytes{job="proxmox-host", instance="pve-node-r730", mountpoint=~"/srv/nfs|/mnt/backup"}[7d]) / 86400 > 0 < 30,
                "trend", "7-day", "", "")
              or label_replace(
                predict_linear(node_filesystem_avail_bytes{job="proxmox-host", instance="pve-node-r730", mountpoint=~"/srv/nfs|/mnt/backup"}[28d], 0)
                  / -deriv(node_filesystem_avail_bytes{job="proxmox-host", instance="pve-node-r730", mountpoint=~"/srv/nfs|/mnt/backup"}[28d]) / 86400 > 0 < 30,
                "trend", "28-day", "", "")
            for: 1h
            keep_firing_for: 1d
            labels:
              severity: warning
            annotations:
              summary: "{{ with $labels.vg }}Thin pool {{ . }}/data{{ else }}{{ $labels.mountpoint }}{{ end }} on the PVE host fills in {{ $value | printf \"%.0f\" }} days on its {{ $labels.trend }} trend"
              description: "A linear trend, not a measurement: a one-off bulk write inside the window (a restore, a library filling to its cap) steepens it until the window moves past. Find what grew before freeing or growing anything. Runbook: docs/runbooks/proxmox-host.md, \"Storage forecast\"."
          # The hours-scale companion. lvm_snapshot_thinpool_free_pct moves
          # once a day, so StorageForecastFull cannot see a pool that fills
          # overnight: on 2026-12-26/27 the Woodpecker builder left a 0.9 GB
          # Retain volume per pipeline on sas/data, about 12 GB an hour, and
          # the pool would have been full about 10 hours after it started.
          # This reads the Proxmox exporter's storage figures (scraped every
          # 5 min; for an lvmthin storage the used bytes are the thin pool's
          # data). The value is hours until full on the last hour's slope.
          # for: 2h is longer than the window, so one bulk write (a VM disk
          # move of 32 GB took 15 min) leaves the window before the alert can
          # fire, while a write that keeps going does fire. Replayed on the
          # night of the leak it read 6 to 20 hours.
          - alert: ThinPoolFillingFast
            expr: |
              (pve_disk_size_bytes{id=~"storage/pve/(sas-lvm|local-lvm)"} - pve_disk_usage_bytes{id=~"storage/pve/(sas-lvm|local-lvm)"})
                / deriv(pve_disk_usage_bytes{id=~"storage/pve/(sas-lvm|local-lvm)"}[1h]) / 3600 > 0 < 24
            for: 2h
            labels:
              severity: critical
            annotations:
              summary: "Proxmox storage {{ $labels.id }} fills in {{ $value | printf \"%.0f\" }} hours at the last hour's rate"
              description: "Thin pool sas/data (sas-lvm) holds every database volume and local-lvm (pve/data) holds the VM disks and the sdc PVCs; when a thin pool is full, writes to every volume on it fail. Something has written steadily for 2 hours. Find the LV that grows (node_disk_written_bytes_total on the PVE host joined with node_disk_device_mapper_info, or lvs sorted by data_percent) and stop the writer. Released PVs on a Retain class are a known cause. Runbook: docs/runbooks/proxmox-host.md, \"Storage forecast\"."
      - name: K8s Health
        rules:
          # keep_firing_for: a pod that crashloops, recovers, and crashloops again
          # posted a fresh fire+resolve pair each time (9 pairs in 7 days,
          # measured 2026-08-10). 30m is long enough to fold a restart cycle into
          # one alert while still resolving promptly once the pod truly settles.
          - alert: PodCrashLooping
            expr: kube_pod_container_status_waiting_reason{reason="CrashLoopBackOff"} > 0 and on() (time() - process_start_time_seconds{job="prometheus"}) > 900
            for: 5m
            keep_firing_for: 30m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.namespace }}/{{ $labels.pod }}: stuck in CrashLoopBackOff"
          # Rewritten 2026-08-31 (docs/plans/2026-08-31-gpu-vram-admission-and-oom-observability.md).
          # Was: increase(container_oom_events_total{container!=""}[15m]) > 0.
          # That counter lives in the container's cgroup and is recreated at ZERO
          # when the container restarts, which happens about a second after an
          # OOM kill of PID 1, so catching it needed a scrape inside that
          # window. Measured 2026-08-31: 447 series carry container!="" and
          # exactly one had ever been non-zero, against 152 kernel OOM kills on
          # k8s-node5 over the same period — including four dawarich kills the
          # rule never saw. kube_pod_container_status_last_terminated_reason
          # persists past the restart, so it is observable on any scrape while
          # the pod lives.
          # keep_firing_for: the series clears when the pod is replaced (not
          # merely restarted), so a repeating OOM loop reads as one alert.
          # The recency guard (added 2026-09-01, a day after this rule was
          # rewritten) matters as much as the metric choice.
          # last_terminated_reason describes the CURRENT pod's most recent exit
          # and persists for the life of that pod, so on its own the rule fires
          # forever for a container that OOMed once and has been healthy since:
          # on first deployment it immediately reported goflow2 (last OOM
          # 2026-08-09) and paperless-ai (2026-08-21), both of which had been
          # running fine for weeks. That is the mirror image of the counter-based
          # rule it replaced — one could never fire, this one could never stop.
          # Pairing it with a restart in the last hour gives "OOMed AND came back
          # recently", which is the condition worth waking up for.
          - alert: ContainerOOMKilled
            expr: kube_pod_container_status_last_terminated_reason{reason="OOMKilled"} == 1 and on(namespace, pod, container) increase(kube_pod_container_status_restarts_total[1h]) > 0 and on() (time() - process_start_time_seconds{job="prometheus"}) > 900
            for: 5m
            keep_firing_for: 30m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.namespace }}/{{ $labels.pod }}/{{ $labels.container }}: last terminated OOMKilled"
              description: "The container's most recent exit was an OOM kill. Check `kubectl -n {{ $labels.namespace }} describe pod {{ $labels.pod }}` for the restart count, and the container's memory limit against its working set. A Ruby/Python service plateauing just under its limit is usually glibc arena fragmentation — see stacks/dawarich/main.tf for the MALLOC_ARENA_MAX precedent."
          # A long-running pod with no priority class runs at priority 0, below
          # every tiered pod, so the scheduler preempts it first under memory
          # pressure. Classes normally come from Kyverno's
          # inject-priority-class-from-tier (failurePolicy Ignore): a pod created
          # while Kyverno is down gets none for life, and the excluded
          # namespaces (kube-system, kyverno, metallb-system, calico-system)
          # need it set explicitly in their charts. On 2026-10-20 nineteen pods
          # ran this way and kyverno-admission-controller was preempted.
          # post-boot-reconcile recycles tiered pods that miss a class every
          # 10 minutes, so 30m means that did not happen or cannot (excluded
          # namespace). Job pods are left out: they are short-lived.
          - alert: PodWithoutPriorityClass
            expr: |
              count by (namespace, pod) (
                kube_pod_info{priority_class="", created_by_kind!="Job"}
                * on (namespace, pod) group_left() (kube_pod_status_phase{phase="Running"} == 1)
              ) > 0
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.namespace }}/{{ $labels.pod }}: running with no priority class (priority 0, first to be preempted)"
              description: "Kyverno gives every pod the class of its namespace's restart-group label (ADR-0066); post-boot-reconcile recycles a pod it missed. Check the namespace has a restart-group label and Kyverno was up, then recreate the pod. See docs/agents/known-issues.md, 'Pods without a priority class'."
          - alert: PodUnschedulable
            # Until 2026-12-14 this read kube_pod_status_conditions, which
            # kube-state-metrics does not export, so it could never fire. It
            # now reads kube_pod_status_unschedulable. Pods of the low classes
            # (nice-to-have, nice-to-have-gpu, ci, guest; tier-4-aux until the
            # old classes are deleted, ADR-0066) or with no priority class are
            # left out: Viktor accepted on
            # 2026-12-10 that they stop until capacity returns when a worker is
            # lost (ClusterCannotTolerateNonGpuNodeLoss), and on the 2026-12-14
            # drain of k8s-node4 about 15 of them waited 15-22 min for memory.
            # What stays is the case that matters: a protected pod the
            # scheduler cannot place (mysql-v26-0 waited 15 min that night).
            expr: |
              kube_pod_status_unschedulable == 1
                unless on(namespace, pod) kube_pod_info{priority_class=~"|nice-to-have|nice-to-have-gpu|ci|guest|tier-4-aux"}
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "{{ $labels.namespace }}/{{ $labels.pod }}: unschedulable — check resource requests and node affinity"
          - alert: NodeNotReady
            # Opportunistic workers are offline by design (group "Opportunistic nodes").
            expr: |
              kube_node_status_condition{condition="Ready",status="true"} == 0
              unless on(node) kube_node_labels{label_node_role_viktorbarzin_me_opportunistic="true"}
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "Node {{ $labels.node }} is NotReady"
          - alert: NodeConditionBad
            expr: kube_node_status_condition{condition=~"MemoryPressure|DiskPressure|PIDPressure",status="true"} == 1
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.node }}: {{ $labels.condition }} active"
          # `for: 2h` requires the failure to persist across at least 2
          # cron iterations of a typical 5-min/15-min/1h job before paging —
          # transient single-run failures (network blip, upstream timeout)
          # are recovered by the next iteration without alerting.
          #
          # The recency window was widened 3600 -> 21600 on 2026-09-01, because
          # with a 1h window this rule could NEVER FIRE: it required the failure
          # to persist for 2h while the recency clause went false at 1h and reset
          # the `for` timer, so it sat permanently in "pending". That is why
          # paperless-ai's daily rag-index-refresh failed every night for nine
          # days with no notification — the job was failing and the metric was
          # correct, but the rule could not reach firing. Widening the window
          # rather than shortening `for` keeps the intent above intact: still two
          # hours of persistence before anyone is told, now with six hours of
          # room for that to elapse. Verified against live data at the time of
          # the change: the expression matches paperless-ai/rag-index-refresh.
          # STANDALONE Jobs only, since 2026-09-19. CronJob-owned ones belong to
          # CronJobFailingRepeatedly below, which aggregates them per CronJob.
          #
          # This rule is keyed per job_name and every CronJob run makes a new
          # job_name, so one CronJob failing repeatedly raised one alert PER RUN.
          # Measured over 24h: 21 JobFailed instances covering 10 distinct
          # CronJobs, 12 of them helm-unstick alone, and 8 of those 10 ALSO
          # raised CronJobFailingRepeatedly for the same failure. The duplicate
          # was known and written down as acceptable; the per-run fan-out was
          # not, and together they were 31 of the day's alerts where 12 would do.
          #
          # kube_job_owner would be the honest discriminator and is NOT exposed
          # by this cluster's kube-state-metrics (re-checked 2026-09-19, the
          # series does not exist), so ownership is inferred from the name.
          # CronJob-generated names end in a unix-MINUTES stamp, 8 digits until
          # roughly the year 2160. `[0-9]+` was too loose to invert: it also
          # matches k8s-upgrade-master-1-35-8 and k8s-upgrade-preflight-1-35-8,
          # two genuinely standalone Jobs, and silencing a failed cluster
          # upgrade is the last thing this rule should do. Verified against all
          # 188 live Jobs: `[0-9]{8,}` matches every CronJob-owned one and no
          # standalone one, where `[0-9]+` wrongly claimed those two.
          #
          # TERMINAL FAILURES ONLY, since 2026-12-21: `reason!=""`. A Job that
          # Completed after one failed pod has kube_job_status_failed=1 with an
          # EMPTY reason; a Job that really failed has its series under a
          # reason (BackoffLimitExceeded, DeadlineExceeded). The k8s-node2
          # worker of the 2026-12-20 upgrade (its first pod aborted, its retry
          # succeeded) fired this for 3 h while the Job showed Complete.
          # 7-day replay at 15 min: 16 matching steps became 7, only
          # k8s-upgrade-worker-1-35-12-k8s-node2 (9) dropped; all seven failed
          # verify-redis Jobs still match.
          - alert: JobFailed
            expr: |
              kube_job_status_failed{reason!="", job_name!~".+-[0-9]{8,}"} > 0
              and on(namespace, job_name)
              (time() - kube_job_status_start_time) < 21600
            for: 2h
            labels:
              severity: warning
            annotations:
              summary: "Job {{ $labels.namespace }}/{{ $labels.job_name }}: {{ $value | printf \"%.0f\" }} failure(s)"
          # JobFailed cannot fire for a FAST CronJob, and that is why
          # phpipam-dns-sync failed every 15 minutes for 20 hours on
          # 2026-08-04/05 with nothing alerting.
          #
          # `for: 2h` is evaluated per time SERIES, and every CronJob run is a new
          # series because job_name carries the run's schedule index. A failed Job
          # is retained only until failedJobsHistoryLimit newer failures replace
          # it, so at */15 with limit 3 each series lives ~46 minutes. Measured by
          # replaying the JobFailed expression over the outage window
          # (`count_over_time((<expr>)[24h:2m] @ 1785909600)`): every
          # phpipam-dns-sync series topped out at 23 two-minute steps = 46 min,
          # against the 120 min the `for` needs. The rule sat in pending forever.
          # This is a different defect from the recency-window one fixed above,
          # and widening that window did not touch it.
          #
          # Summing over the CronJob instead of the Job gives a series with a
          # stable identity that stays > 0 while ANY of that CronJob's failures is
          # retained, so overlapping 46-minute Jobs add up to one continuous
          # 20-hour signal. The same recency guard is applied per-Job BEFORE the
          # aggregation, which matters because phpIPAM keeps Failed Jobs from
          # weeks ago in history and without it this would fire on those forever.
          # cronjob is derived by stripping the trailing -<index> from job_name;
          # kube_job_owner is not in this cluster's kube-state-metrics allowlist.
          #
          # Replayed over 2026-08-04/05 this holds true for 1442 continuous
          # minutes on phpipam/phpipam-dns-sync, and names the collateral damage
          # too (technitium-ingress-dns-sync, -zone-sync, -password-sync,
          # -dns-optimization all failed in the same window on the same broken
          # auth path). Against live state today it returns zero series.
          #
          # It USED TO overlap JobFailed for SLOW CronJobs, where a single Job's
          # series does survive 2h and both rules fire. That was written down as
          # an acceptable duplicate warning. Measured on 2026-09-19 it was 8 of
          # the day's 31 job alerts, so JobFailed now excludes CronJob-owned
          # Jobs and the two rules no longer describe the same failure twice.
          # A single failure still reaches this rule: the per-Job recency guard
          # keeps a failure countable for 6h, comfortably past the 2h `for`,
          # which is how tripit's one 08:00 event raised it on 2026-09-19.
          - alert: CronJobFailingRepeatedly
            # Two corrections on 2026-09-19, both measured before shipping.
            #
            # REASON: was reason="BackoffLimitExceeded" alone, which missed
            # DeadlineExceeded entirely — 11 occurrences in 7 days, and the
            # reason behind BOTH of the CronJobs that JobFailed was carrying on
            # its own (chesscom-streak, headscale/tailscale-subnet-router-probe).
            # Widening it is what makes handing every CronJob-owned Job to this
            # rule safe. It cannot start catching transient pod retries instead:
            # kube_job_status_failed with an EMPTY reason has no series at all
            # over 7 days here, so every sample this metric produces is already
            # a terminally-failed Job.
            #
            # PATTERN: `[0-9]+` also matched k8s-upgrade-master-1-35-8 and
            # k8s-upgrade-preflight-1-35-8, standalone Jobs with no CronJob,
            # and label_replace then invented the cronjob "k8s-upgrade-master-1-35"
            # for them. `[0-9]{8,}` is the unix-minutes stamp a CronJob actually
            # appends; checked against all 188 live Jobs it matches every
            # CronJob-owned one and no standalone one.
            #
            # LATEST RUN (2026-12-13): the rule fired on ONE failed run for as
            # long as that Job stayed in the 6 h window, even after every later
            # run had succeeded, so a single failure of a */5 or */15 CronJob
            # raised "every run has failed for 2h". On 2026-12-13 the kured
            # reboot of k8s-node2 (02:54-03:09 UTC) failed the 03:00 run of
            # netsec-alerts (ClickHouse, single replica, was down) and of
            # crowdsec-lapi-reconcile; both succeeded from 03:05 on and both
            # still fired 05:00-09:00. It now fires only while (a) the newest
            # failed run is newer than the newest successful one, so a daily
            # job whose last run failed still fires, or (b) 3+ runs failed in
            # the 6 h window, so a flaky job that sometimes recovers still
            # fires. kube-state-metrics here exports only the failed, active
            # and start_time Job series, so "successful" means a Job that is
            # no longer active and has no failure. Replayed over 2026-12-06..13
            # at 15 min steps: 1137 matching series-steps became 403, every
            # cut a frequent job whose later runs passed (netsec-technitium
            # 154->8, crowdsec-lapi-reconcile 71->5, phpipam-import 74->6,
            # technitium-zone-sync 24->2); chesscom-streak (100), acs-archive
            # (24) and k8s-version-check (24) are unchanged.
            #
            # RERUNS (2026-12-20): nightly-chain starts suspended CronJobs as
            # <cronjob>-chain-<YYYYmmddHHMM> and a manual rerun is usually
            # <cronjob>-manual-<epoch>, so the old `(.+)-[0-9]{8,}` invented
            # the cronjobs "broker-sync-backup-chain" and "...-manual", and the
            # successful 00:23 rerun of the failed 00:00 broker-sync-backup
            # chain run never counted against it. The regex now strips an
            # optional -chain/-manual. Second gap, same night: that rerun
            # Completed after one failed pod, which gives kube_job_status_failed
            # an EMPTY-reason series of 1, and `unless failed > 0` called it
            # unsuccessful. "Successful" now excludes only Jobs with a terminal
            # failure reason. 7-day replay at 15 min: 137 matching steps became
            # 130, the only change broker-sync-backup 8 -> 1; every other
            # cronjob identical.
            # `-rerun` added 2026-12-21: a hand rerun of the preempted 00:00
            # Sofia acs-archive run was named acs-archive-rerun-20261220, which
            # the regex turned into cronjob "acs-archive-rerun", so its success
            # never cleared vermont-access/acs-archive. No CronJob name ends in
            # -chain, -manual or -rerun (checked on all live CronJobs).
            expr: |
              sum by (namespace, cronjob) (
                label_replace(
                  kube_job_status_failed{reason=~"BackoffLimitExceeded|DeadlineExceeded", job_name=~".+-[0-9]{8,}"} > 0
                  and on(namespace, job_name)
                  (time() - kube_job_status_start_time) < 21600,
                  "cronjob", "$1", "job_name", "(.+?)(?:-chain|-manual|-rerun)?-[0-9]{8,}"
                )
              ) >= 3
              or
              sum by (namespace, cronjob) (
                label_replace(
                  kube_job_status_failed{reason=~"BackoffLimitExceeded|DeadlineExceeded", job_name=~".+-[0-9]{8,}"} > 0
                  and on(namespace, job_name)
                  (time() - kube_job_status_start_time) < 21600,
                  "cronjob", "$1", "job_name", "(.+?)(?:-chain|-manual|-rerun)?-[0-9]{8,}"
                )
              ) > 0
              and on(namespace, cronjob)
              (
                max by (namespace, cronjob) (
                  label_replace(
                    kube_job_status_start_time{job_name=~".+-[0-9]{8,}"}
                    and on(namespace, job_name)
                    (kube_job_status_failed{reason=~"BackoffLimitExceeded|DeadlineExceeded"} > 0),
                    "cronjob", "$1", "job_name", "(.+?)(?:-chain|-manual|-rerun)?-[0-9]{8,}"
                  )
                )
                > on(namespace, cronjob)
                (
                  max by (namespace, cronjob) (
                    label_replace(
                      kube_job_status_start_time{job_name=~".+-[0-9]{8,}"}
                      and on(namespace, job_name) (kube_job_status_active == 0)
                      unless on(namespace, job_name) (kube_job_status_failed{reason!=""} > 0),
                      "cronjob", "$1", "job_name", "(.+?)(?:-chain|-manual|-rerun)?-[0-9]{8,}"
                    )
                  )
                  or on(namespace, cronjob)
                  max by (namespace, cronjob) (
                    label_replace(
                      kube_job_status_start_time{job_name=~".+-[0-9]{8,}"}
                      and on(namespace, job_name)
                      (kube_job_status_failed{reason=~"BackoffLimitExceeded|DeadlineExceeded"} > 0),
                      "cronjob", "$1", "job_name", "(.+?)(?:-chain|-manual|-rerun)?-[0-9]{8,}"
                    )
                  ) * 0
                )
              )
            for: 2h
            labels:
              severity: warning
            annotations:
              summary: "CronJob {{ $labels.namespace }}/{{ $labels.cronjob }} has been failing for over 2h ({{ $value | printf \"%.0f\" }} failed run(s) retained)"
              description: "For at least two hours this CronJob's newest finished run has been a failure, or 3+ of its runs failed in the last 6 h. `kubectl -n {{ $labels.namespace }} get jobs | grep {{ $labels.cronjob }}` lists the retained failures and `homelab logs query '{namespace=\"{{ $labels.namespace }}\"}' --since 3h` has their output; note that failedJobsHistoryLimit prunes older runs, so Prometheus holds more history than kubectl does."
          # JobFailed only sees a Job that FAILS. A Job that hangs forever never
          # fails, so it was invisible -- and with concurrency_policy Forbid a
          # hung Job blocks every later run of its CronJob indefinitely.
          #
          # This is not hypothetical: on 2026-08-10 02:00, webterminal-probe and
          # phpipam-pfsense-import both hung in `apk add` on a black-holed TLS
          # connection to the Alpine CDN and each ran for 3d19h. The probe's
          # staleness alert eventually said something (about the probe, not the
          # cause); the phpipam import had no staleness alert at all, so four
          # days of stale Kea/ARP data passed with nothing firing. 61 of this
          # cluster's CronJobs are Forbid with no activeDeadlineSeconds, so any
          # of them can wedge the same way. One rule covers all of them.
          #
          # 3h threshold: across 127 retained completed Jobs the longest real
          # run was 24 min (chesscom-streak), so 3h is ~7x the worst legitimate
          # duration and still catches a wedge the same day. Two exclusions:
          # k8s-upgrade has its own K8sUpgradeStalled (4h) and would double-page,
          # and osm-routing/osrm-refresh is a monthly OSM extract build that can
          # legitimately run long. Add an exclusion if another genuinely-long
          # Job trips this rather than raising the threshold for everything.
          - alert: JobRunningTooLong
            expr: |
              kube_job_status_active{namespace!~"k8s-upgrade|osm-routing"} > 0
              and on(namespace, job_name)
              (time() - kube_job_status_start_time{namespace!~"k8s-upgrade|osm-routing"}) > 10800
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Job {{ $labels.namespace }}/{{ $labels.job_name }} has been running over 3h — likely hung; with concurrencyPolicy Forbid it is blocking every later run of its CronJob"
          # `KubeletImagePullErrors` measures node-level pull-error rate,
          # which is too coarse to catch one pod stuck in ImagePullBackOff.
          # Council-complaints sat in ImagePullBackOff for 10h on 2026-05-12
          # without paging because the rate stayed below threshold.
          - alert: PodImagePullBackOff
            expr: |
              sum by (namespace, pod, container) (
                kube_pod_container_status_waiting_reason{reason=~"ImagePullBackOff|ErrImagePull|InvalidImageName"}
              ) > 0
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "Pod {{ $labels.namespace }}/{{ $labels.pod }} ({{ $labels.container }}) cannot pull image"
              description: "Check the deployment's image reference — often a stale tag, a removed registry, or a credentials mismatch. `kubectl -n {{ $labels.namespace }} describe pod {{ $labels.pod }}` shows the pull error."
          # N-1 capacity check (topology-agnostic — auto-tracks node add/remove/drain).
          # If the most-loaded non-GPU worker died, would its memory REQUESTS
          # reschedule onto the remaining Ready + schedulable workers? Fires when that
          # worker holds more memory requests than the rest of the eligible pool has
          # free.
          #
          # The GPU node is excluded from the numerator only: its GPU tenants are
          # pinned to it, so "losing node1" is a different question from losing a
          # general worker. It IS counted in the denominator, because since
          # 2026-11-02 its taint is nvidia.com/gpu:PreferNoSchedule again
          # (stacks/nvidia/modules/nvidia/main.tf) and evicted pods can land there.
          # Between 2026-09-06 and 2026-11-02 the taint was NoSchedule and node1
          # was excluded from both halves; if the taint is ever made hard again,
          # restore the `unless ... nvidia_com_gpu` line in the denominator too, or
          # this alert will claim ~20 GiB of capacity that evictions cannot use.
          # Node selection is dynamic via metrics: GPU node by nvidia_com_gpu capacity,
          # drained/cordoned by kube_node_spec_unschedulable, down by the Ready
          # condition. The control-plane is excluded by name (node!~"k8s-master.*")
          # because this cluster's kube-state-metrics exposes neither kube_node_role
          # nor node taints — revisit if an HA control-plane is added.
          # Opportunistic workers (kube_node_labels, ADR-0045) are left out of BOTH
          # halves: they are tainted, offline for days, and nothing may depend on
          # them, so their free memory is not capacity an eviction can count on.
          #
          # BOTH halves filter to non-terminal pods (Running|Pending). kube-state-metrics
          # keeps emitting kube_pod_container_resource_requests for Succeeded/Failed pods
          # until the pod OBJECT is garbage-collected, but the scheduler releases those
          # reservations the moment the pod terminates. Without this filter the alert
          # counted completed CronJob pods as if they still held memory: on 2026-08-08
          # k8s-node3 read 28.29 GiB against 18.33 GiB of genuinely-running requests —
          # ~10 GiB of phantom reservations from finished descheduler / csi-ghost-reconcile
          # / beads-dispatcher jobs. Because CronJob pods accumulate and are then reaped
          # in waves, that phantom total oscillated and the alert flapped every ~15-30min
          # for days. It also drove real remediation of an unreal problem — prometheus's
          # request was shaved 4Gi->3Gi on 2026-07-26 chasing this same false signal.
          #
          # WHAT MUST MOVE, AND WHERE IT CAN GO (fixed 2026-12-08). The numerator
          # leaves out DaemonSet pods: a DaemonSet pod stops with its node and is
          # not rescheduled, so it needs no room elsewhere (2,814 MiB per worker
          # on 2026-12-08). The free space leaves out the lost node's own free
          # memory, which goes down with it. Until then the rule compared the
          # busiest worker's full requests with the free memory of every pool
          # node, the lost one included. The two errors pull in opposite
          # directions, so the old rule was wrong by free(N) - DaemonSets(N),
          # either way. On 2026-12-08 k8s-node3 had 24,150 MiB of movable
          # requests against 24.8 GiB free on the other nodes, and the old rule
          # fired on it.
          # Per node N the rule asks movable(N) > free(pool) - free(N), written as
          # movable(N) + free(N) - free(pool) > 0. The value is the shortfall in
          # bytes. Cordoned, NotReady and opportunistic nodes drop out of the
          # numerator through the `+ on(node)` join with the pool's free memory.
          # kube_pod_info{created_by_kind} marks DaemonSet pods; kube_pod_owner
          # has no series on this Prometheus.
          #
          # PREEMPTION IS THE LOAD-SHEDDING STEP (2026-12-10). The low classes
          # (nice-to-have, nice-to-have-gpu, ci, guest; tier-4-aux until it is
          # deleted) and pods with no class rank below restart groups 1 and 2
          # (ADR-0066), so when a worker dies the scheduler preempts them to
          # place the lost node's critical and user-facing pods. So the rule
          # asks the question that matters: would the PROTECTED pods (groups 1
          # and 2: critical, user-facing and their -gpu twins)
          # fit, once every low pod on the rest of the pool is evicted? The
          # numerator leaves out the lost node's low pods; they go Pending until
          # capacity returns. room(N) counts a node's low non-DaemonSet requests
          # as free. Viktor accepted that low pods stop on a node loss after
          # node1 shrank 48->40 GB on 2026-12-10. On that day the old rule read
          # 4.45 GiB short, and this one 36.9 GiB of spare room.
          # Limits: preemption cannot free proxmox-csi volume slots, which
          # BlockVolumeHeadroomLow guards on its own.
          - alert: ClusterCannotTolerateNonGpuNodeLoss
            expr: |
              max(
                (
                  (
                    sum by (node) (
                      kube_pod_container_resource_requests{resource="memory",unit="byte",node!~"k8s-master.*"}
                      * on(namespace,pod) group_left() max by (namespace,pod) (
                          kube_pod_status_phase{phase=~"Running|Pending"} == 1
                        )
                      unless on(namespace,pod) kube_pod_info{created_by_kind="DaemonSet"}
                      unless on(namespace,pod) kube_pod_info{priority_class=~"|nice-to-have|nice-to-have-gpu|ci|guest|tier-4-aux"}
                    )
                    * on(node) (kube_node_status_condition{condition="Ready",status="true"} == 1)
                  )
                  unless on(node) (kube_node_status_capacity{resource="nvidia_com_gpu"} > 0)
                )
                + on(node)
                (
                  (
                    clamp_min(
                      kube_node_status_allocatable{resource="memory",unit="byte",node!~"k8s-master.*"}
                      - on(node) group_left() sum by (node) (
                          kube_pod_container_resource_requests{resource="memory",unit="byte",node!~"k8s-master.*"}
                          * on(namespace,pod) group_left() max by (namespace,pod) (
                              kube_pod_status_phase{phase=~"Running|Pending"} == 1
                            )
                          unless on(namespace,pod) kube_pod_info{priority_class=~"|nice-to-have|nice-to-have-gpu|ci|guest|tier-4-aux",created_by_kind!="DaemonSet"}
                        ),
                      0
                    )
                    * on(node) (kube_node_status_condition{condition="Ready",status="true"} == 1)
                  )
                  unless on(node) (kube_node_spec_unschedulable == 1)
                  unless on(node) kube_node_labels{label_node_role_viktorbarzin_me_opportunistic="true"}
                )
              )
              -
              sum(
                (
                  clamp_min(
                    kube_node_status_allocatable{resource="memory",unit="byte",node!~"k8s-master.*"}
                    - on(node) group_left() sum by (node) (
                        kube_pod_container_resource_requests{resource="memory",unit="byte",node!~"k8s-master.*"}
                        * on(namespace,pod) group_left() max by (namespace,pod) (
                            kube_pod_status_phase{phase=~"Running|Pending"} == 1
                          )
                        unless on(namespace,pod) kube_pod_info{priority_class=~"|nice-to-have|nice-to-have-gpu|ci|guest|tier-4-aux",created_by_kind!="DaemonSet"}
                      ),
                    0
                  )
                  * on(node) (kube_node_status_condition{condition="Ready",status="true"} == 1)
                )
                unless on(node) (kube_node_spec_unschedulable == 1)
                unless on(node) kube_node_labels{label_node_role_viktorbarzin_me_opportunistic="true"}
              )
              > 0
            for: 15m
            # keep_firing_for: headroom sits close to the line, so ordinary pod
            # churn (a CronJob pod arriving or finishing) tips the comparison back
            # and forth. Measured 2026-08-10: 16 fire/resolve pairs in 7 days = 32
            # Slack posts, median firing 15m but max 34.8h — one standing capacity
            # condition reported as 16 separate events. 6h folds the churn into
            # one alert per genuine episode without hiding a persistent shortfall,
            # which stays firing continuously.
            keep_firing_for: 6h
            labels:
              severity: warning
            annotations:
              summary: "Cluster cannot tolerate losing any non-GPU worker — protected memory requests won't fit on the rest even after preempting the low classes (short by {{ $value | humanize1024 }}B)"
              description: |
                One non-GPU worker holds more protected memory requests (not
                DaemonSet, restart group 1 or 2) than the other eligible nodes
                (incl. the GPU node, whose taint is soft) would have free after
                preempting every nice-to-have, ci and guest pod. If that node
                went down, some critical or user-facing pods would stay Pending.
                Remediation: right-size the top memory reservers with `krr` (trim
                over-provisioned requests — e.g. claude-agent, stirling-pdf, traefik,
                authentik-worker), or add/return a worker node.
          # WorkerPoolMemoryRequestsHigh: was NodeMemoryRequestsHigh (per node,
          # defined 2026-09-06), changed to the worker pool on 2026-12-10 by
          # Viktor's decision (alert-fixer escalation bf80d8e1cafc, option c).
          #
          # WHY THE POOL AND NOT EACH NODE. On 2026-12-10 node1 shrank 48 -> 40
          # GiB to stop the Proxmox host swapping, and it lost its GPU taint. The
          # host has no RAM to give back, so the pool now runs at ~87% of memory
          # requests with every node within ~3.5 points of 90%. The descheduler
          # (stacks/descheduler, 85/90 lines) keeps nodes balanced, so any churn
          # (a kured reboot, a roll) tipped one node over 90% for an hour and the
          # per-node alert kept returning with nothing to act on. Actual use was
          # 45-71% per node. The pool number answers the question that needs a
          # human: is the cluster running out of room to place pods at all.
          #
          # THE PHASE FILTER IS LOAD-BEARING, not decoration. kube-state-metrics
          # keeps publishing kube_pod_container_resource_requests for Succeeded and
          # Failed pods until the pod object is GC'd. Counting those phantoms is
          # what made the N-1 alert above flap for days in August, and measured
          # 2026-09-06 `kubectl describe` overstates cluster-wide requests by
          # 4.5 GiB for the same reason. Any future request-sum alert needs this.
          #
          # POOL = every node except the control plane (excluded by name, as in
          # ClusterCannotTolerateNonGpuNodeLoss) and Opportunistic workers (ADR-0045:
          # offline for days by design, so they are not capacity to count on).
          # node1 is in: since 2026-12-10 it has no taint and takes ordinary pods.
          #
          # THRESHOLD 90%, measured 2026-12-10: pool 87.1% now, 88.1% 7-day max,
          # 78.3% 7-day min. Over the ~165 GiB pool, 90% leaves ~16 GiB of request
          # headroom, about three of the largest single pods spread over five
          # nodes. Past it, rolls and reboots start leaving pods Pending.
          #
          # WHY WARNING AND NOT CRITICAL. Under the alert-on-change routing at the
          # top of this file a warning notifies once and then stays quiet, which
          # suits a standing capacity condition. A critical re-pings every 6h and
          # would nag about a fact that does not change hour to hour.
          #
          # NO COMPANION LIMITS ALERT, deliberately. Node memory LIMITS run
          # 133-206% of allocatable here and that is not what hurts: of 313 OOM
          # kills in the 30 days to 2026-09-06, 313 were cgroup-level against a
          # container's own limit and none were node-level. Alerting on limit
          # overcommit would report a condition that has never caused an outage,
          # while ContainerOOMKilled already reports the kills that do happen.
          - alert: WorkerPoolMemoryRequestsHigh
            expr: |
              100 * sum(
                (
                  kube_pod_container_resource_requests{resource="memory",unit="byte",node!~"k8s-master.*"}
                  * on(namespace,pod) group_left() max by (namespace,pod) (
                      kube_pod_status_phase{phase=~"Running|Pending"} == 1
                    )
                )
                unless on(node) kube_node_labels{label_node_role_viktorbarzin_me_opportunistic="true"}
              )
              / sum(
                kube_node_status_allocatable{resource="memory",unit="byte",node!~"k8s-master.*"}
                unless on(node) kube_node_labels{label_node_role_viktorbarzin_me_opportunistic="true"}
              ) > 90
            for: 30m
            # Folds churn around the line into one episode, as the per-node rule
            # did (1h since 2026-09-23, Viktor wanted it to clear sooner).
            keep_firing_for: 1h
            labels:
              severity: warning
            annotations:
              summary: "Worker pool memory requests at {{ $value | printf \"%.1f\" }}% of allocatable"
              description: |
                Phase-filtered memory requests across the worker pool (every
                node but the control plane and Opportunistic workers) are
                {{ $value | printf "%.1f" }}% of allocatable. Past 90% the pool
                has under ~16 GiB of request headroom, so rolls and kured
                reboots start leaving pods Pending.
                Single nodes near 90% are expected: the descheduler balances
                them between 85% and 90% (stacks/descheduler).
                This is about SCHEDULING, not memory exhaustion: actual usage
                runs near 50%.
                Remediation: trim over-provisioned requests with `krr`, park an
                unused service, move one to restart group 3-nice-to-have, or add capacity (the
                Proxmox host has no spare RAM since 2026-12-10). Do not read
                `kubectl describe` percentages for this: they count finished
                CronJob pods and overstate by ~4.5 GiB cluster-wide.
          # NodeLowFreeMemory — defined 2026-09-06. The name was already in two
          # inhibit_rules target lists (NodeDown and NodeMaintenanceInProgress,
          # see alertmanager.config above) but no rule ever produced it, so both
          # inhibitions suppressed an alert that could not fire.
          #
          # This watches FREE memory on the node, which is a different question
          # from the request accounting ClusterCannotTolerateNonGpuNodeLoss asks.
          # Requests can sit at 93% while the node is half idle, and the reverse
          # is also possible: every container here is Burstable, so actual use can
          # run past the sum of requests without the scheduler noticing.
          #
          # Threshold. 4 GiB is proposed, not settled. The 90-day floor of
          # node_memory_MemAvailable_bytes across the six nodes is 8.93 GiB, so
          # 4 GiB is a genuine excursion rather than a routine dip, and it sits far
          # above kubelet's evictionHard of memory.available<100Mi — the point is
          # to be told long before eviction, not as it starts. Revisit if it proves
          # noisy.
          #
          # Scope. k8s nodes only. node-exporter also scrapes devvm, rpi-sofia,
          # mx2, registry-cache and the Proxmox host, whose free-memory profiles
          # are unrelated and would page for normal behaviour.
          - alert: NodeLowFreeMemory
            expr: node_memory_MemAvailable_bytes{node=~"k8s-.*"} < 4 * 1024 * 1024 * 1024
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Node {{ $labels.node }} has under 4 GiB of available memory"
              description: |
                node_memory_MemAvailable_bytes on {{ $labels.node }} has been below
                4 GiB for 10 minutes (currently {{ $value | humanize1024 }}B). This is
                real memory, not request accounting, so it can go low while
                `kubectl describe node` still shows request headroom.
                Check what grew: `homelab metrics query 'topk(10,
                container_memory_working_set_bytes{node="{{ $labels.node }}"})'`.
                Kubelet starts evicting at memory.available<100Mi.
          # ContainerNearOOM (working set / memory limit) was removed on
          # 2026-09-23, at Viktor's request, to cut alert noise. In its last 7
          # days it warned for 10 containers; one of them, prometheus-server,
          # was later OOM-killed, and ContainerOOMKilled reported that kill
          # anyway, while 3 of the week's 4 kills came with no warning at all.
          # After the threshold went from 0.85 to 0.95 on 2026-09-19 it fired 4
          # times in 4 days, every time for the CNPG primary, which peaked at
          # 99.3% of its limit and was never killed.
          #
          # Working set counts active page cache, which the kernel reclaims
          # before it kills anything, and Postgres fills its cgroup with page
          # cache by design. A pre-kill signal that works would need anon memory
          # instead. container_memory_rss is not in the cadvisor keep list above,
          # so a replacement starts by adding it there.

          # A container whose memory limit is too small for the files it uses
          # keeps re-reading them from disk: its own binary and libraries from
          # the node's system disk, which sits on the R730's HDDs. Four such
          # containers cost 62.6M node-disk reads in the 7 days to 2026-12-27
          # (103 reads/s, 57% of all node system-disk reads), in bursts of 1-8
          # hours at the 60 MiB/s QEMU read cap. The kernel files these stalls
          # under IO pressure, not memory pressure: thrashing meet-kevin-watcher
          # at a 256Mi limit spent 41% of 91 s stalled on IO and 0.8% on memory,
          # because only 3.4k of its 422k file refaults counted as working
          # set. Usage at the limit picks out the containers whose own limit is
          # the cause: the kernel evicts a container's pages only when its usage
          # reaches the limit. Measured 2026-12-27: the netsec-technitium pull
          # job sat at 99.7-99.8% of 256Mi with 83% IO stall and 3,700 refaults/s;
          # forgejo sat at 92-95% of 2Gi, never reached it (memory.events max 0),
          # and still stalled 15-33% on slow disks. Hence 97%, not 90%. No other
          # container at 95% or more stalled on IO for over 0.9% of a 9-minute
          # window. kube_pod_container_resource_limits stands in for
          # container_spec_memory_limit_bytes, which the cadvisor job drops.
          # One alert per namespace and container, and for: 5m on a 10-minute
          # rate, because that pull job thrashes in every 15-minute run and its
          # pod is gone before a per-pod for: 10m completes (pending 8.5 min on
          # 2026-12-27). keep_firing_for bridges the gap to the next pod.
          - alert: ContainerMemoryThrashing
            expr: |
              max by (namespace, container) (
                sum by (namespace, pod, container) (rate(container_pressure_io_stalled_seconds_total{container!=""}[10m])) > 0.2
                and on (namespace, pod, container)
                (
                  max by (namespace, pod, container) (container_memory_usage_bytes{container!=""})
                  / on (namespace, pod, container)
                  max by (namespace, pod, container) (kube_pod_container_resource_limits{resource="memory"})
                ) > 0.97
              )
            for: 5m
            keep_firing_for: 15m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.namespace }}/{{ $labels.container }}: at its memory limit and stalled on disk reads {{ $value | humanizePercentage }} of the time"
              description: |
                The container is using 97% or more of its memory limit, so the
                kernel keeps evicting the files it needs and reading them back.
                Each re-read is a disk read: from the node's system disk on the
                R730's HDDs for its binary and libraries (up to the 60 MiB/s cap,
                about 900-2,100 reads/s), or from its volume. It slows the
                container and every VM on those disks, and it lasts until the
                limit is raised or the container is OOM-killed.
                Fix: raise resources.limits.memory for this container in its
                owning stack (stacks/<stack>/) above its peak usage with margin;
                the request can stay. Usage against the limit:
                `homelab metrics query 'container_memory_usage_bytes{namespace="{{ $labels.namespace }}",container="{{ $labels.container }}"}'`.
      # Goldmane edge-aggregator (ADR-0014 / infra #58, #61): the durable
      # who-talks-to-whom trail. The aggregator pod has NO /metrics endpoint,
      # so its health is inferred from kube-state-metrics signals — the trail
      # must not silently die. Two failure modes are covered:
      #   - the aggregate Deployment stops consuming Goldmane's flow stream
      #     (AggregatorDown) → no new edges ever land in the goldmane_edges DB
      #   - the daily digest CronJob can't post new edges to Slack
      #     (DigestFailing) → edges still land but nobody is told.
      # A freshness probe (max(last_seen) staleness) is intentionally NOT here:
      # AggregatorDown is the agreed floor and needs no extra moving parts.
      - name: Network Observability (Goldmane)
        rules:
          # Deployment has <1 available replica for 15m. kube-state-metrics
          # keeps `kube_deployment_status_replicas_available` (metric-keep list
          # in serverFiles below). The 15m window rides out a normal rollout /
          # node drain without paging; a genuinely-dead aggregator means the
          # edge trail has stopped recording and stays down.
          - alert: AggregatorDown
            expr: |
              kube_deployment_status_replicas_available{namespace="goldmane-edge-aggregator",deployment="goldmane-edge-aggregator"} < 1
              and on() (time() - process_start_time_seconds{job="prometheus"}) > 900
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "goldmane-edge-aggregator has no available replica — the who-talks-to-whom edge trail has stopped recording"
              description: "The aggregate Deployment streams Calico Goldmane flows into the goldmane_edges CNPG DB. With 0 replicas, no new namespace-pair edges are captured. `kubectl -n goldmane-edge-aggregator describe deploy goldmane-edge-aggregator` + check the goldmane svc (calico-system) is reachable."
          # The goldmane-edges-digest CronJob has a failed Job that started in
          # the last 24h. Mirrors the generic JobFailed shape but scoped to the
          # digest so it routes here. `for: 30m` rides out the apply/scrape
          # transient; the digest runs daily so a real failure won't self-heal
          # until the next run — surface it same-day rather than waiting 24h.
          - alert: DigestFailing
            expr: |
              kube_job_status_failed{namespace="goldmane-edge-aggregator", job_name=~"goldmane-edges-digest.*"} > 0
              and on(namespace, job_name)
              (time() - kube_job_status_start_time{namespace="goldmane-edge-aggregator", job_name=~"goldmane-edges-digest.*"}) < 86400
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "goldmane-edges-digest CronJob failing — new edges captured but not posted to #alerts"
              description: "The daily edge digest Job {{ $labels.job_name }} failed. Edges may still be landing in the goldmane_edges DB but no one is being notified of new namespace-pairs. `kubectl -n goldmane-edge-aggregator logs job/{{ $labels.job_name }}`."
      # HA fleet manager (stacks/ha-fleet-manager). The web app has its
      # external Uptime Kuma monitor from the ingress; the worker has no
      # ingress, and while it is down Requests stay queued and no Box status
      # is polled, so its health comes from kube-state.
      - name: HA fleet manager
        rules:
          - alert: HAFleetWorkerDown
            expr: |
              (kube_deployment_status_replicas_available{namespace="ha-fleet-ops",deployment="ha-fleet-worker"} or on() vector(0)) < 1
              and on() (time() - process_start_time_seconds{job="prometheus"}) > 900
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "HA fleet manager worker has no available replica: Requests stay queued and Box status is not polled"
              description: "The worker in namespace ha-fleet-ops runs every Request the fleet manager web app writes and polls the Boxes every 10 minutes. `kubectl -n ha-fleet-ops describe deploy ha-fleet-worker`; logs of the infra-checkout init container, the worker and the tailscale container. docs/architecture/ha-fleet.md."
          # The backup store (stacks/ha-fleet-backups). The worker reads it
          # every 10 minutes into backup_status, and every web pod exports
          # that table on /metrics, so each series is taken once with max.
          # backup.alert-near-quota: the store refuses writes past 10 GiB.
          - alert: HAFleetBackupStoreNearFull
            expr: |
              max(ha_fleet_backup_store_bytes) / max(ha_fleet_backup_store_quota_bytes) > 0.8
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "The HA fleet backup store is {{ $value | humanizePercentage }} full"
              description: "The bucket ha-fleet-backups holds the weekly and pre-Reset Home Assistant backups of every Site and refuses a write past its quota, so the next backups fail once it is full. A PROPFIND with the admin login (Vault secret/ha-fleet-backups) on /all/sites/<slug>/ lists what each Site holds. Delete backups people made by hand, or raise quota_gib in stacks/garage local.app_buckets and HA_FLEET_BACKUPS_QUOTA_BYTES in stacks/ha-fleet-manager worker.tf together. docs/architecture/ha-fleet.md, \"Backups\"."
          # backup.alert-stale: a Site's newest backup, or its provisioning
          # time while it has none, is over 8 days old (the backup is weekly).
          - alert: HAFleetSiteBackupStale
            expr: |
              time() - max by (site) (ha_fleet_site_backup_newest_seconds) > 8 * 24 * 3600
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "HA fleet Site {{ $labels.site }} has no backup in the store from the last 8 days"
              description: "Home Assistant on the Site's Box makes a backup to the store every Sunday at 02:00 site time. Check its Backups page (the backup location and the last error), whether the Box is online, and whether the store is full (HAFleetBackupStoreNearFull). A Box provisioned before backups existed has no backup settings: Reset it, since Home Assistant's backup settings page cannot take the Site's backup key and a key Home Assistant makes itself is not in Vault. docs/architecture/ha-fleet.md, \"Backups\"."
          # The two above go quiet when the worker stops reading the store:
          # its last read is over an hour old, or no web pod has exported it
          # for an hour.
          # for: 15m because a prometheus-server restart empties the head (WAL
          # on tmpfs, docs/agents/monitoring.md): the first evaluation after
          # the 13:24Z restart of 2026-12-15 saw no sample since 11:58Z, so the
          # absent branch fired once and cleared at the next scrape. The
          # series is scraped every 2 min, so a real stall still pages
          # 75 min after the last read.
          - alert: HAFleetBackupStatusStale
            expr: |
              time() - max(ha_fleet_backup_status_read_seconds) > 3600
              or on() absent_over_time(ha_fleet_backup_status_read_seconds[1h])
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "The HA fleet manager has not read the backup store for over an hour"
              description: "The worker reads the store at https://ha-fleet-backups.viktorbarzin.me/all/ every 10 minutes; without it the store and Site backup alerts cannot fire and old backups are not pruned. Check the worker's logs (`kubectl -n ha-fleet-ops logs deploy/ha-fleet-worker -c worker`), the store pod (`kubectl -n ha-fleet-backups get pods`) and the web app's /metrics. docs/architecture/ha-fleet.md, \"Backups\"."
          # backup.alert-upload-refused: a PUT to the store's /sites/ router
          # answered other than 2xx in the last hour. From 2026-12-22 to
          # 2026-12-24 CrowdSec's CRS answered 403 to every backup upload of a
          # Site, and only the 8-day stale alert could notice. Traefik's count
          # names no Site, so the rule covers the whole fleet.
          # Traefik makes a series at 1 on its first refusal on each of its
          # pods, and increase() needs two samples, so the second branch
          # catches a series that had no sample in the hour before the last
          # hour. It looks back over that whole hour, not an instant an hour
          # ago, so a scrape gap does not make an old series look new. A Prometheus
          # restart empties the head (WAL on tmpfs), which makes every series
          # look new; the guard waits 65 minutes after a restart. No for: one
          # refused upload is a failed backup.
          - alert: HAFleetBackupUploadRefused
            expr: |
              sum(increase(traefik_router_requests_total{router=~"ha-fleet-backups-.*-sites@kubernetes",method="PUT",code!~"2.."}[1h])) > 0
              or on() (
                count(
                  traefik_router_requests_total{router=~"ha-fleet-backups-.*-sites@kubernetes",method="PUT",code!~"2.."}
                  unless last_over_time(traefik_router_requests_total{router=~"ha-fleet-backups-.*-sites@kubernetes",method="PUT",code!~"2.."}[1h] offset 1h)
                )
                and on() (time() - max(process_start_time_seconds{job="prometheus"})) > 3900
              )
            labels:
              severity: warning
            annotations:
              summary: "The HA fleet backup store refused a Site's backup upload in the last hour"
              description: "A PUT to https://ha-fleet-backups.viktorbarzin.me/sites/ got an answer other than 2xx, so a Site's Home Assistant backup did not reach the store and its Backups page shows the backup failed. Traefik's count names no Site; its access log has the address (ClientHost) and the answer (DownstreamStatus): `homelab logs query '{namespace=\"traefik\"} |= \"ha-fleet-backups\" | json | RequestMethod=\"PUT\" | DownstreamStatus!~\"2..\"' --since 2h`. Every Box and phone of a Site shares one public address. A 403 is CrowdSec: `kubectl -n crowdsec exec deploy/crowdsec-lapi -- cscli alerts list --ip <address>` names the rule or the ban (CRS refused every upload of a Site from 2026-12-22 to 2026-12-24). A 401 is a wrong or revoked Site login; a 405 is a full store (HAFleetBackupStoreNearFull). docs/architecture/ha-fleet.md, \"Backups\"."
          # config.alert-stale: every provisioned Box commits last-export to
          # its Site repo every night; the worker reads that commit's time
          # into repo_status (the provisioning time while there is none), and
          # every web pod exports it. A stalled worker ages it into firing.
          - alert: HAFleetConfigExportStale
            expr: |
              time() - max by (site) (ha_fleet_site_config_export_seconds) > 48 * 3600
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "HA fleet Site {{ $labels.site }} has had no config export for over 48 hours"
              description: "Every night each provisioned Box exports Home Assistant's configuration to its Site repo ha-fleet/site-<slug> and commits the file last-export, even when nothing else changed; the worker reads that commit's time into repo_status. Check whether the Box is online, the Box's History for config_export_failed and its reason, and on the Box `systemctl status fleet-config-export.timer fleet-config-export`. A Site whose address CrowdSec banned cannot push either: `kubectl -n crowdsec exec deploy/crowdsec-lapi -- cscli alerts list --ip <address>`. `homelab fleet mirror <slug> --check` prints the newest export Forgejo has. docs/architecture/ha-fleet.md, \"GitHub copies\"."
          # mirror.alert-broken: the newest push mirror sync with no error of
          # each fleet repo (repo_status.mirror_ok_at). A repo with no GitHub
          # copy exports 0, so the second line makes it wait until the series
          # is 24 hours old, as the spec asks; its 4-hour window rides out
          # the 1 to 3 hours a Prometheus restart loses.
          - alert: HAFleetRepoMirrorBroken
            expr: |
              time() - max by (repo) (ha_fleet_repo_mirror_ok_seconds) > 24 * 3600
              and on (repo) max by (repo) (max_over_time(ha_fleet_repo_mirror_ok_seconds[4h] offset 24h))
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "HA fleet repo {{ $labels.repo }} has had no good push to its GitHub copy for over 24 hours"
              description: "Forgejo pushes every commit of each fleet repo (ha-fleet/fleet, viktor/fleet-boot and every ha-fleet/site-<slug>) to a private copy of the same name on github.com/ViktorBarzin. This repo has no copy, or its push mirror has had no sync without an error for 24 hours. `homelab fleet mirror --all --check` prints each repo's copy, last_update and last_error. `homelab fleet mirror <slug>`, or `homelab fleet mirror --all` for ha-fleet/fleet and viktor/fleet-boot, makes a missing copy and fixes a broken one. A 401 or 403 in last_error means GitHub refused the token in Vault secret/ha-fleet/_github: write a new one there first. docs/architecture/ha-fleet.md, \"GitHub copies\"."
      # Scale-to-zero (ADR-0022): enrolled services' Uptime Kuma monitors are
      # SHALLOW by design (Sablier's ignoreUserAgent answers probes 200 while
      # the app sleeps), so the one deep failure mode — a wake that never
      # becomes ready — must alert from kube-state signals instead. Scoped to
      # deployments carrying the sablier.enable label (exported via the KSM
      # metricLabelsAllowlist above).
      - name: Scale-to-zero (Sablier)
        rules:
          # An enrolled deployment was woken (desired > 0) but has had
          # unavailable replicas for 5m — someone knocked, the app tried to
          # start, and it can't (bit-rotted image, dead DB creds, OOM). This
          # is invisible to the shallow monitor, which keeps answering 200.
          - alert: SablierWakeFailed
            expr: |
              kube_deployment_status_replicas_unavailable > 0
              and on(namespace, deployment) kube_deployment_spec_replicas > 0
              and on(namespace, deployment) kube_deployment_labels{label_sablier_enable="true"} == 1
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Scale-to-zero wake failed: {{ $labels.namespace }}/{{ $labels.deployment }} woke but is not becoming ready"
              description: "The sablier-enrolled deployment was scaled up by a request but has unavailable replicas for 5m+. Its Uptime Kuma monitor stays GREEN (probe exclusion answers 200) — this alert is the only deep signal. `kubectl -n {{ $labels.namespace }} describe deploy {{ $labels.deployment }}`."
          # Sablier itself down: failOpen means RUNNING apps stay reachable,
          # but sleeping (parked) apps 503 on first visit until it returns —
          # same posture as the pre-Sablier hand-parked state, so warning.
          - alert: SablierDown
            expr: |
              kube_deployment_status_replicas_available{namespace="sablier",deployment="sablier"} < 1
              and on() (time() - process_start_time_seconds{job="prometheus"}) > 900
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Sablier (scale-to-zero wake layer) has no available replica — sleeping services cannot wake"
              description: "Enrolled services that are currently running are unaffected (plugin failOpen), but parked ones 503 on first request until Sablier recovers. `kubectl -n sablier describe deploy sablier`."
      # London robot vacuum camera (stacks/ecovacs-video-proxy). It sits at 0
      # replicas; HA London scales it to 1 while someone watches and back after
      # 10 minutes, and the camera-cap CronJob forces 0 after 15. An uptime probe
      # would keep the robot's camera on, so health is read from kube-state.
      - name: Yiko camera
        rules:
          - alert: YikoCameraLeftOn
            expr: kube_deployment_spec_replicas{namespace="ecovacs-video-proxy",deployment="ecovacs-video-proxy"} > 0
            for: 25m
            labels:
              severity: warning
            annotations:
              summary: "Yiko's camera bridge has been on for 25m+; the robot's camera and headlights stay on"
              description: "HA London's 10-minute auto-off and the 15-minute camera-cap CronJob both failed to stop it. Stop it: `kubectl -n ecovacs-video-proxy scale deploy ecovacs-video-proxy --replicas=0`, then check `kubectl -n ecovacs-video-proxy get cronjob,jobs`. Runbook: docs/runbooks/london-yiko.md."
          - alert: YikoCameraStartFailed
            expr: |
              kube_deployment_status_replicas_unavailable{namespace="ecovacs-video-proxy",deployment="ecovacs-video-proxy"} > 0
              and on(namespace, deployment) kube_deployment_spec_replicas > 0
            for: 3m
            labels:
              severity: info
            annotations:
              summary: "Yiko's camera was turned on but the bridge pod is not becoming ready"
              description: "Usually an image pull problem or a crash at login. `kubectl -n ecovacs-video-proxy logs deploy/ecovacs-video-proxy`. If it says 'Device verification required', re-verify the bridge's Ecovacs device (runbook docs/runbooks/london-yiko.md)."
      # Windows apps under Wine (modules/kubernetes/wine_app, ADR-0035). They
      # sleep at 0 replicas and wake on visit through their own gate, so
      # failure shows up in kube-state, not in a probe.
      - name: Wine apps
        rules:
          # Woken but not ready for 45m. The first start installs the app,
          # which the startup probe allows 30m for.
          - alert: WineAppWakeFailed
            expr: |
              kube_deployment_status_replicas_unavailable > 0
              and on(namespace, deployment) kube_deployment_spec_replicas > 0
              and on(namespace, deployment) kube_deployment_labels{label_wine_app="true"} == 1
            for: 45m
            labels:
              severity: warning
            annotations:
              summary: "Windows app {{ $labels.namespace }}/{{ $labels.deployment }} woke but is not becoming ready"
              description: "The pod has been unavailable for 45m after a wake. Usually a failed first-start install or the app window never appearing. `kubectl -n {{ $labels.namespace }} logs deploy/{{ $labels.deployment }}`."
          # Awake for 12h. The idle sleeper sleeps it after 30m with no viewer
          # or 2h with no input, and leaves it running on any read error, so
          # this is the signal that the sleeper is not working.
          - alert: WineAppStuckAwake
            expr: |
              kube_deployment_spec_replicas > 0
              and on(namespace, deployment) kube_deployment_labels{label_wine_app="true"} == 1
            for: 12h
            labels:
              severity: warning
            annotations:
              summary: "Windows app {{ $labels.namespace }}/{{ $labels.deployment }} has been awake for 12h"
              description: "It holds its memory request (iVMS: 3.5Gi) while it runs. Check the sleeper: `kubectl -n {{ $labels.namespace }} get jobs`, then read the log of the newest {{ $labels.deployment }}-idle-sleeper job."
      # VM 300, the shared Windows machine (ADR-0056, playbooks/vm300.yml).
      # Emo uses it for his cameras (iVMS-4200), Viber and Windows T3, so the
      # rules watch the apps of each signed-in user, not only the machine.
      # Every rule waits 25m: a cold boot takes about 12 minutes to bring Emo's
      # session and apps back (two boots measured on 2026-12-23), and Windows
      # Update reboots on Sundays at 04:00. All warning: the alert fixer acts.
      - name: VM 300
        rules:
          - alert: VM300EndpointDown
            expr: |
              up{job="vm300"} == 0
              or probe_success{job="vm300-endpoints", service!~".*-emo"} == 0
              or (
                probe_success{job="vm300-endpoints", service=~".*-emo"} == 0
                unless on() (absent(windows_terminal_services_session_info{job="vm300", user="WIN10PRO-DS32\\Emo", state=~"active|disconnected"} == 1))
              )
            for: 25m
            labels:
              severity: warning
            annotations:
              summary: "VM 300 {{ if $labels.service }}{{ $labels.service }} ({{ $labels.instance }}){{ else }}windows_exporter{{ end }} is not answering"
              description: "The windows_exporter (:9182) or a TCP port of a relay or Windows T3 has not answered from the cluster for 25m. Emo's ports count only while he is signed in: he is signed in on demand (`homelab vm300 status`). Check the VM: `qm status 300` on 192.168.1.127, then `ssh wizard@192.168.1.230 'Get-Service windows_exporter; Get-ScheduledTask -TaskPath \\*'`. Docs: docs/architecture/t3-windows.md, docs/architecture/viber.md."
          - alert: VM300SessionAppDown
            expr: |
              (
                absent(windows_process_info{job="vm300", owner="WIN10PRO-DS32\\Emo", process="iVMS-4200.Framework.S"})
                or absent(windows_process_info{job="vm300", owner="WIN10PRO-DS32\\Emo", process="viber-relay"})
                or absent(windows_process_info{job="vm300", owner="WIN10PRO-DS32\\Emo", process="t3"})
                or absent(windows_process_info{job="vm300", owner="WIN10PRO-DS32\\wizard", process="viber-relay"})
                or absent(windows_process_info{job="vm300", owner="WIN10PRO-DS32\\wizard", process="t3"})
                or absent(windows_process_info{job="vm300", owner="WIN10PRO-DS32\\wizard", process="windows-mcp"})
                or absent(windows_process_info{job="vm300", owner="WIN10PRO-DS32\\Emo", process="windows-mcp"})
              )
              and on() up{job="vm300"} == 1
              unless on() (absent(windows_terminal_services_session_info{job="vm300", user="WIN10PRO-DS32\\Emo", state=~"active|disconnected"} == 1))
            for: 25m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.process }} is not running for {{ $labels.owner }} on VM 300"
              description: "Each app starts at its user's logon: iVMS from \\vm300-apps\\ivms-Emo, the relays from viber-relay / viber-relay-emo, Windows T3 from \\t3-windows\\t3-serve-<user>, each user's Windows-MCP for devvm agents from \\t3-windows\\windows-mcp-<user>. Viber Desktop itself is not watched: the relay starts it on demand and quits it after 30 idle minutes. Check with `python3 scripts/windows-t3-deploy.py after-restart` (checks and fills gaps) or `ssh wizard@192.168.1.230 'Get-ScheduledTask -TaskPath \\* | ? State -ne Ready'`. Docs: docs/architecture/t3-windows.md, \"Operate\"."
          - alert: VM300DiskLow
            expr: windows_logical_disk_free_bytes{job="vm300", volume="C:"} < 10e9
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "VM 300 C: has {{ $value | humanize1024 }}B free (under 10 GB)"
              description: "iVMS recordings and Windows Update are the usual growth. Look with `ssh wizard@192.168.1.230 'Get-PSDrive C'`. The backup's VSS snapshot also needs free space on C:."
          - alert: VM300ServiceDown
            expr: windows_service_state{job="vm300", service=~"MSSQLSERVER|QEMU-GA|sshd|Mesh Agent", state="running"} == 0
            for: 25m
            labels:
              severity: warning
            annotations:
              summary: "VM 300 service {{ $labels.service }} is not running"
              description: "Emo's Microinvest needs MSSQLSERVER; QEMU-GA, sshd and Mesh Agent are how we reach the VM. On a slow boot a service can miss its start timeout and stay stopped (2026-12-23). Start it with `ssh wizard@192.168.1.230 'Start-Service <name>'` and read the System log for event 7000/7009."
          - alert: VM300BackupFailing
            expr: vm300_backup_success{job="vm300"} == 0
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "VM 300's last nightly restic backup failed"
              description: "Read C:\\ProgramData\\vm300-backup\\backup.log: `ssh wizard@192.168.1.230 'Get-Content C:\\ProgramData\\vm300-backup\\backup.log -Tail 30'`. Exit 3 means some files could not be read. Rerun with `Start-ScheduledTask -TaskPath \\vm300\\ -TaskName backup`. Runbook: docs/runbooks/vm300-restore.md."
          - alert: VM300BackupStale
            expr: |
              (time() - vm300_backup_last_success_timestamp_seconds{job="vm300"}) > 129600
              or (absent(vm300_backup_last_success_timestamp_seconds{job="vm300"}) and on() up{job="vm300"} == 1)
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "VM 300 has no successful restic backup in 36h"
              description: "The task \\vm300\\backup runs at 04:30 Sofia time as SYSTEM. Check it ran: `ssh wizard@192.168.1.230 'Get-ScheduledTaskInfo -TaskPath \\vm300\\ -TaskName backup'`, then read backup.log. The rest-server on 192.168.1.127: `systemctl status vm300-rest-server`. Runbook: docs/runbooks/vm300-restore.md."
          - alert: VM300ResticPruneFailing
            expr: vm300_restic_prune_success{job="vm300-restic-prune"} == 0
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "Pruning VM 300's restic repository on the Proxmox host failed"
              description: "Check: `journalctl -u vm300-restic-prune` on 192.168.1.127. The repository is /mnt/backup/vm300-restic/vm300; a stale lock clears with `runuser -u vm300-rest -- restic -r /mnt/backup/vm300-restic/vm300 --password-file /etc/vm300-rest-server/repo-password unlock`."
          - alert: VM300ResticPruneStale
            expr: |
              (time() - vm300_restic_prune_last_run_timestamp_seconds{job="vm300-restic-prune"}) > 129600
              or absent(vm300_restic_prune_last_run_timestamp_seconds{job="vm300-restic-prune"})
            for: 2h
            labels:
              severity: warning
            annotations:
              summary: "VM 300's restic prune has not run on the Proxmox host in 36h"
              description: "The timer vm300-restic-prune.timer runs daily at 10:00 UTC on 192.168.1.127 and also lists the new repository files for offsite-sync-backup. Check: `systemctl list-timers vm300-restic-prune.timer`."
          - alert: VM300Drift
            expr: vm300_drift_status{job="vm300-drift-check"} == 1
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "VM 300 no longer matches playbooks/vm300.yml ({{ with query \"vm300_drift_changed_tasks{job='vm300-drift-check'}\" }}{{ . | first | value | printf \"%.0f\" }}{{ end }} task(s) would change)"
              description: "Something on the machine changed outside the playbook, or a playbook change was committed and not applied. Which tasks: homelab logs query '{job=\"devvm-journal\", unit=\"vm300-drift-check.service\"}' --since 48h. Then move the change into the playbook or apply it: ansible-playbook -i playbooks/inventory.ini playbooks/vm300.yml --check --diff, then without --check."
          - alert: VM300DriftCheckFailing
            expr: vm300_drift_status{job="vm300-drift-check"} == 2
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "The VM 300 drift check could not reach the machine or a task failed"
              description: "Read the run: homelab logs query '{job=\"devvm-journal\", unit=\"vm300-drift-check.service\"}' --since 48h. Rerun: sudo systemctl start vm300-drift-check.service on the devvm."
          - alert: VM300DriftCheckStale
            expr: |
              (time() - vm300_drift_last_run_timestamp_seconds{job="vm300-drift-check"}) > 129600
              or absent(vm300_drift_last_run_timestamp_seconds{job="vm300-drift-check"})
            for: 2h
            labels:
              severity: warning
            annotations:
              summary: "The VM 300 drift check has not run in 36h"
              description: "A drift check that stops running hides the drift it exists to catch. Check: systemctl status vm300-drift-check.timer on the devvm."
      # VM 301, the Windows Server evaluation box (stacks/windows-server-eval).
      # Its scheduled task "Reset RDS grace period" runs on the 1st of each
      # month and pushes to Pushgateway job rds-grace-reset. Both rules need
      # the VM running (pve_up), so they stay quiet while it is off and stop
      # by themselves once the VM is deleted. Remove this group with the stack.
      - name: VM 301
        rules:
          - alert: RDSGraceResetFailed
            expr: |
              rds_grace_reset_success{job="rds-grace-reset"} == 0
              and on() pve_up{id="qemu/301"} == 1
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "The monthly RDS grace period reset on VM 301 failed"
              description: "Read C:\\ProgramData\\rds-grace\\reset.log on WINSRV-EVAL (10.0.10.102): `ssh root@192.168.1.127 'qm guest exec 301 -- powershell -Command Get-Content C:\\ProgramData\\rds-grace\\reset.log -Tail 20'`. Rerun with `Start-ScheduledTask -TaskName \"Reset RDS grace period\"`; it restarts the VM. Per-User licensing (rds-licensing.tf) keeps RDS working past the grace period, so this is not urgent."
          - alert: RDSGraceResetStale
            expr: |
              (
                (time() - rds_grace_reset_last_success_timestamp_seconds{job="rds-grace-reset"}) > 3024000
                or absent(rds_grace_reset_last_success_timestamp_seconds{job="rds-grace-reset"})
              )
              and on() pve_up{id="qemu/301"} == 1
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "VM 301 has had no successful RDS grace period reset in 35 days"
              description: "The task runs at 04:00 Sofia time on the 1st, or at the next start if VM 301 was off. Check it exists and ran: `Get-ScheduledTaskInfo -TaskName \"Reset RDS grace period\"` through `qm guest exec 301` on 192.168.1.127, then read C:\\ProgramData\\rds-grace\\reset.log. If the log says it succeeded, VM 301 could not reach Pushgateway at 10.0.20.100:30091. Reinstall the task with `homelab tf apply windows-server-eval`."
      - name: Infrastructure Health
        rules:
          - alert: HomeAssistantDown
            expr: up{job="haos"} == 0
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Home Assistant down: {{ $labels.instance }}"
          # ONE alert for the whole critical set, not one per entity.
          #
          # This was per-entity and the entities do not fail independently:
          # they are REST sensors sharing one integration, so they go together.
          # Measured 2026-09-19, all ten firing series had the IDENTICAL window,
          # 01:34 to 09:04 UTC, 450 minutes each. That was one event delivered
          # as ten critical Slack messages, twenty with the resolved pairs, and
          # it was the single largest source of alert volume after the job
          # rules. Aggregating to a count per instance keeps the signal, which
          # is "the R730 / UPS / GPU telemetry is gone", and sends it once.
          #
          # Viktor, 2026-09-19: "I don't want to have an alert when a few of
          # them are down. I want an alert for when a big chunk or group of
          # them is down."
          - alert: HomeAssistantCriticalSensorsUnavailable
            expr: |
              count by (instance) (
                haos_entity_available{entity=~"sensor\\.(tesla_t4_gpu_(temperature|power_usage|utilization|memory_used)|r730_(cpu_temperature|power_consumption|power_supply_input_voltage_[12]|system_board_(exhaust|inlet)_temperature)|ups_(input_voltage|output_voltage|load|battery_remaining|output_source))"} == 0
              ) > 0
            for: 15m
            labels:
              severity: critical
            annotations:
              summary: "{{ $value | printf \"%.0f\" }} critical HA sensor(s) unavailable on {{ $labels.instance }}"
              description: "The R730 / UPS / Tesla T4 telemetry sensors have been unavailable for 15+ minutes. They share a REST integration and fail together, so this counts them rather than naming one. List them with `homelab metrics query 'haos_entity_available{instance=\"{{ $labels.instance }}\"} == 0'`. Common cause: REST sensor needs an HA restart (reload_all doesn't rebuild the rest: platform). Verify the exporter endpoint from HA: `ssh vbarzin@192.168.1.8` → `curl -sk <exporter-url>`. Fix: `curl -X POST -H \"Authorization: Bearer $HOME_ASSISTANT_SOFIA_TOKEN\" $HOME_ASSISTANT_SOFIA_URL/api/services/homeassistant/restart`."
          # A BIG CHUNK going at once, which is the thing worth waking up for.
          #
          # Per-entity availability is hopeless as an alert here: 175 of 1902
          # entities on ha-sofia are unavailable at any given moment and that is
          # the normal state of a house full of cheap WiFi devices. What matters
          # is a whole group dropping together, an integration or an AP taking
          # its devices with it, e.g. the Tuya set (13 devices / 23 entities in
          # the 2026-09-02 triage).
          #
          # There is no integration or platform label on haos_entity_available
          # (only domain, entity, friendly_name), so the group cannot be named
          # directly. A sudden RISE in the total does the job instead, and the
          # distribution makes it easy: measured over 7 days at 10-minute
          # resolution, the 1h rise is p50 +0, p95 +14, then jumps to p99 +244
          # and max +247. Ordinary churn and a real mass outage are separated by
          # a wide empty gap, and the two genuine events in that week were
          # 09-16 21:15 (+244) and 09-17 22:55 (+247).
          #
          # 50 sits 3.5x above the p95 of normal churn and 5x below the real
          # events, so it is not a close call in either direction. It is a
          # WARNING rather than critical because a mass drop is usually an AP or
          # an upstream cloud, not something on fire here.
          #
          # HYDRAWISE IS EXCLUDED since 2026-09-26, and it turns out it was the
          # whole signal. Both calibration events above were the Hydrawise
          # irrigation controller at the Vermont house losing its cloud link
          # (its outages began 09-16 20:45 and 09-17 22:50): one device that
          # takes 249 entities with it, 245 zone_* plus four controller ones.
          # Over the 14 days to 2026-09-26 this rule fired 15 times and 14 were
          # that controller; with it excluded, 1 remains (09-19 01:35), so the
          # rule still catches a real group drop. The controller now has its own
          # alert, HydrawiseControllerOffline, which names the cause.
          #
          # Every .zone_ entity on ha-sofia is Hydrawise and Hydrawise has no
          # others besides the four named below, checked against
          # integration_entities("hydrawise") on 2026-09-26. Do NOT widen this
          # to vermont_*: the house's cameras and gateway share that prefix.
          #
          # THE BAMBU LAB P2S 3D PRINTER IS EXCLUDED since 2026-12-12, for the
          # same reason: one device with 71 entities (every one matches .p2s_,
          # checked 2026-12-12), and all of them go unavailable whenever the
          # printer is switched off, which is how it sits between prints. In
          # the 14 days to 2026-12-12 it went off twice (11-29 between 10:00
          # and 15:45, and 12-12 09:25, +68 each) and the rule fired both times
          # with nothing broken. The node1 reboot that took Frigate down on
          # 12-10 (+126 without the printer) still clears 50 easily.
          #
          # THE SMARTMGC BENCH UNIT IS EXCLUDED since 2026-12-20, for the same
          # reason again. It is a Huawei SmartMGC5000 on loan for a client job,
          # read over Modbus from the temporary HA package smartmgc_test.yaml
          # through a runtime-only NAT on the Sofia router. One device, 98
          # entities (92 sensor, 5 number, 1 button, every one matches
          # .smartmgc_, checked 2026-12-20). Added 12-18 14:00; whenever it is
          # unplugged or the NAT goes away they all drop together: 12-18 about
          # 18:00 (+77, until 12-19 13:00) and 12-20 11:45 (+81). It is not a
          # home system, so its availability is not this rule's business.
          - alert: HomeAssistantMassUnavailable
            expr: |
              count by (instance) (haos_entity_available{entity!~".+\\.zone_.+|.+\\.p2s_.+|.+\\.smartmgc_.+|binary_sensor\\.vermont_(connectivity|rain_sensor|motor_protection)|sensor\\.vermont_daily_active_watering_time"} == 0)
              - count by (instance) (haos_entity_available{entity!~".+\\.zone_.+|.+\\.p2s_.+|.+\\.smartmgc_.+|binary_sensor\\.vermont_(connectivity|rain_sensor|motor_protection)|sensor\\.vermont_daily_active_watering_time"} offset 1h == 0)
              > 50
            for: 15m
            # The delta returns to zero an hour after the drop even when
            # everything is still down, so without this one outage reports as
            # several. Standing state is the digest's job, not this rule's.
            keep_firing_for: 1h
            labels:
              severity: warning
            annotations:
              summary: "{{ $value | printf \"%.0f\" }} more HA entities unavailable on {{ $labels.instance }} than an hour ago"
              description: "A group of devices dropped together rather than the usual trickle. Find the group with `homelab metrics query 'count by (domain) (haos_entity_available{instance=\"{{ $labels.instance }}\"} == 0)'` and compare against an hour ago. Tuya is the usual suspect and the split that matters is direct-WiFi versus gateway-attached: if only the direct-WiFi devices are gone it is the device VLAN or its AP, not the Tuya cloud or the integration, which reports state=loaded either way."
          # The Hydrawise irrigation controller at the Vermont house (emo's
          # Hunter account). binary_sensor.vermont_connectivity is Hunter's cloud
          # reporting whether the physical controller is online, so 0 means the
          # device has lost its link, not that HA or the integration failed (the
          # integration stays state=loaded). When it drops, its 245 zone
          # entities all go unavailable, which is why it used to surface as
          # HomeAssistantMassUnavailable with a count and no name.
          #
          # Over the 14 days to 2026-09-26, 15 episodes at for 15m / keep 15m,
          # the same outages the mass rule caught, and getting worse: daily
          # downtime went 0.5h (09-21), 1.5h, 2.0h, 8.8h, 11.8h (09-25). The
          # first four drops from 09-23 17:42 were exactly 8h40m apart, which
          # points at something on a timer on the device or its network rather
          # than random signal loss.
          #
          # for 15m skips the short reconnects (two 6-minute drops on 09-23).
          # The series is absent rather than 0 when HA itself is down, so this
          # cannot fire on an HA outage.
          - alert: HydrawiseControllerOffline
            expr: haos_binary_sensor_state{entity="binary_sensor.vermont_connectivity"} == 0
            for: 15m
            keep_firing_for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Hydrawise irrigation controller at the Vermont house is offline; its 245 zone entities are unavailable"
              description: "Hunter's cloud reports the physical controller offline (binary_sensor.vermont_connectivity off). HA and the hydrawise integration are fine. Watering schedules held on the controller may still run, but nothing can be seen or changed from HA. Check the controller's power and WiFi at the house; the Hydrawise app shows the same status. History: homelab metrics query 'haos_binary_sensor_state{entity=\"binary_sensor.vermont_connectivity\"}'."
          - alert: CoreDNSErrors
            expr: rate(coredns_dns_responses_total{rcode="SERVFAIL"}[5m]) > 1 and on() (time() - process_start_time_seconds{job="prometheus"}) > 900
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "CoreDNS SERVFAIL rate: {{ $value | printf \"%.1f\" }}/s (threshold: 1/s)"
          # CoreDNS has 3 replicas with required pod anti-affinity on hostname
          # (stacks/technitium coredns.tf). Under the old `preferred` rule the
          # scheduler put all 3 on k8s-master (2026-12-26), so one node failure
          # took cluster DNS down to NodeLocal DNSCache's stale answers. The
          # kube-dns Service selects k8s-app=kube-dns and its job scrapes only
          # Ready endpoints, each with the pod's node, so this counts the nodes
          # with a Ready CoreDNS pod. `or on() vector(0)` keeps it firing when
          # none is left. 10m rides out a rolling restart.
          - alert: CoreDNSOnOneNode
            expr: |
              (
                count(count by (node) (up{job="kubernetes-service-endpoints", namespace="kube-system", service="kube-dns"} == 1))
                or on() vector(0)
              ) < 2
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Ready CoreDNS pods run on {{ $value | printf \"%.0f\" }} node(s): one node failure takes cluster DNS down"
              description: "Check `kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide` and the Deployment's affinity. The required anti-affinity comes from stacks/technitium/modules/technitium/coredns.tf: `homelab tf apply technitium` puts it back, and the k8s-version-upgrade postflight re-applies it after a Kubernetes upgrade. Pods Pending with it in place mean fewer than 3 nodes can take one. Runbook: docs/architecture/dns.md, \"CoreDNS Configuration\" (how the placement is kept and repaired)."
          - alert: ScrapeTargetDown
            # node_role_viktorbarzin_me_opportunistic is copied from the node
            # label by the kubernetes-nodes and -cadvisor labelmaps; an
            # Opportunistic worker is offline by design (see the
            # "Opportunistic nodes" group).
            expr: up{job!~"istiod|envoy-stats", node_role_viktorbarzin_me_opportunistic!="true"} == 0
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "Scrape target down: {{ $labels.job }}/{{ $labels.instance }}"
          - alert: PrometheusStorageFull
            expr: (prometheus_tsdb_storage_blocks_bytes / (1024*1024*1024)) > 150
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "Prometheus TSDB: {{ $value | printf \"%.0f\" }} GiB (threshold: 150 GiB)"
          - alert: PrometheusNotificationsFailing
            expr: rate(prometheus_notifications_errors_total[5m]) > 0
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Prometheus notification errors: {{ $value | printf \"%.2f\" }}/s"
          # phpipam-import runs every 30 minutes (ADR-0032; was 5 until 2026-10-15).
          # CronJobFailingRepeatedly covers runs that fail; this covers runs that
          # stop happening (CronJob suspended, controller not
          # scheduling, a wedged Job under Forbid blocking every later run), so
          # it measures when the newest run STARTED, not the last success.
          # It reads the CronJob's own lastScheduleTime (on the kube-state-metrics
          # keep-list since 2026-12-15), which a suspended CronJob, a stopped
          # controller or a Forbid skip leaves unchanged. Until 2026-12-15 it used
          # the newest kube_job_status_start_time of a phpipam-import-<digits> Job,
          # assuming the CronJob keeps its newest scheduled Job. It does not: Jobs
          # made by hand with `kubectl create job --from=cronjob/phpipam-import`
          # carry the CronJob as owner and count toward its success history limit
          # of 1, so three manual runs at 21:31 on 2026-12-15 made the controller
          # delete the 21:30 scheduled Job, and the rule then saw only an
          # 11-hour-old failed Job and fired while every run was starting on time.
          # Until 2026-12-14 it measured last_successful_time and so repeated the
          # failure alert: over the 60 days to 2026-12-14 it was firing in 360
          # ten-minute steps and in none of them was CronJobFailingRepeatedly for
          # phpipam-import not already pending or firing. The Job-start version was
          # true in 5 of ~8400 steps in the same 60 days, all on 2026-12-06 when
          # runs really did stop starting. The 2026-12-14 firing was one remote
          # site's ISP outage (Valchedrym PPPoE down about 11:30-13:05 UTC):
          # every run still wrote the other five sources, and the site now has
          # its own alert, ValchedrymTunnelDown.
          - alert: PhpipamImportStale
            expr: (time() - max by (namespace) (kube_cronjob_status_last_schedule_time{namespace="phpipam", cronjob="phpipam-import"})) > 5400
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "phpIPAM import last started {{ $value | humanizeDuration }} ago (threshold: 90m)"
          - alert: EtcdBackupStale
            expr: (time() - kube_cronjob_status_last_successful_time{cronjob="backup-etcd", namespace="default"}) > 691200
            for: 30m
            labels:
              severity: critical
            annotations:
              summary: "etcd backup is {{ $value | humanizeDuration }} old (threshold: 8d)"
          - alert: EtcdBackupNeverSucceeded
            expr: kube_cronjob_status_last_successful_time{cronjob="backup-etcd", namespace="default"} == 0
            for: 1h
            labels:
              severity: critical
            annotations:
              summary: "etcd backup CronJob has never completed successfully"
          - alert: PostgreSQLBackupStale
            expr: (time() - kube_cronjob_status_last_successful_time{cronjob="postgresql-backup", namespace="dbaas"}) > 129600
            for: 30m
            labels:
              severity: critical
            annotations:
              summary: "PostgreSQL backup is {{ $value | humanizeDuration }} old (threshold: 36h)"
          - alert: PostgreSQLBackupNeverSucceeded
            expr: kube_cronjob_status_last_successful_time{cronjob="postgresql-backup", namespace="dbaas"} == 0
            for: 1h
            labels:
              severity: critical
            annotations:
              summary: "PostgreSQL backup CronJob has never completed successfully"
          - alert: MySQLBackupStale
            expr: (time() - kube_cronjob_status_last_successful_time{cronjob="mysql-backup", namespace="dbaas"}) > 129600
            for: 30m
            labels:
              severity: critical
            annotations:
              summary: "MySQL backup is {{ $value | humanizeDuration }} old (threshold: 36h)"
          - alert: MySQLBackupNeverSucceeded
            expr: kube_cronjob_status_last_successful_time{cronjob="mysql-backup", namespace="dbaas"} == 0
            for: 1h
            labels:
              severity: critical
            annotations:
              summary: "MySQL backup CronJob has never completed successfully"
          - alert: VaultBackupStale
            expr: (time() - kube_cronjob_status_last_successful_time{cronjob="vault-raft-backup", namespace="vault"}) > 691200
            for: 30m
            labels:
              severity: critical
            annotations:
              summary: "Vault backup is {{ $value | humanizeDuration }} old (threshold: 8d)"
          - alert: VaultBackupNeverSucceeded
            expr: kube_cronjob_status_last_successful_time{cronjob="vault-raft-backup", namespace="vault"} == 0
            for: 1h
            labels:
              severity: critical
            annotations:
              summary: "Vault backup CronJob has never completed successfully"
          # 2026-08-23: the audit volume on the active leader filled and Vault
          # failed closed — HTTP 500 on every audited path for ~28h, all 132
          # ExternalSecrets stuck, while sys/health kept answering 200 because
          # liveness endpoints are not audited. PVFillingUp DID fire (critical,
          # 36h continuous) and was read as a capacity warning, so these three
          # alerts exist to (a) fire earlier at 80% and (b) say what it actually
          # means rather than leaving the reader to infer it.
          # Runbook: docs/runbooks/vault-audit-device-full.md
          - alert: VaultAuditVolumeFillingUp
            expr: |
              (kubelet_volume_stats_used_bytes{namespace="vault", persistentvolumeclaim=~"audit-vault-.+"}
               / kubelet_volume_stats_capacity_bytes{namespace="vault", persistentvolumeclaim=~"audit-vault-.+"}) * 100 > 80
            for: 15m
            labels:
              severity: critical
            annotations:
              summary: "VAULT WILL FAIL CLOSED: audit volume {{ $labels.persistentvolumeclaim }} is {{ $value | printf \"%.0f\" }}% full"
              description: "Vault's file audit device fails closed — when this volume fills, EVERY authenticated request returns HTTP 500 (logins, secret reads, ESO sync) while sys/health keeps returning 200, so the cluster looks healthy. This is not an ordinary disk-space warning. pvc-autoresizer will grow the volume only up to its storage_limit annotation (10Gi) and then stop. Fix: docs/runbooks/vault-audit-device-full.md"
          # Keyed on kube-state-metrics, NOT on the job's own pushed heartbeat:
          # if the CronJob never runs, a pushgateway metric is simply absent and
          # an alert built on it stays silent forever — the exact blind spot this
          # is meant to close. kube_cronjob_status_last_successful_time exists as
          # soon as the CronJob object does. The job also exits non-zero when an
          # archive fails to verify, so this covers failure as well as absence.
          - alert: VaultAuditRotationStale
            expr: |
              (time() - kube_cronjob_status_last_successful_time{cronjob="vault-audit-rotate", namespace="vault"}) > 129600
              and kube_cronjob_status_last_successful_time{cronjob="vault-audit-rotate", namespace="vault"} > 0
            for: 30m
            labels:
              severity: critical
            annotations:
              summary: "Vault audit-log rotation last succeeded {{ $value | humanizeDuration }} ago (threshold: 36h)"
              description: "The vault-audit-rotate CronJob runs daily and is what keeps the audit log bounded. While it is not running the log grows unchecked (~150 MiB/day on the active leader) toward the point where Vault fails closed. Runbook: docs/runbooks/vault-audit-device-full.md"
          - alert: VaultAuditRotationNeverSucceeded
            expr: kube_cronjob_status_last_successful_time{cronjob="vault-audit-rotate", namespace="vault"} == 0
            for: 26h
            labels:
              severity: critical
            annotations:
              summary: "Vault audit-log rotation CronJob has never completed successfully"
              description: "Fires 26h after the CronJob is created (one full daily cycle plus margin) if it has still never succeeded — e.g. RBAC denied, the NFS archive volume will not mount, or the exec into the vault pods fails."
          - alert: VaultAuditRotationFailing
            expr: audit_rotate_failed > 0
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Vault audit-log rotation failed to archive {{ $value | printf \"%.0f\" }} pod(s) — logs left intact, volume still growing"
              description: "The rotation job verifies each gzip archive before truncating the live log, so a failure here means the archive could not be written or did not verify. No audit data was lost, but the volume is not being reclaimed."
          # db-rotation-watcher (stacks/vault/db_rotation_watcher.tf) pushes one
          # group per static role after each Tuesday rotation:
          # db_rotation_sync_lag_seconds (Vault rotation -> last ExternalSecret
          # refresh) and db_rotation_last_seen_timestamp. The app-side outcome
          # is the Loki rule DbAuthFailuresAfterRotation.
          # Runbook: docs/runbooks/db-credential-rotation.md
          - alert: DbRotationSyncLagHigh
            # Pushgateway keeps the value all week, so only a lag from the
            # last 6h counts.
            expr: |
              db_rotation_sync_lag_seconds > 120
              and on(role) (time() - db_rotation_last_seen_timestamp) < 21600
            for: 0m
            labels:
              severity: warning
            annotations:
              summary: "Vault role {{ $labels.role }}: ExternalSecrets took {{ $value | humanizeDuration }} to pick up the rotated password (threshold 2m)"
              description: "The db-rotation-watcher saw the rotation but the role's ExternalSecrets did not refresh within 2 minutes (5 minutes means it gave up). Apps on that role may be failing to log in until ESO's 15m poll. Check the watcher Job logs: kubectl -n vault logs -l app=db-rotation-watcher --tail=200"
          - alert: DbRotationWatcherSilent
            # Tuesday from 11:00 UTC, the rotation hour is over: some role
            # should have been seen rotating today. 3600 * (hour() + 1) is
            # longer than the time since midnight, so a value from today
            # always passes. Covers a watcher that never ran, crashed, could
            # not push, and Vault not rotating at all.
            expr: |
              (day_of_week() == 2 and hour() >= 11)
              and on() (
                (time() - max(db_rotation_last_seen_timestamp)) > 3600 * (hour() + 1)
                or on() absent(db_rotation_last_seen_timestamp)
              )
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "db-rotation-watcher reported no Vault DB rotation this Tuesday"
              description: "Every database static role is scheduled between 10:00 and 10:45 UTC on Tuesday, and the db-rotation-watcher pushes db_rotation_last_seen_timestamp for each one it sees. Nothing arrived today. Either the CronJob did not run (kubectl -n vault get jobs), it could not log in to Vault or push to the Pushgateway, or Vault did not rotate (vault read database/static-roles/pg-linkwarden, last_vault_rotation)."
          - alert: DbRotationWatcherFailed
            expr: kube_job_status_failed{namespace="vault", job_name=~"db-rotation-watcher-.*"} > 0
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "db-rotation-watcher Job {{ $labels.job_name }} failed"
              description: "The Tuesday watcher exited with an error or hit its 11:05 deadline. Rotations fall back to the 15m ExternalSecret poll. Logs: kubectl -n vault logs job/{{ $labels.job_name }}"
          # vault_raft_storage_stats_applied_index, NOT vault_raft_last_index_gauge.
          # The latter is what this rule shipped with in April and it does not
          # exist in Vault 1.18.5 — checked against a live /v1/sys/metrics dump
          # on 2026-09-03, which is also why nobody noticed: a rule referencing
          # a metric that was never emitted evaluates to nothing, and nothing is
          # exactly what a healthy cluster looks like.
          # A flat commit index alone is not enough: an idle cluster commits
          # nothing for minutes at a time. Vault before 1.18.3 hid this,
          # because a seal-unwrapper bug (GH-29050) turned reads into
          # storage writes, about one per minute here; from 1.19.5 this
          # rule fired on every quiet 5 minutes. A hung leader also stops
          # completing requests, while a healthy active node always has
          # some (never under 0.1/s over 7 days, 2026-10-09: ESO refreshes
          # every 10s), so both must stall before this fires.
          - alert: VaultRaftLeaderStuck
            expr: |
              (vault_core_active == 1)
              and on(instance)
              (rate(vault_raft_storage_stats_applied_index[5m]) == 0)
              and on(instance)
              (rate(vault_core_handle_request_count[5m]) == 0)
            for: 2m
            labels:
              severity: critical
            annotations:
              summary: "Vault raft leader {{ $labels.instance }} is active but has committed nothing and completed no requests for >2m"
              description: "The raft leader is reachable on TCP but its commit index has stalled — likely a stuck goroutine hang (see 2026-04-22 post-mortem). External /v1/sys/health will be 503. Recovery: graceful delete of the stuck pod (see docs/runbooks/vault-raft-leader-deadlock.md)."
          - alert: VaultHAStatusUnavailable
            expr: |
              (count(up{job="vault"} == 1) > 0)
              and
              (count(vault_core_active == 1) == 0)
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "Vault pods are Up but no pod reports HA active leader"
              description: "At least one Vault pod is scraping healthy, but no pod has vault_core_active=1. HA layer is broken — external endpoint will be 503 even though the pods themselves are alive. See docs/runbooks/vault-raft-leader-deadlock.md."
          - alert: VaultwardenBackupStale
            expr: (time() - kube_cronjob_status_last_successful_time{cronjob="vaultwarden-backup", namespace="vaultwarden"}) > 86400
            for: 30m
            labels:
              severity: critical
            annotations:
              summary: "Vaultwarden backup is {{ $value | humanizeDuration }} old (threshold: 24h, runs every 6h)"
          - alert: VaultwardenBackupNeverSucceeded
            expr: kube_cronjob_status_last_successful_time{cronjob="vaultwarden-backup", namespace="vaultwarden"} == 0
            for: 1h
            labels:
              severity: critical
            annotations:
              summary: "Vaultwarden backup CronJob has never completed successfully"
          - alert: MailserverBackupStale
            expr: (time() - kube_cronjob_status_last_successful_time{cronjob="mailserver-backup", namespace="mailserver"}) > 129600
            for: 30m
            labels:
              severity: critical
            annotations:
              summary: "Mailserver backup is {{ $value | humanizeDuration }} old (threshold: 36h, runs daily 03:00)"
          - alert: MailserverBackupNeverSucceeded
            expr: kube_cronjob_status_last_successful_time{cronjob="mailserver-backup", namespace="mailserver"} == 0
            for: 1h
            labels:
              severity: critical
            annotations:
              summary: "Mailserver backup CronJob has never completed successfully"
          - alert: VaultwardenDown
            expr: (kube_deployment_status_replicas_available{namespace="vaultwarden", deployment="vaultwarden"} or on() vector(0)) < 1
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "Vaultwarden has no available replicas — password manager down"
          - alert: VaultwardenSQLiteCorrupt
            expr: vaultwarden_sqlite_integrity_ok == 0
            for: 0m
            labels:
              severity: critical
            annotations:
              summary: "Vaultwarden SQLite database failed integrity check — data corruption detected"
          - alert: VaultwardenIntegrityCheckStale
            expr: (time() - vaultwarden_sqlite_integrity_check_timestamp) > 7200
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Vaultwarden integrity check hasn't run in {{ $value | humanizeDuration }} (expected hourly)"
          - alert: RedisBackupStale
            expr: (time() - kube_cronjob_status_last_successful_time{cronjob="redis-backup", namespace="redis"}) > 691200
            for: 30m
            labels:
              severity: critical
            annotations:
              summary: "Redis backup is {{ $value | humanizeDuration }} old (threshold: 8d)"
          - alert: RedisBackupNeverSucceeded
            expr: kube_cronjob_status_last_successful_time{cronjob="redis-backup", namespace="redis"} == 0
            for: 1h
            labels:
              severity: critical
            annotations:
              summary: "Redis backup CronJob has never completed successfully"
          # ClickHouse (rybbit) and Dolt (beads-server) daily backups, added
          # 2026-10-10 for the software-currency pre-upgrade snapshot step.
          # Both jobs push backup_last_success_timestamp only after the dump
          # has been restored into a scratch copy and checked, so the metric
          # means "a readable backup exists", not just "the CronJob exited 0".
          # Daily at 01:10 / 01:25 UTC; 36h matches MySQL/PostgreSQL. Failed
          # runs are also caught by BackupCronJobFailed below.
          - alert: ClickHouseBackupStale
            expr: (time() - backup_last_success_timestamp{job="clickhouse-backup"}) > 129600
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "ClickHouse (rybbit) backup is {{ $value | humanizeDuration }} old (threshold: 36h, runs daily 01:10)"
              description: "rybbit/clickhouse-backup has not pushed a verified backup. Read the last job's logs; restore steps are in docs/runbooks/restore-clickhouse.md."
          - alert: ClickHouseBackupNeverRun
            expr: absent(backup_last_success_timestamp{job="clickhouse-backup"})
            for: 48h
            labels:
              severity: warning
            annotations:
              summary: "ClickHouse (rybbit) backup has never reported a successful run to Pushgateway"
          # claude-sessions (ADR-0039, ADR-0063): a clickhouse-backup snapshot
          # to NFS, started by the nightly chain at about 00:01 UTC
          # (stacks/claude-sessions/files/snapshot.sh). The job pushes only
          # after the snapshot is complete and renamed from snap-*.part.
          - alert: ClaudeSessionsBackupStale
            expr: (time() - backup_last_success_timestamp{job="claude-sessions-backup"}) > 129600
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "Claude session store backup is {{ $value | humanizeDuration }} old (threshold: 36h, runs nightly about 00:01)"
              description: "claude-sessions/clickhouse-backup has not pushed a successful backup. Read the last job's logs; restore steps are in docs/runbooks/restore-claude-sessions.md."
          - alert: ClaudeSessionsBackupNeverRun
            expr: absent(backup_last_success_timestamp{job="claude-sessions-backup"})
            for: 48h
            labels:
              severity: warning
            annotations:
              summary: "Claude session store backup has never reported a successful run to Pushgateway"
          - alert: DoltBackupStale
            expr: (time() - backup_last_success_timestamp{job="dolt-backup"}) > 129600
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "Dolt (beads-server) backup is {{ $value | humanizeDuration }} old (threshold: 36h, runs daily 01:25)"
              description: "beads-server/dolt-backup has not pushed a verified backup. Read the last job's logs; restore steps are in docs/runbooks/restore-dolt.md."
          - alert: DoltBackupNeverRun
            expr: absent(backup_last_success_timestamp{job="dolt-backup"})
            for: 48h
            labels:
              severity: warning
            annotations:
              summary: "Dolt (beads-server) backup has never reported a successful run to Pushgateway"
          # Dolt history backup (beads-server/dolt-history-backup, added
          # 2026-10-19): full stores with commit history, restored from the NFS
          # copy and checked before it pushes backup_last_success_timestamp.
          # Daily at 01:45 UTC; same 36h threshold as the row backup above.
          - alert: DoltHistoryBackupStale
            expr: (time() - backup_last_success_timestamp{job="dolt-history-backup"}) > 129600
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "Dolt (beads-server) history backup is {{ $value | humanizeDuration }} old (threshold: 36h, runs daily 01:45)"
              description: "beads-server/dolt-history-backup has not pushed a verified backup. Read the last job's logs; restore steps are in docs/runbooks/restore-dolt.md."
          - alert: DoltHistoryBackupNeverRun
            expr: absent(backup_last_success_timestamp{job="dolt-history-backup"})
            for: 48h
            labels:
              severity: warning
            annotations:
              summary: "Dolt (beads-server) history backup has never reported a successful run to Pushgateway"
          # PostgreSQL dumps, grouped: the dbaas dump (globals plus one dump per
          # database since 2026-11-03, when the separate per-db job was merged
          # into it) and the Immich dump. Each job pushes
          # backup_last_success_timestamp only after every database dumped. The
          # kube_cronjob-based PostgreSQLBackupStale above fires on a Job exiting
          # 0, so this adds Immich and reads the job's own success signal. Same 36h threshold
          # as ClickHouse/Dolt; all three run daily around 00:00.
          - alert: PostgresBackupPushStale
            expr: (time() - backup_last_success_timestamp{job=~"postgresql-backup|immich-postgresql-backup"}) > 129600
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.job }} has not pushed a successful backup for {{ $value | humanizeDuration }} (threshold: 36h, runs daily)"
              description: "Read the last run of the {{ $labels.job }} CronJob (namespace dbaas, or immich for immich-postgresql-backup). Restore steps: docs/runbooks/restore-postgresql.md."
          - alert: PostgresBackupNeverPushed
            expr: |
              absent(backup_last_success_timestamp{job="postgresql-backup"})
              or absent(backup_last_success_timestamp{job="immich-postgresql-backup"})
            for: 48h
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.job }} has never reported a successful run to Pushgateway"
          - alert: PrometheusBackupStale
            # The backup sidecar runs monthly on the 1st SUNDAY 04:00 UTC.
            # Consecutive first-Sundays can be up to ~35-37 days apart (e.g.
            # May 3 → Jun 7 = 35d), so a 32d threshold false-fired every year
            # in the gap before the next run. 40d (3456000s) clears the max
            # first-Sunday spacing with margin while still catching a genuinely
            # missed monthly backup.
            expr: (time() - prometheus_backup_last_success_timestamp{job="prometheus-backup"}) > 3456000
            for: 30m
            labels:
              severity: critical
            annotations:
              summary: "Prometheus backup is {{ $value | humanizeDuration }} old (threshold: 40d)"
          - alert: PrometheusBackupNeverRun
            expr: absent(prometheus_backup_last_success_timestamp{job="prometheus-backup"})
            for: 32d
            labels:
              severity: warning
            annotations:
              summary: "Prometheus backup has never reported a successful run (sidecar runs monthly, 1st Sunday 04:00 UTC — alert only fires if absent for >32d)"
          - alert: CSIDriverCrashLoop
            expr: kube_pod_container_status_waiting_reason{reason="CrashLoopBackOff", namespace=~"nfs-csi|proxmox-csi"} > 0
            for: 10m
            labels:
              severity: critical
            annotations:
              summary: "CSI driver CrashLoopBackOff in {{ $labels.namespace }}/{{ $labels.pod }} — storage-layer failure risk"
          # reason!="" picks the series KSM sets once the whole Job has failed
          # (BackoffLimitExceeded, DeadlineExceeded); the reason-less series
          # counts failed pods, so a run its retry rescued used to fire too.
          # The 24h start-time bound stops a failed Job firing until someone
          # deletes it: one 2026-11-02 broker-sync failure posted four times
          # over a day. A backup that keeps failing is the *BackupStale rules'
          # job.
          - alert: BackupCronJobFailed
            expr: |
              kube_job_status_failed{job_name=~".*backup.*", reason!=""} > 0
                and on(namespace, job_name) (time() - kube_job_status_start_time) < 86400
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Backup job failed: {{ $labels.namespace }}/{{ $labels.job_name }}"
          # ha-sofia (VM 103) is not imaged and since 2026-11-11 sits on the single
          # unmirrored SSD, so HA's own daily backup (to the Synology, key in
          # secret/emo/ha-sofia-backup-key) is the only way back (infra#120).
          # HA exports the backup integration's last-success timestamp; 36h
          # allows one missed daily run. absent() is covered by
          # HomeAssistantMetricsMissing, so only a stale value fires here.
          - alert: HomeAssistantSofiaBackupStale
            expr: (time() - haos_sensor_timestamp_seconds{job="haos", entity="sensor.backup_last_successful_automatic_backup"}) > 129600
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "ha-sofia has had no successful automatic backup for {{ $value | humanizeDuration }}; VM 103 is on a single unmirrored SSD, see docs/architecture/home-automation.md"
          # ha-london (the Pi 3 in London) writes its weekly automatic backup
          # (Sun 05:00 Europe/London) through Supervisor network storage to
          # /srv/nfs/ha-london-backup on the Proxmox host. Without it the only
          # copies sit on the Pi's SD card. ha-london-backup-status (hourly,
          # textfile collector) reports the newest archive's mtime, 0 when there
          # is none; 8 days allows the weekly run plus a day. absent() covers the
          # script or the export going away, after 6h so a host reboot is quiet.
          # docs/architecture/london-site.md, "Backups".
          - alert: HomeAssistantLondonBackupStale
            expr: |
              (time() - ha_london_backup_newest_file_timestamp_seconds{job="proxmox-host"}) > 691200
                or absent(ha_london_backup_newest_file_timestamp_seconds{job="proxmox-host"})
            for: 6h
            labels:
              severity: warning
            annotations:
              summary: "ha-london's newest backup on the Proxmox host (/srv/nfs/ha-london-backup) is over 8 days old or missing; its only other copies are on the Pi's SD card. See docs/architecture/london-site.md, Backups"
          # ha-london's history lives in Postgres in Sofia (stacks/dbaas,
          # ha_london_db.tf). The recorder normally writes a state row every
          # few minutes; the Pi's own watchdog (packages/recorder_watchdog.yaml)
          # restarts Core after 15 minutes stale once the database answers.
          # Still stale after an hour means the tunnel is down, the Pi is down,
          # or the watchdog did not recover it. docs/architecture/london-site.md,
          # "History (recorder)".
          - alert: HomeAssistantLondonHistoryStale
            expr: cnpg_ha_london_recorder_age_seconds > 3600
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "ha-london has recorded no history for {{ $value | humanizeDuration }}; check the tunnel, the Pi and its recorder watchdog. See docs/architecture/london-site.md, History (recorder)"
          - alert: LVMSnapshotStale
            expr: (time() - lvm_snapshot_last_run_timestamp{job="lvm-pvc-snapshot"}) > 108000
            for: 30m
            labels:
              severity: critical
            annotations:
              summary: "LVM PVC snapshots are {{ $value | humanizeDuration }} old (expected daily)"
              description: "Timer lvm-pvc-snapshot.timer on 192.168.1.127 hasn't pushed fresh metrics. Runbook: docs/runbooks/restore-lvm-snapshot.md"
          - alert: LVMSnapshotNeverRun
            expr: absent(lvm_snapshot_last_run_timestamp{job="lvm-pvc-snapshot"})
            for: 48h
            labels:
              severity: warning
            annotations:
              summary: "LVM PVC snapshot job has never reported metrics to Pushgateway"
          - alert: LVMSnapshotFailing
            expr: lvm_snapshot_last_status{job="lvm-pvc-snapshot"} != 0
            # for: 5m (was 0m) — ride out a single Pushgateway status flip; a real
            # failure persists until the next run overwrites it (alert-noise 2026-06-12)
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "LVM PVC snapshot job failed (status={{ $value }})"
          # The SAS pool is 537 GiB, small enough that one wrongly placed bulk
          # volume fills it. Warn at 85% used (80% until 2026-12-26). The
          # Postgres WAL archive in Garage (bucket pg-cluster-v18-wal, up to
          # about 130 GB with 4 bases and 28 days of WAL) takes the pool to
          # 74-82% at its weekly peak by design, which Viktor accepted
          # (docs/plans/2026-12-26-postgres-wal-archive.md); an 80% line would
          # fire on that planned peak every week. 85% is above it and the same
          # line as LVMThinPoolLow, which covers every pool.
          # Fed by lvm-pvc-snapshot, so it updates once a day (about 01:30 UTC,
          # the end of that nightly-chain step). The gauge is FREE percent, read
          # after the prune; StorageForecastFull (group "Storage forecast")
          # watches its trend.
          - alert: SASThinPoolFilling
            expr: lvm_snapshot_thinpool_free_pct{job="lvm-pvc-snapshot", vg="sas"} < 15
            for: 0m
            labels:
              severity: warning
            annotations:
              summary: "SAS thin pool sas/data has only {{ $value | printf \"%.0f\" }}% free (warns below 15% free, i.e. 85% used) — it is for small hot volumes and the Postgres WAL archive in Garage; check what landed there and the size of bucket pg-cluster-v18-wal"
          - alert: LVMThinPoolLow
            expr: lvm_snapshot_thinpool_free_pct{job="lvm-pvc-snapshot"} < 15
            for: 0m
            labels:
              severity: warning
            annotations:
              summary: "LVM thin pool {{ $labels.vg }}/data has only {{ $value }}% free — snapshot overhead may cause pool exhaustion"
          # --- 3-2-1 Backup Pipeline Alerts ---
          - alert: WeeklyBackupStale
            expr: (time() - daily_backup_last_run_timestamp{job="daily-backup"}) > 777600
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "Daily backup is {{ $value | humanizeDuration }} old (threshold: 9d)"
          - alert: WeeklyBackupFailing
            expr: daily_backup_last_status{job="daily-backup"} != 0
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Daily backup completed with errors (status={{ $value }})"
          - alert: OpnsenseBackupStale
            expr: (time() - backup_last_success_timestamp{job="opnsense-backup"}) > 777600
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "OPNsense config backup is {{ $value | humanizeDuration }} old (threshold: 9d)"
          # Site-router config backups (scripts/router-config-backup.sh, weekly
          # Sunday 04:30 on the PVE host). One series per router (instance).
          - alert: RouterConfigBackupStale
            expr: (time() - backup_last_success_timestamp{job="router-config-backup"}) > 777600
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "Router config backup for {{ $labels.instance }} is {{ $value | humanizeDuration }} old (threshold: 9d)"
          - alert: RouterConfigBackupFailing
            expr: backup_last_status{job="router-config-backup"} != 0
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "Router config backup for {{ $labels.instance }} failed on its last run"
              description: "router-config-backup on the PVE host could not fetch a valid config archive. Run `systemctl start router-config-backup` and read `journalctl -u router-config-backup`; usually the tunnel to the router is down or the router's pinned key line in /etc/dropbear/authorized_keys is missing. Docs: docs/architecture/backup-dr.md."
          # Site-router provisioning (.woodpecker/router-provision.yml, hourly
          # and on push): scripts/sofia-flint and scripts/london-flint
          # provision.sh. One series per router (instance flint-sofia,
          # flint-london), pushed by scripts/ci/router-provision.sh.
          - alert: RouterProvisionFailing
            expr: router_provision_last_status{job="router-provision"} != 0
            for: 90m
            labels:
              severity: warning
            annotations:
              summary: "The provision run for {{ $labels.instance }} has failed for over an hour"
              description: "Read the latest router-provision pipeline log on ci.viktorbarzin.me (step sofia or london). For flint-london a WireGuard tunnel outage fails it too. The router keeps its last good state; nothing is undone by a failed run."
          - alert: RouterProvisionStale
            expr: (time() - router_provision_last_success_timestamp{job="router-provision"}) > 10800
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "No successful provision run for {{ $labels.instance }} in {{ $value | humanizeDuration }}"
              description: "The hourly Woodpecker cron router-provision (GET /api/repos/1/cron) may be paused or deleted, or every run fails. A firmware upgrade or reset is not repaired until it runs."
          - alert: RouterProvisionReverted
            expr: router_provision_changes{job="router-provision"} > 0
            labels:
              severity: warning
            annotations:
              summary: "The hourly provision run repaired {{ $value }} thing(s) on {{ $labels.instance }}"
              description: "Something on the router had moved away from the provision script: a GL firmware upgrade, a reset, or a change made on the router. The script has put it back. The changed: lines in the latest router-provision pipeline log say what. If a person changed it on purpose, change the script instead, or the next run reverts it again."
          - alert: RouterProvisionWarnings
            expr: router_provision_warnings{job="router-provision"} > 0
            for: 2h
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.instance }}: {{ $value }} provision check(s) warn for over two hours"
              description: "A setting that a web UI owns differs from the intended value, or a check failed. The script never changes UI settings; the WARNING lines in the latest router-provision pipeline log say which page to fix."
          - alert: OffsiteBackupSyncStale
            expr: (time() - backup_last_success_timestamp{job="offsite-backup-sync"}) > 777600
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "Offsite backup sync is {{ $value | humanizeDuration }} old (threshold: 9d)"
          - alert: OffsiteBackupSyncFailing
            expr: offsite_sync_last_status{job="offsite-backup-sync"} != 0
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Offsite backup sync last run reported errors (status={{ $value }})"
          # Destination capacity. Until 2026-08-06 NOTHING watched the Synology's
          # free space: the runbook claimed NodeFilesystemFull covered it via a PVE
          # NFS mount at /mnt/synology-backup, but that mount does not exist (the
          # PVE node_exporter exports no nfs4 filesystem), so the rule could never
          # match. /volume1 reached 99% (103 GiB free, ~1 day from stopping the
          # offsite leg) and only surfaced because an unrelated navidrome PVC shares
          # the volume. offsite-sync-backup now publishes the gauges directly.
          # Warn threshold moved 10% -> 6% free on 2026-09-04, the revisit the
          # runbook asked for. 10% was a placeholder picked on 2026-08-06 before
          # any steady state existed. It sits inside this disk's normal
          # operating band: 95% used is where /volume1 lives and needs no action
          # (a7fd8211), so a 10% warning reports the baseline, not a problem.
          # 6% is below the band and still a step ahead of the 4% critical.
          - alert: OffsiteDestinationFillingUp
            expr: |
              (offsite_dest_available_bytes{job="offsite-backup-sync"}
               / offsite_dest_size_bytes{job="offsite-backup-sync"}) * 100 < 6
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "Offsite backup destination (Synology /volume1) is {{ $value | printf \"%.1f\" }}% free"
              description: "Copy 3 of 3-2-1 stops when this fills. Reclaim order MATTERS: delete share SNAPSHOTS first (snapshot-pinned data frees nothing, and rewriting it allocates new extents while snapshots hold the old). Runbook: docs/runbooks/synology-storage.md; retention lives in synoretentionconf, NOT sharesnap.conf."
          - alert: OffsiteDestinationAlmostFull
            expr: |
              (offsite_dest_available_bytes{job="offsite-backup-sync"}
               / offsite_dest_size_bytes{job="offsite-backup-sync"}) * 100 < 4
            for: 15m
            labels:
              severity: critical
            annotations:
              summary: "Offsite backup destination (Synology /volume1) is only {{ $value | printf \"%.1f\" }}% free — offsite backups are about to stop"
              description: "Act now. Delete the oldest Backup-share snapshots (see docs/runbooks/synology-storage.md), then let the btrfs cleaner reclaim (async, minutes)."
          # Dead-man: the gauges only exist if the sync can reach the Synology and
          # read df. Their absence is itself a signal the destination is unreachable.
          - alert: OffsiteDestinationCapacityUnknown
            expr: absent(offsite_dest_available_bytes{job="offsite-backup-sync"})
            for: 48h
            labels:
              severity: warning
            annotations:
              summary: "No offsite destination capacity metric for 48h — cannot tell if the Synology is filling"
              description: "offsite-sync-backup could not read df on the Synology (SSH/mount problem), or the script predates the 2026-08-06 capacity push. Check: ssh root@192.168.1.127 journalctl -u offsite-sync-backup."
          - alert: NfsMirrorStale
            expr: (time() - nfs_mirror_last_run_timestamp{job="nfs-mirror"}) > 1382400
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "NFS local mirror to sda is {{ $value | humanizeDuration }} old (threshold: 16d / 2 weekly cycles)"
          - alert: NfsMirrorFailing
            expr: nfs_mirror_last_status{job="nfs-mirror"} != 0
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "NFS local mirror last run failed (status={{ $value }})"
          # nightly-chain on the PVE host (scripts/nightly-chain.sh, since
          # 2026-11-10) is now the only thing that starts the night's dumps and
          # the six host backup steps, so a chain that stops running stops all
          # of them. The per-backup *Stale alerts still fire, but only after
          # 30 h to 9 d; these say which link broke the same morning.
          - alert: NightlyChainNotSucceeding
            expr: (time() - nightly_chain_last_success_timestamp{job="nightly-chain"}) > 108000
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "The nightly backup chain has not finished cleanly for {{ $value | humanizeDuration }}"
              description: "nightly-chain on the PVE host starts the DB dumps, then nfs-mirror, lvm-pvc-snapshot, daily-backup, t3-state-pull and offsite-sync-backup. Read `journalctl -u nightly-chain` on the host and check NightlyChainStepFailed for the step. Docs: docs/architecture/backup-dr.md."
          - alert: NightlyChainStepFailed
            expr: nightly_chain_step_ok{job="nightly-chain"} == 0
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Nightly backup chain step {{ $labels.step }} failed on its last run"
              description: "A step is a host unit (journalctl -u <step> on the PVE host) or a dump as <namespace>/<cronjob> (kubectl get jobs -n <namespace>, Jobs named <cronjob>-chain-<stamp>). The chain carries on after a failed step. Docs: docs/architecture/backup-dr.md."
          # T3 snapshots off the devvm (scripts/t3-state-pull.sh, a nightly-chain
          # step since 2026-11-11). The devvm writes one per user on Sundays at
          # ~03:30 UTC (weekly since 2026-12-05) and the chain pulls it that
          # night, so the newest copy on sda is up to ~7.9 days old just before
          # the next one. 9 days means a whole week's snapshot never reached sda.
          # ancamilea left the roster on 2026-08-17 and her last snapshot stays
          # on sda on purpose, so she is excluded by name. A user who leaves
          # T3 later is added here and in docs/architecture/backup-dr.md
          # ("Freshness"); there is no age cut-off, which would let a missed
          # page resolve itself after 30 days.
          - alert: T3SnapshotOffVmStale
            expr: |
              (time() - t3_state_pull_newest_snapshot_timestamp{job="t3-state-pull", user!="ancamilea"}) > 777600
            for: 3h
            labels:
              severity: warning
            annotations:
              summary: "Newest T3 snapshot of {{ $labels.user }} on the PVE host is {{ $value | humanizeDuration }} old"
              description: "A rebuilt devvm would lose that user's T3 threads since then. Check the devvm side (`systemctl status t3-backup-state`, `sudo ls -l /var/backups/t3-state/<user>`) and the host side (`journalctl -u t3-state-pull` on 192.168.1.127, `ls -l /mnt/backup/t3-state/<user>`). Docs: docs/architecture/backup-dr.md, T3 snapshots."
          - alert: T3SnapshotPullNeverReported
            expr: absent(t3_state_pull_newest_snapshot_timestamp{job="t3-state-pull"})
            for: 48h
            labels:
              severity: warning
            annotations:
              summary: "No T3 snapshot on the PVE host has been reported for 48 h"
              description: "t3-state-pull has not pushed to the Pushgateway, or /mnt/backup/t3-state is empty, so no T3 thread history is kept off the devvm. Run `nightly-chain --only t3-state-pull` on 192.168.1.127 and read its journal. Docs: docs/architecture/backup-dr.md, T3 snapshots."
          - alert: NightlyChainRanWithoutLock
            expr: nightly_chain_lock_acquired{job="nightly-chain"} == 0
            for: 5m
            labels:
              severity: info
            annotations:
              summary: "The nightly backup chain ran without kured's node lock"
              description: "It waited 2 h and the lock (weave.works/kured-node-lock on kured/kured) was still held, so a kured reboot or an upgrade drain may have overlapped the backups. `kubectl get ds -n kured kured -o jsonpath='{.metadata.annotations}'` shows the holder."
          # The three vzdump rules (VzdumpBackupStale, VzdumpBackupNeverRun,
          # VzdumpBackupFailing) were removed on 2026-09-23. The backup they
          # watched was retired on 2026-09-15 (d05be720): vzdump-vms.timer is
          # disabled on the PVE host on purpose, and scripts/ci/pve-scripts-sync.sh
          # keeps it disabled, because each weekly run read all 228 GiB of the
          # devvm's disk and took sdc read latency from 0.23 ms to 107 ms. The
          # restore path is now the devvm playbook plus devvm-home-backup.
          #
          # Left in place, the rules could only ever report the retirement.
          # VzdumpBackupStale started firing once the last image (2026-09-13)
          # passed 8 days old and would have fired forever. VzdumpBackupNeverRun
          # would have joined it the first time the Pushgateway lost the
          # series. The last three images stay on /mnt/backup/vzdump as a floor
          # that no longer advances; reviving the backup means re-enabling the
          # timer, dropping it from DISABLED_TIMERS, and restoring these rules
          # from git history.
          - alert: BackupDiskFull
            expr: (1 - node_filesystem_avail_bytes{job="proxmox-host", mountpoint="/mnt/backup"} / node_filesystem_size_bytes{job="proxmox-host", mountpoint="/mnt/backup"}) > 0.85
            for: 15m
            labels:
              severity: critical
            annotations:
              summary: "Backup disk /mnt/backup is {{ $value | humanizePercentage }} full"
          - alert: NewTailscaleClient
            expr: irate(headscale_machine_registrations_total{action="reauth"}[5m]) > 0
            for: 5m
            labels:
              severity: info
            annotations:
              summary: "New Tailscale client registered ({{ $value | printf \"%.2f\" }} reauth/s)"
          - alert: CrowdSecDown
            # max(), not a bare up==0, since the crowdsec job went from one
            # service target to per-pod targets on 2026-09-02 (see the job in
            # extraScrapeConfigs). LAPI is only down when every replica is, and
            # a single pod restart should not page — two of the three were 44
            # minutes old when this changed. A partial outage still shows in
            # the up series and on the dashboard.
            expr: max(up{job="crowdsec"}) == 0
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "CrowdSec LAPI down — no new decisions; the Traefik bouncer serves its last known set"
          # CrowdSec L7 enforcement (the in-process Traefik bouncer). Replaced the
          # three CrowdSecEdge* alerts on 2026-08-18 when enforcement moved off
          # the Cloudflare edge — those watched a Rules-List sync that no longer
          # exists. Their lesson is kept: the edge sync sat broken for days at a
          # time with `crowdsec_cf_list_sync_success` correctly pushed as 0 and
          # nothing reading it, so the replacement path gets a liveness signal
          # from the start.
          #
          # The plugin runs under Yaegi and cannot cheaply export Prometheus
          # counters, so its own decisions are logged (`[crowdsec-bouncer]
          # action=...`) and alerted on from Loki — see stacks/monitoring loki.tf.
          # Liveness, though, is measurable from the LAPI side without any of
          # that: LAPI counts requests per bouncer, so if the plugin stops polling
          # the counter simply stops moving.
          #
          # Guarded on LAPI being up, because when LAPI is down the series goes
          # ABSENT rather than flat, and CrowdSecDown above already says so.
          # Selector widened to bouncer=~"traefik.*" on 2026-08-31. Each traefik
          # POD registers with LAPI under its own name — the plain "traefik"
          # plus one "traefik@<pod-ip>" per replica — so an exact match pinned
          # the alert to whichever registration existed when it was written.
          # After a traefik roll that series stops incrementing while every
          # current pod polls on schedule, and because the stale registration
          # keeps the series present at rate 0 the alert could never resolve.
          # Observed 2026-08-31: firing since 11:32 while cscli showed all three
          # live pods pulling within the last 60 seconds. Stale registrations
          # still accumulate (13 of them then); pruning those with
          # `cscli bouncers delete` is housekeeping, not a fix for this.
          # COUNTS POLLING PODS, does not SUM their request rate (2026-09-19).
          # The sum version could only see a TOTAL outage, and the one that
          # happened was partial: a single traefik pod lost its plugins while
          # the other two kept polling, so the sum stayed healthy and nothing
          # fired for seven hours. That is not a third of an outage, because
          # IPv6 ingress is pinned to one node by externalTrafficPolicy=Local,
          # so whichever pod sits there handles ALL IPv6 traffic. Measured over
          # the gap: polling pods 2 of 3, cluster 403 rate collapsed 0.34 -> 0.005
          # per second (a 98% drop) while total request volume was unchanged at
          # 7-8/s, and Meta's crawl switched from 403 to a Traefik 404 because
          # that pod's routers lost their plugin-backed middleware too. It
          # self-healed on a traefik roll. One polling pod per replica is the
          # invariant; anything less is an enforcement hole on some slice of
          # traffic, and which slice depends on routing rather than on luck.
          #
          # `or vector(0)` is load-bearing, as it is on every `<` rule here:
          # count() over an empty match returns NO series, so the comparison
          # yields nothing and the rule goes silent in exactly the case it
          # exists to catch.
          - alert: CrowdSecL7BouncerNotPolling
            expr: ((count(count by (bouncer) (rate(cs_lapi_bouncer_requests_total{bouncer=~"traefik.*"}[15m]) > 0)) or vector(0)) < max(kube_deployment_spec_replicas{namespace="traefik",deployment="traefik"})) and on() (max(up{job="crowdsec"}) == 1)
            for: 30m
            keep_firing_for: 30m
            labels:
              severity: warning
            annotations:
              summary: "{{ $value }} of the Traefik CrowdSec bouncers are polling LAPI — enforcement is partial or off"
              description: >-
                The in-process bouncer on the websecure entrypoint polls
                /v1/decisions every 30s; LAPI has counted no request from it for
                30 minutes while LAPI itself is up. The plugin fails OPEN on the
                last known decision set, so traffic keeps flowing and existing
                bans keep applying — but nothing new is being enforced and an
                unban will not take effect. Check the traefik pods for
                `[crowdsec-bouncer] action=refresh-failed`, and that the plugin
                loaded at all: one broken Traefik plugin disables ALL of them, so
                confirm `Plugins loaded.` lists crowdsec.
          # Network IDS phase 3 (docs/runbooks/network-ids.md). The OPNsense
          # agent heartbeats every 30s, so 15 minutes with no request from it
          # while LAPI is up means the box stopped reporting Suricata alerts.
          - alert: CrowdSecOpnsenseAgentSilent
            expr: ((sum(increase(cs_lapi_machine_requests_total{machine="opnsense-edge"}[15m])) or on() vector(0)) == 0) and on() (max(up{job="crowdsec"}) == 1)
            for: 15m
            labels:
              severity: warning
              lane: security
            annotations:
              summary: "OPNsense's CrowdSec agent has not talked to LAPI for 15m: Suricata and firewall detections are not arriving"
              description: >-
                Check `service crowdsec status` and /var/log/crowdsec/crowdsec.log
                on OPNsense (ssh root@10.0.10.1), and that 10.0.20.210:8080 answers.
          # The Sofia Flint, the perimeter firewall, enforces the bans since
          # 2026-12-15 (docs/plans/2026-12-15-sofia-perimeter-firewall.md):
          # the ban mirror pulls them from LAPI, sofia-bans on the Flint pulls
          # the ban and C2 mirrors every 60 s and Feodo Tracker every hour, and reports the
          # last good download of each (sofia_blocklists.lua). A failed or
          # refused download keeps the old set, so these mean "stale", not
          # "open".
          - alert: CrowdSecBanMirrorNotPulling
            expr: ((sum(increase(cs_lapi_bouncer_requests_total{bouncer=~"banmirror.*"}[15m])) or on() vector(0)) == 0) and on() (max(up{job="crowdsec"}) == 1)
            for: 15m
            labels:
              severity: warning
              lane: security
            annotations:
              summary: "The ban mirror has not pulled decisions for 15m: the Sofia Flint's ban sets are going stale"
              description: >-
                Deployment crowdsec/crowdsec-ban-mirror (stacks/crowdsec
                blocklist_mirrors.tf) on 10.0.20.216, which the Flint reads
                every 60 s.
          - alert: FlintSofiaBanListStale
            expr: ((time() - max(sofia_blocklist_last_success_timestamp_seconds{job="flint-sofia", list="ban"})) > 600) or (absent(sofia_blocklist_last_success_timestamp_seconds{job="flint-sofia", list="ban"}) and on() (max(up{job="flint-sofia"}) == 1))
            for: 10m
            labels:
              severity: warning
              lane: security
            annotations:
              summary: "The Sofia Flint has not loaded the CrowdSec ban list for over 10 minutes: new bans are not dropped at the perimeter"
              description: >-
                On 192.168.1.1: `logread -e sofia-bans` says why (a download
                that failed, or one refused for holding under half the set);
                `/etc/init.d/sofia-bans running`; and that
                `curl http://10.0.20.216:41412/security/blocklist` answers.
                After a GL firmware upgrade, the hourly router-provision pipeline
                reinstalls the service (scripts/sofia-flint/provision.sh).
          - alert: FlintSofiaC2ListStale
            expr: ((time() - max(sofia_blocklist_last_success_timestamp_seconds{job="flint-sofia", list="c2"})) > 600) or (absent(sofia_blocklist_last_success_timestamp_seconds{job="flint-sofia", list="c2"}) and on() (max(up{job="flint-sofia"}) == 1))
            for: 10m
            labels:
              severity: warning
              lane: security
            annotations:
              summary: "The Sofia Flint has not loaded the CrowdSec C2 list for over 10 minutes: new C2 blocks are not enforced"
              description: >-
                On 192.168.1.1: `logread -e sofia-bans` says why, and
                `curl http://10.0.20.212:41412/security/blocklist` must answer
                200, or 404 "no decisions available". The mirror admits
                192.168.1.1 only (stacks/crowdsec blocklist_mirrors.tf).
          - alert: FlintSofiaFeodoListStale
            expr: ((time() - max(sofia_blocklist_last_success_timestamp_seconds{job="flint-sofia", list="feodo"})) > 3 * 3600) or (absent(sofia_blocklist_last_success_timestamp_seconds{job="flint-sofia", list="feodo"}) and on() (max(up{job="flint-sofia"}) == 1))
            for: 10m
            labels:
              severity: warning
              lane: security
            annotations:
              summary: "The Sofia Flint has not loaded Feodo Tracker's C2 list for over 3 hours"
              description: >-
                `logread -e sofia-bans` on 192.168.1.1. The list comes from
                https://feodotracker.abuse.ch/downloads/ipblocklist_recommended.txt.
          - alert: CrowdSecC2MirrorNotPulling
            expr: ((sum(increase(cs_lapi_bouncer_requests_total{bouncer=~"c2mirror.*"}[15m])) or on() vector(0)) == 0) and on() (max(up{job="crowdsec"}) == 1)
            for: 15m
            labels:
              severity: warning
              lane: security
            annotations:
              summary: "The C2 blocklist mirror has not pulled decisions for 15m: the Sofia Flint's C2 sets are going stale"
              description: >-
                Deployment crowdsec/crowdsec-c2-mirror (stacks/crowdsec
                blocklist_mirrors.tf) on 10.0.20.212, which the Flint reads
                every 60 s.
          # CrowdSec AppSec (ADR-0027): the Traefik bouncer asks these pods about
          # each request before it reaches the backend. The plugin fails open
          # when they are down, so an outage here means inspection is OFF, not
          # that traffic stops. The plugin's own signals (breaker trips, blocks,
          # added latency) are Loki rules in loki.tf.
          - alert: CrowdSecAppsecDown
            expr: (count(up{job="crowdsec-appsec"} == 1) or on() vector(0)) < 2
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "{{ $value }} of 2 CrowdSec AppSec pods are up — request inspection is reduced or off"
              description: >-
                The Traefik bouncer fails open, so requests keep flowing, but
                with no AppSec pod nothing is inspected and the bouncer's
                breaker will be tripping (see CrowdSecAppsecBreakerOpen).
                `kubectl -n crowdsec get pods -l type=appsec` and the pod logs;
                a pod that answers 401 to everything has lost LAPI.
          - alert: CrowdSecAppsecMemoryHigh
            expr: max by (pod) (container_memory_working_set_bytes{namespace="crowdsec",container="crowdsec-appsec"}) / on(pod) group_left max by (pod) (kube_pod_container_resource_limits{namespace="crowdsec",container="crowdsec-appsec",resource="memory"}) > 0.85
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "AppSec pod {{ $labels.pod }} is at {{ $value | humanizePercentage }} of its memory limit"
              description: >-
                An OOMKill restarts the pod; the other replica and the bouncer's
                fail-open cover it, but a pod that keeps climbing is a load or
                rule problem. Check request volume (cs_appsec_reqs_total).
          # Traefik regressions to watch since the AppSec check went in. The
          # check adds an outbound call per request inside the Traefik process.
          # ContainerOOMKilled and PodCrashLooping already cover hard failures
          # fleet-wide; these catch the slower ones.
          - alert: TraefikMemoryHigh
            expr: max by (pod) (container_memory_working_set_bytes{namespace="traefik",container="traefik"}) / on(pod) group_left max by (pod) (kube_pod_container_resource_limits{namespace="traefik",container="traefik",resource="memory"}) > 0.8
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Traefik pod {{ $labels.pod }} is at {{ $value | humanizePercentage }} of its 2560Mi memory limit"
              description: >-
                The 7-day peak before the AppSec check (2026-10-02) was 306 MiB.
                If this follows an AppSec change, suspect the bouncer's body
                handling first: the plugin should never hold more than 64 KiB per
                request. Flip appsecEnabled to false in
                stacks/traefik/modules/traefik/middleware.tf to rule it out; that
                is a dynamic reload, no restart.
          - alert: TraefikRestarting
            # `and ... offset 30m` limits this to pods that already existed 30m
            # ago. A brand-new pod sometimes fails its first liveness probe
            # before it prints anything and comes up on the second start (seen
            # 2026-09-28 and on the 2026-10-02 rollout), which would otherwise
            # fire this on every rollout.
            expr: increase(kube_pod_container_status_restarts_total{namespace="traefik",container="traefik"}[30m]) > 0 and on(pod) kube_pod_container_status_restarts_total{namespace="traefik",container="traefik"} offset 30m
            for: 0m
            labels:
              severity: warning
            annotations:
              summary: "Established Traefik pod {{ $labels.pod }} restarted in the last 30m"
              description: >-
                Check `kubectl -n traefik logs <pod> --previous` and
                last_terminated_reason. If it follows an AppSec change, flip
                appsecEnabled to false in stacks/traefik/modules/traefik/middleware.tf
                to rule the AppSec check out.
          - alert: KyvernoDown
            expr: (kube_deployment_status_replicas_available{namespace="kyverno", deployment="kyverno-admission-controller"} or on() vector(0)) < 1
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Kyverno admission controller down — policy enforcement disabled"
          - alert: SealedSecretsDown
            expr: (kube_deployment_status_replicas_available{namespace="sealed-secrets", deployment="sealed-secrets"} or on() vector(0)) < 1
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "Sealed Secrets controller down — new secrets can't be decrypted"
          - alert: WoodpeckerDown
            expr: (kube_statefulset_status_replicas_ready{namespace="woodpecker", statefulset="woodpecker-server"} or on() vector(0)) < 1
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Woodpecker CI server down — CI/CD pipelines not running"
          # buildkitd builds every image of the homelab fallback runner
          # (stacks/woodpecker/buildkitd.tf). Those workflows have no other
          # builder on purpose, so while it is down every fallback image build
          # fails.
          - alert: BuildkitdDown
            expr: (kube_deployment_status_replicas_available{namespace="woodpecker", deployment="buildkitd"} or on() vector(0)) < 1
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "buildkitd down: image builds on the homelab fallback runner fail"
              description: "kubectl -n woodpecker describe deploy/buildkitd; kubectl -n woodpecker logs deploy/buildkitd. Private repos build here once GitHub's monthly minutes are used up (docs/architecture/ci-cd.md, Routing builds through Woodpecker)."
          # BuildKit GC holds the cache under 40 GB of the 60Gi volume (67%).
          # Above 85% the GC is not keeping up or its config was lost.
          - alert: BuildkitdCacheNotCollected
            expr: kubelet_volume_stats_used_bytes{namespace="woodpecker", persistentvolumeclaim="buildkitd-cache"} / kubelet_volume_stats_capacity_bytes{namespace="woodpecker", persistentvolumeclaim="buildkitd-cache"} > 0.85
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "buildkitd cache volume {{ $value | humanizePercentage }} full; its GC should hold it under 67%"
              description: "kubectl -n woodpecker exec deploy/buildkitd -- buildctl du; check the [worker.oci] GC settings in the buildkitd-config ConfigMap (stacks/woodpecker/buildkitd.tf). buildctl prune frees it at once; the cache is rebuildable."
      - name: Critical Services
        rules:
          - alert: PostgreSQLDown
            expr: kube_pod_status_ready{namespace="dbaas", pod=~"pg-cluster-.*", condition="true"} != 1
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "PostgreSQL pod {{ $labels.pod }} is not ready"
          - alert: RedisDown
            expr: (kube_statefulset_status_replicas_ready{namespace="redis", statefulset="redis-v2"} or on() vector(0)) < 1
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "Redis is down — statefulset redis-v2 has no ready pod"
          - alert: RedisMemoryPressure
            # Single instance, volatile-lru (2026-05-30): at maxmemory, TTL'd
            # (cache) keys are evicted but TTL-less keys (Immich BullMQ + Celery
            # jobs) are NOT — so once cache headroom is gone, queue writes start
            # erroring. 80% is the backstop to intervene (bump maxmemory) first.
            expr: redis_memory_used_bytes{namespace="redis"} / redis_memory_max_bytes{namespace="redis"} > 0.80
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Redis pod {{ $labels.pod }} using {{ $value | humanizePercentage }} of maxmemory — volatile-lru evicting cache keys; queue writes at risk"
          - alert: RedisEvictions
            # volatile-lru evicts only TTL'd (cache) keys under pressure — an
            # occasional eviction is by design, but a sustained rate means we're
            # near maxmemory and should raise it before queue writes error.
            expr: rate(redis_evicted_keys_total{namespace="redis"}[5m]) > 0
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Redis pod {{ $labels.pod }} evicting keys ({{ $value }} keys/s) — near maxmemory"
          - alert: RedisForkLatencyHigh
            # A fork over 500ms means BGSAVE / AOF rewrite is stalling the main
            # thread long enough to delay client requests. COW pressure or
            # constrained memory headroom are the usual causes. redis_exporter
            # publishes Redis's latest_fork_usec as redis_latest_fork_seconds
            # (seconds); the rule used to query redis_latest_fork_usec, which
            # does not exist, so it could never fire (fixed 2026-10-10). The
            # gauge holds the last fork's duration until the next fork, so one
            # slow fork fires once and clears at the next normal one. Over the
            # 26 weeks to 2026-10-10 five pod lifetimes peaked above 0.5s.
            expr: redis_latest_fork_seconds{namespace="redis"} > 0.5
            for: 0m
            labels:
              severity: warning
            annotations:
              summary: "Redis pod {{ $labels.pod }} fork took {{ $value | humanizeDuration }} (>500ms) — investigate memory headroom"
          - alert: RedisAOFRewriteLong
            expr: redis_aof_rewrite_in_progress{namespace="redis"} == 1
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Redis pod {{ $labels.pod }} AOF rewrite running >10m — COW memory risk, investigate"
          - alert: RedisAclSyncStale
            # redis-acl-sync (stacks/redis/modules/redis/acl.tf, B40) runs
            # every 10 minutes and pushes this only after a run that applied the
            # ACL users and checked AUTH for each. It fails closed, so a
            # stale value means user changes are not reaching Redis; no
            # client loses access. Its log names the reason:
            # docs/runbooks/redis-acl.md.
            expr: time() - redis_acl_sync_last_success_timestamp_seconds{job="redis-acl-sync"} > 1800
            for: 1m
            labels:
              severity: warning
            annotations:
              summary: "redis-acl-sync has not succeeded for {{ $value | humanizeDuration }}; Redis ACL users are not being kept in step"
          - alert: RedisAclSyncNeverSucceeded
            expr: absent(redis_acl_sync_last_success_timestamp_seconds{job="redis-acl-sync"})
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "redis-acl-sync has never pushed a success to the pushgateway; check the CronJob in namespace redis (docs/runbooks/redis-acl.md)"
          - alert: HeadscaleReplicasMismatch
            expr: (kube_deployment_status_replicas_available{namespace="headscale"} or on() vector(0)) < 1
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Headscale VPN has no available replicas"
          - alert: AuthentikDown
            expr: (kube_deployment_status_replicas_available{namespace="authentik", deployment="goauthentik-server"} or on() vector(0)) < 1
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "Authentik auth server has no available replicas"
          - alert: PoisonFountainDown
            expr: |
              kube_deployment_spec_replicas{namespace="poison-fountain", deployment="poison-fountain"} > 0
              and (kube_deployment_status_replicas_available{namespace="poison-fountain", deployment="poison-fountain"} or on() vector(0)) < 1
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Poison Fountain is down - AI bot blocking degraded to fail-open"
          - alert: PgBouncerDown
            expr: (kube_deployment_status_replicas_available{namespace="authentik", deployment="pgbouncer"} or on() vector(0)) < 1
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "PgBouncer down — Authentik cannot reach PostgreSQL"
          - alert: CNPGOperatorDown
            expr: (kube_deployment_status_replicas_available{namespace="cnpg-system", deployment="cnpg-cloudnative-pg"} or on() vector(0)) < 1
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "CNPG operator down — PostgreSQL failover/management degraded"
          # A CNPG replica whose WAL receiver is down stops receiving changes, but
          # CNPG still counts it ready ("healthy, 3/3"). pg-cluster-v18-1 sat like
          # that from ~2026-11-02 to 11-03, stuck on an old timeline asking for a
          # WAL segment the primary had already removed, and nothing fired. Fix:
          # rebuild the instance (delete its PVC and pod; CNPG re-clones it).
          - alert: CNPGReplicaWalReceiverDown
            expr: cnpg_pg_replication_is_wal_receiver_up{cnpg_role="replica"} == 0
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "CNPG replica {{ $labels.pod }} is not receiving WAL from the primary: its data is going stale while CNPG still reports it ready. Rebuild it (delete its PVC and pod)."
          - alert: PGConnectionsHigh
            # Per-cluster connection utilisation. Sums per-database backend
            # counts on each pod, then takes max across pods (primary holds
            # the real workload; replicas only have streaming_replica conns).
            expr: (max by (cnpg_cluster) (sum by (cnpg_cluster, instance) (cnpg_backends_total))) / (max by (cnpg_cluster) (cnpg_pg_settings_setting{name="max_connections"})) > 0.85
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "PostgreSQL {{ $labels.cnpg_cluster }}: connection utilisation {{ $value | humanizePercentage }} — approaching max_connections ceiling"
          - alert: PGConnectionsCritical
            expr: (max by (cnpg_cluster) (sum by (cnpg_cluster, instance) (cnpg_backends_total))) / (max by (cnpg_cluster) (cnpg_pg_settings_setting{name="max_connections"})) > 0.95
            for: 3m
            labels:
              severity: critical
            annotations:
              summary: "PostgreSQL {{ $labels.cnpg_cluster }}: connection utilisation {{ $value | humanizePercentage }} — new client connections will be refused soon. Bump max_connections or reap idle backends."
          - alert: PGNotifyQueueHigh
            # The NOTIFY queue is one 8 GB queue for every database on a CNPG
            # cluster. Apps on the default stack (ADR-0001 realtime contract)
            # relay NOTIFY over SSE; a LISTEN session idling inside an open
            # transaction pins the queue tail, and at 1.0 every NOTIFY on the
            # cluster fails at COMMIT. Series from the pg-custom-queries
            # ConfigMap in stacks/dbaas, primary only.
            expr: max by (cnpg_cluster) (cnpg_pg_notification_queue_usage) > 0.5
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "PostgreSQL {{ $labels.cnpg_cluster }}: NOTIFY queue {{ $value | humanizePercentage }} full. At 100% every NOTIFY on the cluster fails. Find the listener holding it: SELECT pid, datname, usename, application_name, xact_start FROM pg_stat_activity WHERE state LIKE 'idle in transaction%' ORDER BY xact_start;"
          - alert: CloudProvisionerForeignRole
            # Cloud's cloud_provisioner (CREATEROLE) administers a role whose
            # name is not p_*. pg_hba confines only p_* Project roles, so such
            # a role reaches every database that grants CONNECT to PUBLIC
            # (stacks/dbaas cloud_postgres_rules.tf, the audit query). Either
            # the reconciler has a bug or its credential is in someone else's
            # hands. Series from the pg-custom-queries ConfigMap, primary only.
            expr: max by (cnpg_cluster) (cnpg_cloud_provisioner_foreign_roles_count) > 0
            for: 2m
            labels:
              severity: critical
            annotations:
              summary: "PostgreSQL {{ $labels.cnpg_cluster }}: cloud_provisioner administers {{ $value }} role(s) not named p_*, which pg_hba does not confine. List them on the primary: WITH RECURSIVE a AS (SELECT roleid FROM pg_auth_members WHERE member='cloud_provisioner'::regrole AND admin_option UNION SELECT m.roleid FROM pg_auth_members m JOIN a ON a.roleid=m.member WHERE m.admin_option) SELECT rolname FROM a JOIN pg_roles r ON r.oid=a.roleid WHERE rolname !~ '^p_' AND rolname != 'cloud_projects'; then rotate pg-cloud-provisioner in Vault and drop them."
          - alert: CloudProjectRoleUnlimited
            # A LOGIN role that Cloud's cloud_provisioner administers has no
            # CONNECTION LIMIT or one above 20, the largest Size's. Cloud never
            # renders one (MAX_ROLE_CONNECTIONS in the cloud repo), so either
            # the reconciler has a bug or its credential is in someone else's
            # hands, and the role can use up the cluster's connection slots
            # (stacks/dbaas cloud_postgres_rules.tf, the role-limits audit).
            expr: max by (cnpg_cluster) (cnpg_cloud_provisioner_role_limits_unlimited) > 0
            for: 2m
            labels:
              severity: critical
            annotations:
              summary: "PostgreSQL {{ $labels.cnpg_cluster }}: {{ $value }} Cloud role(s) with CONNECTION LIMIT -1 or above 20. List them on the primary: WITH RECURSIVE a AS (SELECT roleid FROM pg_auth_members WHERE member='cloud_provisioner'::regrole AND admin_option UNION SELECT m.roleid FROM pg_auth_members m JOIN a ON a.roleid=m.member WHERE m.admin_option) SELECT rolname, rolconnlimit FROM a JOIN pg_roles r ON r.oid=a.roleid WHERE rolcanlogin AND (rolconnlimit < 0 OR rolconnlimit > 20); set a limit (ALTER ROLE ... CONNECTION LIMIT 4) and rotate pg-cloud-provisioner in Vault if Cloud did not make it."
          - alert: CloudProjectConnectionsOverCeiling
            # The CONNECTION LIMITs of Cloud's roles add up to more than the
            # Cloud-wide ceiling of 68 (POSTGRES_CONNECTION_CEILING in the
            # cloud repo; change both together). Postgres cannot enforce a sum,
            # so the reconciler does and this checks it.
            expr: max by (cnpg_cluster) (cnpg_cloud_provisioner_role_limits_connlimit_sum) > 68
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "PostgreSQL {{ $labels.cnpg_cluster }}: Cloud's roles may hold {{ $value }} connections, above the ceiling of 68. Either the reconciler let a Plan through it should have refused, or its provisioner credential is in someone else's hands. List them: SELECT rolname, rolconnlimit FROM pg_roles WHERE rolname ~ '^p_' ORDER BY rolconnlimit DESC;"
      - name: Cluster
        rules:
          - alert: NodeDown
            # The kubernetes-nodes job reaches each kubelet THROUGH the
            # apiserver (/api/v1/nodes/<node>/proxy/metrics), so on its own it
            # reads an apiserver restart as every node going down at once, and
            # whichever node stays failed past 3m pages. On 2026-09-26 at 15:58
            # etcd stalled on the shared HDD, the apiserver was killed by its
            # liveness probe, and k8s-node4 paged as down while it stayed Ready
            # and its node-exporter answered throughout.
            #
            # So a node counts as down only while its node-exporter, which is
            # scraped directly at the node IP, is not answering either.
            # `unless ... == 1` rather than `and ... == 0` on purpose: a dead
            # node's node-exporter endpoint goes NotReady and the target drops
            # out of discovery entirely, and a missing series must still let
            # NodeDown fire. A dead kubelet on a live VM is NodeNotReady's job;
            # the apiserver restart itself is ControlPlaneStaticPodRestarted's.
            # Backtest over the 30 days to 2026-09-26: 38 episodes before, 11
            # after, and every dropped one had the node's node-exporter up.
            #
            # Opportunistic workers are offline by design and are left out by
            # the node label the kubernetes-nodes job copies onto its targets
            # (labelmap of __meta_kubernetes_node_label_*), so this does not
            # depend on kube-state-metrics.
            expr: |
              (up{job="kubernetes-nodes", node_role_viktorbarzin_me_opportunistic!="true"} or on() vector(0)) == 0
              unless on(instance)
              label_replace(max by (node) (up{job="kubernetes-service-endpoints", service="prometheus-prometheus-node-exporter"}), "instance", "$1", "node", "(.+)") == 1
            for: 3m
            labels:
              severity: critical
            annotations:
              summary: "Node down: {{ $labels.instance }}"
          - alert: DockerRegistryDown
            expr: (registry_process_start_time_seconds or on() vector(0)) == 0
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Docker registry down for 10m"
          - alert: RegistryLowCacheHitRate
            expr: (sum by (job) (rate(registry_registry_storage_cache_total{type="Hit"}[15m]))) / (sum by (job) (rate(registry_registry_storage_cache_total{type="Request"}[15m]))) * 100 < 25
            for: 12h
            labels:
              severity: info
            annotations:
              summary: "Registry cache hit rate: {{ $value | printf \"%.0f\" }}% (threshold: 25%)"
          - alert: RegistryManifestIntegrityFailure
            expr: registry_manifest_integrity_failures > 0
            for: 30m
            labels:
              severity: critical
            annotations:
              summary: "{{ $labels.instance }}: {{ $value }} broken manifest reference(s) — orphan index or missing blob"
              description: "The forgejo-integrity-probe CronJob found {{ $value }} manifest/blob references that return non-200 on {{ $labels.instance }}. Rebuild the affected image per docs/runbooks/forgejo-registry-rebuild-image.md. (registry.viktorbarzin.me retired Phase 4 of forgejo-registry-consolidation 2026-05-07 — only forgejo.viktorbarzin.me remains.)"
          - alert: RegistryIntegrityProbeStale
            expr: time() - registry_manifest_integrity_last_run_timestamp > 3600
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.instance }} integrity probe has not reported in >1h — CronJob may be broken"
          - alert: RegistryCatalogInaccessible
            expr: registry_manifest_integrity_catalog_accessible == 0
            for: 15m
            labels:
              severity: critical
            annotations:
              summary: "{{ $labels.instance }} probe cannot fetch /v2/_catalog — auth failure or registry down"
          - alert: NodeHighCPUUsage
            expr: pve_cpu_usage_ratio * 100 > 60
            for: 6h
            labels:
              severity: info
            annotations:
              summary: "CPU usage on {{ $labels.node }}: {{ $value | printf \"%.0f\" }}% (threshold: 60%)"
          # - name: PodStuckNotReady
          #   rules:
          #   - alert: PodStuckNotReady
          #     expr: kube_pod_status_ready{condition="true"} == 0
          #     for: 5m
          #     labels:
          #       severity: page
          #     annotations:
          #       summary: Pod stuck not ready.
          - alert: DeploymentReplicasMismatch
            # Sablier-enrolled deployments excluded (ADR-0022): their wake
            # transients would double-fire alongside SablierWakeFailed, which
            # is the single deep signal for that fleet (fires at 5m, not 30m).
            expr: |
              (
                kube_deployment_spec_replicas
                - on(namespace, deployment) kube_deployment_status_replicas_available
              ) > 0
              unless on(namespace, deployment) (kube_deployment_labels{label_sablier_enable="true"} == 1)
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.namespace }}/{{ $labels.deployment }}: {{ $value | printf \"%.0f\" }} replica(s) unavailable"
          - alert: StatefulSetReplicasMismatch
            expr: |
              (
                kube_statefulset_replicas
                - on(namespace, statefulset) kube_statefulset_status_replicas_ready
              ) > 0
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.namespace }}/{{ $labels.statefulset }}: {{ $value | printf \"%.0f\" }} replica(s) unavailable"
          - alert: DaemonSetMissingPods
            # Pods on an offline Opportunistic worker are not counted as missing
            # (record opportunistic_node:daemonset_pods_not_ready:count).
            expr: |
              (
                kube_daemonset_status_desired_number_scheduled
                - on(namespace, daemonset) kube_daemonset_status_number_ready
                - on(namespace, daemonset) (
                    opportunistic_node:daemonset_pods_not_ready:count
                    or on(namespace, daemonset) (kube_daemonset_status_desired_number_scheduled * 0)
                  )
              ) > 0
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.namespace }}/{{ $labels.daemonset }}: {{ $value | printf \"%.0f\" }} pod(s) missing"
          - alert: NodeExporterDown
            expr: up{job="prometheus-prometheus-node-exporter"} == 0
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "Node exporter down: {{ $labels.instance }}"
          # Scope: every node-exporter target except the devvm (job="devvm").
          # The devvm has its own calibrated IO rules: DevvmIOStalled and
          # DevvmUserIOStarved, gated on a starved bystander. Its disk sitting
          # saturated is normal (see DevvmIOStalled), and devvm-io-guard's io.max
          # clamp makes tasks wait in blk-throttle. That wait counts as iowait
          # while the device itself is quiet (12-14 CPUs in iowait at 29-100
          # reads/s, 14 ms await, 2026-12-12). Over the 30 days to 2026-12-12
          # devvm iowait was over 30% in 74 five-minute samples. Only 11 of them
          # coincided with a Devvm IO alert, and devvm was this rule's largest
          # source (130 of 219 firing samples). The shared sdc spindle and etcd
          # are watched by the HDD* and Etcd* rules.
          - alert: NodeHighIOWait
            expr: avg by (instance) (rate(node_cpu_seconds_total{mode="iowait", job!="devvm"}[5m])) * 100 > 30
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "IOWait on {{ $labels.instance }}: {{ $value | printf \"%.0f\" }}% (threshold: 30%)"
          - alert: NoNodeLoadData
            expr: absent(node_load1)
            for: 10m
            labels:
              severity: info
            annotations:
              summary: "No node load data for 10m - check Prometheus scraping"
      - name: "Node Runtime Health"
        rules:
          - alert: KubeletImagePullErrors
            expr: sum by (node) (rate(kubelet_runtime_operations_errors_total{operation_type=~"pull_image|PullImage"}[10m])) > 0.1
            for: 10m
            labels:
              severity: critical
            annotations:
              summary: "Image pull errors on {{ $labels.node }}: {{ $value | printf \"%.2f\" }}/s — containerd may be broken"
          - alert: KubeletPLEGUnhealthy
            expr: (time() - kubelet_pleg_last_seen_seconds) > 180
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "PLEG on {{ $labels.instance }} not seen for {{ $value | printf \"%.0f\" }}s — kubelet lifecycle management broken"
          - alert: PodsStuckContainerCreating
            expr: count by (node) (kube_pod_container_status_waiting_reason{reason="ContainerCreating"} == 1) > 3
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "{{ $value | printf \"%.0f\" }} pods stuck in ContainerCreating on {{ $labels.node }}"
          # etcd request latency as SEEN BY THE APISERVER (client-side). Compensating
          # control for the accepted decision to keep etcd on the shared HDD (code-oflt /
          # 2026-07-19): a reboot IO storm makes etcd fsync stall, which shows up here as
          # elevated apiserver->etcd latency and flaps the control plane. Watch-only — no
          # etcd change; the metric is now kept in the kubernetes-apiservers scrape whitelist.
          # Threshold is conservative; recalibrate once baseline data has accumulated.
          - alert: EtcdRequestLatencyHigh
            expr: (sum(rate(etcd_request_duration_seconds_sum{job="kubernetes-apiservers"}[5m])) / sum(rate(etcd_request_duration_seconds_count{job="kubernetes-apiservers"}[5m]))) > 0.5
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "apiserver->etcd avg request latency {{ $value | printf \"%.2f\" }}s (>0.5s for 10m) — etcd likely slow on the shared HDD; control-plane recovery at risk on reboot"
          # Static-pod restart rate, the second compensating control for keeping
          # etcd on the shared HDD (code-oflt, risk-accepted 2026-09-03). The
          # 2026-06-12 flap crashlooped the control plane for ~2h on etcd
          # lease-renewal timeouts and nothing alerted; EtcdRequestLatencyHigh
          # above watches the latency, these two watch the consequence.
          #
          # TWO rules, because the four containers have baselines two orders of
          # magnitude apart. Measured over the 30 days to 2026-09-03:
          #   etcd                     1 restart
          #   kube-apiserver           5
          #   kube-controller-manager  120
          #   kube-scheduler          ~121
          # A single ">= 1 restart" rule over all four would post roughly 8
          # times a day about the chronic leader-election churn; a single
          # ">= 3 in 15m" rule would leave etcd unwatched, since etcd restarting
          # even once is the event worth hearing about.
          #
          # The open question these left ("~4 kube-controller-manager restarts
          # a day is high, is it etcd fsync on the spindle?") is now measurable:
          # the etcd scrape job above landed 2026-09-03 and the two rules below
          # watch the disk directly.
          - alert: ControlPlaneStaticPodRestarted
            # etcd and the apiserver. Rare enough that one restart is news:
            # over 30 days, 1 and 5 respectively, in 3 distinct episodes.
            expr: increase(kube_pod_container_status_restarts_total{namespace="kube-system",pod=~"etcd.*|kube-apiserver.*"}[15m]) >= 1
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.container }} on {{ $labels.pod }} restarted {{ $value | printf \"%.0f\" }}x in 15m"
              description: "A control-plane static pod restarted. On this cluster that is usually etcd being slow on the shared HDD and taking the lease with it. Check EtcdRequestLatencyHigh alongside this, then: homelab k8s status kube-system, and kubectl -n kube-system logs {{ $labels.pod }} --previous. If this is a burst rather than a single restart, ControlPlaneLeaderFlapping fires too."
          - alert: ControlPlaneLeaderFlapping
            # The scheduler and controller-manager restart on every lost leader
            # lease, so they drip continuously: 21 and 20 separate hours in the
            # 7 days to 2026-09-03 had at least one. The threshold is set above
            # that drip and below a crashloop. Over 30 days the busiest 15m
            # window held 5, and ">= 3 in 15m" was true in 26 five-minute
            # samples, which is roughly 4 episodes — about one a week.
            expr: increase(kube_pod_container_status_restarts_total{namespace="kube-system",pod=~"kube-scheduler.*|kube-controller-manager.*"}[15m]) >= 3
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.container }} restarted {{ $value | printf \"%.0f\" }}x in 15m — control plane is flapping, not drifting"
              description: "Above the normal leader-election churn on this cluster (~4/day each, which is itself a known symptom of etcd on the shared spindle). A burst this size is the 2026-06-12 shape: etcd fsync stalls, the lease expires, the component restarts, repeat. Check the disk first: homelab metrics query 'rate(node_disk_io_time_seconds_total{device=\"sdc\"}[5m])'. Then kubectl -n kube-system logs {{ $labels.pod }} --previous."
          # etcd's own disk latency, the third compensating control for
          # code-oflt. These are the numbers the other two rules could only
          # infer from consequences.
          #
          # THRESHOLDS ARE SET AGAINST THIS CLUSTER, NOT AGAINST HEALTHY
          # HARDWARE. Read off the live endpoint on 2026-09-03, lifetime
          # histograms (17.5M fsyncs, 7.7M commits):
          #   wal_fsync       p99 between 64ms and 128ms, p99.9 512ms-1.02s
          #   backend_commit  p99 between 128ms and 256ms, p99.9 1.02s-2.05s
          # etcd's own guidance is p99 under 10ms for fsync and under 25ms for
          # commit, so this cluster already sits an order of magnitude past it.
          # That is the accepted cost of keeping etcd on the shared 7200rpm
          # HDD, and alerting at the recommended figures would page constantly
          # about a condition that was decided deliberately.
          #
          # So each threshold sits at roughly this cluster's normal p99.9: the
          # alert means "the 99th percentile has reached what is usually the
          # 99.9th", which is a stall episode rather than the chronic baseline.
          #
          # These are lifetime figures and therefore include past bad periods.
          # Re-base both once a few weeks of scraped data exist and a recent
          # windowed p99 can be computed properly.
          - alert: EtcdWalFsyncSlow
            expr: histogram_quantile(0.99, sum by (instance, le) (rate(etcd_disk_wal_fsync_duration_seconds_bucket[10m]))) > 0.5
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "etcd WAL fsync p99 {{ $value | printf \"%.2f\" }}s on {{ $labels.instance }} (baseline p99 ~0.1s)"
              description: "etcd is waiting on the disk to durably write its log. At this level lease renewals start losing races and the control plane restarts, which is the ControlPlaneLeaderFlapping shape. Check what else is hitting the spindle: homelab metrics query 'rate(node_disk_io_time_seconds_total{device=\"sdc\"}[5m])'. The durable fix is moving etcd off the shared HDD, deliberately deferred in bead code-oflt."
          - alert: EtcdBackendCommitSlow
            expr: histogram_quantile(0.99, sum by (instance, le) (rate(etcd_disk_backend_commit_duration_seconds_bucket[10m]))) > 1.0
            for: 15m
            labels:
              # info, not warning (Viktor, 2026-12-14): it fires in short
              # episodes during the nightly backup chain on the shared HDD,
              # a contention accepted on 2026-10-19. EtcdWalFsyncSlow stays
              # the warning that precedes control-plane flaps. Renovate's
              # calm gate still reads this alert's firing state.
              severity: info
            annotations:
              summary: "etcd backend commit p99 {{ $value | printf \"%.2f\" }}s on {{ $labels.instance }} (baseline p99 ~0.2s)"
              description: "etcd is slow committing its backend boltdb transaction, which stalls every write through the apiserver. Usually arrives alongside EtcdWalFsyncSlow and EtcdRequestLatencyHigh; if it arrives alone, suspect a large defrag or snapshot rather than general IO contention."
          - alert: KubeletRuntimeOperationsLatency
            expr: histogram_quantile(0.99, sum by (instance, operation_type, le) (rate(kubelet_runtime_operations_duration_seconds_bucket[10m]))) > 60
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Kubelet {{ $labels.operation_type }} p99: {{ $value | printf \"%.0f\" }}s on {{ $labels.instance }} (threshold: 30s)"
          - alert: KubeletRunningContainersDrop
            # Relative >50% drop vs. 10m ago, sustained for 5m.
            # Absolute-count threshold removed 2026-05-18: routine drains
            # routinely drop 10-30 containers and tripped the old `< -10`
            # rule; only a >50% drop that persists 5m+ indicates a real
            # node-level fault (kubelet hang, runtime crash, mass eviction).
            expr: |
              (
                (kubelet_running_containers{container_state="running"} - kubelet_running_containers{container_state="running"} offset 10m)
                / kubelet_running_containers{container_state="running"} offset 10m
              ) < -0.5
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "Running containers on {{ $labels.instance }} dropped >50% in 10m ({{ $value | printf \"%.2f\" }} ratio)"
          - alert: CalicoNodeNotReady
            # calico-node on an offline Opportunistic worker is not counted
            # (record opportunistic_node:daemonset_pods_not_ready:count), nor
            # on a node in a planned reboot: cordoned or kubelet up <10 min
            # (record maintenance_node:daemonset_pods_not_ready:count). A
            # calico-node still not Ready 10 min after boot fires 5 min later.
            expr: |
              (
                kube_daemonset_status_desired_number_scheduled{namespace="calico-system", daemonset="calico-node"}
                - on(namespace, daemonset) kube_daemonset_status_number_ready{namespace="calico-system", daemonset="calico-node"}
                - on(namespace, daemonset) (
                    opportunistic_node:daemonset_pods_not_ready:count{namespace="calico-system", daemonset="calico-node"}
                    or on(namespace, daemonset) (kube_daemonset_status_desired_number_scheduled{namespace="calico-system", daemonset="calico-node"} * 0)
                  )
                - on(namespace, daemonset) (
                    maintenance_node:daemonset_pods_not_ready:count{namespace="calico-system", daemonset="calico-node"}
                    or on(namespace, daemonset) (kube_daemonset_status_desired_number_scheduled{namespace="calico-system", daemonset="calico-node"} * 0)
                  )
              ) > 0
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "Calico: {{ $value | printf \"%.0f\" }} calico-node pod(s) not ready — networking degraded"
          # ---- node OS config drift (bead code-yypr) --------------------------
          # playbooks/k8s-node-tuning.yml declares the kubelet, containerd and
          # sysctl settings kubeadm does not carry. Until 2026-09-05 nothing ran
          # it on a schedule and nothing reported when live had diverged, so a
          # `kubeadm upgrade node` erased the whole kubelet tune from all six
          # nodes on 2026-07-26/27 and the first symptom anyone noticed arrived
          # three weeks later as a VPN gateway that would not start.
          #
          # scripts/k8s-node-drift-check now runs hourly on the devvm
          # (k8s-node-drift-check.timer, installed by playbooks/devvm.yml) and
          # pushes these gauges. It reports and does not repair: re-applying is a
          # human running the playbook, because a bad kubelet config combination
          # makes kubelet exit at boot with console-only recovery.
          #
          # These do NOT gate kured. Its alertFilterMatchOnly is true, so only the
          # named alerts in stacks/kured/main.tf block a reboot — which matters
          # here, since the playbook writes files and the node's next reboot is
          # what activates them. A drift alert that stopped reboots would keep
          # itself firing.
          - alert: K8sNodeConfigDrift
            expr: k8s_node_config_drift_nodes{job="k8s-node-drift-check"} > 0
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "{{ $value | printf \"%.0f\" }} k8s node(s) no longer match playbooks/k8s-node-tuning.yml"
              description: "An `ansible-playbook --check --diff` of playbooks/k8s-node-tuning.yml is no longer a no-op. Which tasks differ is in the journal: homelab logs query '{job=\"devvm-journal\", unit=\"k8s-node-drift-check.service\"}' --since 24h. Re-apply with --limit on the affected node."
          - alert: K8sNodeKubeletTuneDrift
            expr: k8s_node_kubelet_tune_drift_nodes{job="k8s-node-drift-check"} > 0
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "{{ $value | printf \"%.0f\" }} k8s node(s) are running a kubelet whose live config is missing part of the declared tune"
              description: "Read from each kubelet's own /configz, not the file on disk, so this is what the kubelet actually loaded. A node reads drifted between an apply and its next reboot, which is expected; a node that has rebooted since the last apply and still reads drifted has genuinely lost the tune. Check with scripts/check-node-kubelet-tune."
          - alert: K8sNodeDriftCheckStale
            expr: (time() - k8s_node_config_drift_last_run_timestamp{job="k8s-node-drift-check"}) > 21600
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "k8s node drift check last ran {{ $value | humanizeDuration }} ago (timer is hourly, threshold 6h)"
              description: "A drift check that stops running is the same silent failure it exists to catch. Check: systemctl status k8s-node-drift-check.timer on the devvm."
          - alert: K8sNodeDriftCheckNeverRun
            expr: absent(k8s_node_config_drift_last_run_timestamp{job="k8s-node-drift-check"})
            for: 6h
            labels:
              severity: warning
            annotations:
              summary: "k8s node drift check has never pushed metrics to Pushgateway"
          # The check runs hourly and the gauge holds its last result for an
          # hour, so `for: 30m` fired on every single failed run. One failed run
          # is nearly always a control-plane blip, not a broken check: over the
          # 26 weeks to 2026-12-11 there were 23 failed episodes, 20 of them one
          # run that the next run cleared (e.g. 2026-12-11 00:05, apiserver
          # refusing connections after an etcd stall restarted it). 90m needs two
          # consecutive failed runs, which the 3 real multi-run episodes had.
          - alert: K8sNodeDriftCheckFailing
            expr: k8s_node_config_drift_status{job="k8s-node-drift-check"} == 2
            for: 90m
            labels:
              severity: warning
            annotations:
              summary: "k8s node drift check could not complete — a node was unreachable or a check task failed"
      # Upgrade Gates: any firing alert here halts kured rolling reboots via
      # --prometheus-url + alertFilterRegexp ignore-list (see stacks/kured/main.tf).
      # These are silent-failure detectors and cluster-health velocity signals
      # that catch cascade-style failures (March 2026 26h outage class).
      - name: "Upgrade Gates"
        rules:
          # The control plane is one VM, so a planned kured reboot of k8s-master
          # takes the apiserver down for 3-5 min. Over 26 weeks to 2026-12-12 there
          # were 27 hours with up == 0; 9 of them were master reboots that kured
          # (or a manual drain) had cordoned first, e.g. 2026-12-12 02:29 cordon,
          # 02:36-02:40 down. Those are held off while k8s-master is cordoned and
          # the cordon is under 30 min old. kube-state-metrics goes stale while the
          # apiserver is down (gap 02:38-02:41 that night), hence max_over_time
          # [10m]: a master that does not come back fires once the cordon series
          # has been gone 10 min, and a cordon older than 30 min stops holding it.
          # Backtest: every unplanned episode (2026-06-16 crashloop, 09-06,
          # 11-22, 12-06, 12-11, ...) still counts minute for minute; every
          # cordoned-reboot minute is dropped.
          - alert: KubeAPIServerDown
            expr: |
              up{job="kubernetes-apiservers"} == 0
                unless on() (
                  max(max_over_time(kube_node_spec_unschedulable{node="k8s-master"}[10m])) == 1
                  and on() min(min_over_time(kube_node_spec_unschedulable{node="k8s-master"}[30m])) == 0
                )
            for: 2m
            labels:
              severity: critical
            annotations:
              summary: "Kubernetes apiserver {{ $labels.instance }} is down — control plane degraded, blocks kured"
          - alert: KubeStateMetricsDown
            expr: absent(kube_node_info)
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "kube-state-metrics not responding — many alerts are SILENT until this is fixed"
          - alert: PrometheusRuleEvaluationFailing
            expr: increase(prometheus_rule_evaluation_failures_total[10m]) > 0
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "Prometheus rule evaluation failing — alerting itself is degraded ({{ $value | printf \"%.0f\" }} failures in 10m)"
          - alert: PVCStuckPending
            expr: kube_persistentvolumeclaim_status_phase{phase="Pending"} == 1
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "PVC {{ $labels.namespace }}/{{ $labels.persistentvolumeclaim }} stuck Pending for 10m+"
          # RecentNodeReboot — kubelet just restarted, give the node some time
          # to settle before any other reboot-driving thing (kured, K8s
          # version-upgrade chain) acts. Threshold tightened from 86400 →
          # 3600 on 2026-05-17 — post-reboot workloads (calico-node,
          # kube-proxy, CSI sidecars, GPU drivers) typically reconverge
          # within minutes; 1h is comfortable margin. The 24h-between-
          # cluster-reboots protection lives separately in
          # `kured-sentinel-gate` Check 4 (reads node Ready
          # lastTransitionTime, independent of this alert).
          # Opportunistic workers start every time they come online, by design,
          # so they are left out by the label the kubernetes-nodes job copies.
          - alert: RecentNodeReboot
            expr: (time() - process_start_time_seconds{job="kubernetes-nodes", node_role_viktorbarzin_me_opportunistic!="true"}) < 3600
            for: 0m
            labels:
              severity: info
            annotations:
              summary: "Node {{ $labels.node }} kubelet started {{ $value | humanizeDuration }} ago — 1h settle window halts further reboots"
          # NodeMaintenanceInProgress — a node is cordoned (kured drain-reboot
          # or manual maintenance). Exists primarily as the INHIBITION SOURCE
          # that mutes the planned-reboot alert blast (see inhibit_rules in
          # the alertmanager config above); info severity → the one Slack
          # line that marks the window. Side effect (intended): kured's alert
          # gate reads Prometheus, so a cordoned node also pauses further
          # kured reboots until the cordon lifts.
          - alert: NodeMaintenanceInProgress
            expr: kube_node_spec_unschedulable == 1
            for: 1m
            labels:
              severity: info
            annotations:
              summary: "Node {{ $labels.node }} cordoned — maintenance window; reboot-blast alerts are inhibited until uncordon"
          # Guard for the inhibition above: a FORGOTTEN cordon would otherwise
          # keep muting notifications indefinitely. Deliberately absent from
          # the inhibited target list.
          - alert: NodeCordonedTooLong
            expr: kube_node_spec_unschedulable == 1
            for: 2h
            labels:
              severity: warning
            annotations:
              summary: "Node {{ $labels.node }} cordoned for 2h+ — finish the maintenance or uncordon (alert inhibition is active while it stays cordoned)"
          # PodStuckPending — scheduled onto a node but not starting for 20m+:
          # volume-attach wedges (MountVolume ... device not found — the
          # 2026-07-12 n8n / wedged-QMP-hotplug class, memory #9580), stuck
          # image pulls, init-container deadlocks. Excludes pods the scheduler
          # can't place (PodUnschedulable owns those). First move:
          # `kubectl describe pod` events; wedged-hotplug recipe: cordon the
          # node → delete the pod (reschedules elsewhere) → uncordon; the VM
          # needs a reboot to clear the wedge (cluster-health check 47 now
          # detects it directly).
          # keep_firing_for: folds a pod that flips Pending -> Running -> Pending
          # into one alert (3 fire/resolve pairs in 7 days, measured 2026-08-10).
          - alert: PodStuckPending
            # The third clause leaves out pods bound to an Opportunistic worker:
            # DaemonSet pods stay Pending on it while it is offline by design.
            # The last clause gives the osm-routing graph builds (osrm-refresh,
            # otp-refresh, stacks/osm_routing) 2h from Job start. They run
            # download, filter and build as init containers, so the pod is
            # Pending for the whole run, and the download sleeps 10 min between
            # retries (up to 6) because Geofabrik blocks fast re-downloaders.
            # Measured: a clean run takes 9-11 min; otp-refresh-29952180
            # (2026-12-13) was Pending 40 min, 9 min unschedulable plus one
            # Geofabrik retry, and fired this alert while healthy. Past 2h the
            # pod is wedged and the alert fires as before. JobRunningTooLong
            # excludes osm-routing for the same reason. The pod-to-Job join goes
            # through the pod name because kube_pod_owner is dropped at scrape.
            #
            # The unscheduled exclusion read kube_pod_status_conditions from the
            # rule's creation until 2026-12-14. kube-state-metrics (v2.21) has
            # no such metric, so the clause matched nothing and this alert
            # fired for pods the scheduler could not place: on 2026-12-14
            # bambuddy, listenarr and claude-agent-service (tier-4-aux) waited
            # ~22 min for memory during a kured drain of k8s-node4 and fired
            # it. KSM's metric is kube_pod_status_unschedulable (1 while the
            # PodScheduled condition is False with reason Unschedulable).
            expr: |
              kube_pod_status_phase{phase="Pending"} == 1
                unless on(namespace, pod) kube_pod_status_unschedulable == 1
                unless on(namespace, pod) (kube_pod_info and on(node) kube_node_labels{label_node_role_viktorbarzin_me_opportunistic="true"})
                unless on(namespace, pod) (
                  label_replace(kube_pod_status_phase{phase="Pending", namespace="osm-routing", pod=~"(osrm|otp)-refresh-.+"}, "job_name", "$1", "pod", "(.+)-[a-z0-9]+")
                  and on(namespace, job_name) (time() - kube_job_status_start_time{namespace="osm-routing"}) < 7200
                )
            for: 20m
            keep_firing_for: 30m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.namespace }}/{{ $labels.pod }} Pending 20m+ though scheduled — check describe events (FailedMount / image pull / init)"
          - alert: MysqlStandaloneDown
            # Single-replica StatefulSet: brief drain re-scheduling routinely
            # takes 1-3 min during k8s upgrades. 3m suppresses those blips;
            # real outages persist longer. Raised from 2m on 2026-05-18.
            # Watches the ACTIVE MySQL, mysql-v26 (MySQL 26.7) since the
            # 2026-10-15 cutover; mysql-standalone is now the read-only
            # rollback copy. The alert name is kept so inhibit rules and
            # runbooks that name it keep working.
            expr: kube_statefulset_status_replicas_ready{namespace="dbaas", statefulset="mysql-v26"} < 1
            for: 3m
            labels:
              severity: critical
            annotations:
              summary: "mysql-v26 (the active MySQL) has 0 ready replicas — DB-dependent apps will fail"
          - alert: MySQLNotServing
            # mysqld_exporter (stacks/dbaas, added 2026-10-10) cannot run its
            # queries while the pod still reports ready: a hung mysqld, a full
            # connection table, or broken auth. The `unless` leaves the
            # pod-down case to MysqlStandaloneDown so one outage pages once.
            # If the exporter pod itself is gone, ScrapeTargetDown covers it.
            expr: |
              mysql_up{namespace="dbaas"} == 0
              unless on() (kube_statefulset_status_replicas_ready{namespace="dbaas", statefulset="mysql-v26"} < 1)
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "MySQL (mysql-v26) is running but not answering queries for 5m — check mysqld logs and connection count; DB-dependent apps will fail"
          - alert: ClusterPodReadyRatioDropped
            expr: |
              (
                sum(kube_pod_status_ready{condition="true"})
                / sum(kube_pod_status_phase{phase="Running"})
              ) < 0.9
              and on() (time() - process_start_time_seconds{job="prometheus"}) > 900
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Cluster pod-ready ratio is {{ $value | printf \"%.1f\" }} (threshold: 0.9) — possible cascade"
          - alert: NodeMemoryPressure
            expr: kube_node_status_condition{condition="MemoryPressure",status="true"} == 1
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Node {{ $labels.node }} reports MemoryPressure=true — kubelet may evict pods"
          - alert: NodeDiskPressure
            expr: kube_node_status_condition{condition="DiskPressure",status="true"} == 1
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Node {{ $labels.node }} reports DiskPressure=true — image GC may not keep up"
          - alert: KubeQuotaAlmostFull
            expr: |
              kube_resourcequota{type="used"}
              / on(namespace, resource, resourcequota) kube_resourcequota{type="hard"} > 0.95
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "ResourceQuota {{ $labels.namespace }}/{{ $labels.resourcequota }} {{ $labels.resource }} at {{ $value | printf \"%.1f\" }} — workloads may fail to reschedule"
          # ── Upgrade Gates (k8s-version-upgrade pipeline) ────────────────────
          # Self-heal design (2026-07-25): a leaked k8s_upgrade_in_flight latch is
          # cleared by the detection-CronJob reconcile AND guarded here so it can't
          # false-fire; full write-up in docs/runbooks/k8s-version-upgrade.md
          # ("Leaked-latch self-heal") + docs/architecture/automated-upgrades.md.
          # K8sVersionSkew: >1 distinct kubelet version across the fleet = a half-done
          # kubeadm rollout (e.g. master at 1.35.7 but workers still on 1.35.6 after the
          # chain was interrupted mid-flight — the exact resting state a leaked-latch
          # incident leaves behind).
          # REBUILT 2026-07-25: the old expr keyed on kubernetes_build_info{job=~
          # "kubernetes-nodes|kubernetes-apiservers"}, which is NOT scraped anywhere —
          # it returned no data, so this alert could never fire and the half-done state
          # had no working detector (RC5). Rebuilt on kube_node_info.kubelet_version,
          # which IS kept in the kubernetes-service-endpoints keep-regex above.
          # The `unless on() (<chain job>.active > 0)` clause restricts firing to AT REST:
          # a healthy in-progress upgrade (a phase Job Active) is suppressed, so this adds
          # no new weekly noise. Keyed on active>0 (NOT mere series existence), so a
          # lingering COMPLETED/terminal chain Job — active=0, series still present for its
          # 7d TTL — does NOT mask a real at-rest skew. Fails OPEN: if the job metric is
          # ever pruned, active>0 is empty and the alert still fires. It is
          # Pushgateway-independent, so it is the durable ground-truth backstop for a
          # leaked in_flight latch at rest.
          # NOTE: while firing (a genuine at-rest skew), this warning also PAUSES kured
          # (kured blocks node reboots on ANY firing alert) — intended: don't reboot
          # nodes mid-broken-upgrade. It self-clears when the chain converges every node
          # to target, at which point kured resumes.
          # Opportunistic workers are left out: they are upgraded by re-running
          # playbooks/physical-node.yml, not by the chain, so they lag by design.
          - alert: K8sVersionSkew
            expr: count(count by (kubelet_version) (kube_node_info unless on(node) kube_node_labels{label_node_role_viktorbarzin_me_opportunistic="true"})) > 1 unless on() (kube_job_status_active{namespace="k8s-upgrade", job_name=~"k8s-upgrade-(preflight|master|worker|postflight)-.*"} > 0)
            for: 15m
            labels:
              severity: warning
              subsystem: k8s-upgrade
            annotations:
              summary: "Kubelet version skew at rest — a half-done k8s upgrade (no chain Job running). Inspect: kubectl get nodes -o custom-columns=NODE:.metadata.name,VERSION:.status.nodeInfo.kubeletVersion"
          # EtcdPreUpgradeSnapshotMissing: the k8s-version-upgrade agent pushes
          # `k8s_upgrade_in_flight=1` + `k8s_upgrade_snapshot_taken=0` at Stage 0,
          # then sets snapshot_taken=1 in Stage 2 after etcdctl confirms the
          # snapshot file size. Anywhere in_flight=1 with snapshot_taken=0
          # lasting >10m means the agent skipped or failed Stage 2 — a critical
          # safety hole (no recovery point if master upgrade hangs).
          - alert: EtcdPreUpgradeSnapshotMissing
            expr: k8s_upgrade_in_flight == 1 and k8s_upgrade_snapshot_taken == 0
            for: 10m
            labels:
              severity: critical
            annotations:
              summary: "K8s upgrade is in flight but no etcd snapshot was recorded — pipeline pre-flight failed silently"
          # K8sUpgradeStalled: the Job-chain pushes `k8s_upgrade_started_timestamp` in
          # preflight and resets `k8s_upgrade_in_flight=0` in postflight, N Job-hops
          # away. HARDENED 2026-07-25: the old expr keyed on the in_flight latch ALONE,
          # so ANY interruption between preflight and postflight (killswitch, set -e
          # abort, hung drain, SIGKILL on a node reboot, spawn_next failure, or a manual
          # off-schedule partial run) left the never-expiring Pushgateway latch at 1 and
          # fired this critical FOREVER — a false positive that also blocked kured
          # (RC1/RC2/RC4). The `and on() (sum(kube_job_status_active{…}) > 0)` clause now
          # requires a chain Job to ACTUALLY be running, so a bare stale latch can no
          # longer fire it; the detection-CronJob reconcile (stacks/k8s-version-upgrade
          # main.tf) clears a leaked latch within 12h. Threshold raised 90m→4h so a
          # genuinely-slow-but-healthy run (5 workers + soaks, etcd on shared HDD) does
          # not false-page + block kured. EtcdPreUpgradeSnapshotMissing is deliberately
          # NOT guarded the same way (its snapshot runs while the master Job is Active —
          # a guard would only mask a real failure).
          - alert: K8sUpgradeStalled
            expr: k8s_upgrade_in_flight == 1 and (time() - k8s_upgrade_started_timestamp) > 14400 and on() (sum(kube_job_status_active{namespace="k8s-upgrade", job_name=~"k8s-upgrade-(preflight|master|worker|postflight)-.*"}) > 0)
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "K8s upgrade chain Job running >4h — genuinely stuck. Check: kubectl -n k8s-upgrade get jobs"
          # K8sUpgradeChainJobFailed: catches a TERMINALLY-failed phase Job even
          # when it aborts BEFORE pushing k8s_upgrade_in_flight=1 (the preflight
          # gates — nodes-ready, halt-on-alert, settle-window, kubeadm-plan — all
          # exit pre-metric). K8sUpgradeStalled and EtcdPreUpgradeSnapshotMissing
          # both need in_flight=1, and upgrade_state.sh was metric-blind too, so a
          # failed preflight was invisible: exactly how a transient critical alert
          # wedged 1.34.9 for 5 days (2026-06-12). Scoped to the terminal
          # job-condition reasons (BackoffLimitExceeded/DeadlineExceeded), NOT a
          # bare failed-pod count, so a phase whose 1st pod failed but whose retry
          # SUCCEEDED does not fire — important because every firing alert also
          # halts kured (OS-reboot pipeline), and a bare-count false-positive would
          # block all node reboots for the Job's 7d TTL. With the retry-on-failure
          # idempotency guard the next detection cycle deletes + re-spawns the
          # Failed Job (clearing this within ~24h); a sustained firing means it
          # re-failed — investigate the root cause.
          # Scoped to the four chain PHASE jobs (preflight|master|worker|
          # postflight) — NOT a bare `k8s-upgrade-.*`, which would also match
          # helper jobs in the namespace like k8s-upgrade-nightly-report-* and
          # false-fire if one of those failed.
          # (2026-06-28) The old `unless on() (k8s_upgrade_blocked == 1)` clause
          # is GONE: compat-gate refusals no longer Fail the preflight Job. The
          # preflight now records the verdict via a gauge (k8s_upgrade_blocked or
          # k8s_upgrade_held) and exits 0 — the Job Completes, the chain just
          # doesn't advance (HALT_CHAIN) — so a terminally-Failed chain Job again
          # means a genuine wedge / crash / halt-on-alert, with nothing to
          # exclude. (Previously block() exit 1'd, Failing the Job, and this alert
          # had to exclude blocked==1 to avoid double-firing with K8sUpgradeBlocked.)
          - alert: K8sUpgradeChainJobFailed
            expr: kube_job_status_failed{namespace="k8s-upgrade", job_name=~"k8s-upgrade-(preflight|master|worker|postflight)-.*", reason=~"BackoffLimitExceeded|DeadlineExceeded"} > 0
            for: 15m
            labels:
              severity: warning
              subsystem: k8s-upgrade
            annotations:
              summary: "K8s upgrade chain Job {{ $labels.job_name }} terminally failed ({{ $labels.reason }}) — pipeline wedged. kubectl -n k8s-upgrade get jobs ; kubectl -n k8s-upgrade describe job {{ $labels.job_name }}"
          # K8sUpgradeBlocked: the chain pushes `k8s_upgrade_blocked=1` when the
          # preflight compat gate refuses the target with an ACTIONABLE blocker —
          # a newer version of the lagging addon EXISTS in addon-compat.json and
          # upgrading it would clear the block (or an in-use deprecated API must be
          # migrated / a node's containerd bumped). Designed "halt + alert", NOT a
          # crash: the preflight Job Completes cleanly (exit 0) and the chain just
          # doesn't advance. Specific reasons + remediation are in the morning
          # k8s-upgrade nightly report (it re-runs compat-gate). Same bare-metric
          # pushgateway selector as K8sUpgradeStalled (job "k8s-version-upgrade").
          # To clear: do the named upgrade/migration; the next nightly run proceeds.
          #
          # DELIBERATELY no companion alert for `k8s_upgrade_held=1` — the gate's
          # WAITING-on-upstream / PINNED verdict. Those can't be actioned now (no
          # released addon version supports the target yet, or the addon is pinned
          # e.g. gpu-operator), so a nightly alert would cry wolf. The held state
          # is surfaced only in the nightly report's ⏸️ line. (2026-06-28)
          - alert: K8sUpgradeBlocked
            expr: k8s_upgrade_blocked == 1
            for: 10m
            labels:
              severity: warning
              subsystem: k8s-upgrade
            annotations:
              summary: "K8s auto-upgrade blocked by an ACTIONABLE compat-gate refusal — a lagging addon/API/containerd can be upgraded to clear it. Reasons + remediation are in the morning k8s-upgrade nightly report."
              description: "An automated Kubernetes upgrade was REFUSED (not crashed) by the preflight compat gate with an ACTIONABLE blocker — a newer version of the lagging addon exists and upgrading it would clear the block (or an in-use deprecated API must be migrated, or a node's containerd bumped). The preflight Job Completes cleanly; the chain just halts. Specific reasons + remediation are in the morning k8s-upgrade nightly report. To clear: do the named upgrade/migration, then the next nightly run proceeds automatically. NB the gate's WAITING-on-upstream / PINNED verdict (k8s_upgrade_held=1) deliberately does NOT alert — nothing to action until upstream ships support or the pin is lifted; see the nightly report's HELD line."
      - name: "Renovate"
        rules:
          # stacks/renovate pushes renovate_last_success_timestamp_seconds to
          # Pushgateway after every run that exits 0 (job="renovate",
          # instance="infra"; hand-started test runs use another instance).
          # Quiet while the CronJob is suspended (the kill switch), and for 13h
          # after it is unsuspended, so a resume gets one full window to
          # produce a success before this fires (2026-10-19; it fired right
          # after every unsuspend before). max_over_time rather than changes()
          # because a kube-state-metrics restart starts a new series, which
          # changes() would not see as a transition. Needs
          # kube_cronjob_spec_suspend in the KSM keep regex above.
          # Window 13h since the CronJob moved from every 10 minutes to every
          # 6 hours (2026-10-15): it tolerates one skipped run (etcd slow or a
          # Woodpecker pipeline running) and fires when two in a row fail.
          # Runbook: docs/runbooks/renovate.md.
          - alert: RenovateNotSucceeding
            expr: |
              (
                (time() - max(renovate_last_success_timestamp_seconds{job="renovate", instance="infra"})) > 46800
                or
                absent(renovate_last_success_timestamp_seconds{job="renovate", instance="infra"})
              )
              unless on() (max(max_over_time(kube_cronjob_spec_suspend{namespace="renovate", cronjob="renovate"}[13h])) == 1)
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Renovate has not completed a successful run in the last 13h (or has never pushed one), and its CronJob has not been suspended in that time"
              description: "renovate_last_run_exit_code shows the last outcome (75 = skipped because a Woodpecker pipeline was running, 1 = Renovate exited non-zero or a repository aborted with external-host-error). kubectl -n renovate get jobs; kubectl -n renovate logs job/<latest>. Runbook: docs/runbooks/renovate.md"
          # Renovate rails hand-offs (2026-12-26): a push pipeline hands a
          # bump's verify to a manual-event pipeline through a ConfigMap
          # woodpecker/renovate-rails-<n>, which the verify deletes after its
          # verdict. The hourly cron renovate-rails-redispatch (Woodpecker
          # repo 1) restarts verifies that ended early and pushes these
          # metrics (job="renovate-rails-redispatch", scripts/renovate-rails
          # handoff_metrics). A verify takes 10-60 minutes, so a hand-off
          # older than 4h has failed several redispatches: the bump is live
          # and nobody has judged it. Runbook: docs/runbooks/renovate.md "Rails".
          - alert: RenovateRailsHandoffStuck
            expr: max(renovate_rails_handoff_oldest_age_seconds{job="renovate-rails-redispatch"}) > 14400
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "A Renovate rails hand-off has had no verdict for {{ $value | humanizeDuration }}"
              description: "kubectl -n woodpecker get cm -l renovate-rails/handoff=true -L verify_pipeline names it and its last verify pipeline (ci.viktorbarzin.me/repos/1/pipeline/<n>). Read that pipeline's verify step; each failed run also posted to Slack. Runbook: docs/runbooks/renovate.md, Rails."
          - alert: RenovateRailsRedispatchStale
            expr: |
              (time() - max(renovate_rails_redispatch_last_run_timestamp_seconds{job="renovate-rails-redispatch"})) > 10800
              or
              absent(renovate_rails_redispatch_last_run_timestamp_seconds{job="renovate-rails-redispatch"})
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "The hourly Renovate rails redispatch has not reported for 3h"
              description: "The Woodpecker cron renovate-rails-redispatch (repo 1, 47 * * * *; GET /api/repos/1/cron) may be paused or deleted, or every run fails before its Pushgateway push. Without it a verify that ended early is never retried. Recreate it as .woodpecker/renovate-redispatch.yml says."
          # One-way apps (infra#189, renovate/one-way.json): when a bump of an
          # app whose data migrates one way fails its apply or its checks, the
          # rails keep it instead of reverting (a revert took Nextcloud and
          # Langfuse down) and push this timestamp (scripts/renovate-rails,
          # outcome 5). The app is live on a version that failed, so this
          # pages Viktor (Phone, switched on at notify.viktorbarzin.me). It
          # fires for an hour after each such run; the event lane sends it once.
          - alert: RenovateRailsOneWayHeld
            expr: (time() - max(renovate_rails_one_way_hold_timestamp_seconds{job="renovate-rails"})) < 3600
            labels:
              severity: critical
              lane: event
            annotations:
              summary: "Renovate rails kept a failed bump of a one-way app instead of reverting it"
              description: "A Renovate bump of an app in renovate/one-way.json failed its apply or verify checks. Its previous version cannot read the data the bump migrated, so the rails kept it on master and live and filed a broken issue titled 'Renovate rails kept a one-way bump that failed: <bump>' on viktor/infra; work it there. Slack #alerts has the failed checks and the snapshot taken before the apply. Fix forward; do not pin the old version again without restoring that snapshot. Runbook: docs/runbooks/renovate.md, Rails."
          # The renovate-cloud-apps CronJob (Cloud Users' App repos, Cloud B13)
          # runs every 2 hours, so 7h is three runs in a row that did not
          # succeed (the etcd calm gate skips count as not succeeding). Quiet
          # while that CronJob is suspended, as above.
          - alert: RenovateCloudAppsNotSucceeding
            expr: |
              (
                (time() - max(renovate_last_success_timestamp_seconds{job="renovate", instance="cloud-apps"})) > 25200
                or
                absent(renovate_last_success_timestamp_seconds{job="renovate", instance="cloud-apps"})
              )
              unless on() (max(max_over_time(kube_cronjob_spec_suspend{namespace="renovate", cronjob="renovate-cloud-apps"}[7h])) == 1)
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Renovate for Cloud App repos has not completed a successful run in 7h, and its CronJob has not been suspended in that time"
              description: "Cloud Users' dependency updates are not landing. renovate_last_run_exit_code{instance=\"cloud-apps\"} shows the last outcome. kubectl -n renovate get jobs -l app=renovate-cloud-apps; kubectl -n renovate logs job/<latest>. Runbook: docs/runbooks/renovate.md, Cloud App repos"
      - name: "Traefik Ingress"
        rules:
          - alert: TraefikDown
            expr: up{job="traefik"} == 0
            # 5m (was 2m): a routine Traefik roll — Keel patch auto-upgrade or a
            # terragrunt apply — cycles all 3 replicas in ~2min, during which a
            # terminating pod's scrape target lingers at up==0 and tripped this
            # critical alert every upgrade (e.g. 3.7.7->3.7.8, 2026-07-15). 5m
            # rides out any normal rolling update; a genuine total-ingress
            # outage persists well past 5m and still fires.
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "Traefik pod {{ $labels.instance }} is down"

          # Traefik healthy, and nothing able to reach it. This is the hole
          # TraefikDown above cannot see, and the comment on it is wrong about
          # this case: a total-ingress outage does NOT always show as up == 0.
          # In all three outages below every Traefik pod stayed Ready and
          # scraped fine while the LoadBalancer path on 443 refused connections.
          #
          # THE FAILURE MODE. websecure/TCP:443 and websecure-http3/UDP:443
          # share a port NUMBER, and Kubernetes uses `port` as the
          # strategic-merge key for Service.spec.ports. A helm upgrade of the
          # traefik release corrupts the TCP entry on that key: on 2026-08-31 it
          # was deleted outright, and on 2026-09-03 it came back with
          # targetPort=websecure-http3, a named port the pod does not have
          # (its ports are web/8000 and websecure/8443). Either way kube-proxy
          # has no backend for 443 and every ingress refuses. The long comment
          # in stacks/traefik/modules/traefik/main.tf carries the detail and the
          # `kubectl patch --type=json` recovery, which bypasses merge keys.
          #
          # BACKTESTED, because a rule that exists is not a rule that fires.
          # `max(probe_success{job="blackbox-authentik-walloff"})` over 7 days at
          # a 1m step gives exactly three all-targets-down episodes, and each one
          # starts within ~2 min of a traefik helm revision:
          #
          #   revision 72  2026-08-31 11:17:22Z -> 11:19-11:22    3 min
          #   revision 75  2026-09-01 07:46:19Z -> 07:47-10:36  169 min, unnoticed
          #   revision 76  2026-09-03 04:54:29Z -> 04:56-04:57    1 min, hand-patched
          #
          # Three upgrades, three outages. The 1-minute one is short only because
          # somebody was watching the apply; the 169-minute one is what this
          # costs unattended, and nothing alerted for any of them.
          #
          # Zero isolated false-positive samples in those 7 days (9,929 samples,
          # 3 episodes, no singletons outside them), so `for: 2m` is affordable.
          # It catches the 3-minute and 169-minute episodes. A 1-minute episode
          # is deliberately allowed to pass: at 1m scrape it cannot be
          # distinguished from one bad probe round, and an outage nobody
          # interrupts does not stay 1 minute long.
          #
          # WHY THIS JOB. Its name is about the Authentik walling-off guard, but
          # its probes are ordinary HTTPS requests through the shared 443 path,
          # which is what makes the AGGREGATE meaningful: one target at 0 is that
          # app's problem, every target at 0 at once is the path they share.
          # `max()` and not `min()` for the same reason — two of these targets
          # (insta2spotify, instagram-poster) sit at probe_success 0 in steady
          # state, so `min()` would fire forever.
          #
          # REJECTED, having measured it: traefik_entrypoint_requests_total on
          # the websecure entrypoint. It does not drop during these outages. The
          # entrypoint listens on 8443 inside the pod and in-cluster clients
          # (cloudflared, probes, service-to-service) reach the ClusterIP
          # directly, so request rate stayed above 0.05/s throughout 2026-09-03
          # with zero samples below it. Only the LoadBalancer path was broken.
          - alert: IngressAllTargetsUnreachable
            expr: max(probe_success{job="blackbox-authentik-walloff"}) == 0
            for: 2m
            labels:
              severity: critical
            annotations:
              summary: "Every ingress probe target is unreachable — the shared 443 path is down"
              description: >-
                No blackbox target answers over HTTPS, so this is the path they
                share rather than any one app. Traefik's pods are probably Ready
                and TraefikDown silent. Check the Service first:
                `kubectl get svc -n traefik traefik -o json | jq '.spec.ports'`
                — websecure/TCP:443 must have targetPort `websecure`, and a
                recent `helm history traefik -n traefik` revision is the usual
                trigger. Recover with
                `kubectl patch svc -n traefik traefik --type=json
                -p '[{"op":"replace","path":"/spec/ports/2/targetPort","value":"websecure"}]'`
                after confirming the index, then re-check the mapping.

          # The detector going away must not read as healthy. max() over an empty
          # selector returns NO series, so the rule above evaluates to nothing and
          # goes silent — the same absence trap the Loki rules hit needing
          # `or vector(0)`. If the probe job is renamed or its targets removed,
          # this fires instead of leaving a comfortable silence.
          - alert: IngressReachabilityProbesAbsent
            expr: absent(up{job="blackbox-authentik-walloff"})
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Ingress reachability probes are gone — IngressAllTargetsUnreachable cannot fire"
              description: >-
                The blackbox-authentik-walloff scrape job has no series, so the
                total-ingress-outage detector has nothing to evaluate. Restore
                the job or repoint the alert at whatever replaced it.
          # Detects a Traefik replica whose K8s Ingress informer cache has gone
          # stale — pod reloads at a fraction of the rate of peers, returns 404
          # for ingresses it never re-listed. Pattern observed 2026-05-12 when
          # pod traefik-db7696fbf-k42wp came back after a SIGTERM with only 6
          # routers vs 119 on healthy peers (11 vs 145 config reloads). Symptom:
          # ~33% of requests to viktorbarzin.me hosts returned a Go-style
          # "404 page not found" depending on which replica kube-proxy picked.
          # Remediation: `kubectl -n traefik delete pod <stale-pod>` — the
          # Deployment recreates it with a fresh informer cache. PDB
          # minAvailable=2 keeps the other two replicas serving.
          # 30m rate window lets stale (deleted) pod series age out quickly;
          # `for: 1h` tolerates startup ramp-up but catches sustained drift.
          # The `min(rate) > 0.0005` guard filters out both stale-zero series
          # (recently-deleted pods linger with rate=0) and fresh pods that
          # haven't accumulated samples — bug pattern rate (~0.00076 ≈ 2.75/hr
          # in the 2026-05-12 incident) sits comfortably above the floor.
          - alert: TraefikReplicaConfigStale
            expr: |
              (
                max(rate(traefik_config_reloads_total[30m]))
                /
                min(rate(traefik_config_reloads_total[30m]))
              ) > 5
              and min(rate(traefik_config_reloads_total[30m])) > 0.0005
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "Traefik replica config divergence: max/min reload rate = {{ $value | printf \"%.1f\" }}x"
              description: "One Traefik replica is reloading config much less than its peers — likely a stale K8s informer cache returning 404 for ingresses. Identify the stale pod by comparing `traefik_config_reloads_total` across pods and delete it: `kubectl -n traefik delete pod <pod-name>`."
          # Authentik '/' router 5xx — the episodic blank-login-screen + 30s-hang
          # signature: all 3 goauthentik-server pods go NotReady together during a
          # PG/pgbouncer transient, so Traefik has no healthy backend → 502/503/504.
          # Needs traefik_router_requests_total (kept by the narrowed drop-regex in
          # extraScrapeConfigs). Router name is verified live; it changes only if the
          # authentik '/' ingress is renamed. 5% over 5m with a 0.1 req/s traffic
          # floor so it doesn't fire on idle/just-restarted Prometheus.
          - alert: AuthentikRootRouter5xxHigh
            expr: |
              sum(rate(traefik_router_requests_total{router="authentik-authentik-authentik-viktorbarzin-me@kubernetes",code=~"50[234]"}[5m]))
              / sum(rate(traefik_router_requests_total{router="authentik-authentik-authentik-viktorbarzin-me@kubernetes"}[5m])) * 100 > 5
              and sum(rate(traefik_router_requests_total{router="authentik-authentik-authentik-viktorbarzin-me@kubernetes"}[5m])) > 0.1
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "authentik '/' router 5xx rate {{ $value | printf \"%.1f\" }}% — episodic backend-unavailable (blank login / 30s hang)"
              description: "The authentik UI '/' router is returning 502/503/504 — all 3 goauthentik-server pods are likely NotReady together during a PG/pgbouncer transient. Check `kubectl -n authentik get endpointslices` (should never be empty) and CNPG health."
          - alert: HighServiceErrorRate
            # Load-test routes (`*-load-test-*`, a deliberate test from the
            # devvm, stacks/real-estate-crawler/wrongmove-load-test-window.tf)
            # are left out, as in ScrapeVolumeAnomaly and IngressTTFB. Their
            # own service is excluded by name, but every 5xx they return is
            # ALSO counted on traefik-error-pages-errorpage-service (the errors
            # middleware fetches the themed page), whose ratio is always ~100%
            # and which carries no route label. So the load-test routers' 500-504
            # (traefik_router_requests_total keeps the route) are subtracted
            # from the error-pages series. error-pages itself stays in: a
            # backend with no endpoints shows its 503s ONLY there (the frigate
            # and matrix outages of 2026-12-10/12 did; both still match).
            # Added 2026-12-19: a Wrongmove load test at 18:30-18:45 UTC put
            # 0.76 req/s of 503s on the load-test route (1.2% of 63 req/s) and
            # the same 0.76 req/s on error-pages, which fired both rules.
            expr: |
              (
                (
                  (sum(rate(traefik_service_requests_total{code=~"5..", service!~".*nextcloud.*|.*-load-test-.*"}[5m])) by (service)
                    - on(service) label_replace(sum(rate(traefik_router_requests_total{router=~".*-load-test-.*",code=~"50[0-4]"}[5m])), "service", "traefik-error-pages-errorpage-service@kubernetescrd", "", ""))
                  or sum(rate(traefik_service_requests_total{code=~"5..", service!~".*nextcloud.*|.*-load-test-.*"}[5m])) by (service)
                )
                / (
                  (sum(rate(traefik_service_requests_total{service!~".*nextcloud.*|.*-load-test-.*"}[5m])) by (service)
                    - on(service) label_replace(sum(rate(traefik_router_requests_total{router=~".*-load-test-.*",code=~"50[0-4]"}[5m])), "service", "traefik-error-pages-errorpage-service@kubernetescrd", "", ""))
                  or sum(rate(traefik_service_requests_total{service!~".*nextcloud.*|.*-load-test-.*"}[5m])) by (service)
                )
                * 100
              ) > 10
              and (
                (sum(rate(traefik_service_requests_total{service!~".*nextcloud.*|.*-load-test-.*"}[5m])) by (service)
                  - on(service) label_replace(sum(rate(traefik_router_requests_total{router=~".*-load-test-.*",code=~"50[0-4]"}[5m])), "service", "traefik-error-pages-errorpage-service@kubernetescrd", "", ""))
                or sum(rate(traefik_service_requests_total{service!~".*nextcloud.*|.*-load-test-.*"}[5m])) by (service)
              ) > 0.1
              and on() (time() - process_start_time_seconds{job="prometheus"}) > 900
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "5xx rate on {{ $labels.service }}: {{ $value | printf \"%.1f\" }}% (threshold: 10%)"
          - alert: HighService4xxRate
            # `.*catchall-error-pages.*` is excluded because that IngressRoute
            # is the wildcard `HostRegexp(^(.+\.)?viktorbarzin\.me$)` handler
            # — its entire purpose is to return 404 for unmatched hostnames
            # (typos + scanner traffic), so its 4xx rate is permanently ~100%.
            # Without this exclusion the alert is a perpetual false positive.
            #
            # Forgejo's 401s are left out of the numerator (other 4xx codes on
            # it still count). Nearly all of them are Woodpecker calling
            # /api/v1/version without credentials (47 of the 50 401s in the
            # hour to 13:00 on 2026-09-27), plus git's normal ask-then-send-
            # credentials handshake. They are 20-30% of Forgejo's traffic
            # overnight, so the ratio sat on the 30% threshold and fired at
            # 02:00 on 2026-09-27; excluding them, the 7-day backtest fires 0
            # times for Forgejo and unchanged for every other service.
            expr: |
              (
                (
                  sum(rate(traefik_service_requests_total{code=~"4..", service!~".*nextcloud.*|.*grafana.*|.*linkwarden.*|.*claude-memory.*|.*catchall-error-pages.*|.*forgejo.*"}[5m])) by (service)
                  or
                  sum(rate(traefik_service_requests_total{code=~"4..", code!="401", service=~".*forgejo.*"}[5m])) by (service)
                )
                / sum(rate(traefik_service_requests_total{service!~".*nextcloud.*|.*grafana.*|.*linkwarden.*|.*claude-memory.*|.*catchall-error-pages.*"}[5m])) by (service)
                * 100
              ) > 30
              and sum(rate(traefik_service_requests_total{service!~".*nextcloud.*|.*grafana.*|.*linkwarden.*|.*claude-memory.*|.*catchall-error-pages.*"}[5m])) by (service) > 0.1
              and on() (time() - process_start_time_seconds{job="prometheus"}) > 900
            for: 15m
            # keep_firing_for: scanner/probe bursts push a low-traffic service's
            # 4xx ratio over 30% and back — 3 fire/resolve pairs in 7 days
            # (measured 2026-08-10).
            keep_firing_for: 1h
            labels:
              severity: warning
            annotations:
              summary: "4xx rate on {{ $labels.service }}: {{ $value | printf \"%.1f\" }}% (threshold: 30%)"
          - alert: HighServiceLatency
            # 2026-12-21: agent-pool (CLIProxyAPI, ADR-0052) excluded, as in
            # IngressTTFB*. Its requests are model calls, so the mean is
            # generation time: in the 12h to 2026-12-21 ~19:00 UTC (8.5k
            # requests) the 5m mean had median 6.1s, max 28.8s, and sat over
            # 10s in 39 of 720 minutes. Availability is covered by
            # IngressUpstreamDown and Uptime Kuma `[Internal] agent-pool`.
            expr: |
              (
                sum(rate(traefik_service_request_duration_seconds_sum{service!~".*idrac.*|.*headscale.*|agent-pool-.*",protocol!~"websocket|sse"}[5m])) by (service)
                / sum(rate(traefik_service_request_duration_seconds_count{service!~".*idrac.*|.*headscale.*|agent-pool-.*",protocol!~"websocket|sse"}[5m])) by (service)
              ) > 10
              and sum(rate(traefik_service_request_duration_seconds_count{service!~".*idrac.*|.*headscale.*|agent-pool-.*",protocol!~"websocket|sse"}[5m])) by (service) > 0.05
              and on() (time() - process_start_time_seconds{job="prometheus"}) > 900
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Avg latency on {{ $labels.service }}: {{ $value | printf \"%.1f\" }}s (threshold: 10s)"
          - alert: TLSCertExpiringSoon
            expr: (traefik_tls_certs_not_after - time()) / 86400 < 7
            for: 1h
            labels:
              severity: critical
            annotations:
              summary: "TLS cert {{ $labels.cn }} expires in {{ $value | printf \"%.0f\" }} days"
          - alert: TLSCertRenewalOverdue
            expr: (traefik_tls_certs_not_after - time()) / 86400 < 30
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "TLS cert {{ $labels.cn }} expires in {{ $value | printf \"%.0f\" }} days — renewal may have failed (LE certs valid 90d, renewed at 60d)"
          # Post-quantum plan, step 1 (docs/plans/2026-12-06-post-quantum-hardening.md).
          # Job traefik-pq-tls probes Traefik directly. The left side fires
          # with the group Traefik chose when it is not the hybrid ML-KEM
          # group; `or on() absent(...)` fires when the probe has no TLS
          # answer at all (probe failing, job or exporter gone).
          - alert: TraefikPQKeyExchangeMissing
            expr: |
              max by (key_exchange) (probe_tls_key_exchange_info{job="traefik-pq-tls", key_exchange!="X25519MLKEM768"})
              or on() absent(probe_tls_key_exchange_info{job="traefik-pq-tls"})
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "Traefik TLS key exchange is {{ or $labels.key_exchange \"unknown (no TLS answer)\" }}, not X25519MLKEM768"
              description: "The traefik-pq-tls blackbox probe of https://headscale.viktorbarzin.me/health (Traefik at 10.0.20.203, no Cloudflare) has not negotiated the hybrid post-quantum group X25519MLKEM768 for 30m. Traffic recorded now could be decrypted later by a quantum computer. A classical group (X25519, CurveP256) means Traefik stopped offering ML-KEM: Traefik has no TLSOption today and uses Go's defaults, so check for a new TLSOption whose curvePreferences leave out X25519MLKEM768, and the Traefik version. Unknown means the probe got no TLS answer: check probe_success{job=\"traefik-pq-tls\"}, the blackbox-exporter pod (it must be v0.30.0 or later to export probe_tls_key_exchange_info) and headscale. Test by hand: `openssl s_client -groups X25519MLKEM768 -connect 10.0.20.203:443 -servername headscale.viktorbarzin.me`."
          - alert: TraefikHighOpenConnections
            expr: sum(traefik_service_open_connections) by (service) > 500
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.service }} has {{ $value | printf \"%.0f\" }} open connections (threshold: 500)"
          - alert: ForwardAuthFallbackActive
            expr: |
              (
                kube_deployment_spec_replicas{namespace="poison-fountain", deployment="poison-fountain"} > 0
                and (kube_deployment_status_replicas_available{namespace="poison-fountain", deployment="poison-fountain"} or on() vector(0)) < 1
              ) or (
                kube_deployment_status_replicas_available{namespace="authentik", deployment="goauthentik-server"} or on() vector(0)
              ) < 1
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "ForwardAuth fallback active — check Poison Fountain and Authentik availability"
          # MailServerDown, HackmdDown, PrivatebinDown moved to "Application Health" group
          # New Tailscale client moved to "Infrastructure Health" group
      - name: "Slow Ingress Latency"
        # Per-host slow-latency + Anubis-specific 5xx alerts. Sourced from
        # `traefik_service_*` metrics scraped via `kubernetes-pods` (only fresh
        # samples we have — `*_bucket` series are scraped but the `traefik`
        # job's metric_relabel drops them, so `histogram_quantile` produces no
        # samples). Once buckets are restored, replace the avg expressions with
        # `histogram_quantile(0.95, ...)`. The `service` label format is
        # `<ns>-<release>-<port>@kubernetes` and maps roughly 1:1 to a public
        # host (e.g. `travel-blog-anubis-travel-8080@kubernetes`).
        rules:
          - alert: IngressTTFBHigh
            # p95 over 30m, NOT a mean over 5m (changed 2026-08-15).
            #
            # The mean was the whole problem. Most services here serve a few
            # requests a minute, so a 5m window held ~15 requests and whichever
            # one happened to be slow set the average: one Home Assistant
            # stream, one matrix /sync, one crawler call. That produced 81
            # firings in 7 days across 8 services, and every service probed at
            # 13-143ms while "firing". matrix is the clearest case — 2ms
            # baseline all day, single spikes to 4.5s, 0.09 req/s.
            #
            # A p95 says "a real share of requests are slow", which is the thing
            # worth waking up for, and one outlier can no longer move it.
            #
            # ha-sofia joined the exclusion list on 2026-09-03, for the same
            # reason nextcloud and immich are on it: p95 request duration
            # measures payload transfer for a service that proxies large media,
            # not ingress health. Home Assistant's camera cards fetch
            # /api/camera_proxy/camera.ds_7632nxi_* from the Hikvision NVR, 16
            # at a time, 200-300 KiB each. Measured while the alert was firing
            # at 13:40: of 611 requests in the window, 235 sat in 0.2-0.5s, 205
            # in 0.5-1.0s, 25 in 1-2s, 9 in 2-5s. Nothing was wrong; someone was
            # looking at the cameras. Twelve concurrent fetches driven from
            # inside the cluster peak at 1.20s on their own, so the dashboard
            # clears the 1s threshold without any fault at all, and it did so 12
            # times in the 7 days to 2026-09-03.
            #
            # The exclusion is the whole service because
            # traefik_service_request_duration_seconds_bucket carries no path
            # label (code, instance, job, method, protocol, service), so the
            # camera route cannot be dropped on its own. What still covers
            # ha-sofia: four active uptime-kuma monitors (ha-sofia-public,
            # ha-sofia-internal and ha-sofia-direct on /manifest.json, and
            # [External] ha-sofia) plus healthcheck checks 26-29 and 45. Those
            # are availability, not latency, which is the signal given up here.
            #
            # 2026-09-28: 5xx responses left out, and five more services excluded,
            # after Viktor asked why slow-ingress alerts never stopped. Traefik's
            # duration histogram times the whole response, so three things that
            # are not slowness dominated the p95 (evidence from the access log,
            # 24-48h to 09-28):
            # - Failures. reverse-proxy-ha-london answered nothing but 502/499/504
            #   for nine days because ha-london was off its LAN; those requests
            #   waited out connect timeouts (median 6.4s) and paged as "slow".
            #   A failed request is an availability problem, and
            #   IngressUpstreamDown below now says so, while code!~"5.." keeps
            #   failures out of the latency figure.
            # - Streams. terminal-session-events (SSE /events/*, 220-260s each),
            #   woodpecker (/api/stream/events, 97s) and paperless-mcp (GET /mcp,
            #   up to 1,001s) hold one response open by design.
            # - Work that is long by nature: loki (log queries), tv (6 MB
            #   replay chunks, see IngressTTFBCritical; TvIngressStalled covers
            #   its real stalls) and the error-pages service, whose latency is
            #   other upstreams' timeouts.
            # 14-day backtest: 46 episodes -> 16, all left on services with
            # genuinely slow requests (authentik at night, claude-memory recall,
            # tripit /api/trips, homepage widgets).
            #
            # 2026-12-10: browser-bridge excluded, same class as the streams. Its
            # CLI long-polls GET /v1/actions/<id>?wait=25000 over plain HTTP/2
            # (protocol "http", so the sse filter misses it), and each one stays
            # open until the action finishes in the human's browser: 2.7-7.8s
            # for a page load in the access log on 2026-12-10. The p50 over the
            # same 2h was 0.007s while the p95 read 8.0s. In the 30 days to
            # 2026-12-10 that tail produced 41 warning and 20 critical firing
            # samples, none of them slowness. Availability stays covered by
            # IngressUpstreamDown, which does not exclude it.
            #
            # 2026-12-10: ha-london (reverse-proxy-ha-london) excluded, for the
            # ha-sofia reason: payload transfer, not ingress health. It serves
            # a few requests a minute (mostly webhooks), so one cold load of the
            # HA app decides the 30m p95. That load fetches ~60 frontend chunks
            # and dashboard .webp images (~100 KiB each, app.js 600 KiB) at
            # once from a Raspberry Pi 3 on Wi-Fi, through the London tunnel.
            # Measured in the access log at 12:23 that day: each took 1.6-2.6s
            # and app.js 6.5s, while one fetch of app.js on its own took
            # 0.2-0.37s. Over the 30 days to 2026-12-10 the p95 sat above 3s in
            # 343 five-minute samples (897 above 1s), about one hour a day, and
            # the p50 in those samples was 0.14s at the median. Still covering
            # ha-london: IngressUpstreamDown (availability), LondonTunnelDown,
            # LondonInternetDrop, and the ha-london journal and history alerts.
            #
            # 2026-12-11: prometheus-server excluded, same class as loki: its
            # ingress (prometheus-query.viktorbarzin.lan, prometheus-otlp) is
            # an analytics frontend at ~0.3 req/s, whose p50 sits at 5ms (30d
            # median). The p95 is decided by bursts of ad-hoc analytical
            # queries, mostly agents running `homelab metrics query` over 26w
            # ranges. Both firing episodes in the 30 days to 2026-12-11 were
            # that: 2026-12-06 21:50-22:03 (CPU review, 12h rate windows at
            # --at points months back, 2-20s each) and 2026-12-11 00:41-00:43
            # (an alert-fixer run, 36 max_over_time(...[26w]) queries at
            # 1-14s), with Prometheus' own rule evaluation at 0.2s during the
            # second. Prometheus health stays covered by
            # PrometheusRuleEvaluationFailing, PrometheusNotificationsFailing,
            # PrometheusStorageFull, and IngressUpstreamDown for availability.
            #
            # 2026-12-11: learn-learn-80 (pages.viktorbarzin.me and
            # plans.viktorbarzin.me) excluded, for the ha-sofia reason: payload
            # transfer, not ingress health. Caddy serves static files from an
            # emptyDir; Bundles put images and clips in the pages repo. At
            # ~0.1 req/s (mostly the 10.10.196.14 poller), one open of a
            # photo Bundle decides the 30m p95: at 22:57 UTC that day one
            # browser fetched ~90 images of ~100 KiB at once over HTTP/3, and
            # each took 1.0-1.5s, while the same image fetched alone inside
            # the pod took 0.03s. Over the 30 days to 2026-12-11 the p95 was
            # above 1s in 3 five-minute samples, all that one burst, and the
            # 30d median p50 is 5ms. Availability stays covered by
            # IngressUpstreamDown and the pod's readiness probe.
            #
            # 2026-12-18: claude-sessions-clickhouse excluded, same class as
            # loki and prometheus-server: an analytics database whose HTTP
            # port (8123) carries only `homelab claude-sessions sql` queries
            # and the ingest, both from the devvm (10.0.10.10). Its 30d median
            # rate is 0.008 req/s, under the 0.05 floor, so the rule only sees
            # it during a burst of ad-hoc analytical queries, and those decide
            # the p95. Both episodes in the 30 days to 2026-12-18 were that:
            # 2026-12-05 18:20 to 12-06 11:10 (2-14s queries, peak p95 7.9s) and
            # 2026-12-18 11:00-11:10 (~60 queries from one session at 0.5-25s,
            # p95 23s), with the pod at 0.08 CPU, no restarts. 30d median p50
            # 0.06s. Still covered: IngressUpstreamDown (availability) and
            # ClaudeSessionsIngestStale (the ingest path).
            #
            # 2026-12-18: chrome-fleet (the chrome-service worker-pool broker)
            # excluded. Its API's main call, POST /acquire, creates a fresh
            # worker pod and holds the response until Chrome in it is Ready
            # (broker.py wait_ready, up to 45s) whenever no warm pod is free,
            # which is always for hubs without one (chrome-emo). That is pod
            # start time, not response latency. The 7 days to 2026-12-18 hold
            # 159 POSTs: 139 under 0.2s (/heartbeat, /release, reused warm
            # acquires) and 20 at 5-10s, all cold /acquire from one devvm run
            # at 12:17-12:32 UTC (median 7.7s). Its 30d median rate is 0 req/s,
            # so only such a run clears the 0.05 floor, and then the cold
            # acquires decide the p95 (8.7s). Still covered: ChromePoolBrokerDown,
            # ChromeWorkerWedged, ChromePoolQuotaExhausted, IngressUpstreamDown.
            #
            # 2026-12-18: load-test routes (`*-load-test-*`) excluded. They are
            # temporary IngressRoutes that let only the devvm bypass a site's
            # rate limiter for a deliberate load test, e.g.
            # wrongmove/wrongmove-load-test-devvm
            # (stacks/real-estate-crawler/wrongmove-load-test-window.tf). Their
            # only traffic is the test, which drives the app past capacity on
            # purpose: 18:07-18:18 UTC ~114 req/s, p95 4.8s, mostly 499s; from
            # 22:28 UTC ~63 req/s. Each run fired this critical alert on its
            # own traffic, and the person running it is watching the results.
            # Real users take the site's normal Ingress (e.g.
            # wrongmove-wrongmove-3000), which stays covered.
            #
            # 2026-12-21: agent-pool (CLIProxyAPI, ADR-0052) excluded. Every
            # devvm harness and in-cluster agent sends its model calls through
            # it, so a request lasts as long as the model takes to answer:
            # POST /v1/messages from Claude Code, 1.5-18s per call in the
            # Traefik log. The day to 2026-12-21 14:50 UTC: 379 requests,
            # p50 4.3s, p95 28.9s, only 38 under 1s. That is generation time,
            # not slowness, so it fired the critical alert the day the Pool
            # took traffic. Still covered: IngressUpstreamDown (availability)
            # and Uptime Kuma `[Internal] agent-pool` (/healthz).
            #
            # 2026-12-27: the Stremio streaming server (stremio-stremio-*)
            # excluded, for the tv and immich reason: it serves video. Its
            # requests are HLS transcode segments, stream probes and the web
            # player's binaries, so a playback decides the p95. The rate floor
            # is crossed only while someone watches (0.0006 req/s at 14:00 UTC
            # that day, no firing in the 30 days before). The one episode, 14:40
            # UTC, was a single web playback at 14:22 just after the Authentik
            # switch (20a4d75fe): 17 requests over 1s in the Traefik log, all
            # 200s: /hlsv2 segments up to 29.1s, a 4.9s /hlsv2/probe, the
            # player's binaries 19.4s. Still covered: IngressUpstreamDown, and
            # cinemeta-proxy and stremio-setup keep this rule.
            expr: |
              histogram_quantile(0.95,
                sum(rate(traefik_service_request_duration_seconds_bucket{service!~".*idrac.*|.*headscale.*|.*nextcloud.*|.*immich.*|.*ha-sofia.*|.*ha-london.*|tv-.*|.*terminal-session-events.*|.*paperless-mcp.*|.*browser-bridge.*|.*woodpecker.*|.*loki.*|.*prometheus-server.*|.*claude-sessions-clickhouse.*|.*chrome-fleet.*|agent-pool-.*|.*-load-test-.*|.*learn-learn-.*|.*error-pages.*|stremio-stremio-.*",protocol!~"websocket|sse",code!~"5.."}[30m])) by (service, le)
              ) > 1
              and sum(rate(traefik_service_request_duration_seconds_count{service!~".*idrac.*|.*headscale.*|.*nextcloud.*|.*immich.*|.*ha-sofia.*|.*ha-london.*|tv-.*|.*terminal-session-events.*|.*paperless-mcp.*|.*browser-bridge.*|.*woodpecker.*|.*loki.*|.*prometheus-server.*|.*claude-sessions-clickhouse.*|.*chrome-fleet.*|agent-pool-.*|.*-load-test-.*|.*learn-learn-.*|.*error-pages.*|stremio-stremio-.*",protocol!~"websocket|sse",code!~"5.."}[30m])) by (service) > 0.05
              and on() (time() - process_start_time_seconds{job="prometheus"}) > 1800
            for: 10m
            # Was 1h, to damp the mean's fire/resolve churn. The p95 doesn't
            # churn, so this only needs to cover ordinary scrape jitter.
            keep_firing_for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Slow ingress on {{ $labels.service }}: p95 latency {{ $value | printf \"%.2f\" }}s (threshold: 1s for 10m)"
          - alert: IngressTTFBCritical
            # p95 over 30m, matching IngressTTFBHigh above — see the reasoning
            # there. This one mattered more: criticals re-ping every 6h, so a
            # single 4.5s matrix request kept re-announcing itself all day.
            #
            # tv (then f1-stream) JOINED THE EXCLUSION LIST 2026-09-11, for the same
            # reason nextcloud, immich and ha-sofia are on it, and with the
            # numbers to show it is the metric rather than the service.
            # Measured over the 30 days to 2026-09-11: this alert produced 14
            # separate firing episodes on `f1-stream-anubis-f1-8080@kubernetes`,
            # more than any other service. Replay chunks are up to 6 MB, so p95
            # of traefik_service_request_duration_seconds for tv is mostly
            # payload transfer, and an alert that cries wolf through a race is
            # worse than no alert.
            #
            # The p50 separates the two cases cleanly, which is what made this a
            # safe exclusion rather than a blind spot. Across those same 14
            # episodes the peak MEDIAN request duration was 0.028-0.406 s in
            # thirteen of them — half the requests finishing in under half a
            # second while the tail shipped video, exactly what payload transfer
            # looks like. In one, 2026-08-27 08:35 UTC, the peak p50 was 8.4 s.
            # That one was real, and TvIngressStalled below is scoped to catch
            # it. (IngressTTFBHigh covered tv at warning severity until
            # 2026-09-28, when it excluded tv too; TvIngressStalled is the tv
            # latency signal now.)
            #
            # NOTE the exclusion is the whole service, because
            # traefik_service_request_duration_seconds_bucket carries no path
            # label (code, instance, job, method, protocol, service), so the
            # chunk routes cannot be dropped on their own.
            #
            # 2026-09-28: same 5xx and stream/long-work exclusions as
            # IngressTTFBHigh above, for the reasons given there. 14-day
            # backtest: 22 episodes -> 6. ha-london had been the biggest
            # source, at 11 critical episodes re-paging every 6h for an outage.
            # 2026-12-10: ha-london excluded entirely, see IngressTTFBHigh.
            # 2026-12-11: prometheus-server excluded, see IngressTTFBHigh.
            # 2026-12-11: learn-learn-80 (pages) excluded, see IngressTTFBHigh.
            # 2026-12-18: claude-sessions-clickhouse excluded, see IngressTTFBHigh.
            # 2026-12-18: chrome-fleet excluded, see IngressTTFBHigh.
            expr: |
              histogram_quantile(0.95,
                sum(rate(traefik_service_request_duration_seconds_bucket{service!~".*idrac.*|.*headscale.*|.*nextcloud.*|.*immich.*|.*ha-sofia.*|.*ha-london.*|tv-.*|.*terminal-session-events.*|.*paperless-mcp.*|.*browser-bridge.*|.*woodpecker.*|.*loki.*|.*prometheus-server.*|.*claude-sessions-clickhouse.*|.*chrome-fleet.*|agent-pool-.*|.*-load-test-.*|.*learn-learn-.*|.*error-pages.*|stremio-stremio-.*",protocol!~"websocket|sse",code!~"5.."}[30m])) by (service, le)
              ) > 3
              and sum(rate(traefik_service_request_duration_seconds_count{service!~".*idrac.*|.*headscale.*|.*nextcloud.*|.*immich.*|.*ha-sofia.*|.*ha-london.*|tv-.*|.*terminal-session-events.*|.*paperless-mcp.*|.*browser-bridge.*|.*woodpecker.*|.*loki.*|.*prometheus-server.*|.*claude-sessions-clickhouse.*|.*chrome-fleet.*|agent-pool-.*|.*-load-test-.*|.*learn-learn-.*|.*error-pages.*|stremio-stremio-.*",protocol!~"websocket|sse",code!~"5.."}[30m])) by (service) > 0.05
              and on() (time() - process_start_time_seconds{job="prometheus"}) > 1800
            for: 5m
            keep_firing_for: 15m
            labels:
              severity: critical
            annotations:
              summary: "Critically slow ingress on {{ $labels.service }}: p95 latency {{ $value | printf \"%.2f\" }}s (threshold: 3s for 5m)"
          - alert: IngressUpstreamDown
            # Every request to a service is failing: 5xx from Traefik (502 bad
            # gateway, 504 timeout) or the client giving up (499), with no
            # success at all. Added 2026-09-28 because nothing said this
            # plainly: ha-london had been off its LAN since 2026-09-19 ~14:00
            # UTC, and the only alerts were "slow ingress". HighServiceErrorRate
            # and IngressErrorRate5xxHigh never fired, because their traffic
            # floors sit above ha-london's ~900 requests a day.
            #
            # Two windows. The 30m arm catches an outage fast. The 12h arm keeps
            # it firing across quiet hours with no requests, which would
            # otherwise split one outage into many (35 episodes in 14 days with
            # a 30m window alone, 2 with both). The first successful response
            # clears both arms. Streaming services are excluded because a
            # stream a client closes ends as 499, and error-pages because its
            # job is to answer failures. WebSocket routes are streams too: a
            # session that worked is counted as code 0, never 2xx, so a few
            # 499s from clients dropping the upgrade fire the rule. The T3
            # app's /ws (`t3code-<user>-native-ws-*`, its own IngressRoute so
            # the name is stable) fired it on 2026-12-16 with 5 x 499 and 22
            # working sessions in 12h. Code 0 is NOT counted as success in
            # general: an upstream that dies closes its open WebSockets with
            # code 0, which would hide an outage like ha-london's.
            #
            # headscale's DERP relay (headscale-headscale-derp-*) is left out
            # of the 12h arm only. A working DERP connection is an HTTP upgrade
            # that Traefik logs as code 0, so the route almost never sees a
            # 2xx: 30 days to 2026-12-27 were 1,619 code 0, 160 x 200 and 142 x
            # 502, and the 12h before that morning had 44 code 0 and no 2xx at
            # all. On 2026-12-27 the headscale pod got a new IP at 00:02 and
            # Traefik sent 59 requests to the old one until 00:07:53; the 12h
            # arm then held the alert until ~12:08 while 44 sessions worked.
            # Relay clients reconnect every few seconds, so a real outage keeps
            # producing 502s and the 30m arm still reports it.
            expr: |
              (
                sum by (service) (increase(traefik_service_requests_total{code=~"5..|499", service!~".*error-pages.*|.*terminal-session-events.*|.*paperless-mcp.*|.*woodpecker.*|t3code-.*-native-ws-.*"}[30m])) >= 5
                unless on(service)
                sum by (service) (increase(traefik_service_requests_total{code=~"2..|3.."}[30m])) > 0
              )
              or
              (
                sum by (service) (increase(traefik_service_requests_total{code=~"5..|499", service!~".*error-pages.*|.*terminal-session-events.*|.*paperless-mcp.*|.*woodpecker.*|t3code-.*-native-ws-.*|headscale-headscale-derp-.*"}[12h])) >= 5
                unless on(service)
                sum by (service) (increase(traefik_service_requests_total{code=~"2..|3.."}[12h])) > 0
              )
            for: 15m
            keep_firing_for: 30m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.service }} answers nothing but failures (5xx or clients giving up) and no request has succeeded: the upstream looks down, not slow"
          - alert: TvIngressStalled
            # The tv-only replacement for the exclusion above, added the same
            # day and deliberately built on a DIFFERENT statistic. Two things
            # make it quiet through a race and loud when tv is actually broken.
            #
            # THE MEDIAN, NOT THE TAIL. A 6 MB chunk being slow moves p95 and
            # leaves p50 alone; an app that cannot answer moves both. Measured
            # over the 30 days to 2026-09-11 on this service: p50 median 0.005 s,
            # p90 0.020 s, p99 0.314 s. Only 8 of 7,515 five-minute samples sat
            # above 2 s, and 7 of those 8 are the one genuine event. Evaluated
            # at 1-minute resolution that event held p50 above 2 s for 34
            # CONTINUOUS minutes (09:24-09:57 UTC) and peaked at 8.5 s, while
            # tv was pushing 0.081 Mbit/s through Traefik and the whole cluster
            # was pushing 6.57 Mbit/s against a 32.0 Mbit/s uplink. Half the
            # requests taking 8 seconds while the pipe is 2% full is the app
            # being stuck, not bytes moving.
            #
            # A LOWER TRAFFIC FLOOR, and this is the half that actually silenced
            # things. tv is a low-traffic service: median 0.0036 req/s over 30
            # days, and only 6.6% of samples clear the 0.05 req/s floor the
            # sibling rules use. During the genuine event the rate fell to
            # 0.0077 req/s as clients gave up, so a 0.05 floor would have
            # dropped the whole thing — measured: at that floor the run is 0
            # minutes long. At 0.005 it is the full 34 minutes; at 0.01, 32.
            # 0.005 req/s is 9 requests in the 30-minute window, which is thin
            # for a quantile on its own, and `for: 30m` is what makes it safe:
            # roughly 30 consecutive evaluations have to agree.
            #
            # VERIFIED both ways against real history, not just reasoned about.
            # Fires at 2026-08-27 09:40Z and 09:55Z (value 8.06). Returns NO
            # series at 2026-08-30 10:20Z, 2026-09-06 13:10Z and 2026-09-11
            # 07:45Z, three of the race-traffic episodes that produced false
            # criticals. The 2026-09-10 22:20Z blip does reach 2.75 s, but for
            # 3 minutes above the floor rather than 30, so `for: 30m` holds it.
            #
            # MARGIN, stated plainly: the one event this is sized against ran 34
            # minutes and `for: 30m` needs 30, so there are 4 minutes of slack.
            # A stall shorter than half an hour will not page. That was the
            # trade asked for — a 30-minute twin — and dropping `for` to 20m is
            # the one-line change if the margin ever proves too thin.
            #
            # severity=critical: a median of 8 seconds means the site does not
            # work for anybody, which is what critical is reserved for here.
            expr: |
              histogram_quantile(0.5,
                sum(rate(traefik_service_request_duration_seconds_bucket{service=~"tv-.*",protocol!~"websocket|sse"}[30m])) by (service, le)
              ) > 2
              and sum(rate(traefik_service_request_duration_seconds_count{service=~"tv-.*",protocol!~"websocket|sse"}[30m])) by (service) > 0.005
              and on() (time() - process_start_time_seconds{job="prometheus"}) > 1800
            for: 30m
            keep_firing_for: 15m
            labels:
              severity: critical
            annotations:
              summary: "tv is stalled: MEDIAN request {{ $value | printf \"%.2f\" }}s for 30m (threshold: 2s)"
              description: "Half of all requests to tv are taking over two seconds, sustained for half an hour. This is deliberately the median and not the p95: p95 for this service is dominated by 6 MB replay chunks and crosses 3s during any healthy race, which is why tv is excluded from IngressTTFBCritical. A slow median means the app itself is not answering. The known cause of this shape is a blocking call on the asyncio event loop — an NFS tree walk over /data/replays-mp4 has done it before — so check whether a conversion or ladder build is running and whether /replays/events is slow in isolation: `homelab logs query '{namespace=\"tv\"}' --since 30m` and the Gateway and Relay pods' CPU (conversions and ladder builds run as Media Jobs from `deploy/tv-control`). Compare tv's byte rate against the 32 Mbit/s uplink before assuming congestion; during the 2026-08-27 instance tv was serving 0.081 Mbit/s."
          - alert: IngressErrorRate5xxHigh
            # Rolling upgrades / pod migrations cause brief 5xx spikes that
            # clear within 1-2 min. Only persistent 5xx indicates a real
            # problem. Raised from 5m to 10m on 2026-05-18.
            # Load-test routes (`*-load-test-*`, a deliberate test from the
            # devvm, stacks/real-estate-crawler/wrongmove-load-test-window.tf)
            # are left out, as in ScrapeVolumeAnomaly and IngressTTFB. Their
            # own service is excluded by name, but every 5xx they return is
            # ALSO counted on traefik-error-pages-errorpage-service (the errors
            # middleware fetches the themed page), whose ratio is always ~100%
            # and which carries no route label. So the load-test routers' 500-504
            # (traefik_router_requests_total keeps the route) are subtracted
            # from the error-pages series. error-pages itself stays in: a
            # backend with no endpoints shows its 503s ONLY there (the frigate
            # and matrix outages of 2026-12-10/12 did; both still match).
            # Added 2026-12-19: a Wrongmove load test at 18:30-18:45 UTC put
            # 0.76 req/s of 503s on the load-test route (1.2% of 63 req/s) and
            # the same 0.76 req/s on error-pages, which fired both rules.
            expr: |
              (
                (
                  (sum(rate(traefik_service_requests_total{code=~"5..", service!~".*nextcloud.*|.*-load-test-.*"}[5m])) by (service)
                    - on(service) label_replace(sum(rate(traefik_router_requests_total{router=~".*-load-test-.*",code=~"50[0-4]"}[5m])), "service", "traefik-error-pages-errorpage-service@kubernetescrd", "", ""))
                  or sum(rate(traefik_service_requests_total{code=~"5..", service!~".*nextcloud.*|.*-load-test-.*"}[5m])) by (service)
                )
                / (
                  (sum(rate(traefik_service_requests_total{service!~".*nextcloud.*|.*-load-test-.*"}[5m])) by (service)
                    - on(service) label_replace(sum(rate(traefik_router_requests_total{router=~".*-load-test-.*",code=~"50[0-4]"}[5m])), "service", "traefik-error-pages-errorpage-service@kubernetescrd", "", ""))
                  or sum(rate(traefik_service_requests_total{service!~".*nextcloud.*|.*-load-test-.*"}[5m])) by (service)
                )
                * 100
              ) > 5
              and (
                (sum(rate(traefik_service_requests_total{service!~".*nextcloud.*|.*-load-test-.*"}[5m])) by (service)
                  - on(service) label_replace(sum(rate(traefik_router_requests_total{router=~".*-load-test-.*",code=~"50[0-4]"}[5m])), "service", "traefik-error-pages-errorpage-service@kubernetescrd", "", ""))
                or sum(rate(traefik_service_requests_total{service!~".*nextcloud.*|.*-load-test-.*"}[5m])) by (service)
              ) > 0.1
              and on() (time() - process_start_time_seconds{job="prometheus"}) > 900
            for: 10m
            labels:
              severity: critical
            annotations:
              summary: "5xx rate on {{ $labels.service }}: {{ $value | printf \"%.1f\" }}% (threshold: 5% for 10m)"
          - alert: AnubisChallengeStoreErrors
            # Anubis exposes only Go-runtime metrics on :9090 (no anubis_* /
            # challenge_* counters), so we proxy via Traefik on services whose
            # name contains `anubis`. Catches the "store: key not found" 500.
            #
            # SCOPED TO 500 ON 2026-09-11, was code=~"5..". The old form read
            # every 5xx, and the premise behind that (the only legitimate path
            # through Anubis is /.within.website/x/cmd/anubis or a redirect to
            # the upstream, both 200/3xx) stopped holding once Anubis was put in
            # front of an app that itself proxies third-party origins. tv
            # relays grey-market stream segments and returns 502 when one of them
            # fails, so its Anubis service carried 88 502s in 24h with the app
            # log showing `Upstream segment returned HTTP 403 for
            # https://love.old-snowflake-b051.workers.dev/p/...` while sibling
            # sources answered 200 in the same second. Each one fired a critical
            # that keep_firing_for then held for an hour.
            #
            # The status code separates the two cleanly. Measured over 7 days:
            #   f1-stream-anubis            500:   0    502: 876
            #   forgejo-anubis              500:  39    502:   6
            #   website-anubis-blog         500:  21    502:   0
            #   realestate-crawler-anubis   500:   2    502:   0
            #   homepage-anubis             500:   1    502:   0
            #   kms-anubis                  500:   0    502:   0
            # So 500 keeps the store-error coverage this alert exists for and
            # drops every proxied-upstream failure. Upstream relay health is
            # covered by TvRelayUpstreamFailing instead.
            #
            # Not yet characterised: forgejo's 39 and the blog's 21 500s over
            # those 7 days. No "store" error appears in either pod's log for the
            # same window, so they are something else and still page as before.
            expr: |
              sum(rate(traefik_service_requests_total{service=~".*anubis.*",code="500"}[5m])) by (service) > 0
              and on() (time() - process_start_time_seconds{job="prometheus"}) > 900
            for: 5m
            # keep_firing_for: `> 0` on a 5m rate means a single 5xx fires the
            # alert and it clears as soon as that sample ages out — 7 fire/resolve
            # pairs in 7 days, median firing 2m, shortest 60s (measured
            # 2026-08-10). Held open so an error burst is one critical alert.
            keep_firing_for: 1h
            labels:
              severity: critical
            annotations:
              summary: "Anubis service {{ $labels.service }} returning 500 ({{ $value | printf \"%.2f\" }} req/s) — likely challenge-store error"
      - name: "Networking & Access"
        rules:
          - alert: CloudflaredDown
            expr: (kube_deployment_status_replicas_available{namespace="cloudflared", deployment="cloudflared"} or on() vector(0)) < 1
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "Cloudflared tunnel down — external access via Cloudflare broken"
          - alert: CloudflaredDegraded
            expr: |
              (
                kube_deployment_spec_replicas{namespace="cloudflared", deployment="cloudflared"}
                - on(namespace, deployment) kube_deployment_status_replicas_available{namespace="cloudflared", deployment="cloudflared"}
              ) > 0
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Cloudflared: {{ $value | printf \"%.0f\" }} replica(s) unavailable"
          - alert: MetalLBSpeakerDown
            # kubelet restart during k8s upgrade briefly takes the speaker
            # pod down; typical recovery is 30-45s. The full drain+kubeadm+
            # apt+kubelet-restart+uncordon cycle in the chain's worker phase
            # can take a single node out of MetalLB rotation for 5-7 min in
            # the worst case (depending on PDB stickiness). 10m suppresses
            # those upgrade-induced blips while still catching genuine
            # speaker-down conditions.
            # Reverted from 2m → 10m on 2026-05-23 after node4 upgrade
            # tripped it mid-soak and aborted the chain. Previous value was
            # 5m (set 2026-05-18) which was already correct; a brief patch
            # had tightened it.
            expr: |
              (
                kube_daemonset_status_desired_number_scheduled{namespace="metallb-system", daemonset="metallb-speaker"}
                - on(namespace, daemonset) kube_daemonset_status_number_ready{namespace="metallb-system", daemonset="metallb-speaker"}
              ) > 0
            for: 10m
            labels:
              severity: critical
            annotations:
              summary: "MetalLB speaker: {{ $value | printf \"%.0f\" }} pod(s) missing"
          - alert: MetalLBControllerDown
            expr: (kube_deployment_status_replicas_available{namespace="metallb-system", deployment="metallb-controller"} or on() vector(0)) < 1
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "MetalLB controller down — no LoadBalancer IP management"
          - alert: TechnitiumDNSDown
            expr: |
              (kube_deployment_status_replicas_available{namespace="technitium", deployment="technitium"} or on() vector(0))
              + (kube_deployment_status_replicas_available{namespace="technitium", deployment="technitium-secondary"} or on() vector(0))
              < 1
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "Both Technitium DNS instances down — internal DNS broken"
      - name: "Storage Drivers"
        rules:
          - alert: NFSCSIControllerDown
            expr: (kube_deployment_status_replicas_available{namespace="nfs-csi", deployment="csi-nfs-controller"} or on() vector(0)) < 1
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: "NFS CSI controller down — new NFS volume provisioning broken"
          # ISCSICSIControllerDown alert removed — democratic-csi replaced by proxmox-csi (2026-04-05)
          - alert: NFSCSINodeDown
            expr: kube_daemonset_status_number_unavailable{namespace="nfs-csi", daemonset="csi-nfs-node"} > 0
            for: 10m
            labels:
              severity: critical
            annotations:
              summary: "{{ $value }} NFS CSI node pod(s) unavailable — NFS mounts will fail on affected nodes"
          - alert: NFSMountFailures
            expr: |
              count(kube_pod_container_status_waiting_reason{reason="ContainerCreating"} == 1) > 5
              and on()
              count(kube_pod_container_status_waiting_reason{reason="ContainerCreating"} == 1) > 2 * count(kube_pod_container_status_waiting_reason{reason="ContainerCreating"} offset 10m == 1 or on() vector(0))
            for: 10m
            labels:
              severity: critical
            annotations:
              summary: ">5 pods stuck in ContainerCreating with sudden increase — possible NFS or storage outage"
          - alert: NFSHighRPCRetransmissions
            expr: |
              sum by (instance) (rate(node_nfs_rpc_retransmissions_total[5m])) > 5
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Node {{ $labels.instance }}: NFS RPC retransmission rate {{ $value | printf \"%.1f\" }}/s — NFS server (192.168.1.127) may be degraded or unreachable"
          # Proxmox CSI block-volume capacity (since 2026-11-09). Every worker
          # advertises max-volume-attachments=20 (stacks/proxmox-csi,
          # local.max_volume_attachments) and the scheduler enforces it, so a
          # full node is safe: pods go to other nodes. What matters is cluster
          # headroom with one node down, the case of a kured drain or a lost VM.
          # The 20 below must match that local. Preemption cannot free a slot
          # (kube-scheduler counts live VolumeAttachments), so headroom is the
          # only guard. Memory for one node down is ClusterCannotTolerateNonGpuNodeLoss
          # in the capacity group. Design notes:
          # docs/plans/2026-11-09-volume-aware-scheduling-design.md.
          - alert: BlockVolumeHeadroomLow
            expr: |
              count(kube_volumeattachment_info{attacher="csi.proxmox.sinextra.dev"})
                > 0.8 * 20 * (count(kube_node_info{node=~"k8s-node.*"}) - 1)
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "{{ $value }} block volumes attached: above 80% of what the workers hold with one node down"
              description: "Each worker takes 20 proxmox-csi volumes. Past this line a node drain or loss can leave volume pods Pending with 'exceed max volume count'. Free slots by moving databases to the shared Postgres or MySQL or plain files to NFS (docs/research/2026-11-09-block-volume-db-consolidation.md), or add a worker."
          - alert: NodeBlockVolumesOverCap
            expr: count by (node) (kube_volumeattachment_info{attacher="csi.proxmox.sinextra.dev"}) > 20
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.node }}: {{ $value }} block volumes attached, above the cap of 20"
              description: "The scheduler should never place more than 20. Above it means ghost attachments or pods placed before the cap changed. Compare 'qm config' with VolumeAttachments (healthcheck #47) and move a volume pod off the node."
      - name: "Application Health"
        rules:
          - alert: NotifyPipeDown
            # stacks/notify: the adapter Alertmanager posts every alert to, or
            # apprise-api behind it. While either is down no alert reaches
            # anyone, so this also goes straight to #alerts (slack-fallback).
            expr: |
              (max(up{job="kubernetes-service-endpoints", namespace="notify", service="notify-adapter"}) or on() vector(0)) < 1
              or (max(kube_deployment_status_replicas_available{namespace="notify", deployment="apprise"}) or on() vector(0)) < 1
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "The notify pipe (notify-adapter or apprise in namespace notify) has been down for 10m: alerts are not reaching anyone except through #alerts directly"
          - alert: NotifyDeliveryFailing
            # result="failed": a Channel refused the Notification (a wrong HA
            # notify service, an expired HA token, SMTP refused, a Slack error)
            # or the adapter crashed. A send that may work later (Slack timeout,
            # Apprise or Authentik down) answers 503 and counts as
            # result="retry", not "failed": until 2026-12-22 it counted as
            # failed, and one Slack timeout during a WAN blip that Alertmanager's
            # retry delivered 3 s later fired this alert. A send that keeps
            # failing until Alertmanager gives up lands in the second half,
            # Alertmanager's own failed posts to the adapter.
            # Runbook: docs/runbooks/notify-pipe.md.
            expr: |
              sum(increase(notify_notifications_total{result="failed"}[30m])) > 0
              or sum(increase(alertmanager_notifications_failed_total{integration="webhook"}[30m])) > 0
            for: 1m
            labels:
              severity: warning
            annotations:
              summary: "The notify pipe failed to deliver a Notification in the last 30m: check `kubectl -n notify logs deploy/notify-adapter` and docs/runbooks/notify-pipe.md"
          - alert: AlertFixerPollStale
            # The alert fixer in claude-agent-service polls Prometheus, Loki and
            # Alertmanager every 2 minutes (docs/architecture/alert-fixer.md).
            # No successful poll for 15 minutes while its pod is up means no
            # alert reaches an agent. The fixer never handles AlertFixer*
            # alerts itself, so these two reach people only through the notify
            # pipe.
            expr: |
              (time() - max(alert_fixer_last_poll_success_timestamp_seconds)) > 900
              and on() max(kube_deployment_status_replicas_available{namespace="claude-agent", deployment="claude-agent-service"}) >= 1
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "The alert fixer has not polled alerts successfully for over 15m: check `kubectl -n claude-agent logs deploy/claude-agent-service | grep alert_fixer` and docs/architecture/alert-fixer.md"
          - alert: AlertFixerBacklogStuck
            # Alerts are ready for a run (queued and past any backoff) and no agent run
            # has started for 4 hours.
            # A run lasts at most 3 h, so 4 h means dispatch is stuck: a run the
            # fixer lost, an issue fixer run holding infra for hours, or a bug.
            expr: |
              max(alert_fixer_ready_alerts) > 0
              and on() (time() - max(alert_fixer_last_run_start_timestamp_seconds)) > 4 * 3600
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "{{ $value }} alerts wait for the alert fixer, and no agent run started in 4h: check `python -m app.alert_fixer show` in the claude-agent-service pod and docs/architecture/alert-fixer.md"
          - alert: ClickHouseDown
            # ClickHouse (rybbit analytics event store) exposes its built-in
            # Prometheus endpoint since 2026-10-10. `or on() vector(0)` makes a
            # missing pod (no series at all) count as down too. One series, so
            # at most one notification.
            expr: (max(up{job="kubernetes-pods", namespace="rybbit", app="clickhouse"}) or on() vector(0)) < 1
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "ClickHouse in rybbit has been unreachable for 10m — Rybbit analytics ingestion and dashboards are failing"
          - alert: EventPipelineDown
            # Vector in rybbit (ADR-0041, docs/runbooks/product-analytics.md).
            # While it is down, SDKs retry and then drop events; nothing else
            # notices, because browsers still load the Rybbit script.
            expr: (max(up{job="kubernetes-pods", namespace="rybbit", app="event-pipeline"}) or on() vector(0)) < 1
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Event pipeline (Vector) in rybbit has been unreachable for 10m: SDK product events are not being accepted"
          - alert: EventPipelineDeliveryErrors
            # A sink that fails a request drops it (Rybbit answers 4xx to a
            # payload it rejects). events_raw keeps the event when only Rybbit
            # fails, so a gap can be replayed (runbook, "Replay events").
            expr: sum by (component_id) (increase(vector_component_errors_total{namespace="rybbit", component_id=~"rybbit_track|rybbit_identify|raw_events"}[30m])) > 0
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Event pipeline sink {{ $labels.component_id }} failed requests in the last 30m"
          - alert: NetsecVectorDown
            # The netsec Vector (stacks/netsec, docs/runbooks/network-ids.md).
            # While it is down, NetFlow records and Suricata events are lost:
            # the goflow2 sidecar drops when its buffer fills.
            expr: (max(up{job="kubernetes-pods", namespace="netsec", app="netsec-vector"}) or on() vector(0)) < 1
            for: 10m
            labels:
              severity: warning
              lane: security
            annotations:
              summary: "netsec Vector has been unreachable for 10m: network IDS data is not reaching ClickHouse"
          - alert: NetsecSinkErrors
            expr: sum by (component_id) (increase(vector_component_errors_total{namespace="netsec", component_id=~"flows_ch|eve_ch"}[30m])) > 0
            for: 5m
            labels:
              severity: warning
              lane: security
            annotations:
              summary: "netsec Vector sink {{ $labels.component_id }} failed ClickHouse writes in the last 30m"
          - alert: NetsecFlowsStale
            # OPNsense exports ~100 flows/s, so 30 minutes with no row written to
            # netsec.flows means goflow2, its sidecar or the sink is stuck.
            expr: (sum(increase(vector_component_sent_events_total{namespace="netsec", component_id="flows_ch"}[30m])) or on() vector(0)) == 0
            for: 5m
            labels:
              severity: warning
              lane: security
            annotations:
              summary: "No NetFlow rows written to netsec.flows for 30m"
          - alert: NetsecHaproxyStale
            # HAProxy on OPNsense logs every connection to the mail ports, about
            # 150-240 an hour on 2026-11-11, and the mailserver's own health probes
            # keep it above zero. An hour with no row written to netsec.haproxy
            # means the log-format, syslog-ng's netsec-haproxy.conf or the sink is
            # stuck (docs/runbooks/network-ids.md).
            expr: (sum(increase(vector_component_sent_events_total{namespace="netsec", component_id="haproxy_ch"}[1h])) or on() vector(0)) == 0
            for: 10m
            labels:
              severity: warning
              lane: security
            annotations:
              summary: "No HAProxy mail connections written to netsec.haproxy for 1h"
          - alert: NetsecTechnitiumStale
            # netsec-technitium (stacks/netsec) copies Technitium's Postgres query
            # log every 15 minutes and pushes the newest copied row's time. Sofia
            # makes hundreds of lookups a minute, so 30 minutes without a newer
            # row (two missed runs) means the job, Postgres logging or ClickHouse is stuck
            # (docs/runbooks/network-ids.md, "Technitium query log").
            expr: (time() - max(netsec_technitium_newest_row_timestamp)) > 1800 or absent(netsec_technitium_newest_row_timestamp)
            for: 15m
            labels:
              severity: warning
              lane: security
            annotations:
              summary: "No new Technitium lookups copied to netsec.technitium for 30m"
          - alert: NetsecAghStale
            # netsec-agh (stacks/netsec) copies the Sofia Flint's AdGuard Home
            # query log into netsec.technitium every minute; AGH answers the
            # household since 2026-12-26 and keeps its log in memory only. The
            # quietest 15 minutes of household lookups in 7 days of Dec 2026 held
            # 204 at the 1st percentile, so 15 minutes without a newer row while
            # AGH is on, or 15 minutes without a finished run, means the
            # collector, its SSH login to the Flint, AGH or ClickHouse is stuck,
            # and lookups are being lost from AGH's ring
            # (docs/runbooks/network-ids.md, "AdGuard Home query log").
            expr: |
              ((time() - max(netsec_agh_newest_row_timestamp)) > 900 and on() max(netsec_agh_enabled) == 1)
              or (time() - max(netsec_agh_pull_last_success_timestamp)) > 900
              or absent(netsec_agh_pull_last_success_timestamp)
            for: 10m
            labels:
              severity: warning
              lane: security
            annotations:
              summary: "No new Sofia household lookups copied from AdGuard Home to netsec for 15m"
          - alert: NetsecAghEntriesLost
            # netsec-agh found AdGuard Home's in-memory ring already past the
            # last stored lookup: entries were lost because the ring
            # (querylog size_memory) holds less than a minute or two of
            # lookups, or AGH restarted. Gaps from before the collector's own
            # start are not counted.
            expr: increase(netsec_agh_gaps_total[1h]) > 0
            labels:
              severity: info
              lane: security
            annotations:
              summary: "AdGuard Home's query log dropped Sofia lookups before netsec-agh read them; raise querylog size_memory on the Flint"
          - alert: NetsecLondonStale
            # london-netify on the London Flint posts connections, per-app bytes
            # and DNS lookups (hundreds a minute each). 30 minutes with no row
            # written for one of them means its shipper, netifyd or the Vector
            # source is stuck (docs/runbooks/network-ids.md, "London DPI").
            # A tunnel outage has its own alert, LondonTunnelDown.
            expr: |
              (
                sum by (component_id) (increase(vector_component_sent_events_total{namespace="netsec", component_id=~"london_(flows|apps|dns)_ch"}[30m])) == 0
                or (count(vector_component_sent_events_total{namespace="netsec", component_id=~"london_(flows|apps|dns)_ch"}) or on() vector(0)) < 3
              ) unless on() (probe_success{job="london-flint-icmp"} == 0)
            for: 15m
            labels:
              severity: warning
              lane: security
            annotations:
              summary: "No London {{ $labels.component_id }} rows written to netsec for 30m"
          - alert: NetsecEveStale
            # Suricata's eve-meta.json carries every DNS response crossing VLAN 10
            # and 20, so 30 minutes with no row written to netsec.eve means
            # Suricata, syslog-ng's tail on OPNsense (netsec-eve.conf) or the sink
            # is stuck (docs/runbooks/network-ids.md).
            expr: (sum(increase(vector_component_sent_events_total{namespace="netsec", component_id="eve_ch"}[30m])) or on() vector(0)) == 0
            for: 5m
            labels:
              severity: warning
              lane: security
            annotations:
              summary: "No Suricata events written to netsec.eve for 30m"
          - alert: NetsecDnsStale
            # Pods resolve external names all the time (~67 queries/s cluster
            # wide, a share of them outside cluster.local), so 30 minutes with no
            # row in netsec.dns_queries means node-local-dns lost its log line
            # (stacks/nodelocal-dns), the Alloy route or the sink is stuck.
            expr: (sum(increase(vector_component_sent_events_total{namespace="netsec", component_id="dns_ch"}[30m])) or on() vector(0)) == 0
            for: 5m
            labels:
              severity: warning
              lane: security
            annotations:
              summary: "No pod DNS queries written to netsec.dns_queries for 30m"
          - alert: NetsecTetragonStale
            # Pods start processes and reach the internet every minute, so 30
            # minutes with no row in netsec.tetragon means Tetragon, its
            # export-stdout sidecar, the Alloy route or the sink is stuck
            # (stacks/tetragon, docs/runbooks/network-ids.md "Tetragon").
            expr: (sum(increase(vector_component_sent_events_total{namespace="netsec", component_id="tetragon_ch"}[30m])) or on() vector(0)) == 0
            for: 5m
            labels:
              severity: warning
              lane: security
            annotations:
              summary: "No Tetragon events written to netsec.tetragon for 30m"
          - alert: TetragonNotReady
            # A node without a ready Tetragon agent records nothing. Agents on an
            # Opportunistic worker do not count (record
            # opportunistic_node:daemonset_pods_not_ready:count), same as
            # DaemonSetMissingPods.
            expr: |
              (
                kube_daemonset_status_desired_number_scheduled{namespace="tetragon", daemonset="tetragon"}
                - on(namespace, daemonset) kube_daemonset_status_number_ready{namespace="tetragon", daemonset="tetragon"}
                - on(namespace, daemonset) (
                    opportunistic_node:daemonset_pods_not_ready:count{namespace="tetragon", daemonset="tetragon"}
                    or on(namespace, daemonset) (kube_daemonset_status_desired_number_scheduled{namespace="tetragon", daemonset="tetragon"} * 0)
                  )
              ) > 0
            for: 15m
            labels:
              severity: warning
              lane: security
            annotations:
              summary: "Tetragon has fewer ready agents than nodes scheduled for 15m"
          - alert: SuricataCaptureMetricsMissing
            # netsec-suricata-metrics (cron on OPNsense, tasks/opnsense/suricata.yml)
            # writes the capture counters below; without them SuricataCaptureDrops
            # cannot fire.
            expr: absent(netsec_suricata_capture_kernel_packets_total{job="opnsense-node"})
            for: 30m
            labels:
              severity: warning
              lane: security
            annotations:
              summary: "OPNsense stopped reporting Suricata capture metrics for 30m"
          - alert: SuricataCaptureDrops
            # Suricata on OPNsense (IDS, VLAN 10 + 20) missed more than 1% of the
            # packets it should have inspected over the last hour: blind spots, not
            # dropped traffic. Counters come from netsec-suricata-metrics (cron on
            # OPNsense, stats.log every 5 minutes). Before the 32 MB capture buffer
            # and stream bypass (2026-11-11) bursts of video reached 26%.
            # Runbook: docs/runbooks/opnsense.md, "Suricata tuning".
            expr: (sum(increase(netsec_suricata_capture_kernel_drops_total{job="opnsense-node"}[1h])) / sum(increase(netsec_suricata_capture_kernel_packets_total{job="opnsense-node"}[1h]))) > 0.01
            for: 15m
            labels:
              severity: warning
              lane: security
            annotations:
              summary: "Suricata on OPNsense missed {{ $value | humanizePercentage }} of packets over the last hour"
              description: "Capture buffer overflow or CPU saturation; see docs/runbooks/opnsense.md, Suricata tuning."
          - alert: OPNsenseMemoryLow
            # The edge firewall VM has 8 GB and a 2 GB swap file (tasks/opnsense/
            # swap.yml, 2026-11-11). Suricata holds about 3.8 GB and a rule reload
            # briefly needs about 1 GB more. Free + inactive + cache is what the
            # FreeBSD kernel can hand out without swapping; under 512 MiB for 10m
            # means swap is carrying the box. Runbook: docs/runbooks/opnsense.md.
            expr: sum(node_memory_free_bytes{job="opnsense-node"} + node_memory_inactive_bytes{job="opnsense-node"} + node_memory_cache_bytes{job="opnsense-node"}) < 512 * 1024 * 1024
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "OPNsense has {{ $value | humanize1024 }}B of memory left without swapping"
              description: "Check Suricata's size (top -o res on the firewall) and the ruleset count; see docs/runbooks/opnsense.md, Suricata tuning."
          - alert: OPNsenseSwapHeavy
            # FreeBSD moves idle pages (Suricata's, up for weeks) to swap and
            # keeps them there until they are touched again, so swap in use only
            # climbs. That is not pressure; reading swap back is. Over 14 days to
            # 2026-12-15 the hourly peak was under 300 KiB/s except on 12-08, when
            # the 2 GB file was full (3.7 MiB/s).
            expr: max(rate(node_memory_swap_in_bytes_total{job="opnsense-node"}[10m])) > 1024 * 1024
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "OPNsense reads {{ $value | humanize1024 }}B/s back from swap"
              description: "The firewall's working set no longer fits in its 8 GB: check Suricata and tailscaled resident sizes (top -o res); see docs/runbooks/opnsense.md."
          - alert: OPNsenseSwapNearlyFull
            expr: max(node_memory_swap_used_bytes{job="opnsense-node"} / node_memory_swap_size_bytes{job="opnsense-node"}) > 0.75
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "OPNsense swap is {{ $value | humanizePercentage }} full"
              description: "Swap fills with idle pages over weeks; restarting Suricata empties it. See docs/runbooks/opnsense.md."
          - alert: LangfuseDown
            # The Session viewer (stacks/langfuse, ADR-0057, spec 006
            # ops.monitored): web, worker and its Valkey must each have a ready
            # replica. While it is down, sessions still end normally and stay
            # in the Session store; the backfill can load the missing ones.
            expr: (count(kube_deployment_status_replicas_available{namespace="langfuse", deployment=~"langfuse-web|langfuse-worker|langfuse-valkey"} >= 1) or on() vector(0)) < 3
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Langfuse (Session viewer) has had a deployment without a ready replica for 15m"
              description: "Check `kubectl -n langfuse get pods` and the web logs; its stores are the claude-sessions ClickHouse, the shared Postgres and the langfuse Garage bucket."
          - alert: ClaudeSessionsDBDown
            # The claude-sessions ClickHouse (ADR-0039). While it is down the
            # devvm ingest timer fails and keeps its offsets, so nothing is
            # lost; ClaudeSessionsIngestStale fires after 3 h as well.
            expr: (max(up{job="kubernetes-pods", namespace="claude-sessions", app="clickhouse"}) or on() vector(0)) < 1
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Claude session store (ClickHouse) has been unreachable for 10m"
          - alert: ClaudeSessionsIngestStale
            # Written by `homelab claude-sessions ingest` (claude-sessions-ingest.timer,
            # hourly) to the devvm node_exporter textfile. The timestamp only
            # moves on a run with no database error. 2.5 h lets one hourly run
            # fail without firing; two in a row fire. Local transcripts are kept
            # 180 days, so a long gap still loses nothing once it is fixed.
            expr: |
              (time() - max(claude_sessions_ingest_last_success_timestamp_seconds{job="devvm"})) > 9000
              or absent(claude_sessions_ingest_last_success_timestamp_seconds{job="devvm"})
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "Claude session ingest on the devvm has not succeeded for over 2.5 hours"
              description: "Check `journalctl -u claude-sessions-ingest` on the devvm and the claude-sessions ClickHouse. Offsets are kept, so the next good run catches up."
          - alert: ClaudeSessionsUserWaitingForRestore
            # The same textfile. On a rebuilt devvm the ingest skips a user
            # until t3-provision-users' `restore --rebuild` has put their
            # stored ~/.claude back (claude_sessions_rebuild.go). A user stuck
            # here has new sessions that never reach the store and would be
            # lost at the next rebuild.
            expr: max(claude_sessions_ingest_users_waiting_for_restore{job="devvm"}) > 0
            for: 2h
            labels:
              severity: warning
            annotations:
              summary: "{{ $value }} devvm user(s) wait for their agent state restore, so their sessions are not stored"
              description: "Check `journalctl -u t3-provision-users | grep 'restore'` on the devvm. Runbook: docs/runbooks/restore-claude-sessions.md."
          - alert: ClaudeSessionsMCPSecretsUncaptured
            # The same textfile. MCP server secrets (headers, env keys, the
            # ha URL path) are kept in Vault only by a manual `mcp-secrets
            # capture`; the ingest compares the live entries with the digests
            # that capture recorded. A count here is a secret a rebuild would
            # lose or put back stale.
            expr: max(claude_sessions_ingest_mcp_entries_uncaptured{job="devvm"}) > 0
            for: 6h
            labels:
              severity: warning
            annotations:
              summary: "{{ $value }} devvm MCP server entries hold secrets not captured to Vault"
              description: "`journalctl -u claude-sessions-ingest | grep WARN` on the devvm names the user and entries; run `homelab claude-sessions mcp-secrets capture --user <user>` (docs/runbooks/devvm-credentials.md, MCP server secrets)."
          - alert: ClaudeSessionsMCPSecretsUnfilled
            # The same textfile. The other half: entries the capture record
            # names that the live files lack or hold redacted. After a
            # rebuild that is a fill that never ran (no admin provisioning
            # pass) or could not put an entry back, so those MCP servers
            # stay broken; on the live box, a server dropped since capture.
            expr: max(claude_sessions_ingest_mcp_entries_unfilled{job="devvm"}) > 0
            for: 6h
            labels:
              severity: warning
            annotations:
              summary: "{{ $value }} captured devvm MCP server entries are missing their secrets"
              description: "`journalctl -u claude-sessions-ingest | grep WARN` on the devvm names the user and entries. After a rebuild run `homelab claude-sessions mcp-secrets fill --user <user>` with an admin token, or add the entry back by hand; if it was removed on purpose, run `mcp-secrets capture --user <user>` (docs/runbooks/devvm-credentials.md, MCP server secrets)."
          - alert: MailServerDown
            expr: (kube_deployment_status_replicas_available{namespace="mailserver", deployment="mailserver"} or on() vector(0)) < 1
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Mail server has no available replicas - mail may not be received"
          # Note: no BankSyncFailing alert — GoCardless enforces per-account
          # PSD2 quotas (4 successful pulls per account per 24h). Manual UI
          # syncs consume the same quota, so the nightly cron routinely hits
          # rate-limits without any real outage. Alert only on staleness.
          - alert: BankSyncStale
            expr: (time() - bank_sync_last_success_timestamp) > 172800
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "Bank sync (instance {{ $labels.instance }}): NO account has synced in over 48h. Likely a real outage — check CronJob, http-api logs, and GoCardless re-auth."
          - alert: BankSyncAccountStale
            expr: (time() - bank_sync_account_last_success_timestamp) > 259200
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "Bank sync (instance {{ $labels.instance }}): account {{ $labels.account }} has not synced in over 72h. GoCardless requisition may have expired — re-link in Settings → Bank Sync."
          # Both alerts above only detect ABSENCE of syncing. From 2024-12 to
          # 2026-08-16 the bank sync ran nightly, returned HTTP 200 for every
          # account, and kept these two green while re-importing the same
          # transactions every night (a rule with a `set account` action moved
          # each imported row out of the account being synced, and Actual's
          # dedupe is scoped to that account). ~93% of rows created per run were
          # duplicates. These two alert on the CORRECTNESS of the import instead.
          # `delta`, not `increase`: this is a Pushgateway gauge that DROPS when
          # duplicates are cleaned up, and increase() reads a drop as a counter
          # reset and extrapolates — firing precisely when a cleanup succeeds.
          - alert: BankSyncDuplicateImports
            expr: delta(bank_sync_excess_imported_rows[25h]) > 20
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "Bank sync (instance {{ $labels.instance }}): duplicate transaction rows grew by more than 20 in 24h. A rule with a `set account` action breaks import dedupe — see docs/runbooks/actualbudget-bank-sync.md."
          - alert: BankSyncDupCheckFailing
            expr: bank_sync_dupcheck_success == 0
            for: 26h
            labels:
              severity: info
            annotations:
              summary: "Bank sync (instance {{ $labels.instance }}): the duplicate-import check did not complete. The run-query endpoint is experimental upstream and may have changed. NOTE this cannot fire when the job dies before pushing at all — BankSyncStale covers that case."
          # The nightly run takes 30-95s. A run that takes minutes means the
          # http-api is on the slow downloadBudget path (see the CronJob comment
          # in stacks/actualbudget/factory/main.tf). Before 2026-08-16 neither
          # curl had a timeout and a wedged run sat Running until the next day's
          # schedule replaced it, silently losing a day's sync while the
          # pushgateway still showed the previous run's success.
          # A PSD2 consent lasts 90 days and renewing one needs the account
          # holder's own bank MFA, so this is the one bank-sync alert that has to
          # arrive BEFORE the failure. On 2026-07-18..07-24 anca's consents expired
          # and the nightly job wrote nothing for seven nights; BankSyncStale
          # reported it 48h in and nothing had warned. 14 days covers two weekends,
          # which is what re-authorising three banks by phone realistically needs.
          # Since 2026-12-11 new links get 730-day consents, and the
          # bank-reconfirm-<user> CronJob renews them every 90 days from 14 days
          # out (series with action="reconfirm"). Those alert at 10 days, so this
          # fires only after four nights of failed reconfirmation.
          - alert: BankSyncConsentExpiring
            expr: |
              (
                (bank_sync_consent_expiry_timestamp{action!="reconfirm"} - time()) < 1209600
                or
                (bank_sync_consent_expiry_timestamp{action="reconfirm"} - time()) < 864000
              ) > 0
            for: 6h
            labels:
              severity: warning
            annotations:
              summary: "Bank sync ({{ $labels.job }}): {{ $labels.institution }} consent expires in {{ $value | humanizeDuration }}. {{ if eq $labels.action \"reconfirm\" }}The bank-reconfirm CronJob did not reconfirm it: read its last job log, which holds the reconfirmation link to open by hand (docs/runbooks/actualbudget-bank-sync.md).{{ else }}Re-authorise in Actual: Settings -> Bank Sync -> the account -> re-link, which needs the account holder's bank login and MFA.{{ end }}"
          # Separate from the warning because the remedy is the same but the state is
          # not: past expiry the nightly import returns ITEM_ERROR and no transaction
          # arrives at all, so this is the one that should wake somebody.
          - alert: BankSyncConsentExpired
            expr: (bank_sync_consent_expiry_timestamp - time()) <= 0
            for: 1h
            labels:
              severity: critical
            annotations:
              summary: "Bank sync ({{ $labels.job }}): {{ $labels.institution }} consent HAS EXPIRED. Imports for its accounts are dead until {{ if eq $labels.action \"reconfirm\" }}it is reconfirmed, possible for 14 days after the deadline: open the link from the last bank-reconfirm job log (docs/runbooks/actualbudget-bank-sync.md).{{ else }}it is re-authorised by hand in Actual.{{ end }}"
          # The check needs a GoCardless API credential that lives in each Actual
          # server's own account.sqlite and is copied into secret/actualbudget.
          # Rotating it in the web UI without updating Vault lands here rather than
          # silently leaving the two alerts above with no series to evaluate.
          # bank-reconfirm-<user> could not finish: GoCardless refused, or the
          # reconfirmation page changed and the button press did not register.
          # The job log holds the page text and a link to open by hand.
          - alert: BankReconfirmFailing
            expr: bank_reconfirm_success == 0
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "Bank consent reconfirmation ({{ $labels.job }}) failed. Read the last job log in namespace actualbudget; docs/runbooks/actualbudget-bank-sync.md, Consent reconfirmation."
          # Every bank link made after the actual-server start-up patch went live
          # should carry the reconfirmation flag. One without it means an
          # actual-server upgrade moved the patch anchors.
          - alert: BankSyncConsentNotReconfirmable
            expr: bank_sync_consent_not_reconfirmable == 1
            for: 1h
            labels:
              severity: info
            annotations:
              summary: "Bank sync ({{ $labels.job }}): {{ $labels.institution }} was linked with a 90-day consent. The actual-server start-up patch did not apply; check the server log for 'reconfirmation patch' and stacks/actualbudget/factory/reconfirm/patch-actual.sh."
          - alert: BankSyncConsentCheckFailing
            expr: bank_sync_consent_check_success == 0
            for: 26h
            labels:
              severity: info
            annotations:
              summary: "Bank sync ({{ $labels.instance }}): the GoCardless consent-expiry check did not complete, so consent expiry is currently unmonitored for this instance. Usually a stale gocardless_secret_id/_key in secret/actualbudget."
          - alert: BankSyncSlow
            expr: bank_sync_duration_seconds > 300
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Bank sync (instance {{ $labels.instance }}) took {{ $value }}s (normal is 30-95s). Check the http-api for the slow budget-download path."
          - alert: EmailRoundtripFailing
            expr: email_roundtrip_success{job="email-roundtrip-monitor"} == 0
            for: 60m
            labels:
              severity: warning
            annotations:
              summary: "Email round-trip probe failing. Check MX DNS, Postfix, Mailgun API, and IMAP."
          - alert: EmailRoundtripStale
            expr: (time() - email_roundtrip_last_success_timestamp{job="email-roundtrip-monitor"}) > 3600
            for: 20m
            labels:
              severity: warning
            annotations:
              summary: "Email round-trip probe has not succeeded in >60 min"
          - alert: EmailRoundtripNeverRun
            expr: absent(email_roundtrip_success{job="email-roundtrip-monitor"})
            for: 60m
            labels:
              severity: warning
            annotations:
              summary: "Email round-trip monitor never reported - check CronJob in mailserver namespace"
          - alert: ShareLinkGeoStale
            # Daily job; >49h without success = two missed runs. Counters
            # (Loki recording rules) are unaffected — only the geo/unique-IP
            # gauges freeze at their last values while this fires.
            expr: (time() - share_link_geo_last_success_timestamp) > 176400
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "share-link-geo CronJob (monitoring ns) hasn't succeeded in >49h — geo/unique-IP share-link gauges are stale"
          - alert: T3ProbeLegDown
            expr: t3probe_connected{job="t3-probe"} == 0
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "A t3 path-probe leg has been down >5m (leg label says which)"
              description: "cloudflare-only = Cloudflare/WAN segment; cloudflare+internal = Traefik/dispatch/devvm; t3serve = the serve process. See docs/runbooks/t3-drop-attribution.md."
          - alert: T3ProbeDropBurst
            expr: increase(t3probe_disconnects_total{job="t3-probe"}[15m]) > 6
            for: 1m
            labels:
              severity: warning
            annotations:
              summary: "A t3 path-probe leg is dropping repeatedly (>6 in 15m; see leg/reason labels)"
              description: "Users on the same segment are seeing 'disconnected, reconnecting' at this rate. Compare legs to attribute; correlate with devvm node_pressure_* metrics."
          # Rewired 2026-08-16 from the viktorbarzin-apex-probe CronJob's pushed gauge
          # to a blackbox dns_apex scrape. probe_success is 0 when Technitium answers
          # with anything other than the live Traefik LB IP, AND when it fails to
          # answer at all — both are the same emergency from a caller's point of view.
          # The former ProbeStale / ProbeNeverRun pair are gone: a scrape target that
          # stops reporting shows up as `up == 0` below rather than as a stale push.
          - alert: ViktorBarzinApexDrift
            expr: probe_success{job="apex-dns"} == 0
            for: 10m
            labels:
              severity: critical
            annotations:
              summary: "viktorbarzin.me apex is not resolving to 10.0.20.203 via Technitium"
              description: "Technitium serves the split-horizon apex that ~80 *.viktorbarzin.me CNAMEs resolve through. If it is wrong or unanswered, every internal service (auth, vault, immich, ha-sofia, ...) breaks and fresh image pulls degrade to the public hairpin. Check the Technitium primary zone A record, and that Traefik's LB IP is still 10.0.20.203 — if the LB moved, update the dns_apex module regexp too."
          - alert: ViktorBarzinApexProbeDown
            expr: up{job="apex-dns"} == 0
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "apex DNS canary is not being scraped"
              description: "blackbox-exporter is not answering the apex-dns probe, so apex drift would now go undetected. Check the blackbox-exporter deployment in the monitoring namespace."
          - alert: ClaudeOAuthTokenExpiringSoon
            expr: (claude_oauth_token_expiry_timestamp{job="claude-oauth-expiry-monitor"} - time()) < (30 * 86400)
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "Claude OAuth token {{ $labels.path }} expires in <30 days"
              description: "Run `claude setup-token` to mint a new 1-year token and update the corresponding Vault path + mint_epoch in stacks/claude-agent-service/main.tf."
          - alert: ClaudeOAuthTokenCritical
            expr: (claude_oauth_token_expiry_timestamp{job="claude-oauth-expiry-monitor"} - time()) < (7 * 86400)
            for: 10m
            labels:
              severity: critical
            annotations:
              summary: "Claude OAuth token {{ $labels.path }} expires in <7 days — rotate NOW"
              description: "The long-lived CLAUDE_CODE_OAUTH_TOKEN is within 1 week of expiry. Automated upgrades will break when it expires. Harvest via `claude setup-token` and update Vault + TF."
          - alert: ClaudeOAuthTokenMonitorStale
            expr: (time() - claude_oauth_expiry_monitor_last_push_timestamp) > (48 * 3600)
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Claude OAuth expiry monitor hasn't pushed in >48h"
              description: "CronJob claude-oauth-expiry-monitor in claude-agent ns isn't running. Check `kubectl -n claude-agent get cronjob claude-oauth-expiry-monitor`."
          - alert: ClaudeOAuthTokenMonitorNeverRun
            expr: absent(claude_oauth_expiry_monitor_last_push_timestamp)
            for: 2h
            labels:
              severity: warning
            annotations:
              summary: "Claude OAuth expiry monitor has never pushed — CronJob not running"
              description: "Expected `claude_oauth_expiry_monitor_last_push_timestamp` to appear once the CronJob runs. Check the CronJob in claude-agent namespace."
          # Down = unavailable while the deployment WANTS replicas (spec > 0).
          # spec=0 is deliberate parking (hackmd is hand-parked 2026-07-12;
          # privatebin is sablier-enrolled and parks by design, ADR-0022) —
          # not an outage. Sablier-enrolled apps are additionally excluded
          # entirely: their woke-but-broken signal is SablierWakeFailed.
          - alert: HackmdDown
            expr: |
              (kube_deployment_status_replicas_available{namespace="hackmd"} < 1)
              and on(namespace, deployment) (kube_deployment_spec_replicas > 0)
              unless on(namespace, deployment) (kube_deployment_labels{label_sablier_enable="true"} == 1)
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Hackmd has no available replicas (and is not parked)"
          - alert: PrivatebinDown
            expr: |
              (kube_deployment_status_replicas_available{namespace="privatebin"} < 1)
              and on(namespace, deployment) (kube_deployment_spec_replicas > 0)
              unless on(namespace, deployment) (kube_deployment_labels{label_sablier_enable="true"} == 1)
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Privatebin has no available replicas (and is not parked/enrolled)"
          # The gauges below are pushed by the hourly CronJob
          # ingestion-freshness-monitor (stacks/dawarich/main.tf), so they lag
          # the database by up to 1 h. It ran daily until 2026-12-17, which let
          # a 24 h stale snapshot fire this alert after uploads had resumed.
          - alert: DawarichIngestionStale
            expr: (time() - dawarich_last_point_ingested_timestamp{user="viktor"}) > 172800
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Dawarich: no points from viktor in >2 days"
              description: "Viktor's phone (Overland, tracker iphone-15pro) likely stopped sending location points. Open the app, verify it's running, and check Location Services is Always and Background App Refresh is on. Server-side is usually healthy when this alert fires; the issue is client-side."
          - alert: DawarichIngestionMonitorStale
            expr: (time() - dawarich_ingestion_monitor_last_push_timestamp{user="viktor"}) > 129600
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Dawarich ingestion freshness monitor (hourly) hasn't pushed in >36h"
              description: "CronJob ingestion-freshness-monitor in dawarich ns isn't running or failing. Check `kubectl -n dawarich get cronjob ingestion-freshness-monitor` and recent Job logs."
          - alert: DawarichIngestionMonitorNeverRun
            expr: absent(dawarich_ingestion_monitor_last_push_timestamp{user="viktor"})
            for: 2h
            labels:
              severity: warning
            annotations:
              summary: "Dawarich ingestion freshness monitor has never pushed"
              description: "Expected `dawarich_ingestion_monitor_last_push_timestamp` to appear once the hourly CronJob runs. Check the CronJob in dawarich namespace."
          # Camera import (stacks/camera-import): the uploader container pushes
          # these gauges every 30 s round. A photo the camera has sent sits in
          # the inbox until Immich takes it, and the camera already shows it as
          # sent, so a stuck inbox is a silent gap in the library.
          - alert: CameraImportStuck
            expr: camera_import_oldest_waiting_seconds > 3600
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Camera import: {{ $value | humanizeDuration }} since the oldest photo reached the inbox, still not in Immich"
              description: "Photos from the Z5 II reached the SFTP inbox but the Immich CLI has not taken them. `kubectl -n camera-import logs deploy/camera-import -c uploader` shows the CLI's reason per file. Runbook: docs/runbooks/camera-import.md."
          - alert: CameraImportUploaderStale
            expr: (time() - camera_import_last_run_timestamp) > 1800
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Camera import uploader has not reported for 30m"
              description: "The uploader loop in camera-import pushes every 30 s. Check `kubectl -n camera-import get pods` and the uploader container's logs. Runbook: docs/runbooks/camera-import.md."
          # Dawarich Sidekiq, from the yabeda exporter enabled 2026-09-04
          # (code-1q5). Metric names below were read off the live endpoint, not
          # the yabeda-sidekiq README — note `sidekiq_queue_latency` carries no
          # _seconds suffix while `sidekiq_job_runtime_seconds` does.
          # Sidekiq is what turns raw points into tracks, stats and digests, so
          # when it stops the map keeps accepting writes and quietly stops
          # updating. That is the failure code-459 hit.
          - alert: DawarichSidekiqDown
            # The exporter thread lives inside the Sidekiq server process, so a
            # failed scrape means that process is not serving. `absent` covers
            # the case where the target disappears from discovery entirely.
            expr: |
              up{job="dawarich-sidekiq-metrics"} == 0
              or absent(up{job="dawarich-sidekiq-metrics"})
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Dawarich Sidekiq metrics endpoint unreachable for 15m"
              description: "The exporter runs inside the Sidekiq server process, so this usually means Sidekiq is down or wedged, and imports, track building and stats have stopped. `kubectl -n dawarich get pods` then `kubectl -n dawarich logs deploy/dawarich -c dawarich-sidekiq`. Sidekiq is the container with the 4Gi limit that the hourly stats job has outgrown before."
          - alert: DawarichSidekiqQueueLatencyHigh
            # sidekiq_queue_latency is the age of the oldest job still queued.
            # Every queue sat at 0 when this was written, with concurrency 2.
            expr: max by (queue) (sidekiq_queue_latency) > 1800
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Dawarich Sidekiq queue {{ $labels.queue }} backed up {{ $value | printf \"%.0f\" }}s"
              description: "The oldest job in {{ $labels.queue }} has been waiting over 30 minutes for 15 minutes running. A large import can do this legitimately. If nothing is importing, check whether Sidekiq is alive and whether reverse_geocoding is throttled to one worker (config/initializers/sidekiq.rb limits it when Photon points at komoot.io)."
          - alert: DawarichSidekiqDeadGrowing
            # The dead set already held 667 jobs when this alert was written, so
            # an absolute threshold says nothing. Sidekiq keeps dead jobs for
            # six months by default, which puts the accumulated background rate
            # near four a day. Ten in an hour is a burst, not the background.
            expr: delta(sidekiq_jobs_dead_count[1h]) > 10
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Dawarich Sidekiq dead set grew by {{ $value | printf \"%.0f\" }} in an hour"
              description: "Jobs are exhausting their retries. Open the Sidekiq dead set and read the backtrace on the newest entries. A burst usually means one repeating input the worker cannot handle, not a general outage."
          - alert: DawarichSidekiqFailureRateHigh
            # Volume floor so a single failure in a quiet hour cannot page. Both
            # counters are per-process and reset when the container restarts,
            # which increase() already accounts for.
            expr: |
              (
                sum(increase(sidekiq_jobs_failed_total[15m]))
                /
                sum(increase(sidekiq_jobs_executed_total[15m]))
              ) > 0.2
              and
              sum(increase(sidekiq_jobs_executed_total[15m])) >= 5
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Dawarich Sidekiq failing {{ $value | humanizePercentage }} of jobs"
              description: "Over a fifth of executed jobs raised in the last 15 minutes, across at least five jobs. `kubectl -n dawarich logs deploy/dawarich -c dawarich-sidekiq` and look for a repeating exception class. Check the database and Redis are reachable before blaming the worker."
      - name: "Network Traffic (GoFlow2)"
        rules:
          - alert: GoFlow2Down
            expr: up{job="goflow2"} == 0
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "GoFlow2 NetFlow collector is down — no network flow visibility"
          - alert: NoNetFlowData
            expr: absent(goflow2_flow_traffic_bytes_total) and on() up{job="goflow2"} == 1
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "GoFlow2 is up but receiving no NetFlow data — check softflowd on pfSense"
          - alert: NetFlowTrafficSpike
            expr: |
              rate(goflow2_flow_traffic_bytes_total[5m]) > 2 * avg_over_time(rate(goflow2_flow_traffic_bytes_total[5m])[1h:5m])
              and rate(goflow2_flow_traffic_bytes_total[5m]) > 1048576
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "NetFlow traffic spike: {{ $value | humanize1024 }}B/s — more than 2x the 1h average"
          - alert: NetFlowHighErrorRate
            expr: |
              rate(goflow2_flow_decoder_error_total[5m]) /
              (rate(goflow2_flow_process_nf_total[5m]) + 1) > 0.1
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "GoFlow2 decoder error rate: {{ $value | printf \"%.1f\" }}% — possible malformed flows or attack"
          - alert: NetFlowProcessingDelay
            expr: goflow2_flow_process_nf_delay_seconds{quantile="0.5"} > 600
            for: 15m
            labels:
              severity: info
            annotations:
              summary: "NetFlow processing delay p50: {{ $value | printf \"%.0f\" }}s — softflowd may be overloaded"
      - name: "DNS Anomaly Detection"
        rules:
          # dns_anomaly_* come from the dns-anomaly-monitor CronJob (technitium
          # stack, every 30 min): Technitium's last-hour dashboard stats summed
          # over primary, secondary and tertiary. Until 2026-11-04 it called a
          # removed API path with no token and pushed 0 for at least 180 days.
          # Outages and failures only (Viktor, 2026-11-04): replayed over 7 days,
          # the 2x spike and 50% drop rules would have fired in 13 half-hour
          # windows, none of them an outage. A full Technitium outage also shows
          # in the apex-dns blackbox probe.
          # DNSQueryRateDropped's baseline is the 24h MEDIAN, not the previous
          # hour's average. With a 1h average the end of a flood reads as a
          # drop: on 2026-12-16 a PTR flood held the series at 0.7-4.9M from
          # 00:12 to 08:12 UTC, and when it stopped the normal 17.9k was under
          # 10% of that hour, so it fired at 08:32 with DNS healthy. A 1h
          # baseline also clears a real outage after about 90 minutes, once the
          # outage itself is the baseline. Normal is 13k-24k per hour (Dec
          # 2026); the 24h median stayed in that range through the flood, and
          # this expression would have fired 0 times in the 45 days since the
          # monitor was fixed (11-04), even at a 20% threshold.
          # Since 2026-12-26 AdGuard Home on the Flint answers the household
          # and forwards only .lan, .me and reverse names here, so this series
          # is Technitium's own load (pods, VLAN 10/20, those forwards), about
          # 60% of what it was; the 24h median follows within a day and the
          # 1000 floor still holds. Household DNS volume is watched by
          # NetsecAghStale (netsec group).
          - alert: DNSQueryRateDropped
            expr: dns_anomaly_total_queries < 0.1 * quantile_over_time(0.5, dns_anomaly_total_queries[1d] offset 30m) and quantile_over_time(0.5, dns_anomaly_total_queries[1d] offset 30m) > 1000
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Technitium answered {{ $value | printf \"%.0f\" }} queries in the last hour, under 10% of normal. Pods, VLAN 10/20 hosts or AdGuard Home's forwards may not be reaching Technitium"
          # DNSHighErrorRate needs both a count and a share of the hour's queries.
          # SERVFAIL also comes back when one client looks up domains whose own
          # name servers are dead (Cloudflare answers SERVFAIL too, EDE 22): on
          # 2026-12-21 22:51-23:04 the devvm retried 11 such names, 107 SERVFAIL
          # in 20740 queries (0.52%), and the count-only rule fired with DNS
          # healthy. Measured over 47 days (dns_logs and this series): every
          # real event ran at 4.4% or more (WAN outage 2026-12-15: 4.4%, 14.5%,
          # 11%; 2026-11-25 23:00, 21 clients: 5.6%; 2026-11-10, one client in
          # a retry loop: 6.8-7.7%), and other hours peaked at 0.52%. The 2%
          # guard sits between the two.
          - alert: DNSHighErrorRate
            expr: dns_anomaly_server_failure > 100 and dns_anomaly_server_failure > 0.02 * dns_anomaly_total_queries
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "High DNS SERVFAIL rate: {{ $value | printf \"%.0f\" }} failures detected"
          - alert: DNSAnomalyMonitorDown
            expr: dns_anomaly_up == 0
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "dns-anomaly-monitor could not read the stats of every Technitium instance (see dns_anomaly_instances_up and the CronJob log in the technitium namespace). The DNS volume alerts are blind"
          - alert: DNSAnomalyMonitorStale
            expr: (time() - dns_anomaly_check_timestamp) > 7200 or absent(dns_anomaly_check_timestamp)
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "dns-anomaly-monitor has not reported for over 2h. The DNS volume alerts are blind"
          # dns_digest_* come from the daily dns-digest CronJob (monitoring stack).
          - alert: DNSDigestStale
            expr: (time() - dns_digest_last_success) > 93600 or absent(dns_digest_last_success)
            for: 2h
            labels:
              severity: warning
            annotations:
              summary: "dns-digest has not completed a run in over 26h. Threat-feed matches and London DNS errors are not being reported"
          - alert: DNSDigestBlind
            expr: min(dns_digest_names_checked) == 0 or dns_digest_feed_entries < 100000
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "dns-digest ran but checked no names for a site (London, Sofia, or Sofia household: AdGuard Home's rows in netsec), or its threat feed was nearly empty. A query log or its copy into netsec may have stopped"
          - alert: TechnitiumZoneSyncFailed
            expr: technitium_zone_sync_status != 0
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "Technitium zone-sync CronJob has reported failure for 30m — replicas may be missing zones"
          - alert: TechnitiumZoneSyncStale
            expr: (time() - technitium_zone_sync_last_run) > 3600
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Technitium zone-sync has not run successfully in >1h (last: {{ $value | humanizeDuration }} ago)"
          - alert: TechnitiumZoneCountMismatch
            expr: (max(technitium_zone_count{instance!="primary"}) - min(technitium_zone_count{instance!="primary"})) > 0
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Technitium zone counts differ across instances (max-min delta: {{ $value | printf \"%.0f\" }}) — replica has drifted from primary"
          - alert: TechnitiumBlockingSyncFailed
            expr: technitium_blocking_sync_status != 0
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "technitium-blocking-sync could not copy the primary's blocking to every replica. Lookups that reach a replica may go unblocked or unlogged"
          - alert: TechnitiumBlockingSyncStale
            # The CronJob runs every 6h (:20) and pushes last_run once, at the
            # end, with no retry. 46800s (13h) fires on the second missed run,
            # not the first. Until 2026-12-27 it was 25200s (7h), and both
            # episodes in the 14 days before were one lost push from a cluster
            # outage, not a broken job: 12-26 02:20 (R730 restart) and 12-27
            # 00:20, when the job succeeded but the Pushgateway was down while
            # k8s-node3 rebooted (00:00:57-00:20:37). 54 pushes of 56 expected
            # in those 14 days, max gap 43193s. Blocking config rarely changes,
            # so a 13h-old copy on the replicas is harmless, and a failing
            # run still pages through TechnitiumBlockingSyncFailed.
            expr: (time() - technitium_blocking_sync_last_run) > 46800 or absent(technitium_blocking_sync_last_run)
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "technitium-blocking-sync has not run in over 13h (two missed 6-hourly runs)"
          - alert: TechnitiumDynamicUpdatesFailed
            expr: technitium_dynamic_updates_status != 0
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "technitium-dynamic-updates could not set the TSIG keys or update policy on every instance. external-dns and Kea updates may be refused"
          - alert: TechnitiumDynamicUpdatesStale
            expr: (time() - technitium_dynamic_updates_last_run) > 7200
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "technitium-dynamic-updates has not run in over 2h (last: {{ $value | humanizeDuration }} ago)"
          - alert: ExternalDNSLanSyncStale
            expr: (time() - external_dns_controller_last_sync_timestamp_seconds{app_kubernetes_io_instance="external-dns"}) > 900 or absent(external_dns_controller_last_sync_timestamp_seconds{app_kubernetes_io_instance="external-dns"})
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "external-dns (technitium ns) has not synced *.viktorbarzin.lan in over 15m. New .lan Ingress hosts get no record"
          # Since external-dns v0.23.0 (upstream #6652) a refused, unsigned or
          # timed-out zone transfer is a soft error, which
          # ExternalDNSLanSoftErrors below catches. This alert stays as a
          # backstop: the zone holds well over 100 records, so near zero means
          # external-dns reads far fewer records than the zone has.
          - alert: ExternalDNSLanZoneEmpty
            expr: external_dns_registry_endpoints_total{app_kubernetes_io_instance="external-dns"} < 20
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "external-dns sees only {{ $value | printf \"%.0f\" }} records in viktorbarzin.lan. Its zone transfer from Technitium is probably failing (TSIG key or zoneTransfer policy)"
          - alert: ExternalDNSLanSoftErrors
            expr: external_dns_controller_consecutive_soft_errors{app_kubernetes_io_instance="external-dns"} > 0
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "external-dns has failed {{ $value | printf \"%.0f\" }} consecutive syncs of viktorbarzin.lan. Check its log in the technitium namespace"
          - alert: CoreDNSForwardFailureRate
            expr: sum(rate(coredns_forward_responses_total{rcode=~"SERVFAIL|REFUSED"}[5m])) > 0.1
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "CoreDNS forward SERVFAIL/REFUSED rate: {{ $value | printf \"%.2f\" }}/s — upstream DNS (pfSense/public) may be unhealthy"
      # Internal DNS freshness (2026-11-14). Technitium replicas must follow
      # the primary within seconds (NOTIFY, set up by technitium-zone-sync),
      # and internal-view-sync must keep the Internal view of viktorbarzin.me
      # current. tests/technitium-replication.test.sh
      # runs promtool unit tests on this group.
      - name: "Internal DNS freshness"
        rules:
          # probe_dns_serial is the SOA serial blackbox read from each instance
          # (job technitium-soa). A replica that missed a NOTIFY catches up on
          # the SOA refresh (5 min for viktorbarzin.me, 15 min for .lan), so 10
          # minutes of difference means replication is broken, and new records
          # NXDOMAIN on a third or two thirds of lookups through 10.0.20.201.
          - alert: TechnitiumReplicaSerialBehind
            expr: probe_dns_serial{job="technitium-soa", role!="primary"} != on (zone) group_left () probe_dns_serial{job="technitium-soa", role="primary"}
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Technitium {{ $labels.role }} serves {{ $labels.zone }} at serial {{ $value | printf \"%.0f\" }}, not the primary's. New records are missing on that replica"
              description: "Check the replica's zone in its web UI (technitium-{{ $labels.role }}-web:5380) and the last technitium-zone-sync job log: it sets the primary's notifyNameServers and the replicas' notifyAllowedNetworks. Run the job by hand to resync."
          - alert: TechnitiumSOAProbeFailed
            expr: probe_success{job="technitium-soa"} == 0 or up{job="technitium-soa"} == 0
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "The SOA probe of {{ $labels.zone }} on Technitium {{ $labels.role }} fails, so replica drift on it goes unseen"
          # internal-view-sync (stacks/technitium internal_view.tf, ADR-0047)
          # writes the Internal view of viktorbarzin.me hourly and pushes its
          # result. Two missed hours mean LAN answers may lag the Public view.
          # absent_over_time, not absent: a Pushgateway restart drops the
          # series until the next hourly push, and that is not a failure.
          - alert: InternalViewSyncStale
            expr: (time() - internal_view_sync_last_success) > 8100 or absent_over_time(internal_view_sync_last_success[2h15m])
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "internal-view-sync has not succeeded in over 2h15m, so the LAN view of viktorbarzin.me may differ from the public one"
              description: "Read the last job log: kubectl -n technitium logs job/<latest internal-view-sync job>. docs/runbooks/internal-view-sync.md"
          - alert: InternalViewSyncRefused
            expr: internal_view_sync_status == 2
            for: 1m
            labels:
              severity: warning
            annotations:
              summary: "internal-view-sync refused a plan that changes more than 30% of viktorbarzin.me and changed nothing"
              description: "Review the plan and, if it is right, apply it once by hand: docs/runbooks/internal-view-sync.md"
      - name: qbittorrent
        rules:
          - alert: MAMJanitorStuckBacklog
            expr: mam_janitor_skipped_active > 400
            for: 6h
            labels:
              severity: warning
            annotations:
              summary: "Janitor is skipping {{ $value | printf \"%.0f\" }} in-progress torrents — queue not draining"
          - alert: QBittorrentDisconnected
            expr: qbt_connected == 0
            for: 10m
            labels:
              # Downgraded critical -> warning 2026-08-24. Only four distinct
              # alertnames reached critical in the preceding 7 days, and this was
              # one of them, sharing a channel and a badge with PVFillingUp on the
              # Vault audit volume (a 28h secrets outage). A disconnected torrent
              # client is not in that class; keeping it critical costs the badge
              # its meaning. Still alerts, just at the severity it warrants.
              severity: warning
            annotations:
              summary: "qBittorrent is disconnected from the network"

      - name: aiostreams
        rules:
          # Metric source: the rd-blocked-names sidecar in the aiostreams pod
          # (stacks/servarr/aiostreams/files/rd_blocked_names.py). It refreshes
          # every 6h and keeps serving the last good list when a refresh fails,
          # so Stremio keeps working; this says the list has stopped following
          # Real-Debrid's changes.
          - alert: RdBlockedNamesStale
            expr: (time() - max(rd_blocked_names_last_success_timestamp_seconds)) > 3 * 86400 or absent(rd_blocked_names_last_success_timestamp_seconds)
            for: 1h
            labels:
              severity: info
            annotations:
              summary: "Real-Debrid blocked-names list has not refreshed for 3 days; AIOStreams is using the last good copy"
              description: "Logs: kubectl -n aiostreams logs deploy/aiostreams -c rd-blocked-names. Usual causes: Debrid Media Manager renamed the RD_BLOCKED_* constants in src/utils/deInfringe.ts, or a new list failed the safety check."

      - name: Headscale VPN
        rules:
          - alert: HeadscaleDown
            expr: up{job="kubernetes-service-endpoints", namespace="headscale"} == 0
            for: 2m
            labels:
              severity: critical
            annotations:
              summary: "Headscale VPN control plane is down"
          - alert: HeadscaleNoOnlineNodes
            expr: headscale_nodestore_nodes_total == 0
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "No nodes registered in Headscale"
          - alert: HeadscaleHighHTTPLatency
            expr: histogram_quantile(0.95, rate(headscale_http_duration_seconds_bucket[5m])) > 1
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Headscale p95 HTTP latency is {{ $value | printf \"%.1f\" }}s"
          - alert: HeadscaleHighErrorRate
            expr: sum(rate(headscale_http_requests_total{code=~"5.."}[5m])) / sum(rate(headscale_http_requests_total[5m])) > 0.05
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Headscale 5xx error rate is {{ $value | printf \"%.1f\" }}%"
      # Permanent UK egress gateway (stacks/proxy): one gluetun pod behind two
      # Services — proxy-gw-1 (UDP 51820, geo-browser sessions) and
      # proxy-egress-uk (TCP 8888 HTTP proxy + 1080 SOCKS5, cluster services).
      # Both select the same pod, so one deployment-availability metric covers
      # both; consumers fail closed on gluetun's kill-switch, so "no available
      # replica" means no cluster VPN egress at all.
      #
      # This reads as tunnel health only because the gluetun container carries a
      # readiness probe on its own healthcheck. Without that probe a pod whose
      # tunnel is dead still reports Ready (observed on the live proxy browser
      # pod, 2026-08-16) and this alert would stay green through the outage —
      # probe and alert are one change, not two.
      #
      # `or on() vector(0)` keeps it firing if the Deployment is absent or
      # renamed; kube_endpoint_* / kube_endpointslice_* are dropped by the
      # metric_relabel_configs above, so deployment availability is how "no
      # endpoints" is expressed here. The absent branch carries no labels, so
      # both annotations are static. 10m rides out a rollout and gluetun's ~11s
      # VPN self-restart loop, and will also fire through a NordVPN over-limit
      # cooldown (~10 min) — egress genuinely is down then. The generic
      # DeploymentReplicasMismatch (30m) remains as a backstop; the overlap is
      # the same one VaultwardenDown and ChromePoolBrokerDown carry.
      #
      # deployment="proxy-gw-1" must track the Deployment name in stacks/proxy.
      # Rename it there and this expression silently stops matching.
      - name: VPN Egress
        rules:
          - alert: VPNEgressGatewayDown
            expr: (kube_deployment_status_replicas_available{namespace="proxy", deployment="proxy-gw-1"} or on() vector(0)) < 1
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "Cluster VPN egress gateway (UK) has no available replica — proxy consumers and geo-browser sessions are failing closed"
              description: "No gluetun pod is Ready behind proxy-gw-1 / proxy-egress-uk, so every service pointed at proxy-egress-uk:8888/:1080 and every geo-browser session has lost its tunnel (fail closed, no plaintext fallback). Check `kubectl -n proxy describe deploy proxy-gw-1` and the gluetun container logs; a NordVPN over-limit refusal carries a ~10-min cooldown before a reconnect can succeed."
          # infra#97: the exit country silently drifted to Brazil while the
          # tunnel stayed healthy, so VPNEgressGatewayDown above cannot catch it.
          # Metrics come from the egress-country-probe CronJob in stacks/proxy
          # (pushed to Pushgateway every 15m). WrongCountry only evaluates when a
          # geo lookup succeeded (probe_up == 1) so a geo-source outage cannot
          # page; for: 30m needs two consecutive non-GB reads.
          - alert: ProxyEgressWrongCountry
            expr: proxy_egress_probe_up == 1 and proxy_egress_exit_is_expected_country == 0
            for: 45m  # two consecutive reads at the */30 cadence (was */15 + 30m until 2026-11-03)
            labels:
              severity: warning
            annotations:
              summary: "Cluster VPN egress (proxy-egress-uk) is exiting OUTSIDE the UK"
              description: "proxy-egress-uk is the documented UK-exit path (org policy), but the egress-country probe reports a non-GB exit for 30m. Traffic routed through it believing it gets a UK address is silently landing in the wrong country. Root cause is usually gluetun (digest-pinned, so its NordVPN server list is frozen) connecting to a relocated server the frozen list still tags UK — a pod restart re-rolls the pick: `kubectl -n proxy rollout restart deploy/proxy-gw-1`. Verify: `kubectl -n proxy port-forward svc/proxy-egress-uk 18888:8888 & curl -s -x http://127.0.0.1:18888 https://ipinfo.io/country` should print GB. UPDATER_PERIOD=24h on the gluetun container is meant to prevent recurrence."
          - alert: ProxyEgressCountryProbeStale
            expr: time() - proxy_egress_probe_last_run_timestamp > 5400
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "egress-country-probe has not reported in >90m — UK-exit drift is no longer being watched"
              description: "The egress-country-probe CronJob in namespace proxy pushes to Pushgateway every 15m; its last-run timestamp is stale, so a silent exit-country drift (infra#97) would now go undetected. Check `kubectl -n proxy get cronjob egress-country-probe` and its recent Jobs."
      - name: "External Access"
        rules:
          - alert: ExternalAccessDivergence
            expr: external_internal_divergence_count > 0
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "{{ $value | printf \"%.0f\" }} service(s) externally unreachable but internally healthy — check Cloudflare tunnel, DNS, or Traefik routing"
      - name: "Authentik Outpost"
        # Guarded the 2026-04-18 incident where /dev/shm filled with
        # gorilla/sessions FileStore files (~44k files at ~1.5KB each) and the
        # outpost returned HTTP 400 on every forward-auth request.
        # See docs/post-mortems/2026-04-18-authentik-outpost-shm-full.md.
        #
        # THREE RULES REMOVED 2026-09-19, all of which had stopped being able to
        # fire. Recording why, because the incident they came from was real and
        # somebody will wonder where they went.
        #
        #   AuthentikOutpostDevShmFull      read container_fs_usage_bytes and
        #                                   container_fs_limit_bytes. Both are
        #                                   dropped by this file's own cadvisor
        #                                   metric_relabel_configs drop list
        #                                   (`container_fs_.*`), so the rule had
        #                                   no series at all. container_spec_.*
        #                                   is on that list too, which rules out
        #                                   the obvious rewrite.
        #   AuthentikOutpostMemoryHigh      thresholds 1.5 GiB and 1.8 GiB, sized
        #   AuthentikOutpostMemoryCritical  for the embedded outpost's 2Gi dshm
        #                                   emptyDir. That pod is gone (the
        #                                   outpost moved inline on 2026-09-19).
        #                                   The only ak-outpost-* pod left is
        #                                   ak-outpost-public, whose container
        #                                   limit is 256Mi, so it is OOMKilled
        #                                   six times over before either
        #                                   threshold is reached. Measured peak
        #                                   working set over 26 weeks: 9.375 MiB.
        #
        # The failure mode is retired as well as unmeasurable. ak-outpost-public
        # runs proxy:2026.8.3, the Rust rewrite, which holds no gorilla FileStore
        # sessions: after 17h uptime its /dev/shm had 4.0K used of 64M and three
        # entries, none of them a session file, one of them session-cleanup.lock.
        # The inline outpost keeps sessions in Postgres and has no pod at all.
        #
        # What covers this now, at the symptom rather than the cause:
        #   AuthentikOutpostForwardAuth400Spike (below) is the documented way an
        #     shm ENOSPC surfaces, and its series is live.
        #   ContainerOOMKilled covers memory generically, from kube-state-metrics'
        #     last_terminated_reason, which is not dropped.
        #   AuthentikOutpostRestarts (below) catches an OOM restart loop.
        rules:
          - alert: AuthentikOutpostRestarts
            # Pod restarts on a stateless outpost usually mean OOM or crash.
            # Normal is 0; we expect one manual rollout per incident/upgrade.
            expr: increase(kube_pod_container_status_restarts_total{namespace="authentik", pod=~"ak-outpost-.*"}[30m]) > 2
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "Authentik outpost restarted {{ $value | printf \"%.0f\" }} times in 30m — check for OOM or crash loop"
          - alert: AuthentikOutpostForwardAuth400Spike
            # Sudden 400 spike from the outpost means forward-auth is broken
            # for all protected services. The /dev/shm ENOSPC class of failures
            # manifests as the outpost returning 400 on /outpost.goauthentik.io/auth/traefik.
            # Service label format is `authentik-ak-outpost-authentik-embedded-outpost-9000@kubernetes`
            # — the original regex `authentik-authentik-outpost.*` never matched anything (fixed 2026-05-10).
            expr: sum by (service) (increase(traefik_service_requests_total{code="400", service=~"authentik-ak-outpost-.*"}[5m])) > 10
            for: 2m
            labels:
              severity: critical
            annotations:
              summary: "Authentik outpost returning {{ $value | printf \"%.0f\" }} 400s in 5m on {{ $labels.service }} — forward-auth broken for all 43 protected services"
          # AuthentikForwardAuthFallbackActive MOVED TO LOKI on 2026-09-19, see
          # stacks/monitoring/modules/monitoring/loki.tf. The rule that stood
          # here could not fire: it wanted a websecure 401 rate above 5/s
          # sustained 5 minutes, while the 2026-09-13 outage peaked at 1.4/s in
          # windows 3 to 4 minutes long, so it missed on BOTH the threshold and
          # the duration while the whole estate sat behind a basic-auth prompt.
          # Viktor found that outage himself. Bead code-c4b1.
          #
          # It also watched the wrong place. A 401 at the Traefik entrypoint
          # conflates the fallback with every other 401 on the estate, whereas
          # the auth-proxy's own access log distinguishes it exactly. See the
          # Loki rule for the measured signature.
          #
          # ForwardAuthFallbackActive, further up this file, is a DIFFERENT and
          # still-live rule. It watches deployment replica availability, which
          # is a prediction that the fallback might engage rather than a
          # detection that it did, and on 2026-09-13 it could not fire either
          # because goauthentik-server was available throughout; the OUTPOST was
          # the broken part.
          - alert: AuthentikServerReplicasMismatch
            # With 3 replicas + PDB minAvailable=2, a sustained drop to <3
            # means a node is unschedulable, image pull failing, or quota hit.
            expr: (kube_deployment_spec_replicas{namespace="authentik", deployment="goauthentik-server"} - kube_deployment_status_replicas_available{namespace="authentik", deployment="goauthentik-server"}) > 0
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Authentik server has {{ $value }} unavailable replica(s) for 15m — check pod events"
      # Mailserver Dovecot alerts were removed with the exporter in
      # code-1ik (viktorbarzin/dovecot_exporter incompatible with
      # Dovecot 2.3 stats architecture). Re-add the rule group if a
      # working exporter is introduced.
      - name: Trivy
        # Trivy Operator findings (stacks/trivy-operator, docs/architecture/trivy.md,
        # software-currency design Phase 2). Only two kinds of finding alert: a
        # fixable Critical/High CVE in an internet-reachable namespace, and a
        # secret baked into an image. Everything else goes into the weekly Trivy
        # section of the alert-digest CronJob (alert_digest.py).
        #
        # Both finding alerts go through the Trivy child route (group_wait 30m,
        # group_interval 24h, above), so the first full scan, which adds
        # namespaces one at a time over about two hours, posts once rather than
        # every five minutes, and later changes post at most once a day.
        rules:
          - record: trivy:kev_vulnerability_id:current
            # Findings of the workloads as deployed that are on CISA's
            # known-exploited list. Current ReplicaSets only (2026-11-04): the
            # operator keeps the report of a Deployment's previous ReplicaSets,
            # scaled to 0 after a rollout, until their 72h TTL, so a bumped app
            # went on alerting on the image it no longer runs. A ReplicaSet
            # finding counts only for the Deployment's current ReplicaSet: the
            # one whose deployment.kubernetes.io/revision annotation equals the
            # Deployment's (true while scaled to 0 and after a revert). Other
            # kinds (StatefulSet, DaemonSet, CronJob, Job, Pod) always count.
            # stacks/renovate/files/cve-priority.js uses the same selection.
            # cisa_kev_listed comes from the daily cisa-kev CronJob
            # (cisa_kev.tf). The fixable-only filter on trivy_vulnerability_id
            # (metric_relabel_configs above) applies.
            expr: |
              (
                  trivy_vulnerability_id{severity=~"Critical|High", resource_kind!="ReplicaSet"}
                or (
                  trivy_vulnerability_id{severity=~"Critical|High", resource_kind="ReplicaSet"}
                  and on (namespace, resource_name)
                    label_replace(
                      label_replace(kube_replicaset_annotations, "deployment", "$1", "replicaset", "(.+)-[a-z0-9]+")
                      and on (namespace, deployment, annotation_deployment_kubernetes_io_revision)
                        kube_deployment_annotations,
                      "resource_name", "$1", "replicaset", "(.+)")
                )
              )
              and on (vuln_id) cisa_kev_listed
          - alert: TrivyKnownExploitedCVE
            # 2026-11-10: replaced TrivyFixableCVEInternetReachable, which fired
            # for any fixable Critical/High CVE (65 namespaces, 589 CVEs on
            # 2026-11-09, most of them waiting on upstream images nobody here
            # can rebuild). Viktor chose to alert when the upgrade pipeline
            # fails instead: this alert for CVEs exploited in the wild, and
            # UpgradeFixNotLanded below for fixes that exist and did not land.
            # Every other finding is in the weekly digest.
            #
            # 2026-12-11, Viktor: alert only when upstream has a fix. A
            # known-exploited CVE counts only while Renovate offers a patch,
            # minor or digest update of the image that carries it
            # (renovate_cve_fix_available_since_seconds, kind docker, joined on
            # namespace and image repository) or of a chart in stacks/<ns>/
            # (kind helm, joined on namespace). An exploited CVE in an image
            # with no newer upstream build stays in the weekly digest. Majors
            # and first-party images are not in that signal (cve-fix-pending.js).
            # Whether the update clears the CVE is known only after Trivy scans
            # it. Unlike UpgradeFixNotLanded, there is no 7-day wait.
            #
            # One alert per CVE; the value is the number of internet-reachable
            # namespaces running an image with it.
            #
            # keep_firing_for bridges the rescan: a report is deleted at its 72h
            # TTL and its series vanish until the new scan lands.
            expr: |
              count by (vuln_id) (
                count by (vuln_id, namespace) (
                    (
                      trivy:kev_vulnerability_id:current
                      and on (namespace, image_repository)
                        label_replace(renovate_cve_fix_available_since_seconds{kind="docker"}, "image_repository", "$1", "package", "(.+)")
                    )
                  or
                    (
                      trivy:kev_vulnerability_id:current
                      and on (namespace)
                        renovate_cve_fix_available_since_seconds{kind="helm"}
                    )
                )
                and on (namespace)
                count by (namespace) (kube_ingress_annotations{annotation_cloudflare_viktorbarzin_me_dns_type=~"proxied|non-proxied"})
              )
            for: 1h
            keep_firing_for: 6h
            labels:
              severity: critical
            annotations:
              summary: "{{ $labels.vuln_id }} is on CISA's known-exploited list and is in images run by {{ $value | printf \"%.0f\" }} internet-reachable namespace(s), and a newer upstream version is available (renovate_cve_fix_available_since_seconds). `kubectl get vulnerabilityreports -A -o json | jq -r '.items[] | select(any(.report.vulnerabilities[]; .vulnerabilityID==\"{{ $labels.vuln_id }}\")) | .metadata.namespace + \" \" + .report.artifact.repository + \":\" + .report.artifact.tag' | sort -u`; runbook docs/runbooks/trivy-operator.md"
          - alert: UpgradeFixNotLanded
            # 2026-11-10. A newer version of an image (or chart) that an
            # internet-reachable namespace runs with fixable Critical/High CVEs
            # has been available for 7 days, and the pipeline has not landed
            # it. renovate_cve_fix_available_since_seconds is pushed after each
            # successful infra Renovate run (stacks/renovate/files/
            # cve-fix-pending.js): the release date, or for registries without
            # one (GHCR, Quay) the first run that saw the update. Patch, minor
            # and digest updates only: nearly every HELD rule holds majors, and
            # Renovate's report does not say which updates a rule holds. Usual
            # causes: an ignore entry the rails left after a revert, the update
            # waiting behind a long queue, a Renovate schedule, or a non-major
            # HELD rule (Woodpecker).
            # Whether the new version clears the CVEs is known only after Trivy
            # scans it.
            expr: |
              (time() - min by (namespace, package) (renovate_cve_fix_available_since_seconds)) > 7 * 86400
              and on (namespace)
              count by (namespace) (kube_ingress_annotations{annotation_cloudflare_viktorbarzin_me_dns_type=~"proxied|non-proxied"})
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.namespace }}: a newer {{ $labels.package }} has been available for {{ $value | humanizeDuration }} while the running one has fixable CVEs, and Renovate has not landed it. Check renovate_cve_fix_available_since_seconds for the version, then the Renovate dashboard issue (viktor/infra #111) and renovate/ignored-versions.json; runbook docs/runbooks/trivy-operator.md"
          - alert: CisaKevFeedStale
            # The cisa-kev CronJob (cisa_kev.tf) has not refreshed the
            # known-exploited catalogue, so TrivyKnownExploitedCVE misses CVEs
            # CISA added since.
            expr: (time() - cisa_kev_last_success_timestamp_seconds) > 3 * 86400 or absent(cisa_kev_last_success_timestamp_seconds)
            for: 2h
            labels:
              severity: warning
            annotations:
              summary: "The CISA known-exploited catalogue has not refreshed for 3 days. kubectl -n monitoring logs job/<latest cisa-kev job>"
          - alert: RenovateCveFixSignalStale
            # cve-fix-pending.js has not pushed for 2 days, so
            # UpgradeFixNotLanded works from old data. Renovate itself
            # succeeding is RenovateNotSucceeding's job.
            expr: (time() - renovate_cve_fix_last_run_timestamp_seconds) > 2 * 86400 or absent(renovate_cve_fix_last_run_timestamp_seconds)
            for: 2h
            labels:
              severity: warning
            annotations:
              summary: "The pending-fix signal for UpgradeFixNotLanded has not refreshed for 2 days. Look for 'cve-fix-pending' lines in the logs of the latest kubectl -n renovate job"
          - alert: TrivyExposedSecretInImage
            # One alert per image repository per namespace. The count is the
            # largest number of secrets any one container of that image holds.
            # Trivy also matches public keys shipped inside third-party libraries
            # (for example yt-dlp's extractors); the runbook says how to check
            # the file and silence a false positive.
            # Current ReplicaSets only, the same selection as
            # trivy:kev_vulnerability_id:current (2026-12-26). An
            # ExposedSecretReport carries no TTL, so the operator rescans a
            # ReplicaSet scaled to 0 by a rollout only if its VulnerabilityReport
            # expires, and with none it never does: dawarich-d5c76fd54's report
            # of 2026-12-19 still counted a finding on 12-26, a week after the
            # trivy.ignoreFile entry for it and four rollouts later. Other kinds
            # (StatefulSet, DaemonSet, CronJob, Job, Pod) always count.
            expr: |
              max by (namespace, image_repository) (
                sum by (namespace, name, image_repository) (
                    trivy_image_exposedsecrets{resource_kind!="ReplicaSet"}
                  or (
                    trivy_image_exposedsecrets{resource_kind="ReplicaSet"}
                    and on (namespace, resource_name)
                      label_replace(
                        label_replace(kube_replicaset_annotations, "deployment", "$1", "replicaset", "(.+)-[a-z0-9]+")
                        and on (namespace, deployment, annotation_deployment_kubernetes_io_revision)
                          kube_deployment_annotations,
                        "resource_name", "$1", "replicaset", "(.+)")
                  )
                )
              ) > 0
            for: 1h
            keep_firing_for: 6h
            labels:
              severity: warning
            annotations:
              summary: "{{ $labels.namespace }}: {{ $value | printf \"%.0f\" }} secret(s) found in image {{ $labels.image_repository }}. `kubectl get exposedsecretreports -n {{ $labels.namespace }} -o json`, see docs/runbooks/trivy-operator.md"
          - alert: TrivyMetricsAbsent
            # The two alerts above resolve silently when their series disappear,
            # so a stopped operator or a keep-allowlist regression would look like
            # "no findings". This makes that state visible.
            expr: absent(trivy_image_vulnerabilities)
            for: 2h
            labels:
              severity: warning
            annotations:
              summary: "No trivy_image_vulnerabilities series for 2h: the Trivy Operator in trivy-system is down or its metrics are no longer scraped (keep allowlist in prometheus_chart_values.tpl)"
      - name: GitGuardian
        # Metrics pushed every 15 minutes by the gitguardian CronJob
        # (gitguardian.tf). GitGuardian scans Viktor's GitHub repos for
        # committed secrets. The alert fixer works each open incident: it
        # ignores a false positive or resolves a revoked secret through the
        # GitGuardian API, and asks Viktor about a live one. Playbook section
        # "GitGuardian incidents" in .claude/agents/alert-fixer.md.
        rules:
          - alert: GitGuardianIncidentOpen
            # One instance per open incident (status TRIGGERED or ASSIGNED).
            # It clears at the next poll after the incident is resolved or
            # ignored in GitGuardian.
            expr: gitguardian_incident_open > 0
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: "GitGuardian incident {{ $labels.incident_id }} ({{ $labels.detector }}, validity {{ $labels.validity }}) is open. https://dashboard.gitguardian.com, API token in Vault secret/gitguardian api_token; runbook docs/runbooks/gitguardian.md"
          - alert: GitGuardianPollStale
            # The gitguardian CronJob has not pushed for an hour, so new
            # incidents raise no alert. A 401 or 403 means the token in Vault
            # secret/gitguardian expired or lost a scope.
            expr: (time() - gitguardian_last_success_timestamp_seconds) > 3600 or absent(gitguardian_last_success_timestamp_seconds)
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "GitGuardian incidents have not refreshed for an hour. kubectl -n monitoring logs job/<latest gitguardian job>; runbook docs/runbooks/gitguardian.md"
      - name: Image Ownership
        # Metrics pushed by the image-flipflop-detect CronJob (image_flipflop.tf,
        # every 6h). It finds Deployments whose image is being rewritten in a
        # loop by two owners — Keel versus a Terraform helm_release, a raw
        # kubernetes_deployment, or an operator like the authentik server.
        rules:
          - alert: ImageOwnershipConflict
            # Two controllers both authoritative over the same container image
            # rewrite each other indefinitely. The loop is silent by
            # construction: each side logs an ordinary update and neither knows
            # the other exists, so this is the ONLY direct signal. Every prior
            # instance was found through an unrelated downstream symptom — a
            # flapping alert whose Prometheus kept restarting, a dropped VPN
            # tunnel, or (authentik/ak-outpost-public) not at all, while it was
            # downgraded every ~4h at deployment generation 497.
            #
            # `for: 30m` only guards against reading a half-written push; the
            # underlying gauge already requires a 24h pattern, so this does not
            # fire on a single rollout.
            expr: image_owner_conflict_count > 0
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "{{ $value | printf \"%.0f\" }} deployment(s) have their image rewritten by two owners — check `image_owner_conflict` for which, then pin the image at one owner"
          - alert: ImageOwnershipDetectorStale
            # The detector runs every 6h; 14h means at least two runs were
            # missed. Without this the gauge above silently freezes at its last
            # value and a NEW conflict would never be reported — the same
            # failure mode as a probe that stops running while its last result
            # still reads healthy.
            expr: time() - image_owner_conflict_last_run_timestamp > 14 * 3600
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "image-flipflop-detect hasn't reported in {{ $value | humanizeDuration }} — the image-ownership signal is stale, check the CronJob in monitoring"
      - name: Infra CI
        # Is infra CI applying? Infra applies in an hourly Scheduled run
        # (ADR-0064, cron ci-scheduled on Woodpecker repo 1). Two series feed
        # these rules:
        # - job="infra-ci-status": the infra-ci-status CronJob
        #   (stacks/ci-pipeline-health, every 30 minutes) reads the newest
        #   Scheduled runs and pushes the red streak, the last success and the
        #   last finish of any status;
        # - job="infra-ci-pending": each run pushes ci_pending_stacks and
        #   ci_oldest_pending_seconds after it records the last good apply
        #   (scripts/ci-apply-marker metrics).
        #
        # From 2026-11-26 12:08 every infra pipeline ended `error` at lint
        # time with no steps, so default.yml's notify-failure step never ran,
        # nothing applied for a day, and nothing alerted. A lint or config
        # error, a failed stack apply and a killed run all count as red;
        # running and pending count neither way. Runbook:
        # docs/runbooks/infra-ci-red.md.
        rules:
          - alert: InfraCIRed
            # Two red Scheduled runs in a row: one failed apply is retried by
            # the next hour. Or a stack still pending after 2 h: a run that
            # stays green while one stack keeps failing (each run applies it
            # again) or a run that silently applies nothing.
            expr: |
              max(infra_ci_red_streak{job="infra-ci-status"}) >= 2
              or
              max(ci_oldest_pending_seconds{job="infra-ci-pending"}) > 7200
            for: 5m
            labels:
              severity: critical
            annotations:
              summary: 'Infra CI is red: {{ with query `max(infra_ci_red_streak{job="infra-ci-status"}) or vector(0)` }}{{ . | first | value | printf "%.0f" }}{{ end }} Scheduled runs in a row failed (newest #{{ with query `max(infra_ci_newest_red_pipeline{job="infra-ci-status"}) or vector(0)` }}{{ . | first | value | printf "%.0f" }}{{ end }}), and {{ with query `max(ci_pending_stacks{job="infra-ci-pending"}) or vector(0)` }}{{ . | first | value | printf "%.0f" }}{{ end }} stack(s) are pending, the oldest for {{ with query `max(ci_oldest_pending_seconds{job="infra-ci-pending"}) or vector(0)` }}{{ . | first | value | humanizeDuration }}{{ end }}.'
              description: 'Either the newest two Scheduled runs (cron ci-scheduled, Woodpecker repo 1) ended error, failure or killed, or a stack has stayed pending (failed in every run since) for over 2 h. While this fires, master is not fully applied to the cluster. Pending stacks: kubectl -n woodpecker get cm infra-last-applied -o yaml. The run: GET https://ci.viktorbarzin.me/api/repos/1/pipelines/<n> and look at .errors (a lint or config error has no steps), else the failed step log. Runbook: docs/runbooks/infra-ci-red.md'
          - alert: InfraCIScheduledRunMissing
            # The cron stopped firing, was disabled, or every run is stuck:
            # nothing applies and InfraCIRed cannot see it. 2 h is two missed
            # hours. 0 (no run in the window) counts as missing.
            expr: |
              (time() - max(infra_ci_last_finished_timestamp_seconds{job="infra-ci-status"})) > 7200
            for: 10m
            labels:
              severity: critical
            annotations:
              summary: 'No infra Scheduled run has finished for {{ $value | humanizeDuration }}: master is not being applied'
              description: 'No pipeline of the cron ci-scheduled on Woodpecker repo 1 finished in the last 2 h. Check the cron (GET https://ci.viktorbarzin.me/api/repos/1/cron, enabled and next_exec), the newest repo-1 pipelines, and the apply lock (kubectl -n woodpecker get cm infra-apply-lock -o yaml: a Scheduled run skips while a live pipeline holds it). The vault-woodpecker-sync job recreates the cron. Start one now: homelab ci run. Runbook: docs/runbooks/infra-ci-red.md'
          - alert: InfraCIStatusStale
            # Dead-man for the poller: a run that cannot read Woodpecker or
            # reach the Pushgateway pushes nothing, so the heartbeat ages.
            # Three missed runs. absent() covers a Pushgateway that lost it.
            expr: |
              (time() - max(infra_ci_status_last_run_timestamp_seconds{job="infra-ci-status"})) > 5400
              or
              absent(infra_ci_status_last_run_timestamp_seconds{job="infra-ci-status"})
            for: 10m
            labels:
              severity: warning
            annotations:
              summary: 'infra-ci-status has not reported for 90m+, so InfraCIRed cannot see whether infra CI is applying'
              description: 'The infra-ci-status CronJob (namespace ci-pipeline-health, every 30 minutes) has not pushed infra_ci_status_last_run_timestamp_seconds. kubectl -n ci-pipeline-health get jobs -l app=infra-ci-status; kubectl -n ci-pipeline-health logs job/<latest>. It reads http://woodpecker-server.woodpecker.svc.cluster.local/api, so WoodpeckerDown may be the cause. Runbook: docs/runbooks/infra-ci-red.md'
      - name: Woodpecker log purge
        # The woodpecker-log-purge CronJob (stacks/woodpecker/log_purge.tf,
        # 20:00 UTC) deletes pipelines older than 30 days, keeping each repo's
        # newest 50, and pushes job="woodpecker-log-purge". A failed run keeps
        # the previous last-success timestamp, so one rule covers a run that
        # fails, one that never starts, and a Pushgateway that lost it.
        rules:
          - alert: WoodpeckerLogPurgeStale
            expr: |
              (time() - max(woodpecker_log_purge_last_success_timestamp_seconds{job="woodpecker-log-purge"})) > 50 * 3600
              or
              absent(woodpecker_log_purge_last_success_timestamp_seconds{job="woodpecker-log-purge"})
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: 'woodpecker-log-purge has not finished cleanly in 50h+, so Woodpecker pipelines and logs are piling up in the woodpecker database again'
              description: 'kubectl -n woodpecker get jobs -l app=woodpecker-log-purge; kubectl -n woodpecker logs job/<latest> -c purge. woodpecker_log_purge_repos_failed counts the repos whose purge failed in the last run. The job reads http://woodpecker-server.woodpecker.svc.cluster.local/api with Vault secret/ci/global woodpecker_api_token, so WoodpeckerDown or a rotated token are likely causes.'
      - name: Infrastructure Drift
        # Metrics pushed by .woodpecker/drift-detection.yml after each cron run.
        # See Wave 7 of the state-drift consolidation plan.
        rules:
          - alert: DriftDetectionStale
            # Drift detection pipeline hasn't reported in 26h. Either the cron
            # didn't fire, or the job is failing before the push step.
            expr: time() - max(drift_detection_last_run_timestamp) > 26 * 3600
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "Drift detection hasn't reported in {{ $value | humanizeDuration }} — check Woodpecker pipeline 'drift-detection'"
          - alert: DriftUnaddressed
            # Any stack drifted for >72h without being reconciled. Either apply
            # to bring config in line, or update HCL to match desired state.
            expr: max(drift_stack_age_hours) > 72
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "A stack has been drifted for {{ $value | printf \"%.0f\" }}h — read the latest drift-detection report: Terraform drift shows in scripts/tg plan <stack>, Edge drift (edge lines, or pseudo-stack _edges, which is not a stack) has a clean plan; see docs/runbooks/goldmane-flow-trail.md section 'Edge drift in the drift report'"
          - alert: DriftStacksMany
            # More than 10 stacks drifting simultaneously usually means a
            # systemic issue (cluster upgrade, new admission controller,
            # provider version bump) rather than individual misconfigurations.
            expr: drift_stack_count > 10
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "{{ $value | printf \"%.0f\" }} stacks drifting — likely a systemic cause (new admission webhook, provider upgrade). Check the most recent drift-detection run in Woodpecker."
          - alert: DriftStackErrored
            # A stack whose `terragrunt plan` EXITS 1 is invisible to every other
            # rule in this group: it cannot be planned, so it is never counted in
            # drift_stack_count and never gets a drift_stack_age_hours, meaning
            # DriftStacksMany and DriftUnaddressed both look straight past it.
            # Only drift_error_count moves, and until 2026-08-14 nothing watched
            # that.
            #
            # This is not theoretical. stacks/learning carried
            # `wait_until_bound` inside the PVC's spec{} block instead of at the
            # resource top level, so every plan died with "Unsupported argument".
            # The stack could be neither planned nor applied for ~18 days: its
            # Service and Ingress existed while the Deployment and PVC did not,
            # so learn.viktorbarzin.me had an ingress pointing at a Service with
            # `endpoints: <none>`. The drift run had been reporting
            # drift_error_count=1 the whole time.
            #
            # A stack that cannot be planned is strictly worse than a drifted one
            # — its real drift is unknowable — so this pages on any error rather
            # than a threshold. `for: 2h` rides out a transient plan failure
            # (a contended state lock, a brief Vault/PG blip) without waiting a
            # whole extra cron cycle.
            expr: drift_error_count > 0
            for: 2h
            labels:
              severity: warning
            annotations:
              summary: "{{ $value | printf \"%.0f\" }} stack(s) FAILED to plan in the drift run — those stacks cannot be planned or applied and their real drift is unknown. The failing stack names and their last 30 plan lines are in the drift-detection step log."
      # Traefik router parity — detects the root cause of the webterminal
      # outage. When a Traefik replica's Kubernetes Ingress provider fails to
      # sync, its router table will diverge from siblings. Catches the issue
      # cluster-wide (not just terminal.viktorbarzin.me) since the same race
      # can happen for any kubernetes_ingress-managed hostname.
      - name: Traefik Router Parity
        rules:
          - alert: TraefikRouterTableMissing
            # Replaces TraefikRouterCountSkew, which was INERT from the day it
            # was written: it read traefik_router_open_connections, a series this
            # Traefik emits nowhere. Confirmed 2026-09-19, that name returns no
            # data at any timestamp in the retention window, so the rule could
            # never fire. It was meant to catch exactly the failure that then
            # went unnoticed for seven and a half hours the same morning.
            #
            # WHAT HAPPENED. A traefik pod started two seconds into kured's drain
            # of k8s-node4 and its init container did not fetch the
            # api-token-middleware archive. Traefik disables EVERY plugin when
            # one is missing, so the local real-ip and crowdsec plugins went too,
            # every router referencing traefik-real-ip@kubernetescrd became
            # invalid, and that pod answered 404 for every host on the estate.
            # One pod in three, so roughly a third of all requests.
            #
            # WHY THIS EXPRESSION. A pod in that state emits NO per-router series
            # at all, having no routers to instrument. Measured mid-outage: two
            # instances reported 154 and 155 routers while the broken third was
            # absent from traefik_router_requests_total entirely. So compare the
            # pods reporting router metrics against the pods reporting anything;
            # traefik_config_last_reload_success is one series per pod and
            # survives a broken router table.
            #
            # Do NOT go back to comparing router COUNTS between pods. A router
            # series exists only once that pod has served the route, and load
            # balancing is uneven, so the live spread is 102/81/87 and a
            # max-minus-min test would fire permanently. That is the trap the
            # original rule fell into, on top of the dead metric.
            #
            # Validated against the incident: reads 1 at 06:00 UTC while broken,
            # 0 after the pod was replaced, min 0 / max 1 across the 7h window.
            #
            # for: 15m rides out a rollout, where a fresh pod briefly has no
            # router series because it has not served a request yet. The roll
            # itself takes about a minute.
            expr: |
              (
                count(traefik_config_last_reload_success)
                -
                count(count by (instance) (traefik_router_requests_total))
              ) > 0
            for: 15m
            labels:
              severity: critical
              subsystem: traefik
            annotations:
              summary: "{{ $value | printf \"%.0f\" }} Traefik pod(s) serve no routers and 404 every host. Find the pod missing from router metrics and delete it: `kubectl get pods -n traefik`; confirm with `kubectl logs -n traefik <pod> -c traefik | grep -c 'middleware does not exist'` and `kubectl logs -n traefik <pod> -c download-plugins`."
      # Authentik walling-off guard. Fires when a must-stay-public carve-out URL
      # (job blackbox-authentik-walloff, targets in authentik_walloff_probe.tf)
      # starts returning an Authentik forward-auth 302. probe_success==0 there
      # means blackbox's fail_if_header_matches caught a Location -> Authentik:
      # a path-scoped `auth = "none"` carve-out was clobbered (TF revert, deploy,
      # ingress_factory default flipping back to auth="required"). lane=security
      # routes it to the slack-security receiver, which posts to #alerts
      # (#security abandoned 2026-06-25; Slack-only, no paging).
      - name: Authentik Walling Off
        rules:
          - alert: AuthentikWallingOffPublicPath
            # probe_failed_due_to_regex==1 means the response's Location header
            # matched Authentik — the precise walling-off signature, independent
            # of status code. (We deliberately do NOT alert on bare
            # probe_success==0: with the broad valid_status_codes, a 404 carve-out
            # is success, and a 5xx/DNS/TLS failure is a DIFFERENT failure mode
            # already covered by reachability alerts — not a forward-auth wall.)
            # for:10m rides out scrape blips / brief Traefik restarts.
            expr: probe_failed_due_to_regex{job="blackbox-authentik-walloff"} == 1
            for: 10m
            labels:
              severity: warning
              lane: security
              subsystem: authentik
            annotations:
              summary: "Public path walled off by Authentik: {{ $labels.service }} ({{ $labels.instance }})"
              description: "The must-stay-public URL {{ $labels.instance }} (carve-out `{{ $labels.service }}`) is failing its blackbox probe — most likely it now 302-redirects to Authentik SSO. A path-scoped `auth = \"none\"` carve-out probably regressed (TF revert / deploy / ingress_factory auth default flipping back to \"required\"). Native-client / public / webhook / WebSocket / SPA-XHR traffic to this endpoint is broken for strangers and machines. Check the owning stack's ingress_factory `auth` + `ingress_path`, and curl the URL: `curl -sI '{{ $labels.instance }}'` — a Location to authentik.viktorbarzin.me confirms the regression. Probe config + target list: stacks/monitoring/modules/monitoring/authentik_walloff_probe.tf."
      # pfSense / egress alerts (added 2026-06-28 after the 2026-06-27 WAN/egress
      # black-hole incident: pfSense VMID 101 stopped passing internet egress for
      # ~20min while internal routing + Unbound stayed up; only a reboot
      # recovered it, and NOTHING alerted — the cloudflared replica metric stayed
      # green and there was no egress probe). Probe metrics come from the
      # blackbox scrape jobs wan-gateway-icmp / internet-egress-icmp /
      # internet-egress-dns (extraScrapeConfigs). Criticals route to
      # slack-critical via the severity=critical child route; WAN/egress-down
      # inhibits the downstream egress symptoms (see inhibit_rules).
      # Runbook: docs/runbooks/opnsense-egress.md.
      # Backup MX (mx2, Oracle relay; ADR-0019). Warnings, not criticals: a
      # down/stuck backup MX only matters during a PRIMARY outage, and the
      # queue is empty in normal operation. Runbook: docs/runbooks/backup-mx.md.
      - name: Backup MX
        rules:
          - alert: VpnTransportDown
            # Per-transport, so the alert names which one. 10m rides out an
            # xray rollout; the probe interval is 2m so that is 5 samples.
            expr: probe_success{job="vpn-transports"} == 0
            for: 10m
            labels:
              severity: warning
              subsystem: vpn
            annotations:
              summary: "VPN transport {{ $labels.transport }} ({{ $labels.pop }}) not answering for >10m"
              description: "blackbox tcp_connect to {{ $labels.instance }} has failed for >10m, so the {{ $labels.transport }} transport is listed on vpn.viktorbarzin.me and handed out by the subscription while not accepting connections. home/cloudflare targets are in-cluster origins — check `kubectl -n xray get pods` and the shadowsocks LB. oci targets are on mx2 (92.5.132.215) — check the VM and the OCI security list. Portal runbook: ~/code/vpn-portal/DEPLOY.md."
          - alert: BackupMxDown
            # In-cluster blackbox TCP-connect to the reserved public IP:25.
            expr: max(probe_success{job="backup-mx-smtp"}) == 0
            for: 15m
            labels:
              severity: warning
              subsystem: mail
            annotations:
              summary: "Backup MX (mx2.viktorbarzin.me:25) unreachable for >15m"
              description: "The Oracle Always-Free backup MX is not answering TCP:25 from the cluster for >15m. It only carries mail during a primary outage, but if it's down then, mail would fall back to sender-MTA retry. Check the VM (Oracle idle-reclamation? free-tier change?) — `ssh -i ~/.ssh/backup-mx ubuntu@92.5.132.215` or the OCI console; rebuild via `tg apply -replace=oci_core_instance.mx2`. Runbook: docs/runbooks/backup-mx.md."
          - alert: BackupMxQueueStuck
            # Deferred mail on mx2 for >2h WHILE the primary is up = a drain
            # problem (WireGuard tunnel / primary exemption), NOT a legit outage
            # backlog (queue growth during a real outage is expected + good, and
            # the primary being down suppresses this via the AND).
            expr: (max(postfix_queue_size{node="mx2",queue="deferred"}) > 0) and (max(kube_deployment_status_replicas_available{namespace="mailserver",deployment="mailserver"}) > 0)
            for: 2h
            labels:
              severity: warning
              subsystem: mail
            annotations:
              summary: "Backup MX has deferred mail for >2h while the primary is up"
              description: "mx2 is holding deferred mail it cannot drain to the primary even though the mailserver is running — the drain path (WireGuard tunnel 10.3.2.10 -> 10.0.20.1:25, or the primary's 10.3.2.10 exemption) is likely broken. On mx2: `sudo postqueue -p` for the deferral reason, `sudo postqueue -f` to retry. Runbook: docs/runbooks/backup-mx.md."
      # Status / failover page (mx2 second tenant, nginx + gatus; ADR-0020).
      # "Watch the watcher": during a homelab outage the Cloudflare Worker
      # serves this page's /error.html to visitors of every proxied host — so
      # the cluster's Prometheus must watch the page itself. Probe metrics come
      # from the status-page-https blackbox job (extraScrapeConfigs): in-cluster
      # HTTPS GET traversing cluster egress -> internet -> mx2. Warning, not
      # critical (same rationale as Backup MX: the page only MATTERS during a
      # primary outage; nothing user-facing breaks in normal operation).
      # Runbook: docs/runbooks/backup-mx.md.
      - name: Status Page
        rules:
          - alert: StatusPageDown
            # In-cluster blackbox HTTPS GET of the public page (http_2xx
            # module: 2xx-after-redirects + valid TLS). Single target — max()
            # collapses it to one clean series, mirroring BackupMxDown.
            expr: max(probe_success{job="status-page-https"}) == 0
            for: 10m
            labels:
              severity: warning
              subsystem: status-page
            annotations:
              summary: "Status/failover page https://status.viktorbarzin.me unreachable for >10m"
              description: "The external status/failover page on mx2 (nginx + gatus, ADR-0020) has failed its in-cluster HTTPS probe for >10m. During a homelab outage the Cloudflare Worker serves this page's /error.html to visitors of all proxied hosts — while it is down, outage error pages degrade to the Worker's inline fallback HTML. Check gatus/nginx on mx2: `ssh -i ~/.ssh/backup-mx ubuntu@92.5.132.215` or the OCI console. NOTE: if BackupMxDown (TCP:25, same VM) fires simultaneously, the whole VM — or our own egress (see WANGatewayUnreachable/InternetEgressDown) — is the problem, not nginx. Runbook: docs/runbooks/backup-mx.md."
      # Tatkova Gradina, the web shop Ivan Petrov runs with his father
      # (stacks/tatkovagradina; Forgejo viktor/tatkovagradina issue #33). The
      # shop's owner wants an email at the shop's own address when the shop
      # is down. `recipient` is the shop's Authentik account
      # (tatkovabiogradina@gmail.com, the mailbox Ivan's father signs in
      # with), so the notify pipe sends it to that account's default Channels
      # and nobody else (docs/runbooks/notify-pipe.md). Probe metrics come
      # from the tatkovagradina-shop blackbox job (extraScrapeConfigs): the
      # health check and the home page, one alert per URL. Until launch the
      # host is the demo; at launch (SHOP_LAUNCHED=true) point the job at
      # tatkovagradina.com.
      - name: Tatkova Gradina shop
        rules:
          - alert: TatkovaGradinaShopDown
            expr: probe_success{job="tatkovagradina-shop"} == 0
            for: 5m
            labels:
              severity: warning
              subsystem: tatkovagradina
              recipient: "tatkovabiogradina@gmail.com"
            annotations:
              summary: "Tatkova Gradina shop {{ $labels.page }} ({{ $labels.instance }}) failing for >5m"
              description: "The blackbox probe of {{ $labels.instance }} has not answered 2xx over HTTPS for 5 minutes. /healthz failing means the app pod is down or not ready: `kubectl -n tatkovagradina get pods`, `kubectl -n tatkovagradina logs deploy/tatkovagradina`. Only the home page failing means the pod answers but rendering the page fails (the database, or an error in the page): check GlitchTip project tatkovagradina-server. Both failing with other sites down too: Traefik or the cluster. This alert goes only to the shop's mailbox (label recipient)."
              notification_title: "Магазинът Tatkova Gradina не работи"
              notification_body: "Проверката на {{ $labels.instance }} не получава отговор от 5 минути. Клиентите вероятно не могат да отворят магазина. Ще получите още един имейл, когато магазинът отново работи. Ако не се оправи скоро, обадете се на Viktor Barzin."
              notification_resolved_title: "Магазинът Tatkova Gradina отново работи"
              notification_resolved_body: "{{ $labels.instance }} отново отговаря нормално."
      # pages.viktorbarzin.me login-free paths (job blackbox-pages-public,
      # docs/plans/2026-11-12-pages-public-paths-monitoring-design.md). Per
      # target, so the alert names which path broke.
      - name: Pages public paths
        rules:
          - alert: PagesPublicPathDown
            expr: probe_success{job="blackbox-pages-public"} == 0
            for: 10m
            labels:
              severity: warning
              subsystem: pages
            annotations:
              summary: "pages.viktorbarzin.me {{ $labels.service }} failing for >10m"
              description: "{{ $labels.instance }} has not given the expected answer for >10m (200, no redirect, CORS *, and on /p/ and /c/ the CSP sandbox and the canary text). All pages-* targets down: the learn pod or Traefik. Only pages-public-link and pages-public-shell: the canary's public link symlink (p/<token> in viktor/pages) is gone. Only pages-bundle: the canary was republished and its cap changed; put the new cap in local.pages_canary_cap (stacks/monitoring authentik_walloff_probe.tf). Only pages-public-shell: the shell handle in the learn Caddyfile. A 302 to Authentik on any of them is a walled-off carve-out (AuthentikWallingOffPublicPath fires too). Check: `curl -sI '{{ $labels.instance }}'`."
          - alert: PagesPublicProbeMissing
            expr: absent(up{job="blackbox-pages-public"})
            for: 30m
            labels:
              severity: warning
              subsystem: pages
            annotations:
              summary: "The blackbox-pages-public scrape job has no series"
              description: "Nothing is probing the pages login-free paths, so PagesPublicPathDown cannot fire. Check the job in prometheus_chart_values.tpl and the blackbox-exporter in the monitoring namespace."
      - name: Loki
        rules:
          - alert: LokiStreamLimitNear
            # Streams are the unit Loki's global cap counts, and hitting it
            # REJECTS NEW STREAMS FOR EVERY SERVICE in the homelab, not just
            # the noisy one — a whole service can go silently unlogged. On
            # 2026-08-15 this sat pinned at exactly 5000/5000 for an unknown
            # length of time with nobody able to see it: Loki was not scraped,
            # so no loki_* series existed at all.
            expr: loki_ingester_memory_streams / 5000 > 0.8
            for: 15m
            labels:
              severity: warning
              subsystem: loki
            annotations:
              summary: "Loki is using {{ $value | humanizePercentage }} of its 5000-stream global cap"
              description: "loki_ingester_memory_streams has been above 80% of max_global_streams_per_user for 15m. At 100% Loki rejects NEW streams for every tenant of the homelab with reason=stream_limit, so a newly-deployed or newly-chatty service simply stops being logged. Streams are held for chunk_idle_period (stacks/monitoring/modules/monitoring/loki.yaml) after their last line, so the usual cause is short-lived pods — CronJob runs — accumulating faster than they expire; check `topk(10, count by (namespace) (count_over_time({namespace=~\".+\"}[5m])))` for who is actually writing versus merely resident. Raising the cap is the last resort, not the first: it trades memory for a symptom."
          - alert: LokiDiscardingSamples
            # The consequence alert. Distinct from the gauge above: this fires
            # only once log lines are actually being thrown away.
            expr: sum(rate(loki_discarded_samples_total[10m])) > 0
            for: 10m
            labels:
              severity: critical
              subsystem: loki
            annotations:
              summary: "Loki is discarding log samples ({{ $value | printf \"%.2f\" }}/s)"
              description: "loki_discarded_samples_total is increasing, so log lines are being dropped and will never be queryable. Check the `reason` label: stream_limit means the global stream cap (see LokiStreamLimitNear); rate_limit means ingestion throughput; per_stream_rate_limit means one very chatty stream. Runbook: docs/architecture/monitoring.md."
      - name: London site
        rules:
          - alert: LondonTunnelDown
            # ICMP from the cluster to the Flint's tunnel address. Every London
            # internet drop also takes the tunnel down, so short outages are
            # reported afterwards by the drop event (Loki rule
            # LondonInternetDrop); this only posts live for long ones.
            expr: probe_success{job="london-flint-icmp"} == 0
            for: 10m
            labels:
              severity: warning
              subsystem: london
            annotations:
              summary: "London Flint unreachable over the site-to-site tunnel (>10m)"
              description: "Blackbox ICMP from the cluster to 10.3.2.6 has failed for >10m. Either London's internet is down (the Flint's probe reports the drop once it returns), the WireGuard tunnel is stuck (toggle GL -> VPN -> WireGuard Client), or the Flint is off. Design: docs/plans/2026-09-27-london-flint-main-router.md; settings: docs/architecture/london-site.md."
      - name: Alexa assistant
        # The London Echo skill (stacks/alexa-assistant, viktor/alexa-assistant).
        # Counters are created at 0 on startup, so increase() sees the first event.
        rules:
          - alert: AlexaAssistantErrors
            # Turns that failed: a revoked agent-api token, agent-api or T3 down.
            expr: increase(alexa_turns_total{outcome="error"}[15m]) > 2
            labels:
              severity: warning
              subsystem: alexa-assistant
            annotations:
              summary: "Alexa assistant: voice turns are failing"
              description: "More than two Alexa turns failed in 15 minutes. Check the app logs (homelab logs query '{namespace=\"alexa-assistant\"}'), the `alexa` Caller line in /etc/terminal-lobby-tokens, and agent-api."
          - alert: AlexaDeliveryExhausted
            # A Result used all 12 Delivery attempts and is now held for its Person.
            expr: increase(alexa_deliveries_total{outcome="exhausted"}[1h]) > 0
            labels:
              severity: info
              lane: event
              subsystem: alexa-assistant
            annotations:
              summary: "Alexa assistant: a result could not be delivered"
              description: "A finished job's result used all Delivery attempts and is held until its Person opens the skill. Usually ha-london is down, the Routine is off, or the delivery boolean was left on by hand."
          - alert: AlexaHaUnreachable
            expr: increase(alexa_ha_calls_total{outcome="error"}[1h]) > 2
            labels:
              severity: warning
              subsystem: alexa-assistant
            annotations:
              summary: "Alexa assistant cannot reach the ha-london delivery webhook"
              description: "More than two webhook calls to ha-london failed in an hour, so results are not being spoken. ha-london has no uptime monitor of its own; check https://ha-london.viktorbarzin.me."
      - name: Site agents
        rules:
          - alert: SiteAgentSyncStale
            # Each site router's site-agent long-polls stacks/wifi every 50 s;
            # the app records the last sync per site, and only for sites that
            # have synced. No sync for 10 minutes means that router runs on its
            # last saved state and registry changes do not reach it.
            expr: time() - max by (site) (wifi_site_last_sync_timestamp_seconds) > 600
            for: 5m
            labels:
              severity: warning
              subsystem: site-agent
            annotations:
              summary: "The {{ $labels.site }} router has not synced with the device registry for over 10 minutes"
              description: "site-agent on the {{ $labels.site }} router keeps its last saved state, so nothing breaks, but registry changes on devices.viktorbarzin.me do not reach it. Check the agent on the router (logread -e site-agent | tail; /etc/init.d/site-agent status) and the app (kubectl -n wifi get pods). Runbook: docs/runbooks/site-agent.md."
      # The device registry (stacks/wifi) is the only writer of the Headscale
      # policy: the base from Vault secret/headscale plus one grant per Device
      # role (ADR-0059 phase 2). It compares the live policy with the one it
      # wants every minute and pushes on a difference. The wifi app exports
      # these gauges only while TAILNET_PUSH is on.
      # Runbook: docs/runbooks/headscale-policy.md.
      # Tests: tests/device-registry-tailnet-alerts.test.sh.
      - name: Device registry tailnet
        rules:
          - alert: HeadscalePolicyPushStale
            # The gauge is 0 until the first sync, so a registry that never
            # matched the live policy fires too. HeadscaleDown inhibits it.
            expr: time() - wifi_tailnet_policy_last_in_sync_timestamp_seconds > 3600
            for: 5m
            labels:
              severity: warning
              subsystem: vpn
            annotations:
              summary: "The device registry has not matched the Headscale policy for over an hour"
              description: "The live tailnet policy may lack recent Device role or link changes, or still hold old ones; the last good policy stays in force. wifi_tailnet_sync_ok and the app log say why: homelab logs query '{namespace=\"wifi\"} |= \"tailnet\"'. Unauthorized means the key in Vault secret/wifi headscale_api_key is wrong or expired; refused means Headscale's check rejected the base or a role grant. Runbook: docs/runbooks/headscale-policy.md."
          - alert: HeadscalePolicyPushFailing
            # Headscale checks the whole policy, so one role grant that breaks
            # a base `tests` entry refuses the push for every device. 10m rides
            # out a Headscale restart (Recreate) without waiting the hour
            # PushStale does. HeadscaleDown inhibits it.
            expr: wifi_tailnet_sync_ok == 0
            for: 10m
            labels:
              severity: warning
              subsystem: vpn
            annotations:
              summary: "The device registry's tailnet push has failed for 10 minutes"
              description: "Every pass in the last 10 minutes failed, so no Device role or link change reaches the tailnet; the last good policy stays in force. The /admin page at devices.viktorbarzin.me shows the reason. Refused means Headscale's check rejected the policy, usually a role grant that breaks a tests entry in stacks/headscale/acl.hujson: change the role, the link or the base test. Unauthorized means the key in Vault secret/wifi headscale_api_key is wrong or expired. Runbook: docs/runbooks/headscale-policy.md."
          - alert: HeadscalePolicyDrift
            # The registry counts each tick where the live policy matched
            # neither what it wants nor what it last pushed, and writes its
            # own back. delta, not increase: the count comes from Postgres,
            # so a pod restart does not reset it.
            expr: delta(wifi_tailnet_policy_drift_count[1h]) > 0
            labels:
              severity: warning
              subsystem: vpn
            annotations:
              summary: "Something other than the device registry wrote the Headscale policy"
              description: "The live tailnet policy differed from what the registry last pushed, and the registry put its own back within a minute. The registry is the only writer, so find the other one: kubectl -n headscale logs deploy/headscale -c headscale | grep -i policy, and who used headscale-ui or an API key. Change the base in stacks/headscale/acl.hujson and apply instead. Runbook: docs/runbooks/headscale-policy.md."
          - alert: HeadscaleApiKeyExpiring
            expr: wifi_headscale_api_key_expiry_timestamp_seconds - time() < 14 * 86400
            labels:
              severity: warning
              subsystem: vpn
            annotations:
              summary: "The device registry's Headscale API key expires within 14 days"
              description: "Once it expires the registry cannot push the tailnet policy and HeadscalePolicyPushStale follows. Rotate it: mint a key with kubectl -n headscale exec deploy/headscale -c headscale -- headscale apikeys create --expiration 365d, store it with vault kv patch secret/wifi headscale_api_key=-, force the sync with kubectl -n wifi annotate externalsecret wifi-secrets force-sync=$(date +%s) --overwrite, and expire the old key after the next push succeeds. Runbook: docs/runbooks/headscale-policy.md."
      - name: Reels
        rules:
          - alert: ReelsWorkerDown
            # Each worker lane writes worker_beat every 15 s, idle or busy; the
            # web app exports the age at scrape time.
            expr: max by (lane) (reels_worker_beat_age_seconds) > 300
            for: 10m
            labels:
              severity: warning
              subsystem: reels
            annotations:
              summary: "Reels worker lane {{ $labels.lane }} has stopped"
              description: "The reels-worker {{ $labels.lane }} lane has not written its heartbeat for over 5 minutes, so imports, picking or renders are not running. Check the pod (kubectl -n reels get pods -l app=reels-worker) and its logs (homelab logs query '{namespace=\"reels\", container=\"worker\"}'). Plan: viktor/trip-reel docs/plans/2026-11-11-reels-web-app.md."
          - alert: ReelsQueueStuck
            expr: max by (lane) (reels_jobs_queued_oldest_seconds) > 900
            for: 5m
            labels:
              severity: warning
              subsystem: reels
            annotations:
              summary: "Reels {{ $labels.lane }} jobs have waited over 15 minutes"
              description: "The oldest queued job in the {{ $labels.lane }} lane is over 15 minutes old while the worker is up. A long import or render may be hogging the slow lane, or the worker is failing every claim; check the worker logs (homelab logs query '{namespace=\"reels\", container=\"worker\"}') and the job table (status running, heartbeat_at)."
      - name: Wealth
        # The wealth app's job processes (stacks/wealth jobs.tf; wealth repo
        # src/server/jobs/README.md). The main worker reads the queue state,
        # failed jobs and connector cards from the database every 30 s, so
        # these hold across restarts. One household's failing connector is
        # not here: its card turns red, and it is the household's to fix.
        rules:
          - alert: WealthJobsNotRunning
            # system.schedules completes every 10 minutes while the main
            # worker runs its cron. No completion in 30 minutes, or no series
            # at all (the worker is down or not scraped), means no connector,
            # quote, FX or ledger job is running.
            expr: |
              (time() - max(wealth_queue_last_completed_timestamp_seconds{queue="system.schedules"}) > 1800)
                or absent(wealth_queue_last_completed_timestamp_seconds{queue="system.schedules"})
            for: 15m
            labels:
              severity: warning
              subsystem: wealth
            annotations:
              summary: "wealth's background jobs are not running"
              description: "The wealth main worker has not completed its 10-minute system.schedules job for over 30 minutes, or exports no queue metrics, so connectors, quotes, FX rates and ledger revalues are not running. Check the pod (kubectl -n wealth get pods -l app=wealth-worker) and its logs (homelab logs query '{namespace=\"wealth\", container=\"jobs\"}'). Design: wealth repo src/server/jobs/README.md."
          - alert: WealthQueueStuck
            # A due job no worker has started. Connector jobs are worked one
            # at a time per queue and take seconds; an hour is a stuck worker.
            expr: max by (queue) (wealth_queue_oldest_ready_seconds) > 3600
            for: 15m
            labels:
              severity: warning
              subsystem: wealth
            annotations:
              summary: "wealth queue {{ $labels.queue }} has a job waiting over an hour"
              description: "The oldest due job on the wealth queue {{ $labels.queue }} has waited over an hour. Its process is down or stuck: engine.fire and engine.sweep are wealth-fire and wealth-sweep, every other queue is wealth-worker (kubectl -n wealth get pods -l component=jobs). Jobs are never retried, so nothing is lost but time."
          - alert: WealthEngineWorkerDown
            # The FIRE and Sweep processes work only their queues, so with no
            # job queued nothing else notices them gone.
            expr: |
              sum(up{namespace="wealth", service=~"wealth-(fire|sweep)"}) < 2
                or absent(up{namespace="wealth", service=~"wealth-(fire|sweep)"})
            for: 15m
            labels:
              severity: warning
              subsystem: wealth
            annotations:
              summary: "A wealth engine worker is down"
              description: "wealth-fire or wealth-sweep has not been scraped up for 15 minutes, so FIRE numbers or Sweeps queued for it will wait. Check kubectl -n wealth get pods -l component=jobs and the pod's logs."
          - alert: WealthSharedJobFailed
            # A run of a job every household shares (FX rates, quotes, the
            # ledger revalue, cost-of-living pages) threw or expired. Jobs
            # are never retried, so the next try is the next scheduled run.
            # The newest failed job's time comes from pg-boss's table, which
            # keeps failed jobs 7 to 30 days, so a worker restart does not
            # clear it. Fires for 26 hours after the last failure, so a daily
            # job that keeps failing stays one alert.
            expr: |
              (time() - max by (queue) (wealth_queue_last_failed_timestamp_seconds{queue=~"market.fx|market.quotes|ledger.revalue|col.refresh"})) < 26 * 3600
            labels:
              severity: warning
              subsystem: wealth
            annotations:
              summary: "wealth's shared job {{ $labels.queue }} failed"
              description: "A run of the wealth job {{ $labels.queue }} failed or expired in the last 26 hours. It is shared by every household: market.fx (ECB rates) and market.quotes (Yahoo closes) price every account, ledger.revalue (one job per household) writes the daily values, col.refresh fills the cost-of-living table. The error is in the logs: homelab logs query '{namespace=\"wealth\", container=\"jobs\"} |= \"job failed\"'. A 401, 403 or 429 from ECB or Yahoo is not retried; wait for the next scheduled run. Design: wealth repo src/server/jobs/README.md."
          - alert: WealthSharedJobStale
            # The newest completed job per queue, read from pg-boss's table.
            # Allowed age: market.fx and market.quotes run on weekdays only,
            # so 26 h Tuesday to Friday (UTC) and 74 h Saturday to Monday,
            # which covers Friday's run through Monday's; ledger.revalue runs
            # nightly (26 h); col.refresh on Sundays (7 days + 3 h). The
            # nightly revalue completion is its fan-out job; a household's
            # revalue that throws is WealthSharedJobFailed. The absent()
            # branch covers a worker that reads the queues but finds no
            # completed fx, quotes or revalue job within pg-boss's retention
            # (7 to 14 days); col.refresh has none until its first Sunday.
            # A worker that is down is WealthJobsNotRunning, and a queue
            # already alerting as failed is not repeated here.
            expr: |
              (
                (time() - max by (queue) (wealth_queue_last_completed_timestamp_seconds{queue=~"market.fx|market.quotes"}))
                  > on() group_left() (vector(26 * 3600) and on() (day_of_week() >= 2 <= 5) or on() vector(74 * 3600))
                or
                (time() - max by (queue) (wealth_queue_last_completed_timestamp_seconds{queue="ledger.revalue"})) > 26 * 3600
                or
                (time() - max by (queue) (wealth_queue_last_completed_timestamp_seconds{queue="col.refresh"})) > (7 * 24 + 3) * 3600
                or
                (
                  (
                    absent(wealth_queue_last_completed_timestamp_seconds{queue="market.fx"})
                      or absent(wealth_queue_last_completed_timestamp_seconds{queue="market.quotes"})
                      or absent(wealth_queue_last_completed_timestamp_seconds{queue="ledger.revalue"})
                  )
                    and on() (max(wealth_queue_metrics_scrape_ok) == 1)
                )
              )
                unless on(queue) ALERTS{alertname="WealthSharedJobFailed", alertstate="firing"}
            for: 15m
            labels:
              severity: warning
              subsystem: wealth
            annotations:
              summary: "wealth's shared job {{ $labels.queue }} has not completed on schedule"
              description: "No {{ $labels.queue }} job has completed within its schedule (market.fx weekdays 17:30 UK, market.quotes weekdays 22:30 UK, ledger.revalue nightly 23:15 UK, col.refresh Sundays 04:20 UK), while the main worker is running. Prices, FX rates or the daily values are going stale for every household. Look for expired or stuck jobs on the queue (homelab k8s db wealth -- \"select state, count(*) from pgboss.job where name = '{{ $labels.queue }}' group by state\") and the worker logs (homelab logs query '{namespace=\"wealth\", container=\"jobs\"}'). Design: wealth repo src/server/jobs/README.md."
          - alert: WealthEngineJobFailed
            # A FIRE or Sweep job ran and threw: the engine rejected the Plan
            # (a schema the solver does not take, a bad withdrawal order) or
            # the job ran out of time (engine.fire 15 min, engine.sweep 60
            # min). FIRE numbers then stay stale for that Plan, and a monthly
            # run that throws for every Plan leaves every household's stale.
            # Jobs are never retried. Same shape as WealthSharedJobFailed:
            # the newest failed job's time from pg-boss's table (kept 30
            # days), read by the main worker, so a restart of any job
            # process does not clear it.
            expr: |
              (time() - max by (queue) (wealth_queue_last_failed_timestamp_seconds{queue=~"engine.fire|engine.sweep"})) < 26 * 3600
            labels:
              severity: warning
              subsystem: wealth
            annotations:
              summary: "wealth's {{ $labels.queue }} jobs failed"
              description: "A wealth {{ $labels.queue }} job failed in the last 26 hours (engine.fire solves a Plan's FIRE numbers on save and monthly; engine.sweep runs a Sweep from the Sweeps tab). The Plan's FIRE numbers or Sweep did not update. The error is in the logs: homelab logs query '{namespace=\"wealth\", container=\"jobs\"} |= \"job failed\"'; failed jobs: homelab k8s db wealth -- \"select id, data->>'planId', output from pgboss.job where name = '{{ $labels.queue }}' and state = 'failed' order by created_on desc limit 10\". Jobs are not retried: a save or Solve now runs FIRE again. Design: wealth repo src/server/jobs/README.md."
          - alert: WealthFireMonthlyStale
            # Every scheduled Plan (each household's main Plan at least) gets
            # an engine.fire job on the 1st between 03:00 and 04:59 UK
            # (syncFireSchedules), so from the 2nd (UTC) on some engine.fire
            # job must have completed since the month began. The fire queue
            # keeps completed jobs 30 days, so the newest completion is still
            # in pg-boss's table. The absent() branch covers a queue with no
            # completed job at all while the main worker reads the queues.
            # Not repeated while WealthEngineJobFailed fires for engine.fire.
            expr: |
              (
                (time() - max(wealth_queue_last_completed_timestamp_seconds{queue="engine.fire"}))
                  > on() ((day_of_month() - 1) * 86400 + hour() * 3600 + minute() * 60)
                or
                (
                  absent(wealth_queue_last_completed_timestamp_seconds{queue="engine.fire"})
                    and on() (max(wealth_queue_metrics_scrape_ok) == 1)
                )
              )
                and on() (day_of_month() >= 2)
                unless on() ALERTS{alertname="WealthEngineJobFailed", queue="engine.fire", alertstate="firing"}
            for: 1h
            labels:
              severity: warning
              subsystem: wealth
            annotations:
              summary: "wealth's monthly FIRE run has not completed this month"
              description: "No engine.fire job has completed since the 1st of this month, so the monthly FIRE run (the 1st, 03:00 to 04:59 UK, one job per scheduled Plan) did not run or did not finish, and every household's FIRE numbers are a month old or more. Check the schedules and jobs (homelab k8s db wealth -- \"select name, key, cron from pgboss.schedule where name = 'engine.fire'\" and \"select state, count(*) from pgboss.job where name = 'engine.fire' group by state\"), the wealth-fire pod (kubectl -n wealth get pods -l app=wealth-fire) and the logs (homelab logs query '{namespace=\"wealth\", container=\"jobs\"}'). Design: wealth repo src/server/jobs/README.md."
          - alert: WealthConnectorKindFailing
            # One household's failing connector is its red card, not an
            # alert. This fires while a connector kind has red cards and no
            # green one: the broker or our connector is broken for every
            # household that has the kind. wealth_connectors counts the
            # cards by status from the connectors table, so the alert holds
            # across worker restarts until a run turns a card green. Only
            # the latest run of each card counts, so the rule needs no time
            # window for daily kinds or Fidelity's twice-monthly runs. CSV is
            # left out: it runs on a member's upload, and a bad file is
            # theirs to fix.
            expr: |
              max by (kind) (wealth_connectors{status="failing", kind!="csv"}) > 0
                unless on(kind) (max by (kind) (wealth_connectors{status="ok"}) > 0)
            labels:
              severity: warning
              subsystem: wealth
            annotations:
              summary: "wealth's {{ $labels.kind }} connector is failing for every household"
              description: "Every {{ $labels.kind }} connector that has run is failing ({{ $value }} red cards, no green one), so the broker or the connector code is broken for everyone, not one household's credentials. The alert holds until a run turns a card green. Cards: homelab k8s db wealth -- \"select status, last_run_at, last_error from connectors where kind = '{{ $labels.kind }}'\"; runs: homelab k8s db wealth -- \"select status, error_code, error, finished_at from connector_runs where kind = '{{ $labels.kind }}' order by started_at desc limit 20\". Connectors make one attempt per run and stop at the first 401, 403 or 429. Design: wealth repo src/connectors/README.md."
      - name: Wrongmove
        # The Wrongmove app in immovika/realestate-crawler web/ (stacks/real-estate-crawler
        # wrongmove.tf). The web server reads these families from Postgres when
        # Prometheus scrapes it (web/src/server/gauges.server.ts and
        # ingest/run-gauges.server.ts), so they hold across restarts, and every
        # web pod exports the same values: each rule takes the max over pods.
        # A read that fails leaves the families without series, which
        # WrongmoveSiteFreshnessMissing catches. Viktor is subscribed to this
        # whole group on Slack at notify.viktorbarzin.me, so a rule added here
        # reaches him with no other step.
        rules:
          - alert: WrongmoveSiteStale
            # Gate A's freshness rule (realestate-crawler web/quality/gates/
            # freshness.ts): each scrape schedule counts on its own, and its
            # newest sighting must be under 24 hours old. Every schedule runs
            # daily (web/src/server/ingest/schedules.server.ts), and a sweep
            # sets last_seen on each listing it stores from its first page on,
            # so the next run refreshes the newest one before 24 hours pass.
            expr: |
              time() - max by (listing_site, listing_type) (wrongmove_site_newest_seen_timestamp_seconds) > 24 * 3600
            for: 15m
            labels:
              severity: warning
              subsystem: wrongmove
            annotations:
              summary: "Wrongmove has not seen a {{ $labels.listing_site }} {{ $labels.listing_type }} listing for over 24 hours"
              description: "The newest last_seen of {{ $labels.listing_site }} {{ $labels.listing_type }} listings is over 24 hours old, so the daily sweep did not run or stored nothing. Check that the CronJob wrongmove-scrape-{{ $labels.listing_site }}-{{ $labels.listing_type }} is not suspended (kubectl -n wrongmove get cronjobs), then the newest runs: homelab k8s db wrongmove -- \"select started_at, finished_at, outcome, requests_by_status from scrape_runs where listing_site = '{{ $labels.listing_site }}' and listing_type = '{{ $labels.listing_type }}' order by started_at desc limit 5\". The sweep runs on the worker: homelab logs query '{namespace=\"wrongmove\", container=\"worker\"}'."
          - alert: WrongmoveScrapeBlocked
            # The newest finished run of a schedule ended blocked: the site
            # answered 401, 403 or 429, and the run sent nothing more. The
            # value holds until the next run of the schedule finishes, so a
            # daily schedule that stays blocked is one alert.
            expr: |
              max by (listing_site, listing_type) (wrongmove_site_last_run_outcome{outcome="blocked"}) == 1
            labels:
              severity: warning
              subsystem: wrongmove
            annotations:
              summary: "Wrongmove's last {{ $labels.listing_site }} {{ $labels.listing_type }} scrape was blocked"
              description: "The newest finished {{ $labels.listing_site }} {{ $labels.listing_type }} scrape run ended blocked: the site answered 401, 403 or 429, and the run stopped. Do not retry by hand from the devvm, which shares the home address. Statuses: homelab k8s db wrongmove -- \"select started_at, finished_at, requests_by_status from scrape_runs where listing_site = '{{ $labels.listing_site }}' and listing_type = '{{ $labels.listing_type }}' order by started_at desc limit 5\"."
          - alert: WrongmoveQueueFailing
            # A scrape or alert job (ingest.* and alerts.* pg-boss queues)
            # failed. The newest failure's time comes from pg-boss's job
            # table, so a worker restart does not clear it. Fires for 26
            # hours after the last failure, so a daily job that keeps failing
            # stays one alert.
            expr: |
              (time() - max by (queue) (wrongmove_queue_last_failed_timestamp_seconds{queue=~"(ingest|alerts)[.].+"})) < 26 * 3600
            labels:
              severity: warning
              subsystem: wrongmove
            annotations:
              summary: "Wrongmove job {{ $labels.queue }} failed"
              description: "A job of the pg-boss queue {{ $labels.queue }} failed in the last 26 hours. Its error is the job's output: homelab k8s db wrongmove -- \"select id, completed_on, output from pgboss.job where name = '{{ $labels.queue }}' and state = 'failed' order by completed_on desc limit 5\". Worker logs: homelab logs query '{namespace=\"wrongmove\", container=\"worker\"} |= \"{{ $labels.queue }}\"'."
          - alert: WrongmoveQueueStuck
            # A due job has waited over an hour and no job of its queue
            # finished in the last hour: the worker is down, hung on one job,
            # or not working the queue. A backlog the worker is draining does
            # not fire: the worker takes one job at a time per queue, and the
            # first OnTheMarket sweeps of 2026-12-02 queued about 150 detail
            # batches of about 9 minutes each, whose oldest waited for hours
            # while a batch finished every 9 minutes. wrongmove_jobs_total is
            # the worker's own counter of finished jobs (completed or failed),
            # so a worker that is down has no series and the rule fires.
            expr: |
              max by (queue) (wrongmove_queue_oldest_ready_seconds) > 3600
                unless on (queue)
                  label_replace(sum by (job_name) (increase(wrongmove_jobs_total[1h])) > 0, "queue", "$1", "job_name", "(.+)")
            for: 15m
            labels:
              severity: warning
              subsystem: wrongmove
            annotations:
              summary: "Wrongmove queue {{ $labels.queue }} has a job waiting over an hour"
              description: "The oldest due job of the pg-boss queue {{ $labels.queue }} has waited over an hour and no job of that queue finished in the last hour, so the worker is down, hung on one job of that queue, or not working it. Check the worker: kubectl -n wrongmove get deploy wrongmove-worker, homelab metrics query 'wrongmove_jobs_active{job_name=\"{{ $labels.queue }}\"}', and its logs: homelab logs query '{namespace=\"wrongmove\", container=\"worker\"} |= \"{{ $labels.queue }}\"'."
          - alert: WrongmoveSiteFreshnessMissing
            # Without the series WrongmoveSiteStale cannot fire for the site.
            # The web server exports it once the site has a listing, so this
            # also catches a web server that is down, not scraped, or failing
            # its database read. An hour covers a rollout. OpenRent is
            # deferred from launch (2026-12-02) and has no listings, so its
            # term would fire with no end: add
            # absent(...{listing_site="openrent"}) when its sweep launches.
            expr: |
              absent(wrongmove_site_newest_seen_timestamp_seconds{listing_site="rightmove"})
                or absent(wrongmove_site_newest_seen_timestamp_seconds{listing_site="onthemarket"})
            for: 1h
            labels:
              severity: warning
              subsystem: wrongmove
            annotations:
              summary: "Wrongmove exports no {{ $labels.listing_site }} freshness"
              description: "No Wrongmove web pod has exported wrongmove_site_newest_seen_timestamp_seconds for {{ $labels.listing_site }} for an hour, so WrongmoveSiteStale cannot fire for it. Either the site has no listings yet, the web server is down or not scraped (up{namespace=\"wrongmove\", service=\"wrongmove\"}), or its database read fails: homelab logs query '{namespace=\"wrongmove\", container=\"wrongmove\"} |= \"metrics read failed\"'."
          - alert: WrongmoveCacheFeedStalled
            # Each web pod keeps its own cache of searches, cards and details
            # and clears entries from the property_changes feed, which it
            # reads every 30 s (realestate-crawler spec 003,
            # monitor.feed-lag-alert). A pod that has not read the feed for
            # 2 minutes already answers from the database, so nothing stale
            # is served, but the cache stops saving work. The series carry no
            # pod label; instance is the pod's address. A pod that is gone has
            # no series, so only live pods are judged. The expression waits
            # the whole 5 minutes itself, so the rule has no `for`: a `for`
            # would add its time to the 5 minutes.
            expr: |
              max by (instance) (time() - wrongmove_cache_feed_last_read_timestamp_seconds) >= 300
            labels:
              severity: warning
              subsystem: wrongmove
            annotations:
              summary: "A Wrongmove web pod has not read its cache's change feed for 5 minutes"
              description: "The Wrongmove web pod at {{ $labels.instance }} last read the property_changes feed {{ $value | humanizeDuration }} ago. It skips its cache until it reads the feed again, so answers stay correct but every search and detail goes to Postgres. Check its logs: homelab logs query '{namespace=\"wrongmove\", container=\"wrongmove\"} |= \"cache\"', and the feed's newest row: homelab k8s db wrongmove -- \"select max(id), max(changed_at) from property_changes\"."
          # The AI spend cap (launch plan: "hard cap enforced in code with an
          # alert"). Every Anthropic request goes through the budget guard
          # (web/src/server/ai/budget.server.ts), which reserves its cost in
          # ai_spend_ledger only while the month's spend stays within
          # AI_MONTHLY_BUDGET_USD, so the spend never passes the budget.
          # wrongmove_ai_spend_usd{month} is that sum for the current UTC
          # month, read from the ledger by the web pods. wrongmove_ai_budget_usd
          # is the setting, exported by the web pods from boot and by the
          # worker from its first AI request. A budget of 0 turns AI off, and
          # the `> 0` keeps all three rules quiet then.
          - alert: WrongmoveAiSpendNearCap
            expr: |
              max(wrongmove_ai_spend_usd) / (max(wrongmove_ai_budget_usd) > 0) >= 0.8 < 1
            labels:
              severity: warning
              subsystem: wrongmove
            annotations:
              summary: "Wrongmove has spent {{ $value | humanizePercentage }} of this month's AI budget"
              description: "This UTC month's AI spend (wrongmove_ai_spend_usd) has passed 80% of AI_MONTHLY_BUDGET_USD (wrongmove_ai_budget_usd). At 100% the budget guard refuses every Anthropic request until the month ends. Spend by purpose: homelab k8s db wrongmove -- \"select purpose, state, count(*), sum(coalesce(actual_usd, reserved_usd)) from ai_spend_ledger where month = date_trunc('month', now() at time zone 'UTC')::date group by purpose, state\". The cap is AI_MONTHLY_BUDGET_USD in infra stacks/real-estate-crawler (wrongmove.tf and wrongmove-jobs.tf); raising it spends more money, so it is the owner's decision."
          - alert: WrongmoveAiSpendAtCap
            # The guard lets the spend reach the budget, never pass it. A
            # request that would pass it is refused, which
            # WrongmoveAiRequestsRefused reports even while the spend sits
            # just under 100%.
            expr: |
              max(wrongmove_ai_spend_usd) / (max(wrongmove_ai_budget_usd) > 0) >= 1
            labels:
              severity: critical
              subsystem: wrongmove
            annotations:
              summary: "Wrongmove has spent this month's AI budget"
              description: "This UTC month's AI spend (wrongmove_ai_spend_usd) has reached AI_MONTHLY_BUDGET_USD (wrongmove_ai_budget_usd), so the budget guard refuses every Anthropic request until the 1st of next month (UTC). Haiku work waits; the keyword rules and the OCR floor area reader still run. Spend by purpose: homelab k8s db wrongmove -- \"select purpose, state, count(*), sum(coalesce(actual_usd, reserved_usd)) from ai_spend_ledger where month = date_trunc('month', now() at time zone 'UTC')::date group by purpose, state\". The cap is AI_MONTHLY_BUDGET_USD in infra stacks/real-estate-crawler (wrongmove.tf and wrongmove-jobs.tf); raising it spends more money, so it is the owner's decision."
          - alert: WrongmoveAiRequestsRefused
            # wrongmove_ai_requests_refused_total{purpose} counts the
            # refusals of one process. A web pod makes it at boot at 0, so
            # increase() sees its first refusal. The worker makes it on its
            # first AI request, so a refusal then is the series' first
            # sample, already at 1, which increase() cannot see: the second
            # term catches a series above 0 that had no sample an hour ago.
            # Both terms hold for about an hour after the last refusal. Only
            # a pod whose budget is above 0 counts.
            expr: |
              sum by (purpose) (
                (
                  increase(wrongmove_ai_requests_refused_total[1h]) > 0
                    or (wrongmove_ai_requests_refused_total unless wrongmove_ai_requests_refused_total offset 1h) > 0
                )
                and on (instance) wrongmove_ai_budget_usd > 0
              )
            labels:
              severity: warning
              subsystem: wrongmove
            annotations:
              summary: "Wrongmove's AI budget refused a {{ $labels.purpose }} request"
              description: "The budget guard (realestate-crawler web/src/server/ai/budget.server.ts) refused an Anthropic request for {{ $labels.purpose }} in the last hour before sending it, because this month's spend plus the request's cost would pass AI_MONTHLY_BUDGET_USD. Nothing was spent on it. The alert holds for an hour after the last refusal. Refusals by pod: homelab metrics query 'wrongmove_ai_requests_refused_total > 0'. Spend by purpose: homelab k8s db wrongmove -- \"select purpose, state, count(*), sum(coalesce(actual_usd, reserved_usd)) from ai_spend_ledger where month = date_trunc('month', now() at time zone 'UTC')::date group by purpose, state\"."
      - name: Basket
        # The Basket app (Forgejo viktor/basket, stacks/basket): daily grocery
        # Prices from UK and Bulgarian Chains, one Source per Chain route. The
        # web pod reads these gauges from Postgres when Prometheus scrapes it
        # (basket specs/001-prices/contracts/metrics-and-alerts.md), so they
        # hold across restarts; each rule takes the max over pods. A Source
        # counts only while basket_source_active is 1: enabled, not retired,
        # and with a route. Viktor switches this group on at
        # notify.viktorbarzin.me; until then it reaches no one.
        rules:
          - alert: BasketSourceStopped
            # The newest finished Run of an active Source ended blocked (the
            # site answered 401, 403 or 429 and the Run sent nothing more),
            # failed, or empty (no Price seen). The value holds until that
            # Source's next Run finishes, so a daily Source that keeps
            # stopping is one alert, raised the day it stops.
            expr: |
              max by (source) (basket_source_last_run_outcome{outcome=~"blocked|failed|empty"}) == 1
                and on (source) max by (source) (basket_source_active) == 1
            labels:
              severity: warning
              subsystem: basket
            annotations:
              summary: "Basket's last {{ $labels.source }} run stopped without Prices"
              description: "The newest finished Run of Basket Source {{ $labels.source }} ended blocked, failed or empty. Read its last Runs: homelab k8s db basket -- \"select r.started_at, r.finished_at, r.outcome, r.stop_status, r.stop_reason, r.prices_seen, r.requests_by_status from run r join source s on s.id = r.source_id where s.slug = '{{ $labels.source }}' order by r.started_at desc limit 5\". stop_status 401, 403 or 429 is a real block by the site; stop_reason transport_unavailable or egress_unavailable means the fetch sidecar, chrome-service or the London proxy was missing, not the site; parse_error means the site changed its answer. Worker logs: homelab logs query '{namespace=\"basket\", container=\"worker\"}'. Do not retry the site by hand from the devvm, which shares the home address: the Source runs again on its own schedule."
          - alert: BasketSourceStale
            # The newest ok Run of an active Source is older than that
            # Source's freshness limit (freshness_days, 2 for most), so its
            # Prices no longer count as current in comparisons.
            expr: |
              time() - max by (source) (basket_source_last_good_run_timestamp_seconds) > max by (source) (basket_source_freshness_seconds)
                and on (source) max by (source) (basket_source_active) == 1
            for: 30m
            labels:
              severity: warning
              subsystem: basket
            annotations:
              summary: "Basket has no fresh {{ $labels.source }} Prices"
              description: "The newest ok Run of Basket Source {{ $labels.source }} is older than its freshness limit, so its Prices show as stale and are not ranked. If BasketSourceStopped also fires for it, start there. Otherwise its Runs did not happen: check the worker is up (kubectl -n basket get pods) and read the Source's last Runs: homelab k8s db basket -- \"select r.started_at, r.finished_at, r.outcome, r.stop_reason from run r join source s on s.id = r.source_id where s.slug = '{{ $labels.source }}' order by r.started_at desc limit 5\". Do not retry the site by hand from the devvm, which shares the home address."
      - name: Vermont access archive
        # stacks/vermont-access (infra#176): every day at 00:00 Sofia the
        # acs-archive CronJob copies the Vermont complex access-control events
        # into the vermont_access database and pushes per-device gauges to the
        # Pushgateway (job vermont-acs-archive), so a gap pages even when the
        # job itself exits 0. The nvr-log-archive CronJob (00:30) does the
        # same for the NVR's own log (job vermont-nvr-log-archive).
        rules:
          - alert: VermontAcsArchiveFailed
            # Same shape as BackupCronJobFailed: reason!="" is the whole-Job
            # failure, and the 24h bound stops it firing until someone deletes
            # the Job. The job exits 1 when any device did not answer.
            expr: |
              kube_job_status_failed{namespace="vermont-access", job_name=~"acs-archive-.*", reason!=""} > 0
                and on(namespace, job_name) (time() - kube_job_status_start_time) < 86400
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Vermont access archive run failed: {{ $labels.job_name }}"
              description: "The daily copy of the Vermont entrance panels' and back-door terminal's event log did not finish. vermont_acs_device_up shows which device did not answer. The busiest panel (.116) keeps about 9 days, so a few missed runs lose nothing; rerun with kubectl -n vermont-access create job --from=cronjob/acs-archive acs-archive-manual. Logs: homelab logs query '{namespace=\"vermont-access\"}'. Runbook: docs/runbooks/cameras-nvr-intercom.md, Архив на влизанията."
          - alert: VermontAcsArchiveGap
            # The pull starts 3 days before the newest archived event; if the
            # device no longer holds that event, it overwrote events the
            # archive never saw. The Pushgateway keeps the value until the
            # next run.
            expr: max by (device) (vermont_acs_gap{job="vermont-acs-archive"}) == 1
            labels:
              severity: warning
            annotations:
              summary: "Vermont access archive has a gap on device .{{ $labels.device }}"
              description: "10.77.1.{{ $labels.device }} had already overwritten events the archive had not copied, so some access events between the previous run and this one are lost. Usually the runs failed or did not run for over a week (.116 keeps about 9 days). Check the CronJob history (kubectl -n vermont-access get jobs) and the device's event rate."
          - alert: VermontAcsArchiveStale
            # Daily schedule, so 2 days allows one missed run and still
            # leaves about 7 days before .116 (about 9.4 days of buffer,
            # measured 2026-12-13) overwrites events the archive has not seen.
            expr: (time() - vermont_acs_last_run_timestamp_seconds{job="vermont-acs-archive"}) > 172800
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "Vermont access archive has not run for {{ $value | humanizeDuration }}"
              description: "The acs-archive CronJob in vermont-access normally runs every day at 00:00 Europe/Sofia. The busiest panel (.116) keeps about 9 days, so after about a week without a run it starts losing events. Check kubectl -n vermont-access get cronjob,jobs."
          - alert: VermontNvrLogArchiveFailed
            # Same shape as VermontAcsArchiveFailed, for the NVR log job.
            expr: |
              kube_job_status_failed{namespace="vermont-access", job_name=~"nvr-log-archive-.*", reason!=""} > 0
                and on(namespace, job_name) (time() - kube_job_status_start_time) < 86400
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "Vermont NVR log archive run failed: {{ $labels.job_name }}"
              description: "The daily copy of the Vermont NVR's Operation and Exception log (10.77.1.150:81) did not finish. vermont_nvr_log_up shows which search failed; the run stops at the first refused search to avoid repeated failed logins. The NVR keeps about two weeks, so a few missed runs lose nothing; rerun with kubectl -n vermont-access create job --from=cronjob/nvr-log-archive nvr-log-archive-manual. Logs: homelab logs query '{namespace=\"vermont-access\"}'. Runbook: docs/runbooks/cameras-nvr-intercom.md, Архив на влизанията."
          - alert: VermontNvrLogArchiveGap
            # The pull starts a day before the newest archived entry's day; if
            # the NVR no longer holds that entry, it overwrote entries the
            # archive never saw.
            expr: max by (log_type) (vermont_nvr_log_gap{job="vermont-nvr-log-archive"}) == 1
            labels:
              severity: warning
            annotations:
              summary: "Vermont NVR log archive has a gap in the {{ $labels.log_type }} log"
              description: "The NVR (10.77.1.150) had already overwritten {{ $labels.log_type }} entries the archive had not copied. Usually the runs failed or did not run for about two weeks, or failed logins from outside flooded the Exception log. Check kubectl -n vermont-access get jobs and the NVR's log rate."
          - alert: VermontNvrLogArchiveStale
            # Daily schedule; the NVR keeps about two weeks.
            expr: (time() - vermont_nvr_log_last_run_timestamp_seconds{job="vermont-nvr-log-archive"}) > 172800
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "Vermont NVR log archive has not run for {{ $value | humanizeDuration }}"
              description: "The nvr-log-archive CronJob in vermont-access normally runs every day at 00:30 Europe/Sofia. The NVR keeps about two weeks of log, so after about ten days without a run it starts losing entries. Check kubectl -n vermont-access get cronjob,jobs."
      - name: Cloud
        rules:
          # Cloud (stacks/cloud, docs/architecture/cloud.md). Metric names are
          # the cloud repo's (src/reconciler/metrics.ts). The scrape job sets
          # honor_labels, so the Postgres series keep their own `service`
          # label, the Cloud Service name. Only a stopped reconciler and a
          # stuck queue page: then no Project change applies for anyone until
          # an Operator acts. The rest is one Project or one database, which
          # its owner sees in the console. Runbook: docs/runbooks/cloud.md.
          - alert: CloudReconcilerDown
            # No series at all (never started, ImagePullBackOff) counts as
            # down too.
            expr: (max(up{job="kubernetes-service-endpoints", namespace="cloud", service="cloud-reconciler"}) or on() vector(0)) == 0
            for: 15m
            labels:
              severity: critical
              subsystem: cloud
            annotations:
              summary: "Cloud reconciler is down: no Project change applies"
              description: "Prometheus has not scraped cloud-reconciler for 15 minutes. Project changes queue up and none applies. Check the pod (kubectl -n cloud get pods -l app=cloud-reconciler) and its logs (homelab logs query '{namespace=\"cloud\", container=\"reconciler\"}'). Runbook: docs/runbooks/cloud.md, \"Restart\"."
          - alert: CloudReconcileQueueStuck
            # Jobs wait and no job finished in the last 30 minutes, for 30
            # minutes: it fires 30 minutes after a job is queued on an idle
            # reconciler, and up to 60 minutes after the last finished job.
            # Most jobs take minutes. A job longer than 30 minutes (three
            # OpenTofu steps of up to 20 minutes each,
            # RECONCILE_STEP_TIMEOUT_SECONDS) started on an idle reconciler
            # with another job behind it can page while it still works.
            # A reconciler that never finished a job has no
            # cloud_reconcile_total series, hence `unless` over `== 0`.
            # prom-client creates a labelled series at its first increment, so
            # the first job after a restart starts its series at 1, which
            # increase() cannot see; the `last_over_time` clause counts a
            # series with no sample in the hour before the window as a
            # finished job. A scrape gap under an hour does not make an old
            # series look new.
            expr: max(cloud_reconcile_queue_depth) > 0 unless on() (sum(increase(cloud_reconcile_total[30m])) > 0 or sum(cloud_reconcile_total unless last_over_time(cloud_reconcile_total[1h] offset 30m)) > 0)
            for: 30m
            labels:
              severity: critical
              subsystem: cloud
            annotations:
              summary: "Cloud reconcile queue is stuck: {{ $value }} job(s) waiting, none finished for at least 30 minutes"
              description: "Jobs have waited for 30 minutes and the reconciler finished none in that time or the 30 minutes before. Usually a hung OpenTofu step, a lost Postgres or Vault connection, or a job it cannot claim. Logs: homelab logs query '{namespace=\"cloud\", container=\"reconciler\"}'. Runbook: docs/runbooks/cloud.md, \"Drain the queue\"."
          - alert: CloudReconcileFailing
            # result="failed" is a job that used all its attempts; retries
            # alone stay quiet. A failed job is not retried (a failed destroy
            # is queued again after an hour), so one failure must fire: no
            # `for`, and the alert stays up while the failure is inside the
            # 15-minute window. The `last_over_time` clause catches the first
            # failure after a restart, whose series starts at 1 where
            # increase() sees nothing: a series with no sample in the hour
            # before the window is new. A restarted pod has a new instance
            # label, so its series is new. A scrape gap under an hour does not
            # make an old failure fire again.
            expr: sum(increase(cloud_reconcile_total{result="failed"}[15m])) > 0 or sum(cloud_reconcile_total{result="failed"} unless last_over_time(cloud_reconcile_total{result="failed"}[1h] offset 15m)) > 0
            labels:
              severity: warning
              subsystem: cloud
            annotations:
              summary: "A Cloud reconcile job failed after all its attempts"
              description: "At least one reconcile job failed after all its attempts in the last 15 minutes. One Project with a bad change shows its error in the console; many failing points at a broken credential or an unreachable Postgres, Vault or API server. Failed jobs and their log excerpts: SELECT id, project_id, kind, last_error FROM reconcile_jobs WHERE state = 'failed' ORDER BY updated_at DESC LIMIT 20; in the cloud database. Runbook: docs/runbooks/cloud.md, \"Recover from a failed apply\"."
          - alert: CloudProjectStuckConverging
            # cloud_project_converging_seconds{project}: seconds since the
            # oldest queued or running job for a version above the Project's
            # applied version (docs/architecture/cloud.md, "Metrics"). A
            # Project that is not converging has no series.
            expr: max by (project) (cloud_project_converging_seconds) > 1800
            for: 5m
            labels:
              severity: warning
              subsystem: cloud
            annotations:
              summary: "Cloud Project {{ $labels.project }} has not converged for over 30 minutes"
              description: "Project {{ $labels.project }} has a saved change the reconciler has not applied for over 30 minutes. Look for its jobs in reconcile_jobs and the reconciler logs. Runbook: docs/runbooks/cloud.md, \"Debug a stuck Project\"."
          - alert: CloudPostgresDatabaseNearSize
            # M2 contract: alert at 80% of the Size's disk; M5 enforces the
            # limit.
            expr: max by (project, service) (cloud_postgres_database_bytes / cloud_postgres_database_limit_bytes) > 0.8
            for: 15m
            labels:
              severity: warning
              subsystem: cloud
            annotations:
              summary: "Cloud Postgres {{ $labels.project }}/{{ $labels.service }} is at {{ $value | humanizePercentage }} of its Size"
              description: "The database of Postgres Service {{ $labels.service }} in Project {{ $labels.project }} uses over 80% of the disk its Size allows. Its owner should pick a larger Size or delete data."
          - alert: CloudPostgresDatabaseUnmeasured
            # M2 contract: a database the size loop cannot measure is a blind
            # spot. A new one is unmeasured until its first apply finishes,
            # which 15 minutes covers.
            expr: max by (project, service) (cloud_postgres_database_unmeasured) == 1
            for: 15m
            labels:
              severity: warning
              subsystem: cloud
            annotations:
              summary: "Cloud cannot measure Postgres {{ $labels.project }}/{{ $labels.service }}"
              description: "The reconciler could not measure this database for 15 minutes, so the 80% alert cannot see it. Its owner may have revoked CONNECT from cloud_provisioner, or the database is missing. Reconciler log line: measuring Cloud databases failed."
          - alert: CloudPostgresDiskEnforcementFailed
            # cloud_postgres_disk_enforcement_failed: 1 while the reconciler's last
            # size pass did not enforce this database's disk (src/reconciler/disk-limits.ts).
            # A pass runs every 10 minutes, so 30m is three failed passes.
            expr: max by (project, service) (cloud_postgres_disk_enforcement_failed) == 1
            for: 30m
            labels:
              severity: warning
              subsystem: cloud
            annotations:
              summary: "Cloud cannot enforce the disk limit of Postgres {{ $labels.project }}/{{ $labels.service }}"
              description: "For 30 minutes the reconciler could not switch this database's role to read-only, change its CONNECT, or end its sessions. The usual cause is a session of the Project's own database holding a lock on its role row, which makes the 5 s lock_timeout expire. While this lasts, the database can grow past its Size. Reconciler log lines: changing a Cloud role's write access failed, changing a Cloud role's CONNECT failed, ending a Cloud role's sessions failed, reading Cloud roles' write access failed. Find the blocking session on the primary: SELECT pid, usename, state, query FROM pg_stat_activity WHERE usename LIKE 'p\\_%' AND (state = 'idle in transaction' OR wait_event_type = 'Lock'); then end it with pg_terminate_backend(pid). The next pass enforces the limit. Runbook: docs/runbooks/cloud.md, \"Alerts\"."
          - alert: CloudPostgresReadOnly
            expr: max by (project, service) (cloud_postgres_database_read_only) == 1
            for: 10m
            labels:
              severity: info
              subsystem: cloud
            annotations:
              summary: "Cloud Postgres {{ $labels.project }}/{{ $labels.service }} is full and read-only"
              description: "The database reached its Size's disk, so its role is read-only. The owner sees why in the console. Write access returns when usage drops or the Size grows."
          - alert: CloudBuildMinutesHigh
            # cloud_build_minutes_used and cloud_build_minutes_allowance: the
            # GitHub Actions minutes this month and the account's allowance.
            # Exported from M5, when Cloud runs builds.
            expr: max(cloud_build_minutes_used) / max(cloud_build_minutes_allowance) > 0.7
            for: 5m
            labels:
              severity: warning
              subsystem: cloud
            annotations:
              summary: "Cloud builds used {{ $value | humanizePercentage }} of this month's GitHub Actions minutes"
              description: "Private GitHub Actions minutes are shared by Cloud builds and every other private repo. At 100% every private build stops until the month ends."
          - alert: CloudNotificationsStuck
            # cloud_notification_oldest_pending_seconds{kind}: age of the
            # oldest delivery still waiting (0 when none), set after each
            # notification pass; cloud_notification_pass_last_success_timestamp_seconds:
            # when a pass last succeeded (cloud repo, src/reconciler/metrics.ts).
            # Email only: it goes to Cloud's own mail server, so a waiting one
            # means Cloud cannot send (smtp_password gone after an authentik
            # apply, the mail server down). A webhook retries for 24 h against
            # a User's endpoint, which may be down for its own reasons, so its
            # age alerts nothing. The second clause catches a loop that keeps
            # failing, which stops updating the age.
            expr: max(cloud_notification_oldest_pending_seconds{kind="email"}) > 900 or (time() - max(cloud_notification_pass_last_success_timestamp_seconds)) > 900
            for: 10m
            labels:
              severity: warning
              subsystem: cloud
            annotations:
              summary: "Cloud notifications are stuck: an email has waited over 15 minutes, or the notification loop stopped"
              description: "Cloud's oldest pending notification email is older than 15 minutes, or no notification pass succeeded for 15 minutes, for 10 minutes. Users miss failed Deploys and crashes. Check smtp_password in Vault secret/cloud/system (an authentik apply without it in cloud_system_carried_keys deletes it), the reconciler's cloud.notify log lines (homelab logs query '{namespace=\"cloud\", container=\"reconciler\"} |= \"cloud.notify\"'), and the mail server (kubectl -n mailserver get pods). Runbook: docs/runbooks/cloud.md, \"Notifications are stuck\"."
          - alert: CloudImagePruneStopped
            # cloud_image_prune_stopped: 1 once GitHub answered 401 or 403 to
            # Cloud's image pruning (cloud B36, src/reconciler/packages.ts).
            # Pruning then stays off until the reconciler restarts, so App
            # images pile up again in ghcr. Nothing else breaks.
            expr: max(cloud_image_prune_stopped) == 1
            for: 5m
            labels:
              severity: warning
              subsystem: cloud
            annotations:
              summary: "Cloud stopped pruning old App images: GitHub refused ghcr_delete_token"
              description: "GitHub answered 401 or 403 to the reconciler's image pruning, so it stopped until the reconciler restarts. Check ghcr_delete in Vault secret/cloud/github-narrow (read:packages and delete:packages), then restart the reconciler. Runbook: docs/runbooks/cloud.md, \"Old App images\"."
          - alert: CloudPostgresTasksFailing
            # cloud_postgres_tasks_total{kind,result}: Postgres backups, backup,
            # export and restore tasks by how they ended (cloud B28b,
            # src/reconciler/metrics.ts); every kind and result starts at 0, so
            # increase() sees the first one. job_refused (Kubernetes refused
            # the task's Job or pod: an admission policy, an image pin out of
            # step), reconciler_error and task_stale are Cloud's fault, and the
            # User's message says the Operator has been alerted, so one fires
            # at once, with no `for`. task_failed (a kind's own <kind>_failed:
            # pg_dump or pg_restore exited non-zero, a timeout, an image pull)
            # may be one database's fault, so it fires at 3 in an hour
            # (`> 2.5` absorbs increase()'s extrapolation). The other results
            # (backup_not_found, database_not_empty, apply_failed, ...) are
            # the User's and stay quiet.
            expr: sum by (kind, result) (increase(cloud_postgres_tasks_total{result=~"job_refused|reconciler_error|task_stale"}[30m])) > 0 or sum by (kind, result) (increase(cloud_postgres_tasks_total{result="task_failed"}[1h])) > 2.5
            labels:
              severity: warning
              subsystem: cloud
            annotations:
              summary: "Cloud Postgres {{ $labels.kind }} tasks fail with {{ $labels.result }}"
              description: "Cloud Postgres tasks of kind {{ $labels.kind }} ended {{ $labels.result }}, a Cloud problem: Users cannot list, take, export or restore backups. job_refused: an admission policy refused the task's Job or pod; compare PG_TASK_IMAGE on the reconciler with the image cloud-pg-task pins (stacks/cloud) and read kubectl -n cloud get events --field-selector reason=FailedCreate. Recent failures: SELECT kind, error, finished_at FROM postgres_tasks WHERE state = 'failed' ORDER BY finished_at DESC LIMIT 20; in the cloud database. Logs: homelab logs query '{namespace=\"cloud\", container=\"reconciler\"} |= \"postgres-tasks\"'. Runbook: docs/runbooks/cloud.md, \"Postgres tasks fail\"."
          - alert: CloudBuildsFailingForCloud
            # cloud_build_failures_total{failure}: failed and refused builds by
            # failure code (src/lib/deploys.ts DEPLOY_FAILURES), each from 0.
            # dispatch_failed (Cloud could not start the builder after its
            # retries), invalid_input (Cloud sent the builder something it
            # refused) and image_missing (the build finished, its image is not
            # in the registry) are Cloud's fault: one fires. runner_unavailable
            # (no GitHub runner in 30 minutes) is GitHub's, and run_failed (the
            # builder stopped before it finished) may be one runner's, so each
            # fires at the second in 2 hours (`> 1.5` absorbs extrapolation). Code
            # failures (build_failed, timed_out, ...) are the User's.
            expr: sum by (failure) (increase(cloud_build_failures_total{failure=~"dispatch_failed|invalid_input|image_missing"}[1h])) > 0 or sum by (failure) (increase(cloud_build_failures_total{failure=~"runner_unavailable|run_failed"}[2h])) > 1.5
            labels:
              severity: warning
              subsystem: cloud
            annotations:
              summary: "Cloud builds fail for Cloud's reason: {{ $labels.failure }}"
              description: "Builds failed with {{ $labels.failure }}, which is not the User's code: every push may fail to deploy. dispatch_failed: check github_dispatch_token in Vault secret/cloud/github-narrow and the builder repo (BUILDER_REPO). runner_unavailable: GitHub had no runner for the builder for 30 minutes twice. run_failed: the builder run stopped before it finished twice; read the run on the builder repo. image_missing or invalid_input: read the reconciler's cloud.builds lines (homelab logs query '{namespace=\"cloud\", container=\"reconciler\"} |= \"cloud.builds\"'). Recent ones: SELECT project_id, service_name, failure, log_excerpt FROM deploys WHERE status = 'failed' ORDER BY finished_at DESC LIMIT 20; in the cloud database. Runbook: docs/runbooks/cloud.md, \"Builds fail for Cloud's reason\"."
          - alert: CloudReconcilerLoopStalled
            # cloud_reconciler_loop_last_success_timestamp_seconds{loop}: when a
            # reconciler loop's last pass succeeded, or when it started (cloud
            # src/reconciler/metrics.ts). The threshold is many of each loop's
            # ticks: health_watch (5 s, a full pass 10 s), cron_watch (15 s),
            # job_runs (2 s), toolbox (1 s) and postgres_tasks (2 s) at 5
            # minutes; builds (BUILD_TICK_SECONDS 5 s, but a pass polls every
            # due App and follows every build) at 15 minutes; and the size
            # pass (600 s; its own cloud_postgres_size_pass_last_success_timestamp_seconds,
            # at most 649 s old over the 7 days to 2026-11-20) at three passes,
            # 30 minutes; grant_credentials (the hourly Grant credential
            # refresh, cloud spec 001-grants) at three passes, 3 hours.
            # max() takes the newest pod's series, so the old
            # pod's series after a restart does not fire. A reconciler that is
            # down has no series: CloudReconcilerDown covers it.
            expr: (time() - max by (loop) (cloud_reconciler_loop_last_success_timestamp_seconds{loop=~"health_watch|cron_watch|job_runs|toolbox|postgres_tasks"})) > 300 or (time() - max by (loop) (cloud_reconciler_loop_last_success_timestamp_seconds{loop="builds"})) > 900 or (time() - max by (loop) (cloud_reconciler_loop_last_success_timestamp_seconds{loop="grant_credentials"})) > 10800 or label_replace((time() - max(cloud_postgres_size_pass_last_success_timestamp_seconds)) > 1800, "loop", "postgres_size", "", "")
            for: 5m
            labels:
              severity: warning
              subsystem: cloud
            annotations:
              summary: "Cloud reconciler loop {{ $labels.loop }} has not finished a pass for {{ $value | humanizeDuration }}"
              description: "The reconciler's {{ $labels.loop }} loop has not finished a pass for longer than many of its ticks. health_watch: crash and health Events and their notifications stop. cron_watch: cron runs and cron_failed stop. job_runs: cloud run jobs wait. toolbox: cloud psql sessions do not start. postgres_tasks: backups, exports and restores wait. builds: pushes are not built. grant_credentials: Grant credential copies are not refreshed, so a rotated source credential does not reach the Services that hold the Grant. postgres_size: database sizes and the read-only switch go stale. Usually the cloud database or the Kubernetes API is unreachable for that loop; its log line says why (homelab logs query '{namespace=\"cloud\", container=\"reconciler\"} |= \"failed\"'). A restart of the reconciler is safe (kubectl -n cloud rollout restart deploy/cloud-reconciler, after presence claim). Runbook: docs/runbooks/cloud.md, \"A reconciler loop stalled\"."
          - alert: CloudGrantSourceUnreadable
            # cloud_grant_source_errors{project,service,kind,name}: 1 for each
            # approved vault or homelab Grant whose source the reconciler's
            # last hourly pass could not read (cloud spec 001-grants,
            # creds.hourly-refresh; cloud src/reconciler/metrics.ts). Its
            # copy keeps the last values, so a rotation at the source never
            # reaches the Service. A series goes when the source reads
            # again or the Grant stops rendering. 2h is two hourly passes,
            # so a source rotated mid-pass does not fire.
            expr: max by (project, service, kind, name) (cloud_grant_source_errors) > 0
            for: 2h
            labels:
              severity: warning
              subsystem: cloud
            annotations:
              summary: "Cloud cannot read the source of Grant {{ $labels.kind }} {{ $labels.name }} of {{ $labels.project }}/{{ $labels.service }}"
              description: "The reconciler could not read this Grant's source for two hourly passes, so its credential copy keeps old values and a rotated credential does not reach the Service. The owner sees sourceError in cloud grants {{ $labels.project }}. grant_source_unreadable: Vault answered 403, so the reconciler's policy lacks the path; apply stacks/vault (a new grantable Vault path or credentials path widens the policy only once applied). grant_source_missing: the source path or a mapped key is gone; restore it, or fix the entry in modules/cloud_homelab_services/lists.tf and apply stacks/cloud and stacks/vault. Which one: SELECT service, kind, name, source_error FROM grant_requests WHERE source_error IS NOT NULL; in the cloud database. Runbook: docs/runbooks/cloud.md, \"A Grant's source cannot be read\"."
          - alert: CloudAppsFailingAcrossProjects
            # One picture of User Apps for the Operator (Batch 4 panel): each
            # User hears about their own App, nobody about many at once.
            # signal apps_unavailable: Project namespaces (p-*) where an App,
            # edge or oauth2-proxy Deployment had an unavailable replica at
            # every sample of the last 15 minutes. Both limits must hold: at
            # least 5 such Projects, and at least half of the Projects that
            # run an App. Persona and gate runs keep up to 3 Apps broken on
            # purpose, for 25 minutes or more, on a cluster with few Apps, so
            # half alone fires on them. Over the 14 days to 2026-11-22 at most
            # 3 Projects were down at once (max_over_time((count(count by
            # (namespace) (min_over_time(kube_deployment_status_replicas_unavailable{namespace=~"p-.+", deployment=~"(app|edge|auth)-.+"}[15m]) > 0)) or vector(0))[14d:5m])
            # = 3), so this would not have fired. min_over_time over a new
            # series sees only the samples it has: a new Project whose first
            # sample is unavailable counts at once, which the 10-minute for
            # absorbs. signal applies_failing: 4 or more reconcile
            # jobs failed after all their attempts in an hour (the 14-day
            # peak was 2; CloudReconcileFailing fires on each single one). A
            # failed Deploy (crashed, health_check) fails its job, so many
            # Deploys failing at once count here. Warning, like every Cloud alert but a down reconciler and a
            # stuck queue.
            expr: label_replace((count(count by (namespace) (min_over_time(kube_deployment_status_replicas_unavailable{namespace=~"p-.+", deployment=~"(app|edge|auth)-.+"}[15m]) > 0)) >= 5) and on() (count(count by (namespace) (min_over_time(kube_deployment_status_replicas_unavailable{namespace=~"p-.+", deployment=~"(app|edge|auth)-.+"}[15m]) > 0)) / count(count by (namespace) (kube_deployment_spec_replicas{namespace=~"p-.+", deployment=~"app-.+"} > 0)) >= 0.5), "signal", "apps_unavailable", "", "") or label_replace(sum(increase(cloud_reconcile_total{result="failed"}[1h])) >= 4, "signal", "applies_failing", "", "")
            for: 10m
            labels:
              severity: warning
              subsystem: cloud
            annotations:
              summary: "Many Cloud Apps fail across Projects ({{ $labels.signal }}: {{ $value | humanize }})"
              description: "apps_unavailable: {{ $value | humanize }} Projects (5 or more, and at least half of the Projects with an App) have had an App, edge or oauth2-proxy pod unavailable for 15 minutes. That points at the platform (nodes, Calico, the ghcr cache, Traefik, Authentik), not at each User's code. List them: homelab metrics query 'min_over_time(kube_deployment_status_replicas_unavailable{namespace=~\"p-.+\"}[15m]) > 0', then kubectl -n <namespace> get pods,events (read only). applies_failing: {{ $value | humanize }} reconcile jobs failed in an hour: SELECT project_id, kind, last_error FROM reconcile_jobs WHERE state = 'failed' ORDER BY updated_at DESC LIMIT 20; in the cloud database. Runbook: docs/runbooks/cloud.md, \"Many Apps fail across Projects\"."
      - name: Garage
        rules:
          # Garage, the S3 store behind Cloud Buckets (stacks/garage,
          # docs/architecture/garage.md). Scrape job `garage` reads /metrics
          # on the admin port. One node holds every Bucket, so down means
          # every App's file reads and writes fail. Runbook: docs/runbooks/garage.md.
          - alert: GarageDown
            # No series at all (never scraped) counts as down.
            expr: (max(up{job="garage"}) or on() vector(0)) == 0 or (max(kube_deployment_status_replicas_available{namespace="garage", deployment="garage"}) or on() vector(0)) < 1
            for: 5m
            labels:
              severity: critical
              subsystem: cloud
            annotations:
              summary: "Garage (Cloud Buckets) is down or not scraped"
              description: "Either Prometheus cannot scrape garage.garage:3903/metrics or the garage Deployment has no ready pod. Every Cloud App with a Bucket fails its file reads and writes meanwhile. Check kubectl -n garage get pods,events and the pod log; a scrape-only failure with a ready pod points at the garage NetworkPolicy (monitoring must reach 3903). Runbook: docs/runbooks/garage.md, \"Status\"."
          - alert: GarageDiskFull
            # Garage reports the filesystem under data_dir and metadata_dir.
            # pvc-autoresizer grows each PVC at 80% (threshold 20% free) until
            # its storage_limit (data 260Gi, metadata 30Gi), so this fires once
            # a volume is at its limit or the resizer is stuck.
            expr: (1 - garage_local_disk_avail{job="garage"} / garage_local_disk_total{job="garage"}) > 0.85
            for: 15m
            labels:
              severity: warning
              subsystem: cloud
            annotations:
              summary: "Garage {{ $labels.volume }} volume is {{ $value | humanizePercentage }} full"
              description: "The {{ $labels.volume }} PVC in namespace garage is above 85%. When it fills, every S3 write from Cloud Apps fails. Check the PVC size against its resize.topolvm.io/storage_limit and the SAS thin pool before raising the limit. Runbook: docs/runbooks/garage.md, \"Disk full\"."
          - alert: GarageBackupStale
            # garage-backup pushes backup_last_success_timestamp only when every
            # bucket synced. nightly-chain starts it every night from 00:00 UTC.
            expr: (time() - backup_last_success_timestamp{job="garage-backup"}) > 93600
            for: 30m
            labels:
              severity: warning
              subsystem: cloud
            annotations:
              summary: "Garage bucket backup is {{ $value | humanizeDuration }} old (threshold: 26h, runs nightly)"
              description: "garage/garage-backup has not synced every bucket to /srv/nfs/cloud-buckets. garage_backup_failed_buckets{job=\"garage-backup\"} says how many failed in the last run; read the last Job's log. Runbook: docs/runbooks/garage.md, \"Backup check\"."
          - alert: GarageBackupNeverRun
            expr: absent(backup_last_success_timestamp{job="garage-backup"})
            for: 48h
            labels:
              severity: warning
              subsystem: cloud
            annotations:
              summary: "Garage bucket backup has never reported a successful run to Pushgateway"
      - name: Postgres WAL archive
        rules:
          # pg-cluster-v18 archives its WAL and weekly base backups to the
          # Garage bucket pg-cluster-v18-wal through the CNPG Barman Cloud
          # plugin (stacks/dbaas wal_archive.tf, stacks/cnpg barman_cloud.tf).
          # Plan: docs/plans/2026-12-26-postgres-wal-archive.md. Runbook:
          # docs/runbooks/restore-postgresql.md. Tests:
          # tests/pg-wal-archive.test.sh.
          - alert: PGWalArchivingFailing
            # Either the archiver's newest event is a failure (a single failed
            # file followed by successes, as when a timeline history file is
            # archived during a failover, does not count), or nothing was
            # archived for 15 min although archive_timeout closes a segment
            # every 5 min. Unarchived WAL stays in pg_wal: about 29 GB free on
            # the 80Gi volume, so about 5 days at the average rate and about 6
            # hours during a migration burst before the primary's disk fills.
            expr: |
              (cnpg_pg_stat_archiver_seconds_since_last_failure{cnpg_cluster="pg-cluster-v18", cnpg_role="primary"}
                < cnpg_pg_stat_archiver_seconds_since_last_archival{cnpg_cluster="pg-cluster-v18", cnpg_role="primary"})
              or cnpg_pg_stat_archiver_seconds_since_last_archival{cnpg_cluster="pg-cluster-v18", cnpg_role="primary"} > 900
            for: 10m
            labels:
              severity: critical
              subsystem: postgres
            annotations:
              summary: "pg-cluster-v18 is not archiving WAL to Garage; WAL piles up in pg_wal on {{ $labels.pod }}"
              description: "The primary's archive_command (the barman-cloud sidecar) is failing or has archived nothing for 15 min. Point-in-time restore stops at the last archived segment, and pg_wal grows until the 80Gi volume fills (all 64 databases stop). Check the sidecar log (kubectl -n dbaas logs {{ $labels.pod }} -c plugin-barman-cloud), Garage (GarageDown), the bucket quota (garage bucket info pg-cluster-v18-wal) and the plugin Deployment in cnpg-system. Runbook: docs/runbooks/restore-postgresql.md, \"WAL archive\"."
          - alert: PGBaseBackupStale
            # A ScheduledBackup takes a base every Wednesday 13:00 UTC, and
            # CronJob pg-wal-timeline-backup takes one after a failover. The
            # metric is 0 while there is no base at all, which also fires.
            expr: (time() - max by (cnpg_cluster) (barman_cloud_cloudnative_pg_io_last_available_backup_timestamp{cnpg_cluster="pg-cluster-v18"})) > 691200
            for: 1h
            labels:
              severity: warning
              subsystem: postgres
            annotations:
              summary: "pg-cluster-v18's newest base backup in Garage is {{ $value | humanizeDuration }} old (threshold: 8 days, weekly schedule)"
              description: "The weekly base backup (ScheduledBackup dbaas/pg-cluster-v18-weekly) did not complete. Without it the archive keeps growing WAL to replay and the 14-day window cannot advance. kubectl -n dbaas get backups, and the sidecar log of the pod the last Backup ran on. Runbook: docs/runbooks/restore-postgresql.md, \"WAL archive\"."
          - alert: PGWalArchiveBucketNearQuota
            # garage-backup pushes each bucket's size and quota nightly
            # (stacks/garage files/backup_prepare.py). Planned peak is about
            # 130 GB of the 160 GiB quota (4 bases, 28 days of WAL). A full
            # bucket fails every WAL upload, which PGWalArchivingFailing catches.
            expr: |
              garage_bucket_bytes{job="garage-backup", bucket="pg-cluster-v18-wal"}
                / on(bucket) (garage_bucket_quota_bytes{job="garage-backup", bucket="pg-cluster-v18-wal"} > 0) > 0.8
            for: 15m
            labels:
              severity: warning
              subsystem: postgres
            annotations:
              summary: "Garage bucket pg-cluster-v18-wal is {{ $value | humanizePercentage }} of its quota"
              description: "The WAL archive is above 80% of its 160 GiB quota. Above the planned peak (about 130 GB) the WAL volume grew or retention is not deleting old bases. Check the newest Backups (kubectl -n dbaas get backups) and the sidecar log for retention errors; raising quota_gib in stacks/garage local.app_buckets also needs room in the SAS pool (SASThinPoolFilling) and the data PVC's storage_limit. Runbook: docs/runbooks/garage.md, \"Storage cost\"."
          - alert: PGRestoreTestFailed
            # The weekly restore test (CronJob dbaas/pg-restore-test, Thursday)
            # pushes pg_restore_test_success 1 or 0 on every run.
            expr: pg_restore_test_success{job="pg-restore-test"} == 0
            for: 0m
            labels:
              severity: warning
              subsystem: postgres
            annotations:
              summary: "The weekly Postgres restore test failed"
              description: "pg-restore-test could not restore pg-cluster-v18 from the off-host copy of its WAL archive (/srv/nfs/cloud-buckets/current/pg-cluster-v18-wal), or the restored data failed the marker check. Read the last Job's log (kubectl -n dbaas logs job/<latest pg-restore-test job>) and check that the scratch namespace pg-restore-test is gone. Runbook: docs/runbooks/restore-postgresql.md, \"Restore test\"."
          - alert: PGRestoreTestStale
            expr: (time() - pg_restore_test_last_success_timestamp{job="pg-restore-test"}) > 691200
            for: 0m
            labels:
              severity: warning
              subsystem: postgres
            annotations:
              summary: "The Postgres restore test last passed {{ $value | humanizeDuration }} ago (threshold: 8 days, weekly)"
              description: "Nobody has proved for over a week that the WAL archive restores. Check the pg-restore-test CronJob and its last Job. Runbook: docs/runbooks/restore-postgresql.md, \"Restore test\"."
          - alert: PGRestoreTestNeverRun
            expr: absent(pg_restore_test_last_success_timestamp{job="pg-restore-test"})
            for: 48h
            labels:
              severity: warning
              subsystem: postgres
            annotations:
              summary: "The Postgres restore test has never reported a success to Pushgateway"
      - name: Mladost 3 site
        rules:
          - alert: Mladost3TunnelDown
            # ICMP from the cluster to the Mladost 3 router's tunnel address.
            expr: probe_success{job="mladost3-icmp"} == 0
            for: 10m
            labels:
              severity: warning
              subsystem: mladost3
            annotations:
              summary: "Mladost 3 router unreachable over the site-to-site tunnel (>10m)"
              description: "Blackbox ICMP from the cluster to 10.3.2.7 has failed for >10m. Either Mladost 3's internet is down, the router is off, or its WireGuard peer is not handshaking with pfSense (check `wg show tun_wg0` on pfSense for peer GONv96...). The router dials vpn.viktorbarzin.me:51821 itself, so a changed Mladost IP needs no action. Settings: docs/architecture/vpn.md (WireGuard, Mladost 3); design: docs/plans/2026-10-03-mladost3-site-design.md."
          - alert: ValchedrymTunnelDown
            # ICMP from the cluster to the Valchedrym router's tunnel address.
            # Added 2026-12-14: until then a Valchedrym outage surfaced only as
            # phpIPAM import failures (the import reads the router over SSH).
            expr: probe_success{job="valchedrym-icmp"} == 0
            for: 10m
            labels:
              severity: warning
              subsystem: valchedrym
            annotations:
              summary: "Valchedrym router unreachable over the site-to-site tunnel (>10m)"
              description: "Blackbox ICMP from the cluster to 10.3.2.5 has failed for >10m. Either Valchedrym's internet (A1 PPPoE) is down, the router is off, or its WireGuard peer is not handshaking with OPNsense (check `wg show wg0` on OPNsense for peer YWljpS...). Nothing at the house can be fixed remotely; on the router `ifstatus wan` shows how long the WAN has been up. Settings: docs/architecture/vpn.md (WireGuard, Valchedrym)."
      - name: Egress / pfSense
        rules:
          # The Sofia Flint's backup WAN (docs/architecture/networking.md,
          # "Backup WAN through rpi-sofia"): kmwan's view of each line, from
          # scripts/sofia-flint/sofia_kmwan.lua. While the Flint is on the
          # backup line the whole flat, homelab included, leaves through it
          # at up to 60 Mbit/s, so this alert reaches Slack during the outage.
          - alert: FlintSofiaOnBackupWan
            expr: sofia_kmwan_online{job="flint-sofia", interface="wan"} == 0 and on() sofia_kmwan_online{job="flint-sofia", interface="secondwan"} == 1
            for: 1m
            labels:
              severity: critical
              subsystem: flint-sofia
            annotations:
              summary: "The Sofia home router is on the backup WAN: A1 is down, the flat and the homelab run over the Vermont complex line at up to 60 Mbit/s"
              description: >-
                kmwan on 192.168.1.1 sees A1 (wan, eth2) offline and the
                backup line (secondwan, eth1.40 via rpi-sofia) online. It
                switches back on its own when A1 answers its pings again.
                Check: `cat /proc/gl-kmwan/config /proc/gl-kmwan/status`,
                `logread -e sofia-kmwan`, `ifstatus wan`. Services behind
                Cloudflare's tunnel stay up; services on the public address
                176.12.22.76, the WireGuard sites and IPv6 are down until A1
                returns.
          - alert: FlintSofiaBackupWanDown
            expr: sofia_kmwan_online{job="flint-sofia", interface="secondwan"} == 0 or (absent(sofia_kmwan_online{job="flint-sofia", interface="secondwan"}) and on() (max(up{job="flint-sofia"}) == 1))
            for: 15m
            labels:
              severity: warning
              subsystem: flint-sofia
            annotations:
              summary: "The Sofia home router's backup WAN is down: if A1 fails, the household has no internet"
              description: >-
                kmwan on 192.168.1.1 sees secondwan (eth1.40, VLAN 40 to
                rpi-sofia) offline, or does not track it. Check
                `ping 172.31.255.6` on the router, then on rpi-sofia
                `systemctl status backup-wan camera-net` and
                `sudo /usr/local/sbin/backup-wan.sh status`, and whether the
                complex line answers from guestns. Rebuild:
                playbooks/rpi-sofia-netmap.yml, scripts/sofia-flint/provision.sh.
          - alert: WANGatewayUnreachable
            # In-cluster ICMP to the pfSense WAN gateway (192.168.1.1). 0 = the
            # gateway pfSense routes through is unreachable from the cluster.
            expr: probe_success{job="wan-gateway-icmp"} == 0
            for: 3m
            labels:
              severity: critical
              subsystem: pfsense
            annotations:
              summary: "pfSense WAN gateway 192.168.1.1 unreachable from the cluster (>3m)"
              description: "In-cluster blackbox ICMP to the pfSense upstream gateway (192.168.1.1) has failed for >3m. pfSense egress/NAT or the WAN path is likely down (the 2026-06-27 incident class); internal VLAN routing may still work. Check pfSense System > Routing > Gateways + dpinger; on-box `clog /var/log/gateways.log`. Runbook: docs/runbooks/opnsense-egress.md."
          - alert: InternetEgressDown
            # ICMP to BOTH Quad9 and Cloudflare from in-cluster (path crosses
            # pfSense NAT). max()==0 = NEITHER answered = a true egress
            # black-hole, not a single-provider blip.
            expr: max(probe_success{job="internet-egress-icmp"}) == 0
            for: 2m
            labels:
              severity: critical
              subsystem: pfsense
            annotations:
              summary: "Internet egress DOWN — in-cluster ICMP to both 9.9.9.9 and 1.1.1.1 failing (>2m)"
              description: "Neither 9.9.9.9 nor 1.1.1.1 is reachable via ICMP from inside the cluster for >2m — internet egress through pfSense NAT is black-holed (the 2026-06-27 incident: egress died ~20min while internal stayed up). Check pfSense WAN/gateway/NAT; recovery per docs/runbooks/opnsense-egress.md (gateway re-eval / reboot is the known fix)."
          - alert: ExternalDNSResolutionDown
            # UDP/53 DNS query to public resolvers — a distinct failure surface
            # from ICMP (catches DNS-only egress breakage).
            expr: max(probe_success{job="internet-egress-dns"}) == 0
            for: 3m
            labels:
              severity: warning
              subsystem: pfsense
            annotations:
              summary: "External DNS resolution failing via both 9.9.9.9 and 1.1.1.1 (>3m)"
              description: "In-cluster DNS queries (cloudflare.com A) to both public resolvers fail for >3m — egress or external DNS is broken. If InternetEgressDown also fires it's an egress black-hole; DNS-only points at the resolver path."
          - alert: EgressOnlyDivergence
            # The 2026-06-27 SIGNATURE: the t3-probe cloudflare (full public path)
            # leg is down WHILE the internal (Traefik-only) leg is up =
            # egress-specific failure, internal healthy. Reuses the existing
            # t3-probe (no new infra). on() joins the two single-series legs.
            expr: t3probe_connected{job="t3-probe", leg="cloudflare"} == 0 and on() t3probe_connected{job="t3-probe", leg="internal"} == 1
            for: 3m
            labels:
              severity: critical
              subsystem: pfsense
            annotations:
              summary: "Egress-only failure: t3 cloudflare leg DOWN while internal leg UP (>3m)"
              description: "The full-public-path (cloudflare) t3 probe leg is down but the internal (Traefik-only) leg is healthy — the exact 2026-06-27 egress-only signature (internet/NAT down, internal routing fine). A total outage would also drop the internal leg. Check pfSense WAN/egress; docs/runbooks/opnsense-egress.md."
          - alert: EdgeFirewallVMDown
            # Edge firewall = OPNsense, Proxmox VMID 100 since the 2026-11-10
            # cutover (pfSense VM 101 before; proxmox-exporter pve_up). VM stopped
            # while the host is up = total egress + inter-VLAN + DHCP + DNS loss
            # (single point of failure, no HA). CAVEAT: a GUEST-INTERNAL reboot
            # leaves pve_up==1 (it tracks the qemu process) — so this catches a
            # true VM stop/crash, NOT the in-guest reboot seen on 2026-06-27.
            expr: pve_up{id="qemu/100"} == 0 and on() pve_up{id="node/pve"} == 1
            for: 2m
            labels:
              severity: critical
              subsystem: pfsense
            annotations:
              summary: "OPNsense VM (Proxmox VMID 100) is DOWN while the host is up"
              description: "The edge firewall VM (qemu/100, OPNsense) reports down while the PVE host (node/pve) is up — the cluster has lost its single-point-of-failure gateway/NAT/DHCP/DNS (no HA). Start VM 100 from Proxmox immediately (never VM 101 next to it: pfSense holds the same MACs; docs/runbooks/opnsense.md). Note: an in-guest reboot does NOT trip this (pve_up tracks the qemu process)."
      - name: MyProtein Watch
        rules:
          # This watcher's NORMAL state is silence: it posts to #alerts only when
          # a price actually qualifies, which may be months apart. So a broken
          # watcher looks exactly like a quiet market, and the absence of alerts
          # cannot be read as "no deals" without something else vouching for it.
          #
          # These two are that voucher. They cover every way the job can stop
          # reporting — pod failing, run wedged, RBAC on its
          # state ConfigMap revoked, or the product page changing shape (which
          # exits non-zero on a zero-variant parse, by design).
          #
          # A suspended CronJob is a deliberate pause (`suspend = true` in
          # stacks/myprotein-watch), so all four rules stay silent while it is set.
          #
          # Not covered, and worth knowing: a run that succeeds while silently
          # evaluating the wrong thing. Success here means "fetched, parsed and
          # decided", not "decided correctly".
          #
          # NOTE: the generic JobFailed rule does NOT cover this job. Its
          # `for: 2h` cannot be satisfied alongside its own
          # `(time() - start_time) < 3600` guard, so it has 2047 pending series
          # and 0 firing over 30d — measured 2026-08-17. That gap applies to
          # every CronJob in the cluster and is not fixed here.
          - alert: MyProteinWatchStale
            # 13h ~= two missed 6h runs, matching TailscaleSubnetRouterProbeStale
            # above. One transient failure recovers on the next run without
            # saying anything.
            expr: (time() - kube_cronjob_status_last_successful_time{cronjob="myprotein-watch", namespace="myprotein-watch"}) > 46800 unless on() kube_cronjob_spec_suspend{cronjob="myprotein-watch", namespace="myprotein-watch"} == 1
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "MyProtein price watcher has not completed successfully in {{ $value | humanizeDuration }} (>2 missed 6h runs)"
              description: "The myprotein-watch CronJob (every 6h, ns myprotein-watch) has no recent successful run, so price alerts are UNVERIFIED rather than absent — a deal could be running unreported. Check `kubectl -n myprotein-watch get jobs` and the last pod's logs. A zero-variant parse (exit 1) means the product page shape changed and check.py's parser needs updating; code + tests live in infra/stacks/myprotein-watch/."
          - alert: MyProteinWatchNeverSucceeded
            expr: kube_cronjob_status_last_successful_time{cronjob="myprotein-watch", namespace="myprotein-watch"} == 0 unless on() kube_cronjob_spec_suspend{cronjob="myprotein-watch", namespace="myprotein-watch"} == 1
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "MyProtein price watcher has never completed successfully"
              description: "The myprotein-watch CronJob has no successful run on record. Most likely a deploy-time problem (bad ConfigMap script, missing SLACK_WEBHOOK_URL from ESO, or the ConfigMap-patch Role not applied) rather than a page change."
          # The digest (daily 08:00) is the heartbeat that makes the watcher's
          # silence readable to a human: one line every morning whether or not
          # anything qualified. A missing digest is meant to be noticed by its
          # absence, but "did I just not see it?" is exactly the doubt it exists
          # to remove — so it gets a machine check of its own.
          #
          # 50h ~= two missed daily runs, the same "one transient failure is not
          # worth waking anyone" logic as the 13h above applied to a 24h cadence.
          - alert: MyProteinWatchDigestStale
            expr: (time() - kube_cronjob_status_last_successful_time{cronjob="myprotein-watch-digest", namespace="myprotein-watch"}) > 180000 unless on() kube_cronjob_spec_suspend{cronjob="myprotein-watch-digest", namespace="myprotein-watch"} == 1
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "MyProtein daily digest has not posted in {{ $value | humanizeDuration }} (>2 missed daily runs)"
              description: "The myprotein-watch-digest CronJob (daily 08:00 Europe/London, ns myprotein-watch) has no recent successful run, so the daily 'watcher OK' line in #alerts has stopped arriving and its silence no longer means anything. The digest is read-only and holds no state, so this is a fetch, image-pull or webhook-secret problem rather than a parser one — check `kubectl -n myprotein-watch get jobs` and the last digest pod's logs. Price alerting itself is covered separately by MyProteinWatchStale."
          # Companion to the above, matching the pair used for the check job and
          # for every backup CronJob in this file: a job that has NEVER succeeded
          # has no last-success timestamp to age, so the staleness rule alone
          # would stay silent about a digest that was broken from its first run.
          - alert: MyProteinWatchDigestNeverSucceeded
            expr: kube_cronjob_status_last_successful_time{cronjob="myprotein-watch-digest", namespace="myprotein-watch"} == 0 unless on() kube_cronjob_spec_suspend{cronjob="myprotein-watch-digest", namespace="myprotein-watch"} == 1
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "MyProtein daily digest has never posted successfully"
              description: "The myprotein-watch-digest CronJob has no successful run on record, so the daily heartbeat has never arrived. Most likely a deploy-time problem — missing SLACK_WEBHOOK_URL from ESO, or the script ConfigMap not mounted — rather than anything about MyProtein's page."
      # Broker feeds reconcile what a broker says it holds against what
      # Wealthfolio derives from its own activity ledger. broker-sync pushes
      # the comparison to Pushgateway at the end of each daily run
      # (broker_sync/cli.py, _push_position_drift / _push_run_freshness).
      #
      # Why this group exists: on 2026-05-27, 78 InvestEngine BUY rows were
      # re-inserted into the Wealthfolio ledger and inflated it by GBP 252k.
      # Nothing noticed for days. The drift number that would have shown it
      # was being computed for IBKR alone, and no alert rule read it.
      #
      # There is deliberately NO IEPositionDrift here. InvestEngine has no
      # holdings endpoint wired, the Bearer token in Vault expired 2026-08-24,
      # and there is no broker-sync-invest-engine CronJob. IE reaches
      # Wealthfolio only through the IMAP confirmation path, which has skipped
      # InvestEngine by default since broker-sync 0d23487 — so an "IE drift"
      # series would be an invented number rather than a measurement. Whether
      # their private API exposes holdings at all is tracked as its own bead.
      - name: Broker Sync
        rules:
          # A TOLERANCE, not zero. Fractional-share brokers round their own
          # position differently from a sum over the activity ledger: measured
          # live 2026-09-03, Trading212 GIA VUAG was 4125.09499749 at the
          # broker against 4125.09499836 in the ledger, a gap of -8.7e-07
          # shares with nothing wrong. 0.01 sits four orders of magnitude
          # above that floor and below any fill worth investigating.
          #
          # abs(), not a bare `> 0.01`: the 2026-05-27 incident was a DOUBLE
          # IMPORT, so the ledger exceeded the broker and the drift was
          # NEGATIVE. A one-sided comparison looks straight past that shape.
          #
          # for: 2h — the metric only changes once a day (02:00 UK), so this
          # fires the same night rather than waiting out a second run. Both
          # sides are read in the same request round at 02:00 with markets
          # closed, so "fill visible in /portfolio but not yet in
          # /history/orders" is not a realistic transient here.
          - alert: T212PositionDrift
            expr: abs(t212_position_drift_shares{job="broker-sync-trading212"}) > 0.01
            for: 2h
            labels:
              severity: warning
            annotations:
              summary: "Trading212 {{ $labels.symbol }} is {{ $value | printf \"%.4f\" }} shares away from the Wealthfolio ledger (account {{ $labels.account }})"
              description: "The broker's own position and the quantity Wealthfolio derives from its activity ledger disagree. NEGATIVE means the ledger holds MORE than the broker — a double import, the 2026-05-27 shape. POSITIVE means a fill never landed. Broker side is /api/v0/equity/portfolio, ledger side is Wealthfolio's activities/search; compare both before editing either."
          - alert: IBKRPositionDrift
            # Idle by design today: the IBKR account holds GBP 1.23 of cash
            # and no positions, so provider.open_positions() returns [] and
            # the metric loop emits nothing (verified against the live Flex
            # query 2026-09-03). The rule evaluates fine with no series and
            # starts covering the account the moment it holds something.
            expr: abs(ibkr_position_drift_shares{job="broker-sync-ibkr"}) > 0.01
            for: 2h
            labels:
              severity: warning
            annotations:
              summary: "IBKR {{ $labels.symbol }} is {{ $value | printf \"%.4f\" }} shares away from the Wealthfolio ledger (account {{ $labels.account }})"
              description: "Same check as T212PositionDrift, against the IBKR Flex query's OpenPositions rather than a REST holdings call. NEGATIVE means the ledger holds more than the broker (double import); positive means a fill never landed."
          # Pushgateway serves the last pushed value forever, so a drift of 0
          # from a cron that stopped running a fortnight ago reads exactly
          # like a healthy feed. These three staleness rules are what stop the
          # drift alerts above from going quietly blind, and they are the only
          # cover the IMAP feed can have at all.
          #
          # 50h ~= two missed daily runs, the same threshold MyProteinWatch
          # and the backup jobs use: one transient failure recovers on the
          # next run without saying anything.
          - alert: T212SyncStale
            expr: (time() - t212_sync_last_success_timestamp_seconds{job="broker-sync-trading212"}) > 180000
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "Trading212 sync has not completed successfully in {{ $value | humanizeDuration }} (>2 missed daily runs)"
              description: "CronJob broker-sync-trading212 (daily 02:00 UK, ns broker-sync) has no recent successful run, so t212_position_drift_shares is frozen history rather than a current fact. Check `kubectl -n broker-sync get jobs` and the last pod's logs; a rejected API key surfaces as Trading212AuthError on HTTP 401."
          - alert: IBKRSyncStale
            expr: (time() - ibkr_sync_last_success_timestamp_seconds{job="broker-sync-ibkr"}) > 180000
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "IBKR sync has not completed successfully in {{ $value | humanizeDuration }} (>2 missed daily runs)"
              description: "CronJob broker-sync-ibkr (daily 02:00 UK, ns broker-sync) has no recent successful run. The Flex query is generated server-side at IBKR and expires; a stale or revoked IBKR_FLEX_TOKEN is the usual cause. Check `kubectl -n broker-sync get jobs` and the last pod's logs."
          - alert: IMAPIngestStale
            # The mailbox feed gets no drift metric by design: it carries trade
            # confirmations, and neither InvestEngine nor Schwab exposes
            # holdings to reconcile against. What goes wrong silently is the
            # mailbox going quiet, so freshness is the whole check here.
            expr: (time() - imap_sync_last_success_timestamp_seconds{job="broker-sync-imap"}) > 180000
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "IMAP confirmation ingest has not completed successfully in {{ $value | humanizeDuration }} (>2 missed daily runs)"
              description: "CronJob broker-sync-imap (daily 02:30 UK, ns broker-sync) has no recent successful run, so InvestEngine and Schwab trade confirmations are not reaching Wealthfolio and nothing else watches that path. Usual causes are IMAP credentials in Vault going stale or the mailbox moving. Check `kubectl -n broker-sync get jobs` and the last pod's logs."
          - alert: IMAPIngestFailures
            # `imported` deliberately has NO alert. A healthy run right now
            # fetches mail and imports zero rows, because the ingest skips
            # InvestEngine by default (broker-sync 0d23487) — measured
            # 2026-09-04: fetched=18, imported=0, failed=0. Only `failed`
            # moving off zero means a confirmation was seen and then dropped.
            expr: imap_activities_failed{job="broker-sync-imap"} > 0
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "IMAP ingest could not import {{ $value | printf \"%.0f\" }} confirmation email(s) on its last run"
              description: "broker-sync-imap parsed confirmation emails it could not turn into Wealthfolio activities, so those trades are missing from the ledger and will not reappear on their own. The per-email parse errors are in the last broker-sync-imap pod's logs."
          # A feed that has NEVER pushed leaves an absent series, not a stale
          # one, so the staleness rules above have nothing to age and stay
          # silent about a feed that was broken from its first run. `for: 48h`
          # matches the LVM-snapshot pair above: long enough to ride out a
          # Pushgateway restart reloading its persistence file.
          - alert: T212SyncNeverReported
            expr: absent(t212_sync_last_success_timestamp_seconds{job="broker-sync-trading212"})
            for: 48h
            labels:
              severity: warning
            annotations:
              summary: "Trading212 sync has never reported to Pushgateway"
              description: "No t212_sync_last_success_timestamp_seconds series exists at all, so T212SyncStale and T212PositionDrift are both evaluating nothing. Either the CronJob has never had a successful run, or PUSHGATEWAY_URL is unreachable from the job."
          - alert: IBKRSyncNeverReported
            expr: absent(ibkr_sync_last_success_timestamp_seconds{job="broker-sync-ibkr"})
            for: 48h
            labels:
              severity: warning
            annotations:
              summary: "IBKR sync has never reported to Pushgateway"
              description: "No ibkr_sync_last_success_timestamp_seconds series exists at all, so IBKRSyncStale and IBKRPositionDrift are both evaluating nothing. Note this is distinct from IBKRPositionDrift having no series, which is normal while the account holds no positions."
          - alert: IMAPIngestNeverReported
            expr: absent(imap_sync_last_success_timestamp_seconds{job="broker-sync-imap"})
            for: 48h
            labels:
              severity: warning
            annotations:
              summary: "IMAP confirmation ingest has never reported to Pushgateway"
              description: "No imap_sync_last_success_timestamp_seconds series exists at all, so IMAPIngestStale and IMAPIngestFailures are both evaluating nothing and the confirmation-email path is entirely unwatched."
          # Fidelity is watched differently from its siblings: it pushes
          # nothing to Pushgateway, so these read kube-state-metrics'
          # view of the CronJob instead. That is the signal that actually
          # caught the outage, and it needed no code in the job at all.
          #
          # Why it exists: the broker-sync-fidelity CronJob ran from
          # 2026-04-18 to 2026-09-20 without ever once succeeding, and
          # nothing said so. Its .status.lastSuccessfulTime was simply never
          # set, so this series did not exist, which is exactly what
          # FidelitySyncNeverSucceeded now catches. Five months of a GBP 137k
          # pension frozen at its April value went unnoticed until an audit
          # went looking.
          #
          # 20 days: the job runs on the 1st and 15th, so the widest healthy
          # gap is 17 days. This fires after one missed run plus a few days
          # of grace rather than waiting for two, because the login's
          # device-trust cookies expire 30 days after the last successful
          # login and a silent miss eats that margin.
          - alert: FidelitySyncStale
            expr: (time() - kube_cronjob_status_last_successful_time{namespace="broker-sync", cronjob="broker-sync-fidelity"}) > 1728000
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "Fidelity pension sync has not succeeded for {{ $value | humanizeDuration }}"
              description: "The pension value in Wealthfolio is frozen at whatever the last successful scrape wrote. Most likely the PlanViewer login needs a human: check the job log for 'Fidelity asked for an SMS security code', which means the device trust has lapsed and the session must be re-seeded IN THE CLUSTER BROWSER (homelab browser run --shared-context), not on the devvm — trust is bound to the browser that earns it."
          - alert: FidelitySyncNeverSucceeded
            expr: absent(kube_cronjob_status_last_successful_time{namespace="broker-sync", cronjob="broker-sync-fidelity"})
            for: 48h
            labels:
              severity: warning
            annotations:
              summary: "Fidelity pension sync has never recorded a successful run"
              description: "Kubernetes sets .status.lastSuccessfulTime on a CronJob the first time it observes a successful Job and never clears it, so no series here means the job has never completed once. That was true for five months from 2026-04-18 and is the condition this rule exists to make impossible to miss again."
      - name: Payslip Freshness
        rules:
          # Payslips only reach Paperless because Viktor forwards or uploads the
          # PDF himself. That manual step stopped after pay_date 2026-05-29 and
          # nothing noticed for 98 days (code-oqyb): the payslip-ingest webhook
          # and the actualbudget-payroll-sync CronJob both kept exiting 0 the
          # whole time, because "no new payslip document" is a healthy run for
          # both. So the check has to read the DATA, not a job result.
          #
          # 40 days, per Viktor's ruling. Meta pays monthly on the last working
          # day, so the widest normal gap between two pay_dates is 31 days, and
          # the document is filed on or after the pay date. 40 leaves ~9 days of
          # slack for a late filing and still catches a missed cycle inside a
          # fortnight rather than a quarter.
          #
          # `for: 6h` only debounces a Pushgateway restart reloading its
          # persistence file; by the time this is true it has been true for
          # weeks, so a longer hold would buy nothing.
          - alert: PayslipStale
            expr: (time() - payslip_latest_pay_date_timestamp_seconds{job="payslip-freshness"}) > 3456000
            for: 6h
            labels:
              severity: warning
            annotations:
              summary: "Newest payslip in payslip_ingest is {{ $value | humanizeDuration }} old (>40d, so at least one pay cycle is missing)"
              description: "max(pay_date) in payslip_ingest.payslip has not moved in over 40 days. Nothing in the pipeline is broken when this fires — payslip-ingest reads documents already tagged in Paperless, and no payslip PDF has been filed. Compare payslip_latest_deposit_date_timestamp_seconds: if deposits are still arriving, he was paid and only the document is missing. Fix is to forward or upload the payslip PDFs to Paperless; the parser picks them up on the next webhook with no further work. Runbook context is on bead code-oqyb."
          # Pushgateway serves the last pushed value forever, so a frozen
          # pay_date from an exporter that died still ages and still trips
          # PayslipStale — safe, but for the wrong reason. This rule is what
          # tells the two apart.
          #
          # 26h ~= four missed 6-hourly runs. Shorter than the 50h the daily
          # broker-sync and backup jobs use, because this one runs 4x a day and
          # a whole day of frozen data is already more blindness than it needs.
          - alert: PayslipFreshnessExportStale
            expr: (time() - payslip_freshness_last_success_timestamp_seconds{job="payslip-freshness"}) > 93600
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "payslip-freshness-export has not completed successfully in {{ $value | humanizeDuration }}"
              description: "CronJob payslip-freshness-export (every 6h, ns payslip-ingest) has no recent successful run, so payslip_latest_pay_date_timestamp_seconds is frozen history rather than a current fact and PayslipStale is reading a stale number. The job refuses to push when any of its three queries (payslips, Meta deposits, UK price indexes) returns nothing, so an empty result looks like this rather than like a 1970 pay date. Check `kubectl -n payslip-ingest get jobs` and the last pod's logs; a rotated pg-payslip-ingest password surfaces here first."
          # A feed that has never pushed leaves an ABSENT series, not a stale
          # one, so neither rule above can age anything and both stay silent
          # about an exporter that was broken from its first run. 48h matches
          # the other NeverReported pairs — long enough to ride out a
          # Pushgateway restart reloading persistence.
          - alert: PayslipFreshnessNeverReported
            expr: absent(payslip_latest_pay_date_timestamp_seconds{job="payslip-freshness"})
            for: 48h
            labels:
              severity: warning
            annotations:
              summary: "payslip freshness has never reported to Pushgateway"
              description: "No payslip_latest_pay_date_timestamp_seconds series exists at all, so PayslipStale is evaluating nothing and the payslip gap that produced code-oqyb could repeat unseen. Either payslip-freshness-export has never had a successful run, or the Pushgateway URL is unreachable from the payslip-ingest namespace."
          # The ONS publishes each index for month M in the middle of M+1,
          # and the weekly uk-inflation-sync can lag that by a week, so the
          # newest month is normally 45 to 90 days old. 100 days means a whole
          # release was missed: the sync failed or the ONS moved a series.
          - alert: UkInflationStale
            expr: (time() - uk_price_index_latest_month_timestamp_seconds{job="payslip-freshness"}) > 8640000
            for: 6h
            labels:
              severity: warning
            annotations:
              summary: "Newest UK {{ $labels.series }} month in payslip_ingest.uk_price_index is {{ $value | humanizeDuration }} old (>100d)"
              description: "The weekly CronJob uk-inflation-sync (ns payslip-ingest) copies ONS CPI (D7BT), CPIH (L522) and RPI (CHAW) into payslip_ingest.uk_price_index for the pay-against-inflation panels on the anca-payslips dashboard, and it has missed at least one monthly ONS release. Check `kubectl -n payslip-ingest get jobs` and the last uk-inflation-sync pod's log: 'ONS answered <status>' means the ONS refused or moved a series URL (payslip_ingest/sync/inflation.py SERIES). Run it by hand with `python -m payslip_ingest sync-inflation` in the payslip-ingest pod."
      # =====================================================================
      # F1 Stream sources
      # =====================================================================
      # The failure these rules exist for: f1.viktorbarzin.me served ZERO
      # streams from 2026-08-26 10:36 to 2026-09-05, about ten days, and
      # nothing told anyone. Two upstreams broke independently (pitsport
      # rewrote its API to /v1/live-now and started 404ing the old paths;
      # aceztrims' embed host swapped a base64 blob for a pair of XORed hex
      # strings). tv/docs/archive/playback-guard.md has the incident.
      #
      # These rules are the always-on floor under the tv Watcher (stacks/tv
      # /watcher.tf). Since tv plan 2026-11-01-f1-channels-build F1 live
      # streams are Feeds of Channels: the Watcher watches the 24/7 F1
      # Channels all the time and F1 Live from 60 minutes before a session,
      # and files a `channel-source` issue that dispatches source-fixer when
      # one has no smooth Feed. That replaced the hourly playback guard
      # CronJob. The Watcher alerts per Channel, so a single source going dry
      # while the Channel plays on its other Feeds is still these rules' job.
      #
      # Metric contract (tv/, tv repo): tv_f1_streams_served is a gauge
      # labelled by `source` (site_key: pitsport, aceztrims, streamed) counting
      # currently-served verified streams. The two *_timestamp_seconds gauges
      # report 0 — NOT the current time — for a source that has never
      # succeeded, because a now-valued timestamp reads as healthy and is how a
      # ten-day outage stays invisible. No total is exposed; sum() it here.
      #
      # Scrape job: `tv` (extraScrapeConfigs), 1m, every app pod by pod
      # discovery, each series labelled with the pod's `role`.
      # `up{job="tv"} == 0` is already covered by ScrapeTargetDown (30m,
      # warning) — no rule here duplicates it.
      #
      # WHY role="control" ON THE EXTRACTION GAUGES. Only tv-control (the
      # TypeScript Role that took the Python Worker's and Watcher's jobs)
      # extracts. Until 2026-12-08 these read role=~"worker|control|" to
      # cover the Python Worker and the pre-ADR-0029 monolith; the Python
      # server was deleted that day. The playback counters
      # (TvPlaybackFailing and below) are summed across every pod on purpose.
      - name: F1 Stream Sources
        rules:
          # THE rule. Sustained zero across every source is the ten-day
          # outage's own signature, and it fires on day one of a repeat.
          #
          # 2h, from the extraction logs in Loki rather than a guess. Over
          # 2026-08-18..08-23 — midweek, no F1 on — tv logged 284
          # extraction runs and NOT ONE of them returned zero streams;
          # aceztrims published 1-2 streams around the clock, 02:00 UTC
          # included. Over 2026-08-27..08-30, inside the outage, 156 runs
          # returned zero in a row. So an all-zero run is not a quiet period
          # here, it is a fault, and there is no measured healthy stretch this
          # threshold has to clear. Extraction runs every 10800s while idle
          # and every 900s pre-session and live (CHECK_INTERVALS in
          # tv/f1/session_clock.py, reached from _scheduled_extraction), so
          # the 12h hold below is 4 consecutive idle cycles: past any single
          # bad run or a deploy, well short of a day.
          #
          # keep_firing_for damps the half-recovered shape: a site that goes
          # dry, catches one stream on one cycle, and goes dry again is still
          # broken, and without this it would resolve and re-fire on that.
          #
          # Two defences against reading its own metric wrong. `or on()
          # vector(0)` covers tv_f1_streams_served emitting NO series for a dry
          # source rather than an explicit 0 — sum() over an empty vector
          # returns no series, not zero, so without this the rule would go
          # silent in precisely the all-sources-dry case it is named after.
          # The `and on()` guard then requires the exposition to be live, so a
          # dead pod produces F1MetricsMissing alone instead of both.
          # tv_f1_extraction_last_run_timestamp_seconds is the anchor because the
          # contract makes it a single unlabelled gauge that is always present
          # while /metrics answers.
          # dlhd (tv/channels/dlhd.py, tv/channels/dlhd_tickets.py): since
          # 2026-11 a dlhd Feed plays only with a Ticket a chrome-fleet pool
          # worker redeems through Cloudflare Turnstile, once per Channel every
          # 12 h. 806 Channels exist on dlhd alone, and the site changed its flow
          # without notice in 2026-11 (tv docs/investigation-2026-11-30-dlhd-
          # tickets.md). Redeems are tried by presses and proving checks; when
          # every one fails for 6 h the site has changed again.
          - alert: DlhdTicketsFailing
            expr: |
              sum(increase(tv_dlhd_tickets_total{result="redeemed"}[6h])) == 0
              and on() sum(increase(tv_dlhd_tickets_total{result="failed"}[6h])) > 0
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "tv: no dlhd Ticket redeemed in 6 h while redeems were tried, so dlhd Channels do not play"
              description: "Every dlhd Ticket redeem in the last 6 hours failed (tv_dlhd_tickets_total{result=\"failed\"} rose, {result=\"redeemed\"} did not). The redeem loads thedaddy.li/watch.php?id=<n> on a chrome-fleet pool worker, passes Turnstile and reads the ticket off the player's playlist-token request. Check `homelab logs query '{namespace=\"tv\"} |= \"dlhd\"' --since 6h`, then re-learn the site with the tv repo's docs/architecture/relearning-a-site.md (worked example: docs/investigation-2026-11-30-dlhd-tickets.md)."
          - alert: F1AllSourcesDry
            expr: |
              (sum(tv_f1_streams_served{role="control"}) or on() vector(0)) == 0
              and on() tv_f1_extraction_last_run_timestamp_seconds{role="control"} > 0
            # 12h is Viktor's choice, asked directly on 2026-09-06 when offered
            # 20m / 2h / 12h. It still catches the failure that prompted all of
            # this: during the 2026-08-26..09-05 outage 156 consecutive runs
            # came back empty, so this fires on day one rather than day nine.
            # What it gives up is a Friday-evening break surfacing before
            # Saturday morning, which he accepted because the repair agent is
            # autonomous and race weekends were the playback guard's job. Since
            # 2026-11 they are the Watcher's (F1 Live from 60 minutes before a
            # session) and TvF1LiveWithoutFeeds's.
            for: 12h
            keep_firing_for: 6h
            labels:
              severity: warning
            annotations:
              summary: "tv has served zero streams from every source for over 12h, so the site shows nothing"
              description: "sum(tv_f1_streams_served) has been 0 across all sources for twelve hours, which is the hold this rule actually carries. Measured over 284 healthy extraction runs (2026-08-18..08-23, midweek) this never once happened, so treat it as every upstream extractor being broken rather than a quiet period. Check tv_f1_source_last_extraction_ok per source to see whether they are raising or returning empty, then `homelab logs query '{namespace=\"tv\"} |= \"Extraction run complete\"'`. The tv Watcher reports only Channels with no smooth Feed (its health card is https://tv.viktorbarzin.me/admin/channels), and watches F1 Live only from 60 minutes before a session, so between race weekends nothing else reports this."
          # Without this every other rule in the group evaluates nothing and
          # goes quiet, which is the same silence the ten-day outage had.
          # sum() over an empty vector returns NO series rather than 0, so
          # F1AllSourcesDry cannot fire when the endpoint disappears — only
          # this can. Causes worth expecting: /metrics removed or renamed, the
          # scrape job misconfigured, or the Worker pod (the single tv
          # pod before ADR-0029) not running. The scrape reads pods directly, so
          # Anubis is not in its path.
          #
          # 30m matches ScrapeTargetDown's hold so a dead pod produces one
          # alert rather than two at different times.
          #
          # Anchored on the extraction timestamp, NOT on tv_f1_streams_served.
          # If the backend omits a source's gauge while that source is dry,
          # then tv_f1_streams_served vanishes entirely when everything is dry —
          # and keying on it would report a healthy pod as a missing endpoint
          # while the real fault (nothing being served) went unnamed. The
          # extraction timestamp is a single unlabelled gauge that is always
          # exposed, so its absence means the exposition itself is gone.
          - alert: F1MetricsMissing
            expr: absent(tv_f1_extraction_last_run_timestamp_seconds{role="control"})
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "tv /metrics has returned nothing for 30m — every F1 stream alert is now blind"
              description: "Prometheus has no tv_f1_extraction_last_run_timestamp_seconds series at all, so F1AllSourcesDry, F1ExtractionStalled, F1SourceStale, F1SourceExtractionErroring and F1ExtractionNotResolving are all evaluating nothing. The series is read from tv-control only (role=\"control\"), so either the tv-control pod is down (ScrapeTargetDown says so too) or /metrics moved. Confirm with `homelab k8s status tv` and a direct read of http://tv-control.tv.svc.cluster.local/metrics from in-cluster."
          # The extraction loop itself stopping. Distinct from every source
          # failing: the sources look frozen at their last values rather than
          # empty, so nothing above notices while the site quietly serves
          # yesterday's links.
          #
          # 7h, and the arithmetic behind it moved on 2026-09-18.
          #
          # This said "2h = 4 missed runs at the idle 30-minute cadence", which
          # stopped being true when the cadence table grew phases. The idle
          # interval is CHECK_INTERVALS[Phase.IDLE] = 10800s
          # (tv/f1/session_clock.py), so 2h was BELOW one normal idle gap and
          # the rule fired on healthy midweek behaviour: measured over the 30
          # days to 2026-09-18, the 7200s condition held in 730 of ~8640 5-min
          # samples, 8.4% of the time. 25200s held in 0 of them.
          #
          # 7h is a little over two missed idle cycles, so it still catches a
          # scheduler that died while clearing every ordinary gap. The
          # live-session cadence is 900s, so this stays loose by design during
          # a session and should not fire on a slow run holding a chrome-fleet
          # lease.
          - alert: F1ExtractionStalled
            # Same `> 0` guard as F1SourceStale, and for the same reason: this
            # gauge reads 0 until the first extraction completes after a pod
            # restart, so without it every deploy fires this instantly.
            expr: |
              (time() - tv_f1_extraction_last_run_timestamp_seconds{role="control"}) > 25200
              and tv_f1_extraction_last_run_timestamp_seconds{role="control"} > 0
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "tv has not run an extraction in {{ $value | humanizeDuration }} (>2 missed idle cycles)"
              description: "The stream_extraction job on tv-control (3h idle, 15 min pre-session and live, server/roles/control/src/extraction/runner.ts in the tv repo) has not completed a run in over seven hours, so every stream the site is serving is stale and no new ones are being found. This is the scheduler, not the upstreams — check tv-control's logs (`kubectl -n tv logs deploy/tv-control`) for an exception that killed the job, and whether the pod restarted into a bad state."
          # Per-source staleness, scoped to aceztrims ON PURPOSE.
          #
          # 6h, kept, with its arithmetic corrected on 2026-09-18.
          #
          # This claimed "6h = 12 consecutive dry cycles" and "two orders of
          # magnitude above" the normal gap. Both were written against a
          # 30-minute idle cadence that no longer exists: the idle interval is
          # CHECK_INTERVALS[Phase.IDLE] = 10800s (tv/f1/session_clock.py), so
          # 21600s is TWO idle cycles, not twelve.
          #
          # The threshold is nonetheless the right one, which is why it did not
          # move. aceztrims still has the only measured around-the-clock
          # baseline (284 of 284 runs over five midweek days returned its
          # streams), and over the 30 days to 2026-09-18 its worst observed gap
          # between successes was 12330s, 3.4h. So 6h is 1.75x the worst real
          # gap and it held in 0 of ~8640 5-min samples. Widening it to a
          # literal twelve cycles would be 36h, which fires no less often and
          # costs 30 hours of detection latency on a source the repair agent
          # fixes unattended.
          #
          # pitsport and streamed are deliberately NOT in this selector.
          # pitsport publishes per session, so returning nothing between race
          # weekends is CORRECT — a wall-clock staleness rule for it cannot
          # tell "extractor broken" from "no F1 on" without a threshold wider
          # than the summer break, which is too slow to be worth having. Their
          # season-independent signal is F1SourceExtractionErroring below, and
          # their in-session coverage is the Watcher's F1 Live gate and
          # TvF1LiveWithoutFeeds. Add a source
          # to this regex only once it has a measured around-the-clock
          # baseline of its own.
          #
          # The `> 0` guard is load-bearing: the contract makes 0 mean "never
          # succeeded", and time() - 0 is 56 years, so without it this fires
          # instantly for any source that has not yet had a first success.
          # severity=info ON PURPOSE. Asked directly on 2026-09-06, Viktor
          # chose "repair silently, tell me only if the fix fails" for a
          # single dead source while the site still plays. info routes to
          # #alerts with repeat_interval 8760h, so this posts one line and
          # never nags while the repair agent works, and source-fixer's own
          # Slack message covers the case where that repair fails.
          #
          # Not removed altogether, because nothing else watches one source:
          # the Watcher alerts on a Channel with no smooth Feed, and Sky
          # Sports F1 stays up on its other sites' Feeds while one source is
          # dead, so without this a source dying on a Tuesday is seen by
          # nobody.
          - alert: F1SourceStale
            # The age must be the LEFT operand: `A and B` returns the samples
            # of A, so with the operands the other way round $value renders the
            # raw unix timestamp and the Slack line reads "dry for 56.7 years".
            expr: |
              (time() - tv_f1_source_last_success_timestamp_seconds{source=~"aceztrims",role="control"}) > 21600
              and tv_f1_source_last_success_timestamp_seconds{source=~"aceztrims",role="control"} > 0
            for: 30m
            labels:
              severity: info
            annotations:
              summary: "tv source {{ $labels.source }} has produced no streams in {{ $value | humanizeDuration }} (normal gap is one 3h idle cycle; worst measured 3.4h)"
              description: "This source publishes around the clock — measured 1-2 streams on every one of 284 extraction runs over 2026-08-18..08-23, including 02:00 UTC midweek — so six hours of nothing means its extractor or its upstream has changed. This is the shape aceztrims broke in on 2026-08-26, when the embed host swapped a base64 encodedUrl blob for a pair of XORed hex strings and the resolver returned nothing while the page still looked fine."
          # The season-independent per-source check, and the one that catches
          # what actually happened to pitsport: it rewrote its API, the old
          # /v1/streams/live and /v1/streams/24h started 404ing, and the
          # extractor raised. A source returning nothing can be correct at any
          # hour; a source whose extraction attempt does not complete cannot.
          #
          # 2h = 4 consecutive failed cycles at the idle cadence. Upstreams
          # rate-limit and time out transiently, so a single bad run must not
          # page; four in a row is a change, not weather.
          # severity=info ON PURPOSE. Asked directly on 2026-09-06, Viktor
          # chose "repair silently, tell me only if the fix fails" for a
          # single dead source while the site still plays. info routes to
          # #alerts with repeat_interval 8760h, so this posts one line and
          # never nags while the repair agent works, and source-fixer's own
          # Slack message covers the case where that repair fails.
          #
          # Not removed altogether, because nothing else watches one source:
          # the Watcher alerts on a Channel with no smooth Feed, and Sky
          # Sports F1 stays up on its other sites' Feeds while one source is
          # dead, so without this a source dying on a Tuesday is seen by
          # nobody.
          - alert: F1SourceExtractionErroring
            expr: tv_f1_source_last_extraction_ok{role="control"} == 0
            for: 2h
            labels:
              severity: info
            annotations:
              summary: "tv extractor for {{ $labels.source }} has been raising for 2h"
              description: "This source's last four extraction attempts ended in an exception rather than returning a (possibly empty) list, so the site has lost it entirely. Unlike an empty result, this is wrong in any season — pitsport returning nothing between race weekends is normal, pitsport throwing is not. That is the exact 2026-09-05 failure: pitsport moved to /v1/live-now and 404'd the paths the extractor still asked for. Read the error in tv-control's logs (`kubectl -n tv logs deploy/tv-control`) before assuming the upstream is down."
          # The gap the three rules above leave: a source that finds F1,
          # recognises it, and still ends the run with nothing. Every rule so
          # far reads the END of the funnel — served, cached, or an exception —
          # and at the end those are all 0 whether the upstream had nothing,
          # our F1 detector rejected everything, or resolution failed. All
          # three look like a quiet Sunday.
          #
          # Added 2026-09-13, the day the middle stage broke and nothing said
          # so. streamed.pk changed its `language` field from
          # "English - Sky Sports F1" to a bare "English"; the series regex had
          # only ever been matching the broadcaster's brand, so both English
          # feeds of the Spanish GP stopped being recognised as Formula 1 and
          # the site served one aceztrims channel through a live race. sum() was
          # 1, not 0, so F1AllSourcesDry stayed quiet; F1SourceStale watches
          # aceztrims alone; the extractor raised nothing. Viktor noticed by
          # looking at the page.
          #
          # Metric contract (tv/metrics.py, tv repo): the funnel is
          # measured at two points per source. tv_f1_extraction_discovered is what
          # the upstream offered before any series filtering — always non-zero
          # for streamed, whose motorsport endpoint carries NASCAR and rally
          # year-round. tv_f1_extraction_matched is how many of those the
          # extractor recognised as F1 and tried to serve. Neither is
          # zero-filled: an extractor that does not report its funnel emits no
          # series rather than a standing 0, so this rule only ever speaks for
          # sources that actually measure themselves.
          #
          # Why match and not discovered. `discovered > 0 and cached == 0` is
          # equally an ordinary Tuesday — five NASCAR candidates, no F1, cache
          # correctly empty — and would fire most days of the year until
          # someone muted it. `matched > 0` is only true when we believe F1 is
          # there, which makes the rule silent between race weekends without
          # needing a calendar gate.
          #
          # 2h = 4 idle cycles, matching F1SourceExtractionErroring. Resolution
          # leans on a shared chrome-fleet lease and a third-party embed host,
          # so single-cycle failures are expected and must not page.
          - alert: F1ExtractionNotResolving
            expr: |
              tv_f1_extraction_matched{role="control"} > 0
              and on(source) tv_f1_streams_cached{role="control"} == 0
            for: 2h
            labels:
              severity: warning
            annotations:
              summary: "tv found {{ $value }} F1 stream(s) from {{ $labels.source }} and could not turn any of them into a playable one for 2h"
              description: "Discovery and F1 detection both worked — this source recognised Formula 1 — and nothing reached the cache, so the failure is in resolution: the browser capture returned no playlist, or every candidate resolved to something unplayable. Check `homelab logs query '{namespace=\"tv\"} |= \"yielded a playlist\"'` for the capture's own count, then whether chrome-fleet is leasing (`homelab k8s status chrome-service`). A dead embed host after a session ends is the benign case and clears itself; four consecutive cycles during a race weekend is not. Compare tv_f1_extraction_discovered against tv_f1_extraction_matched to rule out a detection problem instead."
          # The last stage of the funnel, and the one no rule watched: streams
          # cached and none of them served. Added 2026-09-18 from the live
          # streaming audit.
          #
          # F1ExtractionNotResolving above stops at the cache. Past it the
          # verifier can still reject every candidate, and when it does the
          # exposition reads cached > 0 with served == 0 while the site shows
          # an empty list. Nothing in this group spoke for that shape:
          # F1AllSourcesDry needs every source at zero AND fires on 12h,
          # F1SourceStale watches aceztrims alone, and the extractor raises
          # nothing because it did its job.
          #
          # SITE-WIDE, deliberately, and not the per-source `and on(source)`
          # form the audit first proposed. Measured before writing it: the
          # per-source condition held for `streamed` in 1091 of 2012 5-min
          # samples over 7 days, 54% of the time, because that source
          # habitually caches candidates the verifier then rejects. An alert
          # true half the time is an alert someone mutes. The site-wide form
          # held in 26 of ~8640 samples over 30 days and in none at all over
          # the last 7, so it speaks only when the whole site has candidates
          # and is serving nobody.
          #
          # 30m is five idle scrapes and well inside one 10800s extraction
          # cycle, so a verifier that comes back on the next pass is not
          # reported. The `or on() vector(0)` on the served side is the same
          # defence F1AllSourcesDry carries: sum() over an empty vector returns
          # no series rather than 0.
          #
          # GATED on the calendar since 2026-12-10 (Viktor): a stream nobody
          # will watch soon does not matter, so the rule speaks only when a
          # session is at most 30h away, running, or just ended (phases
          # weekend, pre_session, live, post_session). In idle and off_season
          # it stays quiet whatever the verifier says. max() for the same
          # reason TvPlaybackFailing uses it: one series per phase.
          - alert: F1ZeroSupply
            expr: |
              sum(tv_f1_streams_cached{role="control"}) > 0
              and on() (sum(tv_f1_streams_served{role="control"}) or on() vector(0)) == 0
              and on() (max(tv_f1_schedule_phase{phase=~"weekend|pre_session|live|post_session"}) == 1)
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "tv has {{ $value }} stream(s) cached and is serving none of them, with an F1 session near"
              description: "Extraction found streams and verification rejected all of them, so the site lists nothing while the pipeline reports itself healthy. This is the stage past F1ExtractionNotResolving: the cache has entries and tv_f1_streams_served is 0 across every source. Check what the verifier is rejecting with `homelab logs query '{namespace=\"tv\"} |= \"candidate(s) rejected\"' --since 1h`, which names the HTTP status per candidate. A whole-site rejection usually means the upstreams rotated a token format or an origin started refusing our egress, not that six independent streams died at once."
          # The daily source probe stopping. Added 2026-11 with the probe (tv
          # plan 2026-11-01-f1-channels-build, decision 9). Once a day at
          # 06:00 UTC the Worker asks each dormant extractor's upstream whether
          # it answers in the shape the extractor reads, and files a
          # `channel-source` issue for source-fixer when one starts to. A probe
          # that has stopped running looks exactly like every dormant site
          # staying dead, so this is the only thing that tells them apart.
          #
          # 129600s is 36 hours: one missed daily run plus 12 hours, past a
          # Worker restart across 06:00 and short of a second missed run.
          #
          # The `> 0` guard is not in the design's expression and was added
          # for the same reason F1SourceStale carries one: a gauge the Worker
          # has not set since it started exports 0, and time() - 0 is 56
          # years, so without it every Worker restart outside 06:00 would fire
          # this an hour later. The cost is that a Worker restarted before its
          # first run says nothing until that run. Seeding the gauge at start
          # from the last run the Worker stored (tv:v1:source-probe) would
          # close that window.
          - alert: TvSourceProbeStale
            expr: |
              (time() - tv_source_probe_last_run_timestamp_seconds{role="control"}) > 129600
              and tv_source_probe_last_run_timestamp_seconds{role="control"} > 0
            for: 1h
            labels:
              severity: warning
            annotations:
              summary: "tv daily source probe has not run for {{ $value | humanizeDuration }}"
              description: "tv-control's source_probe job (daily at 06:00 UTC, server/roles/control/src/sources/probe.ts in the tv repo) has not completed a run in over 36 hours, so a dormant F1 site that starts answering again would not be noticed and nothing dispatches source-fixer for it. Check tv-control's log for the job with `homelab logs query '{namespace=\"tv\"} |= \"source_probe\"' --since 48h`, and the last run it recorded: the contract call SourceService.GetSourceProbe as an admin. SourceService.RunSourceProbe with dry set runs it now without filing."
          # F1 Live on air with no Feed at all. Added 2026-11 with F1 Live
          # (tv plan 2026-11-01-f1-channels-build). F1 Live is the Channel
          # whose Feeds are the per-session streams (streamed, ppv); it is
          # listed from 30 minutes before a session to 30 minutes after it.
          # The Watcher already files an issue at T-30 minutes when F1 Live
          # has no Feed; this is the floor under it, in case the Watcher is
          # down or its issue could not be filed.
          #
          # rehearsal="0" keeps an admin rehearsal out of it: a rehearsal runs
          # with whatever streamed and ppv list at the time, and its alerts are
          # drills. max() because more than one pod may report the on-air
          # gauge; the `or on() vector(0)` covers tv_f1_live_feeds emitting no
          # series when F1 Live has no Feed, since sum() over an empty vector
          # returns no series rather than 0.
          #
          # 20m: F1 Live goes on air 30 minutes before the session, so this
          # fires about 10 minutes before lights out at the earliest, after
          # the extraction cadence (900s pre-session) has had two runs to find
          # a stream.
          #
          # Not while Sky Sports F1 plays (2026-11-06, Viktor): it carries every
          # session in English, so an empty F1 Live then leaves the session
          # watchable. Brazil FP1 fired this and the Watcher's sev2 issue
          # (viktor/infra#167) with Sky Sports F1 up the whole time, because
          # streamed.pk has closed and ppv listed the session at T-29 minutes.
          # tv_watcher_channel_up is the Watcher's own up gauge (a Feed played
          # in the last 2 minutes); the `or on() vector(0)` keeps the rule a
          # floor when the Watcher is down and exports nothing.
          - alert: TvF1LiveWithoutFeeds
            expr: |
              max(tv_f1_live_on_air{rehearsal="0"}) == 1
              and on() (sum(tv_f1_live_feeds) or on() vector(0)) == 0
              and on() (max(tv_watcher_channel_up{channel="sky-sports-f1"}) or on() vector(0)) == 0
            for: 20m
            labels:
              severity: warning
            annotations:
              summary: "tv F1 Live is on air with no Feed and Sky Sports F1 is down, for 20m"
              description: "A session is on (tv_f1_live_on_air), F1 Live has no Feed from any site, and the Watcher sees Sky Sports F1 down too, so the F1 group has no English stream of the session. Check what extraction found with `homelab logs query '{namespace=\"tv\"} |= \"Extraction run complete\"' --since 1h`, and whether F1 detection or English-only rejected the session's streams. The Watcher files a `channel-source` issue for f1-live at T-30 minutes when it has no Feed; look for it on viktor/infra before filing another."
          # Playback failing at the client, which no rule watched either.
          #
          # ADR-0003 decided against alerting on client-reported playback,
          # because a counter fed by browsers is attacker-writable and noisy,
          # and that reasoning still holds for the general case. This amends it
          # rather than reverses it: the rule is GATED on the calendar phase,
          # so it can only speak during pre-session and live, which is the one
          # window where a burst of client fatals means the thing Viktor is
          # about to watch is broken and nothing else will say so in time.
          # Between sessions it is inert whatever the clients report, so the
          # noise ADR-0003 was avoiding stays out.
          #
          # Threshold measured against 30 days of real data before writing it:
          # `sum(increase(tv_playback_fatal_errors_total[15m]))` peaked at 35.4,
          # the ungated `> 5` condition held in 17 of ~8640 5-min samples, and
          # the phase-gated one in 6. So it can fire, it has room above the
          # routine, and it is not going to talk during a quiet Tuesday.
          #
          # max() on the guard rather than a bare selector: tv_f1_schedule_phase
          # is one series per phase, so an unaggregated `== 1` would match the
          # live series and the pre_session series separately and the `and on()`
          # would find no shared label set.
          - alert: TvPlaybackFailing
            expr: |
              sum(increase(tv_playback_fatal_errors_total[15m])) > 5
              and on() (max(tv_f1_schedule_phase{phase=~"live|pre_session"}) == 1)
            for: 10m
            labels:
              severity: critical
            annotations:
              summary: "tv clients reported {{ $value | printf \"%.0f\" }} fatal playback errors in 15m during a session"
              description: "Playback is dying outright on viewers' devices while a session is on. Break it down by site, device and rung with `sum by (site, device, rung) (increase(tv_playback_fatal_errors_total[15m]))` before touching anything: one site failing is a source problem and the answer is to switch feeds, every site failing on one device class is ours. This rule is calendar-gated by design (ADR-0003), so it says nothing between sessions no matter what clients report."
          # Added 2026-10-09. The live quality ladder did not start on the
          # strmd.st source from 2026-09-12 to 2026-10-09: the provider moved its
          # segments behind a fake WebP header, the relay only stripped a fake
          # PNG one, and ffmpeg exited "Invalid data found when processing
          # input". Browsers kept playing the source, so every phone quietly
          # got full quality and the only sign was a log line.
          #
          # Not calendar-gated, unlike TvPlaybackFailing. That rule reads
          # client telemetry (ADR-0003); this counter is server-side and moves
          # only when a viewer asks for the ladder. The 30 days of failure logs
          # before this rule put the peaks in live (2026-10-04, 324 in an hour),
          # post_session (2026-10-09, the one a viewer reported) and idle
          # (2026-09-25/26), so a live|pre_session gate would have missed two
          # of the three.
          #
          # Threshold: healthy days show isolated failures, 1-2 per 15m at
          # most, counted per waiting client in the logs. The counter counts
          # once per encoder, which is fewer. More than 3 in 30m is a source
          # the ladder cannot read, not a hiccup.
          - alert: TvLadderStartFailing
            expr: |
              sum(increase(tv_transcode_start_failures_total[30m])) > 3
            for: 0m
            labels:
              severity: warning
            annotations:
              summary: "tv live quality ladder failed to start {{ $value | printf \"%.0f\" }} times in 30m"
              description: "Viewers who asked for 540p/360p are being sent back to the full-quality source. Read the reason off the encoder's stderr: `homelab logs query '{namespace=\"tv\"} |~ \"transcode: .* (exited rc=|produced nothing)\"' --since 1h`. 'Invalid data found when processing input' usually means a provider changed how it disguises segments (see Disguised segment in tv's CONTEXT.md); run ffprobe in the pod against the /proxy URL to see what ffmpeg thinks the segment is. reason=timeout with no exits points at the encoder or the GPU instead."
          # Added 2026-10-10 with tv's Member sign-in (ADR-0021). The
          # app asks Authentik whether a signed-in Member is still in
          # "TV Users" each time the site loads in their browser and each time
          # one of their TVs launches. When Authentik does not answer, the last
          # known answer stands so nobody is locked out, which also means a
          # person removed from the group keeps access until a check gets
          # through. This rule is how that window gets noticed.
          #
          # Threshold: checks run only on a page load or a TV launch, a few
          # dozen a day in this household, so three failures in half an hour
          # is a pattern rather than one dropped request.
          - alert: TvMembershipCheckUnreachable
            expr: |
              sum(increase(tv_membership_check_total{outcome="unreachable"}[30m])) >= 3
            for: 0m
            labels:
              severity: warning
            annotations:
              summary: "tv could not reach Authentik for {{ $value | printf \"%.0f\" }} membership checks in 30m"
              description: "Signed-in Members and their TVs are being admitted on their last known TV Users membership. Find the reason with `homelab logs query '{namespace=\"tv\"} |= \"membership\"' --since 1h`. A 401 or 403 from Authentik means the svc-tv API token (infra stacks/tv/members.tf) was revoked or lost its role; a timeout means Authentik itself is down."
          # Added 2026-10-16. The viewing record (tv ADR-0014) drops a
          # beat rather than make a viewer wait, and until now counted each
          # drop only on its admin page. On 2026-10-15 the record looked dead
          # for hours and nothing outside that page could say whether beats
          # were being written or dropped. (That evening it was neither: the
          # rows were on pg-cluster-v18 and the reads went to the frozen PG16
          # cluster.) tv_viewing_beats_written_total now answers the first
          # question; this rule covers the second.
          #
          # reason="rate" is excluded: it is a client beating faster than one
          # write per ten seconds with nothing new, and those rows are not
          # lost. Every other reason is a beat that will never be a row.
          #
          # Threshold: one failed write rests the recorder for 30 s, which
          # drops one or two beats per viewer at a 20 s beat. More than 10 in
          # 30m is several failures or a sustained outage, not one hiccup. A
          # database down for 30 minutes with two viewers is about 180.
          - alert: TvViewingRecordDropping
            expr: |
              sum(increase(tv_viewing_beats_dropped_total{reason!="rate"}[30m])) > 10
            for: 0m
            labels:
              severity: warning
            annotations:
              summary: "tv dropped {{ $value | printf \"%.0f\" }} viewing beats in 30m"
              description: "Viewing beats are not reaching Postgres. Split by reason with `sum by (reason, pod) (increase(tv_viewing_beats_dropped_total[30m]))`. error and cooloff mean writes are failing: read `homelab logs query '{namespace=\"tv\"} |= \"[viewing] could not\"' --since 1h`. in-flight means writes are slow to return. cap or playback-cap means a client is looping. To confirm rows are landing, read the database the apps use: `homelab k8s db pg-cluster --db tv -- \"select max(at) from viewing_beats\"` (CLI v0.27.2 or later follows the postgresql Service)."
          # The tv Watcher's download over its budget. Added 2026-10-16.
          # The plan and ADR-0044 give the Watcher 45 Mbit/s of the house
          # downlink (which averages 214 Mbit/s) while Feeds learn; it was 30
          # until 2026-10-18. Before the
          # budget it measured about 51 Mbit/s around the clock and 86-90 after
          # restarts. The Watcher now holds its full watches to
          # WATCHER_DOWNLOAD_BUDGET_MBPS by its own measured rates and exports
          # that budget, so this compares what the Watcher's reads actually
          # receive with 1.2 times it.
          # Since 2026-12-08 the left side is tv_watcher_received_bytes_total,
          # the body bytes the Watcher's reads receive (home and UK exit), not
          # tv-control's container receive counter, which also carries
          # extraction, scrapes and database traffic (tv plan
          # 2026-12-08-finish-the-rewrite).
          # `or on() vector(45)` keeps the rule working if the gauge is missing;
          # keep it equal to WATCHER_DOWNLOAD_BUDGET_MBPS in watcher.tf.
          # The 30m rate and 30m hold leave out the minutes after a restart,
          # when unmeasured Feeds are costed at an estimate.
          # Since 2026-12-02 the gauge reads 45 in an F1 window and 15 outside
          # (tv ADR-0044, Spot checks); the threshold takes the gauge's 30m
          # max so the 30m rate of a window that just ended does not fire.
          - alert: TvWatcherDownloadOverBudget
            expr: |
              sum(rate(tv_watcher_received_bytes_total[30m])) * 8 / 1e6
              > on() 1.2 * (max(max_over_time(tv_watcher_download_budget_mbps[30m])) or on() vector(45))
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "tv Watcher is downloading {{ $value | printf \"%.0f\" }} Mbit/s, over its budget"
              description: "The Watcher's reads (tv_watcher_received_bytes_total) have received more than 1.2 times its download budget (tv_watcher_download_budget_mbps, WATCHER_DOWNLOAD_BUDGET_MBPS in stacks/tv/typescript.tf) for 30 minutes. Compare with its own estimate, tv_watcher_download_mbps, and the watch counts, tv_watcher_watches by mode. An estimate well under the measured rate means the per-watch costing in the tv repo's server/roles/control/src/watcher/plan.ts misses some traffic; an estimate near the budget with the measured rate far above means a watch is reading more than one Feed's worth. The budget is in tv ADR-0044, Build decisions, Download budget."
          - alert: TvCloudflareProfileStale
            # Added 2026-11-09 with the Cloudflare cache profile (tv/cf_cache.py,
            # job cf_cache_profile, one Edge every 5 minutes; tv ADR
            # 2026-11-09-presses-record-a-start-timeline and the tv-streaming
            # dashboard). Without it the hit ratio panels quietly stop moving.
            expr: |
              (max(tv_cf_scrape_ok) < 1)
              or (time() - max(tv_cf_window_end_timestamp_seconds) > 1800)
              or absent(tv_cf_window_end_timestamp_seconds)
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "tv Cloudflare cache profile has not updated for 30 minutes"
              description: "The cf_cache_profile job on tv-control has failed its Cloudflare analytics query (tv_cf_scrape_ok 0) or its newest window is over 30 minutes old. Check tv-control's logs for cf_cache, and that Secret tv-cloudflare-analytics (stacks/tv/cloudflare-analytics.tf) still holds a token Cloudflare accepts. The free plan allows 300 analytics queries per 5 minutes."
          - alert: TvPreloadOverBudget
            # Added 2026-11-09 with Server preload (tv ADR
            # 2026-11-09-presses-open-from-a-server-preload): 40 Mbit/s of the
            # Sofia line for all preloads together.
            expr: |
              max(tv_preload_mbps) > on() 1.2 * (max(tv_preload_budget_mbps) or on() vector(40))
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "tv Server preload is downloading {{ $value | printf \"%.0f\" }} Mbit/s, over its budget"
              description: "tv_preload_mbps has stayed above 1.2 times tv_preload_budget_mbps for 30 minutes. The preloader (tv/server_preload/, job channel_preload) should admit Feeds only within the budget; compare tv_preload_admitted_mbps and tv_preload_feeds. A Feed whose real bitrate is far above its measured one is the usual cause."
          - alert: TvCloudflareWarmOverCap
            # Added 2026-11-09 with Cloudflare warming of preloaded segments (tv
            # ADR 2026-11-09-channel-starts-in-three-seconds): it spends the
            # house upload, about 150 Mbit/s, so it has a cap of its own.
            expr: |
              max(tv_preload_cf_warm_upload_mbps) > on() 1.2 * max(tv_preload_cf_warm_cap_mbps)
            for: 30m
            labels:
              severity: warning
            annotations:
              summary: "tv Cloudflare warming is uploading {{ $value | printf \"%.0f\" }} Mbit/s, over its cap"
              description: "tv_preload_cf_warm_upload_mbps has stayed above 1.2 times tv_preload_cf_warm_cap_mbps for 30 minutes. Warming sends each preloaded segment through the Cloudflare tunnel once; check tv_preload_cf_warms_total and tv_preload_feeds for a Feed being warmed more than once."
          - alert: TvTranscoderOnCpu
            # Added 2026-12-08 (tv plan 2026-12-08-finish-the-rewrite). The
            # Transcoder chooses its ladder encoder at start-up and exports it
            # as tv_transcode_encoder. x264 means ffmpeg saw no usable GPU, so
            # live ladders encode on the CPU and fall behind realtime. On
            # 2026-12-08 a Bun.file().exists() check on the NVIDIA device
            # nodes (fixed in tv 43c383c5, released at 29cc7536) sent every
            # ladder to the CPU with no alert. tv_capacity_gpu_utilisation is
            # not a proxy: an idle card reads 0 too. 5 minutes is past a
            # pod's start-up.
            expr: |
              max(tv_transcode_encoder{encoder="x264"}) > 0
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "tv Transcoder is encoding ladders on the CPU"
              description: "A tv-transcoder pod chose libx264 at start-up, so live ladders encode on the CPU and fall behind. Find the pod with `max by (pod) (tv_transcode_encoder{encoder=\"x264\"})`. Its log says why: `homelab logs query '{namespace=\"tv\"} |= \"no GPU visible\"' --since 1h`. Check that the pod sees /dev/nvidia0 and /dev/nvidiactl (`kubectl -n tv get pods -l role=transcoder`, then `kubectl -n tv exec <pod> -- ls -l /dev/nvidia*`), that it holds its GPU resource in stacks/tv/typescript.tf, and that `ffmpeg -hide_banner -encoders` there lists h264_nvenc. On 2026-12-08 the device check itself was wrong (Bun.file().exists() on a device node, fixed in tv 43c383c5). TRANSCODE_ENCODER=x264 set on purpose also fires this."
          - alert: TvRecorderDown
            # Added 2026-11-08 with the Recorder (tv docs/design/2026-11-08-recordings.md).
            # The Recorder archives every Channel a Recording asks for; while it is
            # down, every running Recording has a gap and Timeshift stops at the
            # moment it went. One replica that rolls with overlap, so a release
            # never takes it to zero ready pods; 5 minutes is past any roll.
            expr: |
              max(up{job="tv",role="recorder"}) < 1 or absent(up{job="tv",role="recorder"})
            for: 5m
            labels:
              severity: warning
            annotations:
              summary: "tv Recorder has been down for 5 minutes"
              description: "No tv-recorder pod has answered a scrape for 5 minutes, so Recordings are not being written. Check `kubectl -n tv get pods -l role=recorder` and its logs; the Deployment is tv-recorder in stacks/tv/typescript.tf. Recordings that ran through the outage show their gap in the Recordings list."
          - alert: TvRelayUpstreamFailing
            # Added 2026-09-11, when AnubisChallengeStoreErrors was narrowed to
            # 500 and stopped reporting these. /relay and /proxy fetch segments
            # from third-party origins, and tv answers 502 when one of
            # them refuses. A few of those a day is the normal state of a
            # grey-market source, so this alerts on a SUSTAINED rate rather than
            # on any single failure.
            #
            # Threshold from the 7-day distribution of this service's own 502
            # rate: p50 0, p99 0.033, max 0.833 req/s. 0.3 for 15m sits well
            # above the routine hiccup and below a full source outage, which
            # takes every segment request with it. Warning, not critical: the
            # site stays up on its other sources, and F1AllSourcesDry covers
            # the case where none are left.
            expr: |
              sum(rate(traefik_service_requests_total{service=~"tv-tv-80@kubernetes|tv-tv-video-.*@kubernetescrd",code=~"50[24]"}[5m])) > 0.3
              and on() (time() - process_start_time_seconds{job="prometheus"}) > 900
            for: 15m
            labels:
              severity: warning
            annotations:
              summary: "tv relay failing upstream ({{ $value | printf \"%.2f\" }} req/s of 502/504 for 15m)"
              description: "Segment fetches through /relay or /proxy are erroring at a sustained rate, so one of the stream sources is refusing requests rather than hiccupping. Confirm which with `homelab k8s logs tv --since 30m | grep 'Upstream segment returned'` — the warning names the upstream host. A single source failing is expected between sessions; all of them failing shows up as F1AllSourcesDry."
          # The replay library filling up. Added 2026-09-11 because a refusal
          # was not just unalerted, it had no signal at all: neither a metric
          # nor a log rule that survived its own dedupe, so the first anyone
          # would hear of a full library is a race session that never appears
          # on the site.
          #
          # DEPENDENCY, and the reason this rule may sit inert for a while:
          # tv_f1_library_used_bytes and tv_f1_library_cap_bytes DO NOT EXIST YET.
          # They are being added to tv's tv/metrics.py alongside
          # this change. Until that ships, both selectors match nothing, the
          # expression returns no series, and the rule is silent — verified
          # 2026-09-11 by evaluating it against live Prometheus, which parsed it
          # and returned an empty result. Prometheus does not reject a rule that
          # names a metric nobody exports, so this costs nothing while it waits.
          # If the gauges land under different names, THIS is the rule to fix.
          #
          # 0.70 AND NOT 0.85, which is the number a disk-fill alert would
          # normally use. The unit that matters here is a session, not a
          # percentage. Measured in-pod 2026-09-11, the library holds three
          # sessions at 56.91 GB, and each session is its mp4 plus its ladder:
          # 21.24 GB, 17.84 GB and 17.83 GB. Against the cap now set in
          # stacks/tv/main.tf (180 GiB = 193.3 GB) one largest-session is
          # 11% of the cap, so 0.85 leaves 16% — one and a half sessions, less
          # than half a weekend, and not enough warning to do anything about it.
          # 0.70 leaves 58 GB, which is two full sessions plus room to think.
          #
          # The `cap_bytes > 0` guard is load-bearing rather than tidy: a gauge
          # that reads 0 before the library has initialised would make the
          # division +Inf, and +Inf > 0.70 fires instantly on every pod start.
          #
          # severity=warning, not critical. A full library refuses NEW arrivals
          # and breaks nothing that is already there, so it needs someone to
          # look before the next session lands, not a page. 6h damps the
          # sawtooth a conversion writing and a ladder building produce.
          - alert: F1LibraryFilling
            expr: |
              (tv_f1_library_used_bytes{role="control"} / tv_f1_library_cap_bytes{role="control"}) > 0.70
              and tv_f1_library_cap_bytes{role="control"} > 0
            for: 6h
            labels:
              severity: warning
            annotations:
              summary: "tv replay library is {{ $value | humanizePercentage }} full — new sessions will be refused soon"
              description: "The converted-replay library is past 70% of REPLAY_LIBRARY_CAP_GB. Two things free space on their own: expiry deletes every session raced more than 14 days ago (hourly tv-control job replay_expire, REPLAY_LIBRARY_EXPIRE_AFTER_DAYS, tv ADR 2026-11-08), and eviction deletes sessions untouched for 7 days when an arrival needs room. So this firing means the sessions raced in the last two weeks alone are near the cap, or expiry has stopped (look for '[library] expired' in the tv-control log). One session measures 17.8-21.2 GB (its mp4 plus its four-rung ladder) and a race weekend is five of them, so 70% is roughly two sessions of warning. Three things to check, cheapest first: `homelab k8s exec tv-control -n tv -- du -sh /data/replays-mp4` for what is actually held; whether the shared /srv/nfs pool has room, since 41 namespaces share it and PVFillingUp covers the volume itself; and whether the duplication is worth reclaiming — the v0 rung is a stream copy of the mp4 it was built from, measured at a 1.029 byte ratio, so about 41% of the library is the same video stored twice."

extraScrapeConfigs: |
  # Alertmanager self-metrics. The bundled Alertmanager Service carries no
  # prometheus.io/scrape annotation, so kubernetes-service-endpoints never
  # discovered it — there was NO alertmanager_notifications_total / _alerts /
  # _notifications_failed_total series until this job (alert-noise-reduction
  # 2026-06-12), i.e. notification volume was unmeasurable. Static target = the
  # in-cluster Alertmanager service.
  - job_name: 'alertmanager'
    static_configs:
      - targets:
        - 'prometheus-alertmanager.monitoring.svc.cluster.local:9093'
  # Authentik walling-off guard. Probes each must-stay-public carve-out URL via
  # blackbox-exporter's `http_no_authentik_redirect` module (no_follow_redirects +
  # fail_if_header_matches on a Location -> Authentik). probe_success == 0 for a
  # target here means that URL now 302s to Authentik — a carve-out regressed.
  # Target list + "how to add a target" docs: authentik_walloff_probe.tf.
  # Alert: AuthentikWallingOffPublicPath (alerting_rules.yml, lane=security).
  - job_name: 'blackbox-authentik-walloff'
    scrape_interval: 1m
    scrape_timeout: 30s
    metrics_path: /probe
    params:
      module: [http_no_authentik_redirect]
    static_configs:
%{ for svc, url in authentik_walloff_targets ~}
      - targets: ["${url}"]
        labels:
          service: "${svc}"
%{ endfor ~}
      # Method-keyed carve-outs: same job, probed with OPTIONS. A target's
      # __param_module label overrides the job-level `module` param.
%{ for svc, url in authentik_walloff_options_targets ~}
      - targets: ["${url}"]
        labels:
          service: "${svc}"
          __param_module: "http_no_authentik_redirect_options"
%{ endfor ~}
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 'blackbox-exporter.monitoring.svc.cluster.local:9115'
  # pages.viktorbarzin.me login-free paths (/assets/, /c/, /p/; ADR-0042).
  # Each target names its own blackbox module (__param_module); targets and
  # modules are in authentik_walloff_probe.tf. Alert: PagesPublicPathDown.
  - job_name: 'blackbox-pages-public'
    scrape_interval: 2m
    scrape_timeout: 30s
    metrics_path: /probe
    static_configs:
%{ for svc, t in pages_public_targets ~}
      - targets: ["${t.url}"]
        labels:
          service: "${svc}"
          __param_module: "${t.module}"
%{ endfor ~}
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 'blackbox-exporter.monitoring.svc.cluster.local:9115'
  # --- Backup MX (mx2, Oracle Always-Free relay; ADR-0019) ------------------
  # Two jobs: (1) a blackbox TCP-connect probe of the reserved public IP:25 from
  # inside the cluster (out over the internet) -> BackupMxDown; (2) a direct
  # scrape of the VM's node_exporter (9100), which also serves the postfix
  # queue-depth textfile metric (postfix_queue_size). 9100 is allowlisted to the
  # homelab WAN /32 in the OCI security list, so this scrape (egressing as
  # 176.12.22.76) is the only thing that can reach it. Alerts: BackupMxDown /
  # BackupMxQueueStuck (alerting_rules.yml, group "Backup MX").
  # --- VPN transports (infra#49) ---------------------------------------------
  # Until 2026-09-02 the ONLY probe covering vpn-portal was /sub/uptime-probe,
  # which proves the portal serves configs and says nothing about whether the
  # transports in those configs still answer. A dead transport was silent: the
  # page kept listing it and the subscription kept handing it out, so it would
  # be discovered by a client failing abroad.
  #
  # These probe ORIGINS, not the published endpoints, deliberately. xray-ws and
  # xray-grpc are Cloudflare-proxied on :443, so a TCP connect to the public
  # name proves Cloudflare is up and nothing about xray. Internally those names
  # resolve to the Traefik LB via split-horizon DNS, and the backing Services
  # are reachable directly — so the probe tests the thing that can actually
  # break. The two OCI targets have no such indirection and are probed over the
  # WAN, the same way backup-mx-smtp is.
  #
  # Endpoint map (secret/vpn-portal -> config.estate):
  #   reality      176.12.22.76:8080          -> xray-reality LB :7443
  #   ws           xray-ws.viktorbarzin.me    -> xray svc :8443 (port "websocket")
  #   xhttp        xray-grpc.viktorbarzin.me  -> xray svc :9443 (port "grpc")
  #   shadowsocks  176.12.22.76:8388          -> shadowsocks LB :8388
  #   reality_oci  92.5.132.215:8443          -> probed as published
  #   ss_oci       92.5.132.215:8388          -> probed as published
  #
  # Alert: VpnTransportDown (alerting_rules.yml).
  - job_name: 'vpn-transports'
    scrape_interval: 2m
    scrape_timeout: 15s
    metrics_path: /probe
    params:
      module: [tcp_connect]
    static_configs:
      - targets: ["xray-reality.xray.svc.cluster.local:7443"]
        labels:
          service: 'vpn-transport'
          transport: 'reality'
          pop: 'home'
      - targets: ["xray.xray.svc.cluster.local:8443"]
        labels:
          service: 'vpn-transport'
          transport: 'ws'
          pop: 'cloudflare'
      - targets: ["xray.xray.svc.cluster.local:9443"]
        labels:
          service: 'vpn-transport'
          transport: 'xhttp'
          pop: 'cloudflare'
      - targets: ["shadowsocks.shadowsocks.svc.cluster.local:8388"]
        labels:
          service: 'vpn-transport'
          transport: 'shadowsocks'
          pop: 'home'
      - targets: ["92.5.132.215:8443"]
        labels:
          service: 'vpn-transport'
          transport: 'reality_oci'
          pop: 'oci'
      - targets: ["92.5.132.215:8388"]
        labels:
          service: 'vpn-transport'
          transport: 'ss_oci'
          pop: 'oci'
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 'blackbox-exporter.monitoring.svc.cluster.local:9115'
  - job_name: 'backup-mx-smtp'
    scrape_interval: 2m
    scrape_timeout: 15s
    metrics_path: /probe
    params:
      module: [tcp_connect]
    static_configs:
      - targets: ["92.5.132.215:25"]
        labels:
          service: 'backup-mx'
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 'blackbox-exporter.monitoring.svc.cluster.local:9115'
  - job_name: 'backup-mx-node'
    scrape_interval: 2m
    scrape_timeout: 15s
    static_configs:
      - targets: ["92.5.132.215:9100"]
        labels:
          node: 'mx2'
    metrics_path: '/metrics'
    relabel_configs:
      - source_labels: [__address__]
        target_label: instance
        replacement: 'mx2'
  # --- Status / failover page (mx2 second tenant; ADR-0020) ------------------
  # HTTPS blackbox probe (http_2xx module, authentik_walloff_probe.tf) of the
  # public status/failover page served by nginx + gatus on mx2 (grey-cloud A
  # record — no Cloudflare proxy). Probed from inside the cluster, the path
  # traverses cluster egress -> internet -> mx2, which is the fidelity we want:
  # it fails if EITHER our egress or mx2's web tenant breaks. backup-mx-smtp
  # (TCP:25, same VM) disambiguates — both down = whole VM (or our egress);
  # only this one = nginx/gatus. Alert: StatusPageDown (alerting_rules.yml,
  # group "Status Page").
  - job_name: 'status-page-https'
    scrape_interval: 2m
    scrape_timeout: 15s
    metrics_path: /probe
    params:
      module: [http_2xx]
    static_configs:
      - targets: ["https://status.viktorbarzin.me"]
        labels:
          service: 'status-page'
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 'blackbox-exporter.monitoring.svc.cluster.local:9115'
  # --- Tatkova Gradina shop (stacks/tatkovagradina) ---------------------------
  # HTTPS blackbox probes (http_2xx: 2xx after redirects, valid TLS) of the
  # shop's health check and its home page. /healthz answers without the
  # database, so it says the pod is up; the home page renders products from
  # the database, so it says shoppers can see the shop. In the cluster the
  # host resolves to Traefik (split-horizon), so this skips Cloudflare and the
  # tunnel, and an outage of the whole homelab (power, internet) takes this
  # Prometheus down with it and sends nothing.
  # Alert: TatkovaGradinaShopDown (group "Tatkova Gradina shop"), which
  # emails the shop's mailbox. At launch, change the host to
  # tatkovagradina.com.
  - job_name: 'tatkovagradina-shop'
    scrape_interval: 1m
    scrape_timeout: 15s
    metrics_path: /probe
    params:
      module: [http_2xx]
    static_configs:
      - targets: ["https://tatkovagradina.viktorbarzin.me/healthz"]
        labels:
          service: 'tatkovagradina'
          page: 'healthz'
      - targets: ["https://tatkovagradina.viktorbarzin.me/"]
        labels:
          service: 'tatkovagradina'
          page: 'home'
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 'blackbox-exporter.monitoring.svc.cluster.local:9115'
  # --- Traefik post-quantum key exchange (post-quantum plan, step 1) ---------
  # HTTPS blackbox probe (http_2xx module) of a host that Traefik serves
  # directly, not through Cloudflare. In the cluster, headscale.viktorbarzin.me
  # resolves to the Traefik LB IP 10.0.20.203. blackbox v0.30.0 exports the
  # negotiated TLS group as probe_tls_key_exchange_info{key_exchange=...};
  # Go's default client offers X25519MLKEM768 first on TLS 1.3. Alert:
  # TraefikPQKeyExchangeMissing (alerting_rules.yml, group "Traefik Ingress").
  - job_name: 'traefik-pq-tls'
    scrape_interval: 5m
    scrape_timeout: 15s
    metrics_path: /probe
    params:
      module: [http_2xx]
    static_configs:
      - targets: ["https://headscale.viktorbarzin.me/health"]
        labels:
          service: 'traefik'
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 'blackbox-exporter.monitoring.svc.cluster.local:9115'
  # The `mailserver-dovecot` scrape job was retired in code-1ik together
  # with the Dovecot exporter. docker-mailserver 15.0.0's Dovecot 2.3
  # doesn't emit the old_stats protocol the exporter expected, so the
  # scrape only ever returned `dovecot_up{scope="user"} 0`. Re-add here
  # if a working exporter is introduced.
  # OPNsense edge firewall (ADR-0038), node_exporter plugin, on the address
  # it took over from pfSense. ScrapeTargetDown covers it.
  - job_name: 'opnsense-node'
    static_configs:
      - targets: ["10.0.20.1:9100"]
        labels:
          node: 'opnsense'
    metrics_path: '/metrics'
    relabel_configs:
      - source_labels: [__address__]
        target_label: instance
        replacement: 'opnsense'
  - job_name: 'proxmox-host'
    static_configs:
      - targets:
        - "192.168.1.127:9100"
        labels:
          node: 'pve-node-r730'
    metrics_path: '/metrics'
    relabel_configs:
      - source_labels: [__address__]
        target_label: instance
        replacement: 'pve-node-r730' # Giving it a friendly name
  # devvm: the shared workstation VM hosting per-user t3-serve + Claude agents.
  # Its node_exporter ran unscraped until 2026-06-10 — the t3 disconnect
  # root-cause work had NO memory/IO-pressure history for the very box whose
  # stalls fire every t3 client's watchdog. Pressure/swap/load here is the
  # primary correlate for t3probe drop events.
  #
  # Pinned to 30s rather than inheriting the 2m global (2026-09-13). PSI is a
  # cumulative counter, so a short freeze is not lost at 2m, but it is averaged
  # down: 60 seconds of total stall reads 0.20 over the 10m rate window
  # DevvmIOStalled used, which is below the p90 of 0.30 and so cannot be
  # separated from an ordinary busy patch. At 30s the rate window can drop to
  # 2m, where the same 60 seconds reads 0.50 and is distinguishable. Cost
  # measured before the change: 3460 series move from 29 to 115 samples/s,
  # about +10% on Prometheus's 890/s, against a TSDB at 38.8 GB of its 180 GB
  # retention cap. Five other jobs in this file already run at 30s.
  - job_name: 'devvm'
    scrape_interval: 30s
    static_configs:
      - targets:
        - "10.0.10.10:9100"
        labels:
          node: 'devvm'
    metrics_path: '/metrics'
    relabel_configs:
      - source_labels: [__address__]
        target_label: instance
        replacement: 'devvm' # Giving it a friendly name
    # node_systemd_unit_state is one series per unit and state (1,470 at 30s)
    # and nothing reads it; dropped 2026-12-10 to cut TSDB writes.
    metric_relabel_configs:
      - action: drop
        source_labels: [__name__]
        regex: 'node_systemd_unit_state'
  # Terminal Lobby's own service metrics (tmux-api), added 2026-09-12.
  #
  # A SEPARATE JOB rather than a second target on 'devvm' above, because that
  # job relabels every target's instance to the literal 'devvm'. Two targets
  # sharing a job and an instance label produce duplicate `up` series and you
  # cannot tell which one is down, which is the single thing this is for.
  #
  # It exists because on 2026-09-12 the box stalled for about three hours and
  # nothing could answer "is the lobby up": t3-serve, tmux-api and ttyd exposed
  # nothing and node_exporter was the only target on the host. ADR-0006 in the
  # terminal-lobby repo had already named this gap, choosing Loki for usage
  # events while recording that "long-term trends would need counters in
  # Prometheus (26 weeks)".
  #
  # :7684 is reachable because the service binds 0.0.0.0 in production
  # (TL_BIND in /etc/terminal-lobby.local.conf). The API routes there are gated
  # by TL_PROXY_SECRET; /metrics is not, and carries counts, latencies and
  # per-OS-user session counts, never session names or content.
  - job_name: 'terminal-lobby'
    static_configs:
      - targets:
        - "10.0.10.10:7684"
        labels:
          node: 'devvm'
          service: 'tmux-api'
    metrics_path: '/metrics'
    relabel_configs:
      - source_labels: [__address__]
        target_label: instance
        replacement: 'tmux-api'
  # agent-api's /metrics (terminal-lobby ADR-0046): T3 pass-through call
  # counts by OS user, tool and result, tl_t3_calls_total and
  # tl_t3_last_success_timestamp_seconds. Its own job for the same reason as
  # terminal-lobby above. agent-api binds 10.0.10.10:8710; the devvm's
  # nftables admits 8710 from the Traefik nodes (Prometheus runs on one of
  # them), and the ClusterNetworkPolicy devvm-lobby-ports-monitoring in
  # stacks/terminal lets the monitoring namespace reach 7684 and 8710. That
  # policy is L4, so it cannot narrow 8710 to /metrics: /metrics needs no
  # credential and holds only counts, and every other agent-api route needs a
  # bearer token. The public host routes /v1/*, /mcp and /openapi.json only.
  - job_name: 'agent-api'
    static_configs:
      - targets:
        - "10.0.10.10:8710"
        labels:
          node: 'devvm'
          service: 'agent-api'
    metrics_path: '/metrics'
    relabel_configs:
      - source_labels: [__address__]
        target_label: instance
        replacement: 'agent-api'

  # registry-cache VM (10.0.20.10): the five pull-through caches behind nginx.
  # Its node_exporter answers 200 and was scraped by nothing until 2026-09-03,
  # which is the larger half of why /opt/registry sat at 100% full for 45 days
  # without an alert. The `registry` job below reaches :5001 for the registry
  # app's own metrics, and those carry no filesystem series at all.
  #
  # No new alert is needed for the disk: the LowDiskSpace rule is
  # `node_filesystem_avail_bytes{fstype!~"tmpfs|fuse.*"} / node_filesystem_size_bytes
  # * 100 < 5` with no job selector, so it starts covering this host the moment
  # the series exist. The reason a full disk went unnoticed was a missing target,
  # not a missing rule.
  #
  # What ENOSPC looks like here, so nobody re-learns it: /v2/ and /healthz are
  # both storage-free and answer 200 while content requests 500, so an HTTP
  # probe reads healthy through the whole failure. Watch the bytes.
  - job_name: 'registry-cache-host'
    static_configs:
      - targets:
        - "10.0.20.10:9100"
        labels:
          node: 'registry-cache'
    metrics_path: '/metrics'
    relabel_configs:
      - source_labels: [__address__]
        target_label: instance
        replacement: 'registry-cache' # Giving it a friendly name
  # t3-probe: differential t3 path-health prober (stacks/t3code). Legs:
  # cloudflare (full public path), internal (Traefik only), t3serve (the
  # serve process). See docs/runbooks/t3-drop-attribution.md.
  # VM 300, the shared Windows machine (ADR-0056). windows_exporter 0.32.2 is
  # installed and configured by playbooks/vm300.yml; its firewall rule admits
  # the cluster nodes (10.0.20.0/24) only. The process and service collectors
  # carry include lists, so the target serves about 760 series. Alerts: group
  # "VM 300" above.
  - job_name: 'vm300'
    static_configs:
      - targets: ["192.168.1.230:9182"]
    relabel_configs:
      - source_labels: [__address__]
        target_label: instance
        replacement: 'vm300'
  # TCP checks of what other machines use on VM 300: the two Viber relays
  # (docs/architecture/viber.md) and the two Windows T3 servers
  # (docs/architecture/t3-windows.md).
  - job_name: 'vm300-endpoints'
    scrape_interval: 2m
    scrape_timeout: 15s
    metrics_path: /probe
    params:
      module: [tcp_connect]
    static_configs:
      - targets: ["192.168.1.230:8765"]
        labels:
          service: 'viber-relay-wizard'
      - targets: ["192.168.1.230:8766"]
        labels:
          service: 'viber-relay-emo'
      - targets: ["192.168.1.230:3773"]
        labels:
          service: 't3-windows-wizard'
      - targets: ["192.168.1.230:3774"]
        labels:
          service: 't3-windows-emo'
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 'blackbox-exporter.monitoring.svc.cluster.local:9115'
  - job_name: 't3-probe'
    static_configs:
      - targets:
        - "t3-probe.t3code.svc.cluster.local:9108"
    metrics_path: '/metrics'
  # --- pfSense egress / WAN probes (added 2026-06-28 after the 2026-06-27
  # WAN/egress black-hole incident). All three probe via blackbox-exporter from
  # INSIDE the cluster (pod 10.10.x -> node -> pfSense NAT), so they exercise the
  # exact egress path that failed. Alerts: WANGatewayUnreachable /
  # InternetEgressDown / ExternalDNSResolutionDown (alerting_rules.yml, group
  # "Egress / pfSense"). Module defs (icmp_egress, dns_external) + NET_RAW:
  # authentik_walloff_probe.tf.
  - job_name: 'wan-gateway-icmp'
    scrape_interval: 30s
    scrape_timeout: 10s
    metrics_path: /probe
    params:
      module: [icmp_egress]
    static_configs:
      - targets: ["192.168.1.1"]
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 'blackbox-exporter.monitoring.svc.cluster.local:9115'
  - job_name: 'internet-egress-icmp'
    scrape_interval: 30s
    scrape_timeout: 10s
    metrics_path: /probe
    params:
      module: [icmp_egress]
    static_configs:
      - targets: ["9.9.9.9", "1.1.1.1"]
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 'blackbox-exporter.monitoring.svc.cluster.local:9115'
  # Split-horizon apex canary. Asks Technitium (the internal authority) for
  # viktorbarzin.me A and fails unless the answer is the live Traefik LB IP.
  # Replaced the viktorbarzin-apex-probe CronJob on 2026-08-16 — that ran every
  # 5 minutes and pip-installed dnspython+requests each time, ~288 pods and
  # 4.8 GB of writes a day for one DNS question. Feeds ViktorBarzinApexDrift.
  - job_name: 'apex-dns'
    scrape_interval: 60s
    scrape_timeout: 10s
    metrics_path: /probe
    params:
      module: [dns_apex]
    static_configs:
      - targets: ["10.0.20.201"] # Technitium primary
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 'blackbox-exporter.monitoring.svc.cluster.local:9115'
  # SOA serial of each Technitium instance per zone (2026-11-14), for
  # TechnitiumReplicaSerialBehind. The primary through technitium-primary, each
  # replica through its own DNS ClusterIP (stacks/technitium ha.tf). Labels:
  # zone, and role = primary | secondary | tertiary taken from the target.
  - job_name: 'technitium-soa'
    scrape_interval: 60s
    scrape_timeout: 10s
    metrics_path: /probe
    static_configs:
      - targets:
          - technitium-primary.technitium.svc.cluster.local
          - technitium-secondary-dns.technitium.svc.cluster.local
          - technitium-tertiary-dns.technitium.svc.cluster.local
        labels:
          zone: viktorbarzin.me
          __param_module: dns_soa_viktorbarzin_me
      - targets:
          - technitium-primary.technitium.svc.cluster.local
          - technitium-secondary-dns.technitium.svc.cluster.local
          - technitium-tertiary-dns.technitium.svc.cluster.local
        labels:
          zone: viktorbarzin.lan
          __param_module: dns_soa_viktorbarzin_lan
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - source_labels: [__param_target]
        regex: 'technitium-(primary|secondary|tertiary)[.-].*'
        target_label: role
      - target_label: __address__
        replacement: 'blackbox-exporter.monitoring.svc.cluster.local:9115'
  - job_name: 'internet-egress-dns'
    scrape_interval: 60s
    scrape_timeout: 10s
    metrics_path: /probe
    params:
      module: [dns_external]
    static_configs:
      - targets: ["9.9.9.9", "1.1.1.1"]
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 'blackbox-exporter.monitoring.svc.cluster.local:9115'
  # rpi-sofia: external Raspberry Pi 3 at the Sofia home site (Frigate camera
  # DNAT passthrough + solar inverter path + HA MQTT sensors). node_exporter
  # installed via apt; the rpi_* metrics come from a vcgencmd textfile collector
  # (undervoltage/throttle/SoC temp). Scraped by hostname (-> 192.168.1.10 wired).
  - job_name: 'rpi-sofia'
    static_configs:
      - targets:
        - "rpi-sofia.viktorbarzin.lan.:9100"
        labels:
          node: 'rpi-sofia'
    metrics_path: '/metrics'
    relabel_configs:
      - source_labels: [__address__]
        target_label: instance
        replacement: 'rpi-sofia' # Giving it a friendly name
  # London Flint 2 router (2026-09-27): prometheus-node-exporter-lua installed
  # from the GL plug-ins feed, scraped over the site-to-site tunnel. Collectors:
  # node basics, netstat, openwrt, wifi_stations (per-client signal/rates).
  # Settings reference: docs/architecture/london-site.md.
  - job_name: 'flint-london'
    static_configs:
      - targets: ["10.3.2.6:9100"]
        labels:
          node: 'flint-london'
    metrics_path: '/metrics'
    relabel_configs:
      - source_labels: [__address__]
        target_label: instance
        replacement: 'flint-london'
  # Sofia Flint 4 router (main router since 2026-12-15): the same
  # prometheus-node-exporter-lua from the GL plug-ins feed, with the netstat,
  # openwrt and thermal collectors. Scraped on the home LAN through OPNsense.
  # The feed's wifi_stations package is left out: it lists interfaces from
  # netifd, and GL runs the MediaTek Wi-Fi outside netifd. A GL firmware
  # upgrade removes opkg packages; ScrapeTargetDown then fires for this job.
  # Wi-Fi clients come from scripts/sofia-flint/wifi_stations.lua. 30 s
  # because ha-sofia shows these as live sensors (rest_resources/flint_sofia.yaml,
  # 2-minute rates); a scrape takes about 20 ms on the router.
  - job_name: 'flint-sofia'
    scrape_interval: 30s
    static_configs:
      - targets: ["192.168.1.1:9100"]
        labels:
          node: 'flint-sofia'
    metrics_path: '/metrics'
    relabel_configs:
      - source_labels: [__address__]
        target_label: instance
        replacement: 'flint-sofia'
  - job_name: 'london-flint-icmp'
    scrape_interval: 30s
    scrape_timeout: 10s
    metrics_path: /probe
    params:
      module: [icmp_egress]
    static_configs:
      - targets: ["10.3.2.6"]
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 'blackbox-exporter.monitoring.svc.cluster.local:9115'
  # Mladost 3 site router (OpenWrt, prometheus-node-exporter-lua bound to its
  # LAN address), reached over the site-to-site tunnel.
  - job_name: 'mladost3-router'
    static_configs:
      - targets: ["192.168.3.1:9100"]
        labels:
          node: 'mladost3-openwrt'
    metrics_path: '/metrics'
    relabel_configs:
      - source_labels: [__address__]
        target_label: instance
        replacement: 'mladost3-openwrt'
  - job_name: 'mladost3-icmp'
    scrape_interval: 30s
    scrape_timeout: 10s
    metrics_path: /probe
    params:
      module: [icmp_egress]
    static_configs:
      - targets: ["10.3.2.7"]
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 'blackbox-exporter.monitoring.svc.cluster.local:9115'
  - job_name: 'valchedrym-icmp'
    scrape_interval: 30s
    scrape_timeout: 10s
    metrics_path: /probe
    params:
      module: [icmp_egress]
    static_configs:
      - targets: ["10.3.2.5"]
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 'blackbox-exporter.monitoring.svc.cluster.local:9115'
  - job_name: 'istiod'
    kubernetes_sd_configs:
    - role: endpoints
      namespaces:
        names:
        - istio-system
    relabel_configs:
    - source_labels: [__meta_kubernetes_service_name, __meta_kubernetes_endpoint_port_name]
      action: keep
      regex: istiod;http-monitoring
  - job_name: 'envoy-stats'
    metrics_path: /stats/prometheus
    kubernetes_sd_configs:
    - role: pod
    relabel_configs:
    - source_labels: [__meta_kubernetes_pod_container_port_name]
      action: keep
      regex: '.*-envoy-prom'

  - job_name: 'cnpg'
    # Scrapes the CNPG built-in postgres exporter (port 9187, named "metrics")
    # on every cluster instance pod. Adds cnpg_cluster + cnpg_role labels so
    # alerts (PGConnectionsHigh/Critical) can group by cluster.
    kubernetes_sd_configs:
    - role: pod
      namespaces:
        names:
        - dbaas
    relabel_configs:
    - source_labels: [__meta_kubernetes_pod_label_cnpg_io_podRole, __meta_kubernetes_pod_container_port_name]
      action: keep
      regex: 'instance;metrics'
    - source_labels: [__meta_kubernetes_pod_label_cnpg_io_cluster]
      target_label: cnpg_cluster
    - source_labels: [__meta_kubernetes_pod_label_cnpg_io_instanceRole]
      target_label: cnpg_role
    - source_labels: [__meta_kubernetes_pod_name]
      target_label: pod

  # Dawarich's Sidekiq exporter (code-1q5, 2026-09-04). Dawarich 1.7.11 runs
  # yabeda, so the Sidekiq server process serves its own metrics from a WEBrick
  # thread on 9394 inside the dawarich-sidekiq container. That is the target
  # here, NOT the web container's /metrics on 3000: the web route is behind
  # Rails host authorization (config.hosts from APPLICATION_HOSTS), and a pod-SD
  # scrape sends `Host: <pod-ip>:3000`, which Rails answers 403. Prometheus has
  # no way to override the Host header, so 9394 it is. Measured on the live pod
  # 2026-09-04: :3000/metrics returned 403 with correct credentials and 200 with
  # `Host: dawarich.viktorbarzin.me`.
  #
  # Scraping 9394 also makes `up` mean what the alerts need it to mean. The web
  # container's aggregated endpoint fetches this one and, on failure, logs a
  # warning and serves its local metrics with a 200 (lib/dawarich/
  # aggregating_metrics.rb) — a dead Sidekiq exporter would look like missing
  # series, not a failed scrape. Here it is a failed scrape, which is what
  # DawarichSidekiqDown keys off.
  #
  # Both endpoints are wrapped in Dawarich::MetricsBasicAuth. There was no
  # basic_auth on any job in this file before; the credentials come from Vault
  # secret/dawarich through the haos-scrape-token ExternalSecret (secrets.tf),
  # the same pair the pod gets from its own ExternalSecret.
  - job_name: 'dawarich-sidekiq-metrics'
    basic_auth:
      username_file: /etc/secrets/haos/dawarich_metrics_username
      password_file: /etc/secrets/haos/dawarich_metrics_password
    kubernetes_sd_configs:
    - role: pod
      namespaces:
        names:
        - dawarich
    relabel_configs:
    - source_labels: [__meta_kubernetes_pod_label_app, __meta_kubernetes_pod_container_port_name]
      action: keep
      regex: 'dawarich;prometheus'
    - source_labels: [__meta_kubernetes_namespace]
      target_label: namespace
    - source_labels: [__meta_kubernetes_pod_name]
      target_label: pod

  # Applied 2026-09-02.
  - job_name: 'alloy'
    # Alloy ships every Loki-based alert in the cluster and had NO health
    # telemetry of its own until 2026-09-02: 93 metric families exposed on
    # :12345, none scraped, no prometheus.io annotations, no `up` series. That
    # is why an auto-upgrade to v1.19.2 could silently stop honouring the
    # `labels` argument on loki.source.journal, kill job="node-journal" and
    # job="node-runtime-journal", and blind NodeImageGCThresholdCrossed,
    # NodeImageCacheMassEviction and NodeEvictionManagerReclaiming for 100
    # minutes. A Loki dead-man switch eventually caught the missing data
    # downstream; alloy_component_controller_running_components would have said
    # so immediately, and alloy_build_info would have named the version that
    # did it.
    #
    # A dedicated job rather than pod annotations. Annotating routes to
    # kubernetes-pods, which keeps everything but a short drop list, so it would
    # store all 518 series per pod = 3,108 across the DaemonSet. Measured
    # against 98,535 head series that is +3.2% for mostly Go runtime detail, and
    # it would quietly undercut the cardinality budget the
    # kubernetes-service-endpoints allowlist exists to enforce. The keep below
    # holds it to a measured 21 series per pod (126 total): component health,
    # config-reload success, build version, RSS, loki.write delivery failures
    # and per-source line counters.
    #
    # loki_source_file_read_lines_total is deliberately EXCLUDED — it is
    # per-file, and with a log file per container that is the one genuinely
    # expensive series here. files_active_total covers the same question.
    kubernetes_sd_configs:
      - role: pod
        namespaces:
          names:
            - monitoring
    relabel_configs:
    - action: keep
      regex: alloy
      source_labels: [__meta_kubernetes_pod_label_app_kubernetes_io_name]
    - source_labels: [__meta_kubernetes_pod_ip]
      target_label: __address__
      replacement: '$1:12345'
    - source_labels: [__meta_kubernetes_pod_name]
      target_label: pod
    - source_labels: [__meta_kubernetes_pod_node_name]
      target_label: node
    metric_relabel_configs:
    - action: keep
      source_labels: [__name__]
      regex: 'alloy_build_info|alloy_component_controller_running_components|alloy_config_last_load_successful|alloy_config_load_failures_total|alloy_resources_process_resident_memory_bytes|loki_write_dropped_entries_total|loki_write_dropped_bytes_total|loki_write_batch_retries_total|loki_source_journal_target_lines_total|loki_source_file_files_active_total'
    metrics_path: '/metrics'

  - job_name: 'crowdsec'
    # Pod discovery, not the crowdsec-service ClusterIP (changed 2026-09-02).
    # LAPI runs 3 replicas and each pod counts only the bouncers that talked to
    # THAT pod, so a single target on the service VIP sampled a random replica
    # per scrape. Measured 2026-09-02: all three Traefik bouncers were pinned to
    # pod ...-6h69x (the plugin holds a keep-alive connection, so it sticks to
    # one backend), which had cs_lapi_bouncer_requests_total for every
    # traefik@<ip>; the other two pods had no traefik series at all. Two scrapes
    # in three therefore saw nothing from the L7 bouncer and
    # CrowdSecL7BouncerNotPolling fired, then resolved on the next scrape that
    # happened to land on 6h69x — 3 fired / 3 resolved in 24h while cscli showed
    # every bouncer pulling on schedule. The firewall bouncers hid the problem
    # because they long-poll /v1/decisions/stream and so appear on all three.
    # Scraping each pod gives every counter its own monotonic series, which is
    # what sum(rate(...)) needs. This supersedes the 2026-08-31 selector
    # widening documented on CrowdSecL7BouncerNotPolling; that fixed a different
    # cause (per-pod bouncer registration names) and left this one in place.
    kubernetes_sd_configs:
      - role: pod
        namespaces:
          names:
            - crowdsec
    relabel_configs:
    - action: keep
      regex: crowdsec;lapi
      source_labels: [__meta_kubernetes_pod_label_k8s_app, __meta_kubernetes_pod_label_type]
    - source_labels: [__meta_kubernetes_pod_ip]
      target_label: __address__
      replacement: '$1:6060'
    - source_labels: [__meta_kubernetes_pod_name]
      target_label: pod
    metrics_path: '/metrics'

  - job_name: 'crowdsec-agent'
    # The AGENTS, added 2026-09-10. The `crowdsec` job above keeps only
    # type=lapi pods, so until now nothing scraped the five DaemonSet agents
    # and `up{namespace="crowdsec"}` returned no series at all. Everything the
    # LAPI exposes is about decisions AFTER the fact; the agent is where
    # detection actually happens, and all 319 of its cs_* series were invisible.
    #
    # What this makes visible, and why it is worth a job:
    #   cs_buckets                      live leaky buckets, per scenario
    #   cs_bucket_overflowed_total      detections, per scenario
    #   cs_bucket_instantiation_total   bucket churn
    #   cs_parser_hits_total            whether a parser or whitelist runs
    #   cs_node_hits_ok_total / _ko_    per-node parse success
    #
    # Concretely: the 2026-09-09 node3 OOM was caused by 5.29k live
    # forgejo-crawl-slow buckets on one agent, and diagnosing it meant running
    # `cscli metrics show scenarios` inside each of five pods by hand, because
    # cs_buckets was not in Prometheus. It is a graph now.
    #
    # SEPARATE JOB NAME on purpose. Three existing alerts key on
    # `up{job="crowdsec"}` (CrowdSecDown uses max(up{job="crowdsec"}) == 0,
    # CrowdSecL7BouncerNotPolling uses == 1), and folding five more targets into
    # that job would quietly change what those expressions mean. The metric
    # names do not collide either way: cs_lapi_* and cs_alerts are LAPI-only,
    # cs_bucket_* and cs_parser_* are agent-only.
    kubernetes_sd_configs:
      - role: pod
        namespaces:
          names:
            - crowdsec
    relabel_configs:
    # agent-journals: the single crowdsec-journals Deployment that reads the
    # server sshd journals from Loki (network IDS phase 4).
    - action: keep
      regex: crowdsec;agent(-journals)?
      source_labels: [__meta_kubernetes_pod_label_k8s_app, __meta_kubernetes_pod_label_type]
    - source_labels: [__meta_kubernetes_pod_ip]
      target_label: __address__
      replacement: '$1:6060'
    - source_labels: [__meta_kubernetes_pod_name]
      target_label: pod
    # The node label is the point for the agent: bucket count and memory are a
    # per-node property, since whichever node runs the Traefik pod carrying the
    # crawl parses every http_* event for the whole cluster.
    - source_labels: [__meta_kubernetes_pod_node_name]
      target_label: node
    metrics_path: '/metrics'

  - job_name: 'crowdsec-appsec'
    # The AppSec pods behind the Traefik bouncer's AppSec check (ADR-0027),
    # added 2026-10-02. Own job name for the same reason as crowdsec-agent:
    # alerts key on up{job="crowdsec"}. CrowdSecAppsecDown reads up{} here, and
    # cs_appsec_* gives per-pod request and block counts.
    kubernetes_sd_configs:
      - role: pod
        namespaces:
          names:
            - crowdsec
    relabel_configs:
    - action: keep
      regex: crowdsec;appsec
      source_labels: [__meta_kubernetes_pod_label_k8s_app, __meta_kubernetes_pod_label_type]
    - source_labels: [__meta_kubernetes_pod_ip]
      target_label: __address__
      replacement: '$1:6060'
    - source_labels: [__meta_kubernetes_pod_name]
      target_label: pod
    - source_labels: [__meta_kubernetes_pod_node_name]
      target_label: node
    metrics_path: '/metrics'

  - job_name: 'snmp-idrac'
    # 30s (was 1m) so the HA dashboard iDRAC metrics (temps / fan RPM / power /
    # voltage, read by ha-sofia's prometheus-query.lan REST sensors) refresh
    # every 30s — matching the fan-control daemon's Pushgateway metrics. The
    # SNMP scrape takes ~3-4s; snmp-ups also runs at 30s. (2026-06-05)
    scrape_interval: 30s
    scrape_timeout: 15s
    params:
      module: [dell_idrac]
      auth: [public_v2]
    static_configs:
        - targets:
          - "idrac.viktorbarzin.lan.:161"
    metrics_path: '/snmp'
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 'snmp-exporter.monitoring.svc.cluster.local:9116'
    metric_relabel_configs:
      - source_labels: [ __name__ ]
        target_label: '__name__'
        action: replace
        regex: '(.*)'
        replacement: 'r730_idrac_$${1}'
  - job_name: 'redfish-idrac'
    # Slow remnant since 2026-06-05: SNMP (snmp-idrac, 1m) is the fast primary
    # source. This Redfish job only feeds the few panels SNMP can't serve (LED,
    # NIC Mbps, SSD life %, machine/BIOS/DIMM/NIC inventory) and keeps the
    # exporter warm for HA Sofia's direct sensor.r730_fan_speed read. 10m is
    # plenty for slow-changing inventory/health.
    scrape_interval: 10m
    scrape_timeout: 45s
    metrics_path: /metrics
    static_configs:
      - targets:
        - 192.168.1.4
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: idrac-redfish-exporter.monitoring.svc.cluster.local:9090  
    metric_relabel_configs:
      - source_labels: [ __name__ ]
        target_label: '__name__'
        action: replace
        regex: '(.*)'
        replacement: 'r730_idrac_$${1}'
  - job_name: 'snmp-ups'
    # Keep UPS fast: 30s overrides the 2m global so PowerOutage / LowUPSBattery
    # detect within ~30s instead of 2m.
    scrape_interval: 30s
    params:
      module: [huawei]
    static_configs:
        - targets:
          - "ups.viktorbarzin.lan.:161"
    metrics_path: '/snmp'
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 'snmp-exporter.monitoring.svc.cluster.local:9116'
    metric_relabel_configs:
      - source_labels: [ __name__ ]
        target_label: '__name__'
        action: replace
        regex: '(.*)'
        replacement: 'ups_$${1}'
  - job_name: 'registry'
    static_configs:
        - targets:
          #- "192.168.1.10:5001" # rpi
          #- "10.0.10.10:5001" # devvm
          - "10.0.20.10:5001" # registry-vm
    metrics_path: '/metrics'
    metric_relabel_configs:
      - source_labels: [ __name__ ]
        target_label: '__name__'
        action: replace
        regex: '(.*)'
        replacement: 'registry_$${1}' 
  - job_name: 'automatic-transfer-switch'
    # tuya-bridge (Flask) answers text/html; Prometheus 3.x refuses that
    # Content-Type unless a fallback protocol is named.
    fallback_scrape_protocol: PrometheusText0.0.4
    static_configs:
        - targets:
          - "tuya-bridge.tuya-bridge.svc.cluster.local:80"
    metrics_path: '/metrics/bfe98afa941d5a1e2def8s'
    http_headers:
      X-API-KEY:
        files: [/etc/secrets/haos/tuya_api_key]
    metric_relabel_configs:
      - source_labels: [ __name__ ]
        target_label: '__name__'
        action: replace
        regex: '(.*)'
        replacement: 'automatic_transfer_switch_$${1}'
  - job_name: 'fuse-garage'
    # tuya-bridge (Flask) answers text/html; Prometheus 3.x refuses that
    # Content-Type unless a fallback protocol is named.
    fallback_scrape_protocol: PrometheusText0.0.4
    static_configs:
        - targets:
          - "tuya-bridge.tuya-bridge.svc.cluster.local:80"
    metrics_path: '/metrics/bf62301ef04e38d881ugcu'
    http_headers:
      X-API-KEY:
        files: [/etc/secrets/haos/tuya_api_key]
    metric_relabel_configs:
      - source_labels: [ __name__ ]
        target_label: '__name__'
        action: replace
        regex: '(.*)'
        replacement: 'fuse_garage_$${1}'
  - job_name: 'fuse-main'
    # tuya-bridge (Flask) answers text/html; Prometheus 3.x refuses that
    # Content-Type unless a fallback protocol is named.
    fallback_scrape_protocol: PrometheusText0.0.4
    static_configs:
        - targets:
          - "tuya-bridge.tuya-bridge.svc.cluster.local:80"
    metrics_path: '/metrics/bf1a684e80ae942e4dji6b'
    http_headers:
      X-API-KEY:
        files: [/etc/secrets/haos/tuya_api_key]
    metric_relabel_configs:
      - source_labels: [ __name__ ]
        target_label: '__name__'
        action: replace
        regex: '(.*)'
        replacement: 'fuse_main_$${1}'
  - job_name: 'thermostat-hol'
    # tuya-bridge (Flask) answers text/html; Prometheus 3.x refuses that
    # Content-Type unless a fallback protocol is named.
    fallback_scrape_protocol: PrometheusText0.0.4
    static_configs:
        - targets:
          - "tuya-bridge.tuya-bridge.svc.cluster.local:80"
    metrics_path: '/metrics/bf7efce9519bd508df431s'
    http_headers:
      X-API-KEY:
        files: [/etc/secrets/haos/tuya_api_key]
    metric_relabel_configs:
      - source_labels: [ __name__ ]
        target_label: '__name__'
        action: replace
        regex: '(.*)'
        replacement: 'thermostat_hol_$${1}'
  - job_name: 'thermostat-master-bedroom'
    # tuya-bridge (Flask) answers text/html; Prometheus 3.x refuses that
    # Content-Type unless a fallback protocol is named.
    fallback_scrape_protocol: PrometheusText0.0.4
    static_configs:
        - targets:
          - "tuya-bridge.tuya-bridge.svc.cluster.local:80"
    metrics_path: '/metrics/bf70e80159641f61a5lzho'
    http_headers:
      X-API-KEY:
        files: [/etc/secrets/haos/tuya_api_key]
    metric_relabel_configs:
      - source_labels: [ __name__ ]
        target_label: '__name__'
        action: replace
        regex: '(.*)'
        replacement: 'thermostat_master_bedroom_$${1}'
  - job_name: 'thermostat-office'
    # tuya-bridge (Flask) answers text/html; Prometheus 3.x refuses that
    # Content-Type unless a fallback protocol is named.
    fallback_scrape_protocol: PrometheusText0.0.4
    static_configs:
        - targets:
          - "tuya-bridge.tuya-bridge.svc.cluster.local:80"
    metrics_path: '/metrics/bf9597a0064f0349d4b09x'
    http_headers:
      X-API-KEY:
        files: [/etc/secrets/haos/tuya_api_key]
    metric_relabel_configs:
      - source_labels: [ __name__ ]
        target_label: '__name__'
        action: replace
        regex: '(.*)'
        replacement: 'thermostat_office_$${1}'
  - job_name: 'thermostat-kids-room'
    # tuya-bridge (Flask) answers text/html; Prometheus 3.x refuses that
    # Content-Type unless a fallback protocol is named.
    fallback_scrape_protocol: PrometheusText0.0.4
    static_configs:
        - targets:
          - "tuya-bridge.tuya-bridge.svc.cluster.local:80"
    metrics_path: '/metrics/bfe64da91577117e0annt5'
    http_headers:
      X-API-KEY:
        files: [/etc/secrets/haos/tuya_api_key]
    metric_relabel_configs:
      - source_labels: [ __name__ ]
        target_label: '__name__'
        action: replace
        regex: '(.*)'
        replacement: 'thermostat_kids_room_$${1}'
  - job_name: 'haos'
    # 30s, not the global 2m: alerts on ha-sofia sensors (group "Sofia home
    # (Home Assistant)") replaced Home Assistant automations that fired within
    # seconds, so they need near-HA latency (Viktor, 2026-11-21). One scrape is
    # ~10.4k samples in ~0.25 s.
    scrape_interval: 30s
    static_configs:
        - targets:
          - "ha-sofia.viktorbarzin.lan.:8123"
    metrics_path: '/api/prometheus'
    # infra#80: read from a mounted Secret, never inlined here — this file is
    # rendered into a ConfigMap that oidc-power-user-readonly can read.
    bearer_token_file: /etc/secrets/haos/token
    # Per-entity families nothing reads, ~6.7k of the job's 10.6k series at
    # 30s; dropped 2026-12-10 to cut TSDB writes. The sensor and state
    # families the Sofia home alerts use are kept.
    metric_relabel_configs:
      - action: drop
        source_labels: [__name__]
        regex: 'haos_state_change_total|haos_state_change_created|haos_last_updated_time_seconds|haos_automation_triggered_count_created'
  # Garage, the S3 store for Cloud Buckets (stacks/garage). /metrics sits on
  # the admin port without a token; Garage's NetworkPolicy admits this
  # namespace there.
  - job_name: 'garage'
    static_configs:
        - targets:
          - "garage.garage.svc.cluster.local:3903"
    metrics_path: '/metrics'
  - job_name: 'nvidia'
    static_configs:
        - targets:
          - "nvidia-exporter.nvidia.svc.cluster.local"
    metrics_path: '/metrics'
    metric_relabel_configs:
      - source_labels: [ __name__ ]
        target_label: '__name__'
        action: replace
        regex: '(.*)'
        replacement: 'nvidia_tesla_t4_$${1}'
  - job_name: 'gpu-pod-memory'
    static_configs:
        - targets:
          - "gpu-pod-exporter.nvidia.svc.cluster.local"
    metrics_path: '/metrics'
  - job_name: 'traefik'
    kubernetes_sd_configs:
      - role: pod
        namespaces:
          names:
            - traefik
    relabel_configs:
      - source_labels: [__meta_kubernetes_pod_container_port_name]
        action: keep
        regex: metrics
      - source_labels: [__meta_kubernetes_pod_name]
        target_label: instance
    metric_relabel_configs:
      # Drop the high-cardinality duration HISTOGRAM (router/entrypoint
      # *_bucket, ~5k series/pod — the real cardinality driver, commit 06490b06)
      # plus the bulky bytes/tls/sum/count router series, but KEEP
      # traefik_router_requests_total: the only per-router counter carrying both
      # `router` and `code` labels, needed to see 4xx/5xx (incl. 429/503) on the
      # authentik routers. ~448 series/pod. (The earlier blanket `traefik_router_.*`
      # dropped it, so per-router error rates were un-queryable + un-alertable.)
      #
      # traefik_SERVICE_request_duration_seconds_bucket is deliberately KEPT
      # (2026-08-15): IngressTTFBHigh/Critical need it for a p95. They used to
      # average over 5m, and since most services here take only a few requests a
      # minute, one slow request decided the mean — 81 firings in the preceding
      # 7 days, none of them a service that was actually slow. Measured cost of
      # keeping just this histogram: 440 series/pod x 3 pods = ~1.3k series,
      # ~1.4% of the ~97k head series. The router/entrypoint buckets stay
      # dropped — those are the ~5k/pod ones and nothing alerts on them.
      - source_labels: [__name__]
        regex: 'traefik_(router|entrypoint)_request_duration_seconds_bucket|traefik_router_request(s_bytes_total|s_tls_total|_duration_seconds_(sum|count))|traefik_router_responses_bytes_total'
        action: drop
  - job_name: 'goflow2'
    static_configs:
        - targets:
          - "goflow2.monitoring.svc.cluster.local:8080"
    metrics_path: '/metrics'
    metric_relabel_configs:
      - source_labels: [__name__]
        regex: 'goflow2_flow_process_nf_templates_total'
        action: drop

  # tv: how many verified streams the site is actually serving, per
  # upstream source. Added 2026-09-06 after the site served ZERO streams from
  # 2026-08-26 10:36 to 2026-09-05, about ten days, with nothing to notice it —
  # the app exposed no metrics at all until now. Alerts: the "F1 Stream
  # Sources" group in alerting_rules.yml. Incident and timing analysis:
  # tv/docs/archive/playback-guard.md.
  #
  # Every tv pod, found by pod discovery, NOT the `tv` Service. Changed
  # for ADR-0029 in the tv repo, which splits the app into three Roles
  # from one image: Edges (2+, the `tv` Service), one Transcoder and one Worker.
  # A Service target reaches one Edge per scrape, so the Worker's extraction
  # gauges would never be read and the playback counters would come from
  # whichever Edge the connection landed on. Pod discovery reads each pod's
  # :8000 directly, inside the cluster, so Anubis (which fronts only the
  # Ingress) never sees this scrape and /metrics stays off the public host.
  #
  # Labels: `role` from the pod's `role` label (gateway, relay, control,
  # transcoder, recorder), and `pod` and `instance` from the pod name.
  # `app=tv-ts` matches the TypeScript Roles (stacks/tv/typescript.tf) only:
  # the data-copy Job and the TV publish pod carry other `app` values. The
  # alert rules read the extraction gauges with role="control".
  #
  # 1m rather than the extraction cadence: the gauges are cheap (a handful of
  # series per pod) and a fast scrape keeps `up` meaningful and the alert
  # clocks honest without adding data the extraction loop does not produce.
  #
  # History: namespace tv since the f1-stream -> tv rename (plan
  # 2026-11-01-tv-rebrand in the tv repo); app=tv (the Python server) and
  # app=tv-ts from the cut-over on 2026-12-07 until the Python server was
  # deleted on 2026-12-08.
  - job_name: 'tv'
    scrape_interval: 1m
    metrics_path: '/metrics'
    kubernetes_sd_configs:
      - role: pod
        namespaces:
          names: ['tv']
        selectors:
          - role: pod
            label: 'app=tv-ts'
    relabel_configs:
      - source_labels: [__meta_kubernetes_pod_container_port_number]
        regex: '8000'
        action: keep
      - source_labels: [__meta_kubernetes_pod_phase]
        regex: 'Running'
        action: keep
      - source_labels: [__meta_kubernetes_pod_label_role]
        target_label: role
      - source_labels: [__meta_kubernetes_pod_name]
        target_label: pod
      - source_labels: [__meta_kubernetes_pod_name]
        target_label: instance
