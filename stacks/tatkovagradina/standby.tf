# One-off standby on mx2 for the R730 shutdown of December 2026.
#
# Viktor asked that the shop keep taking orders while the R730 is off for
# under a day, and nothing else. mx2 (stacks/backup-mx, Oracle Always-Free,
# outside Sofia) runs a copy of the shop for that window: the same image,
# Postgres 18 and an S3 server holding a copy of the bucket, set up by hand
# under /srv/shop and removed after the window.
#
# true:  the Sofia shop and its tunnel connectors scale to 0, and the shop
#        tunnel sends tatkovagradina.com to the shop on mx2, which runs a
#        connector of the same tunnel. Only one copy of the shop takes
#        writes at a time.
# false: the normal setup.
#
# Flip it only together with the database copy: Sofia -> mx2 before the
# shutdown, mx2 -> Sofia after the boot. Runbook:
# docs/runbooks/tatkovagradina-mx2-standby.md. Delete this file and its
# three uses once the window is over.
locals {
  serve_from_mx2 = false
}
