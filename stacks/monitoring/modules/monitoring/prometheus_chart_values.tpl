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
          - alertname =~ "NodeNotReady|NodeConditionBad|PodCrashLooping|ContainerOOMKilled|DeploymentReplicasMismatch|StatefulSetReplicasMismatch|DaemonSetMissingPods|ScrapeTargetDown|NodeLowFreeMemory|PostgreSQLDown|PostgreSQLInstanceNotReady|RedisDown|HeadscaleDown|HeadscaleReplicasMismatch|AuthentikDown|PoisonFountainDown|HackmdDown|PrivatebinDown|MailServerDown|EmailRoundtripFailing|EmailRoundtripStale|ViktorBarzinApexDrift|ViktorBarzinApexProbeDown|NodeExporterDown|DockerRegistryDown|HomeAssistantDown|HomeAssistantCriticalSensorsUnavailable|CloudflaredDown|TechnitiumDNSDown|iDRACRedfishMetricsMissing|iDRACSNMPMetricsMissing|HomeAssistantMetricsMissing|F1MetricsMissing"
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
      # CrowdSecAppsecBreakerOpen: draining the node that runs the CNPG primary
      # switches it over, LAPI loses Postgres for about a minute, AppSec's
      # API-key checks against LAPI time out and the bouncer's breaker opens
      # (2026-12-28, node2 drain: opens 21:18-21:20, LAPI "connection refused"
      # to the postgresql Service during the switchover).
      - source_matchers:
          - alertname = NodeMaintenanceInProgress
        target_matchers:
          - alertname =~ "NodeDown|NodeNotReady|NodeConditionBad|CalicoNodeNotReady|RecentNodeReboot|TraefikDown|AuthentikDown|AuthentikRootRouter5xxHigh|ForwardAuthFallbackActive|MailServerDown|DaemonSetMissingPods|DeploymentReplicasMismatch|StatefulSetReplicasMismatch|PodCrashLooping|ContainerOOMKilled|KernelOOMKiller|ScrapeTargetDown|HighMemoryUsage|HighSystemLoad|HighPowerUsage|ServerHighPowerUsage|KubeletRunningContainersDrop|GPUVRAMLow|MysqlStandaloneDown|PostgreSQLDown|PostgreSQLInstanceNotReady|RedisDown|CloudflaredDown|HeadscaleDown|HeadscaleReplicasMismatch|ClusterCannotTolerateNonGpuNodeLoss|PodStuckPending|PVCStuckPending|NodeExporterDown|NodeLowFreeMemory|WorkerPoolMemoryRequestsHigh|KubeletImagePullErrors|PodsStuckContainerCreating|TechnitiumDNSDown|EmailRoundtripFailing|TailscaleSubnetRouterDown|TailscaleLanUnreachableViaTailnet|CrowdSecAppsecBreakerOpen"
      # Low-priority single-replica data pipelines across a drain or rebuild.
      # Both ClickHouses (rybbit, claude-sessions; 1-2Gi requests, Recreate,
      # RWO PVC) are low priority, and Viktor accepted that low pods stop on
      # a node loss (ClusterCannotTolerateNonGpuNodeLoss comment). With the
      # workers at ~99% memory requests, the evicted pod cannot fit
      # elsewhere (and the namespace tier-quota still counts the terminating
      # pod), so it waits for the node to come back. Everything that waits
      # on those ClickHouses goes with them: event-pipeline, netsec-vector
      # (its init container waits for the claude-sessions ClickHouse), every
      # Netsec*Stale sink check, langfuse. Measured on the k8s-node5 rebuild
      # 2026-12-29: evicted 11:39, Pending until the uncordon at 11:57, ready
      # 12:02-12:08 (CSI registration, then a cold image pull); 12-28 node5
      # and 12-29 node2 rebuilds the same, 20-45 min each. The cordon alone
      # ends before they recover, so RecentNodeReboot (the 1 h after a
      # kubelet start) carries the mute past it. Delays only: an outage
      # still firing an hour after the node came back notifies then.
      # The reels worker (3-nice-to-have, 1 CPU / 1Gi request) is the same
      # case: on the k8s-node3 rebuild 2026-12-29 its pod sat Pending from
      # ~12:31 on "4 Insufficient memory" and fired ReelsWorkerDown on all
      # three lanes; over the 14 days before, its heartbeat passed 300 s
      # only during node rebuilds. A Flatcar rebuild deletes the Node, so
      # between the drain and the rejoin neither the cordon nor the kubelet
      # start exists; NodeRebuildInProgress (a node gone from the API that
      # kube-state-metrics reported within the hour) covers that gap.
      - source_matchers:
          - alertname =~ "NodeMaintenanceInProgress|NodeRebuildInProgress|RecentNodeReboot"
        target_matchers:
          - alertname =~ "ClickHouseDown|EventPipelineDown|ClaudeSessionsDBDown|LangfuseDown|NetsecVectorDown|NetsecSinkErrors|Netsec[A-Za-z]+Stale|ReelsWorkerDown"
      # Deployments, and the routes in front of them, that wait for a rebuilt
      # worker. The cordon rule above mutes DeploymentReplicasMismatch only
      # while a node is cordoned; a Flatcar rebuild deletes the Node, and
      # after the rejoin the returning nice-to-have pods (Pending on
      # "Insufficient memory", preemptionPolicy Never) do cold serial image
      # pulls for 30-40 min (k8s-node3 2026-12-29: rejoined ~12:47, tripit,
      # trading-bot-frontend, speedtest, insta2spotify still pulling at 13:10,
      # firing DeploymentReplicasMismatch and IngressRouteNoBackend). Over the
      # 14 days to 2026-12-29, 159 of 222 firing minutes of
      # DeploymentReplicasMismatch and 33 of 34 of IngressRouteNoBackend fell
      # inside NodeMaintenanceInProgress, NodeRebuildInProgress or
      # RecentNodeReboot. Cluster-wide (no `equal`), so an unrelated failure
      # in that hour is delayed, not lost: it notifies once the source ends.
      - source_matchers:
          - alertname =~ "NodeMaintenanceInProgress|NodeRebuildInProgress|RecentNodeReboot"
        target_matchers:
          - alertname =~ "DeploymentReplicasMismatch|IngressRouteNoBackend"
      # NFS down causes mass pod failures and NFS-dependent service outages
      - source_matchers:
          - alertname = NFSServerUnresponsive
        target_matchers:
          - alertname =~ "PodCrashLooping|ContainerOOMKilled|DeploymentReplicasMismatch|StatefulSetReplicasMismatch|DaemonSetMissingPods|ScrapeTargetDown|PostgreSQLDown|PostgreSQLInstanceNotReady|RedisDown|AuthentikDown|PoisonFountainDown|HackmdDown|PrivatebinDown|MailServerDown|EmailRoundtripFailing|EmailRoundtripStale|ViktorBarzinApexDrift|ViktorBarzinApexProbeDown|HomeAssistantDown|HomeAssistantCriticalSensorsUnavailable"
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
      # The Cloud reconciler not reaching Authentik is the same symptom.
      - source_matchers:
          - alertname = AuthentikDown
        target_matchers:
          - alertname =~ "AuthentikWallingOffPublicPath|CloudAuthentikUnavailable"
      # A stale Traefik replica returns 404 for a fraction of requests; the same
      # bug surfaces as TTFB / 4xx / 5xx / external-divergence symptoms downstream.
      # When TraefikReplicaConfigStale fires, the root cause is identified —
      # suppress the symptom alerts so only the actionable one pages.
      - source_matchers:
          - alertname = TraefikReplicaConfigStale
        target_matchers:
          - alertname =~ "HighServiceErrorRate|HighService4xxRate|HighServiceLatency|TraefikHighOpenConnections|IngressTTFBHigh|IngressTTFBCritical|TvIngressStalled|IngressErrorRate5xxHigh|ForwardAuthFallbackActive|AnubisChallengeStoreErrors"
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
          - alertname =~ "ExternalDNSResolutionDown|EgressOnlyDivergence|CloudflaredTunnelConnLoss|EmailRoundtripFailing|EmailRoundtripStale"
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
      memory: 64Mi
    limits:
      memory: 64Mi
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
    # The reloader also watches the alert rules mount (server.extraVolumes),
    # so a rule edit reloads Prometheus without a pod restart.
    extraVolumeDirs:
      - /etc/alert-rules
    extraVolumeMounts:
      - name: alert-rules
        mountPath: /etc/alert-rules
        readOnly: true
    resources:
      requests:
        memory: 128Mi
      limits:
        memory: 256Mi
    # Up to 10 min to start; liveness waits for it. Liveness killed the
    # reloader 29 s after creation on the 2026-12-26 cold start.
    startupProbe:
      enabled: true
      httpGet:
        path: /healthz
        port: metrics
        scheme: HTTP
      periodSeconds: 5
      failureThreshold: 120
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
  # NOTE: Memory limit must be >= 4Gi (6Gi since 2026-12-30, see below). The WAL tmpfs (2Gi, medium: Memory) shares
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
      # 4Gi -> 6Gi 2026-12-30 (ContainerMemoryThrashing): the limit must hold
      # anon (1.5Gi and rising with head series, 186k -> 227k when the Loops
      # landed; 7d working-set median 1.95Gi, peak 3.25Gi) plus the WAL tmpfs
      # (up to 2Gi) plus page cache for compaction. With 5y retention a
      # compaction merges blocks of 3-6 GB; at 4Gi only ~2.3Gi was left for
      # cache, so the 12:00 compaction re-read its sources (6.5k file
      # refaults/s, ~26 MB/s, IO stall 40-59% for 15+ min, memory.max hit
      # 100k times) with no queries running. LimitRange max is 8Gi.
      memory: 6Gi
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
      # Every alert rule group, one file each (alert_rules/, prometheus.tf).
      # A whole-directory mount, not subPath, so ConfigMap edits reach the
      # pod and a new group needs no change to this pod spec.
      - name: alert-rules
        configMap:
          name: prometheus-alert-rules
  extraVolumeMounts:
    - name: prometheus-wal-tmpfs
      mountPath: /data/wal
    - name: prometheus-backup
      mountPath: /backup
    - name: haos-scrape-token
      mountPath: /etc/secrets/haos
      readOnly: true
    - name: alert-rules
      mountPath: /etc/alert-rules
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
    # The alert and recording rules are not in these values. Each rule group
    # is one file in alert_rules/ (next to this template), one key of the
    # prometheus-alert-rules ConfigMap (prometheus.tf), mounted at
    # /etc/alert-rules. This list replaces the chart's default rule_files, so
    # the empty /etc/config/alerting_rules.yml is not loaded.
    rule_files:
      - /etc/alert-rules/*.yaml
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
          # fixer_loop_.+ is the issue fixer's ticks in claude-agent-service
          # (app/fixer/loop.py), read by FixerLoopStale.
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
          # send_later_.+ is the send-later service's (stacks/mailserver send_later.tf):
          # heartbeat, queue size and failed messages, read by the Send Later alert group.
          # chess_coach_.+ is Chess Coach's (stacks/chess-coach): chess.com requests from
          # its jobs pod, its queue series and its reminder pushes, read by the Chess
          # Coach alert group.
          # ci_route_.+ is ci-route's (stacks/ci-route, about 125 series): its
          # backstop, mirror lag, routes, GitHub token expiry and the per-workflow
          # red-master gauge, read by the CI Route alert group.
          # NB the realtime_* and tasks_ops_total names are the tasks app's (TypeScript
          # build); listed by full name because realtime_ is a generic prefix.
          # NB kube_cronjob_spec_suspend is required by RenovateCloudAppsNotSucceeding
          # (quiet while the renovate-cloud-apps CronJob is suspended).
          # NB kube_deployment_spec_replicas is required by RenovateNotSucceeding
          # (quiet while the renovate Deployment is at 0 replicas, its kill switch).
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
            regex: '(?:http_requests_total|http_request_duration_seconds_(?:bucket|sum|count));wrongmove|(?:memory_.+|tripit_.+|reels_.+|wealth_.+|wifi_.+|cloud_.+|notify_.+|alert_fixer_.+|fixer_loop_.+|wrongmove_.+|basket_.+|send_later_.+|ha_fleet_.+|chess_coach_.+|ci_route_.+|realtime_listen_connected|realtime_last_notify_age_seconds|tasks_ops_total|sablier_.+|qbittorrent_.+|trivy_.+|kube_ingress_annotations|kube_deployment_annotations|kube_replicaset_annotations|kube_cronjob_status_last_successful_time|kube_cronjob_status_last_schedule_time|kube_cronjob_spec_suspend|kube_deployment_labels|kube_deployment_spec_replicas|kube_deployment_status_replicas_available|kube_deployment_status_replicas_unavailable|kube_job_status_active|kube_job_status_failed|kube_job_status_start_time|kube_node_info|kube_node_labels|kube_node_status_allocatable|kube_node_status_capacity|kube_node_status_condition|kube_persistentvolumeclaim_status_phase|kube_persistentvolumeclaim_annotations|kube_volumeattachment_info|kube_pod_container_resource_limits|kube_pod_container_resource_requests|kube_pod_container_status_restarts_total|kube_pod_container_status_last_terminated_reason|kube_pod_container_status_running|kube_pod_container_status_waiting_reason|kube_pod_info|kube_pod_status_phase|kube_pod_status_ready|kube_pod_status_reason|kube_pod_status_unschedulable|kube_resourcequota|kube_statefulset_replicas|kube_statefulset_status_replicas_ready|kube_daemonset_status_desired_number_scheduled|kube_daemonset_status_number_ready|kube_node_spec_unschedulable|node_cpu_seconds_total|node_disk_io_time_seconds_total|node_disk_read_bytes_total|node_disk_written_bytes_total|node_disk_reads_completed_total|node_disk_writes_completed_total|node_disk_discards_completed_total|node_disk_discarded_sectors_total|node_disk_read_time_seconds_total|node_disk_write_time_seconds_total|node_filesystem_avail_bytes|node_filesystem_size_bytes|node_filesystem_device_error|node_filesystem_readonly|node_hwmon_chip_names|node_hwmon_temp_celsius|node_load1|node_load15|node_load5|node_memory_MemAvailable_bytes|node_memory_MemTotal_bytes|node_memory_Buffers_bytes|node_memory_Cached_bytes|node_memory_MemFree_bytes|node_memory_SwapTotal_bytes|node_memory_SwapFree_bytes|node_network_receive_bytes_total|node_network_transmit_bytes_total|node_nfs_requests_total|node_uname_info|node_vmstat_oom_kill|coredns_cache_entries|coredns_cache_hits_total|coredns_cache_misses_total|coredns_dns_requests_total|coredns_dns_responses_total|coredns_forward_requests_total|coredns_forward_responses_total|coredns_build_info|process_cpu_seconds_total|process_resident_memory_bytes|process_start_time_seconds|up|pve_.*|node_netstat_Udp_.*);.*'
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
      # Loops (ADR-0069, modules/kubernetes/loop): supercronic in a pod's
      # "loop" container serves supercronic_* on the port named loop-metrics.
      # Found by that port name, not by prometheus.io annotations, so a pod
      # that already annotates another port for kubernetes-pods keeps it.
      # LoopTaskFailing and LoopDown (alert_rules/loops.yaml) read this job.
      - job_name: loops
        kubernetes_sd_configs:
          - role: pod
        relabel_configs:
          - action: keep
            regex: loop-metrics
            source_labels:
              - __meta_kubernetes_pod_container_port_name
          - action: drop
            regex: Pending|Succeeded|Failed|Completed
            source_labels:
              - __meta_kubernetes_pod_phase
          - action: replace
            source_labels:
              - __meta_kubernetes_namespace
            target_label: namespace
          - action: replace
            source_labels:
              - __meta_kubernetes_pod_name
            target_label: pod
          - action: replace
            source_labels:
              - __meta_kubernetes_pod_node_name
            target_label: node
        # The module starts every crontab command with LOOP_TASK=<name>;
        # supercronic labels each series with the whole command, and this
        # copies <name> into a short `task` label for alerts and dashboards.
        metric_relabel_configs:
          - action: replace
            regex: 'LOOP_TASK=([a-z0-9-]+) .*'
            replacement: $1
            source_labels:
              - command
            target_label: task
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
  # Alert: AuthentikWallingOffPublicPath (alert_rules/authentik-walling-off.yaml, lane=security).
  # Every 10m: a carve-out regresses on a deploy, so minutes do not matter,
  # and each probe is a real request that reaches an app behind Traefik.
  - job_name: 'blackbox-authentik-walloff'
    scrape_interval: 10m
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
  # BackupMxQueueStuck (alert_rules/backup-mx.yaml).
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
  # Alert: VpnTransportDown (alert_rules/backup-mx.yaml).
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
  # only this one = nginx/gatus. Alert: StatusPageDown
  # (alert_rules/status-page.yaml).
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
  # the database, so it says shoppers can see the shop. The host is
  # tatkovagradina.com, the address customers use. It has no split-horizon
  # record, so the probe goes out through Cloudflare (Ivan's zone, Universal
  # SSL) and the tunnel back to Traefik, the same path as a shopper's request.
  # tatkovagradina.viktorbarzin.me only redirects here, so probing it would
  # test the redirect, not the shop. An outage of the whole homelab (power,
  # internet) takes this Prometheus down with it and sends nothing.
  # Alert: TatkovaGradinaShopDown (group "Tatkova Gradina shop"), which
  # emails the shop's mailbox.
  - job_name: 'tatkovagradina-shop'
    scrape_interval: 1m
    scrape_timeout: 15s
    metrics_path: /probe
    params:
      module: [http_2xx]
    static_configs:
      - targets: ["https://tatkovagradina.com/healthz"]
        labels:
          service: 'tatkovagradina'
          page: 'healthz'
      - targets: ["https://tatkovagradina.com/"]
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
  # TraefikPQKeyExchangeMissing (alert_rules/traefik-ingress.yaml).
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
  # --- Traefik path: one check that Traefik serves ---------------------------
  # Per-app health is each pod's readiness probe; this single probe proves
  # the shared path in front of them: the LB IP 10.0.20.203, Traefik and its
  # routing. It connects to the LB IP and asks for failover-canary by SNI and
  # Host (module http_traefik_path, authentik_walloff_probe.tf), so neither
  # DNS nor Cloudflare is in the path. Alert: TraefikPathDown
  # (alert_rules/traefik-ingress.yaml).
  - job_name: 'traefik-path'
    scrape_interval: 30s
    scrape_timeout: 15s
    metrics_path: /probe
    params:
      module: [http_traefik_path]
    static_configs:
      - targets: ["https://10.0.20.203/healthz"]
        labels:
          service: 'traefik'
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 'blackbox-exporter.monitoring.svc.cluster.local:9115'
  # --- ha-london on the London LAN --------------------------------------------
  # London's split DNS sends ha-london.viktorbarzin.me to the Pi, where the
  # NGINX proxy add-on serves its own certificate, renewed and copied there by
  # the weekly renew-tls pipeline. Alerts: HaLondonLocalHttpsDown,
  # HaLondonLocalCertExpiring (alert_rules/ha-london-local.yaml).
  - job_name: 'ha-london-local'
    scrape_interval: 2m
    scrape_timeout: 30s
    metrics_path: /probe
    params:
      module: [http_ha_london_local]
    static_configs:
      - targets: ["https://192.168.8.103/manifest.json"]
        labels:
          service: 'ha-london'
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 'blackbox-exporter.monitoring.svc.cluster.local:9115'
  # --- Outside-cluster ingress backends --------------------------------------
  # Ingress backends that live outside the cluster (Services with manual
  # Endpoints, ExternalName Services, stacks/reverse-proxy) have no pod and
  # so no readiness probe. Each one that Traefik served in the last 7 days is
  # probed here straight at the backend address, not through Traefik.
  # Targets: external_backend_targets in authentik_walloff_probe.tf.
  # Alert: ExternalBackendDown (alert_rules/traefik-ingress.yaml).
  - job_name: 'external-backends'
    scrape_interval: 2m
    scrape_timeout: 15s
    metrics_path: /probe
    static_configs:
%{ for name, t in external_backend_targets ~}
      - targets: ["${t.target}"]
        labels:
          backend: "${name}"
          __param_module: "${t.module}"
%{ endfor ~}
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
  # agent-inbox's /metrics (viktor/agent-inbox, contracts/inbox-socket.md):
  # agent_inbox_up, request and send counts, the open delivery watchers and
  # agent_inbox_undelivered_oldest_seconds, which alerts AgentInboxDown and
  # AgentInboxUndelivered (alert_rules/agent-inbox.yaml) read. Its own job
  # for the same reason as terminal-lobby above. agent-inbox binds
  # 10.0.10.10:8714 (AGENT_INBOX_METRICS_ADDR in /etc/agent-inbox.conf) and
  # serves only /metrics there; the inbox itself is a Unix socket. The devvm's
  # nftables admits 8714 from the Traefik nodes like 8710, and the
  # ClusterNetworkPolicy devvm-lobby-ports-monitoring in stacks/terminal lets
  # the monitoring namespace reach it.
  - job_name: 'agent-inbox'
    static_configs:
      - targets:
        - "10.0.10.10:8714"
        labels:
          node: 'devvm'
          service: 'agent-inbox'
    metrics_path: '/metrics'
    relabel_configs:
      - source_labels: [__address__]
        target_label: instance
        replacement: 'agent-inbox'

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
  # InternetEgressDown / ExternalDNSResolutionDown
  # (alert_rules/egress-pfsense.yaml). Module defs (icmp_egress, dns_external) + NET_RAW:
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
  # Sources" group in alert_rules/f1-stream-sources.yaml. Incident and timing analysis:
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
