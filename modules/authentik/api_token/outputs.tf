output "key" {
  description = "The token key. Null when retrieve_key is false."
  value       = var.retrieve_key ? jsondecode(data.http.key[0].response_body).key : null
  sensitive   = true
}

output "identifier" {
  value = var.identifier
}
