# The lists in lists.tf, for the stacks that build on them (BD14). A stack
# calls this module and sets locals of the same names, so a test can copy
# lists.tf in place of that call.

output "cloud_homelab_services" {
  description = "Homelab Services, name => entry (kind, destinations, env, credentials, and tailnet or nfs)."
  value       = local.cloud_homelab_services
}

output "cloud_grantable_vault_paths" {
  description = "Vault paths under secret/ a vault Grant may copy keys from, path => description."
  value       = local.cloud_grantable_vault_paths
}

output "cloud_grantable_vault_roles" {
  description = "Vault Kubernetes auth roles a vaultRole Grant may use, name => role bound to one Project and Service."
  value       = local.cloud_grantable_vault_roles
}

output "cloud_vault" {
  description = "Vault's address and the destination vaultRole pods reach it at."
  value       = local.cloud_vault
}

output "cloud_grantable_cluster_roles" {
  description = "ClusterRoles a clusterRead Grant may bind, name => description and API server destination."
  value       = local.cloud_grantable_cluster_roles
}

output "cloud_lan" {
  description = "LAN inbound: the cloud-lan pool's addresses and the source nets that may connect."
  value       = local.cloud_lan
}

output "cloud_zones" {
  description = "Custom zones, zone => zoneId, tunnel and dnsOnlyCertificate. Never the base domain zone."
  value       = local.cloud_zones
}

output "cloud_dns_only_hosts" {
  description = "Base domain hosts infra makes a non-proxied record for."
  value       = local.cloud_dns_only_hosts
}

output "cloud_home" {
  description = "The home IPv4 and IPv6 addresses DNS-only records point at."
  value       = local.cloud_home
}

output "cloud_gpu" {
  description = "The GPU Cloud pods may use: runtime class, node selector, tolerations, resources and memory budget."
  value       = local.cloud_gpu
}

output "cloud_nfs_server" {
  description = "The NFS server every nfs entry names (config.tfvars nfs_server)."
  value       = local.cloud_nfs_server
}

output "json" {
  description = "The Homelab Service list Cloud reads (homelab-services.json, version 1)."
  value       = local.cloud_homelab_services_json
}
