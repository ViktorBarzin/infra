variable "mount" {
  description = "KV v2 mount."
  type        = string
  default     = "secret"
}

variable "path" {
  description = "Secret path under the mount, such as platform."
  type        = string
}

variable "field" {
  description = "The one field to read. It must hold a string; a JSON document stays a string for the caller to jsondecode."
  type        = string
}
