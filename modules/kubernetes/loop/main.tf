# Loop (ADR-0069, GLOSSARY.md "Periodic work"): periodic tasks that run on
# supercronic inside a long-running pod instead of a CronJob that starts a pod
# per run. This module creates nothing. It renders the crontab and returns the
# values a pod spec needs, because Terraform cannot splice blocks into a
# caller's kubernetes_deployment. The caller copies the fixed block shape in
# README.md. One Loop per pod: the container name and metrics port are fixed.

variable "tasks" {
  description = "Task name => { schedule, command }. The name becomes the `task` label on the supercronic_* metrics and in LoopTaskFailing. schedule is cron syntax in UTC (5 fields; 6 or 7 with seconds and years). command is one shell command run with /bin/sh -c in the Loop container."
  type = map(object({
    schedule = string
    command  = string
  }))

  validation {
    condition     = length(var.tasks) > 0
    error_message = "A Loop needs at least one task."
  }
  validation {
    condition     = alltrue([for name in keys(var.tasks) : can(regex("^[a-z0-9][a-z0-9-]{0,62}$", name))])
    error_message = "Task names are lowercase letters, digits and dashes (a Prometheus label value and a shell word)."
  }
  validation {
    condition     = alltrue([for t in values(var.tasks) : can(regex("^(@[a-z]+|[^\\s]+( [^\\s]+){4,6})$", t.schedule))])
    error_message = "schedule is 5 to 7 space-separated cron fields, or a @ shorthand such as @hourly."
  }
  validation {
    condition     = alltrue([for t in values(var.tasks) : trimspace(t.command) != "" && !strcontains(t.command, "\n")])
    error_message = "command is one non-empty line."
  }
}

locals {
  # images/loop, built by .github/workflows/build-loop.yml. Private package:
  # the namespace must be in ghcr_private_namespaces
  # (stacks/kyverno/modules/kyverno/ghcr-credentials.tf). Renovate moves the
  # digest when a build pushes a new :latest.
  image = "ghcr.io/viktorbarzin/loop:latest@sha256:cb2134655e2512331c2704658e27c029cd8f9305efb3f2e5e4be252d63276ba7"

  # LOOP_TASK=<name> in front of each command: supercronic labels its metrics
  # with the whole command line, and the `loops` scrape job in
  # stacks/monitoring copies <name> into a short `task` label. The task also
  # sees its own name in $LOOP_TASK.
  crontab = join("\n", [
    for name, t in var.tasks : "${t.schedule} LOOP_TASK=${name} ${t.command}"
  ])
}

output "init" {
  description = "The init container: name, image and args. Its entrypoint copies supercronic and the crontab into the Loop volume and checks the crontab."
  value = {
    name  = "loop-install"
    image = local.image
    args  = [local.crontab]
  }
}

output "container_name" {
  description = "The Loop container's name. LoopDown finds Loops by it."
  value       = "loop"
}

output "command" {
  description = "The Loop container's command: supercronic with its metrics on the metrics port."
  value       = ["/loop/supercronic", "-prometheus-listen-address", "0.0.0.0:9746", "/loop/crontab"]
}

output "port" {
  description = "The metrics port. The `loops` scrape job keeps pod ports named loop-metrics."
  value = {
    name   = "loop-metrics"
    number = 9746
  }
}

output "volume" {
  description = "The emptyDir both containers mount at mount_path."
  value       = "loop"
}

output "mount_path" {
  description = "Where the Loop volume is mounted. loop-install writes here."
  value       = "/loop"
}

output "image_pull_secret" {
  description = "The pull secret the pod needs for the private loop image."
  value       = "ghcr-credentials"
}

output "crontab" {
  description = "The rendered crontab, for review in plans."
  value       = local.crontab
}
