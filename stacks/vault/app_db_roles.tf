# Vault static roles for app databases (ADR-0001 in app-stack docs/adr,
# "Provisioning"). The databases and roles come from the dbaas app_databases
# map. Each role pg-<key> is also appended to the postgresql connection's
# allowed_roles in main.tf.
#
# A variable with a default rather than a local, because the entries mix
# rotation_period and rotation_schedule and optional() fills the gaps with null.
# New apps take a free Tuesday slot from the table in main.tf, e.g.
#   myapp = { username = "myapp", rotation_schedule = "41 10 * * TUE", rotation_window = 3600 }
# With a window, Vault rotates a schedule slot it missed only while that slot's
# window is still open, so switching an existing role outside the window does
# not rotate at apply time.

variable "pg_app_roles" {
  description = "Vault static roles for app databases (ADR-0001, Provisioning). Key = role suffix with hyphens (pg-<key>)."
  type = map(object({
    username          = string
    rotation_period   = optional(number)
    rotation_schedule = optional(string)
    rotation_window   = optional(number)
  }))
  default = {
    # Slot table: "Static role rotation slots" in main.tf.
    tasks          = { username = "tasks", rotation_schedule = "39 10 * * TUE", rotation_window = 3600 }
    cloud          = { username = "cloud", rotation_schedule = "17 10 * * TUE", rotation_window = 3600 }
    glitchtip      = { username = "glitchtip", rotation_schedule = "42 10 * * TUE", rotation_window = 3600 }
    ntfy           = { username = "ntfy", rotation_schedule = "44 10 * * TUE", rotation_window = 3600 }
    prowlarr       = { username = "prowlarr", rotation_schedule = "13 10 * * TUE", rotation_window = 3600 }
    reels          = { username = "reels", rotation_schedule = "15 10 * * TUE", rotation_window = 3600 }
    bite-to-watch  = { username = "bite_to_watch", rotation_schedule = "1 10 * * TUE", rotation_window = 3600 }
    vermont-access = { username = "vermont_access", rotation_schedule = "19 10 * * TUE", rotation_window = 3600 }
    infra-map      = { username = "infra_map", rotation_schedule = "21 10 * * TUE", rotation_window = 3600 }
    datenight      = { username = "datenight", rotation_schedule = "23 10 * * TUE", rotation_window = 3600 }
    bambuddy       = { username = "bambuddy", rotation_schedule = "25 10 * * TUE", rotation_window = 3600 }
    wifi           = { username = "wifi", rotation_schedule = "27 10 * * TUE", rotation_window = 3600 }
    wealth         = { username = "wealth", rotation_schedule = "29 10 * * TUE", rotation_window = 3600 }
    homebox        = { username = "homebox", rotation_schedule = "31 10 * * TUE", rotation_window = 3600 }
    ha-fleet       = { username = "ha_fleet", rotation_schedule = "33 10 * * TUE", rotation_window = 3600 }
    # The shop and its Listmonk share one slot: one namespace, one restart.
    tatkovagradina          = { username = "tatkovagradina", rotation_schedule = "3 10 * * TUE", rotation_window = 3600 }
    listmonk-tatkovagradina = { username = "listmonk_tatkovagradina", rotation_schedule = "3 10 * * TUE", rotation_window = 3600 }
    # Same slot as pg-wrongmove-readonly: one consumer, one restart.
    wrongmove = { username = "wrongmove", rotation_schedule = "18 10 * * TUE", rotation_window = 3600 }
    basket    = { username = "basket", rotation_schedule = "5 10 * * TUE", rotation_window = 3600 }
    # The app and its worker (stacks/jobs): one slot, one restart.
    jobs = { username = "jobs", rotation_schedule = "36 10 * * TUE", rotation_window = 3600 }
    # Chess Coach web, jobs and engine (stacks/chess-coach): one slot.
    chess-coach = { username = "chess_coach", rotation_schedule = "11 10 * * TUE", rotation_window = 3600 }
    # Apps moving from MySQL (plan 2026-12-26). Each takes its old mysql-<app>
    # slot, so the app restarts once; Forgejo and Roundcube had no MySQL role
    # and take free slots.
    roundcubemail = { username = "roundcubemail", rotation_schedule = "22 10 * * TUE", rotation_window = 3600 }
    speedtest     = { username = "speedtest", rotation_schedule = "16 10 * * TUE", rotation_window = 3600 }
    shlink        = { username = "shlink", rotation_schedule = "24 10 * * TUE", rotation_window = 3600 }
    grafana       = { username = "grafana", rotation_schedule = "2 10 * * TUE", rotation_window = 3600 }
    forgejo       = { username = "forgejo", rotation_schedule = "9 10 * * TUE", rotation_window = 3600 }
    nextcloud     = { username = "nextcloud", rotation_schedule = "14 10 * * TUE", rotation_window = 3600 }
    # Langfuse web and worker (stacks/langfuse): one slot, one restart.
    langfuse = { username = "langfuse", rotation_schedule = "7 10 * * TUE", rotation_window = 3600 }
    # Wardrobe's backend pod: api, worker and image-worker (stacks/wardrobe).
    wardrobe = { username = "wardrobe", rotation_schedule = "43 10 * * TUE", rotation_window = 3600 }
    # Not an app_databases entry: the read-only login on the wrongmove
    # database for Wrongmove's gate checks (stacks/dbaas wrongmove_readonly.tf).
    # Wrongmove's slot; no pod reads it, so its rotation restarts nothing.
    wrongmove-readonly = { username = "wrongmove_readonly", rotation_schedule = "18 10 * * TUE", rotation_window = 3600 }
    # Not an app_databases entry: the read-only login on the tv database for
    # tv contributors on the devvm (stacks/dbaas tv_readonly.tf). tv's slot;
    # no pod reads it, so its rotation restarts nothing.
    tv-readonly = { username = "tv_readonly", rotation_schedule = "0 10 * * TUE", rotation_window = 3600 }
  }
}

# Consumed by each app's `<name>-db-creds` ExternalSecret
# (remoteRef static-creds/pg-<key>), mounted as a file the app reads on every
# new connection.
resource "vault_database_secret_backend_static_role" "pg_app" {
  for_each          = var.pg_app_roles
  backend           = vault_mount.database.path
  db_name           = vault_database_secret_backend_connection.postgresql.name
  name              = "pg-${each.key}"
  username          = each.value.username
  rotation_period   = each.value.rotation_period
  rotation_schedule = each.value.rotation_schedule
  rotation_window   = each.value.rotation_window
}
