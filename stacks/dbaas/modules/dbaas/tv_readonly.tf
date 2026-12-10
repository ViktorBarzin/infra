# tv_readonly: a SELECT-only login on the tv database (main.tf,
# null_resource.pg_tv_db), for tv contributors who read live data from the
# devvm instead of exec-ing psql into the primary (emo, approved by Viktor
# 2026-12-10). SELECT on schema public, also on tables the tv server adds
# later; sessions default to read-only; no temporary tables; 120 s statement
# timeout; connection limit 2. The SQL is tv_readonly.sql, which
# tests/tv-readonly.test.sh runs against a real PostgreSQL 18.
#
# The password is set by Vault (static role `pg-tv-readonly`,
# stacks/vault app_db_roles.tf). Nothing in the cluster reads it: a person
# on the devvm reads database/static-creds/pg-tv-readonly (policy
# projects-emo) and connects through postgresql-lb.
resource "null_resource" "pg_tv_readonly" {
  depends_on = [null_resource.pg_tv_db]

  triggers = {
    username = "tv_readonly"
    # A change to the SQL re-runs it; every statement is idempotent.
    sql = filesha1("${path.module}/tv_readonly.sql")
  }

  provisioner "local-exec" {
    command = <<-EOT
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      kubectl --kubeconfig ${var.kube_config_path} exec -i -n dbaas $PRIMARY -c postgres -- \
        psql -U postgres -X -v ON_ERROR_STOP=1 <"${path.module}/tv_readonly.sql"
    EOT
  }
}
