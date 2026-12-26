# Break-glass host on Oracle Cloud Always-Free: Claude Code and a T3 server
# outside Sofia that reach the home LAN over Viktor's tailscale.com tailnet.
# Plan: docs/plans/2026-12-26-home-resilience.md ("The way in").
# Runbook: docs/runbooks/breakglass-host.md.
#
# Modelled on stacks/backup-mx (mx2). The VM is cattle: this stack plus
# cloud-init.yaml.tftpl rebuild it. cloud-init runs on first boot only and
# metadata is in ignore_changes, so a template edit changes nothing live until
# a rebuild (runbook, "Rebuild").
#
# Cost: the tenancy is FREE_TIER with no payment method, so it cannot bill.
# E2.1.Micro is Always-Free; the tenancy's limit is 2, in AD-3 only, and mx2
# holds the other one (checked 2026-12-26: limit 2, used 1, available 1).
# The one free reserved public IP is mx2's, so this VM has an ephemeral one.

# Residual secrets for cloud-init, one field each (ADR-0046). OCI returns
# user_data on every read, so the state holds them in any case; sensitive()
# keeps them out of plan output. All of them live in Vault secret/breakglass.
module "vault_field" {
  source = "../../modules/vault/kv_field"
  for_each = {
    tenancy_ocid         = { path = "viktor", field = "oci_tenancy_ocid" }
    viktor_ssh_keys      = { path = "breakglass", field = "viktor_ssh_public_keys" }
    vm_admin_ssh_pubkey  = { path = "breakglass", field = "vm_admin_ssh_public_key" }
    pve_root_ssh_key     = { path = "breakglass", field = "pve_root_ssh_private_key" }
    pve_selftest_ssh_key = { path = "breakglass", field = "pve_selftest_ssh_private_key" }
    router_root_ssh_key  = { path = "breakglass", field = "router_root_ssh_private_key" }
    pi_ssh_key           = { path = "breakglass", field = "pi_ssh_private_key" }
    idrac_username       = { path = "breakglass", field = "idrac_username" }
    idrac_password       = { path = "breakglass", field = "idrac_password" }
    selftest_gatus_token = { path = "breakglass", field = "selftest_gatus_token" }
    claude_oauth_token   = { path = "breakglass", field = "claude_oauth_token" }
  }
  path  = each.value.path
  field = each.value.field
}

locals {
  vault        = { for k, m in module.vault_field : k => sensitive(m.value) }
  tenancy_ocid = local.vault.tenancy_ocid
  # 10.98/24: next to mx2's 10.99/24; collides with nothing at home.
  vcn_cidr = "10.98.0.0/24"
}

data "oci_identity_availability_domains" "ads" {
  compartment_id = local.tenancy_ocid
}

locals {
  # E2.1.Micro capacity exists only in AD-3 of this tenancy (as for mx2).
  availability_domain = data.oci_identity_availability_domains.ads.availability_domains[2].name
}

resource "oci_core_vcn" "breakglass" {
  compartment_id = local.tenancy_ocid
  cidr_blocks    = [local.vcn_cidr]
  display_name   = "breakglass"
  dns_label      = "breakglass"
}

resource "oci_core_internet_gateway" "breakglass" {
  compartment_id = local.tenancy_ocid
  vcn_id         = oci_core_vcn.breakglass.id
  display_name   = "breakglass-igw"
}

resource "oci_core_default_route_table" "breakglass" {
  manage_default_resource_id = oci_core_vcn.breakglass.default_route_table_id
  route_rules {
    destination       = "0.0.0.0/0"
    network_entity_id = oci_core_internet_gateway.breakglass.id
  }
}

# Nothing listens to the internet. Tailscale needs no ingress rule: its UDP
# is outbound-initiated and the security list is stateful (DERP fallback is
# outbound 443). T3 is on the tailnet only (Tailscale Serve).
resource "oci_core_security_list" "breakglass" {
  compartment_id = local.tenancy_ocid
  vcn_id         = oci_core_vcn.breakglass.id
  display_name   = "breakglass"

  # Admin SSH from the homelab WAN /32 only, key-only. The devvm, where infra
  # sessions run, is not on the tailscale.com tailnet, so without this rule
  # nothing but Viktor's own devices could repair the VM. It is the same rule
  # mx2 carries. When home is down this rule is dead and the tailnet is the
  # way in; the OCI console restart is the last resort (runbook).
  ingress_security_rules {
    protocol = "6"
    source   = "${var.public_ip}/32"
    tcp_options {
      min = 22
      max = 22
    }
  }
  # Path MTU discovery.
  ingress_security_rules {
    protocol = "1"
    source   = "0.0.0.0/0"
    icmp_options {
      type = 3
      code = 4
    }
  }
  egress_security_rules {
    protocol    = "all"
    destination = "0.0.0.0/0"
  }
}

resource "oci_core_subnet" "breakglass" {
  compartment_id             = local.tenancy_ocid
  vcn_id                     = oci_core_vcn.breakglass.id
  cidr_block                 = local.vcn_cidr
  display_name               = "breakglass"
  dns_label                  = "bg"
  route_table_id             = oci_core_vcn.breakglass.default_route_table_id
  security_list_ids          = [oci_core_security_list.breakglass.id]
  prohibit_public_ip_on_vnic = false
}

data "oci_core_images" "ubuntu" {
  compartment_id           = local.tenancy_ocid
  operating_system         = "Canonical Ubuntu"
  operating_system_version = "24.04"
  shape                    = "VM.Standard.E2.1.Micro"
  sort_by                  = "TIMECREATED"
  sort_order               = "DESC"
}

resource "oci_core_instance" "breakglass" {
  availability_domain = local.availability_domain
  compartment_id      = local.tenancy_ocid
  display_name        = "breakglass"
  shape               = "VM.Standard.E2.1.Micro"

  source_details {
    source_type = "image"
    source_id   = data.oci_core_images.ubuntu.images[0].id
  }

  create_vnic_details {
    subnet_id      = oci_core_subnet.breakglass.id
    hostname_label = "breakglass"
    # Ephemeral: the tenancy's one free reserved IP is mx2's. Nothing is keyed
    # on this address; the tailnet finds the node by key.
    assign_public_ip = true
  }

  metadata = {
    ssh_authorized_keys = local.vault.vm_admin_ssh_pubkey
    # gzip: OCI caps metadata at 32 KB.
    user_data = base64gzip(templatefile("${path.module}/cloud-init.yaml.tftpl", {
      vm_admin_ssh_pubkey  = trimspace(local.vault.vm_admin_ssh_pubkey)
      viktor_ssh_keys      = compact(split("\n", local.vault.viktor_ssh_keys))
      tailscale_authkey    = tailscale_tailnet_key.vm.key
      pve_root_ssh_key     = local.vault.pve_root_ssh_key
      pve_selftest_ssh_key = local.vault.pve_selftest_ssh_key
      router_root_ssh_key  = local.vault.router_root_ssh_key
      pi_ssh_key           = local.vault.pi_ssh_key
      idrac_username       = local.vault.idrac_username
      idrac_password       = local.vault.idrac_password
      selftest_gatus_token = local.vault.selftest_gatus_token
      claude_oauth_token   = local.vault.claude_oauth_token
    }))
  }

  lifecycle {
    # source_id follows the newest Ubuntu build and the auth key is single-use:
    # neither may replace the instance silently. A rebuild is deliberate
    # (runbook).
    ignore_changes = [source_details, metadata]
  }

  # The policy and Serve HTTPS must exist before the node joins.
  depends_on = [tailscale_acl.policy, tailscale_tailnet_settings.settings]
}

output "breakglass_public_ip" {
  description = "Ephemeral public IP. Only the homelab WAN may SSH to it."
  value       = oci_core_instance.breakglass.public_ip
}
