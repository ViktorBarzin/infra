# shellcheck shell=bash
# Verify checks for stacks/payslip-ingest (docs/runbooks/verify-jobs.md): the
# floor covers the app. Payslip freshness is a CNPG custom query in
# stacks/dbaas, not a job of this stack.
VERIFY_GROUP="app"
VERIFY_NAMESPACES="payslip-ingest"
VERIFY_ALERTNAMES="^Payslip.*$"
