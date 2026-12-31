variable "tls_secret_name" {}
variable "name" {}
# Image tags for actual-server and actual-http-api. The stack root pins both
# (locals in ../main.tf, bumped by Renovate). They are separately released and
# their version ceilings differ (jhonderson publishes patch releases upstream
# doesn't, e.g. 26.6.1), so the http-api has its own tag rather than reusing
# var.tag.
variable "tag" {
  type = string
}
variable "http_api_tag" {
  type = string
}
variable "tier" { type = string }
# The namespace's entry of local.restart_groups (ADR-0066); pods take its class.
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
# Plan-time toggles. The server password and sync id reach the pods through
# the ESO-rendered Secret budget-<name>-credentials (kubernetes_manifest
# .credentials below), so no value passes through Terraform; callers pass these
# booleans as constants that say whether those credentials exist.
variable "enabled" {
  type        = bool
  default     = true
  description = "Deploy this instance. When false, only the PVC is kept (data preservation); deployment, service, ingress, http-api, and cronjob are not created. Flip back to true to bring the instance back."
}
variable "enable_http_api" {
  type        = bool
  default     = false
  description = "Deploy the actual-http-api sidecar. Must be true for the cronjob to run."
}
variable "enable_bank_sync" {
  type        = bool
  default     = false
  description = "Deploy the daily bank-sync CronJob. Requires enable_http_api=true."
}
# Actual account ids the bank-sync CronJob never syncs, even when they are
# linked. Since 2026-10-14 GoCardless answers each linked Monzo pot with the
# Monzo main account's transactions, so syncing a pot copies the main ledger
# into it every night. Re-linking a pot in the web UI keeps its account id,
# so this list still holds after a re-link.
variable "bank_sync_skip_accounts" {
  type    = list(string)
  default = []
}
variable "nfs_server" { type = string }
variable "homepage_annotations" {
  type    = map(string)
  default = {}
}
variable "storage_size" {
  type    = string
  default = "1Gi"
}

resource "kubernetes_persistent_volume_claim" "data_encrypted" {
  wait_until_bound = false
  metadata {
    name      = "actualbudget-${var.name}-data-encrypted"
    namespace = "actualbudget"
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "100%"
      "resize.topolvm.io/storage_limit" = "5Gi"
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm-encrypted"
    resources {
      requests = {
        storage = var.storage_size
      }
    }
  }
  lifecycle {
    # The autoresizer expands requests.storage up to storage_limit and
    # PVCs can't shrink. Without this, every TF apply tries to revert
    # to the spec value, K8s rejects the shrink, and the PVC ends up
    # in Terminating-but-in-use limbo.
    ignore_changes = [spec[0].resources[0].requests]
  }
}

# The start-up patch that makes new bank links ask GoCardless for 730-day
# consents, and the job that reconfirms them every 90 days. Both are
# explained at the top of their files.
resource "kubernetes_config_map" "reconfirm" {
  count = var.enabled ? 1 : 0
  metadata {
    name      = "actualbudget-${var.name}-reconfirm"
    namespace = "actualbudget"
  }
  data = {
    "patch-actual.sh" = file("${path.module}/reconfirm/patch-actual.sh")
    "reconfirm.py"    = file("${path.module}/reconfirm/reconfirm.py")
  }
}

resource "kubernetes_deployment" "actualbudget" {
  count = var.enabled ? 1 : 0
  metadata {
    name      = "actualbudget-${var.name}"
    namespace = "actualbudget"
    labels = {
      app  = "actualbudget-${var.name}"
      tier = var.tier
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "actualbudget-${var.name}"
      }
    }
    template {
      metadata {
        labels = {
          app = "actualbudget-${var.name}"
        }
        # Roll the pod when the start-up patch changes.
        annotations = {
          "reconfirm-patch-sha1" = filesha1("${path.module}/reconfirm/patch-actual.sh")
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        container {
          image = "actualbudget/actual-server:${var.tag}"
          name  = "actualbudget"
          # The image runs `tini -g -- node app.js` in /app. The script patches
          # the bundle, then execs that same command.
          command = ["/usr/bin/tini", "-g", "--", "/bin/sh", "/reconfirm/patch-actual.sh"]

          port {
            container_port = 5006
          }
          # /health is actual-server's unauthenticated health endpoint ({"status":"UP"}).
          readiness_probe {
            http_get {
              path = "/health"
              port = 5006
            }
            initial_delay_seconds = 30
            period_seconds        = 10
            timeout_seconds       = 3
            failure_threshold     = 3
          }
          resources {
            requests = {
              cpu    = "15m"
              memory = "320Mi"
            }
            limits = {
              memory = "400Mi"
            }
          }
          volume_mount {
            name       = "data"
            mount_path = "/data"
          }
          volume_mount {
            name       = "reconfirm"
            mount_path = "/reconfirm"
            read_only  = true
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.data_encrypted.metadata[0].name
          }
        }
        volume {
          name = "reconfirm"
          config_map {
            name = kubernetes_config_map.reconfirm[0].metadata[0].name
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }
}

resource "kubernetes_service" "actualbudget" {
  count = var.enabled ? 1 : 0
  metadata {
    name      = "budget-${var.name}"
    namespace = "actualbudget"
    labels = {
      app = "actualbudget-${var.name}"
    }
  }

  spec {
    selector = {
      app = "actualbudget-${var.name}"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 5006
    }
  }
}

module "ingress" {
  count  = var.enabled ? 1 : 0
  source = "../../../modules/kubernetes/ingress_factory"
  # auth = "app": Actual Budget enforces a server password + per-user login
  # on its own sync API. Authentik forward-auth was 302-ing the mobile/web
  # sync clients; Actual's own auth gates users.
  auth              = "app"
  namespace         = "actualbudget"
  name              = "budget-${var.name}"
  tls_secret_name   = var.tls_secret_name
  dns_type          = "proxied"
  extra_annotations = var.homepage_annotations
  # Actual's app boot fires ~70 parallel asset/migration revalidations
  # (max-age=0); the default 10/50 limiter 429s the tail and stalls every
  # load. Dedicated higher-burst limiter, same pattern as Immich.
  skip_default_rate_limit = true
  extra_middlewares       = ["traefik-actualbudget-rate-limit@kubernetescrd"]
}


# This instance's server password and sync id, picked out of the shared
# credentials blob (Vault secret/actualbudget) by ESO, so no value passes
# through Terraform.
resource "kubernetes_manifest" "credentials" {
  count = var.enabled ? 1 : 0
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "budget-${var.name}-credentials"
      namespace = "actualbudget"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "budget-${var.name}-credentials"
        template = {
          engineVersion = "v2"
          data = {
            ACTUAL_SERVER_PASSWORD = "{{ .credentials | fromJson | dig \"${var.name}\" \"password\" \"\" }}"
            SYNC_ID                = "{{ .credentials | fromJson | dig \"${var.name}\" \"sync_id\" \"\" }}"
          }
        }
      }
      data = [{
        secretKey = "credentials"
        remoteRef = { key = "actualbudget", property = "credentials" }
      }]
    }
  }
}

# The actual-http-api key, in Vault and copied into the Secret
# budget-<name>-api-key, so the Deployment and the bank-sync CronJob read it by
# secretKeyRef instead of carrying it in their pod specs (until 2026-12-30 it
# was a random_string rendered into both). The value was seeded from that
# random_string and kept: datenight and payslip-ingest hold hand copies of
# viktor's key in their own Vault paths, so a rotation (bump wo_version) must
# update those too.
module "api_key" {
  count      = var.enabled ? 1 : 0
  source     = "../../../modules/vault/generated_secret"
  path       = "generated/actualbudget/${var.name}/api-key"
  keys       = { API_KEY = { length = 32, special = false } }
  wo_version = 1
  external_secret = {
    namespace = "actualbudget"
    name      = "budget-${var.name}-api-key"
  }
}

removed {
  from = random_string.api-key
  lifecycle {
    destroy = false
  }
}

resource "kubernetes_deployment" "actualbudget-http-api" {
  count = var.enabled && var.enable_http_api ? 1 : 0
  metadata {
    name      = "actualbudget-http-api-${var.name}"
    namespace = "actualbudget"
    labels = {
      app  = "actualbudget-http-api-${var.name}"
      tier = var.tier
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "RollingUpdate"
    }
    selector {
      match_labels = {
        app = "actualbudget-http-api-${var.name}"
      }
    }
    template {
      metadata {
        labels = {
          app = "actualbudget-http-api-${var.name}"
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        container {
          image = "jhonderson/actual-http-api:${var.http_api_tag}"
          name  = "actualbudget"
          resources {
            # Request 768Mi -> 448Mi on 2026-11-02, after the k8s upgrade drain could not place evicted pods: 30-day peak working set 394Mi,
            # p95 287Mi, across all three instances. Limit unchanged.
            requests = {
              cpu    = "50m"
              memory = "448Mi"
            }
            limits = {
              memory = "768Mi"
            }
          }

          port {
            container_port = 5007
          }
          env {
            name  = "ACTUAL_SERVER_URL"
            value = "http://budget-${var.name}.actualbudget.svc.cluster.local"
          }
          env {
            name = "ACTUAL_SERVER_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.credentials[0].manifest.spec.target.name
                key  = "ACTUAL_SERVER_PASSWORD"
              }
            }
          }
          env {
            name = "API_KEY"
            value_from {
              secret_key_ref {
                name = module.api_key[0].secret_name
                key  = "API_KEY"
              }
            }
          }

        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }
}

resource "kubernetes_service" "actualbudget-http-api" {
  count = var.enabled && var.enable_http_api ? 1 : 0
  metadata {
    name      = "budget-http-api-${var.name}"
    namespace = "actualbudget"
    labels = {
      app = "actualbudget-http-api-${var.name}"
    }
  }

  spec {
    selector = {
      app = "actualbudget-http-api-${var.name}"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 5007
    }
  }
}

resource "kubernetes_cron_job_v1" "bank-sync" {
  count = var.enabled && var.enable_bank_sync ? 1 : 0
  metadata {
    name      = "bank-sync-${var.name}"
    namespace = "actualbudget"
  }
  spec {
    concurrency_policy            = "Replace"
    failed_jobs_history_limit     = 5
    schedule                      = "0 0 * * *" # Daily
    starting_deadline_seconds     = 60
    successful_jobs_history_limit = 10
    job_template {
      metadata {}
      spec {
        backoff_limit = 1
        # Hard ceiling on a single run. The per-curl --max-time values bound each
        # request; this bounds the whole job so a wedge can never sit Running until
        # the next day's schedule replaces it. A normal run is 30-95 s.
        active_deadline_seconds    = 1800
        ttl_seconds_after_finished = 86400
        template {
          metadata {}
          spec {
            priority_class_name = var.restart_group.class
            container {
              name  = "bank-sync"
              image = "alpine:3.25"
              command = ["/bin/sh", "-c", <<-EOT
              set -u
              apk add --no-cache curl jq >/dev/null 2>&1

              USER_NAME='${var.name}'
              PGROOT="http://prometheus-prometheus-pushgateway.monitoring:9091"
              PG="$PGROOT/metrics/job/bank-sync-$USER_NAME"
              API="http://budget-http-api-$USER_NAME"
              SKIP=' ${join(" ", var.bank_sync_skip_accounts)} '

              # NOTE: we deliberately do NOT send `budget-encryption-password`.
              # Neither budget file is end-to-end encrypted (encrypt_keyid is null
              # in the server's account.sqlite), but actual-http-api branches on the
              # mere PRESENCE of that header: with it, every request takes the
              # downloadBudget() path — a full re-download, decrypt and ~20 MB backup
              # zip — instead of the cheap loadBudget()+sync(). Measured 2026-08-16:
              # 110,000 ms (timeout) with the header vs 108 ms without on anca, and
              # 340 ms -> 62 ms on viktor. wealth's Actual Budget connector calls this API
              # without it. RESTORE THE HEADER if E2E encryption is ever enabled.
              # (The server login password is ACTUAL_SERVER_PASSWORD on the http-api
              # Deployment, from the Secret budget-<name>-credentials.)

              # Every curl carries --max-time. Without it the GET below can block
              # forever on a slow budget load; concurrency_policy=Replace then leaves
              # the run hanging until the NEXT day's schedule kills it, silently
              # losing a day's sync while the pushgateway still shows yesterday's
              # success (observed 2026-08-16, anca: 18+ min, zero log output).
              START=$(date +%s)

              # Snapshot the current per-account timestamps BEFORE we overwrite the
              # group. A Pushgateway POST replaces the whole metric family for this
              # job, so any series we don't re-emit disappears entirely — and a
              # series that disappears can never go stale, which is exactly what
              # BankSyncAccountStale needs in order to fire on a per-account failure.
              PRIOR=$(curl -fsS --max-time 15 "$PGROOT/metrics" 2>/dev/null \
                | grep "^bank_sync_account_last_success_timestamp{" \
                | grep "job=\"bank-sync-$USER_NAME\"" || true)

              # Enumerate active accounts: open + on-budget.
              ACCOUNTS=$(curl -fsS --max-time 120 "$API/v1/budgets/$SYNC_ID/accounts" \
                -H "x-api-key: $API_KEY" \
                | jq -c '.data[] | select(.closed == false and .offbudget == false) | {id, name}')

              if [ -z "$ACCOUNTS" ]; then
                echo "ERROR: GET /accounts returned no eligible accounts; aborting"
                exit 1
              fi

              : > /tmp/payload
              rm -f /tmp/any_success

              # Per-account sync. Each account has its own PSD2/GoCardless
              # quota (4 successful pulls per 24h), so we treat them
              # independently — one rate-limited account doesn't mark the
              # run as a failure.
              echo "$ACCOUNTS" | while IFS= read -r ACCT; do
                [ -z "$ACCT" ] && continue
                ID=$(echo "$ACCT" | jq -r '.id')
                NAME=$(echo "$ACCT" | jq -r '.name')
                LABEL=$(echo "$NAME" | sed -E 's/[^a-zA-Z0-9]+/_/g')

                # BEGIN bank_sync_skip_accounts
                case "$SKIP" in
                  *" $ID "*) echo "SKIP account=$NAME (bank_sync_skip_accounts)"; continue ;;
                esac
                # END bank_sync_skip_accounts

                HTTP_CODE=$(curl -s --max-time 300 -o /tmp/r.txt -w '%%{http_code}' \
                  -X POST "$API/v1/budgets/$SYNC_ID/accounts/$ID/banksync" \
                  -H 'accept: application/json' \
                  -H "x-api-key: $API_KEY") || HTTP_CODE=0

                NOW=$(date +%s)
                if [ "$HTTP_CODE" = "200" ]; then
                  echo "OK account=$NAME"
                  printf 'bank_sync_account_success{account="%s"} 1\n' "$LABEL" >> /tmp/payload
                  printf 'bank_sync_account_last_success_timestamp{account="%s"} %s\n' "$LABEL" "$NOW" >> /tmp/payload
                  : > /tmp/any_success
                else
                  echo "FAIL account=$NAME http=$HTTP_CODE body=$(cat /tmp/r.txt)"
                  printf 'bank_sync_account_success{account="%s"} 0\n' "$LABEL" >> /tmp/payload
                  # Carry the previous good timestamp forward so the series survives
                  # this run and can age into BankSyncAccountStale. Emitting 0 here
                  # would make (time() - 0) > 259200 trivially true and fire the
                  # alert after a single failed run — which the deliberate
                  # no-BankSyncFailing design rejects, since GoCardless PSD2 quota
                  # makes isolated per-account failures routine. First-ever run has
                  # no prior value, so nothing is emitted (same as before).
                  PRIOR_TS=$(echo "$PRIOR" | grep "account=\"$LABEL\"" | awk '{print $NF}' | head -1)
                  if [ -n "$PRIOR_TS" ]; then
                    printf 'bank_sync_account_last_success_timestamp{account="%s"} %s\n' "$LABEL" "$PRIOR_TS" >> /tmp/payload
                  fi
                fi
              done

              END=$(date +%s)
              DUR=$((END - START))

              if [ -f /tmp/any_success ]; then
                ANY=1
              else
                ANY=0
              fi

              # Duplicate-import check. HTTP 200 on /banksync asserts nothing about
              # whether the import was CORRECT: from 2024-12 to 2026-08-16 a rule
              # with a `set account` action moved each freshly-imported row out of
              # the account being synced, and Actual's dedupe is scoped to that
              # account (WHERE imported_id = ? AND account = ?), so the same
              # transactions were re-inserted every night — ~93% of rows created per
              # run — while every metric here stayed green. This counts rows sharing
              # an imported_id, which is what that failure actually looks like.
              # Read-only against the local budget file: no GoCardless quota.
              # Pre-initialised: `set -u` is in effect, so these must exist even
              # when the query is skipped or fails.
              DUP_GROUPS=""
              DUP_EXCESS=""
              DUPQ='{"ActualQLquery":{"table":"transactions","filter":{"imported_id":{"$ne":null}},"groupBy":["imported_id"],"select":["imported_id",{"n":{"$count":"id"}}]}}'
              DUPJSON=$(curl -fsS --max-time 60 -X POST "$API/v1/budgets/$SYNC_ID/run-query" \
                -H 'content-type: application/json' \
                -H "x-api-key: $API_KEY" \
                -d "$DUPQ" 2>/dev/null || true)

              # The response is {"data":[{imported_id,n},...]}. The `if` guard on
              # .data's type is load-bearing: `.data.data[]?` looks defensive but
              # jq raises "Cannot index array with string" on the INDEXING step
              # before `[]?` can suppress anything, so that form fails outright
              # against the real shape (caught 2026-08-16 by dupcheck_success=0
              # on the first live run — which is what that flag is for).
              DUPFILTER='if (.data|type)=="array" then .data else (.data.data // []) end'
              if [ -n "$DUPJSON" ]; then
                DUP_GROUPS=$(echo "$DUPJSON" | jq "$DUPFILTER | [.[] | select(.n > 1)] | length" 2>/dev/null || echo "")
                DUP_EXCESS=$(echo "$DUPJSON" | jq "$DUPFILTER | [.[] | select(.n > 1) | .n - 1] | add // 0" 2>/dev/null || echo "")
              fi
              if [ -n "$DUP_GROUPS" ] && [ -n "$DUP_EXCESS" ]; then
                DUP_OK=1
              else
                DUP_OK=0
              fi

              # GoCardless consent expiry. A PSD2 end-user agreement lasts 90 days
              # and renewing one needs the account holder's own bank MFA, so the
              # useful signal is DAYS OF NOTICE, not a post-mortem. Nothing here
              # warned before: on 2026-07-18..07-24 anca's previous consents expired
              # and this job wrote nothing for seven consecutive nights, which
              # BankSyncStale only reported 48h in. Her current set was re-authorised
              # 2026-07-25 and every one of them expires 2026-10-23.
              #
              # Only requisitions that are BOTH status LN and holding an account this
              # budget actually syncs are considered. Dropping the second condition
              # makes viktor alert forever on a BARCLAYS_BUSINESS requisition that has
              # sat at LN since 2023-06-24 with an agreement that expired long before.
              # Per institution the NEWEST match wins, because re-authorising mints a
              # fresh requisition and the superseded one can stay LN indefinitely
              # (anca has two LN MONZO requisitions, 2025-05-14 and 2026-07-25).
              #
              # Management endpoints only. This never calls the per-account
              # transactions endpoint, which GoCardless rate-limits to 4 calls/day
              # and which the import above already spends.
              CONSENT_OK=0
              : > /tmp/consent
              : > /tmp/notreconf
              PRIOR_CONSENT=$(curl -fsS --max-time 15 "$PGROOT/metrics" 2>/dev/null \
                | grep "^bank_sync_consent_expiry_timestamp{" \
                | grep "job=\"bank-sync-$USER_NAME\"" || true)

              # Credentials come from the ESO-managed Secret at RUNTIME rather than
              # being interpolated into this spec, so the GoCardless API key is not
              # readable via `kubectl get cronjob -o yaml`. Source of truth is still
              # each Actual server's own account.sqlite `secrets` table, set through
              # the web UI; Vault carries a copy for this check. Rotating in the UI
              # means updating secret/actualbudget too, which is why the check fails
              # loudly (consent_check_success=0) instead of silently.
              GC_ID=$(echo "$CREDENTIALS" | jq -r ".\"$USER_NAME\".gocardless_secret_id // empty" 2>/dev/null || echo "")
              GC_KEY=$(echo "$CREDENTIALS" | jq -r ".\"$USER_NAME\".gocardless_secret_key // empty" 2>/dev/null || echo "")

              if [ -n "$GC_ID" ] && [ -n "$GC_KEY" ]; then
                GC="https://bankaccountdata.gocardless.com/api/v2"
                GC_TOKEN=$(curl -fsS --max-time 30 -X POST "$GC/token/new/" \
                  -H 'content-type: application/json' -H 'accept: application/json' \
                  -d "{\"secret_id\":\"$GC_ID\",\"secret_key\":\"$GC_KEY\"}" 2>/dev/null \
                  | jq -r '.access // empty' 2>/dev/null || echo "")

                # The GoCardless account ids this budget syncs. official_name carries
                # the institution as `integration-<INSTITUTION_ID>`; account_id is the
                # GoCardless side. The /accounts REST route returns neither, so this
                # goes through run-query like the duplicate check above.
                INUSEQ='{"ActualQLquery":{"table":"accounts","filter":{"closed":false,"offbudget":false,"account_sync_source":"goCardless"},"select":["account_id"]}}'
                INUSEJSON=$(curl -fsS --max-time 60 -X POST "$API/v1/budgets/$SYNC_ID/run-query" \
                  -H 'content-type: application/json' -H "x-api-key: $API_KEY" \
                  -d "$INUSEQ" 2>/dev/null || true)
                INUSE=$(echo "$INUSEJSON" | jq -c "$DUPFILTER | [.[].account_id] | map(select(. != null))" 2>/dev/null || echo "")

                if [ -n "$GC_TOKEN" ] && [ -n "$INUSE" ] && [ "$INUSE" != "[]" ]; then
                  REQS=$(curl -fsS --max-time 30 "$GC/requisitions/?limit=100" \
                    -H 'accept: application/json' -H "Authorization: Bearer $GC_TOKEN" 2>/dev/null || true)
                  PICKED=$(echo "$REQS" | jq -c --argjson inuse "$INUSE" '
                      [ .results[]
                        | select(.status == "LN")
                        | select((.accounts // []) | any(. as $a | $inuse | index($a)))
                      ]
                      | group_by(.institution_id)
                      | map(sort_by(.created) | last | {inst: .institution_id, ag: .agreement})
                      | .[]' 2>/dev/null || true)

                  if [ -n "$PICKED" ]; then
                    CONSENT_OK=1
                    echo "$PICKED" | while IFS= read -r ROW; do
                      [ -n "$ROW" ] || continue
                      INST=$(echo "$ROW" | jq -r '.inst // empty')
                      AGID=$(echo "$ROW" | jq -r '.ag // empty')
                      [ -n "$INST" ] && [ -n "$AGID" ] || continue
                      AGJSON=$(curl -fsS --max-time 30 "$GC/agreements/enduser/$AGID/" \
                        -H 'accept: application/json' -H "Authorization: Bearer $GC_TOKEN" 2>/dev/null || true)
                      ACCEPTED=$(echo "$AGJSON" | jq -r '.accepted // empty' 2>/dev/null || echo "")
                      VALIDD=$(echo "$AGJSON" | jq -r '.access_valid_for_days // empty' 2>/dev/null || echo "")
                      RECONF=$(echo "$AGJSON" | jq -r '.reconfirmation // false' 2>/dev/null || echo "false")
                      # A consent with the reconfirmation flag (730 days, reconfirmed
                      # every 90) belongs to the bank-reconfirm CronJob, which exports
                      # its next 90-day deadline under the same metric name.
                      if [ "$RECONF" = "true" ]; then
                        echo "CONSENT institution=$INST is reconfirmable; bank-reconfirm-$USER_NAME tracks it"
                        continue
                      fi
                      # Every link made after the start-up patch went live (2026-12-11)
                      # should carry the flag. One without it means the patch stopped
                      # matching the actual-server bundle.
                      if [ -n "$ACCEPTED" ] && [ "$(echo "$ACCEPTED" | cut -c1-10 | tr -d -)" -ge 20261211 ] 2>/dev/null; then
                        printf 'bank_sync_consent_not_reconfirmable{institution="%s"} 1\n' "$INST" >> /tmp/notreconf
                      fi
                      if [ -n "$ACCEPTED" ] && [ -n "$VALIDD" ]; then
                        # accepted is RFC3339 with fractional seconds, which busybox
                        # date cannot parse; -D needs the format spelled out and the
                        # fraction stripped.
                        CLEAN=$(echo "$ACCEPTED" | sed 's/T/ /; s/\..*$//; s/Z$//')
                        AEPOCH=$(date -u -D '%Y-%m-%d %H:%M:%S' -d "$CLEAN" +%s 2>/dev/null || echo "")
                        if [ -n "$AEPOCH" ]; then
                          printf 'bank_sync_consent_expiry_timestamp{institution="%s"} %s\n' \
                            "$INST" "$((AEPOCH + VALIDD * 86400))" >> /tmp/consent
                        else
                          echo "CONSENT parse-failed institution=$INST accepted=$ACCEPTED"
                          echo "parse-failed" >> /tmp/consent_error
                        fi
                      else
                        echo "CONSENT agreement-unreadable institution=$INST agreement=$AGID"
                        echo "unreadable" >> /tmp/consent_error
                      fi
                    done
                  else
                    echo "CONSENT no LN requisition matched an in-use account"
                  fi
                else
                  echo "CONSENT skipped: token or in-use account list unavailable"
                fi
              else
                echo "CONSENT skipped: no GoCardless credentials in secret/actualbudget for $USER_NAME"
              fi
              # The `while` above runs in a pipeline subshell, so a per-institution
              # failure cannot clear CONSENT_OK by assignment. It leaves a file.
              if [ -f /tmp/consent_error ]; then
                CONSENT_OK=0
              fi

              # A Pushgateway POST REPLACES every metric family in this job's group —
              # it does NOT preserve label sets absent from the payload. That is why
              # the failure branch above re-emits the prior timestamp explicitly.
              {
                printf '# HELP bank_sync_account_success Per-account sync result (1=ok, 0=fail)\n'
                printf '# TYPE bank_sync_account_success gauge\n'
                printf '# HELP bank_sync_account_last_success_timestamp Per-account Unix timestamp of last successful sync\n'
                printf '# TYPE bank_sync_account_last_success_timestamp gauge\n'
                cat /tmp/payload
                printf '# HELP bank_sync_success 1 if at least one account synced this run\n'
                printf '# TYPE bank_sync_success gauge\n'
                printf 'bank_sync_success %s\n' "$ANY"
                printf '# HELP bank_sync_duration_seconds Total duration of the cron run\n'
                printf '# TYPE bank_sync_duration_seconds gauge\n'
                printf 'bank_sync_duration_seconds %s\n' "$DUR"
                # Emitted ONLY when the check actually ran. Publishing a
                # placeholder 0 on failure would look identical to "no
                # duplicates" and, worse, make delta() spike on recovery.
                # Absence is the honest signal; dupcheck_success says why.
                if [ "$DUP_OK" = "1" ]; then
                  printf '# HELP bank_sync_duplicate_imported_ids Distinct imported_ids present on more than one live transaction\n'
                  printf '# TYPE bank_sync_duplicate_imported_ids gauge\n'
                  printf 'bank_sync_duplicate_imported_ids %s\n' "$DUP_GROUPS"
                  printf '# HELP bank_sync_excess_imported_rows Live transaction rows beyond one per imported_id\n'
                  printf '# TYPE bank_sync_excess_imported_rows gauge\n'
                  printf 'bank_sync_excess_imported_rows %s\n' "$DUP_EXCESS"
                fi
                printf '# HELP bank_sync_dupcheck_success 1 if the duplicate-import check ran and parsed\n'
                printf '# TYPE bank_sync_dupcheck_success gauge\n'
                printf 'bank_sync_dupcheck_success %s\n' "$DUP_OK"
                # Carry the previous expiry values forward when the check could not
                # run. A Pushgateway POST replaces the whole family, so an omitted
                # series does not go stale, it VANISHES — and a vanished series can
                # never satisfy BankSyncConsentExpiring. Same reasoning as the
                # per-account timestamps above.
                if [ -s /tmp/consent ]; then
                  printf '# HELP bank_sync_consent_expiry_timestamp Unix timestamp when this institution GoCardless consent stops working\n'
                  printf '# TYPE bank_sync_consent_expiry_timestamp gauge\n'
                  cat /tmp/consent
                # Only a failed check carries values forward. A check that ran and
                # found every consent reconfirmable emits none here, on purpose.
                elif [ "$CONSENT_OK" != "1" ] && [ -n "$PRIOR_CONSENT" ]; then
                  printf '# HELP bank_sync_consent_expiry_timestamp Unix timestamp when this institution GoCardless consent stops working\n'
                  printf '# TYPE bank_sync_consent_expiry_timestamp gauge\n'
                  echo "$PRIOR_CONSENT" | while IFS= read -r L; do
                    [ -n "$L" ] || continue
                    INST_L=$(echo "$L" | sed -n 's/.*institution="\([^"]*\)".*/\1/p')
                    VAL_L=$(echo "$L" | awk '{print $NF}')
                    [ -n "$INST_L" ] && [ -n "$VAL_L" ] || continue
                    printf 'bank_sync_consent_expiry_timestamp{institution="%s"} %s\n' "$INST_L" "$VAL_L"
                  done
                fi
                if [ -s /tmp/notreconf ]; then
                  printf '# HELP bank_sync_consent_not_reconfirmable 1 for a consent linked after 2026-12-11 without the reconfirmation flag\n'
                  printf '# TYPE bank_sync_consent_not_reconfirmable gauge\n'
                  cat /tmp/notreconf
                fi
                printf '# HELP bank_sync_consent_check_success 1 if the GoCardless consent-expiry check ran and parsed\n'
                printf '# TYPE bank_sync_consent_check_success gauge\n'
                printf 'bank_sync_consent_check_success %s\n' "$CONSENT_OK"
                if [ "$ANY" = "1" ]; then
                  printf '# HELP bank_sync_last_success_timestamp Unix timestamp of the most recent successful sync of any account\n'
                  printf '# TYPE bank_sync_last_success_timestamp gauge\n'
                  printf 'bank_sync_last_success_timestamp %s\n' "$END"
                fi
              } | curl -fsS --max-time 30 --data-binary @- "$PG"
              EOT
              ]

              # The actual-http-api key (budget-<name>-api-key), by reference so
              # it stays out of `kubectl get cronjob -o yaml`.
              env {
                name = "API_KEY"
                value_from {
                  secret_key_ref {
                    name = module.api_key[0].secret_name
                    key  = "API_KEY"
                  }
                }
              }
              # This instance's sync id (budget-<name>-credentials, rendered by ESO).
              env {
                name = "SYNC_ID"
                value_from {
                  secret_key_ref {
                    name = kubernetes_manifest.credentials[0].manifest.spec.target.name
                    key  = "SYNC_ID"
                  }
                }
              }
              # The whole credentials blob, straight from the ESO-managed Secret.
              # Interpolating the GoCardless key into the script would publish
              # it in `kubectl get cronjob -o yaml`; this keeps it out. The script picks its own user's entry with jq.
              env {
                name = "CREDENTIALS"
                value_from {
                  secret_key_ref {
                    name = "actualbudget-secrets"
                    key  = "credentials"
                  }
                }
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}

# Presses "Reconfirm" on GoCardless's page for each 730-day consent in its
# 28-day window around every 90-day deadline, and exports the next deadline as
# bank_sync_consent_expiry_timestamp (job bank-reconfirm-<name>). Runs at 06:00,
# after the midnight import, so a failure shows during the day. Management
# endpoints only: no per-account transaction quota is spent.
resource "kubernetes_cron_job_v1" "bank-reconfirm" {
  count = var.enabled && var.enable_bank_sync ? 1 : 0
  metadata {
    name      = "bank-reconfirm-${var.name}"
    namespace = "actualbudget"
  }
  spec {
    concurrency_policy            = "Forbid"
    failed_jobs_history_limit     = 5
    schedule                      = "0 6 * * *"
    starting_deadline_seconds     = 3600
    successful_jobs_history_limit = 3
    job_template {
      metadata {}
      spec {
        # One attempt per run: a retry would mint a second reconfirmation link.
        backoff_limit              = 0
        active_deadline_seconds    = 900
        ttl_seconds_after_finished = 172800
        template {
          metadata {}
          spec {
            priority_class_name = var.restart_group.class
            restart_policy      = "Never"
            container {
              name    = "bank-reconfirm"
              image   = "mcr.microsoft.com/playwright/python:v1.66.1-noble"
              command = ["python3", "/reconfirm/reconfirm.py"]
              env {
                name  = "USER_NAME"
                value = var.name
              }
              env {
                name  = "PUSHGATEWAY"
                value = "http://prometheus-prometheus-pushgateway.monitoring:9091"
              }
              env {
                name = "CREDENTIALS"
                value_from {
                  secret_key_ref {
                    name = "actualbudget-secrets"
                    key  = "credentials"
                  }
                }
              }
              resources {
                requests = {
                  cpu    = "50m"
                  memory = "256Mi"
                }
                limits = {
                  memory = "1Gi"
                }
              }
              volume_mount {
                name       = "reconfirm"
                mount_path = "/reconfirm"
                read_only  = true
              }
            }
            volume {
              name = "reconfirm"
              config_map {
                name = kubernetes_config_map.reconfirm[0].metadata[0].name
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}

# State migration for the new `enabled` toggle (2026-05-13): adding
# count to these resources shifts their addresses to [0]. Without
# moved {}, Terraform would destroy+recreate. Existing http-api / bank-sync
# resources already had count, so no migration needed there.
moved {
  from = kubernetes_deployment.actualbudget
  to   = kubernetes_deployment.actualbudget[0]
}
moved {
  from = kubernetes_service.actualbudget
  to   = kubernetes_service.actualbudget[0]
}
moved {
  from = kubernetes_service.actualbudget-http-api
  to   = kubernetes_service.actualbudget-http-api[0]
}
moved {
  from = module.ingress
  to   = module.ingress[0]
}
