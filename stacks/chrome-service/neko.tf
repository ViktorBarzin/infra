# The shared neko setup (modules/kubernetes/neko_web): the phone layer the
# neko-client initContainer patches into neko's web client, the input-helper
# sidecar, the no-cache middleware on the browser's Ingress, and the neko
# settings and capture pipeline the neko container uses. The proxy browsers use
# the same module (stacks/proxy/neko.tf).
module "neko_web" {
  source    = "../../modules/kubernetes/neko_web"
  namespace = kubernetes_namespace.chrome_service.metadata[0].name
  title     = "Chrome"
  labels    = local.labels
}
