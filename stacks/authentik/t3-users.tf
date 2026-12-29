# "T3 Users" group — gates the devvm Claude Code Workstation (t3.viktorbarzin.me)
# at the Authentik edge (the branch in admin-services-restriction.tf). The group
# is created WITH its members atomically so enabling the gate can never lock
# everyone (incl. wizard) out.
#
# emo / wizard are NOT Terraform-managed authentik_user resources in this stack,
# so they're looked up by username — which in this Authentik instance IS the
# user's email (verified live 2026-06-08): vbarzin@gmail.com, etc.
#
# Membership is in HCL for now (matches the roster's users). FUTURE: when the
# devvm provisioner reconciles T3 Users membership from roster.yaml via the
# Authentik API, drop the `users` arg here so TF owns only the group's existence
# — which would also mean a roster removal revoked the group by itself, rather
# than needing the two edits that 2026-08-17 needed.

data "authentik_user" "wizard" {
  username = "vbarzin@gmail.com"
}

data "authentik_user" "emo" {
  username = "emil.barzin@gmail.com"
}

// ancamilea (ancaelena98@gmail.com) left this group on 2026-08-17 and came back
// on 2026-12-29, both times through the Authentik API, as membership is not
// asserted here (see `users` below).

resource "authentik_group" "t3_users" {
  name = "T3 Users"
  # BOOTSTRAP MEMBERSHIP ONLY (2026-08-17). Membership is now driven from
  # Authentik itself — whoever adds or removes someone in the UI or over the API
  # is the author, and `.woodpecker/t3-membership-sync.yml` reconciles the roster
  # to match within 15 minutes. Terraform therefore stops asserting this list.
  #
  # `ignore_changes` rather than dropping the argument: these two ids are what
  # makes a FRESH create safe (a group created empty while the edge gate is on
  # locks everyone out, including wizard — the reason it was written atomically in
  # the first place), and omitting the attribute risks the provider sending an
  # empty list on the next apply. This way the create still seeds the two
  # administrators and every later apply leaves live membership alone.
  users = [
    data.authentik_user.wizard.id,
    data.authentik_user.emo.id,
  ]
  lifecycle {
    ignore_changes = [users]
  }
}
