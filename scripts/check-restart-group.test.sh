#!/usr/bin/env bash
# Tests for scripts/check-restart-group.sh (ADR-0066): each case writes a
# throwaway stacks/ tree and compares the check's report and exit code.
#
#   bash scripts/check-restart-group.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CHECK="$HERE/check-restart-group.sh"

fails=0 passes=0
ok() { passes=$((passes + 1)); echo "ok   $1"; }
bad() { fails=$((fails + 1)); echo "FAIL $1"; [ $# -gt 1 ] && printf '     %s\n' "${@:2}"; }
eq() { # name want got
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want: $2" "got:  $3"; fi
}

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

run() { # root -> sets out, rc
  out=$(cd "$1" && bash "$CHECK" 2>&1)
  rc=$?
}

# --- a tree that breaks every rule once, among cases that must pass ---------
B="$T/bad"
mkdir -p "$B/stacks/app" "$B/modules/kubernetes/m" "$B/stacks/sys"
cat >"$B/stacks/app/main.tf" <<'EOF'
locals {
  rg = local.restart_groups.nice_to_have
}

resource "kubernetes_namespace" "app" {
  metadata {
    name = "app"
    labels = {
      "restart-group" = "3-nice-to-have"
    }
  }
}

# A comment is not a label: "restart-group" = "1-critical"
resource "kubernetes_deployment" "classed" {
  metadata {
    namespace = kubernetes_namespace.app.metadata[0].name
  }
  spec {
    template {
      spec {
        priority_class_name = local.rg.class
        container {
          # a } in a comment and a "}" in a string do not end the block
          args = ["}", "${join("}", [])}"]
          command = [<<-EOT
            if true; then { echo; } fi
            priority_class_name = "critical"
          EOT
          ]
        }
      }
    }
  }
}

resource "kubernetes_deployment_v1" "unclassed" {
  metadata {
    namespace = "app"
  }
  spec {
    template {
      spec {
        container { name = "{" } # an open brace in a string must not swallow the next resource
      }
    }
  }
}

resource "kubernetes_cron_job_v1" "literal" {
  metadata {
    namespace = "app"
  }
  spec {
    job_template {
      spec {
        template {
          spec {
            priority_class_name = "critical"
          }
        }
      }
    }
  }
}

resource "kubernetes_daemon_set_v1" "system" {
  metadata {
    namespace = "app"
  }
  spec {
    template {
      spec {
        priority_class_name = "system-node-critical"
      }
    }
  }
}

resource "kubernetes_job_v1" "job" { # Jobs stay on Kyverno
  metadata {
    namespace = "app"
  }
  spec {
    template {
      spec {}
    }
  }
}

resource "kubernetes_stateful_set_v1" "excused" { # restart-group-lint: ignore third-party pod, class set by its operator
  metadata {
    namespace = "app"
  }
  spec {
    template {
      spec {}
    }
  }
}

resource "kubernetes_daemonset" "no_reason" { # restart-group-lint: ignore
  metadata {
    namespace = "app"
  }
  spec {
    template {
      spec {}
    }
  }
}
EOF
cat >"$B/modules/kubernetes/m/main.tf" <<'EOF'
resource "helm_release" "x" {
  values = [yamlencode({ priorityClassName = "user-facing" })]
}
resource "kubernetes_namespace" "m" {
  metadata {
    labels = { tier = "4-aux", "restart-group" = "2-user-facing" }
  }
}
EOF
cat >"$B/stacks/sys/main.tf" <<'EOF'
locals {
  namespace = "kube-system"
}
resource "kubernetes_daemon_set_v1" "node_local" {
  metadata {
    namespace = local.namespace
  }
  spec {
    template {
      spec {}
    }
  }
}
resource "kubernetes_cron_job_v1" "reaper" {
  metadata {
    namespace = "kube-system"
  }
  spec {}
}
EOF
# Not .tf, not scanned.
printf '"restart-group" = "1-critical"\n' >"$B/stacks/app/notes.md"

want="modules/kubernetes/m/main.tf:2: priorityClassName is the literal \"user-facing\"; take the class from local.restart_groups.<entry>.class (only system-* classes may be literals)
modules/kubernetes/m/main.tf:6: \"restart-group\" label is a literal; merge local.restart_groups.<entry>.ns_labels instead
stacks/app/main.tf:9: \"restart-group\" label is a literal; merge local.restart_groups.<entry>.ns_labels instead
stacks/app/main.tf:37: kubernetes_deployment_v1.unclassed has no priority_class_name; set it from local.restart_groups.<entry>.class, or add '# restart-group-lint: ignore <reason>' to this line
stacks/app/main.tf:59: priority_class_name is the literal \"critical\"; take the class from local.restart_groups.<entry>.class (only system-* classes may be literals)
stacks/app/main.tf:102: kubernetes_daemonset.no_reason has no priority_class_name; set it from local.restart_groups.<entry>.class, or add '# restart-group-lint: ignore <reason>' to this line
6 problems: pod templates name their PriorityClass from local.restart_groups (ADR-0066)"
run "$B"
eq "reports each violation with file:line, and nothing else" "$want" "$out"
eq "exits 1 on violations" "1" "$rc"

# --- a clean tree ----------------------------------------------------------
G="$T/good"
mkdir -p "$G/stacks/app"
cat >"$G/stacks/app/main.tf" <<'EOF'
locals {
  rg = local.restart_groups.user_facing
}
resource "kubernetes_namespace" "app" {
  metadata {
    labels      = merge({ tier = local.tiers.edge }, local.rg.ns_labels)
    annotations = local.rg.ns_annotations
  }
}
resource "kubernetes_deployment" "app" {
  spec {
    template {
      spec {
        priority_class_name = var.gpu ? local.rg.gpu_class : local.rg.class
      }
    }
  }
}
EOF
run "$G"
eq "clean tree prints nothing" "" "$out"
eq "clean tree exits 0" "0" "$rc"

# --- generated tiers.tf is not the repo's -------------------------------------
printf 'locals {\n  x = { "restart-group" = "1-critical" }\n}\n' >"$G/stacks/app/tiers.tf"
run "$G"
eq "a stack's generated tiers.tf is skipped" "0" "$rc"

echo "$passes passed, $fails failed"
[ "$fails" -eq 0 ]
