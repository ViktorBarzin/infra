# Can tatkovagradina.com leave the homelab for a free tier in Ivan's account? (2026-12-21)

Read-only research. I signed up for nothing and changed nothing. App facts come from `~/code/tatkovagradina` at `97d93f0` and from `stacks/tatkovagradina/`. I read every vendor page on 2026-12-21. A claim marked **inference** is mine and not from a source.

## Answer

**Yes, on one Oracle Always-Free VM in Ivan's own tenancy.** It runs the current image, its own Postgres, a small local S3 server and cloudflared. This is the mx2 rehearsal setup, moved to Ivan's account. Cloudflare (DNS, tunnel, outage Worker, Web Analytics) and Brevo are already in Ivan's accounts. Before the move the code needs two changes: admin sign-in without Authentik, and the `@viktorbarzin/*` packages copied into the repo. No free PaaS tier fits a production shop with an always-running jobs worker.

## What the shop needs at run time

| Need | Fact | Source |
|---|---|---|
| Runtime | Bun 1.4.3 distroless image, **linux/amd64 only**; the Dockerfile copies `/usr/lib/x86_64-linux-gnu/libstdc++.so.6` for sharp | `Dockerfile` line 45, `.github/workflows/build.yml` line 201 |
| Image resizer | `sharp` 0.35.6 (libvips), two decodes at a time. Idle about 80 MiB, 211 MiB after a burst of about 150 resizes; OOM-killed once above 256 MiB | `package.json`, `stacks/tatkovagradina/main.tf` lines 56-66 |
| Live use today | app 12m CPU / 124 MiB, cloudflared 19 MiB x2, Listmonk 21 MiB | `kubectl top pods -n tatkovagradina`, 2026-12-21 |
| Always-on process | The jobs worker polls Postgres every 2 s (`JOBS_POLL_MS` 2000). Cart reminders run every 15 min, review requests hourly, tracking every 2 h | `src/server/env.server.ts` line 719, `docs/architecture.md` |
| Postgres session | One `LISTEN` connection per process for realtime and edge purges, plus a pool of 4 | `src/server/realtime.server.ts`, `src/server/db.server.ts` |
| S3 | Get, Put, Delete and multipart Upload, path-style, any endpoint | `src/server/bucket.server.ts` |
| Admin sign-in | better-auth with Authentik OIDC. Admin = Authentik group in the `groups` claim; also calls the Authentik API | `src/server/env.server.ts` lines 437-475, `@viktorbarzin/auth` `app-auth.js` |
| Build | `@viktorbarzin/*` (8 packages) install from `forgejo.viktorbarzin.me` | `bunfig.toml` |
| Error reports | `SENTRY_DSN` points at the homelab GlitchTip, not sentry.io | `stacks/tatkovagradina/telemetry.tf` |
| Optional | Listmonk and Rybbit: unset URLs make the newsletter sync defer and visits fall back. Cloudflare Web Analytics is already the first traffic source | `env.server.ts` lines 284-288, 994-998; `src/server/traffic/merge.server.ts` |

## Hosts compared

| Option | Free allowance | Sleep | Card | Reclaim / suspension | Runs the shop as is? | Source |
|---|---|---|---|---|---|---|
| **Oracle E2.1.Micro** | 2 VMs, 1/8 OCPU, 1 GB, 50 Mbps; 200 GB block total; 10 TB egress | No | **Yes**, for identity; "not charged unless you upgrade" | Reclaimed if p95 CPU <20% **and** network <20% for 7 days | **Yes** (amd64). The 1 GB is tight: the rehearsal needed a 2 GB swap file | [resourceref](https://docs.oracle.com/en-us/iaas/Content/FreeTier/resourceref.htm), [freetier](https://docs.oracle.com/en-us/iaas/Content/FreeTier/freetier.htm) |
| **Oracle A1.Flex** | 2 OCPU, 12 GB total (Arm) | No | Yes | Same, plus memory <20% | Needs an arm64 build and a Dockerfile fix. Bun and sharp ship linux-arm64 builds. All 3 Frankfurt ADs said `OUT_OF_HOST_CAPACITY` today (Viktor's tenancy) | same; [Bun](https://bun.com/docs/installation), [sharp](https://sharp.pixelplumbing.com/install/), [offload research](2026-12-21-degraded-mode-offload-targets.md) |
| GCP e2-micro | 1 VM, US regions only, 30 GB disk, **1 GB egress/month** | No | Yes (billing account) | Past free limits "billed at standard rates" | Yes, but US-only and the 1 GB egress through the tunnel would likely bill (**inference**) | [GCP free](https://docs.cloud.google.com/free/docs/free-cloud-features) |
| Koyeb free | 1 instance, 512 MB, 0.1 vCPU, Frankfurt | To zero after 1 h without traffic | Not stated | "should not be used for production" | Jobs stop while asleep | [Koyeb](https://www.koyeb.com/docs/reference/instances) (updated 2026-05-27) |
| Render free | 512 MB, 0.1 CPU, 750 h/month | After 15 min idle, about 1 min to wake | Not required | "Do not use them for production"; suspended at the hours cap | Jobs stop while asleep; free Postgres expires after 30 days | [Render free](https://render.com/docs/free) |
| Fly.io Free | $5/month of usage with a card ($1 without); 512 MB Machine $3.69/month | Optional | Yes for $5 | Past $5 it "moves to Developer automatically" and bills | Yes, but not reliably $0 | [Fly pricing](https://docs.fly.io/about/pricing) |
| Cloudflare Workers / Containers | Containers are "N/A" on Free; Workers Paid is $5/month | Containers sleep | Paid plan | n/a | Workers would need a rewrite of the server layer (Bun APIs, sharp, long-running worker, LISTEN) | [Containers pricing](https://developers.cloudflare.com/containers/pricing/) (2026-12-07) |

## Database and files compared

| Option | Free allowance | Fit | Source |
|---|---|---|---|
| **Postgres on the VM** | Disk only | Proven in the mx2 rehearsal (PG 18.6, 55 tables, row counts matched, about 9 MB RSS). Backups are Ivan's job | memory #21569 |
| Neon Free | 100 CU-hours/project/month ("0.25 CU for 400 hours"), 1 GB, scale to zero after 5 min, cannot be disabled; at the cap compute "is suspended until the next billing period" | **Poor.** The 2 s jobs poll would keep the compute awake: 0.25 CU x 744 h = 186 CU-h, so it suspends around day 16 (**inference**: Neon's pages do not define activity). `LISTEN` needs the direct connection | [plans](https://neon.com/docs/introduction/plans), [pooling](https://neon.com/docs/connect/connection-pooling), [scale to zero](https://neon.com/docs/introduction/scale-to-zero) (all updated 2026-12-19) |
| Supabase Free | 500 MB, 500 MB RAM shared CPU, 2 projects; paused after a week of low activity; automatic backups "Not included" | Works for a PaaS host. Session pooler (5432) is IPv4 and supports `LISTEN`; direct is IPv6 only | [pricing](https://supabase.com/pricing), [pausing](https://supabase.com/docs/guides/platform/free-plan-pausing), [connecting](https://supabase.com/docs/guides/database/connecting-to-postgres) |
| **Local S3 on the VM** (`rclone serve s3`) | Disk only | Proven in the rehearsal for reads and writes. Bucket is 100 MB | memory #21569 |
| Cloudflare R2 | 10 GB-month, 1M Class A, 10M Class B, free egress | Fits, but Cloudflare Community threads say R2 needs a payment method on file; the docs page does not say | [R2 pricing](https://developers.cloudflare.com/r2/pricing/) (2026-12-15), [community](https://community.cloudflare.com/t/why-using-r2-free-tier-involves-giving-card-info/945179) |
| OCI Object Storage | 20 GB, **50,000 API requests/month** | Good for nightly `pg_dump` copies; too few requests to be the app bucket | [resourceref](https://docs.oracle.com/en-us/iaas/Content/FreeTier/resourceref.htm) |

## What replaces the homelab parts

| Today | Replacement | Code change |
|---|---|---|
| Authentik OIDC for admin | Google sign-in through a free OAuth client in Ivan's Google account, with admins from an `ADMIN_EMAILS` list. better-auth has a Google provider; the app's own Cloud mode already decides admin by email | **Yes**, about 1 day. Google sends no `groups` claim, so today's admin check would let nobody in |
| Listmonk on Viktor's mailserver | Listmonk on the same VM (21 MiB), its own database in the local Postgres, SMTP through Brevo, password login | No. Brevo Free gives "up to 300 emails per day" ([Brevo pricing](https://www.brevo.com/pricing/)), shared with order mail |
| Rybbit | Drop it. Cloudflare Web Analytics already feeds the admin's traffic tab | No (leave the env unset) |
| GlitchTip | sentry.io Developer: 5k errors, 1 user, 30-day lookback | No (new DSN) ([Sentry pricing](https://sentry.io/pricing/)) |
| Woodpecker `kubectl set image` | GitHub Actions in Ivan's GitHub builds to his ghcr; Podman auto-update on the VM pulls it; migrate runs before start | Workflow only. GitHub Free private repos get $12 of compute (about 2,000 min) and 500 MB package storage, blocked at the cap without a card ([GitHub Actions billing](https://docs.github.com/en/billing/concepts/product-billing/github-actions)) |
| Forgejo npm registry | Copy the 8 `@viktorbarzin/*` packages into the repo | Yes, about half a day |
| Prometheus, Uptime Kuma, daily pg_dump | Nightly `pg_dump` to OCI Object Storage, plus a copy off Oracle; OCI gives 5 free volume backups; one external uptime check | Ops scripts |
| Listmonk admin sign-in through Authentik (`listmonk.tf`) | Listmonk's own password login | Config only |
| Vault `secret/ivanpetrov/tatkovagradina/app` (Brevo, Speedy, payout token, others) and ESO | An env file on the VM, mode 600, with a copy in Ivan's password manager | No |
| `stacks/tatkovagradina` Terraform for Cloudflare objects in Ivan's account: tunnel, outage Worker, payout-email Worker and its routing rule, purge and analytics tokens, Web Analytics site | These keep running on Cloudflare with no homelab. Changes need a new home: a small Terraform repo with state in Ivan's account, or the dashboard | Move the files; import into a new state |
| Source `viktor/tatkovagradina` and image `ghcr.io/viktorbarzin/tatkovagradina` | A repo and ghcr package in Ivan's GitHub | No |
| `tatkovagradina.viktorbarzin.me` redirect (`demo-redirect.tf`) | Drop it, or keep it on Viktor's side; it is the only part that stays | No |

## Recommendation

1. Ivan opens an Oracle account. The card is for identity only. He picks his home region once; it cannot change later.
2. He tries A1 (1 OCPU, 6 GB) first; if it reports no capacity, he uses an E2.1.Micro with a 2 GB swap file. The Micro runs today's image.
3. On the VM: Podman units for the app, Postgres 18, `rclone serve s3`, cloudflared on the existing `tatkovagradina-shop` tunnel, Listmonk, and a keep-alive load against idle reclamation (mx2 does this).
4. Admin sign-in: Google plus an email list. Errors go to sentry.io; analytics stay on Cloudflare.
5. Keep the outage Worker. It covers restarts and deploys, because one VM has no rolling update.

## Migration steps and rough size

| Step | Who | Size |
|---|---|---|
| Accounts: Oracle, GitHub repo + ghcr, Google OAuth client, Sentry | Ivan, with help | 2-4 h of his time |
| Code: Google/email admin sign-in, packages copied in, optional arm64 build | agent + Viktor review | 2 days |
| VM as code (cloud-init + Podman units), reusing the mx2 kit | agent | 1 day |
| Deploy pipeline and backups, with one restore test | agent | 1 day |
| Cutover: freeze writes, `pg_dump` and restore, copy the 100 MB bucket, move the tunnel connector, then remove the stack from infra | agent + Ivan | 2 h, about 15 min without orders; the Worker serves pages |

Total: about **4-5 days** of agent and review time, plus a few hours of Ivan's.

## Risks

1. **Ivan becomes the operator.** OS and Postgres upgrades, backups, restores, secret rotation and alerting are his. Today the cluster does all of these. If he cannot do them, Viktor does them in someone else's account.
2. **Oracle can take the VM away.** Idle reclamation needs a keep-alive load. There is one VM with no failover. Oracle's FAQ on account termination returned 403, so I could not read the current rules.
3. **Resources on a Micro.** 1 GB and 1/8 OCPU. Resize bursts reached 211 MiB, and pages took 0.6-1.3 s in the rehearsal. A1 removes this risk, but Frankfurt had no A1 capacity today.
4. **A card on file.** Oracle needs one to sign up, and R2 probably does too. Upgrading Oracle to Pay As You Go has no spending cap.
5. **Coupling to Viktor's app-kit.** Package updates and future fixes stop flowing unless someone ports them.

## Not verified

- Oracle's free-tier FAQ (HTTP 403): account termination and inactivity rules.
- Whether the 2 s poll stops Neon from scaling to zero. Neon's docs do not define activity.
- Whether Cloudflare R2 or Zero Trust needs a card on a Free account. Only community threads say so, not Cloudflare docs. Whether Ivan's Cloudflare account already has a card is unknown.
- Peak memory of the full set (app, Postgres, Listmonk, rclone, cloudflared) on a fresh Micro under real traffic.
- A1 capacity in whichever home region Ivan picks.
- Image size on ghcr (the read returned an error), so I could not check the 500 MB package allowance.
- Whether Speedy's API restricts calls by source IP.
