# Forgejo's database connection. The image's entrypoint writes every
# FORGEJO__<section>__<KEY> env var into /data/gitea/conf/app.ini at each start,
# so these env vars own the [database] section, and app.ini keeps whatever the
# last start wrote. Until 2026-12-26 the section lived only in app.ini.
#
# Forgejo ran on the shared MySQL until 2026-12-26
# (docs/plans/2026-12-26-mysql-to-postgres-plan.md). Its MySQL schema and user
# were dropped on 2026-12-27; the final dump is
# /srv/nfs/mysql-backup/archive/forgejo_final_2026-12-27.sql.gz on the PVE host.
variable "postgresql_host" { type = string }

locals {
  forgejo_db = {
    type   = "postgres"
    host   = "${var.postgresql_host}:5432"
    secret = "forgejo-pg-db"
  }
}

# The Postgres password: Vault static role pg-forgejo, rotated Tuesday 10:09.
# Reloader restarts Forgejo when it changes (about 80 s of git and CI outage).
resource "kubernetes_manifest" "forgejo_pg_db" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "forgejo-pg-db"
      namespace = kubernetes_namespace.forgejo.metadata[0].name
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef  = { name = "vault-database", kind = "ClusterSecretStore" }
      target = {
        name = "forgejo-pg-db"
        template = {
          metadata = { annotations = { "reloader.stakater.com/match" = "true" } }
          data     = { PASSWD = "{{ .password }}" }
        }
      }
      data = [{ secretKey = "password", remoteRef = { key = "static-creds/pg-forgejo", property = "password" } }]
    }
  }
}
