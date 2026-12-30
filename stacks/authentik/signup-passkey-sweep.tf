# Deletes unconfirmed email sign-ups once their email link has expired
# (signup-passkey.tf, "The app path").
#
# An email sign-up writes an INACTIVE account marked
# attributes.signup_email = "unconfirmed" before the person opens the email
# link. Left in place, it would hold that address: the Google, GitHub and
# Facebook sources match accounts by email, active or not (google-source.tf),
# so a later Google sign-up with that address would land on the dead account.
#
# An account is deleted only when all of these hold, the same test the email
# prompt uses (local.signup_email_stale):
#   - it is inactive and carries signup_email = "unconfirmed", which only the
#     email prompt writes and the login stage removes, so social, invited and
#     confirmed accounts never match, even when an admin deactivates one;
#   - it was created more than 1 hour ago;
#   - no unexpired email link (FlowToken) exists for it. The link lasts 1 hour
#     from when it is sent, after the passkey step.
#
# `ak shell` in the worker's own image, with the server's own configuration
# Secret, rather than an API token: deleting users through the API would need
# a token allowed to delete any user. The log names only pks and counts.
#
# Since 2026-12-30 a Loop task (ADR-0069, docs/agents/loops.md) in the `loop`
# container of each goauthentik-worker pod, hourly at :17; a CronJob before.
# Both worker replicas run it at the same minute. The sweep takes a
# transaction-scoped advisory lock (it works through PgBouncer's transaction
# pool), so two sweeps never overlap: a pod that finds the lock held skips,
# and a sweep that starts after the other committed finds nothing left.

resource "kubernetes_config_map" "signup_passkey_sweep" {
  metadata {
    name      = "signup-passkey-sweep"
    namespace = "authentik"
  }
  data = {
    "sweep.py" = join("\n", [local.signup_email_stale, <<-EOT
      from django.db import connection, transaction

      from authentik.core.models import User

      with transaction.atomic():
          with connection.cursor() as cursor:
              cursor.execute("SELECT pg_try_advisory_xact_lock(hashtext('signup-passkey-sweep'))")
              locked = cursor.fetchone()[0]
          if not locked:
              print("signup-passkey-sweep: the other worker pod holds the lock; skipped")
          else:
              swept = []
              for user in User.objects.filter(is_active=False, attributes__signup_email="unconfirmed"):
                  if signup_email_stale(user):
                      swept.append(user.pk)
                      user.delete()
              print("signup-passkey-sweep: deleted", len(swept), "unconfirmed accounts", swept)
    EOT
    ])
  }
}

module "loop" {
  source = "../../modules/kubernetes/loop"
  tasks = {
    signup-passkey-sweep = {
      schedule = "17 * * * *"
      # The ConfigMap is mounted without subPath, so each run reads the
      # current script.
      command = "ak shell -c \"$(cat /sweep/sweep.py)\""
    }
  }
}

locals {
  # Helm values for the chart's worker (module.authentik extra_values). The
  # chart renders extraContainers and initContainers through tpl, so the
  # image below is the worker container's own expression
  # (templates/worker/deployment.yaml): the Loop runs the release the worker
  # runs, and the node pulls nothing extra.
  worker_loop_values = yamlencode({
    worker = {
      imagePullSecrets = [{ name = module.loop.image_pull_secret }]
      initContainers = [{
        name  = module.loop.init.name
        image = module.loop.init.image
        args  = module.loop.init.args
        volumeMounts = [{
          name      = module.loop.volume
          mountPath = module.loop.mount_path
        }]
      }]
      extraContainers = [{
        name    = module.loop.container_name
        image   = "{{ default .Values.global.image.repository .Values.worker.image.repository }}:{{ default (include \"authentik.defaultTag\" .) .Values.worker.image.tag }}"
        command = module.loop.command
        ports = [{
          name          = module.loop.port.name
          containerPort = module.loop.port.number
        }]
        envFrom = [{ secretRef = { name = "goauthentik" } }]
        volumeMounts = [
          {
            name      = module.loop.volume
            mountPath = module.loop.mount_path
            readOnly  = true
          },
          {
            name      = "signup-passkey-sweep"
            mountPath = "/sweep"
            readOnly  = true
          },
        ]
        # The CronJob's 512Mi/1Gi: a Django shell loads authentik's apps,
        # plus 16Mi for supercronic.
        resources = {
          requests = { cpu = "50m", memory = "528Mi" }
          limits   = { memory = "1040Mi" }
        }
      }]
      volumes = [
        {
          name     = module.loop.volume
          emptyDir = {}
        },
        {
          name      = "signup-passkey-sweep"
          configMap = { name = kubernetes_config_map.signup_passkey_sweep.metadata[0].name }
        },
      ]
    }
  })
}
