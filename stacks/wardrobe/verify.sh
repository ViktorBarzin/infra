# shellcheck shell=bash
# Verify checks for stacks/wardrobe (docs/runbooks/verify-jobs.md). The floor
# covers the rollout of both Deployments and the two ingresses. A Renovate bump
# runs forward-only Alembic migrations in the backend's init container, so the
# checks below prove the new image reached the database and kept sign-in
# wired: readiness runs SELECT 1, and /api/v1/auth/config must still name the
# Authentik issuer and the iPhone app's client.
VERIFY_GROUP="app"
VERIFY_NAMESPACES="wardrobe"

verify_component() {
  local api=http://wardrobe-backend.wardrobe.svc.cluster.local:8000
  check "API reaches its database" expect_http "$api/api/v1/health/ready" '200'
  check "auth config names the Authentik issuer" expect_body "$api/api/v1/auth/config" '"issuer_url" *: *"https://authentik\.viktorbarzin\.me/application/o/wardrobe'
  check "auth config names the mobile client" expect_body "$api/api/v1/auth/config" '"client_id" *: *"wardrobe-mobile"'
  check "API route through Traefik" expect_ingress wardrobe.viktorbarzin.me /api/v1/health '200'
}
