# Adopts the ConfigMap that pipeline #9172 created at 21:13 UTC on 2026-12-28
# and could not record: the Woodpecker agent restarted under it mid-apply, so
# the next apply failed with "already exists". Remove this file once applied
# (docs/agents/terraform.md, "Adopting Existing Resources").
import {
  to = kubernetes_config_map.office_hosts_app
  id = "nextcloud/nextcloud-office-hosts-app"
}
