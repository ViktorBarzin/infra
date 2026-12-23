# What Cloud Projects may be granted past their own namespace (Cloud spec
# 001-grants, decisions D9 to D11, D35, D38; build decision BD14).
#
# This file holds locals only, so a test can copy it next to a stack file and
# read it with `tofu console` offline. Stacks read the lists through the
# module (outputs.tf): each stack that needs them calls the module and sets
# locals of the same names, as stacks/cloud/homelab_services.tf does. One list
# makes several things (the cloud repo's
# specs/001-grants/contracts/homelab-services.md, "The same lists in infra
# make"):
#
#   cloud_homelab_services       the egress floor's Pass rules, the PV
#                                admission rule (nfs), the reconciler's Vault
#                                read policy (credentials paths)
#   cloud_grantable_vault_paths  the reconciler's Vault read policy
#   cloud_grantable_vault_roles  one Kubernetes auth role each (stacks/vault)
#   cloud_grantable_cluster_roles the ClusterRoles the reconciler's admission
#                                and RBAC match by name, and a Pass to its
#                                API server
#   cloud_lan                    MetalLB pool cloud-lan (addresses) and the
#                                ingress floor's Pass (sources)
#   cloud_zones                  tunnel rules and the DNS token's zones
#   cloud_dns_only_hosts         a non-proxied record per host
#   cloud_gpu, cloud_vault       the GPU pod rules and the Vault egress Pass
#
# and cloud_homelab_services_json, the Homelab Service list Cloud reads
# (ConfigMap cloud-homelab-services, key homelab-services.json, version 1).
#
# Field names are the ones Cloud reads (camelCase), so the JSON is these
# lists as they stand; the few fields only infra reads (a Vault role's
# policies, the GPU priority class) are left out of the JSON below. Keys of a
# map are names: a Homelab Service, a cluster role, a Vault path, a zone.
#
# Every address, selector and port below was read from its owning stack or
# the live cluster on 2026-12-22 (read-only); the comment on each entry names
# the source. An entry whose facts are not confirmed is not declared; the
# cloud repo's docs/build/grants-infra.md, "Entries added at migration",
# lists those. Credential values never go here: an entry names a Vault path
# and the keys to copy.
#
# tests/cloud-homelab-services.test.sh parses the JSON with Cloud's own schema.

locals {
  # Values this file repeats from config.tfvars (nfs_server, public_ip,
  # public_ipv6), since a locals-only file reads no variable. The test checks
  # they still agree.
  cloud_nfs_server = "192.168.1.127"

  # The API server as a pod reaches it once kube-proxy has translated the
  # kubernetes Service: 10.0.20.100:6443 (Endpoints default/kubernetes,
  # 2026-12-22). Calico sees this address, not the Service's ClusterIP.
  cloud_api_server = { nets = ["10.0.20.100/32"], ports = [6443] }

  # name => entry. kind is cluster, lan, tailnet, mail or nfs. destinations
  # are in-cluster pods ({namespace, podSelector, ports}) or addresses
  # ({nets, ports}); a port may be a range "50000:50100". env is the plain
  # env the entry gives; credentials, when set, is {path, env} with env name
  # => key under secret/<path>.
  cloud_homelab_services = merge(
    {
      # stacks/immich/main.tf: Service immich-server (port 2283) selects the
      # api tier, pods app=immich-api with container port 2283. No
      # credentials: each app holds its own Immich API key and asks for it
      # with a vault Grant.
      immich = {
        description = "Immich photo server, its HTTP API"
        kind        = "cluster"
        destinations = [
          { namespace = "immich", podSelector = "app == 'immich-api'", ports = [2283] },
        ]
        env         = { IMMICH_URL = "http://immich-server.immich.svc.cluster.local:2283" }
        credentials = null
      }

      # stacks/bambuddy/main.tf: the P2S printer on the Sofia LAN at
      # 192.168.1.110, MQTT 8883, FTPS 990, camera 322. The passive FTPS
      # range is added when it is known (BD21).
      printer-sofia = {
        description = "Bambu Lab P2S printer in Sofia: MQTT, FTPS and camera"
        kind        = "lan"
        destinations = [
          { nets = ["192.168.1.110/32"], ports = [8883, 990, 322] },
        ]
        env         = { PRINTER_HOST = "192.168.1.110" }
        credentials = null
      }

      # stacks/ha-fleet-manager/worker.tf: a userspace node tagged
      # tag:fleet-ops (stacks/headscale/acl.hujson tagOwners), whose key is
      # minted single-use with aclTags only. Headscale files such nodes under
      # its own user tagged-devices (headscale nodes list, 2026-12-22).
      # Control is Headscale itself, in-cluster (Service headscale port 8080,
      # pods app=headscale), since the egress floor keeps Traefik denied
      # (BD24). Cloud mints each node's key; nothing is copied. loginServer
      # is the same Service by its cluster name (the tailnet container's
      # --login-server; stacks/phpipam/main.tf uses it too). The container
      # keeps its node state in Secret tailnet-<service> through the API
      # server (apiServer), which the egress floor passes too.
      fleet-ops = {
        description = "The tailnet as tag:fleet-ops: SSH and Home Assistant on the ha-fleet boxes"
        kind        = "tailnet"
        destinations = [
          { namespace = "headscale", podSelector = "app == 'headscale'", ports = [8080] },
        ]
        env         = {}
        credentials = null
        tailnet = {
          tag         = "tag:fleet-ops"
          user        = "tagged-devices"
          control     = { namespace = "headscale", podSelector = "app == 'headscale'", ports = [8080] }
          loginServer = "http://headscale.headscale.svc.cluster.local:8080"
          apiServer   = local.cloud_api_server
        }
      }
    },

    # stacks/actualbudget: one server per enabled instance (viktor, anca; emo
    # is disabled), pods app=actualbudget-<name> with container port 5006
    # behind Service budget-<name> on port 80 (factory/main.tf). Each user's
    # budget password stays with the app that uses it (a vault Grant).
    {
      for name in ["viktor", "anca"] : "actualbudget-${name}" => {
        description = "Actual Budget server of ${name}"
        kind        = "cluster"
        destinations = [
          { namespace = "actualbudget", podSelector = "app == 'actualbudget-${name}'", ports = [5006] },
        ]
        env         = { ACTUAL_URL = "http://budget-${name}.actualbudget.svc.cluster.local" }
        credentials = null
      }
    },

    # NFS shares the apps that move to Cloud mount today, each a directory
    # under /srv/nfs on the Proxmox host (var.nfs_server): stacks/bite-to-watch
    # (two), stacks/immich-memories, stacks/camera-import, stacks/bambuddy,
    # stacks/homebox, stacks/real-estate-crawler and stacks/reels. The kubelet
    # mounts them, so an entry opens no destination. Each is the app's own
    # directory: granting it to another Project shares that app's files.
    {
      for share in [
        "bambuddy",
        "bite-to-watch",
        "bite-to-watch-video",
        "camera-import",
        "homebox",
        "immich-memories",
        "real-estate-crawler",
        "reels",
        ] : "nfs-${share}" => {
        description  = "NFS share /srv/nfs/${share} on the Proxmox host"
        kind         = "nfs"
        destinations = []
        env          = {}
        credentials  = null
        nfs = {
          server   = local.cloud_nfs_server
          share    = "/srv/nfs/${share}"
          readOnly = false
        }
      }
    },
  )

  # Vault paths (under the KV mount secret/) a vault Grant may copy keys
  # from, path => description. Each one widens the cloud-reconciler policy
  # (stacks/vault), so a path joins when the app that needs it moves.
  cloud_grantable_vault_paths = {}

  # Vault roles a vaultRole Grant may use, name => role. Each is a Kubernetes
  # auth role (stacks/vault, I17) bound to namespace p-<project> and
  # ServiceAccount grant-<service> (BD4), with the policies listed. Only an
  # Operator's Project may hold one (D38).
  cloud_grantable_vault_roles = {
    # The copy of ha-fleet-ops (stacks/vault/ha_fleet.tf: policy ha-fleet-ops,
    # token TTL 1 h) for ha-fleet-manager's worker on Cloud. The original
    # role keeps serving namespace ha-fleet-ops until the move.
    cloud-ha-fleet-ops = {
      description     = "ha-fleet-manager's worker: secret/ha-fleet/*, the tofu-state transit key and pg-terraform-state"
      project         = "ha-fleet-manager"
      service         = "worker"
      namespace       = "p-ha-fleet-manager"
      serviceAccount  = "grant-worker"
      policies        = ["ha-fleet-ops"]
      authPath        = "kubernetes"
      tokenTtlSeconds = 3600
    }
  }

  # Where vaultRole pods log in: Vault's API on every server pod, since the
  # active one changes (live labels, 2026-12-22; the address is
  # local.cloud_secretstore_vault_server in stacks/cloud/access_rules.tf).
  cloud_vault = {
    address     = "http://vault-active.vault.svc.cluster.local:8200"
    destination = { namespace = "vault", podSelector = "app.kubernetes.io/name == 'vault' && component == 'server'", ports = [8200] }
  }

  # ClusterRoles a clusterRead Grant may bind, name => role. The list names
  # them, and the reconciler's admission and RBAC match them by name. The API
  # server is cloud_api_server.
  cloud_grantable_cluster_roles = {
    # stacks/infra-map/main.tf: get and list on Ingresses and
    # PersistentVolumeClaims, nothing else.
    infra-map-reader = {
      description = "Read Ingresses and PersistentVolumeClaims in every namespace"
      apiServer   = local.cloud_api_server
    }
  }

  # LAN inbound (BD13). addresses: the MetalLB pool cloud-lan, only addresses
  # no LoadBalancer holds (.217 to .220 were free and silent on 2026-12-22;
  # MetalLB reported 4 free IPv4 addresses). 10.0.20.207 is not free:
  # bite-to-watch's Service go2rtc-lan holds it. It joins at bite-to-watch's
  # migration, as wifi's 10.0.20.215 and camera-import's 10.0.20.213 do at
  # theirs. sources: the Site LANs that may connect, never the
  # pod range 10.10.0.0/16 or the service range 10.96.0.0/12
  # (docs/architecture/networking.md): Sofia's home LAN and VLAN 10, the
  # WireGuard tunnels (tailnet traffic arrives as 10.3.2.1) and London's LAN.
  cloud_lan = {
    addresses = ["10.0.20.217", "10.0.20.218", "10.0.20.219", "10.0.20.220"]
    sources   = ["192.168.1.0/24", "10.0.10.0/24", "10.3.2.0/24", "192.168.8.0/24"]
  }

  # Custom zones Cloud may route and write DNS in, zone => {zoneId, tunnel,
  # dnsOnlyCertificate}. Empty: tatkovagradina.com is in another Cloudflare
  # account and joins at its migration (BD20). Never the base domain zone
  # (D35).
  cloud_zones = {}

  # Base domain hosts with a non-proxied record infra makes (D35, I16). An
  # Operator adds a host in the commit that goes with approving its Grant.
  cloud_dns_only_hosts = []

  # DNS-only targets: config.tfvars public_ip and public_ipv6 (Traefik's IPv6
  # address, the one ingress_factory's AAAA records name).
  cloud_home = {
    ipv4 = "176.12.22.76"
    ipv6 = "2001:470:5a7f:20::203"
  }

  # The T4 on k8s-node1 (ADR-0016): one time-slice of nvidia.com/gpu and
  # viktorbarzin.me/gpumem MiB of its VRAM budget. cloudMemoryMib is the
  # budget free for Cloud: 15000 advertised, about 14148 held outside Cloud
  # (2026-12-20); raise it as GPU apps move to Cloud. maxMemoryMib caps one
  # Grant; the largest first-party GPU app holds 2048 today. The node has no
  # taint since 2026-12-10 (stacks/nvidia); the toleration is the one every
  # GPU app carries, for when it returns. GPU pods get priority class
  # gpu-workload (Kyverno inject-gpu-workload-priority, BD12).
  cloud_gpu = {
    runtimeClass  = "nvidia"
    nodeSelector  = { "nvidia.com/gpu.present" = "true" }
    tolerations   = [{ key = "nvidia.com/gpu", operator = "Equal", value = "true", effect = "NoSchedule" }]
    gpuResource   = "nvidia.com/gpu"
    priorityClass = "gpu-workload"
    # Cloud's fields from here.
    memoryResource = "viktorbarzin.me/gpumem"
    maxMemoryMib   = 4096
    cloudMemoryMib = 850
  }

  # The Homelab Service list, as Cloud reads it (data-model.md, "Homelab
  # Service list"; contracts/homelab-services.md).
  cloud_homelab_services_json = jsonencode({
    version         = 1
    homelabServices = [for name, s in local.cloud_homelab_services : merge({ name = name }, s)]
    vaultPaths      = [for path, description in local.cloud_grantable_vault_paths : { path = path, description = description }]
    vaultRoles = [for name, r in local.cloud_grantable_vault_roles : {
      name            = name
      description     = r.description
      project         = r.project
      service         = r.service
      authPath        = r.authPath
      tokenTtlSeconds = r.tokenTtlSeconds
    }]
    vault        = local.cloud_vault
    clusterRoles = [for name, r in local.cloud_grantable_cluster_roles : merge({ name = name }, r)]
    lan          = local.cloud_lan
    zones        = [for zone, z in local.cloud_zones : merge({ zone = zone }, z)]
    home         = local.cloud_home
    dnsOnlyHosts = local.cloud_dns_only_hosts
    gpu = {
      runtimeClass   = local.cloud_gpu.runtimeClass
      nodeSelector   = local.cloud_gpu.nodeSelector
      tolerations    = local.cloud_gpu.tolerations
      memoryResource = local.cloud_gpu.memoryResource
      maxMemoryMib   = local.cloud_gpu.maxMemoryMib
      cloudMemoryMib = local.cloud_gpu.cloudMemoryMib
    }
  })
}
