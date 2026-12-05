# Error reports with no manual step (docs/plans/2026-12-05-zero-setup-error-reports.md).
#
# Once per name and host, terraform_data makes the GlitchTip projects <name>
# (browser) and <name>-server in org viktor, with a key each, and writes their
# DSNs to Vault secret/glitchtip:
#   dsn_<name>         https://<key>@<host>/_t/x/<id>  (the Ingest path on the app's own host)
#   dsn_<name>_server  http://<key>@glitchtip.glitchtip.svc.cluster.local/<id>
# Both are get-or-create, so an app that already has projects keeps its DSNs.
# Plans never call GlitchTip; only this create (or a name or host change) does.
#
# The DSNs reach the pod through their own ExternalSecret, <name>-errors. ESO
# fails a whole Secret when one property is missing, so they stay out of
# <name>-auth, and the env reads them as optional: a missing DSN never stops
# the app. Reloader restarts pods only when a Secret changes, not when it is
# created, so the Deployment waits for this ExternalSecret to be Ready.

locals {
  errors_secret_name = "${var.name}-errors"
  dsn_key            = "dsn_${var.name}"
  dsn_server_key     = "dsn_${var.name}_server"

  error_env = var.error_reports ? [
    { name = "SENTRY_DSN", key = "SENTRY_DSN" },
    { name = "SENTRY_BROWSER_DSN", key = "SENTRY_BROWSER_DSN" },
  ] : []
}

# The script prints no key (CI prints apply logs): ids and keys go into shell
# variables, are checked, and reach Vault as JSON on stdin, never as arguments.
# Vault: VAULT_ADDR and ~/.vault-token, as for scripts/tg (CI's role has write
# on secret/glitchtip, stacks/vault ci policy).
resource "terraform_data" "error_projects" {
  count = var.error_reports ? 1 : 0

  triggers_replace = {
    name = var.name
    host = local.host
  }

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      out=$(kubectl --kubeconfig ${var.kube_config_path} -n glitchtip exec -i deploy/glitchtip -c glitchtip -- ./manage.py shell <<'PY' | tail -1
      from apps.organizations_ext.models import Organization
      from apps.projects.models import Project, ProjectKey

      org = Organization.objects.get(slug="viktor")
      out = []
      for slug in ("${var.name}", "${var.name}-server"):
          p, _ = Project.objects.get_or_create(organization=org, slug=slug, defaults={"name": slug})
          k = ProjectKey.objects.filter(project=p).first() or ProjectKey.objects.create(project=p)
          out += [str(p.id), k.public_key.hex]
      print(" ".join(out))
      PY
      )
      read -r web_id web_key srv_id srv_key <<<"$out"
      unset out
      if [[ ! "$web_id" =~ ^[0-9]+$ || ! "$srv_id" =~ ^[0-9]+$ || ! "$web_key" =~ ^[0-9a-f]{32}$ || ! "$srv_key" =~ ^[0-9a-f]{32}$ ]]; then
        echo "GlitchTip did not return project ids and keys for ${var.name}" >&2
        exit 1
      fi
      printf '{"%s":"https://%s@%s/_t/x/%s","%s":"http://%s@glitchtip.glitchtip.svc.cluster.local/%s"}' \
        '${local.dsn_key}' "$web_key" '${local.host}' "$web_id" \
        '${local.dsn_server_key}' "$srv_key" "$srv_id" \
        | vault kv patch -method=rw secret/glitchtip - >/dev/null
      unset web_key srv_key
    EOT
  }
}

resource "kubernetes_manifest" "error_reports" {
  count = var.error_reports ? 1 : 0

  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.errors_secret_name
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = local.errors_secret_name
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [
        { secretKey = "SENTRY_BROWSER_DSN", remoteRef = { key = "glitchtip", property = local.dsn_key } },
        { secretKey = "SENTRY_DSN", remoteRef = { key = "glitchtip", property = local.dsn_server_key } },
      ]
    }
  }

  # The first pod after an apply must start with the DSNs.
  wait {
    condition {
      type   = "Ready"
      status = "True"
    }
  }
  timeouts {
    create = "3m"
    update = "3m"
  }

  depends_on = [kubernetes_namespace.this, terraform_data.error_projects]
}
