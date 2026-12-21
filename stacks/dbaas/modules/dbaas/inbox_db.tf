# The agent inbox's store (terminal-lobby spec 001-agent-inbox, ADR-0052 in
# terminal-lobby, research R1): messages, conversations, read state and files
# that people's agents send each other through `homelab inbox`. agent-api on
# the devvm is the database's only client; people and agents reach it only
# through agent-api's Unix socket.
#
# A static role, not an app_databases entry or a Vault static role: agent-api
# holds no Vault token, so it cannot follow the Tuesday rotation. The password
# is Vault secret/viktor pg_inbox_password. playbooks/devvm.yml renders it into
# TL_INBOX_DATABASE_URL in /etc/terminal-lobby.local.conf (root, 0640), which
# agent-api reads through its EnvironmentFile. It is ephemeral (ADR-0046), so
# no trigger sees a change there: after changing it, bump password_version and
# apply, which sets the new password; then run the devvm playbook, which
# rewrites the URL and restarts the lobby services.
# agent-api reaches Postgres through postgresql-lb (10.0.20.200:5432) with
# sslmode=require; pg_hba lets the role in through `host all all all`.

variable "pg_inbox_password" {
  type      = string
  ephemeral = true
}

resource "null_resource" "pg_inbox" {
  depends_on = [null_resource.pg_cluster_v18]

  triggers = {
    db_name          = "inbox"
    username         = "inbox"
    password_version = 1
    # Bump to re-run the script after changing it.
    script = "1"
  }

  # The password reaches no process's argv. Terraform hands it to /bin/sh in
  # the environment, which only the applying user can read
  # (/proc/<pid>/environ is 0400). The shell doubles its single quotes with
  # sed reading stdin, and its printf builtin writes the ALTER ROLE line into
  # psql's stdin.
  # CONNECTION LIMIT 4: agent-api's pgx pool, one process, three members and
  # tens of messages a day (docs/agents/databases.md, connection budget).
  # agent-api creates its tables at start from embedded migrations, as owner.
  provisioner "local-exec" {
    environment = {
      PG_INBOX_PASSWORD = var.pg_inbox_password
    }
    command = <<-EOT
      set -eu
      PRIMARY=$(kubectl --kubeconfig ${var.kube_config_path} get cluster -n dbaas ${var.pg_active_cluster} -o jsonpath='{.status.currentPrimary}')
      PW_SQL=$(printf '%s' "$PG_INBOX_PASSWORD" | sed "s/'/''/g")
      {
        cat <<'SQL'
      SELECT 'CREATE ROLE inbox LOGIN CONNECTION LIMIT 4'
        WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'inbox')\gexec
      SQL
        printf "ALTER ROLE inbox WITH LOGIN CONNECTION LIMIT 4 PASSWORD '%s';\n" "$PW_SQL"
        cat <<'SQL'
      SELECT 'CREATE DATABASE inbox OWNER inbox'
        WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'inbox')\gexec
      REVOKE CONNECT ON DATABASE inbox FROM PUBLIC;
      GRANT ALL PRIVILEGES ON DATABASE inbox TO inbox;
      SQL
      } | kubectl --kubeconfig ${var.kube_config_path} exec -i -n dbaas $PRIMARY -c postgres -- \
        psql -U postgres -v ON_ERROR_STOP=1
    EOT
  }
}
