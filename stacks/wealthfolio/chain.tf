############################################################################
# The wealthfolio chain: prices, copy, net worth on the Apple Watch (ADR-0034).
#
# Runs in the wealthfolio pod's pg-sync sidecar (main.tf), whose busybox crond
# calls files/chain.sh:
#   weekdays 07:00-21:45 UTC, every 15 min: refresh_prices.py (Wealthfolio
#     fetches quotes and recalculates; the script waits for the completion
#     event), then the SQLite -> Postgres copy, then net_worth_to_ha.py;
#   other hours, at :07: the copy, then net_worth_to_ha.py.
# net_worth_to_ha.py POSTs sensor.net_worth to ha-sofia only when HA's copy,
# read with one GET, differs. A state POSTed through /api/states does not
# survive an HA restart, so the GET's 404 is also what restores it then.
# Logic and tests: files/*.py, files/test_*.py. Until 2026-12-28 these were
# two CronJobs (wealthfolio-daily-sync, net-worth-to-ha) 2 and 4 min apart
# from the copy, 100+ pods a day.
############################################################################

# ha-sofia long-lived token, read from its canonical home (secret/openclaw ->
# skill_secrets JSON, the same value tuya-bridge and openclaw use).
resource "kubernetes_manifest" "ha_sofia_token_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "ha-sofia-token"
      namespace = "wealthfolio"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "ha-sofia-token"
        template = {
          data = {
            HA_TOKEN = "{{ .skill_secrets | fromJson | dig \"home_assistant_sofia_token\" \"\" }}"
          }
        }
      }
      data = [{
        secretKey = "skill_secrets"
        remoteRef = {
          key      = "openclaw"
          property = "skill_secrets"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.wealthfolio]
}

# The chain's scripts, shipped verbatim from files/. A change here rolls the
# wealthfolio pod (Reloader); until then kubelet refreshes the mounted files.
resource "kubernetes_config_map_v1" "chain" {
  metadata {
    name      = "wealthfolio-chain"
    namespace = kubernetes_namespace.wealthfolio.metadata[0].name
  }
  data = {
    "chain.sh"           = file("${path.module}/files/chain.sh")
    "refresh_prices.py"  = file("${path.module}/files/refresh_prices.py")
    "net_worth_to_ha.py" = file("${path.module}/files/net_worth_to_ha.py")
  }
}
