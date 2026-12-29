# Viktor's tailscale.com tailnet: the way in when Sofia's homelab is down.
# Plan: docs/plans/2026-12-26-home-resilience.md ("The way in").
# Runbook: docs/runbooks/breakglass-host.md.
#
# Three kinds of node and nothing else:
#   tag:breakglass    the OCI VM in this stack (Claude Code + T3)
#   tag:sofia-router  the Sofia Flint, subnet router for 192.168.1.0/24
#   tag:sofia-pi      rpi-sofia, the second way into the flat: its tailscaled
#                     leaves over the Vermont complex line, so it stays
#                     reachable when the Flint is down
#   autogroup:admin   Viktor's own devices (Mac, phone)
# Tagged nodes are owned by the tailnet, not a user, so their keys do not
# expire. The policy must be in place before any node advertises the route.

resource "tailscale_acl" "policy" {
  # Replaces the whole pre-Headscale policy (groups of gmail users, dnsvm,
  # pfsense) that the tailnet still carried on 2026-12-26.
  overwrite_existing_content = true

  acl = jsonencode({
    tagOwners = {
      "tag:breakglass"   = ["autogroup:admin"]
      "tag:sofia-router" = ["autogroup:admin"]
      "tag:sofia-pi"     = ["autogroup:admin"]
    }

    grants = [
      # The break-glass host reaches the home LAN through the router, and the
      # router itself.
      {
        src = ["tag:breakglass"]
        dst = ["192.168.1.0/24", "tag:sofia-router"]
        ip  = ["*"]
      },
      # ...and rpi-sofia over the complex line, from where it reaches the
      # home LAN when the router's routing or tailscale is down.
      {
        src = ["tag:breakglass"]
        dst = ["tag:sofia-pi"]
        ip  = ["*"]
      },
      # Viktor's devices reach the break-glass host: T3 over Tailscale Serve
      # HTTPS, and SSH.
      {
        src = ["autogroup:admin"]
        dst = ["tag:breakglass"]
        ip  = ["*"]
      },
    ]

    autoApprovers = {
      routes = {
        "192.168.1.0/24" = ["tag:sofia-router"]
      }
    }

    tests = [
      {
        src    = "tag:breakglass"
        accept = ["192.168.1.127:52222", "192.168.1.4:22", "192.168.1.1:22", "tag:sofia-router:22", "tag:sofia-pi:22"]
      },
      {
        # Nor has the Pi.
        src  = "tag:sofia-pi"
        deny = ["tag:breakglass:22", "tag:breakglass:443", "tag:sofia-router:22"]
      },
      {
        # The router has no business opening connections to anything.
        src  = "tag:sofia-router"
        deny = ["tag:breakglass:22", "tag:breakglass:443"]
      },
    ]
  })
}

# Tailscale Serve HTTPS, which `t3 serve --tailscale-serve` needs so the T3
# app (and the hosted web app on a phone) reaches the server over https.
resource "tailscale_tailnet_settings" "settings" {
  https_enabled = true
  # The admin console then warns that edits there are overwritten.
  acls_externally_managed_on = true
  acls_external_link         = "https://forgejo.viktorbarzin.me/viktor/infra/src/branch/master/stacks/breakglass/tailscale.tf"
}

# Pre-authorized, tagged, single-use, non-ephemeral keys. A single-use key is
# not recreated once used (recreate_if_invalid default), so applies stay
# quiet after the node joins. A rebuild of the VM replaces this key too:
# `-replace` both (runbook). They expire unused after 90 days.
resource "tailscale_tailnet_key" "vm" {
  description   = "breakglass VM"
  reusable      = false
  ephemeral     = false
  preauthorized = true
  tags          = ["tag:breakglass"]
  depends_on    = [tailscale_acl.policy]
}

# The router's key. Its value goes to Vault secret/breakglass
# sofia_router_authkey (vault kv patch, runbook), where the router setup reads
# it.
resource "tailscale_tailnet_key" "sofia_router" {
  description   = "sofia router"
  reusable      = false
  ephemeral     = false
  preauthorized = true
  tags          = ["tag:sofia-router"]
  depends_on    = [tailscale_acl.policy]
}

output "sofia_router_authkey" {
  description = "Single-use auth key for the Sofia router (tag:sofia-router). Copied into Vault secret/breakglass sofia_router_authkey."
  value       = tailscale_tailnet_key.sofia_router.key
  sensitive   = true
}

# rpi-sofia's key. Its value goes to Vault secret/breakglass sofia_pi_authkey,
# where playbooks/rpi-sofia-netmap.yml ("break-glass path") reads it.
resource "tailscale_tailnet_key" "sofia_pi" {
  description   = "sofia pi"
  reusable      = false
  ephemeral     = false
  preauthorized = true
  tags          = ["tag:sofia-pi"]
  depends_on    = [tailscale_acl.policy]
}

output "sofia_pi_authkey" {
  description = "Single-use auth key for rpi-sofia (tag:sofia-pi). Copied into Vault secret/breakglass sofia_pi_authkey."
  value       = tailscale_tailnet_key.sofia_pi.key
  sensitive   = true
}
