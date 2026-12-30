variable "tier" { type = string }
# The namespace's entry of local.restart_groups (root terragrunt.hcl): its
# restart-group label and its pods' PriorityClass.
variable "restart_group" {
  type = object({
    group          = string
    class          = string
    gpu_class      = string
    hub            = bool
    ns_labels      = map(string)
    ns_annotations = map(string)
  })
}

# The stack's kubeconfig, for the live Service list (cloud-lan holders).
variable "kube_config_path" { type = string }

# Cloud's LAN inbound addresses (Cloud spec 001-grants, I10, BD13): the
# stack's homelab_lists.tf passes cloud_lan.addresses from
# modules/cloud_homelab_services/lists.tf. They leave pool default for pool
# cloud-lan, which only managed namespaces may use and which assigns no address
# unless a Service asks for it.
variable "cloud_lan_addresses" {
  type = list(string)
  validation {
    condition     = alltrue([for a in var.cloud_lan_addresses : try(contains(range(200, 221), tonumber(regex("^10\\.0\\.20\\.([0-9]{3})$", a)[0])), false)])
    error_message = "Each cloud-lan address is one IPv4 address of the MetalLB range 10.0.20.200 to 10.0.20.220."
  }
  validation {
    condition     = length(distinct(var.cloud_lan_addresses)) == length(var.cloud_lan_addresses)
    error_message = "cloud-lan addresses are listed once each."
  }
}

resource "kubernetes_namespace" "metallb" {
  metadata {
    name = "metallb-system"
    labels = merge({
      app = "metallb"
    }, var.restart_group.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "helm_release" "metallb" {
  name       = "metallb"
  repository = "https://metallb.github.io/metallb"
  chart      = "metallb"
  # 0.15.3 -> 0.16.1 (2026-10-12). 0.16.0 flipped frrk8s.enabled to true, which
  # would add a frr-k8s DaemonSet, 4 CRDs and a second webhook; we run native L2
  # only, so frrk8s stays off. 0.16.0 is skipped on purpose: its controller probes
  # target 127.0.0.1 on a non-hostNetwork pod (fixed in 0.16.1, metallb#3062).
  # CRDs are templates in the chart's crds subchart, so helm upgrades them with
  # the release.
  version   = "0.16.2"
  namespace = kubernetes_namespace.metallb.metadata[0].name
  timeout   = 600

  atomic          = true
  cleanup_on_fail = true

  values = [yamlencode({
    frrk8s = {
      enabled = false
    }
    # Priority class, set explicitly (2026-10-20). metallb-system is excluded
    # from Kyverno's inject-priority-class-from-restart-group, so the
    # controller and all six speakers ran at priority 0 and could be preempted
    # by any other pod. The speakers announce every LoadBalancer IP (traefik,
    # DNS, forgejo-ssh), so they run at critical.
    controller = {
      priorityClassName = var.restart_group.class
      image = {
        pullPolicy = "IfNotPresent"
      }
    }
    speaker = {
      priorityClassName = var.restart_group.class
      image = {
        pullPolicy = "IfNotPresent"
      }
      frr = {
        enabled = false
      }
      # reboot-self-heal Phase 2: ADDITIVE — control-plane/master tolerations
      # still come from speaker.tolerateMaster=true (chart default, untouched);
      # this only ADDS the GPU toleration so the speaker keeps a pod on the
      # GPU-tainted k8s-node1 when nvidia.com/gpu flips to NoSchedule.
      tolerations = [
        { key = "nvidia.com/gpu", operator = "Exists", effect = "NoSchedule" },
      ]
    }
  })]
}

resource "kubernetes_manifest" "ip_address_pool" {
  # The pool was created with `kubectl apply` in 2026-03, so that field manager
  # still owned spec.addresses and the first change from Terraform conflicted.
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "metallb.io/v1beta1"
    kind       = "IPAddressPool"
    metadata = {
      name      = "default"
      namespace = "metallb-system"
    }
    spec = {
      # IPv6 range added for cluster dual-stack (docs/plans/2026-11-02-cluster-dual-stack.md,
      # phase 6). It is in this same pool because a dual-stack Service needs
      # both of its IPs from one pool. On-link with the nodes' VLAN 20 /64, so
      # L2 (NDP) announcement works. Only Traefik (::203) and mailserver-v6
      # (::204) ask for IPv6, both pinned with metallb.io/loadBalancerIPs.
      # The IPv4 range 10.0.20.200 to .220 without the listed cloud-lan
      # addresses and those the live cloud-lan pool still holds
      # (local.default_ipv4_ranges); with neither it is the whole range.
      addresses = concat(local.default_ipv4_ranges, [
        "2001:470:5a7f:20::200-2001:470:5a7f:20::220",
      ])
    }
  }
  depends_on = [helm_release.metallb]
}

resource "kubernetes_manifest" "l2_advertisement" {
  manifest = {
    apiVersion = "metallb.io/v1beta1"
    kind       = "L2Advertisement"
    metadata = {
      name      = "default"
      namespace = "metallb-system"
    }
    spec = {
      ipAddressPools = ["default"]
    }
  }
  depends_on = [helm_release.metallb]
}

# ---- Cloud LAN inbound (Cloud spec 001-grants, I10, BD13) --------------------
#
# Pool cloud-lan holds the addresses Cloud gives LAN Grants: a Project's
# Service lan-<service> asks for one with metallb.io/loadBalancerIPs. Auto
# assign is off, so no Service gets one by chance, and serviceAllocation lets
# only namespaces labelled cloud.viktorbarzin.me/managed=true use it, so no
# homelab Service can take a Grant's address. Cloud's admission (stacks/cloud,
# I6) refuses a LoadBalancer address outside the list too.
#
# MetalLB's webhook refuses two pools with one address, so the order of the
# two pool changes depends on the direction:
#   - An address that joins cloud-lan leaves pool default first (depends_on
#     below), in the same apply.
#   - An address that leaves cloud-lan stays out of pool default while the
#     live cloud-lan pool still holds it (cloud_lan_live_octets). The first
#     apply shrinks cloud-lan only; the next apply returns the address to
#     pool default. Removing every address works the same way: the first
#     apply deletes pool cloud-lan, the next one gives pool default the whole
#     range. A plan right after a removal so shows pool default growing: that
#     is the second step, not drift.
# Only free addresses join. wifi's 10.0.20.215
# and camera-import's 10.0.20.213 join at their migration, after their homelab
# Service lets go of them; the precondition below refuses any address that a
# Service outside the managed namespaces holds, since MetalLB would take it
# from that Service once the pool's namespaceSelectors exclude it.

# The live pool cloud-lan, read every plan (also with an empty list, so the
# removal of the last address keeps its two steps). No pool yet reads as none.
data "kubernetes_resources" "cloud_lan_pool_live" {
  api_version    = "metallb.io/v1beta1"
  kind           = "IPAddressPool"
  namespace      = "metallb-system"
  field_selector = "metadata.name=cloud-lan"
}

locals {
  cloud_lan_octets = [for a in var.cloud_lan_addresses : tonumber(split(".", a)[3])]
  # The live pool's addresses inside 10.0.20.200 to .220, written as a bare
  # address or a /32 (the form this module writes).
  cloud_lan_live_octets = flatten([
    for pool in coalesce(try(data.kubernetes_resources.cloud_lan_pool_live.objects, null), []) : [
      for a in try(pool.spec.addresses, []) : tonumber(regex("^10\\.0\\.20\\.([0-9]{3})(?:/32)?$", a)[0])
      if can(regex("^10\\.0\\.20\\.([0-9]{3})(?:/32)?$", a))
    ]
  ])
  default_ipv4_octets = [for o in range(200, 221) : o if !contains(local.cloud_lan_octets, o) && !contains(local.cloud_lan_live_octets, o)]
  # Contiguous runs of default_ipv4_octets, first => last.
  default_ipv4_runs = {
    for first in local.default_ipv4_octets : first => min([
      for o in local.default_ipv4_octets : o if o >= first && !contains(local.default_ipv4_octets, o + 1)
    ]...)
    if !contains(local.default_ipv4_octets, first - 1)
  }
  # As MetalLB ranges, a single address as a /32.
  default_ipv4_ranges = [
    for first in local.default_ipv4_octets :
    local.default_ipv4_runs[first] == first ? "10.0.20.${first}/32" : "10.0.20.${first}-10.0.20.${local.default_ipv4_runs[first]}"
    if contains(keys(local.default_ipv4_runs), tostring(first))
  ]
}

# Who holds each cloud-lan address now, outside the managed namespaces: every
# Service in one list call (modules/kubernetes/live_objects; a
# kubernetes_resources read per namespace cost about 2 s each).
module "live_services" {
  count            = length(var.cloud_lan_addresses) > 0 ? 1 : 0
  source           = "../../../../modules/kubernetes/live_objects"
  kube_config_path = var.kube_config_path
  resources        = ["services"]
}

data "kubernetes_resources" "managed_namespaces" {
  count          = length(var.cloud_lan_addresses) > 0 ? 1 : 0
  api_version    = "v1"
  kind           = "Namespace"
  label_selector = "cloud.viktorbarzin.me/managed=true"
}

locals {
  cloud_managed_namespaces = toset([for ns in try(data.kubernetes_resources.managed_namespaces[0].objects, []) : ns.metadata.name])
  cloud_lan_outside_services = [
    for svc in try(module.live_services[0].objects["services"], []) : svc
    if !contains(local.cloud_managed_namespaces, svc.metadata.namespace)
  ]
}

locals {
  cloud_lan_held_outside = flatten([
    for svc in local.cloud_lan_outside_services : [
      # A Service with no address yet has ingress null, and try() passes null
      # through, so test for it.
      for ingress in(try(svc.status.loadBalancer.ingress, null) == null ? [] : svc.status.loadBalancer.ingress) :
      "${try(ingress.ip, "")} (${svc.metadata.namespace}/${svc.metadata.name})"
      if contains(var.cloud_lan_addresses, try(ingress.ip, ""))
    ]
  ])
}

resource "kubernetes_manifest" "cloud_lan_pool" {
  count = length(var.cloud_lan_addresses) > 0 ? 1 : 0
  manifest = {
    apiVersion = "metallb.io/v1beta1"
    kind       = "IPAddressPool"
    metadata = {
      name      = "cloud-lan"
      namespace = "metallb-system"
    }
    spec = {
      addresses  = [for a in var.cloud_lan_addresses : "${a}/32"]
      autoAssign = false
      serviceAllocation = {
        namespaceSelectors = [{ matchLabels = { "cloud.viktorbarzin.me/managed" = "true" } }]
      }
    }
  }
  lifecycle {
    precondition {
      condition     = length(local.cloud_lan_held_outside) == 0
      error_message = "cloud-lan addresses held by a Service outside Cloud's managed namespaces: ${join(", ", local.cloud_lan_held_outside)}. Release the address there first, or take it out of cloud_lan in modules/cloud_homelab_services/lists.tf."
    }
  }
  depends_on = [kubernetes_manifest.ip_address_pool]
}

resource "kubernetes_manifest" "cloud_lan_l2_advertisement" {
  count = length(var.cloud_lan_addresses) > 0 ? 1 : 0
  manifest = {
    apiVersion = "metallb.io/v1beta1"
    kind       = "L2Advertisement"
    metadata = {
      name      = "cloud-lan"
      namespace = "metallb-system"
    }
    spec = {
      ipAddressPools = ["cloud-lan"]
    }
  }
  depends_on = [kubernetes_manifest.cloud_lan_pool]
}
