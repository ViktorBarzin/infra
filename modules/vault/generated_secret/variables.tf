variable "path" {
  description = "KV v2 path under the secret/ mount, such as generated/eurooffice/jwt. One call owns the whole path: a write replaces every key in it."
  type        = string
  validation {
    condition     = can(regex("^generated/[a-z0-9][a-z0-9._-]*(/[a-z0-9][a-z0-9._-]*)*$", var.path))
    error_message = "path must start with generated/ (the only prefix the ci and terraform-state policies may write) and use lower-case segments."
  }
}

variable "keys" {
  description = "One entry per key to generate. The fields are those of random_password."
  type = map(object({
    length           = optional(number, 32)
    special          = optional(bool, false)
    upper            = optional(bool, true)
    lower            = optional(bool, true)
    numeric          = optional(bool, true)
    override_special = optional(string)
  }))
  validation {
    condition     = length(var.keys) > 0
    error_message = "keys must name at least one key."
  }
}

variable "wo_version" {
  description = "Version of the generated values. Bump it to rotate every key of the path; keep it the same to write nothing."
  type        = number
  default     = 1
}

variable "seed" {
  description = "Migration mode: the current values (an existing random_password's .result), keyed like var.keys. Apply once with them, then remove the seed and the old random_password and keep wo_version."
  type        = map(string)
  sensitive   = true
  default     = null
}

variable "external_secret" {
  description = <<-EOT
    Copies the path into a Secret through the vault-kv ClusterSecretStore.
    adopt = false writes the shadow Secret <name>-eso-check, to compare with
    the Secret it will replace; adopt = true writes <name> itself and takes
    over a Secret that has no ownerReference. template_data adds ESO
    template keys (engine v2) next to the generated ones.
  EOT
  type = object({
    namespace        = string
    name             = string
    adopt            = optional(bool, true)
    type             = optional(string, "Opaque")
    labels           = optional(map(string), {})
    annotations      = optional(map(string), {})
    template_data    = optional(map(string), {})
    refresh_interval = optional(string, "1h")
  })
  default = null
}
