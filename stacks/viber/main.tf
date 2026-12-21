# Viber messaging (specs/003-viber; Viktor, 2026-12-21).
#
# Viber Desktop for Linux runs headless in one StatefulSet pod per account.
# `homelab message read|send|contacts|link --via viber` scales the pod to 1,
# waits for Viber to sync, and runs `viber-helper` in it through `kubectl exec`
# with the caller's own rights. The seam between this stack, the image
# (images/viber-session) and the CLI is fixed in
# specs/003-viber/contracts/pod-helper.md: names, labels, env and paths below
# come from it.
#
# Sleep (sleep.idle-stop, sleep.no-cost-stopped): the pod's own watchdog
# scales its StatefulSet to 0 after VIBER_IDLE_MINUTES with no helper call. Its
# ServiceAccount may get and patch the scale of that one StatefulSet and
# nothing else. The
# StatefulSet is created at 0 replicas, and Terraform ignores replicas after
# that: the CLI and the watchdog own it. A stopped account holds only its
# volume.
#
# The image holds no Viber binary (research.md R3): the entrypoint downloads
# the pinned .deb below on first start, checks its SHA-256 and unpacks it onto
# the volume.
#
# No Service and no ingress: everything goes through `kubectl exec`.
# No NetworkPolicy, the same as namespace emo (research.md R7).

locals {
  # One entry per Viber account (access.one-pod-per-account). Each entry gets a
  # ServiceAccount, a Role, a RoleBinding and a StatefulSet named
  # viber-<account> in its namespace.
  #
  # emo's account becomes one more entry, emo = { namespace = "emo", ... },
  # after Viber lifts the activation block on his number. Namespace emo is
  # owned by stacks/emo, where emo is already admin, so his pod needs no extra
  # RoleBinding. The hand-made 'viber' Deployment in namespace emo (the
  # 2026-12-20 test) is not managed here; the migration replaces it.
  accounts = {
    viktor = { namespace = "viber", tz = "Europe/London" }
  }

  # build.pinned-viber: one pin for every account. Bump all three together,
  # on purpose, when Viber's CDN moves to a new build.
  viber_deb = {
    url     = "https://download.cdn.viber.com/cdn/desktop/Linux/viber.deb"
    sha256  = "74024c7f1becba6f0d838641eb94289b3cdc4e840b4cb583a6f4ec5e95825bcb"
    version = "29.7.0.15"
  }

  idle_minutes = 30

  # images/viber-session, built by .github/workflows/build-viber-session.yml,
  # which pushes :<commit sha> and :latest. The stack runs the full 40-char
  # sha tag, never latest, so a push to master changes nothing until this line
  # changes, and a bad build is rolled back here.
  # Until the first build exists there is no sha to pin. The placeholder is a
  # tag that is never pushed, so a wake before the pin fails closed with
  # ImagePullBackOff instead of running whatever master last built. Replace it
  # with the commit sha of the first green build; that commit touches only
  # this stack, so it does not start another build. The check block below
  # warns on every plan until then.
  image_tag = "unpinned"
}

check "viber_image_pinned" {
  assert {
    condition     = can(regex("^[0-9a-f]{40}$", local.image_tag))
    error_message = "stacks/viber: image_tag is not a commit sha. Pin it to the sha of a green build-viber-session run; until then a wake fails with ImagePullBackOff."
  }
}

# Admin-only: no namespace-owner RoleBinding, so only cluster admins read or
# exec here. Tier 4-aux: an optional tool, evicted first under node pressure.
resource "kubernetes_namespace_v1" "viber" {
  metadata {
    name = "viber"
    labels = {
      "istio-injection" = "disabled"
      tier              = local.tiers.aux
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "kubernetes_service_account_v1" "viber" {
  for_each = local.accounts

  metadata {
    name      = "viber-${each.key}"
    namespace = each.value.namespace
  }
  automount_service_account_token = true

  depends_on = [kubernetes_namespace_v1.viber]
}

# The idle watchdog scales its own StatefulSet to 0 through the scale
# subresource (images/viber-session/idle_watchdog.sh) and needs nothing else.
# No patch on the StatefulSet itself: that could rewrite the pod template
# (image, volumes, runAsUser), and Viber, which parses content from any
# sender, runs as the same uid that can read this token. resourceNames keeps
# the grant to this one object.
resource "kubernetes_role_v1" "viber_self" {
  for_each = local.accounts

  metadata {
    name      = "viber-${each.key}-self"
    namespace = each.value.namespace
  }
  rule {
    api_groups     = ["apps"]
    resources      = ["statefulsets/scale"]
    resource_names = ["viber-${each.key}"]
    verbs          = ["get", "patch"]
  }

  depends_on = [kubernetes_namespace_v1.viber]
}

resource "kubernetes_role_binding_v1" "viber_self" {
  for_each = local.accounts

  metadata {
    name      = "viber-${each.key}-self"
    namespace = each.value.namespace
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.viber_self[each.key].metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.viber[each.key].metadata[0].name
    namespace = each.value.namespace
  }
}

resource "kubernetes_stateful_set_v1" "viber" {
  for_each = local.accounts

  metadata {
    name      = "viber-${each.key}"
    namespace = each.value.namespace
    labels = {
      app             = "viber"
      "viber-account" = each.key
      # Kyverno copies the namespace tier onto workloads; declared so plans stay clean.
      tier = local.tiers.aux
    }
  }
  # Created asleep, so nothing pulls the image until the first call.
  wait_for_rollout = false

  spec {
    # sleep.no-cost-stopped: created at 0. After creation the CLI (wake) and
    # the in-pod watchdog (sleep) own this field; see ignore_changes below.
    replicas     = 0
    service_name = "viber-${each.key}" # required by the API; no Service exists

    selector {
      match_labels = {
        app             = "viber"
        "viber-account" = each.key
      }
    }

    # profile.survives-restart: scaling to 0 or deleting the StatefulSet keeps
    # the volume, so the account stays linked.
    persistent_volume_claim_retention_policy {
      when_deleted = "Retain"
      when_scaled  = "Retain"
    }

    template {
      metadata {
        labels = {
          app             = "viber"
          "viber-account" = each.key
        }
      }
      spec {
        service_account_name            = kubernetes_service_account_v1.viber[each.key].metadata[0].name
        automount_service_account_token = true
        # The ghcr package is private; Kyverno clones this secret into the
        # namespace (allowlist in stacks/kyverno ghcr-credentials.tf).
        image_pull_secrets {
          name = "ghcr-credentials"
        }
        termination_grace_period_seconds = 10

        security_context {
          run_as_user = 1000
          fs_group    = 1000
        }

        container {
          name  = "viber"
          image = "ghcr.io/viktorbarzin/viber-session:${local.image_tag}"

          env {
            name  = "HOME"
            value = "/data"
          }
          env {
            name  = "TZ"
            value = each.value.tz
          }
          env {
            name  = "VIBER_DEB_URL"
            value = local.viber_deb.url
          }
          env {
            name  = "VIBER_DEB_SHA256"
            value = local.viber_deb.sha256
          }
          env {
            name  = "VIBER_VERSION"
            value = local.viber_deb.version
          }
          env {
            name  = "VIBER_STATEFULSET"
            value = "viber-${each.key}"
          }
          env {
            name = "POD_NAMESPACE"
            value_from {
              field_ref {
                field_path = "metadata.namespace"
              }
            }
          }
          env {
            name  = "VIBER_IDLE_MINUTES"
            value = tostring(local.idle_minutes)
          }

          volume_mount {
            name       = "data"
            mount_path = "/data"
          }
          volume_mount {
            name       = "run"
            mount_path = "/run/viber"
          }
          volume_mount {
            name       = "shm"
            mount_path = "/dev/shm"
          }

          # A linked Viber measured about 280 MB working set (352 MB private)
          # on the Windows client. The /run/viber tmpfs counts against this
          # limit, so the limit is Viber and Xvfb (about 1 GiB of room) plus
          # the 768Mi of /run/viber below. Raise both together.
          resources {
            requests = {
              cpu    = "50m"
              memory = "400Mi"
            }
            limits = {
              memory = "2Gi"
            }
          }

          # Ready once Xvfb and Viber both run. The first start downloads and
          # unpacks the .deb before Viber starts, so readiness can take
          # minutes then; the CLI waits for Ready, then for `status`.
          readiness_probe {
            exec {
              command = ["sh", "-c", "pgrep -x Xvfb >/dev/null && pgrep -x Viber >/dev/null"]
            }
            initial_delay_seconds = 5
            period_seconds        = 5
            failure_threshold     = 3
          }
        }

        # key.memory-only: the captured key, the activity mark, the send lock
        # and the per-call store copies live here, in RAM, never on the volume.
        #
        # Size: every helper call, `status` included, copies viber.db and its
        # -wal into /run/viber/tmp, so this tmpfs must hold the whole store
        # plus its WAL. 768Mi fits a store of about 700 MB. A bigger store
        # fails with ENOSPC and the helper's store_unavailable error; check
        # `du -sh /data/.ViberPC/*/viber.db*` in the pod and raise this and
        # the memory limit together. The size of a store after a full history
        # sync was not measured (research.md has 482 events right after link).
        volume {
          name = "run"
          empty_dir {
            medium     = "Memory"
            size_limit = "768Mi"
          }
        }
        # Viber's UI gets more shared memory than the container's 64 MB default.
        volume {
          name = "shm"
          empty_dir {
            medium     = "Memory"
            size_limit = "256Mi"
          }
        }
      }
    }

    # The Viber profile: viber.db and the unpacked .deb. Encrypted at rest
    # because it holds chat history.
    #
    # Backup: none, deliberately (no backup CronJob, against the proxmox-lvm
    # convention). Losing the volume costs one QR scan from the phone to link
    # again, Viber can sync the history again from the phone, and the .deb is
    # downloaded again. The host's lvm-pvc-snapshot and daily-backup still copy
    # every PVC unless it is on their skip-list.
    volume_claim_template {
      metadata {
        name = "data"
      }
      spec {
        access_modes       = ["ReadWriteOnce"]
        storage_class_name = "proxmox-lvm-encrypted"
        resources {
          requests = {
            storage = "5Gi"
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1
      spec[0].replicas,                       # owned by the CLI and the in-pod watchdog (sleep.no-cost-stopped)
    ]
  }

  depends_on = [kubernetes_namespace_v1.viber]
}
