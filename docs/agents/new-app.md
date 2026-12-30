# New first-party app

New apps use the default stack from ADR-0001 (app-stack `docs/adr/0001-default-app-stack.md`):
TanStack Start on Bun, Drizzle on the shared CNPG Postgres, sign-in through
an Authentik OAuth2 application. On the infra side one module call deploys
it: `modules/kubernetes/tanstack_app` (README there). `stacks/tasks` is the
reference caller.

The app's own code starts from the app template (app-stack `template/`, later
exported to `viktor/app-template`), whose `docs/new-app.md` covers the app
side. This page is the infra half.

## Steps

Use the app slug as `<slug>` (a DNS label, e.g. `myapp`) and `<db>` for the
same name with underscores.

1. Seed Vault KV `secret/<slug>` by hand: `better_auth_secret` (random, 32+
   bytes), `oidc_client_id` = `<slug>`, plus any app secrets the stack will
   map through `app_secret_env`. No `oidc_client_secret`: Authentik generates
   it and the module copies it to `secret/generated/<slug>/oidc`.
2. Database: add `<db> = {}` to `local.app_databases` in
   `stacks/dbaas/modules/dbaas/app_databases.tf`. The next dbaas apply creates
   the role and database once. An app that needs PostGIS, which only a
   superuser can create, uses `<db> = { extensions = ["postgis"] }`.
3. Password rotation: add an entry to `var.pg_app_roles` in
   `stacks/vault/app_db_roles.tf`, keyed by `<slug>`:
   `<slug> = { username = "<db>", rotation_schedule = "<m> 10 * * TUE", rotation_window = 3600 }`,
   with `<m>` a free minute from the slot table in `stacks/vault/main.tf`
   ("Static role rotation slots"; add the role there too). The role is
   appended to the postgresql connection's `allowed_roles` automatically.
4. Stack: create `stacks/<slug>/` with
   - `terragrunt.hcl` including root and depending on `platform`, `vault` and
     `external-secrets` (copy `stacks/tasks/terragrunt.hcl`),
   - `authentik.tf` with the `authentik` provider block and the
     `data "authentik_user"` lookup for the owner (copy `stacks/tasks/authentik.tf`),
   - `main.tf` with the three variables and one `module "app"` call:

     ```hcl
     variable "image_tag" {
       type    = string
       default = "latest" # used only when the Deployment is created; CI sets the running tag
     }
     variable "postgresql_host" { type = string }
     variable "tls_secret_name" {
       type      = string
       sensitive = true
     }

     module "app" {
       source          = "../../modules/kubernetes/tanstack_app"
       name            = "<slug>"
       display_name    = "<Display Name>"
       tier            = local.tiers.aux
       restart_group   = local.restart_groups.nice_to_have # see "Restart group" below
       image           = "ghcr.io/viktorbarzin/<slug>"
       image_tag       = var.image_tag
       postgresql_host  = var.postgresql_host
       tls_secret_name  = var.tls_secret_name
       kube_config_path = var.kube_config_path

       # The owner signs in as a member and approves everyone else. Request
       # mode refuses to plan without an admin.
       initial_user_pks = [data.authentik_user.viktor.id]
       admin_user_pks   = [data.authentik_user.viktor.id]
     }
     ```

     `postgresql_host` and `tls_secret_name` come from `config.tfvars`;
     terragrunt gives every stack `kube_config_path`.

     Error reports need no setup. The stack's first apply creates the
     GlitchTip projects `<slug>` and `<slug>-server`, writes their DSNs to
     Vault `secret/glitchtip`, and gives the pod `SENTRY_DSN` and
     `SENTRY_BROWSER_DSN` (module README, "Env contract"). Do not set those
     two names yourself.
5. Apply in order: dbaas, vault, then the new stack (the hourly infra
   Scheduled run does this, or `homelab work land --now`; check each one landed, see `docs/agents/terraform.md`). The stack
   can go in before the app's first image exists: the module does not wait
   for the rollout, and the pod sits in `ImagePullBackOff` until the first
   build pushes `:latest` and the Woodpecker deploy sets the tag. That pod
   is phase `Pending`, so `PodStuckPending` fires after 20 minutes. If the
   first build is further off than that (the app is still being specified
   or written), pass `replicas = 0` and set it back to 1 with the first
   green build.
6. CI: from a clean clone of the app repo, run

   ```sh
   scripts/offinfra-onboard <slug> --clone <path-to-clone> \
     --namespace <slug> --deploy "<slug>=migrate,<slug>" --keep-workflows
   ```

   `--keep-workflows` keeps the template's own `build.yml` and
   `.woodpecker/deploy.yml`. The script sets the `WOODPECKER_TOKEN`,
   `FORGEJO_GIT_TOKEN` and `SLACK_WEBHOOK` secrets, registers the mirror in
   Woodpecker and sets the `WOODPECKER_REPO_ID` repo variable that the
   template's `build.yml` reads.

   The script finds the Forgejo remote by the host `forgejo.viktorbarzin.me`
   and reads the token from the remote URL or `~/.git-credentials`. A clone
   over SSH (`git@git.viktorbarzin.me`) has no such remote and stops with
   `no forgejo remote`. Make a throwaway HTTPS clone with the remote named
   `forgejo` and Viktor's token from `~/.git-credentials` in its URL, pass
   it as `--clone`, and delete it afterwards.
7. Routing and deploy rights: add `viktor/<slug>` to
   `stacks/ci-route/repos.txt`, or a push starts no build; the ci-route
   service reads the list again once the ci-route stack applies. The
   template's `build.yml` on `master` is ci-route's default, so the app needs
   no `.ci-route.yml` (`docs/runbooks/ci-route.md`, "Add a repo"). The script
   prints the app's Woodpecker repo id: add `"<id>" = "<slug>"` to
   `ci_deploy_repos` in `stacks/woodpecker/repo-accounts.tf`, or the deploy
   step runs with no rights (`docs/agents/ci-cd.md`). Apply ci-route and
   woodpecker before the first build ends. The stacks read the git-crypt key
   from the common git dir, so a `homelab work` worktree applies them as well
   as the main checkout.
8. First build: check that GitHub registered the workflow,
   `gh api repos/ViktorBarzin/<slug>/actions/workflows --jq .total_count`.
   On a new mirror it can stay 0, and then ci-route's dispatch answers 404
   and no run starts. A Forgejo commit that changes
   `.github/workflows/build.yml` makes the mirror push register it.
9. Resources: the `aux` tier's ResourceQuota allows 2 CPU of requests per
   namespace. A Deployment that requests more applies cleanly but its pods
   are refused (`FailedCreate`, `exceeded quota`). There are no CPU limits,
   so a bursty worker requests what it uses at rest and bursts into spare
   cores.

A private repo publishes a private ghcr image, which the cluster cannot pull
anonymously: add the namespace to `ghcr_private_namespaces` in
`stacks/kyverno/modules/kyverno/ghcr-credentials.tf`, pass
`image_pull_secrets = ["ghcr-credentials"]` to the module. The script makes
the GitHub mirror private because the Forgejo repo is.

## Restart group

Every namespace carries the label `restart-group`. After every Cold start,
the Cold-start controller holds groups 2 and 3 at zero and brings them back
one group at a time (`docs/architecture/cold-start.md`, spec
`specs/014-cold-start/spec.md`). The module takes one entry of
`local.restart_groups` as `restart_group`; there is no default. The entry
sets the label and the PriorityClass of the Deployment's pods, which decides
who is evicted when the cluster is full (ADR-0066). Pick the first group that
fits:

| Entry | Group | Pick it when |
|---|---|---|
| `critical` | `1-critical` | Other apps cannot start or be reached without it: networking, DNS, ingress, sign-in, secrets, databases, storage. A hold never stops it. |
| `user_facing` | `2-user-facing` | People use it every day and notice when it is down, or losing it for an hour hurts: the shop, photos, files, TV, mail, passwords, monitoring and alerts, home security. |
| `nice_to_have` | `3-nice-to-have` | Everything else. Most new apps belong here. |

`critical_hub` is for authentik, dbaas and vault only, and `ci` for
woodpecker only.

A stack that makes its own `kubernetes_namespace` picks its entry once and
uses it for the label and for every pod template in that namespace:

```hcl
locals {
  rg = local.restart_groups.nice_to_have
}
# namespace:   labels = merge({ tier = local.tiers.aux }, local.rg.ns_labels)
# Deployment, StatefulSet, DaemonSet, CronJob template:
#              priority_class_name = local.rg.class   # local.rg.gpu_class for a GPU pod
```

A template that names its class still gets one when Kyverno is down, as it
is while a Cold start begins. `scripts/check-restart-group.sh` (GitHub
workflow `lint-restart-group`) fails a group or class written as a literal
and a workload with no class. Jobs set no class: Kyverno gives them one.
`homelab restart check` names every namespace with no label, or with a value
that is not one of the three, and exits non-zero.
`kube-system`, `kube-public`, `kube-node-lease` and `default` need no
label: they count as group 1. Cloud sets `3-nice-to-have` on its `p-*`
namespaces, and a Cold start never holds them (ADR-0068, hold.cloud).

## An app owned by a non-admin

Since 2026-11-14 a non-admin's new app goes on **Cloud**, not through this
page: `cloud new <app>` creates the repo from the template, a Project with a
Postgres and the App, and a push deploys it. The guide is
`~/code/app-stack/docs/stack.md`, "Running on Cloud"; Cloud's side is
`docs/architecture/cloud.md`. The rest of this section describes the infra
path that emo's apps from before that date still use.

emo (tier `power-user`) builds and ships his own apps on this stack. Five
things differ from the steps above.

- **Repo.** Only viktor can create repos under `viktor`, so emo's app lives
  under his own Forgejo account: "Use this template" on `viktor/app-template`
  into `ebarzin/<slug>`. `offinfra-onboard` reads the owner from the clone's
  Forgejo remote and sets the GitHub repo variable `FORGEJO_REPO`, which the
  template's build uses for its tag push. The GitHub mirror is still
  `ViktorBarzin/<slug>` and the image `ghcr.io/viktorbarzin/<slug>`.
- **Secrets.** Seed them in his own tree, `secret/emo/apps/<slug>`, and pass
  `vault_kv_name = "emo/apps/<slug>"` to the module. ESO and CI read
  `secret/*`, so this needs no Vault policy change.
- **Owner and admin.** Look him up with
  `data "authentik_user" "emo" { username = "emil.barzin@gmail.com" }` and
  put `data.authentik_user.emo.id` in `initial_user_pks` and
  `admin_user_pks`.
- **Applying.** He pushes infra `master` and CI applies dbaas, vault and the
  new stack, as for any of his infra changes.
- **CI wiring.** `offinfra-onboard` falls back to Vault
  `secret/workstation/shared/app-onboarding` when it cannot read
  `secret/ci/global` and `secret/viktor`. That path holds copies of Viktor's
  GitHub PAT, the Woodpecker API token and the CI Slack webhook, and emo reads
  it through the `projects-emo` policy (`stacks/vault/main.tf`). The PAT acts
  as Viktor on every repo of his GitHub account; Viktor chose to hand it over
  on 2026-11-11. It sits outside `secret/ci/` because `woodpecker-sync`
  copies everything there into Woodpecker.

The copies do not follow a rotation. After `github_pat` or
`woodpecker_api_token` changes, an admin re-seeds them:

```sh
vault kv patch secret/workstation/shared/app-onboarding \
  github_pat="$(vault kv get -field=github_pat secret/viktor)" \
  woodpecker_api_token="$(vault kv get -field=woodpecker_api_token secret/ci/global)" \
  slack_webhook="$(vault kv get -field=slack_webhook secret/ci/global)"
```

## Files

An app that stores files mounts a PVC with the module's `volumes` variable,
usually an `nfs_volume` claim (`storage_class_name = "nfs-pve"`). Create the
NFS directory owned by 10001:10001 first (`docs/runbooks/nfs-prerequisites.md`);
the module sets `fs_group_change_policy = "OnRootMismatch"` so pod starts do
not re-own every file. `stacks/reels` is the reference, including a second
Deployment (a worker) in the same namespace that reuses the module's
`<name>-db-creds` Secret.

## Metrics

The Service is scraped automatically, but the `kubernetes-service-endpoints`
job keeps only an allowlist of metric names
(`metric_relabel_configs` in `stacks/monitoring/modules/monitoring/prometheus_chart_values.tpl`).
An app's own metrics are silently dropped until its prefix is added there
(`tripit_.+`, `reels_.+`), so an alert on them never fires. Check with a
Prometheus query, not by curling `/metrics`.

## Connection budget

Each pod holds a pool of 4 plus 1 LISTEN connection on the shared primary
(`max_connections` 400), and the `migrate` init container holds 1 while it
runs. More replicas, CronJobs or workers multiply this. An app whose peak is
large enough to matter sets `connection_limit` on its `app_databases` entry
(`stacks/dbaas/modules/dbaas/app_databases.tf`), which puts that figure on its
role as a CONNECTION LIMIT; wrongmove carries 40. Size it for a rollout:
with `RollingUpdate` the surge pod and the old pod still in its `preStop`
sleep both hold their connections, so 3 replicas peak at 5 pods.

## Rotation

tasks stays on `rotation_period = 604800`. New apps use a schedule with a
window: with `rotation_window` set, Vault rotates a missed slot only while
that slot's window is still open, so creating or switching a role outside the
window does not rotate at apply time.
