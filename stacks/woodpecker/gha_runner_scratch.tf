# Memory-backed scratch for the homelab fallback runner (.woodpecker/gha-runner.yml).
# Viktor asked on 2026-12-27 to take CI build scratch off the disks of the
# Sofia R730, to cut their IO.
#
# Measured on a warm tatkovagradina build (2026-12-27 00:54 UTC, job 190 s):
#   - the runner's work folder (checkout, node_modules, bun, build output)
#     sat in the run-jobs container's own layer on k8s-node4's root disk
#     (sdc, the disk etcd shares): 52,729 write IOs and 981 MiB from that one
#     pod, which took node4's root LV from 44 to 147 writes/s over the
#     pipeline and to 470 writes/s during install and build. The layer grew
#     by 964 MB: the work folder (858 MB) and bun's install cache in ~/.bun,
#     whose files node_modules hardlinks. gha-runner.yml points the package
#     caches into the work folder, so both stay in this emptyDir;
#   - Docker-in-Docker wrote 1 MB: app builds send images to buildkitd. It
#     matters for workflows with a service container (postgres), whose image
#     and data then sat on the pipeline volume on sdd;
#   - the run-jobs process peak was 1,716 MiB RSS.
#
# Woodpecker's Kubernetes backend mounts only PVCs (v3.19.0,
# pipeline/backend/kubernetes/pod.go), so this policy adds the emptyDirs at
# pod admission, the same way repo-accounts.tf sets the ServiceAccount. The
# work folder keeps its default path: moving it broke actions/checkout and
# actions/cache restores on 2026-12-26 (docs/architecture/ci-cd.md). Only
# pods of the repos in gha_runner_repo_ids whose step is one of these match; the repo-id and step labels are set by Woodpecker and a
# pipeline cannot override them. Both step names exist only in gha-runner.yml.
#
# A memory emptyDir counts toward its container's memory limit, so
# gha-runner.yml sizes each limit as the process peak plus sizeLimit, and
# each request as the process baseline plus the scratch a build really fills.
# The policy fails open: with Kyverno down the runner works in its own layer
# again and Docker-in-Docker on the image's /var/lib/docker volume, both on
# node4's root disk, and builds still pass.
locals {
  # Woodpecker repos that run gha-runner.yml: 1 (infra's GitHub mirror) until
  # the ci-route cut-over, and 621 (viktor/gha-runner), which the ci-route
  # service starts. Repo 1 leaves this list with infra's copy of the file.
  gha_runner_repo_ids = ["1", "621"]
  gha_runner_scratch = {
    # 4.7x the 858 MB measured (cache included, as hardlinks); the folder
    # starts empty for every job.
    "run-jobs" = { path = "/home/runner/_work", size = "4Gi" }
    # Images and data of service containers (postgres:18 is about 450 MB
    # unpacked); empty for builds that only push to buildkitd.
    "docker" = { path = "/var/lib/docker", size = "4Gi" }
  }
}

resource "kubectl_manifest" "gha_runner_scratch" {
  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "MutatingPolicy"
    metadata = {
      name = "woodpecker-gha-runner-memory-scratch"
      annotations = {
        "policies.kyverno.io/title"       = "Woodpecker gha-runner memory scratch"
        "policies.kyverno.io/description" = "Give the gha-runner pipeline's run-jobs and docker pods a memory emptyDir for their scratch (stacks/woodpecker/gha_runner_scratch.tf)."
      }
    }
    spec = {
      failurePolicy = "Ignore"
      autogen       = { podControllers = { controllers = [] } }
      matchConstraints = {
        namespaceSelector = {
          matchLabels = { "kubernetes.io/metadata.name" = kubernetes_namespace.woodpecker.metadata[0].name }
        }
        objectSelector = {
          matchExpressions = [{
            key      = "woodpecker-ci.org/repo-id"
            operator = "In"
            values   = local.gha_runner_repo_ids
          }]
        }
        resourceRules = [{
          apiGroups   = [""]
          apiVersions = ["v1"]
          operations  = ["CREATE"]
          resources   = ["pods"]
        }]
      }
      matchConditions = [{
        name       = "gha-runner-step"
        expression = "'woodpecker-ci.org/step' in object.metadata.labels && object.metadata.labels['woodpecker-ci.org/step'] in ${jsonencode(keys(local.gha_runner_scratch))}"
      }]
      variables = [{
        name       = "scratch"
        expression = "${jsonencode(local.gha_runner_scratch)}[object.metadata.labels['woodpecker-ci.org/step']]"
      }]
      mutations = [{
        patchType = "ApplyConfiguration"
        applyConfiguration = {
          expression = <<-EOT
            Object{spec: Object.spec{
              volumes: [Object.spec.volumes{
                name: "ci-scratch",
                emptyDir: Object.spec.volumes.emptyDir{medium: "Memory", sizeLimit: variables.scratch.size}
              }],
              containers: [Object.spec.containers{
                name: object.spec.containers[0].name,
                volumeMounts: [Object.spec.containers.volumeMounts{name: "ci-scratch", mountPath: variables.scratch.path}]
              }]
            }}
          EOT
        }
      }]
    }
  })
}
