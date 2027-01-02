# --- in-cluster reach to the devvm Lobby ports: policy data ---
# The devvm's nftables admits the Traefik NODE addresses, and Calico SNATs
# every pod's egress to its node address, so without these policies any pod on
# those nodes could reach ttyd (7681, header-trust auth) or skip Traefik's
# limits and CrowdSec on 8710. A ClusterNetworkPolicy in tier Admin is
# evaluated before namespace NetworkPolicies and Calico's default tier, and
# traffic it does not match continues to them unchanged.
#
# ClusterNetworkPolicy (policy.networking.k8s.io/v1alpha2), not
# AdminNetworkPolicy (v1alpha1): Calico 3.32 dropped ANP/BANP enforcement, and
# after our 3.33 upgrade (2026-10-12) the ANPs were still served by the API but
# matched nothing, so every pod reached ttyd again (infra#123).
#
# This file holds only locals so tests/devvm-lobby-anp.test.sh can evaluate it
# with `terraform console` and check who reaches which port. The resources
# that apply it are in terminal_api.tf.
locals {
  devvm_lobby_network      = "10.0.10.10/32"
  devvm_lobby_port_numbers = concat(range(3773, 3781), [7681, 7683, 7684, 7685, 7686, 7687, 7688, 7690, 8710, 8714])
  # 7690 is acd-demux (stacks/ac). Until 2026-11-01 the lobby's T3 view
  # sidecar tl-t3-view also listened there; it is retired (ADR-0046).
  # 3773-3779 are the users' T3 servers (roster.yaml t3_port) and 3780
  # is t3-dispatch; Traefik routes each user's T3 host to them (stacks/t3code).
  # 8714 is agent-inbox's /metrics (docs/runbooks/agent-inbox.md); only
  # Prometheus needs it, but it shares the devvm firewall's sources with 8710.

  devvm_lobby_ports = [
    { tcp = { destinationPort = { range = { start = 3773, end = 3780 } } } },
    { tcp = { destinationPort = { number = 7681 } } },
    { tcp = { destinationPort = { range = { start = 7683, end = 7688 } } } },
    { tcp = { destinationPort = { number = 7690 } } },
    { tcp = { destinationPort = { number = 8710 } } },
    { tcp = { destinationPort = { number = 8714 } } },
  ]

  # Namespaces that need a few Lobby ports, each with its own policy. One
  # shared policy would let every namespace in it reach every port any of them
  # needs.
  devvm_lobby_observers = {
    # the subnet-router probe checks ttyd (stacks/headscale/subnet-router-probe.tf)
    headscale = { ports = [7681], priority = 11 }
    # Prometheus scrapes tmux-api (7684), agent-api (8710) and agent-inbox
    # (8714) /metrics (prometheus_chart_values.tpl). The policy is L4, so it
    # admits every path on 8710; agent-api's other routes require a bearer
    # token, and /metrics needs none but holds only call counts. agent-inbox
    # serves only /metrics on 8714; its inbox is a Unix socket.
    monitoring = { ports = [7684, 8710, 8714], priority = 12 }
    # t3-probe's t3serve leg times wizard's T3 server directly (stacks/t3code/probe.py)
    t3code = { ports = [3773], priority = 13 }
  }

  devvm_lobby_cnps = merge(
    {
      "devvm-lobby-ports" = {
        tier     = "Admin"
        priority = 10
        subject = {
          namespaces = {
            matchExpressions = [{
              key      = "kubernetes.io/metadata.name"
              operator = "NotIn"
              # traefik is the proxy itself; the observers get their own
              # policies below.
              values = concat(["traefik"], sort(keys(local.devvm_lobby_observers)))
            }]
          }
        }
        egress = [{
          name      = "deny-devvm-lobby"
          action    = "Deny"
          to        = [{ networks = [local.devvm_lobby_network] }]
          protocols = local.devvm_lobby_ports
        }]
      }
    },
    {
      for ns, o in local.devvm_lobby_observers : "devvm-lobby-ports-${ns}" => {
        tier     = "Admin"
        priority = o.priority
        subject = {
          namespaces = {
            matchExpressions = [{
              key      = "kubernetes.io/metadata.name"
              operator = "In"
              values   = [ns]
            }]
          }
        }
        egress = [{
          name   = "deny-devvm-lobby-except-${join("-", o.ports)}"
          action = "Deny"
          to     = [{ networks = [local.devvm_lobby_network] }]
          protocols = [
            for p in local.devvm_lobby_port_numbers :
            { tcp = { destinationPort = { number = p } } } if !contains(o.ports, p)
          ]
        }]
      }
    },
  )
}
