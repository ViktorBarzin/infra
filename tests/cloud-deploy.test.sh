#!/usr/bin/env bash
# Checks the Cloud deploy (milestone M4) offline, against the cloud repo's own
# code and a real promtool:
#
#   1. The console's cluster role (stacks/cloud/deploy_rules.tf) reads only
#      what TakenHosts lists, cluster-wide: namespaces, Ingresses and
#      IngressRoutes, with get and list. No Secret, no write.
#   2. Every env variable the stack gives the console and the reconciler is
#      one the cloud code reads (src/server/env.server.ts), so a typo cannot
#      leave a setting at its default unnoticed. The reconciler gets every
#      credential reconcilerSecrets() requires, as a file in a mounted
#      Secret, and Reloader restarts it when one of those Secrets changes.
#      M5: the reconciler gets every secret/cloud/system override
#      systemSecretsFromEnv() reads as a file, builds are off unless the
#      stack's builds_enabled says otherwise, the console gets the same
#      switch, and the console gets what buildApiSettings() and the logs
#      tab read. The ExternalSecrets that
#      copy secret/cloud/system render a key Vault does not hold yet as an
#      empty value instead of failing the sync. B26: every image an
#      admission policy pins (BUCKET_TASK_IMAGE too) reaches the reconciler
#      from that same local; the reconciler gets Garage's addresses and the
#      restore uid, the console its Vault role, and only the reconciler gets
#      the admin token, as an optional file. App sign-in (the cloud repo's
#      spec 002-app-sign-in): the reconciler gets AUTHENTIK_TOKEN as an
#      optional file from its own Secret cloud-reconciler-authentik, and its AUTHENTIK_ADDRESS, port and pod selector name the pinned
#      cluster IP, container port and labels of stacks/authentik's sign-in
#      terminator. The names the reconciler resolves for each App's provider
#      (signing key, email mapping, authorization and invalidation flows),
#      as set here or else Cloud's defaults (src/app.config.ts), are the
#      Authentik objects infra declares: the authorization flow is
#      stacks/authentik's cloud-app-authorization, the one with the join
#      stage. The gate policies cloud-app-vouched and cloud-app-member, the
#      public marker cloud-app-any-active and the scope mapping
#      cloud-app-profile carry the names Cloud exports (VOUCHED_POLICY,
#      MEMBER_POLICY, ANY_ACTIVE_POLICY, APP_PROFILE_MAPPING).
#   3. The Cloud alert group in stacks/monitoring (alert_rules/cloud.yaml)
#      passes `promtool check rules` and the unit tests in
#      tests/cloud-deploy/alerts.test.yml: what fires, after how long, and
#      that only the reconciler being down and a stuck queue page.
#   4. The kubernetes-service-endpoints keep regex admits every cloud_ metric
#      the alerts read, so none is dropped at scrape time.
#   5. Cloud's email scope mapping (stacks/cloud email_claim.tf) says
#      email_verified true for exactly the accounts stacks/authentik's
#      cloud-apps-active-users policy admits, both run as Python on the same
#      accounts, and both of Cloud's providers send it in place of the
#      managed scope-email. A direct member of Cloud Email Vouched is
#      vouched for in both.
#   6. cloud-inviter's role (stacks/authentik/cloud-inviter.tf) holds
#      exactly add_invitation, global view_user, and add_user_to_group and
#      view_group on Cloud Users and Cloud Email Vouched; the account holds
#      it only through `cloud inviters`, which has no other role, parent or
#      superuser flag; and no other file grants the role, group or account
#      anything, except the reconciler's assign and unassign permissions on
#      that role (stacks/authentik cloud-reconciler.tf), which let it give
#      cloud-inviter each App's group rights. The role's name is the one
#      Cloud's reconciler looks up (INVITER_ROLE in
#      src/reconciler/app-sign-in.ts).
#   7. App sources (the cloud repo's spec 003-app-sources): the console and
#      the reconciler get the same IMAGE_REGISTRIES from one local
#      (cloud_image_registries), the cloud code reads it, and every host in
#      it is an explicit host of Kyverno's require-trusted-registries
#      (stacks/kyverno/modules/kyverno/image-conditions.tf), so the Plan
#      never accepts an image the cluster refuses.
#
# The cloud code is read from CLOUD_ENV_SERVER (a path to env.server.ts, with
# app.config.ts one directory up and reconciler/app-sign-in.ts beside it), or
# else from origin/master of ~/code/cloud.
# Needs tofu, python3, git and docker with the prom/prometheus image.
# stacks/kyverno/modules/kyverno/image-conditions.tf is read for check 7.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
PROM_IMAGE="${CLOUD_DEPLOY_PROM_IMAGE:-prom/prometheus:v3.5.0}"
TPL="$HERE/stacks/monitoring/modules/monitoring/prometheus_chart_values.tpl"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

if [ -n "${CLOUD_ENV_SERVER:-}" ]; then
  cp "$CLOUD_ENV_SERVER" "$TMP/env.server.ts" || { echo "FAIL: cannot read $CLOUD_ENV_SERVER"; exit 1; }
  cp "$(dirname "$CLOUD_ENV_SERVER")/../app.config.ts" "$TMP/app.config.ts" \
    || { echo "FAIL: cannot read app.config.ts beside $CLOUD_ENV_SERVER"; exit 1; }
  cp "$(dirname "$CLOUD_ENV_SERVER")/../reconciler/app-sign-in.ts" "$TMP/app-sign-in.ts" \
    || { echo "FAIL: cannot read reconciler/app-sign-in.ts beside $CLOUD_ENV_SERVER"; exit 1; }
else
  git -C "$HOME/code/cloud" show origin/master:src/server/env.server.ts >"$TMP/env.server.ts" 2>/dev/null \
    || { echo "FAIL: cannot read src/server/env.server.ts from ~/code/cloud origin/master; set CLOUD_ENV_SERVER"; exit 1; }
  git -C "$HOME/code/cloud" show origin/master:src/app.config.ts >"$TMP/app.config.ts" 2>/dev/null \
    || { echo "FAIL: cannot read src/app.config.ts from ~/code/cloud origin/master; set CLOUD_ENV_SERVER"; exit 1; }
  git -C "$HOME/code/cloud" show origin/master:src/reconciler/app-sign-in.ts >"$TMP/app-sign-in.ts" 2>/dev/null \
    || { echo "FAIL: cannot read src/reconciler/app-sign-in.ts from ~/code/cloud origin/master; set CLOUD_ENV_SERVER"; exit 1; }
fi

# deploy_rules.tf and access_rules.tf hold only locals, and access_rules.tf
# reads the Homelab Service list's locals (modules/cloud_homelab_services
# lists.tf). The stub stands in for the stack's variable and for the taken
# hosts read from the cluster.
mkdir -p "$TMP/locals"
cp "$HERE/stacks/cloud/deploy_rules.tf" "$HERE/stacks/cloud/access_rules.tf" "$HERE/modules/cloud_homelab_services/lists.tf" "$TMP/locals/" \
  || { echo "FAIL: stacks/cloud/deploy_rules.tf, access_rules.tf or modules/cloud_homelab_services/lists.tf is missing"; exit 1; }
cat >"$TMP/locals/stub.tf" <<'EOF'
variable "public_ip" {
  default = "203.0.113.1"
}
variable "postgresql_host" {
  default = "pg.example"
}
locals {
  cloud_taken_hosts = {}
  # The root terragrunt.hcl generates this into every stack.
  restart_groups = { nice_to_have = { group = "3-nice-to-have" } }
}
EOF
# tofu console exits 0 even when an expression fails, so its errors count too.
if ! (cd "$TMP/locals" && echo 'jsonencode({console_rules = local.cloud_console_cluster_rules, console_env = local.cloud_console_env, reconciler_env = local.cloud_reconciler_env, reconciler_files = local.cloud_reconciler_files, reconciler_reload = local.cloud_reconciler_reload, secretstore_vault = local.cloud_secretstore_vault_server, console_secret_env = local.cloud_console_secret_env, reconciler_system_template = local.cloud_reconciler_system_template, console_system_template = local.cloud_console_system_template, reconciler_system_keys = local.cloud_reconciler_system_keys, console_system_keys = local.cloud_console_system_keys, reconciler_system_secret = local.cloud_reconciler_system_secret, console_system_secret = local.cloud_console_system_secret, image_registries = local.cloud_image_registries, pins = {EDGE_IMAGE = local.cloud_edge.image, OAUTH2_PROXY_IMAGE = local.cloud_oauth2_proxy.image, TOOLBOX_POSTGRES_IMAGE = local.cloud_toolbox.images.postgres, PG_TASK_IMAGE = local.cloud_pg_task.image, BUCKET_TASK_IMAGE = local.cloud_bucket_task.image, TAILNET_IMAGE = local.cloud_tailnet.image}, bucket_uid = local.cloud_bucket_task.uid, garage = local.cloud_garage, console_vault_role = local.cloud_console_vault_role, vault_mount = local.cloud_secretstore_project_mount})' \
    | tofu console >"$TMP/locals.json" 2>"$TMP/locals.err") || grep -q 'Error:' "$TMP/locals.err"; then
  echo "FAIL: tofu console could not evaluate stacks/cloud/deploy_rules.tf (it must hold only locals)"
  cat "$TMP/locals.err"
  exit 1
fi

# The rule group is one file of the monitoring stack's alert_rules/.
. "$HERE/tests/lib/alert-rules.sh"
RULES="$(alert_rules_file "Cloud")" || exit 1
cp "$RULES" "$TMP/cloud.rules.yml"
# The keep regex of the kubernetes-service-endpoints job: the one that admits
# first-party app prefixes (tripit_.+), and the source_labels line above it.
grep -m1 -B1 -P "^\s*regex: '[^']*tripit_\.\+" "$TPL" >"$TMP/keep.rule" \
  || { echo "FAIL: cannot find the kubernetes-service-endpoints keep regex in $TPL"; exit 1; }

# Authentik's sign-in terminator (stacks/authentik sign-in-address.tf): its
# pinned cluster IP, container port and labels, which the reconciler's
# AUTHENTIK_* settings must name.
cp "$HERE/stacks/authentik/modules/authentik/sign-in-address.tf" "$TMP/sign-in-address.tf" \
  || { echo "FAIL: stacks/authentik/modules/authentik/sign-in-address.tf is missing"; exit 1; }
# The Authentik objects each App's provider names (signing key, email
# mapping, flows), as infra declares or reads them.
mkdir -p "$TMP/authentik-names"
cp "$HERE/stacks/authentik/app-signup.tf" "$HERE/stacks/authentik/cloud-app-profile.tf" "$HERE/stacks/cloud/cli_sign_in.tf" "$HERE/stacks/cloud/email_claim.tf" "$TMP/authentik-names/" \
  || { echo "FAIL: stacks/authentik/app-signup.tf, stacks/authentik/cloud-app-profile.tf, stacks/cloud/cli_sign_in.tf or stacks/cloud/email_claim.tf is missing"; exit 1; }

# Kyverno's require-trusted-registries allowlist (locals only).
mkdir -p "$TMP/kyverno"
cp "$HERE/stacks/kyverno/modules/kyverno/image-conditions.tf" "$TMP/kyverno/" \
  || { echo "FAIL: stacks/kyverno/modules/kyverno/image-conditions.tf is missing"; exit 1; }
if ! (cd "$TMP/kyverno" && echo 'jsonencode(local.trusted_registry_prefixes)' | tofu console >"$TMP/trusted.json" 2>"$TMP/trusted.err"); then
  echo "FAIL: tofu console could not evaluate image-conditions.tf (it must hold only locals)"
  cat "$TMP/trusted.err"
  exit 1
fi

FAILS=0
python3 - "$TMP" <<'PY' || FAILS=$((FAILS + 1))
import json, pathlib, re, sys

d = pathlib.Path(sys.argv[1])
loc = json.loads(json.loads((d / "locals.json").read_text()))
src = (d / "env.server.ts").read_text()
bad = []

# 1. Console cluster role.
want = {("", "namespaces"), ("networking.k8s.io", "ingresses"), ("traefik.io", "ingressroutes")}
got = set()
for r in loc["console_rules"]:
    if sorted(r["verbs"]) != ["get", "list"]:
        bad.append(f"console rule {r} grants verbs other than get and list")
    if r.get("resource_names"):
        bad.append(f"console rule {r} is limited to names; TakenHosts lists everything")
    for g in r["api_groups"]:
        for res in r["resources"]:
            got.add((g, res))
if got != want:
    bad.append(f"console cluster role covers {sorted(got)}, want exactly {sorted(want)}")

# 2. Env contract. Names the code reads: env("X"), list("X"), the number
# helpers, and secret("X") / required("X"), which also read X_FILE.
# A call may break its line before the name (positiveNumber(\n "NAME", ...)).
read = set(re.findall(r'\b(?:env|list|lowercaseList|wholeNumber|positiveNumber|pinnedImage|ipv4)\(\s*"([A-Z0-9_]+)"', src))
secrets = set(re.findall(r'\b(?:secret|required)\("([A-Z0-9_]+)"', src))
required = set(re.findall(r'\brequired\("([A-Z0-9_]+)"', src))
# systemSecretsFromEnv() reads its names from a table: ["key", "NAME"].
m = re.search(r'export function systemSecretsFromEnv\(\)[\s\S]*?\n}\n', src)
system = set(re.findall(r'\["[A-Za-z]+",\s*"([A-Z0-9_]+)"\]', m.group(0))) if m else set()
if not system:
    bad.append("cannot find the override names in systemSecretsFromEnv()")
secrets |= system
read |= secrets | {f"{n}_FILE" for n in secrets}
read |= set(re.findall(r'runtimeEnv\.([A-Z0-9_]+)', src))
# Read outside env.server.ts: @viktorbarzin/pg (pgSettingsFromEnv) reads the
# database pair, and the OS reads HOME.
read |= {"DATABASE_URL", "DATABASE_PASSWORD_FILE", "HOME"}
# Names set ahead of the code that reads them: none now (Buckets, the
# cloud repo's B26, landed). Add a name here only for one release.
pending = set()

def names(env):
    return [e["name"] for e in env]

console_secret = [{"name": e["name"]} for e in loc["console_secret_env"]]
for who, env in (("console", loc["console_env"] + console_secret), ("reconciler", loc["reconciler_env"])):
    for n in names(env):
        if n not in read and n not in pending:
            bad.append(f"{who} env {n} is not read by the cloud code")
for n in pending:
    if n in read:
        bad.append(f"{n} is read by the cloud code now; drop it from the pending list")

files = loc["reconciler_files"]
renv = {e["name"]: e["value"] for e in loc["reconciler_env"]}
for n in sorted(required):
    if n not in renv and f"{n}_FILE" not in renv:
        bad.append(f"the reconciler requires {n} (or {n}_FILE) and the stack does not set it")
for n, f in files.items():
    path = renv.get(f"{n}_FILE")
    want_path = f"{f['mount']}/{f['key']}"
    if path != want_path:
        bad.append(f"{n}_FILE is {path!r}, want {want_path!r} (secret {f['secret']} key {f['key']})")
    if f["secret"] not in loc["reconciler_reload"] and f.get("reload", True):
        bad.append(f"Reloader does not restart the reconciler when {f['secret']} changes")
# App sign-in (cloud spec 002-app-sign-in, BD2): App, oauth2-proxy, migrate
# and job pods reach Authentik at the terminator's pinned cluster IP, and
# Cloud's Calico Allow names its pods and container port. A drift here
# renders a hostAliases entry admission refuses, or an Allow to nothing.
sign_in_tf = (d / "sign-in-address.tf").read_text()
def tf_literal(name):
    m = re.search(rf'^\s*{name}\s*=\s*"?([^"\n]+?)"?\s*$', sign_in_tf, re.M)
    return m.group(1) if m else None
if renv.get("AUTHENTIK_ADDRESS") != tf_literal("cluster_ip"):
    bad.append(f"AUTHENTIK_ADDRESS is {renv.get('AUTHENTIK_ADDRESS')!r}, want sign-in-address.tf's cluster_ip {tf_literal('cluster_ip')!r}")
if renv.get("AUTHENTIK_SIGN_IN_PORT") != tf_literal("container_port"):
    bad.append(f"AUTHENTIK_SIGN_IN_PORT is {renv.get('AUTHENTIK_SIGN_IN_PORT')!r}, want sign-in-address.tf's container_port {tf_literal('container_port')!r}")
if renv.get("AUTHENTIK_SIGN_IN_NAMESPACE") != "authentik":
    bad.append("AUTHENTIK_SIGN_IN_NAMESPACE must be authentik, where the terminator runs")
selector = renv.get("AUTHENTIK_SIGN_IN_POD_SELECTOR") or ""
for label in ("app.kubernetes.io/name", "app.kubernetes.io/component"):
    m = re.search(rf'"{re.escape(label)}"\s*=\s*"([^"]+)"', sign_in_tf)
    if not m or f"{label} == '{m.group(1)}'" not in selector:
        bad.append(f"AUTHENTIK_SIGN_IN_POD_SELECTOR {selector!r} does not match the terminator's {label} label")
# The names the reconciler resolves for every App's provider. What it uses
# is the env value, else Cloud's default (app.config.ts, authentik block).
# Each must be the object infra declares: a provider on the stock
# explicit-consent flow skips cloud-app-join-confirmed, so signUp open adds no one and
# still hands a stranger an ID token for the App.
names_dir = d / "authentik-names"
def tf_block_attr(text, kind, label, attr):
    m = re.search(rf'^(?:resource|data) "{kind}" "{label}" \{{(.*?)^\}}', text, re.M | re.S)
    a = m and re.search(rf'^\s*{attr}\s*=\s*"([^"]+)"', m.group(1), re.M)
    return a.group(1) if a else None
cli_tf = (names_dir / "cli_sign_in.tf").read_text()
infra_names = {
    "AUTHENTIK_SIGNING_KEY_NAME": ("signingKeyName", tf_block_attr(cli_tf, "authentik_certificate_key_pair", "cli_signing", "name")),
    "AUTHENTIK_EMAIL_MAPPING_NAME": ("emailMappingName", tf_block_attr((names_dir / "email_claim.tf").read_text(), "authentik_property_mapping_provider_scope", "cloud_email", "name")),
    "AUTHENTIK_AUTHORIZATION_FLOW": ("authorizationFlow", tf_block_attr((names_dir / "app-signup.tf").read_text(), "authentik_flow", "cloud_app_authorization", "slug")),
    "AUTHENTIK_INVALIDATION_FLOW": ("invalidationFlow", tf_block_attr(cli_tf, "authentik_flow", "cli_invalidation", "slug")),
}
app_config = (d / "app.config.ts").read_text()
for n, (field, want) in infra_names.items():
    if want is None:
        bad.append(f"cannot find the Authentik object behind {n} in infra")
        continue
    dm = re.search(rf'^\s*{field}:\s*"([^"]+)"', app_config, re.M)
    if n not in renv and dm is None:
        bad.append(f"cannot find Cloud's default {field} in app.config.ts")
        continue
    got_name = renv.get(n, dm.group(1) if dm else None)
    if got_name != want:
        where = "set to" if n in renv else "unset, so Cloud's default"
        bad.append(f"{n} is {where} {got_name!r}; infra declares {want!r}")
# The shared objects the reconciler finds by the names exported from
# src/reconciler/app-sign-in.ts: the two gate policies every App's
# application binds, the public marker, and Cloud's profile mapping, which
# sends an App only its own groups. A drift fails every sign-in job as
# sign_in_unavailable.
sign_in_ts = (d / "app-sign-in.ts").read_text()
signup_tf = (names_dir / "app-signup.tf").read_text()
profile_tf = (names_dir / "cloud-app-profile.tf").read_text()
for const, want in {
    "VOUCHED_POLICY": tf_block_attr(signup_tf, "authentik_policy_expression", "cloud_app_vouched", "name"),
    "MEMBER_POLICY": tf_block_attr(signup_tf, "authentik_policy_expression", "cloud_app_member", "name"),
    "ANY_ACTIVE_POLICY": tf_block_attr(signup_tf, "authentik_policy_expression", "cloud_app_any_active", "name"),
    "APP_PROFILE_MAPPING": tf_block_attr(profile_tf, "authentik_property_mapping_provider_scope", "cloud_app_profile", "name"),
}.items():
    m = re.search(rf'^export const {const} = "([^"]+)";', sign_in_ts, re.M)
    if want is None:
        bad.append(f"cannot find the Authentik object behind Cloud's {const} in infra")
    elif m is None:
        bad.append(f"no `export const {const} = \"...\"` in Cloud's src/reconciler/app-sign-in.ts")
    elif m.group(1) != want:
        bad.append(f"Cloud's {const} is {m.group(1)!r}; infra declares {want!r}")
mounts = {}
for n, f in files.items():
    if mounts.setdefault(f["mount"], f["secret"]) != f["secret"]:
        bad.append(f"two Secrets share mount {f['mount']}")
# Every image an admission policy pins and the reconciler renders reaches
# it from that same local, so a Renovate bump of the pin moves both. A
# second pin in the cloud repo drifted twice (edge 2026-11-13, Postgres
# tasks 2026-11-19) and Kubernetes refused every object that used it.
for n, pin in sorted(loc["pins"].items()):
    if renv.get(n) != pin:
        bad.append(f"the reconciler's {n} is {renv.get(n)!r}, want the pin its admission policy holds ({pin!r})")
    if n not in pending and not re.search(rf'pinnedImage\("{n}"', src):
        bad.append(f"the cloud code does not read {n} through pinnedImage()")
# B26: the restore Jobs run as the uid cloud-bucket-task pins, and both
# reconciler reaches Garage at the addresses the floor and stacks/garage
# use. The console reads Bucket keys (and the S3 address in them) from
# Vault with its own role, never the admin token, which only the
# reconciler gets, as an optional file.
cenv_all = {e["name"]: e["value"] for e in loc["console_env"]}
if renv.get("BUCKET_TASK_UID") != str(loc["bucket_uid"]):
    bad.append(f"the reconciler's BUCKET_TASK_UID is {renv.get('BUCKET_TASK_UID')!r}, want {loc['bucket_uid']} (cloud-bucket-task's uid)")
for who, env, names_ in (("reconciler", renv, ("GARAGE_S3_URL", "GARAGE_ADMIN_URL")),):
    for n in names_:
        want_url = loc["garage"]["s3_url" if n == "GARAGE_S3_URL" else "admin_url"]
        if env.get(n) != want_url:
            bad.append(f"the {who}'s {n} is {env.get(n)!r}, want {want_url!r}")
if "GARAGE_ADMIN_URL" in cenv_all or any("GARAGE_ADMIN_TOKEN" in n for n in cenv_all):
    bad.append("the console must never get Garage's admin API or token")
g = files.get("GARAGE_ADMIN_TOKEN")
if g is None or g["secret"] == loc["reconciler_system_secret"] or not g.get("optional"):
    bad.append(f"GARAGE_ADMIN_TOKEN must be an optional file from its own Secret, not {loc['reconciler_system_secret']}: {g}")
if (cenv_all.get("VAULT_ADDR"), cenv_all.get("VAULT_KUBERNETES_MOUNT"), cenv_all.get("VAULT_CONSOLE_ROLE")) != (loc["secretstore_vault"], loc["vault_mount"], loc["console_vault_role"]):
    bad.append(f"the console's Vault settings are {cenv_all.get('VAULT_ADDR')!r}, {cenv_all.get('VAULT_KUBERNETES_MOUNT')!r}, {cenv_all.get('VAULT_CONSOLE_ROLE')!r}; want {loc['secretstore_vault']!r}, {loc['vault_mount']!r}, {loc['console_vault_role']!r}")
if renv.get("VAULT_ADDR") != loc["secretstore_vault"]:
    bad.append(f"VAULT_ADDR {renv.get('VAULT_ADDR')!r} is not the in-cluster Vault address the admission policy pins ({loc['secretstore_vault']!r})")
# M5. Builds: one switch, off until the GitHub tokens exist; the code reads
# it as on unless it is one of its off words.
if renv.get("BUILDS_ENABLED") not in ("true", "false"):
    bad.append(f"the reconciler's BUILDS_ENABLED is {renv.get('BUILDS_ENABLED')!r}, want true or false")
for n in ("FORGEJO_URL", "FORGEJO_AUTH_SOURCE_ID"):
    if n not in renv:
        bad.append(f"the reconciler does not get {n}")
if not re.fullmatch(r"\d+", renv.get("FORGEJO_AUTH_SOURCE_ID", "")):
    bad.append("FORGEJO_AUTH_SOURCE_ID must be a whole number")
# Every override systemSecretsFromEnv() reads comes from the system Secret,
# except the reconciler's Authentik key (cloud spec 002-app-sign-in, D33):
# an optional file from its own Secret, which reads only
# secret/cloud/reconciler-authentik, never the extract of secret/cloud/system
# that the reconciler of before 002 reads into every Project's state.
own_secret = {"AUTHENTIK_TOKEN": "cloud-reconciler-authentik"}
for n in sorted(system):
    f = files.get(n)
    if n in own_secret:
        if f is None or f["secret"] != own_secret[n] or not f.get("optional"):
            bad.append(f"{n} must be an optional file from Secret {own_secret[n]}, not {f}")
        if n in loc["reconciler_system_keys"]:
            bad.append(f"{n} must not be in cloud_reconciler_system_keys: its key stays out of secret/cloud/system")
        continue
    if f is None or f["secret"] != loc["reconciler_system_secret"]:
        bad.append(f"the reconciler does not get {n} as a file from {loc['reconciler_system_secret']}")
    if n not in loc["reconciler_system_keys"]:
        bad.append(f"{n} has no secret/cloud/system key in cloud_reconciler_system_keys")
# The console: what buildApiSettings() reads (GITHUB_API_URL is the e2e
# stub's) and Loki for the logs tab. The two secrets come from Secret keys,
# optional, so a key not in Vault yet leaves the variable unset.
cenv = {e["name"] for e in loc["console_env"]}
for n in ("PROMETHEUS_URL", "LOKI_URL"):
    if n not in cenv:
        bad.append(f"the console does not get {n}")
csec = {e["name"]: e for e in loc["console_secret_env"]}
for n in ("SECRETS_PUBLIC_KEY", "GITHUB_API_TOKEN"):
    e = csec.get(n)
    if e is None or e["secret"] != loc["console_system_secret"]:
        bad.append(f"the console does not get {n} from {loc['console_system_secret']}")
    elif e.get("optional") is False:
        bad.append(f"the console's {n} must be optional")
# One switch for both processes: the console answers GET /api/v1/builds
# from it, and counts builds as on when it is unset.
cbuilds = {e["name"]: e["value"] for e in loc["console_env"]}.get("BUILDS_ENABLED")
if cbuilds != renv.get("BUILDS_ENABLED"):
    bad.append(f"the console's BUILDS_ENABLED is {cbuilds!r}, want the reconciler's {renv.get('BUILDS_ENABLED')!r}")
# ESO renders templates with missingkey=error: `{{ .key }}` fails the whole
# sync while the key is missing from Vault, `{{ index . "key" }}` renders "".
for who, tpl, keys in (("reconciler", loc["reconciler_system_template"], loc["reconciler_system_keys"]),
                       ("console", loc["console_system_template"], loc["console_system_keys"])):
    want_vals = {f'{{{{ index . "{k}" }}}}' for k in keys.values()}
    if set(tpl.values()) != want_vals:
        bad.append(f"the {who} system template is {sorted(tpl.values())}, want {sorted(want_vals)}")
    if "secrets_private_key" in keys.values() and who == "console":
        bad.append("the console must never get secrets_private_key")
    if "build_log_key" in keys.values() and who == "console":
        bad.append("the console must never get build_log_key")
# B05: the builder's job recipient, a public key, empty until the keys exist.
if not re.fullmatch(r"(age1[02-9ac-hj-np-z]{58})?", renv.get("BUILD_JOB_RECIPIENT", "missing")):
    bad.append(f"the reconciler's BUILD_JOB_RECIPIENT is {renv.get('BUILD_JOB_RECIPIENT')!r}, want an age recipient or empty")
for n in ("VAULT_TOKEN", "VAULT_TOKEN_FILE"):
    if n in renv:
        bad.append(f"the reconciler gets {n}; it must log in to Vault with its service account")

# 7. App sources: IMAGE_REGISTRIES, one list for both processes, read by
# the cloud code, and a subset of Kyverno's explicit registry hosts.
want_registries = ",".join(loc["image_registries"])
for who, env in (("console", cenv_all), ("reconciler", renv)):
    if env.get("IMAGE_REGISTRIES") != want_registries:
        bad.append(f"the {who}'s IMAGE_REGISTRIES is {env.get('IMAGE_REGISTRIES')!r}, want local.cloud_image_registries ({want_registries!r})")
if "IMAGE_REGISTRIES" not in read:
    bad.append("the cloud code does not read IMAGE_REGISTRIES")
trusted = json.loads(json.loads((d / "trusted.json").read_text()))
for host in loc["image_registries"]:
    if host != host.lower() or "/" in host or "*" in host:
        bad.append(f"IMAGE_REGISTRIES entry {host!r} is not a lower-case host")
    if f"{host}/" not in trusted:
        bad.append(f"IMAGE_REGISTRIES names {host}, which Kyverno's require-trusted-registries does not admit (add {host}/* to trusted_registry_patterns, or drop it)")
for host in ("forgejo.viktorbarzin.me", "registry.viktorbarzin.me", "10.0.20.10"):
    if host in loc["image_registries"]:
        bad.append(f"IMAGE_REGISTRIES names the homelab's own registry {host}")

# 4. Every cloud_ metric the alerts read is kept at scrape time.
rules = (d / "cloud.rules.yml").read_text()
# Prometheus joins the source_labels' values with ";" and matches the whole
# string. With [__name__, namespace] the keep sees "<name>;<namespace>", and
# Cloud's series come from namespace cloud.
rule = (d / "keep.rule").read_text()
src_labels = re.search(r'source_labels:\s*\[([^\]]*)\]', rule)
keep_regex = re.search(r"regex: '([^']*)'", rule)
keep = re.compile(keep_regex.group(1))
labels = [l.strip() for l in src_labels.group(1).split(",")] if src_labels else []
if labels not in (["__name__"], ["__name__", "namespace"]):
    bad.append(f"the keep reads source_labels {labels}; this check knows [__name__] and [__name__, namespace]")
metrics = set(re.findall(r'\b(cloud_[a-z_]+)\b', "\n".join(l for l in rules.splitlines() if "expr:" in l)))
if not metrics:
    bad.append("the Cloud alert group reads no cloud_ metric")
for m in sorted(metrics):
    if not keep.fullmatch(m if labels == ["__name__"] else f"{m};cloud"):
        bad.append(f"metric {m} is dropped by the kubernetes-service-endpoints keep regex")

for b in bad:
    print("FAIL:", b)
sys.exit(1 if bad else 0)
PY

# 5. The email claim agrees with the vouch policy.
python3 - "$HERE" <<'PY' || FAILS=$((FAILS + 1))
import pathlib, re, sys, textwrap
from types import SimpleNamespace as NS

root = pathlib.Path(sys.argv[1])
bad = []

def heredoc(text, start):
    m = re.search(re.escape(start) + r'\s*=\s*<<-EOT\n(.*?)\n\s*EOT', text, re.S)
    return textwrap.dedent(m.group(1)) if m else None

def local(text, name):
    m = re.search(r'^\s*' + name + r'\s*=\s*"([^"]*)"', text, re.M)
    return m.group(1) if m else None

apps = (root / "stacks/authentik/cloud-apps.tf").read_text()
claim_tf = (root / "stacks/cloud/email_claim.tf").read_text()
m = re.search(r'resource "authentik_policy_expression" "cloud_apps_active_users" \{(.*?)\n\}', apps, re.S)
policy = heredoc(m.group(1), "expression") if m else None
claim = heredoc(claim_tf, "cloud_email_claim_expression")
if policy is None or claim is None:
    print("FAIL: cannot find the cloud-apps-active-users expression or cloud_email_claim_expression")
    sys.exit(1)
policy = policy.replace("${local.cloud_apps_verified_path}", local(apps, "cloud_apps_verified_path"))
policy = policy.replace("${local.cloud_apps_vouched_group}", local(apps, "cloud_apps_vouched_group") or "")
claim = claim.replace("${local.cloud_email_verified_path}", local(claim_tf, "cloud_email_verified_path"))
claim = claim.replace("${local.cloud_email_vouched_group}", local(claim_tf, "cloud_email_vouched_group") or "")
VOUCHED = "Cloud Email Vouched"
if local(apps, "cloud_apps_vouched_group") != VOUCHED or local(claim_tf, "cloud_email_vouched_group") != VOUCHED:
    bad.append(f"the vouch group's name differs between cloud-apps.tf and email_claim.tf, or is not {VOUCHED!r} (Cloud's VOUCHED_GROUP)")
if "${" in policy or "${" in claim:
    print("FAIL: an expression has an interpolation this test does not fill in")
    sys.exit(1)

def run(body, user):
    src = "def f(request):\n" + textwrap.indent(body, "    ")
    scope = {}
    exec(src, scope)
    return scope["f"](NS(user=user))

class Groups:
    """The direct groups, as Django's user.groups answers filter(name=...).exists()."""
    def __init__(self, names):
        self.names = list(names)
    def filter(self, **kw):
        assert list(kw) == ["name"], f"the expressions may filter groups by name only, got {kw}"
        return NS(exists=lambda: kw["name"] in self.names)

def user(groups=(), **kw):
    base = dict(is_authenticated=True, is_active=True, username="someone", type="internal",
                path="users", attributes={}, email="someone@example.com", groups=Groups(groups))
    base.update(kw)
    return NS(**base)

src_attr = {"goauthentik.io/user/sources": ["google"]}
cases = {
    "social source": user(attributes=src_attr),
    "passkey verified path": user(path="users/email-verified"),
    "admin vouched": user(attributes={"cloud_apps_email_vouched": True}),
    "vouched as the string true": user(attributes={"cloud_apps_email_vouched": "true"}),
    "plain invitee": user(),
    "proxy-only with a source": user(attributes={**src_attr, "proxy_only": True}),
    "inactive with a source": user(is_active=False, attributes=src_attr),
    "guest with a source": user(username="guest", attributes=src_attr),
    "service account with a source": user(type="service_account", attributes=src_attr),
    "internal service account": user(type="internal_service_account", path="users/email-verified"),
    "no attributes": user(attributes=None),
    "empty sources list": user(attributes={"goauthentik.io/user/sources": []}),
    "operator vouched by group": user(groups=["Cloud Users", VOUCHED]),
    "only in Cloud Users": user(groups=["Cloud Users"]),
    "proxy-only in the vouch group": user(groups=[VOUCHED], attributes={"proxy_only": True}),
    "inactive in the vouch group": user(groups=[VOUCHED], is_active=False),
    "service account in the vouch group": user(groups=[VOUCHED], type="service_account"),
}
for name, want in [("operator vouched by group", True), ("only in Cloud Users", False),
                   ("proxy-only in the vouch group", False), ("inactive in the vouch group", False),
                   ("service account in the vouch group", False)]:
    if bool(run(policy, cases[name])) is not want:
        bad.append(f"{name}: the policy says {not want}, want {want}")
answers = []
for name, u in cases.items():
    want = bool(run(policy, u))
    answers.append(want)
    got = run(claim, u)
    if got.get("email") != u.email:
        bad.append(f"{name}: the claim sends email {got.get('email')!r}, want {u.email!r}")
    if got.get("email_verified") is not want:
        bad.append(f"{name}: email_verified is {got.get('email_verified')!r}, the policy says {want}")
if all(answers) or not any(answers):
    bad.append("the test accounts do not cover both answers")

# Both providers send it, and not the managed mapping beside it.
console = (root / "stacks/cloud/console.tf").read_text()
cli = (root / "stacks/cloud/cli_sign_in.tf").read_text()
if not re.search(r'email_scope_mapping_id\s*=\s*authentik_property_mapping_provider_scope\.cloud_email\.id', console):
    bad.append("the console's provider does not get email_scope_mapping_id = the cloud_email mapping")
m = re.search(r'resource "authentik_provider_oauth2" "cloud_cli" \{.*?property_mappings\s*=\s*\[(.*?)\]', cli, re.S)
if not m or "authentik_property_mapping_provider_scope.cloud_email.id" not in m.group(1):
    bad.append("cloud-cli does not send the cloud_email mapping")
if "scope-email" in cli:
    bad.append("cloud-cli still looks up the managed scope-email")

for b in bad:
    print("FAIL:", b)
sys.exit(1 if bad else 0)
PY

# 6. cloud-inviter's role holds exactly what invites and onboarding need.
python3 - "$HERE" "$TMP/app-sign-in.ts" <<'PY' || FAILS=$((FAILS + 1))
import pathlib, re, sys

root = pathlib.Path(sys.argv[1])
bad = []
inviter = (root / "stacks/authentik/cloud-inviter.tf").read_text()

# Cloud's reconciler finds the role by name (INVITER_ROLE) to give it each
# App's group rights, so the two names must match.
m = re.search(r'export const INVITER_ROLE = "([^"]+)"', pathlib.Path(sys.argv[2]).read_text())
cloud_role = m.group(1) if m else None
m = re.search(r'resource "authentik_rbac_role" "cloud_inviter" \{(.*?)\n\}', inviter, re.S)
nm = re.search(r'^\s*name\s*=\s*"([^"]*)"\s*$', m.group(1), re.M) if m else None
infra_role = nm.group(1) if nm else None
if cloud_role is None:
    bad.append("no `export const INVITER_ROLE = \"...\"` in Cloud's src/reconciler/app-sign-in.ts")
elif cloud_role != infra_role:
    bad.append(f"Cloud's INVITER_ROLE is {cloud_role}; infra's authentik_rbac_role.cloud_inviter is named {infra_role}")

def blocks(text, kind):
    return re.findall(r'resource "' + kind + r'" "([^"]+)" \{(.*?)\n\}', text, re.S)

def attr(body, name):
    m = re.search(r'^\s*' + name + r'\s*=\s*(.+?)\s*$', body, re.M)
    return m.group(1) if m else None

grants = set()
for name, body in blocks(inviter, "authentik_rbac_permission_role"):
    if attr(body, "role") != "authentik_rbac_role.cloud_inviter.id":
        continue
    grants.add((attr(body, "permission"), attr(body, "model"), attr(body, "object_id"), attr(body, "for_each")))
want = {
    ('"authentik_stages_invitation.add_invitation"', None, None, None),
    ('"authentik_core.view_user"', None, None, None),
    ('"authentik_core.add_user_to_group"', '"authentik_core.group"', "each.value", "local.cloud_inviter_onboard_groups"),
    ('"authentik_core.view_group"', '"authentik_core.group"', "each.value", "local.cloud_inviter_onboard_groups"),
}
if grants != want:
    bad.append(f"cloud-inviter's role grants {sorted(map(str, grants))}, want exactly {sorted(map(str, want))}")
m = re.search(r'cloud_inviter_onboard_groups\s*=\s*\{(.*?)\n\s*\}', inviter, re.S)
groups = dict(re.findall(r'^\s*(\w+)\s*=\s*(\S+)\s*$', m.group(1), re.M)) if m else {}
if groups != {"cloud_users": "data.authentik_group.cloud_users.id",
              "cloud_email_vouched": "authentik_group.cloud_email_vouched.id"}:
    bad.append(f"cloud-inviter may add accounts to {groups}; only Cloud Users and Cloud Email Vouched are allowed")
m = re.search(r'data "authentik_group" "cloud_users" \{(.*?)\n\}', inviter, re.S)
if not m or attr(m.group(1), "name") != '"Cloud Users"':
    bad.append('data.authentik_group.cloud_users must look up "Cloud Users"')
# The account reaches the role only through `cloud inviters`, which holds
# only that role, no superuser flag and no parent: a grant through another
# group or role would not show in the permission rows above.
def resource(kind, name):
    m = re.search(r'resource "' + kind + r'" "' + name + r'" \{(.*?)\n\}', inviter, re.S)
    return m.group(1) if m else ""

user = resource("authentik_user", "cloud_inviter")
if attr(user, "groups") != "[authentik_group.cloud_inviters.id]":
    bad.append(f"cloud-inviter is in groups {attr(user, 'groups')}; want only [authentik_group.cloud_inviters.id]")
if attr(user, "roles") is not None or attr(user, "is_superuser") is not None:
    bad.append("cloud-inviter's user resource must set no roles and no superuser flag")
group = resource("authentik_group", "cloud_inviters")
if attr(group, "roles") != "[authentik_rbac_role.cloud_inviter.id]":
    bad.append(f"cloud inviters holds roles {attr(group, 'roles')}; want only [authentik_rbac_role.cloud_inviter.id]")
for field in ("parent", "parents", "is_superuser"):
    if attr(group, field) not in (None, "false"):
        bad.append(f"cloud inviters sets {field}; it must have no parent and no superuser flag")
if len(re.findall(r'authentik_group\.cloud_inviters\.id', inviter)) != 1:
    bad.append("authentik_group.cloud_inviters is used elsewhere in cloud-inviter.tf; it must hold only the inviter account")
# No other file grants the role anything, or puts anyone in its group. One
# exception (cloud spec 002-app-sign-in, infra item 2): the reconciler's role
# holds assign_role_permissions and unassign_role_permissions on
# cloud-inviter's role, as an object permission, so it can give that role
# each App's group rights at run time (stacks/authentik cloud-reconciler.tf),
# plus add_role and change_role on that same role, which Authentik 2026.11.1
# also asks of the assign and unassign calls (commit ca3a3ddbc; the reason is
# in cloud_reconciler_role_assign_permissions). That one resource may name
# the role, and nothing else there may.
reconciler_tf = root / "stacks/authentik/cloud-reconciler.tf"
for tf in (root / "stacks").rglob("*.tf"):
    text = tf.read_text()
    if tf == reconciler_tf:
        m = re.search(r'resource "authentik_rbac_permission_role" "cloud_reconciler_assign_to_inviter" \{(.*?)\n\}', text, re.S)
        body = m.group(1) if m else ""
        if m and (attr(body, "role") != "authentik_rbac_role.cloud_reconciler.id" or attr(body, "model") != '"authentik_rbac.role"'
                  or attr(body, "object_id") != "authentik_rbac_role.cloud_inviter.id" or attr(body, "permission") != '"authentik_rbac.${each.value}"'):
            bad.append("cloud-reconciler.tf: cloud_reconciler_assign_to_inviter must give the reconciler's role a permission on cloud-inviter's role object, nothing else")
        mm = re.search(r'cloud_reconciler_role_assign_permissions\s*=\s*toset\(\[(.*?)\]\)', text, re.S)
        if m and (not mm or set(re.findall(r'"([a-z_]+)"', mm.group(1))) != {"assign_role_permissions", "unassign_role_permissions", "add_role", "change_role"}):
            bad.append("cloud-reconciler.tf: the reconciler may hold only assign_role_permissions, unassign_role_permissions, add_role and change_role on cloud-inviter's role")
        text = text.replace(m.group(0), "") if m else text
    if tf.name != "cloud-inviter.tf" and ("authentik_rbac_role.cloud_inviter" in text or "authentik_group.cloud_inviters" in text or "authentik_user.cloud_inviter" in text and "invite-flow" not in tf.name):
        bad.append(f"{tf.relative_to(root)} refers to cloud-inviter's role, group or account; keep them in cloud-inviter.tf")
for b in bad:
    print("FAIL:", b)
sys.exit(1 if bad else 0)
PY

# A write of secret/cloud/system by stacks/authentik replaces the whole
# secret. Every key the console's and the reconciler's ExternalSecrets read
# from it must be either written by that resource or carried over, or the
# next bump of data_json_wo_version deletes it (headscale_api_key, 2026-12-22).
python3 - "$HERE" <<'PY' || FAILS=$((FAILS + 1))
import pathlib, re, sys

root = pathlib.Path(sys.argv[1])
apps = (root / "stacks/authentik/cloud-apps.tf").read_text()
rules = (root / "stacks/cloud/deploy_rules.tf").read_text()
m = re.search(r'cloud_system_carried_keys\s*=\s*\[(.*?)\]', apps, re.S)
carried = set(re.findall(r'"([a-z0-9_]+)"', m.group(1))) if m else set()
m = re.search(r'resource "vault_kv_secret_v2" "cloud_system" \{.*?data_json_wo\s*=\s*jsonencode\(merge\((.*?)\n  \)\)', apps, re.S)
written = set(re.findall(r'^\s*([a-z0-9_]+)\s*=', m.group(1), re.M)) if m else set()
if not carried or not written:
    print("FAIL: cannot find cloud_system_carried_keys or the cloud_system write in stacks/authentik/cloud-apps.tf")
    sys.exit(1)
bad = []
for name in ("cloud_console_system_keys", "cloud_reconciler_system_keys"):
    m = re.search(name + r'\s*=\s*\{(.*?)\n  \}', rules, re.S)
    if not m:
        bad.append(f"cannot find local.{name} in stacks/cloud/deploy_rules.tf")
        continue
    for key in re.findall(r'^\s*[A-Z0-9_]+\s*=\s*"([a-z0-9_]+)"', m.group(1), re.M):
        if key not in carried and key not in written:
            bad.append(f"{key} (local.{name}) is neither written nor carried by vault_kv_secret_v2.cloud_system; add it to cloud_system_carried_keys")
for b in bad:
    print("FAIL:", b)
sys.exit(1 if bad else 0)
PY

# 3. promtool.
# The unit tests compare labels; `check rules` above already parsed every
# annotation template, so the copy they run on drops the annotations.
mkdir -p "$TMP/t"
cp "$HERE/tests/cloud-deploy/alerts.test.yml" "$TMP/t/"
python3 - "$TMP/cloud.rules.yml" "$TMP/t/cloud.rules.yml" <<'PY' || { echo "FAIL: cannot parse the Cloud rule group"; exit 1; }
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1]))
for g in doc["groups"]:
    for r in g["rules"]:
        r.pop("annotations", None)
yaml.safe_dump(doc, open(sys.argv[2], "w"), sort_keys=False)
PY
# promtool runs as nobody in the container.
chmod 755 "$TMP" "$TMP/t" && chmod 644 "$TMP/cloud.rules.yml" "$TMP/t/"*
if ! docker run --rm --entrypoint promtool -v "$TMP:/w:ro" -w /w "$PROM_IMAGE" check rules cloud.rules.yml >"$TMP/check.log" 2>&1; then
  echo "FAIL: promtool check rules"; cat "$TMP/check.log"; FAILS=$((FAILS + 1))
fi
if ! docker run --rm --entrypoint promtool -v "$TMP/t:/w:ro" -w /w "$PROM_IMAGE" test rules alerts.test.yml >"$TMP/test.log" 2>&1; then
  echo "FAIL: promtool test rules"; cat "$TMP/test.log"; FAILS=$((FAILS + 1))
fi

if [ "$FAILS" -eq 0 ]; then echo "PASS: cloud deploy (console RBAC, env contract, image registries, alerts, metric allowlist, email claim, cloud-inviter grants, carried system keys)"; else echo "FAIL: $FAILS check group(s)"; exit 1; fi
