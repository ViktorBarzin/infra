# wrongmove_readonly: a SELECT-only login on the wrongmove database
# (app_databases.tf), for Wrongmove's SQL task checks and data gates, which
# read the live database after the cutover of 2026-12-02 and must not be able
# to write. SELECT on schema public, also on tables the migrations add later;
# sessions default to read-only; no temporary tables; 120 s statement
# timeout; connection limit 2. The SQL is wrongmove_readonly.sql, which
# tests/wrongmove-readonly.test.sh runs against a real PostgreSQL 18.
#
# The password is set by Vault (static role `pg-wrongmove-readonly`,
# stacks/vault app_db_roles.tf). Nothing in the cluster reads it: a person
# or script on the devvm reads database/static-creds/pg-wrongmove-readonly
# and connects through postgresql-lb.
resource "null_resource" "pg_wrongmove_readonly" {
  depends_on = [null_resource.pg_app_db]

  triggers = {
    username = "wrongmove_readonly"
    # A change to the SQL re-runs it; every statement is idempotent.
    sql = filesha1("${path.module}/wrongmove_readonly.sql")
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -i -n dbaas $PRIMARY -c postgres -- \
        psql -U postgres -X -v ON_ERROR_STOP=1 <"${path.module}/wrongmove_readonly.sql"
    EOT
  }
}
