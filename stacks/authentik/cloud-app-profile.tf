# Cloud's `profile` scope mapping for every Cloud App's own client (cloud
# spec 002-app-sign-in, requirement signin.app-groups-only; Viktor,
# 2026-12-27: App tokens carry only that App's groups).
#
# Authentik's managed profile mapping sends every group the person is in,
# so an App's ID token and userinfo would name the person's other Apps and
# homelab groups (Home Server Admins, Cloud Operators, ...). This mapping
# sends the same name, given_name, preferred_username and nickname, and in
# `groups` only the person's direct groups that are bound to the requesting
# provider's application: the App's Users, Admins and Agents groups and the
# groups its `groups` field admits. Cloud binds those groups with
# enabled = false under policy_engine_mode "all" (app-signup.tf, "Cloud
# Apps: who may sign in"), so the binding counts here enabled or not, and
# a negated binding never counts. What reads `groups` still finds what it
# needs: app-kit's AUTH_USERS_GROUP and AUTH_MEMBER_GROUPS and
# oauth2-proxy's --allowed-group name only groups bound to the application.
#
# Cloud's reconciler finds it by name (APP_PROFILE_MAPPING in the cloud
# repo's src/reconciler/app-sign-in.ts; tests/cloud-deploy.test.sh holds the
# two equal) with its global view on scope mappings (cloud-reconciler.tf).
# Apply it before the Cloud release that names it: until it exists, a new
# App's job retries as sign_in_unavailable, and an App with objects renders
# from its row and keeps the managed mapping on its client.
# test_cloud_app_profile.py runs the expression on fake objects.
#
# Kept free of "$${" and "%%{" sequences, which HCL would interpolate.
resource "authentik_property_mapping_provider_scope" "cloud_app_profile" {
  name        = "cloud-app-profile"
  scope_name  = "profile"
  description = "Name and username; groups only those bound to the App's application"
  expression  = <<-EOT
    from authentik.policies.models import PolicyBinding

    user = request.user
    application = getattr(provider, "application", None)
    bound = []
    if application is not None:
        bound = [
            b.group.pk
            for b in PolicyBinding.objects.filter(
                target=application, negate=False, group__isnull=False
            )
        ]
    groups = []
    if bound:
        groups = sorted(g.name for g in user.groups.filter(pk__in=bound))
    return {
        "name": user.name,
        "given_name": user.name,
        "preferred_username": user.username,
        "nickname": user.username,
        "groups": groups,
    }
  EOT
}
