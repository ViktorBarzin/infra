# "Stremio Users": the people who may open the self-hosted Stremio web app and
# its streaming server at stremio.viktorbarzin.me (stacks/stremio). Created
# 2026-12-27.
#
# Access works through the stremio ingress's allowed_groups and the host's
# entry in forward-auth-apps.json, which gives it its own forward_single
# application bound to this group. Home Server Admins are let in at order 0
# anyway; wizard is listed so the group says who uses it.
#
# Membership is declared here and is authoritative. Removing a person is
# deleting a line AND revoking their sessions in the Authentik admin UI, as
# home-users.tf explains.
resource "authentik_group" "stremio_users" {
  name = "Stremio Users"
  users = [
    data.authentik_user.wizard.id,
    data.authentik_user.emo.id,
    data.authentik_user.anca.id,
  ]
}
