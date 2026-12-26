# Forgejo's database connection. The image's entrypoint writes every
# FORGEJO__<section>__<KEY> env var into /data/gitea/conf/app.ini at each start,
# so these env vars own the [database] section, and app.ini keeps whatever the
# last start wrote. Until 2026-12-26 the section lived only in app.ini.
#
# local.forgejo_db_backend is the single switch between the shared MySQL and
# the shared Postgres (docs/plans/2026-12-26-mysql-to-postgres-plan.md):
# flipping it and applying moves Forgejo, and flipping it back is the undo.
variable "mysql_host" { type = string }
variable "postgresql_host" { type = string }

locals {
  forgejo_db_backend = "postgres"

  forgejo_db = {
    mysql = {
      type   = "mysql"
      host   = "${var.mysql_host}:3306"
      secret = "forgejo-mysql-db"
    }
    postgres = {
      type   = "postgres"
      host   = "${var.postgresql_host}:5432"
      secret = "forgejo-pg-db"
    }
  }
}

# The MySQL password: static, in Vault secret/viktor (the dbaas stack sets it
# on the MySQL user forgejo).
resource "kubernetes_manifest" "forgejo_mysql_db" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "forgejo-mysql-db"
      namespace = kubernetes_namespace.forgejo.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef  = { name = "vault-kv", kind = "ClusterSecretStore" }
      target = {
        name = "forgejo-mysql-db"
        template = {
          metadata = { annotations = { "reloader.stakater.com/match" = "true" } }
          data     = { PASSWD = "{{ .password }}" }
        }
      }
      data = [{ secretKey = "password", remoteRef = { key = "viktor", property = "mysql_forgejo_password" } }]
    }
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
