# Host classes and route hosts for the outage Worker (worker.tf,
# worker_failover.js, specs/004-saved-pages save.host-classes).
#
# Computed from the live Ingresses, IngressRoutes and Middlewares at plan
# time, the way stacks/cloud/taken_hosts.tf reads its hosts. A host added
# after the last apply of this stack has no route and no class until the
# next one. CI closes that gap: .woodpecker/default.yml applies this stack at
# the end of a push that applies any stack defining ingresses or middlewares,
# or that changes host, ingress or middleware lines in another stack.
#
# Class of a host, strictest router wins (never > forward-auth > anonymous):
#   never         a router uses an ipAllowList, ipWhiteList or basicAuth
#                 middleware (save.allowlist-never);
#   forward-auth  a router uses a forwardAuth middleware whose address
#                 contains outpost.goauthentik.io, which covers the public
#                 outpost (save.forward-auth-keyed);
#   anonymous     everything else. Turnstile, Anubis and x402 gates are
#                 forwardAuth too, but humans pass them and they hold no
#                 session.
# A chain middleware takes the strictest class of its members, one level
# deep. The Worker treats a host missing from the map as never.
#
# waiting_page is true when a router of the host uses a Sablier middleware in
# dynamic mode. Its waiting page is a 200 text/html with Cache-Control
# no-store, so the Worker does not keep a no-store page from such a host.
#
# Route set (coverage.rule): every host under viktorbarzin.me that an Ingress
# or IngressRoute routes, except hosts with dns-type non-proxied or internal
# on any Ingress and hosts in var.cloudflare_non_proxied_names. Cloud
# Project namespaces (p-*) are skipped: Cloud creates their hosts at runtime
# with no infra push, so listing them would leave this stack drifted after
# every new Cloud app, and they are Cloud-owned objects (AGENTS.md scope
# rule).

# One query per namespace: with namespace omitted, kubernetes_resources lists
# only "default" for a namespaced kind (provider 3.3.0).
data "kubernetes_all_namespaces" "all" {}

locals {
  failover_namespaces = toset([for ns in data.kubernetes_all_namespaces.all.namespaces : ns if !startswith(ns, "p-")])
}

data "kubernetes_resources" "failover_ingresses" {
  for_each    = local.failover_namespaces
  api_version = "networking.k8s.io/v1"
  kind        = "Ingress"
  namespace   = each.key
}

data "kubernetes_resources" "failover_ingressroutes" {
  for_each    = local.failover_namespaces
  api_version = "traefik.io/v1alpha1"
  kind        = "IngressRoute"
  namespace   = each.key
}

data "kubernetes_resources" "failover_middlewares" {
  for_each    = local.failover_namespaces
  api_version = "traefik.io/v1alpha1"
  kind        = "Middleware"
  namespace   = each.key
}

locals {
  # Rank 0 anonymous, 1 forward-auth, 2 never; the index into this list.
  _fo_class_names = ["anonymous", "forward-auth", "never"]

  _fo_middlewares = flatten([for q in data.kubernetes_resources.failover_middlewares : q.objects if q.objects != null])

  # Each middleware's own rank, keyed "<namespace>/<name>".
  # kubernetes_resources gives every Middleware in a namespace every field of
  # the others, filled with nulls (an ipAllowList object whose sourceRange is
  # null, for example). So a field's presence says nothing; each test reads a
  # value inside it instead. length() and regex() fail on null, so try() and
  # can() turn a filled-in field into "absent".
  _fo_mw_own_rank = {
    for m in local._fo_middlewares : "${m.metadata.namespace}/${m.metadata.name}" => (
      try(length(m.spec.ipAllowList.sourceRange), 0) > 0 ||
      try(length(m.spec.ipWhiteList.sourceRange), 0) > 0 ||
      try(length(m.spec.basicAuth.secret), 0) > 0 ||
      try(length(m.spec.basicAuth.users), 0) > 0 ? 2 :
      can(regex("outpost\\.goauthentik\\.io", m.spec.forwardAuth.address)) ? 1 : 0
    )
  }

  _fo_mw_own_by_ref = { for k, r in local._fo_mw_own_rank : "${replace(k, "/", "-")}@kubernetescrd" => r }

  # A chain takes the strictest of its members.
  _fo_mw_rank = {
    for m in local._fo_middlewares : "${m.metadata.namespace}/${m.metadata.name}" => max(
      local._fo_mw_own_rank["${m.metadata.namespace}/${m.metadata.name}"],
      try([
        for c in m.spec.chain.middlewares : lookup(local._fo_mw_own_by_ref, c.name, lookup(local._fo_mw_own_rank, "${m.metadata.namespace}/${c.name}", 0))
      ], [])...
    )
  }

  _fo_mw_by_ref = { for k, r in local._fo_mw_rank : "${replace(k, "/", "-")}@kubernetescrd" => r }

  # Sablier middlewares in dynamic mode (a waiting page), keyed both ways.
  _fo_mw_waiting = {
    for m in local._fo_middlewares : "${m.metadata.namespace}/${m.metadata.name}" => anytrue([for f in ["displayName", "theme", "refreshFrequency"] : can(length(m.spec.plugin.sablier.dynamic[f]))])
  }
  _fo_mw_waiting_by_ref = { for k, w in local._fo_mw_waiting : "${replace(k, "/", "-")}@kubernetescrd" => w }

  # One row per (router, host). order sorts the homepage annotations so the
  # chosen name is stable.
  _fo_ingress_rows = flatten([
    for ing in flatten([for q in data.kubernetes_resources.failover_ingresses : q.objects if q.objects != null]) : [
      for r in try(ing.spec.rules, []) : {
        host = try(lower(r.host), "")
        rank = max(0, [
          for ref in split(",", try(ing.metadata.annotations["traefik.ingress.kubernetes.io/router.middlewares"], "")) : lookup(local._fo_mw_by_ref, trimspace(ref), 0)
        ]...)
        waiting = anytrue([
          for ref in split(",", try(ing.metadata.annotations["traefik.ingress.kubernetes.io/router.middlewares"], "")) : lookup(local._fo_mw_waiting_by_ref, trimspace(ref), false)
        ])
        dns_type    = try(ing.metadata.annotations["cloudflare.viktorbarzin.me/dns-type"], "")
        order       = "${ing.metadata.namespace}/${ing.metadata.name}"
        name        = try(trimspace(ing.metadata.annotations["gethomepage.dev/name"]), "")
        description = try(trimspace(ing.metadata.annotations["gethomepage.dev/description"]), "")
      }
    ]
  ])

  # Host(`a`) and Host(`a`, `b`) in each route's match; HostRegexp hosts
  # cannot be listed. A route's middleware without a namespace is in the
  # IngressRoute's own namespace.
  _fo_route_rows = flatten([
    for ir in flatten([for q in data.kubernetes_resources.failover_ingressroutes : q.objects if q.objects != null]) : [
      for rt in try(ir.spec.routes, []) : [
        for h in try(flatten([for m in regexall("Host\\(([^)]*)\\)", rt.match) : [for n in regexall("`([^`]+)`", m[0]) : lower(n[0])]]), []) : {
          host = h
          rank = max(0, try([
            for mw in rt.middlewares : strcontains(mw.name, "@") ? lookup(local._fo_mw_by_ref, mw.name, 0) : lookup(local._fo_mw_rank, "${coalesce(try(mw.namespace, null), ir.metadata.namespace)}/${mw.name}", 0)
          ], [])...)
          waiting = anytrue(try([
            for mw in rt.middlewares : strcontains(mw.name, "@") ? lookup(local._fo_mw_waiting_by_ref, mw.name, false) : lookup(local._fo_mw_waiting, "${coalesce(try(mw.namespace, null), ir.metadata.namespace)}/${mw.name}", false)
          ], []))
          dns_type    = try(ir.metadata.annotations["cloudflare.viktorbarzin.me/dns-type"], "")
          order       = "~${ir.metadata.namespace}/${ir.metadata.name}"
          name        = ""
          description = ""
        }
      ]
    ]
  ])

  _fo_rows = [
    for r in concat(local._fo_ingress_rows, local._fo_route_rows) : r
    if r.host == "viktorbarzin.me" || endswith(r.host, ".viktorbarzin.me")
  ]

  _fo_unproxied = toset(concat(
    [for r in local._fo_rows : r.host if contains(["non-proxied", "internal"], r.dns_type)],
    [for n in var.cloudflare_non_proxied_names : endswith(n, "viktorbarzin.me") ? n : "${n}.viktorbarzin.me"],
  ))

  _fo_rows_by_host = { for r in local._fo_rows : r.host => r... if !contains(local._fo_unproxied, r.host) }

  # host => {class, name, description, waiting_page}; name and description are "" when no
  # Ingress of the host has the homepage annotation, and the Worker then
  # shows the shared outage page (serve.outage-page). Inlined into the
  # Worker by worker.tf.
  host_classes = {
    for host, rows in local._fo_rows_by_host : host => {
      class        = local._fo_class_names[max([for r in rows : r.rank]...)]
      name         = try(replace(sort([for r in rows : "${r.order}|${r.name}" if r.name != ""])[0], "/^[^|]*[|]/", ""), "")
      description  = try(replace(sort([for r in rows : "${r.order}|${r.description}" if r.description != ""])[0], "/^[^|]*[|]/", ""), "")
      waiting_page = anytrue([for r in rows : r.waiting])
    }
  }

  # Hosts that get a script route: the route set plus the ADR-0020 canary
  # test-failover, a proxied CNAME to an all-zeros tunnel (cloudflare.tf), so
  # the edge answers 530 for it always and the drill in
  # docs/runbooks/backup-mx.md proves the outage page end to end. The apex
  # keeps its own route in worker.tf.
  worker_route_hosts = setsubtract(
    toset(concat(keys(local.host_classes), ["test-failover.viktorbarzin.me"])),
    ["viktorbarzin.me"],
  )
}
