# The GlitchTip organization for Cloud Apps (plan
# docs/plans/2026-12-05-zero-setup-error-reports.md). Cloud's reconciler
# creates two projects per App in it through the REST API, as the service
# user cloud-reconciler. GlitchTip checks a token only against the user's
# organization role, never its teams, so the projects of org viktor stay out
# of reach only because this user belongs to org cloud alone.
#
# What the shell script makes, all get-or-create, so a re-run changes nothing:
#   - org cloud, with every owner of org viktor as an owner, so the
#     dashboard lists it next to viktor;
#   - team apps, which project creation needs (POST /api/0/teams/cloud/apps/projects/);
#   - user cloud-reconciler (no usable password, no sign-in), Admin of org
#     cloud and member of team apps;
#   - its API token, scopes project:read, project:write, project:admin,
#     team:read, which goes to Vault secret/cloud/system glitchtip_token
#     through stdin. stacks/authentik cloud_system_carried_keys keeps it
#     there, and stacks/cloud hands it to the reconciler as a file.
#
# Bump `version` to run the script again.
resource "terraform_data" "cloud_org" {
  triggers_replace = { version = 1 }

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      token=$(kubectl --kubeconfig ${var.kube_config_path} -n ${local.namespace} exec -i deploy/glitchtip -c glitchtip -- ./manage.py shell <<'PY' | tail -1 | tr -d '\n'
      from apps.api_tokens.models import APIToken
      from apps.organizations_ext.constants import OrganizationUserRole
      from apps.organizations_ext.models import Organization, OrganizationOwner, OrganizationUser
      from apps.teams.models import Team
      from apps.users.models import User

      org, _ = Organization.objects.get_or_create(slug="cloud", defaults={"name": "cloud"})
      for owner in OrganizationUser.objects.filter(organization__slug="viktor", role=OrganizationUserRole.OWNER):
          ou, _ = OrganizationUser.objects.update_or_create(
              user=owner.user, organization=org, defaults={"role": OrganizationUserRole.OWNER})
          OrganizationOwner.objects.get_or_create(organization=org, defaults={"organization_user": ou})

      user, created = User.objects.get_or_create(
          email="cloud-reconciler@glitchtip.invalid", defaults={"name": "cloud-reconciler"})
      if created:
          user.set_unusable_password()
          user.save()
      member, _ = OrganizationUser.objects.update_or_create(
          user=user, organization=org, defaults={"role": OrganizationUserRole.ADMIN})
      team, _ = Team.objects.get_or_create(slug="apps", organization=org)
      team.members.add(member)

      token = APIToken.objects.filter(user=user, label="cloud-reconciler").first()
      if token is None:
          token = APIToken.objects.create(user=user, label="cloud-reconciler")
      token.add_permissions(["project:read", "project:write", "project:admin", "team:read"])
      print(token.token)
      PY
      )
      if [[ ! "$token" =~ ^[0-9a-f]{64}$ ]]; then
        echo "GlitchTip did not return a token" >&2
        exit 1
      fi
      printf %s "$token" | vault kv patch -method=rw secret/cloud/system glitchtip_token=- >/dev/null
      unset token
    EOT
  }
}
