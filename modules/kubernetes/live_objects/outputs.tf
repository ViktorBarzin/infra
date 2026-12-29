output "objects" {
  description = "Resource name => list of its objects in every namespace."
  value       = { for r, d in data.external.list : r => jsondecode(d.result.items) }
}
