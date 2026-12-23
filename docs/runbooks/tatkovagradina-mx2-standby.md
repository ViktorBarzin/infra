# tatkovagradina on mx2 during the R730 shutdown (temporary)

The shop keeps taking orders while the R730 is off. Everything else may be
down. This is a one-off for the shutdown of December 2026; the
planned-maintenance design (ADR-0053) replaces it later.

## How it works

| Piece | Sofia (normal) | mx2 (window) |
|---|---|---|
| Shop | `tatkovagradina` Deployment, 1 pod | same image under podman, unit `shop-app` |
| Database | CNPG `tatkovagradina` | Postgres 18.6 container `shop-pg`, data in `/srv/shop/pgdata` |
| Bucket | Garage `tatkovagradina` | `rclone serve s3` on `127.0.0.1:9000`, unit `shop-s3`, files in `/srv/shop/bucket` |
| Tunnel `tatkovagradina-shop` | 2 connectors to Traefik | 1 connector, unit `shop-tunnel`, origin `http://127.0.0.1:3000` |
| Mail, couriers, Cloudflare | Brevo, Speedy, Cloudflare API | the same, they are outside Sofia |

`local.serve_from_mx2` in `stacks/tatkovagradina/standby.tf` switches the
Sofia side: shop and connectors to 0 and the tunnel origin to mx2. Only one
side runs the shop at a time, and the data moves with it.

While on mx2, Authentik, Listmonk and Rybbit are down. What a person sees:

| Who | Behaviour |
|---|---|
| Customer | Browse, cart, checkout and order tracking work. Sign-in uses an emailed code through Brevo, so it works. A newsletter sign-up is accepted and reaches Listmonk after the failback. |
| Admin already signed in | Keeps admin rights. The 15-minute membership re-check cannot reach Authentik, so the last answer stands. |
| Admin signing in | `/api/auth/start` waits about 2 minutes, then fails. The rest of the shop stays fast meanwhile. |

The first minutes on mx2 can be slow. On start the app publishes its build
assets, and mx2 swaps the database back in. In a test, a page took 60 s
and the tunnel reconnected once. After that, pages took 0.2-1.1 s.

Do not open a `homelab maintenance` window for the same shutdown. Its marker
makes `scripts/tg` refuse the `tatkovagradina` stack, and the failback apply
would then fail.

## Kit

The scripts live on the devvm in `~wizard/.cache/shop-mx2/` (mode 700, not in
git, because they are used once): `cutover.sh`, `failback.sh`,
`db-to-mx2.sh`, `sync-bucket-down.sh`, `render-app-env.sh`, `units/`.
mx2 holds the units and secrets in `/srv/shop` (mode 700). SSH:
`ssh -i ~/.ssh/backup-mx ubuntu@92.5.132.215`.

## Cutover, just before the shutdown

1. `presence claim host:mx2` and `stack:tatkovagradina`.
2. In an infra worktree, set `serve_from_mx2 = true` and commit it.
3. `~/.cache/shop-mx2/cutover.sh <worktree>`. It applies the switch, copies
   the bucket and database (row counts must match), starts the shop and the
   connector on mx2, and checks `https://tatkovagradina.com` serves a live
   page, not the Worker's saved copy.
4. Push the commit with `[ci skip]`.
5. Place no test order. Check a product page and the cart in a browser.

Orders pause from the moment the apply stops the Sofia pod until the mx2
connector is up. The edge Worker shows saved pages in that time. The steps
in the pause, timed on a copy: pod stop up to 30 s, final bucket pass 5-8 s,
database copy 10-14 s (one outlier took 4 min), shop start 11 s. Expect about
2 minutes. The apply's refresh, about 100 s, runs before the pod stops.

## Failback, after the R730 is back

The Sofia shop stays at 0 after the boot, because the switch is still on.

1. Set `serve_from_mx2 = false` and commit it.
2. `~/.cache/shop-mx2/failback.sh <worktree>`. It stops the shop on mx2,
   saves a Sofia dump, restores the mx2 database into CNPG in one
   transaction, checks row counts, copies new bucket files to Garage,
   applies the switch, and stops the mx2 connector.
3. Push the commit with `[ci skip]`.

If the restore fails, nothing in CNPG changed (single transaction). Start the
mx2 shop again with `sudo systemctl start shop-app` before you investigate.

## Teardown

On mx2: stop and remove `shop-pg` and `shop-s3`, delete `/srv/shop`,
`/usr/local/bin/rclone-shop`, the `/swapfile-shop` line in `/etc/fstab` and the
file, then `apt-get purge podman`. In this repo: delete `standby.tf`, its three
uses, and this runbook.
