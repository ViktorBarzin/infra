# shellcheck shell=bash
# Verify checks for stacks/claude-agent-service (docs/runbooks/verify-jobs.md):
# the floor covers the Deployments. Token expiry is a recording rule in
# stacks/monitoring, not a job of this stack.
VERIFY_GROUP="app"
VERIFY_NAMESPACES="claude-agent"
VERIFY_ALERTNAMES="^ClaudeOAuthToken.*$"
