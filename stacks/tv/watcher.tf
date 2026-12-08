# Credentials the tv issue filers need in this namespace: tv-control's
# Watcher and daily source probe (typescript.tf), which file `broken` +
# `channel-source` issues on viktor/infra, and every Role's #alerts lines
# (TV_SLACK_WEBHOOK). The Python Watcher Deployment that gave this file its
# name was deleted on 2026-12-08. The Secret keeps the name
# `tv-guard-secrets` and this resource keeps its address: it was created for
# the hourly source-guard CronJob (tv-source-guard.tf), which tv plan
# 2026-11-01-f1-channels-build retired. Renaming either would recreate a
# Secret the Roles mount, for no change in what it holds.
#
# forgejo_token stays on ci/global, and that is a deliberate choice rather than
# the old default left in place. The obvious move was to hand the filers the
# claude-agent-service agent token, since that account already writes issues.
# It would break the dispatch the issue exists to start: that account IS the
# fixer's bot identity (FIXER_BOT_ACTOR=infra-agent, stacks/claude-agent-service
# /main.tf), and the webhook refuses the bot's own actions before every other
# gate (claude-agent-service/app/fixer/gates.py, `if delivery.actor ==
# bot_actor: return Verdict.OWN_ACTION`). An issue filed with it would be
# delivered, recognised as the bot's own, and never dispatched.
#
# ci/global's token is `viktor`, the repo owner, so it clears both gates the
# webhook applies to the filer: it is not the bot actor, and
# ForgejoClient.trusted_actors() is the collaborator set plus the owner. Scope
# was measured on 2026-09-05: POST to a non-existent issue's comments
# distinguishes the two tokens without writing anything:
#
#   forgejo_repo_token  -> 404 IsErrIssueNotExist   (write:issue present)
#   forgejo_push_token  -> 403 "token does not have at least one of required
#                               scope(s): [write:issue]"
#
# The cost of this choice is that the issues read as filed by Viktor. The
# filers say so in the title marker and the body, and #alerts carries the same
# event, so the audit trail is kept; a dedicated Forgejo account for them would
# be cleaner if one is ever created.
#
# slack_webhook is the shared #alerts incoming webhook, projected here the way
# goldmane-edge-aggregator projects it rather than minted fresh.
resource "kubernetes_manifest" "tv_guard_secrets" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "tv-guard-secrets"
      namespace = "tv"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "tv-guard-secrets"
      }
      data = [
        {
          # `viktor`: carries write:issue, and is NOT the fixer's bot actor, so
          # an issue the Watcher or the daily probe files survives the
          # webhook's loop guard. See the block comment above before
          # repointing this at the agent account.
          secretKey = "forgejo_token"
          remoteRef = {
            key      = "ci/global"
            property = "forgejo_repo_token"
          }
        },
        {
          # The #alerts incoming webhook (same URL Alertmanager and the
          # goldmane digest post with; no new webhook, no new Slack app).
          secretKey = "slack_webhook"
          remoteRef = {
            key      = "viktor"
            property = "alertmanager_slack_api_url"
          }
        },
      ]
    }
  }
  depends_on = [kubernetes_namespace.tv]
}
