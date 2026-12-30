# shellcheck shell=bash
# Verify checks for stacks/dawarich (docs/runbooks/verify-jobs.md): the floor
# covers the app. Point freshness is a CNPG custom query in stacks/dbaas, not a
# job of this stack.
VERIFY_GROUP="app"
VERIFY_NAMESPACES="dawarich"
VERIFY_ALERTNAMES="^Dawarich.*$"
