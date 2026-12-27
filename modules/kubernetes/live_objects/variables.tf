variable "kube_config_path" {
  description = "The stack's kubeconfig (var.kube_config_path, which terragrunt.hcl sets)."
  type        = string
}

variable "resources" {
  description = "Resource names for kubectl get, fully qualified, such as ingresses.networking.k8s.io or ingressroutes.traefik.io."
  type        = list(string)
}
