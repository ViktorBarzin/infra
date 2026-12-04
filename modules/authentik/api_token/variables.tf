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
  description = "Read the key back (output `key`). Off for tokens nothing here consumes, such as an app password."
  type        = bool
  default     = true
}

variable "authentik_url" {
  description = "Base URL of the Authentik API."
  type        = string
  default     = "https://authentik.viktorbarzin.me/api/v3"
}
