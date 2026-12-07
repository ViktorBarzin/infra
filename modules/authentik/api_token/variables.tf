variable "identifier" {
  description = "Token identifier, unique in Authentik. Also the lookup key in the API path."
  type        = string
}

variable "user" {
  description = "Primary key of the user that owns the token (authentik_user.<x>.id)."
  type        = string
}

variable "intent" {
  description = "Token intent: api, app_password, ..."
  type        = string
  default     = "api"
}

variable "description" {
  description = "Token description shown in the admin UI."
  type        = string
  default     = ""
}

variable "retrieve_key" {
  description = "Copy the key to Vault (outputs vault_path, vault_field). Off for tokens nothing here consumes, such as an app password."
  type        = bool
  default     = true
}

variable "authentik_url" {
  description = "Base URL of the Authentik API."
  type        = string
  default     = "https://authentik.viktorbarzin.me/api/v3"
}

variable "vault_path" {
  description = "Path under the secret/ mount the key is written to. One token owns the whole path: the write replaces every field in it. Default generated/authentik/tokens/<identifier>."
  type        = string
  default     = null
}

variable "vault_field" {
  description = "Field name of the key at vault_path."
  type        = string
  default     = "key"
}
