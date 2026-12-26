# Credentials are read ephemerally, so no state holds them (ADR-0046).
# vault_generic_secret on the data path, because secret/viktor holds a null
# value that ephemeral vault_kv_secret_v2 cannot read (docs/agents/terraform.md).
ephemeral "vault_generic_secret" "viktor" {
  path = "secret/data/viktor"
}

ephemeral "vault_kv_secret_v2" "breakglass" {
  mount = "secret"
  name  = "breakglass"
}

locals {
  oci_creds = jsondecode(ephemeral.vault_generic_secret.viktor.data_json)
}

provider "oci" {
  tenancy_ocid = local.oci_creds["oci_tenancy_ocid"]
  user_ocid    = local.oci_creds["oci_user_ocid"]
  fingerprint  = local.oci_creds["oci_api_key_fingerprint"]
  private_key  = local.oci_creds["oci_api_private_key"]
  region       = "eu-frankfurt-1"
}

# Viktor's tailscale.com tailnet ("-" = the tailnet the key belongs to). The
# API key lives 90 days (this one expires 2027-03-26); a new one goes into the
# same Vault field. Only applies need it: nothing at runtime does.
provider "tailscale" {
  api_key = ephemeral.vault_kv_secret_v2.breakglass.data["tailscale_api_token"]
  tailnet = "-"
}
