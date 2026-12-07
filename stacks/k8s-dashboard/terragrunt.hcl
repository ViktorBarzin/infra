include "root" {
  path = find_in_parent_folders()
}

dependency "platform" {
  config_path  = "../platform"
  skip_outputs = true
}

# The token injector reads the k8s-user-roles ConfigMap and the owners'
# dashboard token Secrets, which the rbac stack writes.
dependency "rbac" {
  config_path  = "../rbac"
  skip_outputs = true
}
