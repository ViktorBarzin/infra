# Hosts the homelab already routes, for cloud-managed-ingress (access_rules.tf,
# local.cloud_taken_hosts_marker). Traefik ranks routers by rule length, so a
# Project Ingress for nextcloud.viktorbarzin.me with a longer path would take
# that path from the homelab router, and with it the domain-wide forward-auth
# cookies. A ValidatingAdmissionPolicy cannot list other objects, so
# local.cloud_taken_hosts (one key per host, the value naming where the host is
# routed) is written into the policy itself as a CEL map literal. Not a
# ConfigMap parameter: calico-apiserver runs every admission policy too, and a
# paramKind policy makes it unready (access_rules.tf, "No policy here takes a
# parameter").
#
# Computed from the live Ingresses and IngressRoutes at plan time, the way
# stacks/traefik crs-hosts.tf computes its host list. A host added to the
# homelab after the last cloud apply is missing until the next one; the nightly
# drift plan shows it as a change to cloud-managed-ingress. CI closes that gap:
# .woodpecker/default.yml re-applies this stack last whenever a push changes a
# host or ingress line in another stack (before that, cloud sat drifted until
# DriftUnaddressed fired, 2026-12-13). Kyverno
# ValidatingPolicy cloud-ingress-live-hosts (access_rules.tf,
# local.cloud_live_host_guard) looks the hosts up at admission time and
# covers the gap, and the reconciler checks taken hosts itself too.
#
# Only hosts a Project could ask for are kept (one label under the base
# domain, cloud-managed-ingress refuses the rest), and managed namespaces
# (p-*) are skipped, so a Project's own hosts never block it.

# One list call per kind over every namespace (modules/kubernetes/live_objects;
# a kubernetes_resources read per namespace took about 75 s per apply).
module "live_routes" {
  source           = "../../modules/kubernetes/live_objects"
  kube_config_path = var.kube_config_path
  resources        = ["ingresses.networking.k8s.io", "ingressroutes.traefik.io"]
}

locals {
  _cloud_ingresses     = [for o in module.live_routes.objects["ingresses.networking.k8s.io"] : o if !startswith(o.metadata.namespace, "p-")]
  _cloud_ingressroutes = [for o in module.live_routes.objects["ingressroutes.traefik.io"] : o if !startswith(o.metadata.namespace, "p-")]

  _cloud_route_rows = concat(
    flatten([
      for ing in local._cloud_ingresses : concat(
        [for r in try(ing.spec.rules, []) : { host = lower(try(r.host, "")), from = "ingress ${ing.metadata.namespace}/${ing.metadata.name}" }],
        flatten([for t in try(ing.spec.tls, []) : [for h in try(t.hosts, []) : { host = lower(h), from = "ingress ${ing.metadata.namespace}/${ing.metadata.name}" }]]),
      )
    ]),
    # Host(`a`) and Host(`a`, `b`) in each route's match; HostRegexp hosts
    # cannot be listed.
    flatten([
      for ir in local._cloud_ingressroutes : [
        for h in flatten([for rt in try(ir.spec.routes, []) : flatten(regexall("Host\\(([^)]*)\\)", try(rt.match, "")))]) : [
          for name in regexall("`([^`]+)`", h) : { host = lower(name[0]), from = "ingressroute ${ir.metadata.namespace}/${ir.metadata.name}" }
        ]
      ]
    ]),
  )

  cloud_taken_host_sources = {
    for row in local._cloud_route_rows : row.host => row.from...
    if can(regex(local.cloud_ingress_host_re, row.host))
  }

  # Read by local.cloud_admission_policies_applied in access_rules.tf.
  cloud_taken_hosts = { for host, from in local.cloud_taken_host_sources : host => join(", ", sort(distinct(from))) }
}
