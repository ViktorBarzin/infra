# Load the per-user long-lived Claude setup-token (materialized by claude-auth-sync
# from the user's OWN Vault path) so interactive `claude` uses it too — matching
# start-claude.sh + t3-serve@.service. Per-user ($HOME), guarded, no-op without a
# token. NEVER a shared token (that would collapse identities; see runbook
# docs/runbooks/claude-auth-renew-workstation.md).
# A user switched to the agent pool (roster agent_pool; the key file below)
# signs in through the Pool's apiKeyHelper. With the setup-token also set, every
# new Claude Code session warns that both are set, so it is left out, and one
# inherited from a parent is dropped. Switching back removes the key file.
_cc_oauth_env="$HOME/.config/claude-auth-sync/claude-oauth.env"
if [ -r "$HOME/.config/agent-pool/client-key" ]; then
  unset CLAUDE_CODE_OAUTH_TOKEN
elif [ -r "$_cc_oauth_env" ]; then
  set -a; . "$_cc_oauth_env"; set +a
fi
unset _cc_oauth_env
