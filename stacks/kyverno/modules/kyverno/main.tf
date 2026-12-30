# The namespace's entry of local.restart_groups (root terragrunt.hcl): its
# restart-group label and its pods' PriorityClass.
variable "restart_group" {
  type = object({
    group          = string
    class          = string
    gpu_class      = string
    hub            = bool
    ns_labels      = map(string)
    ns_annotations = map(string)
  })
}

resource "kubernetes_namespace" "kyverno" {
  metadata {
    name = "kyverno"
    labels = merge({
      "istio-injection" = "disabled"
    }, var.restart_group.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "helm_release" "kyverno" {
  namespace        = kubernetes_namespace.kyverno.metadata[0].name
  create_namespace = false
  name             = "kyverno"
  atomic           = true
  cleanup_on_fail  = true
  # The default 300s covers the three controller rollouts plus the
  # kyverno-migrate-resources post-upgrade hook only on a quiet cluster. On
  # 2026-10-19 the hook pod waited ~2 min for its sandbox and 2m27s for its
  # image on a busy node, ran for 9s, and helm timed out at 5m33s, so atomic
  # rolled a values-only change back.
  timeout = 900

  repository = "https://kyverno.github.io/kyverno/"
  chart      = "kyverno"
  # Stepped upgrade to clear the k8s-1.35 compat-gate block (kyverno <=1.34 -> 1.35).
  # 3.6.1 (app 1.16) -> 3.7.2 (1.17) -> 3.8.1 (1.18, supports k8s 1.35), one minor at
  # a time per the kyverno upgrade guide (per-minor CRD notes). atomic=true rolls back
  # a failed rollout; forceFailurePolicyIgnore keeps admissions open if the webhook is
  # mid-roll. Each hop verified: 17 ClusterPolicies stay Ready + webhook responds.
  # 3.6.1->3.7.2 done 2026-06-21 (clean). 3.7.2 (1.17.2) -> 3.8.1 (1.18.1) done 2026-09-15.
  # 3.8.1 (1.18.1) -> 3.9.1 (1.19.1) on 2026-10-10: no values change; the rendered
  # diff only adds --excludeBootstrapResources=false / --maxGlobalContextEntries=0
  # (both defaults) and flags the kyverno.io/v1 ClusterPolicy and v2 CleanupPolicy
  # CRD versions deprecated. Kyverno 1.20 removes those types. On 2026-10-12 every
  # policy moved to the CEL types (policies/*.yaml, loaded by the kubectl_manifest
  # resources in this module), so nothing here uses kyverno.io/v1 or v2 any more.
  # Before 3.10: confirm `kubectl get cpol,ccleanpol,polex.kyverno.io -A` is empty.
  version = "3.10.0"

  values = [yamlencode({
    features = {
      # Each policy's own failurePolicy decides (2026-12-26, infra#338).
      # This flag used to force every webhook to Ignore, which also made
      # failurePolicy Fail on crowdsec-agent-idempotent-register do nothing.
      # Every Mutating/ValidatingPolicy sets failurePolicy explicitly: Ignore,
      # except that one, whose webhook covers only crowdsec agent and appsec
      # pods. A CEL policy without the field defaults to Fail, so a new
      # policy must set it. GeneratingPolicies are always Ignore in 1.20, and
      # Kyverno's own policy and exception webhooks were Fail all along.
      forceFailurePolicyIgnore = {
        enabled = false
      }
      # Generation label protection off (2026-12-26, infra#338). This
      # built-in webhook matches CREATE and UPDATE on */* of every object
      # labelled generate.kyverno.io/policy-name (about 721 objects, among
      # them the generated ResourceQuotas in 156 namespaces). Its failure
      # policy is Fail unless forceFailurePolicyIgnore is on, and pod
      # admission updates resourcequotas/status, so with Kyverno down pod
      # creation in those namespaces would fail. Turning it off lets the
      # global Ignore flag go. Cost, accepted by Viktor: nothing stops an
      # edit or removal of the generate labels on downstream objects.
      protectGenerationLabels = {
        enabled = false
      }
      # PolicyExceptions on (2026-10-10, software-currency design Phase 2).
      # The Trivy Operator node-collector needs hostPID, which
      # deny-host-namespaces blocks. A PolicyException scoped to those pods
      # (security-policies.tf) is narrower than adding trivy-system to the
      # shared exclude list, which would exempt the whole namespace from all
      # four pod-security policies. Exceptions are honoured only when they
      # live in the kyverno namespace, so creating one needs write access
      # there, not in the workload's namespace.
      policyExceptions = {
        enabled   = true
        namespace = "kyverno"
      }
      # Reporting features disabled (2026-06-12, etcd-load-reduction); the
      # reportsController itself is now disabled too (2026-06-28, see below).
      # policyReports were already off, so admission/aggregate/background generated
      # ephemeralreports + an hourly all-resource etcd re-scan for NO user-facing
      # output. Admission enforcement (deny-* policies) and mutation are
      # independent of reporting; policy violations surface via Loki->Slack. This
      # removes a steady-state etcd write/scan load (control-plane flap mitigation).
      policyReports = {
        enabled = false
      }
      admissionReports = {
        enabled = false
      }
      aggregateReports = {
        enabled = false
      }
      backgroundScan = {
        enabled = false
      }

      # Stop the controllers emitting ephemeralreports at all (2026-09-15).
      # The 2026-06-12 and 2026-06-28 changes turned off the report features
      # and the reports controller, but this block is separate: it builds the
      # --enableReporting flag, it defaults to every value on, and the
      # background controller was still running with
      # --enableReporting=validate,mutate,mutateExisting,imageVerify,generate.
      # Measured 2026-09-15: 1,121 clusterephemeralreports created every hour,
      # 26,904 a day, all labelled audit.kyverno.io/source=background-scan and
      # owned by a Namespace, from the generate-limitrange-by-tier and
      # generate-resourcequota-by-tier policies. With the reports controller
      # off nothing aggregates or reaps them, so they accumulate: a sweep on
      # 2026-09-13 took etcd from 504 MB to 123 MB and it was back to 488 MB
      # and 47,732 keys within 42 hours.
      #
      # Reports are still not consumed here (policyreports and
      # clusterpolicyreports are both empty; violations reach Slack through
      # Loki), and enforcement, mutation and generation do not depend on
      # reporting, so turn every producer off rather than run a controller to
      # clean up after them.
      reporting = {
        validate       = false
        mutate         = false
        mutateExisting = false
        imageVerify    = false
        generate       = false
      }
    }

    # Fully disable the reports controller (2026-06-28). The 2026-06-12 change
    # turned off the report *features* (policy/admission/aggregate/background) but
    # LEFT this controller running with its default --enableReporting +
    # --validatingAdmissionPolicyReports=true, so it kept emitting ephemeralreports.
    # The 2026-06-21 kyverno upgrade then produced a one-time pile of ~10.5k
    # cluster/namespaced ephemeralreports (~114MB in etcd) that nothing reaps
    # (aggregation off) — and listing that range starves etcd's fdatasync hard
    # enough to flap the apiserver (observed live 2026-06-28). Reports are not
    # consumed (violations surface via Loki->Slack), so disable the controller
    # outright; enforcement (deny-* policies) + mutation are independent of
    # it. Stale reports are cleared out-of-band (one-time, throttled).
    reportsController = {
      enabled = false
      resources = {
        limits = {
          memory = "512Mi"
        }
        requests = {
          cpu    = "100m"
          memory = "384Mi"
        }
      }
    }

    # Leader election. Kyverno derives all three timings from one flag:
    # lease = 6x, renew deadline = 5x, retry = 1x the retry period, default
    # 2s (12s/10s/2s). One slow etcd write on the shared pve HDD (sdc) used
    # to cost the lease, and the controller exits when it loses it:
    # background+cleanup 89 and admission 53 restarts in the 3 days to
    # 2026-10-19, so it went to 9s (54s/45s/9s) on 2026-10-19.
    # 30s since 2026-12-27 (Viktor, etcd write cut): lease 180s, renew
    # deadline 150s, renew every 30s, so the three leases write 0.1/s
    # instead of 0.33/s. client-go's rule holds: 180 > 150 > 30 x 1.2.
    # COST: Kyverno does not release its lease when a pod stops (seen at the
    # 2026-12-27 rollout: the old pods stayed holders until the lease ran
    # out), so after a crash, a node loss OR a rollout the new pod waits up
    # to 180s (was 54s) before it takes over. Until then the background
    # controller (generate and mutate-existing policies) and the cleanup
    # controller do nothing; the admission webhooks keep serving from both
    # replicas, as they do not need the lease. A container restarted inside
    # the same pod keeps its identity and takes the lease back at once.
    # kyverno-health renews every 10s on its own clock; no flag reaches it.
    # Priority class, set explicitly (2026-10-20). The kyverno namespace is
    # excluded from inject-priority-class-from-restart-group (Kyverno cannot be
    # the webhook that admits its own pods), so these pods ran at priority 0
    # and the scheduler preempted kyverno-admission-controller on k8s-node4 on
    # 2026-10-20.
    backgroundController = {
      priorityClassName = var.restart_group.class
      extraArgs         = { leaderElectionRetryPeriod = "30s" }
      resources = {
        # Bumped 2026-05-16 from 384Mi → 2Gi because the controller OOMKilled
        # while processing 176 UpdateRequests for the inject-keel-annotations
        # mutate-existing scan. With mutateExistingOnPolicyUpdate=true the
        # background controller needs significantly more memory during the
        # initial bulk scan.
        limits = {
          memory = "2Gi"
        }
        requests = {
          cpu    = "100m"
          memory = "256Mi"
        }
      }
    }

    cleanupController = {
      priorityClassName = var.restart_group.class
      extraArgs         = { leaderElectionRetryPeriod = "30s" }
      resources = {
        limits = {
          memory = "192Mi"
        }
        requests = {
          cpu    = "100m"
          memory = "192Mi"
        }
      }
    }

    admissionController = {
      replicas          = 2
      priorityClassName = var.restart_group.class

      updateStrategy = {
        type = "RollingUpdate"
        rollingUpdate = {
          maxSurge       = 0
          maxUnavailable = 1
        }
      }

      container = {
        extraArgs = { leaderElectionRetryPeriod = "30s" }
        # 512Mi since 2026-12-12. At 256Mi the working set (168-190Mi) left
        # too little room for its own file pages: each pod re-read them from
        # disk until killed with exit 137, about 37 GB a day of node-disk
        # reads and 10-12 restarts per pod in 3-5 days.
        resources = {
          limits = {
            memory = "512Mi"
          }
          requests = {
            cpu    = "100m"
            memory = "512Mi"
          }
        }
      }

      # Up to 10 min to start (chart default 20 x 6 s, about 2 min). That
      # budget killed it at 123 s while the disks were slow after a Cold start
      # (2026-12-26). Liveness starts once this passes.
      startupProbe = {
        httpGet = {
          path   = "/health/liveness"
          port   = 9443
          scheme = "HTTPS"
        }
        periodSeconds    = 10
        failureThreshold = 60
      }

      # More tolerant liveness probe — API server slowness shouldn't kill the pod
      livenessProbe = {
        httpGet = {
          path   = "/health/liveness"
          port   = 9443
          scheme = "HTTPS"
        }
        initialDelaySeconds = 15
        periodSeconds       = 30
        timeoutSeconds      = 5
        failureThreshold    = 4
        successThreshold    = 1
      }

      # Spread replicas across nodes for HA
      topologySpreadConstraints = [
        {
          maxSkew           = 1
          topologyKey       = "kubernetes.io/hostname"
          whenUnsatisfiable = "DoNotSchedule"
          labelSelector = {
            matchLabels = {
              "app.kubernetes.io/component" = "admission-controller"
              "app.kubernetes.io/instance"  = "kyverno"
            }
          }
        }
      ]
    }
  })]
}

# To unlabel all:
# kubectl label deployment,statefulset,daemonset --all-namespaces -l tier tier-
#
# Uses namespaceSelector to match tiers — no API call needed.
# One rule per tier so Kyverno resolves the tier value from its informer cache.
resource "kubectl_manifest" "mutate_tier_from_namespace" {
  yaml_body = templatefile("${path.module}/policies/sync-tier-label-from-namespace.yaml", { tiers = jsonencode(local.governance_tiers), exclude = jsonencode(["kube-system", "metallb-system"]) })

  # Kind changed from the kyverno.io ClusterPolicy types: create the CEL
  # policy before deleting the old one, so admission is never uncovered.
  lifecycle {
    create_before_destroy = true
  }
}

# resource "kubectl_manifest" "enforce_pod_tier_label" {
#   manifest = {
#     apiVersion = "kyverno.io/v1"
#     kind       = "ClusterPolicy"
#     metadata = {
#       name = "enforce-pod-tier-label"
#       annotations = {
#         "policies.kyverno.io/description" = "Rejects any pod that does not have a tier label."
#       }
#     }
#     spec = {
#       # 'Enforce' blocks the creation. 'Audit' just reports it.
#       validationFailureAction = "Enforce"
#       background              = true
#       rules = [
#         {
#           name = "check-for-tier-label"
#           match = {
#             any = [
#               {
#                 resources = {
#                   kinds = ["Pod"]
#                 }
#               }
#             ]
#           }
#           validate = {
#             message = "The label 'tier' is required for all pods in this cluster."
#             pattern = {
#               metadata = {
#                 labels = {
#                   "tier" = "?*" # The "?*" syntax means the value must not be empty
#                 }
#               }
#             }
#           }
#         }
#       ]
#     }
#   }
# }

# Every policy that Kyverno serves through an admission webhook must say its
# failurePolicy. Since 2026-12-26 (infra#338) Kyverno no longer forces every
# policy to Ignore, and an unset value means Fail, so a new policy that leaves
# it out would refuse its objects cluster-wide whenever Kyverno is down. Only
# crowdsec-agent-idempotent-register is meant to be Fail. A plan stops here
# instead.
resource "terraform_data" "policies_set_failure_policy" {
  input = sort(fileset("${path.module}/policies", "*.yaml"))

  lifecycle {
    precondition {
      condition = alltrue([
        for f in fileset("${path.module}/policies", "*.yaml") :
        !can(regex("(?m)^kind:\\s*(MutatingPolicy|ValidatingPolicy|ImageValidatingPolicy)\\s*$", file("${path.module}/policies/${f}")))
        || can(regex("(?m)^\\s+failurePolicy:\\s*(Ignore|Fail)\\s*$", file("${path.module}/policies/${f}")))
      ])
      error_message = "A Kyverno Mutating/Validating/ImageValidating policy under policies/ has no explicit failurePolicy. Set Ignore unless refusing its objects while Kyverno is down is the point (infra#338)."
    }
  }
}
