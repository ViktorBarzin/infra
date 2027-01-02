# The agent inbox's store (agent-inbox spec 001-agent-inbox, ADR-0001 in
# viktor/agent-inbox, research R1 and R20): messages, conversations, read state,
# deliveries and files that people's agents send each other through
# `homelab inbox`. The agent-inbox daemon on the devvm is the database's only
# client; people and agents reach it only through its Unix socket,
# /run/agent-inbox/inbox.sock. Until 2027-01 terminal-lobby's agent-api held
# this role and database; agent-inbox took them over unchanged, so message and
# conversation ids carry on.
#
# A static role, not an app_databases entry or a Vault static role: agent-inbox
# holds no Vault token, so it cannot follow the Tuesday rotation. The password
# is Vault secret/viktor pg_inbox_password. playbooks/devvm.yml renders it into
# AGENT_INBOX_DATABASE_URL in /etc/agent-inbox.conf (root:agent-inbox, 0640),
# which agent-inbox reads through its EnvironmentFile. It is ephemeral
# (ADR-0046), so no trigger sees a change there: after changing it, bump
# password_version and apply, which sets the new password; then run the devvm
# playbook, which rewrites the URL and restarts agent-inbox
# (docs/runbooks/agent-inbox.md).
# agent-inbox reaches Postgres through postgresql-lb (10.0.20.200:5432) with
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
    # 2: CONNECTION LIMIT from 4 to 8 for the agent-inbox cutover.
    script = "2"
  }

  # The password reaches no process's argv. Terraform hands it to /bin/sh in
  # the environment, which only the applying user can read
  # (/proc/<pid>/environ is 0400). The shell doubles its single quotes with
  # sed reading stdin, and its printf builtin writes the ALTER ROLE line into
  # psql's stdin.
  # CONNECTION LIMIT 8: agent-inbox's pgx pool of 3, plus terminal-lobby
  # agent-api's pool of 3 while both run on this database during the cutover
  # (agent-inbox research R25), four members and tens of messages a day
  # (docs/agents/databases.md, connection budget). agent-inbox creates its
  # tables at start from embedded migrations, as owner.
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
      SELECT 'CREATE ROLE inbox LOGIN CONNECTION LIMIT 8'
        WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'inbox')\gexec
      SQL
        printf "ALTER ROLE inbox WITH LOGIN CONNECTION LIMIT 8 PASSWORD '%s';\n" "$PW_SQL"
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
