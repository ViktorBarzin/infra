# App databases on the shared CNPG cluster (ADR-0001 in app-stack docs/adr,
# "Provisioning"). One entry per app; the key is the database name and the
# owner role (underscores). The role starts with a placeholder password that
# the Vault static role pg-<app> (stacks/vault app_db_roles.tf, pg_app_roles)
# rotates on its first run. `{ owner = "<role>" }` makes the database owned by
# another entry's role instead, for an app that needs two databases under one
# user (prowlarr). `{ extensions = ["postgis"] }` creates superuser-only
# extensions in the database (null_resource.pg_app_db_extension below).
# `{ connection_limit = <n> }` sets CONNECTION LIMIT <n> on the owner role
# (null_resource.pg_app_db_connection_limit below), so one app cannot take more
# than its share of the cluster's max_connections. Changing <n> re-runs the
# ALTER ROLE; removing the key leaves the last limit on the role, so set it to
# -1 first to lift it.
#
# Adding `<db> = {}` creates one null_resource on the next dbaas apply, which
# runs the script below once. Provisioners run only on create, and a
# null_resource is replaced only when its triggers change, so editing the
# script never re-runs it for existing entries.
#
# Other per-app databases in main.tf keep their own null_resource for now. The
# uniform ones can join this map with a one-line moved block each;
# nextcloud_todos (schema plus search_path) and verify_probe (grants) do not
# fit this shape.

locals {
  app_databases = {
    # tasks PWA (TanStack Start, ~/code/tasks). Drizzle migrations run from the
    # app's `migrate` init container.
    tasks = {}
    # wifi (TanStack Start, Forgejo viktor/wifi): London Wi-Fi devices and their
    # roles, synced to the Flint (docs/plans/2026-11-22-london-network-roles-design.md).
    # Drizzle migrations run from the `migrate` init container.
    wifi = {}
    # Date Night (TanStack Start, Forgejo viktor/datenight): ideas, dates and
    # the weekly shortlist. Migrations run from the `migrate` init container.
    datenight = {}
    # Cloud's console (TanStack Start, Forgejo viktor/cloud): Users, Projects,
    # Budgets and the change history. Project databases are not in this map;
    # Cloud's reconciler creates them as cloud_provisioner (cloud_postgres.tf).
    cloud = {}
    # HA fleet manager (TanStack Start web app + worker, Forgejo
    # viktor/ha-fleet-manager, stacks/ha-fleet-manager): Requests, the last
    # status per Site and the Show logins record. The web app's `migrate` init
    # container runs the Drizzle migrations; the worker writes the same tables.
    ha_fleet = {}
    # GlitchTip error tracker (stacks/glitchtip, ADR-0041). Migrations run
    # from the deployment's `migrate` init container.
    glitchtip = {}
    # Bambuddy, the 3D-print workshop (stacks/bambuddy). Bambuddy creates and
    # migrates its own schema at start.
    bambuddy = {}
    # Homebox, the home inventory (stacks/homebox). Homebox migrates its own
    # schema at start.
    homebox = {}
    # ntfy (stacks/ntfy): users, access rules, tokens, and the message cache if
    # one is ever enabled. ntfy creates its own schema on start (database-url,
    # v2.18+). Moved off SQLite on a block volume 2026-11-09 with ntfy's pgimport.
    ntfy = {}
    # prowlarr (stacks/servarr/prowlarr) needs a main and a log database
    # reachable by one user, so prowlarr_log is owned by the prowlarr role.
    prowlarr     = {}
    prowlarr_log = { owner = "prowlarr" }
    # reels (TanStack Start web app + Python worker, Forgejo viktor/trip-reel):
    # trips, cuts, renders and the job queue between them. Drizzle migrations
    # run from the web app's `migrate` init container.
    reels = {}
    # bite-to-watch (TanStack Start, Forgejo viktor/bite-to-watch): Meal mode,
    # meals, per-frame face measurements, Food pauses, Marks, labels and the
    # paired iPad. Drizzle migrations run from the `migrate` init container.
    bite_to_watch = {}
    # vermont-access (stacks/vermont-access, infra#176): two years of the
    # Vermont complex access-control events. The weekly CronJob creates its
    # table with CREATE TABLE IF NOT EXISTS.
    vermont_access = {}
    # infra-map (TanStack Start, Forgejo viktor/infra-map, private): Infra,
    # the 3D map of the homelab. Drizzle migrations run from the `migrate`
    # init container.
    infra_map = {}
    # wealth (TanStack Start, Forgejo viktor/wealth, private): Wealth, the
    # household finance planner that replaced fire-planner. Drizzle
    # migrations run from the `migrate` init container.
    wealth = {}
    # wrongmove (TanStack Start rebuild of Wrongmove, GitHub
    # immovika/realestate-crawler web/): listings, properties and the pg-boss
    # queue. PostGIS for the map and travel-time queries. Created before the
    # cutover so rehearsal copies load into the real target; the live Python
    # app stays on MySQL until then.
    #
    # connection_limit 40 covers every wrongmove process at a rollout's peak
    # (stacks/real-estate-crawler wrongmove-jobs.tf has the breakdown): 5 web
    # pods x 6, the worker 6, one scrape CronJob 2 = 38, plus 2 spare for a
    # second CronJob. 31 until 2026-12-26, sized for 2 web pods of 5; with 3
    # pods of 6 a rollout passed it and Postgres refused one on 2026-12-20.
    wrongmove = { extensions = ["postgis"], connection_limit = 40 }
    # tatkovagradina (TanStack Start, Forgejo viktor/tatkovagradina, private):
    # the shop demo's catalog, orders, shipments, reviews, newsletter signups
    # and its jobs table. Drizzle migrations run from the `migrate` init
    # container.
    tatkovagradina = {}
    # Listmonk for the tatkovagradina newsletter (stacks/tatkovagradina
    # listmonk.tf). Listmonk installs and upgrades its own schema; its
    # schema.sql runs CREATE EXTENSION pgcrypto, made here first as superuser.
    listmonk_tatkovagradina = { extensions = ["pgcrypto"] }
    # basket (TanStack Start, Forgejo viktor/basket): grocery Prices from UK
    # and Bulgarian Chains, Receipts and the split, with a pg-boss worker
    # (stacks/basket worker.tf). connection_limit 10 covers the peak of 9:
    # the app pod 5 (pool 4 + LISTEN), the migrate init container 1 and the
    # worker 3 (JOB_POOL_MAX).
    basket = { connection_limit = 10 }
    # jobs (TanStack Start, Forgejo viktor/jobs): recruiter replies, job
    # boards and pooled pay data, with a pg-boss worker (stacks/jobs
    # worker.tf). connection_limit 10 covers the peak of 9: the app pod 5
    # (pool 4 + LISTEN), the migrate init container 1 and the worker 3
    # (JOB_POOL_MAX).
    jobs = { connection_limit = 10 }
    # chess-coach (TanStack Start web app, pg-boss jobs pod and a Python
    # Stockfish worker, Forgejo viktor/chess-coach, stacks/chess-coach).
    # connection_limit 20 covers the peak of 15: the web pod 5 (pool 4 +
    # LISTEN), the migrate init container 1, the jobs pod 4 (JOB_POOL_MAX) and
    # the engine 5 (4 Stockfish workers + 1 heartbeat and sweep), with headroom
    # for a Recreate rollout whose old pod is still closing its connections.
    chess_coach = { connection_limit = 20 }
    # The seven apps that move here from the shared MySQL
    # (docs/plans/2026-12-26-mysql-to-postgres-plan.md). Each limit covers the
    # app's peak during a rollout: Nextcloud's 30 Apache workers plus cron,
    # Forgejo's pool of 25 plus doctor and dump runs, Shlink's 6 workers twice
    # over during a rollout, Grafana's pool of 5 plus 3.
    roundcubemail = { connection_limit = 5 }
    speedtest     = { connection_limit = 5 }
    shlink        = { connection_limit = 12 }
    grafana       = { connection_limit = 8 }
    forgejo       = { connection_limit = 30 }
    nextcloud     = { connection_limit = 32 }
    # Langfuse, the Session viewer (stacks/langfuse, ADR-0057): users,
    # organisations, projects, API keys, prompts and settings. Its web pod
    # runs the Prisma migrations at start. Session data lives in ClickHouse,
    # not here.
    langfuse = {}
    # Wardrobe (stacks/wardrobe, specs/013-wardrobe): Wardrowbe's items,
    # outfits and families. The backend pod's `migrate` init container runs
    # alembic upgrade head before the new code starts.
    wardrobe = {}
  }

  # Per-database parameter defaults: ALTER DATABASE <db> SET <parameter> =
  # '<value>' (null_resource.pg_database_setting below), keyed
  # "<db>/<parameter>". Any database on the cluster, not only the entries
  # above. A setting reaches new sessions only: an app's pooled connections
  # keep the old value until they reconnect. A session can still override it
  # with SET. Removing an entry leaves the setting in place; set the value to
  # the server default first, or RESET it by hand.
  pg_database_settings = {
    # synchronous_commit off, 2026-12-10 (Viktor approved). These four
    # databases hold data that is regenerated or low value (scraped listings,
    # DNS query logs, anime catalogue reloads, error events). Each synchronous
    # commit rewrites the current partial WAL page, so WAL written to disk
    # was 2.6-3.3x the WAL generated, and these databases made ~71% of the
    # cluster's WAL (wrongmove 49%, technitium 11%, aiostreams 8%, glitchtip
    # 2.5%). Off lets the WAL writer batch them, every wal_writer_delay
    # (200 ms). Cost: a Postgres or node crash loses up to ~0.6 s of commits
    # these apps were already told succeeded. No corruption, and replication
    # and switchovers are unaffected.
    "wrongmove/synchronous_commit"  = "off"
    "technitium/synchronous_commit" = "off"
    "aiostreams/synchronous_commit" = "off"
    "glitchtip/synchronous_commit"  = "off"
  }

  # Per-table storage parameters: ALTER TABLE <table> SET (<parameter> =
  # <value>) in <db> (null_resource.pg_table_setting below), keyed
  # "<db>/<table>/<parameter>", for a table in schema public of any database
  # on the cluster. The value lives in pg_class.reloptions: it survives an
  # app's ALTER TABLE, a table rewrite, VACUUM FULL and a dump and restore,
  # and is lost only if the app drops and creates the table again. Removing
  # an entry leaves the setting in place; RESET it by hand.
  pg_table_settings = {
    # Dawarich points, 2026-12-28 (Viktor approved, docs/plans/2026-12-27-
    # iops-ci-programme.md unit 2). Dawarich counts each user's points every
    # 6 hours (Users::PointsCounterCorrectionJob) with an index-only scan of
    # the 81 MB index_points_on_user_id_and_created_at, which reads the
    # 3.45 GB heap for every page not marked all-visible. At the default
    # scale factors autovacuum waits for 20% of 2.18M rows to change, so it
    # never ran and 17% of the pages stayed unmarked: about 130k disk reads
    # per count. At 1% it vacuums after about 22k changed or inserted rows.
    "dawarich/points/autovacuum_vacuum_scale_factor"        = "0.01"
    "dawarich/points/autovacuum_vacuum_insert_scale_factor" = "0.01"
  }

  # The entries that set a connection_limit, keyed by database.
  app_db_connection_limits = {
    for db, cfg in local.app_databases : db => {
      role             = lookup(cfg, "owner", db)
      connection_limit = cfg.connection_limit
    } if lookup(cfg, "connection_limit", null) != null
  }

  # One entry per (database, extension) pair, keyed "<db>/<extension>".
  app_db_extensions = merge([
    for db, cfg in local.app_databases : {
      for ext in lookup(cfg, "extensions", []) :
      "${db}/${ext}" => { database = db, extension = ext }
    }
  ]...)
}

resource "null_resource" "pg_app_db" {
  for_each   = local.app_databases
  depends_on = [null_resource.pg_cluster_v18]

  # Exactly these two keys: a change here replaces the resource and re-runs
  # the script.
  triggers = {
    db_name  = each.key
    username = lookup(each.value, "owner", each.key)
  }

  lifecycle {
    # The key goes unquoted into CREATE ROLE / CREATE DATABASE. A dashed app
    # slug (my-app) needs the underscore form (my_app) here.
    precondition {
      condition     = can(regex("^[a-z][a-z0-9_]*$", each.key))
      error_message = "app_databases keys are Postgres identifiers: lowercase letters, digits and underscores, starting with a letter (use my_app for the slug my-app)."
    }
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -n dbaas $PRIMARY -c postgres -- \
        bash -c '
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = '"'"'${lookup(each.value, "owner", each.key)}'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE ROLE ${lookup(each.value, "owner", each.key)} WITH LOGIN PASSWORD '"'"'changeme-vault-will-rotate'"'"'"
          psql -U postgres -tc "SELECT 1 FROM pg_catalog.pg_database WHERE datname = '"'"'${each.key}'"'"'" | grep -q 1 || \
            psql -U postgres -c "CREATE DATABASE ${each.key} OWNER ${lookup(each.value, "owner", each.key)}"
          psql -U postgres -c "GRANT ALL PRIVILEGES ON DATABASE ${each.key} TO ${lookup(each.value, "owner", each.key)}"
        '
    EOT
  }
}

# Extensions that need a superuser, such as PostGIS, which the app's owner role
# cannot create itself. A separate resource from pg_app_db, keyed on the
# (database, extension) pair, so adding an extension to an existing entry
# creates one new resource and never re-runs pg_app_db for any database.
# CREATE EXTENSION IF NOT EXISTS makes a re-run harmless.
resource "null_resource" "pg_app_db_extension" {
  for_each   = local.app_db_extensions
  depends_on = [null_resource.pg_app_db]

  triggers = {
    database  = each.value.database
    extension = each.value.extension
  }

  lifecycle {
    precondition {
      condition     = can(regex("^[a-z][a-z0-9_]*$", each.value.extension))
      error_message = "app_databases extensions are Postgres extension names: lowercase letters, digits and underscores, starting with a letter."
    }
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -n dbaas $PRIMARY -c postgres -- \
        psql -U postgres -d ${each.value.database} -v ON_ERROR_STOP=1 -c "CREATE EXTENSION IF NOT EXISTS ${each.value.extension}"
    EOT
  }
}

# CONNECTION LIMIT on an app's owner role, for the entries that set
# connection_limit. A separate resource, like the extensions, so setting a limit
# on an existing entry never re-runs pg_app_db. ALTER ROLE takes effect for new
# connections at once and restarts nothing; sessions already open stay.
resource "null_resource" "pg_app_db_connection_limit" {
  for_each   = local.app_db_connection_limits
  depends_on = [null_resource.pg_app_db]

  triggers = {
    role             = each.value.role
    connection_limit = tostring(each.value.connection_limit)
  }

  lifecycle {
    precondition {
      condition     = each.value.connection_limit == -1 || (each.value.connection_limit >= 1 && floor(each.value.connection_limit) == each.value.connection_limit)
      error_message = "app_databases connection_limit is a whole number of connections, at least 1, or -1 for no limit."
    }
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -n dbaas $PRIMARY -c postgres -- \
        psql -U postgres -v ON_ERROR_STOP=1 -c "ALTER ROLE ${each.value.role} CONNECTION LIMIT ${each.value.connection_limit}"
    EOT
  }
}

# Per-database parameter defaults from local.pg_database_settings. A separate
# resource per (database, parameter), so changing one value re-runs only its
# ALTER DATABASE. ALTER DATABASE ... SET restarts nothing and needs no reload.
resource "null_resource" "pg_database_setting" {
  for_each   = local.pg_database_settings
  depends_on = [null_resource.pg_app_db]

  triggers = {
    database  = split("/", each.key)[0]
    parameter = split("/", each.key)[1]
    value     = each.value
  }

  lifecycle {
    # Database, parameter and value go unquoted or single-quoted into SQL.
    precondition {
      condition     = can(regex("^[a-z][a-z0-9_]*/[a-z][a-z0-9_.]*$", each.key)) && can(regex("^[A-Za-z0-9_.]+$", each.value))
      error_message = "pg_database_settings keys are \"<database>/<parameter>\" in lowercase Postgres identifiers, and values are letters, digits, dots and underscores."
    }
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -n dbaas $PRIMARY -c postgres -- \
        psql -U postgres -v ON_ERROR_STOP=1 -c "ALTER DATABASE ${self.triggers.database} SET ${self.triggers.parameter} = '${self.triggers.value}'"
    EOT
  }
}

# Per-table storage parameters from local.pg_table_settings. A separate
# resource per (database, table, parameter), so changing one value re-runs
# only its ALTER TABLE. SET (...) takes a SHARE UPDATE EXCLUSIVE lock, which
# blocks no reads or writes, and autovacuum uses the new value on its next
# pass; nothing restarts.
resource "null_resource" "pg_table_setting" {
  for_each   = local.pg_table_settings
  depends_on = [null_resource.pg_app_db]

  triggers = {
    database  = split("/", each.key)[0]
    table     = split("/", each.key)[1]
    parameter = split("/", each.key)[2]
    value     = each.value
  }

  lifecycle {
    # Database, table, parameter and value go unquoted into SQL.
    precondition {
      condition     = can(regex("^[a-z][a-z0-9_]*/[a-z][a-z0-9_]*/[a-z][a-z0-9_.]*$", each.key)) && can(regex("^[A-Za-z0-9_.]+$", each.value))
      error_message = "pg_table_settings keys are \"<database>/<table>/<parameter>\" in lowercase Postgres identifiers, and values are letters, digits, dots and underscores."
    }
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -n dbaas $PRIMARY -c postgres -- \
        psql -U postgres -d ${self.triggers.database} -v ON_ERROR_STOP=1 -c "ALTER TABLE public.${self.triggers.table} SET (${self.triggers.parameter} = ${self.triggers.value})"
    EOT
  }
}
