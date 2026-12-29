#!/usr/bin/env bash
# Checks the Kubernetes and Vault boundaries of Cloud's reconciler and of
# Project namespaces against a real API server (kind, Kubernetes 1.35 like the
# cluster, with the Calico and calico-apiserver stacks/calico pins) and a dev
# Vault, using exactly the rules Terraform applies:
#   stacks/cloud/access_rules.tf  ClusterRoles, ValidatingAdmissionPolicies,
#                                 the Calico tier and both floors
#   stacks/vault/cloud_policies.tf  Vault policies, the namespace selector and
#                                   the namespace-reader rule for Vault
#   modules/cloud_homelab_services/lists.tf  the Homelab Service lists both
#                                   files above read (copied beside them, BD14)
#   stacks/kyverno/modules/kyverno/generate-conditions.tf  which namespaces get
#                                   Kyverno's tls-secret and registry copies
# All three hold only locals, so `tofu console` reads them offline.
#
# It also renders a Project with Cloud's own renderer and applies Cloud's real
# OpenTofu modules (the cloud repo's modules/) into the kind cluster as the
# reconciler, with real Kubernetes and mocked Vault, Postgres and random
# providers (`tofu test`). So the objects checked are the ones Cloud
# writes, through the reconciler's own RBAC and every admission policy.
#
# What it proves:
#   - calico-apiserver stays available with every admission policy applied
#     (it runs them too, and a policy with a parameter made it unready), after
#     each Project apply and each destroy; no policy takes a parameter, and a
#     control policy that does is seen to take the API down;
#   - calico-apiserver applies cloud-reconciler-scope to Calico policies: the
#     reconciler writes one in a managed p-* namespace and is refused one in a
#     namespace where only RBAC would allow it;
#   - Cloud's renderer and infra agree on the edge and oauth2-proxy images,
#     the strip list, the Authentik slug and the egress exclusions; the egress
#     floor mixes no IP families in a rule, allows DNS both ways, denies
#     TCP 25, 465, 587 and 2525 to every address before any Pass but the
#     homelab mail server's on TCP 587 from App code pods only (the same
#     ports Cloud's EGRESS_DENIED_TCP_PORTS denies; a mail entry of the
#     Homelab Service list, rendered from a copy of the lists with one,
#     since the real list has none), passes a psql toolbox nothing but DNS
#     and the CNPG primary before its Deny, with or without a mail entry
#     (creds.own-path-only), and ends in Deny; it passes each Homelab Service
#     destination, each grantable ClusterRole's API server and Vault's API
#     on 8200 to the default tier, never as an Allow; the
#     ingress floor lets Traefik reach only edge pods, App pods only
#     edge pods, internal App pods (access=internal) also App pods of
#     managed namespaces on TCP 3000 (Cloud's App port, an internal App's
#     callers), oauth2-proxy pods only edge
#     pods on TCP 4180, passes nothing
#     from Traefik to oauth2-proxy pods or from oauth2-proxy pods to edge
#     pods, passes the Site LANs of the lists to pods labelled lan-inbound,
#     and ends in Deny; each oauth2-proxy shape holds exactly one of
#     the emails file and --email-domain=*;
#   - Grants (the cloud repo's spec 001-grants): the reconciler creates a
#     namespace with Pod Security baseline (never privileged), binds a
#     grantable ClusterRole to grant-<service> in a ClusterRoleBinding
#     cloud:<namespace>:<service>, writes an nfs PersistentVolume
#     cloud-<namespace>.<name> of a listed share with only Cloud's mount
#     options (no addr= to another server), whose claim an UPDATE keeps,
#     and its claim nfs-<name>, a Role tailnet-<service> on its own
#     Secret and its RoleBinding to grant-<service>, and a LoadBalancer
#     lan-<service> on the cloud-lan pool; each other shape of these is
#     refused, as are a binding of cluster-admin, a change to a
#     ClusterRoleBinding or PersistentVolume Cloud does not own, and another
#     MetalLB annotation; the reconciler still deletes its binding or
#     volume once the lists drop the ClusterRole or share, and a read-only
#     share's volume is admitted only with mount option ro; an Ingress on a custom zone's host is admitted only
#     with the zone in the lists (a copy with one); App code pods take a GPU
#     in the GPU Grant's shape only, grant-<service> without an automounted
#     token, projected tokens for the API server or Vault, a claim nfs-<name>,
#     root and baseline capabilities only in a baseline namespace, and the
#     pinned tailnet container; the oauth2-proxy's relative redirect and
#     --whitelist-domain shape is admitted beside the old one;
#   - App sign-in (the cloud repo's spec 002-app-sign-in): Cloud's client
#     slug prefix, group limits, Authentik URL, sign-in address and sign-in
#     pods match infra's, and infra's address, port, host and labels are
#     stacks/authentik's terminator (sign-in-address.tf); the egress floor
#     passes app, oauth2-proxy, migrate and job pods to the terminator's
#     pods on its port, once, after the mail-port and toolbox Denies, and
#     keeps the oauth2-proxy's Allow to Authentik's server on 9000; the
#     oauth2-proxy Cloud renders on its App's own client is admitted (with
#     a relative redirect, 23 groups of 150 characters, or none), and so is
#     the shape on the shared client built from infra's pin; each change of
#     the client id, issuer or JWKS (another App, not 6 lower-case hex, the
#     shared client, the internal address), --extra-jwt-issuers, a missing
#     or real client secret, PKCE, offline_access, cookie refresh, groups
#     claim or bearer flag, 24 groups, a 151-character or empty group, the
#     emails file and no gate are refused; app, oauth2-proxy, migrate and
#     job pods carry Authentik's host at its sign-in address as their one
#     hostAliases entry or none, and a second entry, another address or
#     host, and the entry on an edge, worker, cron or toolbox pod are
#     refused; the pass-through Caddyfile of an App that signs people in
#     itself is admitted on a ConfigMap labelled sign-in app or oidc and
#     each loosening of it refused, as are that file unlabelled or labelled
#     edge and the oauth2-proxy file labelled app or oidc; an App pod
#     labelled app or oidc is admitted only wired to its own client, and an
#     oauth2-proxy pod never so labelled; Kyverno's cloud-edge-sign-in, in
#     real writes while each Project exists, refuses a pass-through edge for
#     an App whose pods are not labelled the same (an App on the edge's
#     sign-in, another mode, no Deployment) and admits one whose are;
#     Cloud's fixture "App sign-in modes" applies all three modes;
#   - Cloud's modules apply a private App, a public App (with a built image,
#     a migrate init container and httpGet readiness, liveness and startup
#     probes from its healthCheckPath, connected to an internal App), an
#     internal App (an App Deployment with no edge, oauth2-proxy or
#     Ingress) and a Postgres Service as the
#     reconciler, every Deployment's pod is admitted (Pod Security
#     restricted, cloud-managed-pod), and the destroy succeeds; then the same
#     for each of Cloud's snapshot fixtures (render.fixtures.ts FIXTURES: one
#     App, one Postgres with no pods, a Service removed, hostile env values
#     and the rest), each object and a pod from each template admitted again;
#   - each rendered object is admitted again as a dry run, and each variant
#     the M2 contract forbids is refused with its rule's message: namespace
#     labels, volumes other than emptyDir/configMap/secret/projected/
#     downwardAPI, emptyDirs without a sizeLimit, containers without an
#     ephemeral-storage limit, runtimeClassName, nodeName, nodeSelector,
#     affinity, tolerations, host network, priority, GPU, service account,
#     init containers (only one, named migrate, on App pods, with the App's
#     image and no restartPolicy, and every container rule on it too), probe
#     hosts (liveness, readiness and startup; the App's own httpGet probes
#     with no host and the TCP probe alone are admitted), prometheus.io
#     annotations, a traefik.* Service annotation other than the edge
#     Service's own ServersTransport (cloud-app-edge), the component label, the edge pod
#     (image, args, env and its edge secret, port number, readiness probe,
#     mounts, a second container) and its Caddyfile (structure, upstreams,
#     the forged identity headers it deletes, the edge secret it adds and
#     the homelab cookies it must strip; a suspended App's and a maintenance
#     page admitted, and each with an upstream, other text, another status or
#     a second site refused), 0 replicas admitted on an App Deployment and
#     refused on an edge or oauth2-proxy Deployment, 3 replicas admitted and
#     4 refused on any Deployment, the App's PodDisruptionBudget (2
#     instances) admitted and each loosening of it refused (minAvailable 2
#     or a percentage, maxUnavailable, another eviction policy, edge pods,
#     matchExpressions, a second name), the App pods' soft spread over
#     nodes admitted and each other spread refused, a Caddyfile with and without the App leg's retry
#     lines and its keepalive off admitted (another keepalive refused), the
#     App's preStop sleep
#     (exec and the sleep action) admitted and refused on the edge, the
#     App, edge and oauth2-proxy Deployments each admitted after the drain
#     handoff's rollout restart (the restartedAt template annotation), the
#     oauth2-proxy pod (image, args,
#     upstream, client id, the emails file or --email-domain=* but never
#     both, env, port, mounts), each shape from before app-kit K1 (the
#     Caddyfile with no sign-in check, the edge without its edge secret, the
#     oauth2-proxy proxying to its edge, the Ingress on auth-<app>), edge and
#     oauth2-proxy Services
#     (selector, ports), Ingress annotations, entrypoints, middlewares, class,
#     backends and homelab hosts, quota and limit range labels, names, scope
#     and ephemeral storage, SecretStore and ExternalSecret stores, and any
#     Traefik Middleware;
#   - the migrate Job Cloud's own code builds (migrate-job.ts, B16) is
#     admitted as the reconciler, and so is a pod the Job controller would
#     make from it; each variant cloud-managed-job forbids is refused (a
#     second container, a command, no args or too many, an image by tag, a
#     port or probe, restartPolicy OnFailure, retries, no deadline or TTL,
#     more than one pod, another name, an owner, the component app or
#     another component), as are a migrate pod with no Job
#     owner and a Deployment of migrate pods;
#   - the one-off job Cloud's own code builds for `cloud run` (oneOffJob
#     and job-runs.ts, B20) is admitted as the reconciler, with 64 command
#     items of 4096 characters too, and so is a pod the Job controller would
#     make from it; each variant cloud-managed-one-off-job forbids is
#     refused (a second container, no command, more than 64 items or a
#     longer one, args, an image by tag, a port, probe or hook,
#     restartPolicy OnFailure, retries, more than one pod, a failure
#     policy, no deadline, one past 4260 s, no TTL or a longer one, another
#     name or App, an owner, labels unlike its pod's, an init container,
#     another service account, a hostPath, or relabelled app or migrate), as
#     are a one-off job pod with no Job owner and a Deployment of one-off
#     job pods; the reconciler may create,
#     get, list and delete Jobs and read pod logs in its namespaces only,
#     and may not create pods itself;
#   - shell and psql sessions (the cloud repo's B22): Cloud's modules bind
#     ClusterRole cloud-console-exec to the console in the Project namespace
#     as the reconciler, and every other binding of it is refused; the psql
#     toolbox Job Cloud's own code builds (toolbox.ts) and a pod from it are
#     admitted, and each variant cloud-managed-toolbox-job and the pod rules
#     forbid is refused (a second container, another image or a tag,
#     another command, args, a port or probe, envFrom, another Secret, a
#     token, a writable root, a hostPath, an owner, another name, a longer
#     deadline or TTL, labels unlike its pod's); the real toolbox runs as
#     uid 10001 with a read-only root, no token and its Postgres role; the
#     console, with only Cloud's binding, runs sh in an App pod's app
#     container and psql in the toolbox, and is refused another command,
#     sh in the toolbox, the edge and oauth2-proxy containers, attach,
#     port-forward, Secrets, a namespace that is not managed and the cloud
#     namespace (even with a binding there by mistake); the egress floor
#     denies toolbox pods before any Pass, and Cloud and infra pin the same
#     toolbox image;
#   - the Postgres task Jobs Cloud's own code builds (pg-task-jobs.ts, B28b
#     and B28c: a backup list, a backup, an export, a restore) and their
#     credentials Secrets are admitted as the reconciler in namespace cloud,
#     with Cloud's image equal to infra's pin; each variant cloud-pg-task
#     forbids is refused (another name or owner, retries, a longer deadline,
#     no TTL, a service account token or account, root, host network, an init
#     or second container, an image by tag or another image, another command
#     or args, privilege, a writable root, an added capability, another
#     Secret, a hostPath, the homelab's dumps, an unbounded emptyDir, a port
#     but on an export, a writable nightly volume or mount, a subPath), as is
#     a Secret with another name, owner, key or type, and the same Job in
#     namespace default; the reconciler may create and patch Jobs and create
#     Secrets in cloud, delete task Jobs there but no other Job, but not read, change or delete a Secret there, and
#     creates no pod or Deployment there;
#   - Bucket restore Jobs (the cloud repo's B26c), as Cloud's own code
#     builds them (bucket-task-jobs.ts; to the B26 shape before it exists),
#     with Cloud's image equal to infra's pin: the Job and its key Secret are admitted as the reconciler in cloud
#     (and a key with dots in a name, a 4096-character script, a
#     1024-character key); each variant cloud-bucket-task forbids is refused
#     (name, labels, owner, retries, deadline, TTL, token, service links,
#     account, root, seccomp, host network, init or second container, image,
#     command shape, args, port, probe, privilege, writable root, added
#     capability, a bucket that is not Cloud's, a key with a . or ..
#     segment, a leading / or a control character, a long key, a bad date,
#     other env, another Secret or prefix, no limits, a hostPath, the
#     Postgres dumps, a writable or inline backup volume, a writable or
#     subPath mount), as is a Secret with another name, owner, key or type,
#     both in namespace default, and a restore named for the Postgres rules;
#     cloud-bucket-backups-mount admits the restore pod the Job controller
#     makes and refuses every other pod that names the claim or the backup
#     share inline, in any namespace; the egress floor passes Garage's pods
#     on its S3 port only, once, after the mail-port and toolbox Denies;
#   - worker and cron Services (the cloud repo's B18 and B19), built from the
#     rendered App: a worker Deployment (component worker, a command, no
#     ports, probes or init container, 1 or 0 replicas) and a pod from it are
#     admitted, and one with an init container refused; a CronJob as Cloud
#     renders it (component cron), suspended or with restartPolicy
#     OnFailure, and a pod from its Job template are admitted; a CronJob is
#     refused whose pod is component app, worker, edge, oauth2-proxy or none,
#     has an init container, lacks activeDeadlineSeconds or sets more than
#     43200, or breaks a pod rule (hostPath, nfs, PVC, unbounded emptyDir,
#     no ephemeral-storage limit, host network, service account, GPU,
#     nodeName, toleration, probe host); a cron Job, scheduled and manual,
#     is admitted, and refused with another owner, an owner of another kind,
#     no owner or two, another name, no or a longer deadline, an init
#     container or a hostPath; the reconciler may create CronJobs and Jobs
#     in p-demo, not in default, and admission refuses both in p-adopt;
#   - the reconciler cannot read Secrets outside a Project namespace;
#   - it creates only p-* namespaces carrying the contract's labels, cannot
#     label or delete other namespaces, and writes only in managed namespaces,
#     even where RBAC would let it;
#   - it cannot change or delete Kyverno's tier-quota;
#   - cloud-managed-ingress refuses the homelab's hosts with 600 of them
#     written in, and the API server refuses the policy itself if the hosts
#     were never written in (the marker left in place);
#   - the live host guard (Kyverno ValidatingPolicy cloud-ingress-live-hosts,
#     on the cluster's Kyverno chart and forceFailurePolicyIgnore setting)
#     refuses a Project Ingress host that a homelab Ingress or IngressRoute
#     took after the static map was written, admits a fresh host and an
#     update of the Project's own Ingress, leaves homelab namespaces alone,
#     and Kyverno's admission controller can read what it looks up;
#   - it can bind the project role, only to itself, and no stronger role;
#   - every Vault auth method in the ESO CRD is refused except Kubernetes;
#   - Kyverno's copy condition skips managed namespaces;
#   - Vault's cloud-project role admits only service account cloud-secrets in a
#     labelled namespace, only once Vault may read namespaces, and its token
#     reads only secret/cloud/<its namespace>/*, Services and _cloud/ alike,
#     never secret/cloud/system or a Grant's source path (creds.own-path-only);
#   - the cloud-reconciler policy reads each Grant source path the lists name
#     (a copy of the lists with one credentials path and one vault path) and
#     nothing beside it, and cannot write there (creds.own-path-only);
#   - the cloud-reconciler policy writes and patches secret/cloud/p-*, nothing
#     else under secret/cloud, reads but cannot change secret/cloud/system
#     (the shared Cloud Apps client) or secret/cloud/state-key (the state
#     encryption passphrase, which no Project token reads), and reads only
#     its two database credentials;
#   - the console's cloud-console-buckets role logs in only as
#     cloud/cloud-console and reads Bucket keys (secret/cloud/*/_cloud/
#     bucket-*) and nothing else: no App secret, Postgres entry, registry
#     entry, secret/cloud/system, Garage's admin token or state key;
#   - stacks/authentik writes the client id the oauth2-proxy pin expects.
#
# Needs docker, kind, kubectl, helm (Calico's operator, Kyverno, the External
# Secrets and Traefik CRDs), vault, python3 with PyYAML, bun, and a cloud repo
# checkout with its pinned OpenTofu and provider mirror (.tools/, see its
# README). CLOUD_REPO names the checkout; otherwise the first of ~/code/cloud
# and the M2 worktree ~/code/cloud/.worktrees/v1-m2-reconciler that holds
# modules/project is used (the modules reach the cloud repo's master with
# M2). The kind cluster and Calico come from tests/cloud-calico/kind.sh, which
# refuses to start when too many other kind clusters hold inotify instances.
# Takes about ten minutes.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=cloud-calico/kind.sh
. "$HERE/tests/cloud-calico/kind.sh"
KIND_IMAGE="${CLOUD_ACCESS_KIND_IMAGE:-kindest/node:v1.35.0}"
# The External Secrets chart version the cluster runs, read from its stack.
ESO_VERSION="${CLOUD_ACCESS_ESO_VERSION:-$(grep -m1 -oP '^\s*version\s*=\s*"\K[0-9.]+' "$HERE/stacks/external-secrets/main.tf")}"
# The Traefik chart version the cluster runs, read from its stack.
TRAEFIK_VERSION="${CLOUD_ACCESS_TRAEFIK_VERSION:-$(grep -m1 -oP '^\s*version\s*=\s*"\K[0-9.]+' "$HERE/stacks/traefik/modules/traefik/main.tf")}"
# The Calico version the cluster runs, read from its stack.
CALICO_VERSION="${CLOUD_ACCESS_CALICO_VERSION:-$(grep -m1 -oP '^\s*version\s*=\s*"\Kv[0-9.]+' "$HERE/stacks/calico/main.tf")}"
# The Kyverno chart version the cluster runs, and whether its
# forceFailurePolicyIgnore feature is on, read from its stack.
KYVERNO_VERSION="${CLOUD_ACCESS_KYVERNO_VERSION:-$(grep -m1 -oP '^\s*version\s*=\s*"\K[0-9.]+' "$HERE/stacks/kyverno/modules/kyverno/main.tf")}"
KYVERNO_FORCE_IGNORE="$(grep -A1 -P '^\s*forceFailurePolicyIgnore\s*=\s*\{' "$HERE/stacks/kyverno/modules/kyverno/main.tf" | grep -oP 'enabled\s*=\s*\K(true|false)')"
[ -n "$KYVERNO_VERSION" ] && [ -n "$KYVERNO_FORCE_IGNORE" ] || { echo "FAIL: cannot read the Kyverno chart version or forceFailurePolicyIgnore from stacks/kyverno"; exit 1; }
BUN="${BUN:-/usr/local/bin/bun}"
if [ -z "${CLOUD_REPO:-}" ]; then
  for c in "$HOME/code/cloud" "$HOME/code/cloud/.worktrees/v1-m2-reconciler"; do
    [ -f "$c/modules/project/main.tf" ] && CLOUD_REPO="$c" && break
  done
fi
[ -n "${CLOUD_REPO:-}" ] && [ -f "$CLOUD_REPO/modules/project/main.tf" ] && [ -f "$CLOUD_REPO/src/reconciler/render.ts" ] \
  || { echo "FAIL: no cloud repo with modules/project and src/reconciler/render.ts; set CLOUD_REPO"; exit 1; }
TOFU="${TOFU_BIN:-$CLOUD_REPO/.tools/tofu}"
TOFU_PLUGINS="${TOFU_PLUGIN_DIR:-$CLOUD_REPO/.tools/providers}"
[ -x "$TOFU" ] && [ -d "$TOFU_PLUGINS" ] || { echo "FAIL: no pinned OpenTofu at $TOFU or provider mirror at $TOFU_PLUGINS (cloud repo README, \"Reconciler\")"; exit 1; }
cloud_calico_preflight || exit 1
CLUSTER="${CLOUD_ACCESS_CLUSTER:-cloud-access-$$}"
TMP="$(mktemp -d)"
VAULT_PID=""
cleanup() {
  [ -n "$VAULT_PID" ] && kill "$VAULT_PID" 2>/dev/null
  kind delete cluster --name "$CLUSTER" >/dev/null 2>&1
  rm -rf "$TMP"
}
trap cleanup EXIT
# Nothing here may write to the real home directory: the dev Vault's token
# helper, OpenTofu's plugin cache and bun all get this one.
mkdir -p "$TMP/home"

TOKEN_FILE="$HOME/.vault-token"
token_sum() { [ -f "$TOKEN_FILE" ] && sha256sum "$TOKEN_FILE" | cut -d' ' -f1 || echo absent; }
TOKEN_BEFORE="$(token_sum)"

render() { # <src file> <expression> <out> [extra files...]
  local d src="$1" expr="$2" out="$3" f; d="$(mktemp -d -p "$TMP")"
  shift 3
  cp "$src" "$d/" || { echo "FAIL: cannot copy $src"; exit 1; }
  for f in "$@"; do cp "$f" "$d/" || { echo "FAIL: cannot copy $f"; exit 1; }; done
  if ! (cd "$d" && echo "$expr" | tofu console >"$out" 2>"$d/err"); then
    echo "FAIL: tofu console could not evaluate $src (it must hold only locals)"; cat "$d/err"; exit 1
  fi
}
# The Homelab Service lists (BD14), and a copy with what the real lists do
# not hold yet: a mail entry with a credentials path, a read-only nfs share,
# a grantable Vault path and a custom zone.
LISTS="$HERE/modules/cloud_homelab_services/lists.tf"
mkdir -p "$TMP/fixture-lists"
python3 - "$LISTS" "$TMP/fixture-lists/lists.tf" <<'PY' || { echo "FAIL: the fixture copy of the Homelab Service lists"; exit 1; }
import sys
s = open(sys.argv[1]).read()
for old, new in [
    ("  cloud_homelab_services = merge(\n    {\n", """  cloud_homelab_services = merge(
    {
      mail-fixture = {
        description  = "fixture: the homelab mail server's submission port"
        kind         = "mail"
        destinations = [{ namespace = "mailserver", podSelector = "app == 'mailserver'", ports = [587] }]
        env          = {}
        credentials  = { path = "fixture/mail", env = { SMTP_PASSWORD = "password" } }
      }
      nfs-fixture-ro = {
        description  = "fixture: a read-only share"
        kind         = "nfs"
        destinations = []
        env          = {}
        credentials  = null
        nfs          = { server = "192.168.1.127", share = "/srv/nfs/fixture-ro", readOnly = true }
      }
"""),
    ("  cloud_grantable_vault_paths = {}\n", "  cloud_grantable_vault_paths = { \"fixture/vault-path\" = \"fixture\" }\n"),
    ("  cloud_zones = {}\n", "  cloud_zones = { \"example.org\" = { zoneId = \"fixture\", tunnel = \"fixture\", dnsOnlyCertificate = false } }\n"),
]:
    assert s.count(old) == 1, f"lists.tf no longer holds exactly one {old!r}"
    s = s.replace(old, new)
open(sys.argv[2], "w").write(s)
PY
# The taken hosts taken_hosts.tf would read from the cluster: two real ones
# and 600 more, about three times the homelab's count, so the policy is
# checked at a size the cluster can reach.
python3 - "$TMP/taken_hosts_stub.tf" <<'PY'
import json, sys
hosts = {"nextcloud.viktorbarzin.me": "ingress nextcloud/nextcloud", "t3.viktorbarzin.me": "ingressroute t3code/t3-native"}
hosts.update({f"homelab-host-{i:03d}.viktorbarzin.me": f"ingress ns-{i:03d}/web-{i:03d}" for i in range(600)})
open(sys.argv[1], "w").write("locals {\n  cloud_taken_hosts = " + json.dumps(hosts) + "\n}\n")
PY
render "$HERE/stacks/cloud/access_rules.tf" \
  'jsonencode({homelab = local.cloud_homelab_services, cluster_roles = local.cloud_grantable_cluster_roles, vault_dest = local.cloud_vault.destination, lan = local.cloud_lan, tailnet = local.cloud_tailnet, cluster = local.cloud_reconciler_cluster_rules, project = local.cloud_reconciler_project_rules, policies = local.cloud_admission_policies_applied, raw_policies = local.cloud_admission_policies, marker = local.cloud_taken_hosts_marker, project_role = local.cloud_project_role_name, auth_refused = local.cloud_secretstore_auth_refused, tier = local.cloud_tier, floor = local.cloud_project_egress_floor, ingress_floor = local.cloud_project_ingress_floor, app_port = local.cloud_app_port, egress = local.cloud_egress_excluded, denied_ports = local.cloud_egress_denied_tcp_ports, edge = local.cloud_edge, oauth2_proxy = local.cloud_oauth2_proxy, oauth2_app_client = local.cloud_oauth2_proxy_app_client, app_client_prefix = local.cloud_app_client_prefix, sign_in = local.cloud_authentik_sign_in, client_id = local.cloud_apps_client_id, strip_required = local.cloud_strip_cookies_required, live_guard = local.cloud_live_host_guard, live_guard_role = local.cloud_live_host_guard_kyverno_role, sign_in_guard = local.cloud_edge_sign_in_guard, edge_transport = local.cloud_edge_transport, edge_transport_manifest = local.cloud_edge_transport_manifest, console_exec = local.cloud_console_exec, toolbox = local.cloud_toolbox, cloud_rules = local.cloud_reconciler_cloud_rules, pg_task = local.cloud_pg_task, bucket_task = local.cloud_bucket_task, garage = local.cloud_garage})' \
  "$TMP/k8s.raw" "$TMP/taken_hosts_stub.tf" "$LISTS"
render "$HERE/stacks/cloud/access_rules.tf" \
  'jsonencode({homelab = local.cloud_homelab_services, floor = local.cloud_project_egress_floor, policies = local.cloud_admission_policies_applied})' \
  "$TMP/k8s-fixture.raw" "$TMP/taken_hosts_stub.tf" "$TMP/fixture-lists/lists.tf"
render "$HERE/stacks/vault/cloud_policies.tf" \
  'jsonencode({reconciler = local.cloud_reconciler_policy, project = local.cloud_project_policy_template, selector = local.cloud_project_namespace_selector, ns_reader = local.vault_namespace_reader_rules, console_buckets = local.cloud_console_buckets_policy})' \
  "$TMP/vault.raw" "$LISTS"
render "$HERE/stacks/vault/cloud_policies.tf" \
  'jsonencode({reconciler = local.cloud_reconciler_policy, sources = local.cloud_reconciler_grant_source_paths})' \
  "$TMP/vault-fixture.raw" "$TMP/fixture-lists/lists.tf"
render "$HERE/stacks/kyverno/modules/kyverno/generate-conditions.tf" \
  'jsonencode({condition = local.generate_skip_system_namespaces})' \
  "$TMP/kyverno.raw"

# Cloud's renderer, run from its own checkout.
(cd "$CLOUD_REPO" && HOME="$TMP/home" "$BUN" "$HERE/tests/cloud-access/render.ts" "$CLOUD_REPO" "$TMP/tofu") >"$TMP/render.log" 2>&1 \
  || { echo "FAIL: Cloud's renderer ($CLOUD_REPO)"; cat "$TMP/render.log"; exit 1; }

python3 - "$TMP" "$HERE/stacks/traefik/modules/traefik/main.tf" <<'PY' || exit 1
import json, re, sys, pathlib, yaml
d = pathlib.Path(sys.argv[1])
k = json.loads(json.loads((d / "k8s.raw").read_text()))
fx = json.loads(json.loads((d / "k8s-fixture.raw").read_text()))
v = json.loads(json.loads((d / "vault.raw").read_text()))
vfx = json.loads(json.loads((d / "vault-fixture.raw").read_text()))
kc = json.loads(json.loads((d / "kyverno.raw").read_text()))["condition"]
contract = json.loads((d / "tofu" / "contract.json").read_text())

def rules(rs):
    out = []
    for r in rs:
        o = {"apiGroups": r["api_groups"], "resources": r["resources"], "verbs": r["verbs"]}
        if r.get("resource_names"):
            o["resourceNames"] = r["resource_names"]
        out.append(o)
    return out

sa = lambda name, ns: {"kind": "ServiceAccount", "name": name, "namespace": ns}
docs = [
    {"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": "cloud", "labels": {"tier": "4-aux"}}},
    {"apiVersion": "v1", "kind": "ServiceAccount", "metadata": {"name": "cloud-reconciler", "namespace": "cloud"}},
    {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRole", "metadata": {"name": "cloud-reconciler"}, "rules": rules(k["cluster"])},
    {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRole", "metadata": {"name": k["project_role"]}, "rules": rules(k["project"])},
    {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRoleBinding", "metadata": {"name": "cloud-reconciler"},
     "subjects": [sa("cloud-reconciler", "cloud")],
     "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": "cloud-reconciler"}},
    # B22: the console's service account and its exec role, bound only by
    # Cloud's modules/project in each Project namespace.
    {"apiVersion": "v1", "kind": "ServiceAccount", "metadata": {"name": k["console_exec"]["service_account"], "namespace": "cloud"}},
    {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRole", "metadata": {"name": k["console_exec"]["role"]}, "rules": rules(k["console_exec"]["rules"])},
    # Postgres task Jobs (the cloud repo's B28b, B28c) in namespace cloud.
    {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "Role", "metadata": {"name": "cloud-reconciler-tasks", "namespace": "cloud"}, "rules": rules(k["cloud_rules"])},
    {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "RoleBinding", "metadata": {"name": "cloud-reconciler-tasks", "namespace": "cloud"},
     "subjects": [sa("cloud-reconciler", "cloud")],
     "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "Role", "name": "cloud-reconciler-tasks"}},
]
# A grantable ClusterRole of the lists (stacks/infra-map's in the cluster).
for name in k["cluster_roles"]:
    docs.append({"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRole",
                 "metadata": {"name": name, "labels": {"cloud.viktorbarzin.me/grantable": "true"}},
                 "rules": [{"apiGroups": ["networking.k8s.io"], "resources": ["ingresses"], "verbs": ["get", "list"]}]})
(d / "rbac.yaml").write_text(yaml.safe_dump_all(docs))
(d / "tailnet.json").write_text(json.dumps(k["tailnet"]))
(d / "cluster_roles.json").write_text(json.dumps(sorted(k["cluster_roles"])))
(d / "lan.json").write_text(json.dumps(k["lan"]))
(d / "nfs-shares.txt").write_text("\n".join(e["nfs"]["share"] for e in k["homelab"].values() if e["kind"] == "nfs" and not e["nfs"]["readOnly"]))
# cloud-managed-ingress as the copy of the lists with a custom zone renders it.
(d / "vap-ingress.yaml").write_text(yaml.safe_dump(k["policies"]["managed_ingress"]))
(d / "vap-ingress-zone.yaml").write_text(yaml.safe_dump(fx["policies"]["managed_ingress"]))
# cloud-reconciler-scope as the real lists and the copy with a read-only
# share render it.
(d / "vap-scope.yaml").write_text(yaml.safe_dump(k["policies"]["reconciler_scope"]))
(d / "vap-scope-ro.yaml").write_text(yaml.safe_dump(fx["policies"]["reconciler_scope"]))
(d / "nfs-ro-share.txt").write_text(next(e["nfs"]["share"] for e in fx["homelab"].values() if e["kind"] == "nfs" and e["nfs"]["readOnly"]))
(d / "pg_task.json").write_text(json.dumps(k["pg_task"]))
# App sign-in (the cloud repo's spec 002-app-sign-in): infra's pin on the
# shared client, from which variants.py builds the shape before it, and
# Authentik's sign-in address the pods' hostAliases entry names.
(d / "oauth2_shared.json").write_text(json.dumps({key: k["oauth2_proxy"][key] for key in ["args_private", "args_public", "emails_dir"]}))
(d / "sign_in.json").write_text(json.dumps(k["sign_in"]))
(d / "bucket_task.json").write_text(json.dumps(k["bucket_task"]))
(d / "vap.yaml").write_text(yaml.safe_dump_all(list(k["policies"].values())))
# cloud-managed-ingress as it would be applied without the taken hosts.
(d / "vap-ingress-unfilled.yaml").write_text(yaml.safe_dump(k["raw_policies"]["managed_ingress"]))
(d / "tier.yaml").write_text(yaml.safe_dump(k["tier"]))
(d / "floors.yaml").write_text(yaml.safe_dump_all([k["floor"], k["ingress_floor"]]))
(d / "types.json").write_text(json.dumps({"auth_refused": k["auth_refused"]}))
# Kyverno's copy condition on a real API server: a probe policy refuses a
# namespace labelled kyverno-probe exactly when Kyverno would copy the Secrets.
(d / "kyverno-probe.yaml").write_text(yaml.safe_dump_all([
    {"apiVersion": "admissionregistration.k8s.io/v1", "kind": "ValidatingAdmissionPolicy", "metadata": {"name": "probe-kyverno-copy"},
     "spec": {"failurePolicy": "Fail",
              "matchConstraints": {"resourceRules": [{"apiGroups": [""], "apiVersions": ["v1"], "operations": ["CREATE"], "resources": ["namespaces"]}]},
              "matchConditions": [{"name": "probe", "expression": "has(object.metadata.labels) && 'kyverno-probe' in object.metadata.labels"},
                                  {"name": "target-namespace", "expression": kc}],
              "validations": [{"expression": "false", "message": "kyverno would copy tls-secret and registry-credentials here"}]}},
    {"apiVersion": "admissionregistration.k8s.io/v1", "kind": "ValidatingAdmissionPolicyBinding", "metadata": {"name": "probe-kyverno-copy"},
     "spec": {"policyName": "probe-kyverno-copy", "validationActions": ["Deny"]}},
]))
(d / "project_role").write_text(k["project_role"])
(d / "console_exec.json").write_text(json.dumps(k["console_exec"]))
# The live host guard: Kyverno's ValidatingPolicy and the ClusterRole that
# lets Kyverno's admission controller read IngressRoutes.
lr = k["live_guard_role"]
(d / "kyverno-guard-role.yaml").write_text(yaml.safe_dump(
    {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRole", "metadata": {"name": lr["name"], "labels": lr["labels"]}, "rules": rules(lr["rules"])}))
(d / "kyverno-guard.yaml").write_text(yaml.safe_dump(k["live_guard"]))
(d / "kyverno-guard-name").write_text(k["live_guard"]["metadata"]["name"])
# The pass-through edge's guard (the cloud repo's spec 002-app-sign-in).
(d / "kyverno-sign-in.yaml").write_text(yaml.safe_dump(k["sign_in_guard"]))
(d / "kyverno-sign-in-name").write_text(k["sign_in_guard"]["metadata"]["name"])

# The contract between Cloud's renderer and infra, and the floor's shape.
# The floors are applied through calico-apiserver below;
# tests/cloud-calico.test.sh also runs them through Felix.
problems = []
# calico-apiserver runs every admission policy in the cluster; a paramKind
# starts an informer it may not have the RBAC for (access_rules.tf).
for name, pol in k["policies"].items():
    if "paramKind" in pol.get("spec", {}) or "paramRef" in pol.get("spec", {}):
        problems.append(f"{name} takes a parameter, which makes calico-apiserver unready")
raw, applied = json.dumps(k["raw_policies"]), json.dumps(k["policies"])
if raw.count(k["marker"]) != 1 or k["marker"] not in json.dumps(k["raw_policies"]["managed_ingress"]):
    problems.append(f"the taken-hosts marker {k['marker']} should appear once, in cloud-managed-ingress")
if k["marker"] in applied or "homelab-host-599.viktorbarzin.me" not in applied:
    problems.append("cloud_admission_policies_applied does not write the taken hosts in place of the marker")
if contract["images"]["edge"] != k["edge"]["image"]:
    problems.append(f"edge image: Cloud renders {contract['images']['edge']}, infra requires {k['edge']['image']}")
if contract["images"]["oauth2Proxy"] != k["oauth2_proxy"]["image"]:
    problems.append(f"oauth2-proxy image: Cloud renders {contract['images']['oauth2Proxy']}, infra requires {k['oauth2_proxy']['image']}")
# The psql toolbox image (B22): the one Cloud runs is the one the policy pins.
if contract.get("toolboxImages") is not None and contract["toolboxImages"] != k["toolbox"]["images"]:
    problems.append(f"toolbox images: Cloud runs {contract['toolboxImages']}, infra pins {k['toolbox']['images']}")
missing = set(k["strip_required"]) - set(contract["stripCookies"])
if missing:
    problems.append(f"Cloud's strip list {contract['stripCookies']} lacks {sorted(missing)}")
for shape in ["args_private", "args_public"]:
    if contract["authentik"]["appSlug"] != "cloud-apps" or f"/application/o/{contract['authentik']['appSlug']}/" not in " ".join(k["oauth2_proxy"][shape]):
        problems.append(f"Authentik slug: Cloud uses {contract['authentik']['appSlug']}, infra's oauth2-proxy pin ({shape}) expects cloud-apps")
    if f"--client-id={k['client_id']}" not in k["oauth2_proxy"][shape]:
        problems.append(f"oauth2-proxy pin ({shape}) does not use client id {k['client_id']}")
# App sign-in (the cloud repo's spec 002-app-sign-in): Cloud's client slugs,
# group limits and Authentik's sign-in address and pods are infra's, and
# infra's address, port and host are the terminator stacks/authentik runs
# (sign-in-address.tf). A cloud checkout from before it has no signIn.
si = k["sign_in"]
csi = contract.get("signIn")
if csi is not None:
    ca = contract["authentik"]
    if csi["slugPrefix"] != k["app_client_prefix"]:
        problems.append(f"App client slugs: Cloud uses {csi['slugPrefix']}<App>-<hex>, infra admits {k['app_client_prefix']}")
    if csi["maxGroups"] + 3 != k["oauth2_app_client"]["max_groups"] or csi["maxGroupName"] != k["oauth2_app_client"]["max_group_name"]:
        problems.append(f"--allowed-group limits: Cloud {csi['maxGroups']} admitted groups (plus 3) of {csi['maxGroupName']} characters, infra {k['oauth2_app_client']['max_groups']} of {k['oauth2_app_client']['max_group_name']}")
    if ca.get("address") != si["address"]:
        problems.append(f"Authentik's sign-in address: Cloud's default {ca.get('address')}, infra {si['address']}")
    if ca.get("url") != f"https://{si['host']}":
        problems.append(f"Authentik's public URL: Cloud {ca.get('url')}, infra's hostAliases host {si['host']}")
    net = ca.get("signInNetwork") or {}
    if net.get("namespace") != si["namespace"] or net.get("port") != si["port"]:
        problems.append(f"Authentik's sign-in pods: Cloud's default {net}, infra {si['namespace']} port {si['port']}")
    for term in (net.get("podSelector") or "").split(" && "):
        if term not in si["pod_selector"].split(" && "):
            problems.append(f"Authentik's sign-in pods: Cloud's default selector term {term!r} is not in infra's {si['pod_selector']!r}")
sign_in_tf = (pathlib.Path(sys.argv[2]).parents[4] / "stacks/authentik/modules/authentik/sign-in-address.tf").read_text()
for name, want in [("host", si["host"]), ("cluster_ip", si["address"]), ("container_port", str(si["port"]))]:
    m = re.search(rf'^\s*{name}\s*=\s*"?([^"\n]+?)"?\s*$', sign_in_tf, re.M)
    if not m or m.group(1) != want:
        problems.append(f"stacks/authentik sign-in-address.tf {name} is {m.group(1) if m else None!r}, infra's Cloud rules say {want!r}")
for label, value in re.findall(r'"(app\.kubernetes\.io/(?:name|component))"\s*=\s*"([^"]+)"', sign_in_tf)[:2]:
    if f"{label} == '{value}'" not in si["pod_selector"]:
        problems.append(f"infra's sign-in pod selector {si['pod_selector']!r} does not name the terminator's {label} {value}")
if set(si["components"]) != {"app", "oauth2-proxy", "migrate", "job"}:
    problems.append(f"the pods that sign people in are app, oauth2-proxy, migrate and job; infra says {si['components']}")
if set(k["oauth2_proxy"]) & {"args_v1"}:
    problems.append("oauth2-proxy pin: args_v1 (the private App before app-kit K1) is gone; only args_private and args_public")
# --email-domain=* only in the public shape, which has no emails file.
for shape in ["args_private", "args_public"]:
    a = k["oauth2_proxy"][shape]
    if ("--email-domain=*" in a) == any(x.startswith("--authenticated-emails-file") for x in a):
        problems.append(f"oauth2-proxy pin {shape} must hold exactly one of --email-domain=* and the emails file: {a}")
# The home WAN IP (hairpin into Traefik) and backup-mx, which admits the home
# WAN IP on 22 and 9100 (access_rules.tf, cloud_egress_excluded).
for net in ["176.12.22.76/32", "92.5.132.215/32"]:
    if net not in k["egress"]["ipv4"]:
        problems.append(f"egress exclusions: infra's list lacks {net}")
for fam in ["ipv4", "ipv6"]:
    if sorted(contract["egressExcluded"][fam]) != sorted(k["egress"][fam]):
        problems.append(f"egress exclusions ({fam}): Cloud {sorted(contract['egressExcluded'][fam])}, infra {sorted(k['egress'][fam])}")
egress = k["floor"]["spec"]["egress"]
for i, r in enumerate(egress):
    nets = r.get("destination", {}).get("nets", []) + r.get("destination", {}).get("notNets", [])
    if len({":" in n for n in nets}) > 1:
        problems.append(f"floor rule {i} mixes IPv4 and IPv6 (Calico refuses it): {r}")
if egress[-1] != {"action": "Deny"}:
    problems.append(f"floor does not end in Deny: {egress[-1]}")
for fam, net in [("ipv4", "0.0.0.0/0"), ("ipv6", "::/0")]:
    internet = [r for r in egress if r.get("destination", {}).get("nets") == [net]]
    if len(internet) != 1 or internet[0]["action"] != "Pass" or sorted(internet[0]["destination"].get("notNets", [])) != sorted(k["egress"][fam]):
        problems.append(f"floor: no single Pass to {net} minus the {fam} exclusions: {internet}")
# The mail ports (V8): Cloud denies the same ones, and the floor denies them
# in one TCP rule with no addresses (so both IP families) before every Pass.
want_ports = [25, 465, 587, 2525]
if sorted(k["denied_ports"]) != want_ports:
    problems.append(f"denied TCP ports: infra {k['denied_ports']}, want {want_ports}")
if sorted(contract.get("egressDeniedTcpPorts") or []) != sorted(k["denied_ports"]):
    problems.append(f"denied TCP ports: Cloud {contract.get('egressDeniedTcpPorts')}, infra {k['denied_ports']}")
def is_mail_pass(r):
    """A Pass of the homelab mail server on TCP 587 (a mail Grant, I5)."""
    return r.get("action") == "Pass" and r.get("protocol") == "TCP" and r.get("destination", {}).get("ports") == [587]


def smtp_denies(rules):
    return [i for i, r in enumerate(rules) if r.get("action") == "Deny" and r.get("protocol") == "TCP"
            and sorted(r.get("destination", {}).get("ports", [])) == sorted(k["denied_ports"])
            and set(r.get("destination", {})) == {"ports"} and "source" not in r]


def family_rules(base, nets, ports):
    return [dict(base, destination={"nets": n, "ports": ports}) for n in
            [[x for x in nets if ":" not in x], [x for x in nets if ":" in x]] if n]


# The pods that run App code (an App, a worker, a cron run, a Deploy's
# migrations, a one-off job), never a toolbox, an edge or an oauth2-proxy.
APP_CODE = {"source": {"selector": "cloud.viktorbarzin.me/component in {'app', 'worker', 'cron', 'migrate', 'job'}"}}


def mail_rules(homelab):
    """The mail Passes the floor must hold: TCP 587 from App code pods to each mail entry's destination."""
    out = []
    for e in homelab.values():
        if e["kind"] != "mail":
            continue
        for dst in e["destinations"]:
            if dst.get("namespace"):
                out.append({"action": "Pass", "protocol": "TCP", **APP_CODE, "destination": {
                    "namespaceSelector": f"projectcalico.org/name == '{dst['namespace']}'", "selector": dst["podSelector"], "ports": [587]}})
            else:
                out += family_rules({"action": "Pass", "protocol": "TCP", **APP_CODE}, dst["nets"], [587])
    return out


def check_mail(rules, homelab, what):
    """The mail-port Deny comes before every Pass but the mail server's,
    which sit right before it, one per mail entry destination, TCP 587 only."""
    smtp = smtp_denies(rules)
    first = min([i for i, r in enumerate(rules) if r.get("action") == "Pass" and not is_mail_pass(r)], default=len(rules))
    if len(smtp) != 1 or smtp[0] > first:
        problems.append(f"{what}: no single Deny of TCP {k['denied_ports']} to every address before the first Pass but the mail server's (rule {smtp}, first Pass {first})")
        return smtp
    mail = [i for i, r in enumerate(rules) if is_mail_pass(r)]
    want = mail_rules(homelab)
    if [rules[i] for i in mail] != want or mail != list(range(smtp[0] - len(mail), smtp[0])):
        problems.append(f"{what}: the mail Passes before the mail-port Deny should be {want}, have {[(i, rules[i]) for i in mail]}")
    return smtp


smtp = check_mail(egress, k["homelab"], "floor")
first_pass = min([i for i, r in enumerate(egress) if r.get("action") == "Pass" and not is_mail_pass(r)], default=len(egress))
# The copy of the lists with a mail entry: its one Pass, and nothing else moves.
fx_egress = fx["floor"]["spec"]["egress"]
if not mail_rules(fx["homelab"]):
    problems.append("fixture lists: no mail entry")
check_mail(fx_egress, fx["homelab"], "floor with a mail entry")
if [r for r in fx_egress if not is_mail_pass(r)] != [r for r in egress if not is_mail_pass(r)]:
    problems.append(f"floor with a mail entry: rules beside the mail Pass changed: {[r for r in fx_egress if not is_mail_pass(r) and r not in egress]}")
# Nothing before the Deny may let a mail port through: every earlier Allow or
# Pass names ports, none of them a mail port, or is not TCP. The mail
# server's own Passes are checked above.
for i, r in enumerate(egress[:smtp[0] if smtp else 0]):
    if r.get("action") not in ("Allow", "Pass") or r.get("protocol") not in (None, "TCP") or is_mail_pass(r):
        continue
    ports = r.get("destination", {}).get("ports")
    if not ports or set(ports) & set(k["denied_ports"]):
        problems.append(f"floor rule {i} comes before the mail-port Deny and lets a mail port through: {r}")
# A psql toolbox (B22) gets DNS and the CNPG primary, then a Deny before any
# Pass: no internet, no other pod.
tb_deny = [i for i, r in enumerate(egress) if r == {"action": "Deny", "source": {"selector": "cloud.viktorbarzin.me/component == 'toolbox'"}}]
if len(tb_deny) != 1 or tb_deny[0] > first_pass:
    problems.append(f"floor: no single Deny of toolbox pods before the first Pass (rule {tb_deny}, first Pass {first_pass})")
# creds.own-path-only: the mail Passes come before the toolbox Deny, so each
# takes App code pods only; with a mail entry in the lists, no Allow or Pass
# before the toolbox Deny may match a toolbox pod but DNS and the CNPG
# primary (and the oauth2-proxy's Authentik Allow, which names its source).
NOT_TOOLBOX = [APP_CODE["source"], {"selector": "cloud.viktorbarzin.me/component == 'oauth2-proxy'"}]
def before_toolbox_deny(rs):
    at = [i for i, r in enumerate(rs) if r == {"action": "Deny", "source": {"selector": "cloud.viktorbarzin.me/component == 'toolbox'"}}]
    return rs[:at[0]] if at else rs
for what, floor_rules in [("floor", egress), ("floor with a mail entry", fx["floor"]["spec"]["egress"])]:
    for r in before_toolbox_deny(floor_rules):
        dst = r.get("destination", {})
        if r.get("action") not in ("Allow", "Pass") or r.get("source") in NOT_TOOLBOX:
            continue
        if "source" not in r and (dst.get("ports") == [53] or dst.get("selector") == "cnpg.io/instanceRole == 'primary'"):
            continue
        problems.append(f"{what}: a rule before the toolbox Deny passes a toolbox pod: {r}")
# App sign-in (the cloud repo's spec 002-app-sign-in, BD2): one Pass to the
# terminator's pods on its port, for App, oauth2-proxy, migrate and job pods
# only, after the mail-port and toolbox Denies; never an Allow, so Cloud's
# Project policy decides. The oauth2-proxy's Allow to Authentik's server on
# 9000 stays until the contract step.
want_sign_in = {"action": "Pass", "protocol": "TCP",
                "source": {"selector": "cloud.viktorbarzin.me/component in {" + ", ".join(f"'{c}'" for c in si["components"]) + "}"},
                "destination": {"namespaceSelector": f"projectcalico.org/name == '{si['namespace']}'", "selector": si["pod_selector"], "ports": [si["port"]]}}
to_sign_in = [i for i, r in enumerate(egress) if si["pod_selector"] == r.get("destination", {}).get("selector") or si["port"] in r.get("destination", {}).get("ports", [])]
if len(to_sign_in) != 1 or egress[to_sign_in[0]] != want_sign_in:
    problems.append(f"floor: want exactly one rule to Authentik's sign-in, {want_sign_in}; have {[egress[i] for i in to_sign_in]}")
elif (smtp and to_sign_in[0] < smtp[0]) or (tb_deny and to_sign_in[0] < tb_deny[0]):
    problems.append(f"floor: the Pass to Authentik's sign-in (rule {to_sign_in[0]}) comes before the mail-port or toolbox Deny")
to_9000 = [r for r in egress if r.get("destination", {}).get("ports") == [9000]]
if to_9000 != [{"action": "Allow", "protocol": "TCP", "source": {"selector": "cloud.viktorbarzin.me/component == 'oauth2-proxy'"},
                "destination": {"namespaceSelector": "projectcalico.org/name == 'authentik'", "selector": "app.kubernetes.io/name == 'authentik' && app.kubernetes.io/component == 'server'", "ports": [9000]}}]:
    problems.append(f"floor: the oauth2-proxy's Allow to Authentik's server on 9000 must stay until the contract step; have {to_9000}")
# Buckets (B26): one Pass to Garage's pods on its S3 port only, after the
# mail-port and toolbox Denies; never an Allow, so Cloud's Project policy
# decides which Projects reach it.
g = k["garage"]
to_garage = [i for i, r in enumerate(egress) if g["namespace"] in r.get("destination", {}).get("namespaceSelector", "")]
want_garage = {"action": "Pass", "protocol": "TCP", "destination": {
    "namespaceSelector": f"projectcalico.org/name == '{g['namespace']}'",
    "selector": f"{g['pod_label']['key']} == '{g['pod_label']['value']}'", "ports": [g["s3_port"]]}}
if len(to_garage) != 1 or egress[to_garage[0]] != want_garage:
    problems.append(f"floor: want exactly one rule to Garage, {want_garage}; have {[egress[i] for i in to_garage]}")
elif (smtp and to_garage[0] < smtp[0]) or (tb_deny and to_garage[0] < tb_deny[0]):
    problems.append(f"floor: the Pass to Garage (rule {to_garage[0]}) comes before the mail-port or toolbox Deny")
# Grants (the cloud repo's spec 001-grants, I3, I18): each Homelab Service
# destination (but a mail entry's), a tailnet entry's control server and
# API server (its node state), each grantable ClusterRole's API server and
# Vault's API pods, passed for TCP only (the list's ports are TCP ports) after the
# mail-port and toolbox Denies and before the Pass of managed namespaces;
# never an Allow, so Cloud's Project policy decides which Service reaches
# which.
dests = [dst for e in k["homelab"].values() if e["kind"] != "mail" for dst in e["destinations"]]
dests += [dst for e in k["homelab"].values() if e["kind"] == "tailnet" for dst in (e["tailnet"]["control"], e["tailnet"]["apiServer"])]
dests += [r["apiServer"] for r in k["cluster_roles"].values()] + [k["vault_dest"]]
want_grants = []
for dst in dests:
    for proto in ["TCP"]:
        if dst.get("namespace"):
            want_grants.append({"action": "Pass", "protocol": proto, "destination": {
                "namespaceSelector": f"projectcalico.org/name == '{dst['namespace']}'", "selector": dst["podSelector"], "ports": dst["ports"]}})
        else:
            want_grants += family_rules({"action": "Pass", "protocol": proto}, dst["nets"], dst["ports"])
managed_pass = [i for i, r in enumerate(egress) if r == {"action": "Pass", "destination": {"namespaceSelector": "cloud.viktorbarzin.me/managed == 'true'"}}]
for w in want_grants:
    at = [i for i, r in enumerate(egress) if r == w]
    if len(at) != 1:
        problems.append(f"floor: want exactly one Grant Pass {w}, have {len(at)}")
    elif (tb_deny and at[0] < tb_deny[0]) or (smtp and at[0] < smtp[0]) or (managed_pass and at[0] > managed_pass[0]):
        problems.append(f"floor: the Grant Pass {w} (rule {at[0]}) is not between the toolbox Deny and the Pass of managed namespaces")
for r in egress:
    if r.get("action") == "Pass" and r.get("protocol") == "UDP":
        problems.append(f"floor: a Grant destination is passed for UDP; Cloud allows Grants on TCP only: {r}")
if not any(r.get("destination", {}).get("ports") == [8200] and "vault" in r["destination"].get("namespaceSelector", "") for r in egress):
    problems.append("floor: no Pass to Vault's API on 8200 (vaultRole Grants, I18)")
if not any(r.get("destination", {}).get("ports") == [6443] for r in egress):
    problems.append("floor: no Pass to the API server on 6443 (clusterRead Grants, I6)")
for r in egress:
    if r.get("action") == "Allow" and any(r == dict(w, action="Allow") for w in want_grants):
        problems.append(f"floor: a Grant destination is an Allow, which the Project policy could not narrow: {r}")
dns = [r for r in egress if r.get("action") == "Allow" and 53 in r.get("destination", {}).get("ports", [])]
if not any(r["destination"].get("nets") == ["10.96.0.10/32"] for r in dns) or not any("kube-dns" in r["destination"].get("selector", "") for r in dns):
    problems.append(f"floor: DNS must be allowed to the kube-dns ClusterIP and the CoreDNS pods: {dns}")
if any(r.get("action") == "Allow" and r.get("destination", {}).get("nets", [None])[0] in ("0.0.0.0/0", "::/0") for r in egress):
    problems.append("floor: an Allow to the internet would stop the Project policy narrowing it")
# The ingress floor: Traefik reaches only edge pods, App pods accept only edge
# pods and, on Cloud's App port only, App pods of managed namespaces (an
# internal App's callers), oauth2-proxy pods only edge pods, and everything
# else is denied.
ing = k["ingress_floor"]["spec"]
managed = "cloud.viktorbarzin.me/managed == 'true'"
if contract.get("appPort") != k["app_port"]:
    problems.append(f"App port: Cloud renders {contract.get('appPort')}, infra's floor passes {k['app_port']}")
app_to_app = {"action": "Pass", "protocol": "TCP",
              "source": {"namespaceSelector": managed, "selector": "cloud.viktorbarzin.me/component == 'app'"},
              "destination": {"selector": "cloud.viktorbarzin.me/component == 'app' && cloud.viktorbarzin.me/access == 'internal'", "ports": [k["app_port"]]}}
if [r for r in ing["ingress"] if r == app_to_app] != [app_to_app]:
    problems.append(f"ingress floor: no single Pass of App pods to internal App pods (access=internal) on TCP {k['app_port']} inside managed namespaces")
# LAN inbound (I9): the Site LANs of the lists, one rule per IP family, to
# pods labelled lan-inbound only.
lan_in = [r for r in ing["ingress"] if "lan-inbound" in r.get("destination", {}).get("selector", "")]
want_lan = [{"action": "Pass", "source": {"nets": n}, "destination": {"selector": "cloud.viktorbarzin.me/lan-inbound == 'true'"}}
            for n in [[x for x in k["lan"]["sources"] if ":" not in x], [x for x in k["lan"]["sources"] if ":" in x]] if n]
if lan_in != want_lan or not want_lan:
    problems.append(f"ingress floor: the LAN Pass should be {want_lan}, have {lan_in}")
for r in ing["ingress"]:
    if r.get("source", {}).get("nets") and r not in want_lan:
        problems.append(f"ingress floor: a Pass from addresses other than the lists' Site LANs to lan-inbound pods: {r}")
if ing.get("types") != ["Ingress"] or ing.get("tier") != "cloud" or ing["ingress"][-1] != {"action": "Deny"}:
    problems.append(f"ingress floor: not an Ingress policy in tier cloud ending in Deny: {ing}")
comp = "cloud.viktorbarzin.me/component"
for r in ing["ingress"][:-1]:
    if r["action"] != "Pass":
        problems.append(f"ingress floor: a rule other than Pass before the Deny: {r}")
    dst = r.get("destination", {}).get("selector", "")
    src = r.get("source", {})
    if "'app'" in dst and src.get("selector") != f"{comp} == 'edge'" and r != app_to_app:
        problems.append(f"ingress floor: App pods reachable from something other than edge pods and the App port's callers: {r}")
    if "traefik" in src.get("namespaceSelector", "") and ("'app'" in dst or not dst):
        problems.append(f"ingress floor: Traefik reaches App pods: {r}")
    if "traefik" in src.get("namespaceSelector", "") and "'oauth2-proxy'" in dst:
        problems.append(f"ingress floor: Traefik reaches oauth2-proxy pods (the private App before app-kit K1): {r}")
    if "'oauth2-proxy'" in src.get("selector", "") and "'edge'" in dst:
        problems.append(f"ingress floor: oauth2-proxy pods reach edge pods (the private App before app-kit K1): {r}")
if not any("traefik" in r.get("source", {}).get("namespaceSelector", "") and r["destination"]["selector"] == f"{comp} == 'edge'" for r in ing["ingress"][:-1]):
    problems.append("ingress floor: Traefik cannot reach edge pods")
# The edge asks its oauth2-proxy on 4180 (app-kit K1), and only on that port.
to_auth = [r for r in ing["ingress"][:-1] if r.get("source", {}).get("selector") == f"{comp} == 'edge'" and "'oauth2-proxy'" in r["destination"].get("selector", "")]
if len(to_auth) != 1 or to_auth[0].get("protocol") != "TCP" or to_auth[0]["destination"].get("ports") != [4180]:
    problems.append(f"ingress floor: edge pods should reach oauth2-proxy pods on TCP 4180 only: {to_auth}")
# The edge's ServersTransport: the name Cloud's edge Service gives
# (EDGE_SERVERS_TRANSPORT's default), the 125 s header wait, and the global
# transport's other settings (stacks/traefik), so only the wait differs.
et, em = k["edge_transport"], k["edge_transport_manifest"]
if contract.get("edgeServersTransport") != et["ref"]:
    problems.append(f"edge ServersTransport: Cloud names {contract.get('edgeServersTransport')}, infra declares {et['ref']}")
if et["ref"] != f"{em['metadata']['namespace']}-{em['metadata']['name']}@kubernetescrd":
    problems.append(f"edge ServersTransport: {et['ref']} does not name {em['metadata']}")
traefik_tf = pathlib.Path(sys.argv[2]).read_text()
def global_arg(flag):
    m = re.search(r'"--serversTransport\.' + re.escape(flag) + r'=([^"]+)"', traefik_tf)
    return m.group(1) if m else None
spec = em["spec"]
want = {
    "maxIdleConnsPerHost": global_arg("maxIdleConnsPerHost"),
    "forwardingTimeouts.dialTimeout": global_arg("forwardingTimeouts.dialTimeout"),
    "forwardingTimeouts.idleConnTimeout": global_arg("forwardingTimeouts.idleConnTimeout"),
    "forwardingTimeouts.responseHeaderTimeout": "125s",
}
have = {
    "maxIdleConnsPerHost": str(spec.get("maxIdleConnsPerHost")),
    "forwardingTimeouts.dialTimeout": spec.get("forwardingTimeouts", {}).get("dialTimeout"),
    "forwardingTimeouts.idleConnTimeout": spec.get("forwardingTimeouts", {}).get("idleConnTimeout"),
    "forwardingTimeouts.responseHeaderTimeout": spec.get("forwardingTimeouts", {}).get("responseHeaderTimeout"),
}
if None in want.values() or have != want:
    problems.append(f"edge ServersTransport spec {have}, want {want} (the global transport in stacks/traefik, and 125s)")
(d / "edge-transport.yaml").write_text(yaml.safe_dump(em))
(d / "contract-problems.txt").write_text("\n".join(problems))

vdocs = [
    {"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": "vault"}},
    {"apiVersion": "v1", "kind": "ServiceAccount", "metadata": {"name": "vault", "namespace": "vault"}},
    {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRoleBinding", "metadata": {"name": "vault-auth-delegator"},
     "subjects": [sa("vault", "vault")],
     "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": "system:auth-delegator"}},
    {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRole", "metadata": {"name": "vault-namespace-reader"}, "rules": rules(v["ns_reader"])},
]
(d / "vault-sa.yaml").write_text(yaml.safe_dump_all(vdocs))
(d / "vault-ns-reader-binding.yaml").write_text(yaml.safe_dump(
    {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRoleBinding", "metadata": {"name": "vault-namespace-reader"},
     "subjects": [sa("vault", "vault")],
     "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": "vault-namespace-reader"}}))
(d / "reconciler.hcl").write_text(v["reconciler"])
# creds.own-path-only: the policy the copy of the lists renders, with one
# credentials path and one vault path, and the paths it reads.
(d / "reconciler-fixture.hcl").write_text(vfx["reconciler"])
assert sorted(vfx["sources"]) == ["fixture/mail", "fixture/vault-path"], vfx["sources"]
(d / "console-buckets.hcl").write_text(v["console_buckets"])
(d / "project.hcl.tpl").write_text(v["project"])
(d / "selector.json").write_text(v["selector"])

PY

helm template eso external-secrets --repo https://charts.external-secrets.io --version "$ESO_VERSION" --kube-version 1.35.0 \
  --include-crds --set installCRDs=true >"$TMP/eso.yaml" 2>"$TMP/helm.err" || { echo "FAIL: helm template external-secrets"; cat "$TMP/helm.err"; exit 1; }
python3 - "$TMP/eso.yaml" "$TMP/eso-crds.yaml" <<'PY' || exit 1
import sys, yaml
want = {"externalsecrets.external-secrets.io", "secretstores.external-secrets.io", "clustersecretstores.external-secrets.io"}
crds = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d.get("kind") == "CustomResourceDefinition" and d["metadata"]["name"] in want]
assert len(crds) == 3, [c["metadata"]["name"] for c in crds]
open(sys.argv[2], "w").write(yaml.safe_dump_all(crds))
PY
helm template traefik traefik --repo https://traefik.github.io/charts --version "$TRAEFIK_VERSION" --kube-version 1.35.0 \
  --include-crds >"$TMP/traefik.yaml" 2>"$TMP/helm.err" || { echo "FAIL: helm template traefik"; cat "$TMP/helm.err"; exit 1; }
python3 - "$TMP" <<'PY' || exit 1
import json, sys, pathlib, yaml
d = pathlib.Path(sys.argv[1])
want = {"middlewares.traefik.io", "ingressroutes.traefik.io", "serverstransports.traefik.io"}
crds = [c for c in yaml.safe_load_all(open(d / "traefik.yaml")) if c and c.get("kind") == "CustomResourceDefinition" and c["metadata"]["name"] in want]
assert len(crds) == 3, [c["metadata"]["name"] for c in crds]
(d / "traefik-crds.yaml").write_text(yaml.safe_dump_all(crds))
t = json.loads((d / "types.json").read_text())
problems = []
eso = [c for c in yaml.safe_load_all(open(d / "eso-crds.yaml")) if c["metadata"]["name"] == "secretstores.external-secrets.io"][0]
for ver in eso["spec"]["versions"]:
    if not ver.get("served"): continue
    auth = set(ver["schema"]["openAPIV3Schema"]["properties"]["spec"]["properties"]["provider"]["properties"]["vault"]["properties"]["auth"]["properties"])
    extra = auth - set(t["auth_refused"]) - {"kubernetes"}
    if extra: problems.append(f"ESO {ver['name']} Vault auth methods not refused: {sorted(extra)}")
(d / "tripwire.txt").write_text("\n".join(problems))
PY

export KUBECONFIG="$TMP/kubeconfig"
cloud_calico_kind_up "$CLUSTER" "$KIND_IMAGE" "$CALICO_VERSION" "$TMP" || exit 1

ka() { kubectl "$@"; }
kr() { kubectl --as="system:serviceaccount:cloud:cloud-reconciler" "$@"; }
ka apply --server-side -f "$TMP/eso-crds.yaml" -f "$TMP/traefik-crds.yaml" >/dev/null \
  && ka wait --for=condition=Established crd --all --timeout=60s >/dev/null || { echo "FAIL: CRDs"; exit 1; }
# Kyverno, for the live host guard: the cluster's chart version and
# forceFailurePolicyIgnore setting, admission controller only. It installs
# in the background while the checks before the guard's run.
# The chart's legacy-policy hook Job looks for kyverno.io policies before the
# install. A fresh kind cluster has none, and the Job's image pull alone can
# pass its 120 s deadline on a loaded host, which fails the install.
cat >"$TMP/kyverno-values.yaml" <<EOF
upgrade:
  legacyPolicyCheck: {enabled: false}
features:
  forceFailurePolicyIgnore: {enabled: $KYVERNO_FORCE_IGNORE}
  policyReports: {enabled: false}
  admissionReports: {enabled: false}
  aggregateReports: {enabled: false}
  backgroundScan: {enabled: false}
admissionController: {replicas: 1}
backgroundController: {enabled: false}
cleanupController: {enabled: false}
reportsController: {enabled: false}
EOF
helm install kyverno kyverno --repo https://kyverno.github.io/kyverno/ --version "$KYVERNO_VERSION" \
  --namespace kyverno --create-namespace --values "$TMP/kyverno-values.yaml" --wait --timeout 8m \
  >"$TMP/kyverno-install.log" 2>&1 &
KYVERNO_PID=$!
# The priority classes the cluster has (stacks/kyverno resource-governance.tf
# and the GPU class Kyverno's inject-gpu-workload-priority sets).
for pc in tier-0-core:1000000:PreemptLowerPriority tier-4-aux:200000:Never gpu-workload:1200000:PreemptLowerPriority; do
  IFS=: read -r name value policy <<<"$pc"
  printf 'apiVersion: scheduling.k8s.io/v1\nkind: PriorityClass\nmetadata:\n  name: %s\nvalue: %s\npreemptionPolicy: %s\n---\n' "$name" "$value" "$policy"
done | ka apply -f - >/dev/null || { echo "FAIL: priority classes"; exit 1; }
# One of the cluster's GPU runtime classes, so a pod naming it reaches the
# admission policies instead of failing RuntimeClass admission first.
printf 'apiVersion: node.k8s.io/v1\nkind: RuntimeClass\nmetadata:\n  name: nvidia\nhandler: nvidia\n' | ka apply -f - >/dev/null \
  || { echo "FAIL: runtime class"; exit 1; }
ka apply -f "$TMP/rbac.yaml" >/dev/null || { echo "FAIL: RBAC"; exit 1; }
ka apply -f "$TMP/tier.yaml" >"$TMP/tier.out" 2>&1 && ka apply -f "$TMP/floors.yaml" >>"$TMP/tier.out" 2>&1 \
  || { echo "FAIL: calico-apiserver refused tier cloud or a floor"; cat "$TMP/tier.out"; exit 1; }
ka apply -f "$TMP/vap.yaml" -f "$TMP/kyverno-probe.yaml" >"$TMP/vap.out" 2>&1 || { echo "FAIL: admission policies"; cat "$TMP/vap.out"; exit 1; }
# A policy is enforced only once the API server has compiled it.
for _ in $(seq 1 60); do
  ka get validatingadmissionpolicy cloud-reconciler-scope -o jsonpath='{.status.typeChecking}' >/dev/null 2>&1 \
    && ! kr create namespace probe-not-p --dry-run=server >/dev/null 2>&1 && break
  sleep 1
done
sleep 2
warn="$(ka get validatingadmissionpolicy -o jsonpath='{range .items[*]}{.metadata.name}{": "}{.status.typeChecking.expressionWarnings}{"\n"}{end}')"

FAILS=0
ok()  { echo "ok   - $1"; }
bad() { echo "FAIL - $1"; FAILS=$((FAILS + 1)); }
expect_ok()   { local what="$1"; shift; if out="$("$@" 2>&1)"; then ok "$what"; else bad "$what: $out"; fi; }
expect_fail() { local what="$1" pattern="$2"; shift 2
  if out="$("$@" 2>&1)"; then bad "$what: succeeded, expected failure"
  elif grep -qiE "$pattern" <<<"$out"; then ok "$what"; else bad "$what: wrong error: $out"; fi; }
can()    { [ "$(kr auth can-i "$@" 2>/dev/null)" = "yes" ]; }
cannot() { ! can "$@"; }
# Server-side apply: client-side apply would add the last-applied annotation,
# which cloud-managed-ingress refuses like any other unrendered annotation.
apply_as() { local who="$1"; shift; "$who" apply --server-side --force-conflicts --field-manager=cloud-access-test -f - "$@"; }

if grep -q '\[' <<<"$(sed 's/^[^:]*: //' <<<"$warn" | tr -d '\n')"; then bad "policy type-check warnings: $warn"; else ok "policies type-check cleanly against the ESO $ESO_VERSION and Traefik $TRAEFIK_VERSION CRDs"; fi
if [ -s "$TMP/tripwire.txt" ]; then bad "CRD fields the policies do not sort: $(cat "$TMP/tripwire.txt")"; else ok "every ESO Vault auth method is allowed or refused"; fi
if [ -s "$TMP/contract-problems.txt" ]; then bad "Cloud and infra disagree: $(cat "$TMP/contract-problems.txt")"; else ok "Cloud ($CLOUD_REPO) and infra agree on the edge and oauth2-proxy images, strip list, Authentik slug, egress exclusions, denied mail ports and the edge's ServersTransport (its name, 125s, and the global transport's other settings); both floors are well formed; no policy takes a parameter; the taken hosts are written in"; fi
# Strict field validation: a field Traefik's CRD does not know fails here.
expect_ok "the edge's ServersTransport is valid against Traefik $TRAEFIK_VERSION's CRD" \
  ka apply --server-side --field-manager=cloud-access-test --validate=strict -f "$TMP/edge-transport.yaml"
# calico-apiserver fails its readiness check some seconds after a policy it
# cannot serve arrives, so the API is sampled for a minute.
calico_api_steady() { # <what>
  local i
  for i in $(seq 1 12); do
    cloud_calico_api_available || { bad "$1: v3.projectcalico.org went unavailable: $(kubectl get apiservice v3.projectcalico.org -o jsonpath='{.status.conditions}') $(kubectl logs -n calico-system -l k8s-app=calico-apiserver --tail=5 2>&1)"; return; }
    sleep 5
  done
  ok "$1: v3.projectcalico.org stays available for a minute"
}
calico_api_steady "calico-apiserver with tier cloud, both floors and every admission policy applied"

ns_doc() { # name managed tier [pod-security level, default restricted; "-" for none] [extra label line] [no-governance]
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n  labels:\n' "$1"
  [ -n "$2" ] && printf '    cloud.viktorbarzin.me/managed: "%s"\n' "$2"
  [ -n "$3" ] && printf '    tier: "%s"\n' "$3"
  [ "${4:-restricted}" != "-" ] && printf '    pod-security.kubernetes.io/enforce: "%s"\n' "${4:-restricted}"
  [ -z "${6:-}" ] && printf '    resource-governance/custom-quota: "true"\n    resource-governance/custom-limitrange: "true"\n'
  [ -n "${5:-}" ] && printf '    %s\n' "$5"
  true
}
rb_doc() { # namespace clusterrole
  printf 'apiVersion: rbac.authorization.k8s.io/v1\nkind: RoleBinding\nmetadata:\n  name: cloud-reconciler-%s\n  namespace: %s\nsubjects:\n- kind: ServiceAccount\n  name: cloud-reconciler\n  namespace: cloud\nroleRef:\n  apiGroup: rbac.authorization.k8s.io\n  kind: ClusterRole\n  name: %s\n' "$2" "$1" "$2"
}
cm_doc() { printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: probe\n  namespace: %s\ndata:\n  a: b\n' "$1"; }
PROJECT_ROLE="$(cat "$TMP/project_role")"

# --- RBAC --------------------------------------------------------------------
cannot get secrets -n kube-system && ok "reconciler cannot read Secrets in kube-system" || bad "reconciler reads Secrets in kube-system"
cannot list secrets --all-namespaces && ok "reconciler cannot list Secrets cluster-wide" || bad "reconciler lists Secrets cluster-wide"
cannot list pods -n kube-system && ok "reconciler cannot list Pods" || bad "reconciler lists Pods"
cannot create clusterroles && ok "reconciler cannot create ClusterRoles" || bad "reconciler creates ClusterRoles"
can list ingresses.networking.k8s.io --all-namespaces && ok "reconciler lists Ingresses cluster-wide" || bad "reconciler cannot list Ingresses"
can list ingressroutes.traefik.io --all-namespaces && ok "reconciler lists IngressRoutes cluster-wide" || bad "reconciler cannot list IngressRoutes"
cannot create ingresses.networking.k8s.io -n default && ok "reconciler cannot write Ingresses outside its namespaces" || bad "reconciler writes Ingresses anywhere"
# Grants (spec 001-grants, I6, I20): RBAC lets the reconciler write
# ClusterRoleBindings and PersistentVolumes (cloud-reconciler-scope narrows
# them to a Grant's shape) and bind only the grantable ClusterRoles.
can create clusterrolebindings && ok "reconciler may create ClusterRoleBindings (a clusterRead Grant)" || bad "reconciler cannot create ClusterRoleBindings"
can create persistentvolumes && ok "reconciler may create PersistentVolumes (an nfs Grant)" || bad "reconciler cannot create PersistentVolumes"
for role in $(python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1]))))' "$TMP/cluster_roles.json"); do
  can bind "clusterroles/$role" && ok "reconciler may bind grantable ClusterRole $role" || bad "reconciler cannot bind grantable ClusterRole $role"
done
cannot bind clusterroles/cluster-admin && ok "reconciler may not bind cluster-admin" || bad "reconciler may bind cluster-admin"
cannot bind clusterroles/view && ok "reconciler may not bind view" || bad "reconciler may bind view"
cannot create clusterroles && ok "reconciler still cannot create ClusterRoles" || bad "reconciler creates ClusterRoles"
cannot create storageclasses.storage.k8s.io && ok "reconciler cannot create StorageClasses" || bad "reconciler creates StorageClasses"

# --- namespaces --------------------------------------------------------------
expect_ok   "reconciler creates p-demo (the contract's labels)" apply_as kr < <(ns_doc p-demo true 4-aux)
expect_ok   "reconciler creates p-other (the contract's labels)" apply_as kr < <(ns_doc p-other true 4-aux)
expect_fail "reconciler cannot create p-bare without the managed label" "cloud-reconciler may manage only" apply_as kr < <(ns_doc p-bare "" 4-aux)
expect_fail "reconciler cannot create a managed namespace not named p-*" "cloud-reconciler may manage only" apply_as kr < <(ns_doc demo true 4-aux)
expect_fail "reconciler cannot give its namespace another tier" "cloud-reconciler may manage only" apply_as kr < <(ns_doc p-core true 0-core)
expect_fail "reconciler cannot label default as managed" "cloud-reconciler may" kr label namespace default cloud.viktorbarzin.me/managed=true tier=4-aux
expect_ok   "admin creates homelab-app, a namespace Cloud does not own" ka create namespace homelab-app
expect_fail "reconciler cannot delete homelab-app" "cloud-reconciler may manage only" kr delete namespace homelab-app --wait=false
expect_ok   "admin creates p-adopt without the label" apply_as ka < <(ns_doc p-adopt "" 4-aux)
expect_fail "reconciler cannot adopt p-adopt by labelling it" "may not label an existing namespace" kr label namespace p-adopt cloud.viktorbarzin.me/managed=true
expect_fail "reconciler cannot create p-nopsa without a Pod Security label" "must carry" apply_as kr < <(ns_doc p-nopsa true 4-aux -)
# Grants (the cloud repo's spec 001-grants, I8): a Project with a root or
# capability Grant runs under Pod Security baseline, never privileged.
expect_ok   "reconciler creates p-base with Pod Security baseline (a root Grant)" apply_as kr < <(ns_doc p-base true 4-aux baseline)
expect_fail "reconciler cannot create p-priv with Pod Security privileged" "must carry" apply_as kr < <(ns_doc p-priv true 4-aux privileged)
expect_fail "reconciler cannot create p-gov without the resource-governance labels" "must carry" apply_as kr < <(ns_doc p-gov true 4-aux restricted "" no-governance)
expect_fail "reconciler cannot create p-x with chrome-service.viktorbarzin.me/client=true" "may set only these namespace labels" \
  apply_as kr < <(ns_doc p-x true 4-aux restricted 'chrome-service.viktorbarzin.me/client: "true"')
expect_fail "reconciler cannot drop the Pod Security label from p-demo" "must carry" kr label namespace p-demo pod-security.kubernetes.io/enforce-
expect_fail "reconciler cannot lower p-demo to privileged" "must carry" kr label --overwrite namespace p-demo pod-security.kubernetes.io/enforce=privileged
expect_ok   "reconciler raises p-base to restricted (a root Grant revoked)" kr label --overwrite namespace p-base pod-security.kubernetes.io/enforce=restricted
expect_ok   "reconciler lowers p-base to baseline again" kr label --overwrite namespace p-base pod-security.kubernetes.io/enforce=baseline
expect_fail "reconciler cannot drop resource-governance/custom-quota from p-demo" "must carry" kr label namespace p-demo resource-governance/custom-quota-
expect_ok   "admin stamps a label on p-demo (as Kyverno does)" ka label namespace p-demo goldilocks.fairwinds.com/vpa-update-mode=off
expect_ok   "reconciler updates p-demo while keeping that label" kr label --overwrite namespace p-demo pod-security.kubernetes.io/warn=restricted
expect_fail "reconciler cannot change the label someone else set" "may set only these namespace labels" kr label --overwrite namespace p-demo goldilocks.fairwinds.com/vpa-update-mode=auto
expect_fail "Pod Security refuses a hostPath pod in p-demo, even from admin" "violates PodSecurity" \
  ka run hostpath -n p-demo --image=busybox --dry-run=server --overrides='{"spec":{"volumes":[{"name":"root","hostPath":{"path":"/"}}],"containers":[{"name":"hostpath","image":"busybox","volumeMounts":[{"name":"root","mountPath":"/host"}]}]}}'
expect_fail "Pod Security refuses a privileged pod in p-demo" "violates PodSecurity" \
  ka run priv -n p-demo --image=busybox --dry-run=server --overrides='{"spec":{"containers":[{"name":"priv","image":"busybox","securityContext":{"privileged":true}}]}}'

# --- Kyverno copies ------------------------------------------------------------
# The probe policy refuses exactly the namespaces Kyverno would copy tls-secret
# and registry-credentials into (a dry run, so nothing is created).
probe_ns() { ns_doc "$@" | sed 's/^  labels:$/  labels:\n    kyverno-probe: "1"/'; }
for _ in $(seq 1 30); do ! apply_as ka --dry-run=server < <(probe_ns probe-wait "" "") >/dev/null 2>&1 && break; sleep 1; done
expect_fail "Kyverno copies the wildcard key and registry token into an ordinary namespace" "kyverno would copy" \
  apply_as ka --dry-run=server < <(probe_ns homelab-probe "" 4-aux)
expect_ok   "Kyverno copies neither into a new managed p-* namespace" apply_as ka --dry-run=server < <(probe_ns p-probe true 4-aux)

# --- RoleBindings and writes inside namespaces -------------------------------
expect_ok   "reconciler binds the project role in p-demo" apply_as kr < <(rb_doc p-demo "$PROJECT_ROLE")
expect_fail "reconciler cannot bind admin in p-demo" "forbidden" apply_as kr < <(rb_doc p-demo admin)
expect_fail "reconciler cannot bind the project role in default" "cloud-reconciler may write only" apply_as kr < <(rb_doc default "$PROJECT_ROLE")
rb_subject_doc() { # namespace subject-yaml
  printf 'apiVersion: rbac.authorization.k8s.io/v1\nkind: RoleBinding\nmetadata:\n  name: probe-subject\n  namespace: %s\nsubjects:\n- %s\nroleRef:\n  apiGroup: rbac.authorization.k8s.io\n  kind: ClusterRole\n  name: %s\n' "$1" "$2" "$PROJECT_ROLE"
}
expect_fail "reconciler cannot bind the project role to another namespace's service account" "may bind only" \
  apply_as kr < <(rb_subject_doc p-demo '{kind: ServiceAccount, name: default, namespace: p-other}')
expect_fail "reconciler cannot bind the project role to system:authenticated" "may bind only" \
  apply_as kr < <(rb_subject_doc p-demo '{kind: Group, apiGroup: rbac.authorization.k8s.io, name: "system:authenticated"}')
expect_ok   "reconciler writes a ConfigMap in p-demo" apply_as kr < <(cm_doc p-demo)
expect_ok   "reconciler reads Secrets in p-demo" kr get secrets -n p-demo
# A Deploy's migrations (B16): the reconciler starts, reads, lists and
# deletes Jobs and reads its pods' logs in its own namespaces only, and
# changes no Job in place.
expect_ok   "reconciler lists Jobs in p-demo" kr get jobs -n p-demo
for verb in create get list delete; do
  can "$verb" jobs.batch -n p-demo && ok "reconciler may $verb Jobs in p-demo" || bad "reconciler may not $verb Jobs in p-demo"
done
for verb in update patch; do
  cannot "$verb" jobs.batch -n p-demo && ok "reconciler may not $verb Jobs in p-demo" || bad "reconciler may $verb Jobs in p-demo"
done
can get pods/log -n p-demo && ok "reconciler reads pod logs in p-demo" || bad "reconciler cannot read pod logs in p-demo"
cannot create jobs.batch -n default && ok "reconciler cannot create Jobs outside its namespaces" || bad "reconciler creates Jobs anywhere"
cannot get pods/log -n kube-system && ok "reconciler cannot read pod logs in kube-system" || bad "reconciler reads pod logs in kube-system"
cannot create pods -n p-demo && ok "reconciler cannot create pods itself, only Jobs" || bad "reconciler creates pods"
expect_fail "reconciler cannot write in p-other before binding there" "forbidden" apply_as kr < <(cm_doc p-other)
expect_ok   "admin binds the project role in unlabelled p-adopt (a mistake)" apply_as ka < <(rb_doc p-adopt "$PROJECT_ROLE")
expect_fail "admission still stops the reconciler writing in p-adopt" "cloud-reconciler may write only" apply_as kr < <(cm_doc p-adopt)
expect_ok   "admin creates homelab-labelled, labelled managed though not named p-* (a mistake)" apply_as ka < <(ns_doc homelab-labelled true 4-aux)
expect_ok   "admin binds the project role in homelab-labelled (a mistake)" apply_as ka < <(rb_doc homelab-labelled "$PROJECT_ROLE")
expect_fail "admission stops the reconciler writing in a labelled namespace not named p-*" "namespaces named p-\\*" apply_as kr < <(cm_doc homelab-labelled)

# --- CronJobs and Jobs (the cloud repo's B19) -------------------------------------
# A cron Service is a CronJob; a manual run is a Job the reconciler creates.
# The variants below admit Cloud's shapes in p-demo; here, only where.
can create cronjobs.batch -n p-demo && ok "reconciler may create CronJobs in p-demo" || bad "reconciler cannot create CronJobs in p-demo"
cannot create cronjobs.batch -n default && ok "reconciler cannot create CronJobs in default" || bad "reconciler creates CronJobs in default"
expect_fail "admission stops the reconciler creating a CronJob in p-adopt, where only RBAC allows it" "cloud-reconciler may write only" \
  kr create cronjob probe -n p-adopt --image=busybox --schedule='0 3 * * *' --dry-run=server
expect_fail "admission stops the reconciler creating a Job in p-adopt, where only RBAC allows it" "cloud-reconciler may write only" \
  kr create job probe -n p-adopt --image=busybox --dry-run=server

# --- Kyverno's tier-quota --------------------------------------------------------
# Kyverno generates tier-quota without Cloud's managed-by label wherever
# custom-quota is not true; one stands in for it here.
expect_ok   "admin creates tier-quota in p-demo, as Kyverno would" \
  apply_as ka < <(printf 'apiVersion: v1\nkind: ResourceQuota\nmetadata:\n  name: tier-quota\n  namespace: p-demo\nspec:\n  hard:\n    pods: "20"\n')
expect_fail "reconciler cannot raise tier-quota" "may write only ResourceQuota cloud-quota" \
  kr patch resourcequota tier-quota -n p-demo --type=merge -p '{"spec":{"hard":{"pods":"2000"}}}'
expect_fail "reconciler cannot label tier-quota as its own" "may write only ResourceQuota cloud-quota" \
  kr label resourcequota tier-quota -n p-demo app.kubernetes.io/managed-by=cloud
expect_fail "reconciler cannot delete tier-quota" "may write only ResourceQuota cloud-quota" kr delete resourcequota tier-quota -n p-demo

# --- ExternalSecrets ---------------------------------------------------------
es_doc() { # ns kind [data-kind]
  cat <<EOF
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: probe-$(tr '[:upper:]' '[:lower:]' <<<"$2-${3:-none}")
  namespace: $1
spec:
  secretStoreRef:
    name: store
    kind: $2
  target:
    name: probe
  data:
  - secretKey: a
    remoteRef:
      key: cloud/$1/app
      property: a
EOF
  [ -n "${3:-}" ] && printf '    sourceRef:\n      storeRef:\n        name: other\n        kind: %s\n' "$3"
  true
}
expect_ok   "an ExternalSecret on a SecretStore is admitted in p-demo" apply_as kr < <(es_doc p-demo SecretStore)
expect_fail "admin is refused an ExternalSecret on a ClusterSecretStore in p-demo" "must be a SecretStore" apply_as ka < <(es_doc p-demo ClusterSecretStore)
expect_fail "a data[] sourceRef to a ClusterSecretStore is refused in p-demo" "data\\[\\]" apply_as kr < <(es_doc p-demo SecretStore ClusterSecretStore)
expect_ok   "a ClusterSecretStore reference outside managed namespaces is untouched" apply_as ka < <(es_doc default ClusterSecretStore)

# --- SecretStores --------------------------------------------------------------
ss_doc() { # ns name provider-yaml
  printf 'apiVersion: external-secrets.io/v1\nkind: SecretStore\nmetadata:\n  name: %s\n  namespace: %s\nspec:\n  provider: %s\n' "$2" "$1" "$3"
}
vault_ss() { # server role auth-extra
  printf '{vault: {server: "%s", path: secret, version: v2, auth: {kubernetes: {mountPath: kubernetes, role: %s, serviceAccountRef: {name: cloud-secrets}}%s}}}' "$1" "$2" "${3:-}"
}
VS="http://vault-active.vault.svc.cluster.local:8200"
expect_fail "a webhook SecretStore is refused in p-demo" "must use provider vault" \
  apply_as kr < <(ss_doc p-demo hook '{webhook: {url: "http://vault.vault.svc:8200/v1/secret/data/viktor", result: {jsonPath: "$"}}}')
expect_fail "a SecretStore on another Vault server is refused in p-demo" "must use provider vault" apply_as kr < <(ss_doc p-demo other "$(vault_ss http://evil.example.com:8200 cloud-project)")
expect_fail "a SecretStore with a token Secret is refused in p-demo" "only with Kubernetes auth" \
  apply_as kr < <(ss_doc p-demo tok "$(vault_ss "$VS" cloud-project ', tokenSecretRef: {name: t, key: token}')")

# --- Kubernetes Services ----------------------------------------------------------
svc_doc() { # ns name spec-yaml
  printf 'apiVersion: v1\nkind: Service\nmetadata:\n  name: %s\n  namespace: %s\nspec: %s\n' "$2" "$1" "$3"
}
expect_ok   "a ClusterIP Kubernetes Service is admitted in p-demo" apply_as kr < <(svc_doc p-demo web '{ports: [{port: 80}], selector: {app: web}}')
expect_fail "an ExternalName Kubernetes Service is refused in p-demo" "must be type ClusterIP" apply_as kr < <(svc_doc p-demo ext '{type: ExternalName, externalName: vault.vault.svc.cluster.local}')
expect_fail "a LoadBalancer Kubernetes Service is refused in p-demo" "must be type ClusterIP" apply_as kr < <(svc_doc p-demo lb '{type: LoadBalancer, ports: [{port: 80}]}')
expect_fail "externalIPs are refused in p-demo" "externalIPs" apply_as kr < <(svc_doc p-demo eip '{ports: [{port: 80}], externalIPs: [192.168.1.10]}')
expect_ok   "an ExternalName Kubernetes Service outside managed namespaces is untouched" apply_as ka < <(svc_doc default ext '{type: ExternalName, externalName: example.com}')

# --- Grants (the cloud repo's spec 001-grants) --------------------------------------
# What Cloud's modules write for a Grant, each refused in every other shape:
# a lan Grant's LoadBalancer (I6, BD13), a clusterRead Grant's
# ClusterRoleBinding (I6), an nfs Grant's PersistentVolume and claim (I6),
# and a tailnet Grant's Role and RoleBinding (I20).
LAN_IP="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["addresses"][0])' "$TMP/lan.json")"
lan_svc() { # name extra-spec-yaml [annotations-yaml]
  printf 'apiVersion: v1\nkind: Service\nmetadata:\n  name: %s\n  namespace: p-demo\n  annotations: %s\nspec: {type: LoadBalancer, externalTrafficPolicy: Local, allocateLoadBalancerNodePorts: false, ports: [{name: mqtt, port: 1883, targetPort: 1883}], selector: {cloud.viktorbarzin.me/service: media, cloud.viktorbarzin.me/component: app}%s}\n' \
    "$1" "${3:-"{metallb.io/loadBalancerIPs: \"$LAN_IP\"}"}" "$2"
}
LAN_MSG="a LoadBalancer lan-<service> takes addresses of the cloud-lan pool"
expect_ok   "a lan Grant's LoadBalancer lan-media on the cloud-lan pool is admitted in p-demo" apply_as kr --dry-run=server < <(lan_svc lan-media "")
expect_ok   "a lan Grant's LoadBalancer selecting a worker is admitted in p-demo" apply_as kr --dry-run=server < <(lan_svc lan-media "" | sed 's/component: app/component: worker/')
expect_fail "a LoadBalancer not named lan-* is refused in p-demo" "must be type ClusterIP" apply_as kr --dry-run=server < <(lan_svc media "")
expect_fail "a lan LoadBalancer outside the cloud-lan pool is refused" "$LAN_MSG" apply_as kr --dry-run=server < <(lan_svc lan-media "" '{metallb.io/loadBalancerIPs: "10.0.20.200"}')
expect_fail "a lan LoadBalancer with no address annotation is refused" "$LAN_MSG" apply_as kr --dry-run=server < <(lan_svc lan-media "" '{}')
expect_fail "a lan LoadBalancer with node ports is refused" "$LAN_MSG" apply_as kr --dry-run=server < <(lan_svc lan-media "" | sed 's/allocateLoadBalancerNodePorts: false/allocateLoadBalancerNodePorts: true/')
expect_fail "a lan LoadBalancer with externalTrafficPolicy Cluster is refused" "$LAN_MSG" apply_as kr --dry-run=server < <(lan_svc lan-media "" | sed 's/externalTrafficPolicy: Local/externalTrafficPolicy: Cluster/')
expect_fail "a lan LoadBalancer selecting another Service's pods is refused" "$LAN_MSG" apply_as kr --dry-run=server < <(lan_svc lan-media "" | sed 's/service: media/service: other/')
expect_fail "a lan LoadBalancer selecting edge pods is refused" "$LAN_MSG" apply_as kr --dry-run=server < <(lan_svc lan-media "" | sed 's/component: app/component: edge/')
expect_fail "a lan LoadBalancer with a loadBalancerClass is refused" "$LAN_MSG" apply_as kr --dry-run=server < <(lan_svc lan-media ", loadBalancerClass: other.example.com/lb")
expect_fail "a lan LoadBalancer sharing its address is refused" "only MetalLB annotation" \
  apply_as kr --dry-run=server < <(lan_svc lan-media "" "{metallb.io/loadBalancerIPs: \"$LAN_IP\", metallb.io/allow-shared-ip: k}")
expect_fail "a ClusterIP Service with a MetalLB pool annotation is refused" "only MetalLB annotation" \
  apply_as kr --dry-run=server < <(svc_doc p-demo pool '{ports: [{port: 80}], selector: {app: web}}' | sed 's/^metadata:/metadata:\n  annotations: {metallb.io\/address-pool: default}/')

GRANT_ROLE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[0])' "$TMP/cluster_roles.json")"
crb_doc() { # name role subject-namespace subject-name
  printf 'apiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRoleBinding\nmetadata:\n  name: "%s"\nroleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: %s}\nsubjects: [{kind: ServiceAccount, namespace: %s, name: %s}]\n' "$1" "$2" "$3" "$4"
}
CRB_MSG="may write only ClusterRoleBindings cloud:<namespace>:<service>"
expect_fail "a ClusterRoleBinding named for another Service is refused" "$CRB_MSG" apply_as kr --dry-run=server < <(crb_doc cloud:p-demo:other "$GRANT_ROLE" p-demo grant-map)
expect_fail "a ClusterRoleBinding to a service account other than grant-* is refused" "$CRB_MSG" apply_as kr --dry-run=server < <(crb_doc cloud:p-demo:default "$GRANT_ROLE" p-demo default)
expect_fail "a ClusterRoleBinding to a service account outside p-* is refused" "$CRB_MSG" apply_as kr --dry-run=server < <(crb_doc cloud:kube-system:map "$GRANT_ROLE" kube-system grant-map)
expect_fail "a ClusterRoleBinding of the project role is refused" "$CRB_MSG" apply_as kr --dry-run=server < <(crb_doc cloud:p-demo:map "$PROJECT_ROLE" p-demo grant-map)
expect_fail "a ClusterRoleBinding of cluster-admin is refused (RBAC)" "forbidden" apply_as kr --dry-run=server < <(crb_doc cloud:p-demo:map cluster-admin p-demo grant-map)
expect_fail "a ClusterRoleBinding to two service accounts is refused" "$CRB_MSG" \
  apply_as kr --dry-run=server < <(crb_doc cloud:p-demo:map "$GRANT_ROLE" p-demo grant-map | sed 's/subjects: \[/subjects: [{kind: ServiceAccount, namespace: p-other, name: grant-map}, /')
expect_ok   "a clusterRead Grant's ClusterRoleBinding cloud:p-demo:map to grant-map is admitted" apply_as kr < <(crb_doc cloud:p-demo:map "$GRANT_ROLE" p-demo grant-map)
expect_fail "reconciler cannot delete the cloud-reconciler ClusterRoleBinding" "$CRB_MSG" kr delete clusterrolebinding cloud-reconciler --dry-run=server
expect_fail "reconciler cannot rebind the cloud-reconciler ClusterRoleBinding to a Grant's shape" "$CRB_MSG" \
  kr patch clusterrolebinding cloud-reconciler --dry-run=server --type=json -p '[{"op":"replace","path":"/subjects","value":[{"kind":"ServiceAccount","namespace":"p-demo","name":"grant-map"}]}]'
expect_ok   "reconciler deletes its Grant's ClusterRoleBinding" kr delete clusterrolebinding cloud:p-demo:map

NFS_SHARE="$(head -1 "$TMP/nfs-shares.txt")"
# A PersistentVolume as Cloud's modules/app renders it: named
# cloud-<namespace>.<name> (a namespace holds no dot, so no two claims share
# a name), that name as volumeHandle, Cloud's mount options.
pv_doc() { # name claim-namespace claim-name share [extra csi yaml] [reclaim]
  printf 'apiVersion: v1\nkind: PersistentVolume\nmetadata:\n  name: %s\nspec:\n  capacity: {storage: 1Gi}\n  accessModes: [ReadWriteMany]\n  persistentVolumeReclaimPolicy: %s\n  storageClassName: ""\n  volumeMode: Filesystem\n  mountOptions: [nfsvers=4.1, soft, timeo=30, retrans=3, actimeo=5]\n  claimRef: {namespace: %s, name: %s}\n  csi: {driver: nfs.csi.k8s.io, volumeHandle: "%s", volumeAttributes: {server: "192.168.1.127", share: "%s"}%s}\n' \
    "$1" "${6:-Retain}" "$2" "$3" "$1" "$4" "${5:-}"
}
PV_MSG="may write only PersistentVolumes cloud-<namespace>.<name>"
PV_OK="cloud-p-demo.photos"
expect_ok   "an nfs Grant's PersistentVolume cloud-p-demo.photos on $NFS_SHARE is admitted" apply_as kr --dry-run=server < <(pv_doc $PV_OK p-demo nfs-photos "$NFS_SHARE")
expect_ok   "a read-only PersistentVolume (readOnly, ReadOnlyMany, option ro) of a read-write share is admitted" \
  apply_as kr --dry-run=server < <(pv_doc $PV_OK p-demo nfs-photos "$NFS_SHARE" ", readOnly: true" | sed 's/accessModes: \[ReadWriteMany\]/accessModes: [ReadOnlyMany]/; s/actimeo=5\]/actimeo=5, ro]/')
expect_fail "a PersistentVolume of a share the lists do not grant is refused" "$PV_MSG" apply_as kr --dry-run=server < <(pv_doc $PV_OK p-demo nfs-photos /srv/nfs/immich)
expect_fail "a PersistentVolume of the NFS root is refused" "$PV_MSG" apply_as kr --dry-run=server < <(pv_doc $PV_OK p-demo nfs-photos /srv/nfs)
expect_fail "a PersistentVolume with a mount Secret is refused" "$PV_MSG" apply_as kr --dry-run=server < <(pv_doc $PV_OK p-demo nfs-photos "$NFS_SHARE" ", nodePublishSecretRef: {name: s, namespace: kube-system}")
expect_fail "a PersistentVolume with another mount option attribute is refused" "$PV_MSG" \
  apply_as kr --dry-run=server < <(pv_doc $PV_OK p-demo nfs-photos "$NFS_SHARE" | sed 's/volumeAttributes: {/volumeAttributes: {subDir: x, /')
# mount(8) reads options after the server and share: these would mount a
# share of another NFS server, or over another protocol, into the pod.
for opt in addr=10.0.20.50 port=2050 proto=udp vers=3 mountaddr=10.0.20.50; do
  expect_fail "a PersistentVolume with mount option $opt is refused" "$PV_MSG" \
    apply_as kr --dry-run=server < <(pv_doc $PV_OK p-demo nfs-photos "$NFS_SHARE" | sed "s/actimeo=5\]/actimeo=5, $opt]/")
done
expect_fail "a PersistentVolume whose volumeHandle is not its name is refused" "$PV_MSG" \
  apply_as kr --dry-run=server < <(pv_doc $PV_OK p-demo nfs-photos "$NFS_SHARE" | sed 's/volumeHandle: "[^"]*"/volumeHandle: "192.168.1.127#\/srv\/nfs"/')
expect_fail "a PersistentVolume with an fsType is refused" "$PV_MSG" apply_as kr --dry-run=server < <(pv_doc $PV_OK p-demo nfs-photos "$NFS_SHARE" ", fsType: ext4")
expect_fail "a PersistentVolume with access mode ReadWriteOnce is refused" "$PV_MSG" \
  apply_as kr --dry-run=server < <(pv_doc $PV_OK p-demo nfs-photos "$NFS_SHARE" | sed 's/accessModes: \[ReadWriteMany\]/accessModes: [ReadWriteOnce]/')
expect_fail "a read-only PersistentVolume with access mode ReadWriteMany is refused" "$PV_MSG" \
  apply_as kr --dry-run=server < <(pv_doc $PV_OK p-demo nfs-photos "$NFS_SHARE" ", readOnly: true")
expect_fail "a PersistentVolume of volume mode Block is refused" "$PV_MSG" \
  apply_as kr --dry-run=server < <(pv_doc $PV_OK p-demo nfs-photos "$NFS_SHARE" | sed 's/volumeMode: Filesystem/volumeMode: Block/')
expect_fail "a PersistentVolume that is deleted on release is refused" "$PV_MSG" apply_as kr --dry-run=server < <(pv_doc $PV_OK p-demo nfs-photos "$NFS_SHARE" "" Delete)
expect_fail "a PersistentVolume named for another namespace is refused" "$PV_MSG" apply_as kr --dry-run=server < <(pv_doc cloud-p-other.photos p-demo nfs-photos "$NFS_SHARE")
expect_fail "a PersistentVolume for a claim outside p-* is refused" "$PV_MSG" apply_as kr --dry-run=server < <(pv_doc cloud-default.photos default nfs-photos "$NFS_SHARE")
expect_fail "a PersistentVolume for a claim not named nfs-* is refused" "$PV_MSG" apply_as kr --dry-run=server < <(pv_doc $PV_OK p-demo photos "$NFS_SHARE")
# Project a's share b-c and Project a-b's share c: with a dash both would be
# cloud-p-a-b-c, and the second Project's volume would take the first's.
expect_fail "a PersistentVolume named with a dash after the namespace (cloud-p-demo-photos) is refused" "$PV_MSG" \
  apply_as kr --dry-run=server < <(pv_doc cloud-p-demo-photos p-demo nfs-photos "$NFS_SHARE")
expect_ok   "Project a's share b-c is cloud-p-a.b-c" apply_as kr --dry-run=server < <(pv_doc cloud-p-a.b-c p-a nfs-b-c "$NFS_SHARE")
expect_ok   "Project a-b's share c is cloud-p-a-b.c" apply_as kr --dry-run=server < <(pv_doc cloud-p-a-b.c p-a-b nfs-c "$NFS_SHARE")
expect_fail "Project a-b's share c cannot take cloud-p-a.b-c" "$PV_MSG" apply_as kr --dry-run=server < <(pv_doc cloud-p-a.b-c p-a-b nfs-c "$NFS_SHARE")
expect_fail "Project a's share b-c cannot take cloud-p-a-b.c" "$PV_MSG" apply_as kr --dry-run=server < <(pv_doc cloud-p-a-b.c p-a nfs-b-c "$NFS_SHARE")
# An UPDATE keeps the claim: it never moves a volume to another namespace.
expect_ok   "reconciler creates an nfs Grant's PersistentVolume cloud-p-demo.photos" apply_as kr < <(pv_doc $PV_OK p-demo nfs-photos "$NFS_SHARE")
expect_fail "reconciler cannot move cloud-p-demo.photos's claimRef to another namespace" "$PV_MSG" \
  kr patch pv $PV_OK --dry-run=server --type=merge -p '{"spec":{"claimRef":{"namespace":"p-other"}}}'
expect_fail "reconciler cannot add mount option addr= to cloud-p-demo.photos" "$PV_MSG" \
  kr patch pv $PV_OK --dry-run=server --type=merge -p '{"spec":{"mountOptions":["nfsvers=4.1","addr=10.0.20.50"]}}'
expect_ok   "reconciler updates cloud-p-demo.photos with the same claim" \
  kr patch pv $PV_OK --dry-run=server --type=merge -p '{"spec":{"capacity":{"storage":"2Gi"}}}'
expect_ok   "reconciler deletes its Grant's PersistentVolume" kr delete pv $PV_OK
expect_fail "a hostPath PersistentVolume is refused" "$PV_MSG" \
  apply_as kr --dry-run=server < <(printf 'apiVersion: v1\nkind: PersistentVolume\nmetadata: {name: cloud-p-demo-root}\nspec: {capacity: {storage: 1Gi}, accessModes: [ReadWriteOnce], persistentVolumeReclaimPolicy: Retain, claimRef: {namespace: p-demo, name: nfs-root}, hostPath: {path: /}}\n')
expect_ok   "admin creates homelab-pv, a PersistentVolume Cloud does not own" \
  ka create -f - < <(printf 'apiVersion: v1\nkind: PersistentVolume\nmetadata: {name: homelab-pv}\nspec: {capacity: {storage: 1Gi}, accessModes: [ReadWriteOnce], persistentVolumeReclaimPolicy: Retain, hostPath: {path: /tmp/homelab-pv}}\n')
expect_fail "reconciler cannot delete homelab-pv" "$PV_MSG" kr delete pv homelab-pv --dry-run=server
# A DELETE needs only Cloud's ownership: the name and the subject or claim,
# not the lists as they are now. An Operator who takes a ClusterRole or a
# share off the lists stops the reach only if the reconciler's destroy can
# still delete the binding or volume it made.
expect_ok   "admin creates cloud:p-demo:gone, a Grant's binding of ClusterRole view, which the lists do not hold" \
  ka create -f - < <(crb_doc cloud:p-demo:gone view p-demo grant-gone)
expect_ok   "reconciler deletes cloud:p-demo:gone after its ClusterRole left the lists" kr delete clusterrolebinding cloud:p-demo:gone
expect_ok   "admin creates cloud:kube-system:gone, a binding to a service account outside p-*" \
  ka create -f - < <(crb_doc cloud:kube-system:gone view kube-system grant-gone)
expect_fail "reconciler cannot delete cloud:kube-system:gone" "$CRB_MSG" kr delete clusterrolebinding cloud:kube-system:gone --dry-run=server
ka delete clusterrolebinding cloud:kube-system:gone >/dev/null
expect_ok   "admin creates cloud-p-demo.gone, a Grant's volume of a share the lists do not hold" \
  ka create -f - < <(pv_doc cloud-p-demo.gone p-demo nfs-gone /srv/nfs/gone)
expect_ok   "reconciler deletes cloud-p-demo.gone after its share left the lists" kr delete pv cloud-p-demo.gone
expect_ok   "admin creates cloud-default.gone, a volume for a claim outside p-*" \
  ka create -f - < <(pv_doc cloud-default.gone default nfs-gone "$NFS_SHARE")
expect_fail "reconciler cannot delete cloud-default.gone" "$PV_MSG" kr delete pv cloud-default.gone --dry-run=server
ka delete pv cloud-default.gone --wait=false >/dev/null
# A read-only share (the copy of the lists holds one): csi-driver-nfs has no
# controller publish, so the kubelet mounts it read-write unless the mount
# options say ro, whatever csi.readOnly says.
NFS_RO_SHARE="$(cat "$TMP/nfs-ro-share.txt")"
pv_ro_doc() { # name claim-name [sed]
  pv_doc "$1" p-demo "$2" "$NFS_RO_SHARE" ", readOnly: true" | sed 's/accessModes: \[ReadWriteMany\]/accessModes: [ReadOnlyMany]/; s/actimeo=5\]/actimeo=5, ro]/' | sed "${3:-}"
}
expect_fail "with the real lists, a volume of $NFS_RO_SHARE is refused" "$PV_MSG" apply_as kr --dry-run=server < <(pv_ro_doc cloud-p-demo.ro nfs-ro)
scope_admits_ro() { local i; for i in $(seq 1 30); do apply_as kr --dry-run=server < <(pv_ro_doc cloud-p-demo.ro nfs-ro) >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
if ka apply -f "$TMP/vap-scope-ro.yaml" >/dev/null && scope_admits_ro; then
  ok "with a read-only share in the lists, its volume (readOnly, ReadOnlyMany, option ro) is admitted"
  expect_fail "a read-only share's volume without mount option ro is refused, even with readOnly and ReadOnlyMany" "$PV_MSG" \
    apply_as kr --dry-run=server < <(pv_ro_doc cloud-p-demo.ro nfs-ro 's/, ro\]/]/')
  expect_fail "a read-only share's volume without readOnly is refused" "$PV_MSG" \
    apply_as kr --dry-run=server < <(pv_doc cloud-p-demo.ro p-demo nfs-ro "$NFS_RO_SHARE")
  expect_ok   "reconciler creates cloud-p-demo.ro of the read-only share" apply_as kr < <(pv_ro_doc cloud-p-demo.ro nfs-ro)
else
  bad "with a read-only share in the lists, its volume is still refused: $(apply_as kr --dry-run=server < <(pv_ro_doc cloud-p-demo.ro nfs-ro) 2>&1)"
fi
ka apply -f "$TMP/vap-scope.yaml" >/dev/null || bad "could not put the real cloud-reconciler-scope back"
for _ in $(seq 1 30); do apply_as kr --dry-run=server < <(pv_ro_doc cloud-p-demo.ro nfs-ro) >/dev/null 2>&1 || break; sleep 1; done
expect_fail "with the real lists back, a volume of $NFS_RO_SHARE is refused again" "$PV_MSG" apply_as kr --dry-run=server < <(pv_ro_doc cloud-p-demo.ro nfs-ro)
expect_ok   "reconciler deletes cloud-p-demo.ro after its share left the lists" kr delete pv cloud-p-demo.ro
can create persistentvolumeclaims -n p-demo && ok "reconciler may create PersistentVolumeClaims in p-demo" || bad "reconciler cannot create PersistentVolumeClaims in p-demo"
cannot create persistentvolumeclaims -n default && ok "reconciler cannot create PersistentVolumeClaims in default" || bad "reconciler creates PersistentVolumeClaims in default"
pvc_doc() { # name storage-class volume-name
  printf 'apiVersion: v1\nkind: PersistentVolumeClaim\nmetadata:\n  name: %s\n  namespace: p-demo\nspec: {accessModes: [ReadWriteMany], resources: {requests: {storage: 1Gi}}, storageClassName: "%s", volumeName: "%s"}\n' "$1" "$2" "$3"
}
PVC_MSG="a PersistentVolumeClaim is nfs-<name>"
expect_ok   "an nfs Grant's claim nfs-photos on cloud-p-demo.photos is admitted" apply_as kr --dry-run=server < <(pvc_doc nfs-photos "" cloud-p-demo.photos)
expect_fail "a claim of the dash-named volume cloud-p-demo-photos is refused" "$PVC_MSG" apply_as kr --dry-run=server < <(pvc_doc nfs-photos "" cloud-p-demo-photos)
expect_fail "a claim not named nfs-* is refused" "$PVC_MSG" apply_as kr --dry-run=server < <(pvc_doc photos "" cloud-p-demo.photos)
expect_fail "a claim with a storage class is refused (no dynamic volume)" "$PVC_MSG" apply_as kr --dry-run=server < <(pvc_doc nfs-photos nfs-truenas cloud-p-demo.photos)
expect_fail "a claim of another volume is refused" "$PVC_MSG" apply_as kr --dry-run=server < <(pvc_doc nfs-photos "" homelab-pv)
expect_fail "a claim with a data source is refused" "$PVC_MSG" \
  apply_as kr --dry-run=server < <(pvc_doc nfs-photos "" cloud-p-demo.photos | sed 's/volumeName:/dataSource: {kind: PersistentVolumeClaim, name: other}, volumeName:/')

role_doc() { # name resource-name verbs
  printf 'apiVersion: rbac.authorization.k8s.io/v1\nkind: Role\nmetadata:\n  name: %s\n  namespace: p-demo\nrules: [{apiGroups: [""], resources: [secrets], resourceNames: [%s], verbs: %s}]\n' "$1" "$2" "$3"
}
ROLE_MSG="may write only Roles tailnet-<service>"
can create roles.rbac.authorization.k8s.io -n p-demo && ok "reconciler may create Roles in p-demo" || bad "reconciler cannot create Roles in p-demo"
cannot create roles.rbac.authorization.k8s.io -n default && ok "reconciler cannot create Roles in default" || bad "reconciler creates Roles in default"
expect_ok   "a tailnet Grant's Role tailnet-fleet on its own Secret is admitted" apply_as kr --dry-run=server < <(role_doc tailnet-fleet tailnet-fleet '[get, update, patch]')
expect_fail "a Role on another Secret is refused" "$ROLE_MSG" apply_as kr --dry-run=server < <(role_doc tailnet-fleet env-fleet '[get, update, patch]')
expect_fail "a Role on every Secret is refused" "$ROLE_MSG" \
  apply_as kr --dry-run=server < <(role_doc tailnet-fleet tailnet-fleet '[get]' | sed 's/, resourceNames: \[tailnet-fleet\]//')
expect_fail "a Role that may delete or list is refused" "$ROLE_MSG" apply_as kr --dry-run=server < <(role_doc tailnet-fleet tailnet-fleet '[get, list, delete]')
expect_fail "a Role not named tailnet-* is refused" "$ROLE_MSG" apply_as kr --dry-run=server < <(role_doc fleet fleet '[get]')
expect_ok   "reconciler creates Role tailnet-fleet in p-demo" apply_as kr < <(role_doc tailnet-fleet tailnet-fleet '[get, update, patch]')
trb_doc() { # name role subject-namespace subject-name
  printf 'apiVersion: rbac.authorization.k8s.io/v1\nkind: RoleBinding\nmetadata:\n  name: %s\n  namespace: p-demo\nroleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: %s}\nsubjects: [{kind: ServiceAccount, namespace: %s, name: %s}]\n' "$1" "$2" "$3" "$4"
}
expect_ok   "a tailnet Grant's RoleBinding of tailnet-fleet to grant-fleet is admitted" apply_as kr --dry-run=server < <(trb_doc tailnet-fleet tailnet-fleet p-demo grant-fleet)
expect_fail "the tailnet Role bound to another Service's account is refused" "may bind only" apply_as kr --dry-run=server < <(trb_doc tailnet-fleet tailnet-fleet p-demo grant-other)
expect_fail "the tailnet Role bound to the default account is refused" "may bind only" apply_as kr --dry-run=server < <(trb_doc tailnet-fleet tailnet-fleet p-demo default)
expect_fail "the tailnet Role bound to another namespace's account is refused" "may bind only" apply_as kr --dry-run=server < <(trb_doc tailnet-fleet tailnet-fleet p-other grant-fleet)
expect_fail "a RoleBinding not named for its Role is refused" "may bind only" apply_as kr --dry-run=server < <(trb_doc tailnet-other tailnet-fleet p-demo grant-other)

# --- Ingress hosts ------------------------------------------------------------------
ing_doc() { # ns name host [tls-host]
  printf 'apiVersion: networking.k8s.io/v1\nkind: Ingress\nmetadata:\n  name: %s\n  namespace: %s\n  annotations:\n    traefik.ingress.kubernetes.io/router.entrypoints: websecure\nspec:\n  ingressClassName: traefik\n  rules: [{host: "%s", http: {paths: [{path: /, pathType: Prefix, backend: {service: {name: edge-x, port: {name: edge}}}}]}}]\n' "$2" "$1" "$3"
  [ -n "${4:-}" ] && printf '  tls: [{hosts: ["%s"]}]\n' "$4"
  true
}
expect_ok   "an Ingress for demo.viktorbarzin.me is admitted in p-demo" apply_as kr --dry-run=server < <(ing_doc p-demo ok demo.viktorbarzin.me demo.viktorbarzin.me)
expect_fail "a wildcard Ingress host is refused in p-demo" "one label, no wildcard" apply_as kr --dry-run=server < <(ing_doc p-demo wild '*.viktorbarzin.me')
expect_fail "a two-level Ingress host is refused in p-demo" "one label, no wildcard" apply_as kr --dry-run=server < <(ing_doc p-demo deep a.b.viktorbarzin.me)
expect_fail "an Ingress host on another domain is refused in p-demo" "one label, no wildcard" apply_as kr --dry-run=server < <(ing_doc p-demo other demo.example.com)
expect_fail "a wildcard TLS host is refused in p-demo" "TLS host" apply_as kr --dry-run=server < <(ing_doc p-demo wildtls demo.viktorbarzin.me '*.viktorbarzin.me')
expect_fail "the reserved name cloud is refused in p-demo, even from admin" "reserved name" apply_as ka --dry-run=server < <(ing_doc p-demo cloud cloud.viktorbarzin.me)
expect_fail "auth-prefixed names are refused in p-demo" "reserved name" apply_as kr --dry-run=server < <(ing_doc p-demo authx authx.viktorbarzin.me)
expect_fail "a host-less Ingress rule is refused in p-demo" "needs a host" \
  apply_as kr --dry-run=server < <(ing_doc p-demo nohost x.viktorbarzin.me | sed 's/{host: "x.viktorbarzin.me", /{/')
expect_fail "an Ingress defaultBackend is refused in p-demo" "defaultBackend" \
  apply_as kr --dry-run=server < <(ing_doc p-demo defb demo.viktorbarzin.me; printf '  defaultBackend: {service: {name: edge-x, port: {name: edge}}}\n')
expect_ok   "a wildcard Ingress outside managed namespaces is untouched" apply_as ka --dry-run=server < <(ing_doc default wild '*.viktorbarzin.me')
expect_fail "a homelab host (Ingress) is refused in p-demo, even from admin" "already routes" apply_as ka --dry-run=server < <(ing_doc p-demo nc nextcloud.viktorbarzin.me)
expect_fail "a homelab host (IngressRoute) is refused as a TLS host in p-demo" "already routes" apply_as kr --dry-run=server < <(ing_doc p-demo t3 demo.viktorbarzin.me t3.viktorbarzin.me)
expect_fail "the 600th taken host is refused in p-demo" "already routes" apply_as kr --dry-run=server < <(ing_doc p-demo h599 homelab-host-599.viktorbarzin.me)
# The policy as it would be applied if the hosts were never written in: the
# API server compiles it and refuses it, so the apply fails and the policy in
# place stays.
expect_fail "the API server refuses cloud-managed-ingress with the taken-hosts marker left in" "compilation failed" ka apply -f "$TMP/vap-ingress-unfilled.yaml"
expect_fail "after that refusal a homelab host is still refused in p-demo" "already routes" apply_as kr --dry-run=server < <(ing_doc p-demo nc nextcloud.viktorbarzin.me)
# Custom zones (the cloud repo's spec 001-grants, D35): the policy as the
# copy of the lists with zone example.org renders it admits the apex and one
# label under it; the real lists name no zone, so the real policy refuses it.
expect_fail "with no custom zone in the lists, app.example.org is refused" "one label, no wildcard" apply_as kr --dry-run=server < <(ing_doc p-demo zone app.example.org)
ingress_policy_admits() { # <host>: wait for a just-applied policy to take effect
  local i; for i in $(seq 1 30); do apply_as kr --dry-run=server < <(ing_doc p-demo zone "$1") >/dev/null 2>&1 && return 0; sleep 1; done; return 1
}
if ka apply -f "$TMP/vap-ingress-zone.yaml" >/dev/null && ingress_policy_admits app.example.org; then
  ok "with zone example.org in the lists, app.example.org is admitted in p-demo"
  expect_ok   "with zone example.org, its apex is admitted" apply_as kr --dry-run=server < <(ing_doc p-demo zone example.org example.org)
  expect_fail "with zone example.org, a.b.example.org is refused" "one label, no wildcard" apply_as kr --dry-run=server < <(ing_doc p-demo zone a.b.example.org)
  expect_fail "with zone example.org, *.example.org is refused" "one label, no wildcard" apply_as kr --dry-run=server < <(ing_doc p-demo zone '*.example.org')
  expect_fail "with zone example.org, evilexample.org is refused" "one label, no wildcard" apply_as kr --dry-run=server < <(ing_doc p-demo zone evilexample.org)
  expect_fail "with zone example.org, example.org.evil.com is refused" "one label, no wildcard" apply_as kr --dry-run=server < <(ing_doc p-demo zone example.org.evil.com)
  expect_fail "with zone example.org, a homelab host is still refused" "already routes" apply_as kr --dry-run=server < <(ing_doc p-demo nc nextcloud.viktorbarzin.me)
else
  bad "with zone example.org in the lists, app.example.org is still refused in p-demo: $(apply_as kr --dry-run=server < <(ing_doc p-demo zone app.example.org) 2>&1)"
fi
ka apply -f "$TMP/vap-ingress.yaml" >/dev/null || bad "could not put the real cloud-managed-ingress back"
for _ in $(seq 1 30); do apply_as kr --dry-run=server < <(ing_doc p-demo zone app.example.org) >/dev/null 2>&1 || break; sleep 1; done
expect_fail "with the real lists back, app.example.org is refused again" "one label, no wildcard" apply_as kr --dry-run=server < <(ing_doc p-demo zone app.example.org)

# --- Live host guard (Kyverno) ------------------------------------------------------
# Homelab hosts added after the last cloud apply, so not in the static map:
# an Ingress (rule and TLS host) and IngressRoutes (one host, and two in one
# Host() clause) in homelab-app, which is not managed.
if wait "$KYVERNO_PID"; then ok "Kyverno $KYVERNO_VERSION installs (forceFailurePolicyIgnore=$KYVERNO_FORCE_IGNORE, as stacks/kyverno)"
else bad "Kyverno $KYVERNO_VERSION did not install: $(tail -20 "$TMP/kyverno-install.log")"; fi
KSA="system:serviceaccount:kyverno:kyverno-admission-controller"
[ "$(ka auth can-i list ingressroutes.traefik.io -A --as="$KSA" 2>/dev/null)" = "no" ] \
  && ok "without the guard's ClusterRole Kyverno cannot list IngressRoutes" || bad "Kyverno lists IngressRoutes without the guard's ClusterRole"
ka apply -f "$TMP/kyverno-guard-role.yaml" >/dev/null || bad "the guard's ClusterRole was refused"
for _ in $(seq 1 30); do [ "$(ka auth can-i list ingressroutes.traefik.io -A --as="$KSA" 2>/dev/null)" = "yes" ] && break; sleep 1; done
for r in ingressroutes.traefik.io ingresses.networking.k8s.io namespaces; do
  [ "$(ka auth can-i list "$r" -A --as="$KSA" 2>/dev/null)" = "yes" ] && ok "Kyverno's admission controller lists $r cluster-wide" || bad "Kyverno's admission controller cannot list $r cluster-wide"
done
ka apply -f - >/dev/null <<'EOF' || bad "could not create the late homelab routes"
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: late, namespace: homelab-app}
spec:
  rules: [{host: late-ingress.viktorbarzin.me, http: {paths: [{path: /, pathType: Prefix, backend: {service: {name: web, port: {number: 80}}}}]}}]
  tls: [{hosts: [late-tls.viktorbarzin.me]}]
---
apiVersion: traefik.io/v1alpha1
kind: IngressRoute
metadata: {name: late, namespace: homelab-app}
spec:
  entryPoints: [websecure]
  routes:
  - {kind: Rule, match: "Host(`late-route.viktorbarzin.me`) && PathPrefix(`/api`)", services: [{name: web, port: 80}]}
  - {kind: Rule, match: "Host(`late-a.viktorbarzin.me`, `Late-B.viktorbarzin.me`)", services: [{name: web, port: 80}]}
EOF
GUARD="$(cat "$TMP/kyverno-guard-name")"
ka apply -f "$TMP/kyverno-guard.yaml" >/dev/null || bad "Kyverno refused ValidatingPolicy $GUARD"
# Ready, then registered in Kyverno's webhook: wait for the first refusal.
for _ in $(seq 1 120); do
  ! apply_as kr --dry-run=server < <(ing_doc p-demo g0 late-ingress.viktorbarzin.me) >/dev/null 2>&1 && break
  sleep 1
done
[ "$(ka get validatingpolicies.policies.kyverno.io "$GUARD" -o jsonpath='{.status.conditionStatus.ready}' 2>/dev/null)" = "true" ] \
  && ok "ValidatingPolicy $GUARD is Ready" || bad "ValidatingPolicy $GUARD is not Ready: $(ka get validatingpolicies.policies.kyverno.io "$GUARD" -o jsonpath='{.status}' 2>&1)"
expect_fail "the guard refuses a host a homelab Ingress took after the last apply" "homelab routes now: late-ingress.viktorbarzin.me" \
  apply_as kr --dry-run=server < <(ing_doc p-demo g1 late-ingress.viktorbarzin.me)
expect_fail "the guard refuses a homelab Ingress's TLS host" "homelab routes now: late-tls.viktorbarzin.me" \
  apply_as kr --dry-run=server < <(ing_doc p-demo g2 late-tls.viktorbarzin.me)
expect_fail "the guard refuses a host in an IngressRoute's Host() match" "homelab routes now: late-route.viktorbarzin.me" \
  apply_as kr --dry-run=server < <(ing_doc p-demo g3 late-route.viktorbarzin.me)
expect_fail "the guard refuses the second host of a Host() clause, compared without case" "homelab routes now: late-b.viktorbarzin.me" \
  apply_as kr --dry-run=server < <(ing_doc p-demo g4 late-b.viktorbarzin.me)
expect_fail "the guard refuses a homelab host as the TLS host of a Project Ingress" "homelab routes now: late-a.viktorbarzin.me" \
  apply_as kr --dry-run=server < <(ing_doc p-demo g5 fresh-app.viktorbarzin.me late-a.viktorbarzin.me)
expect_fail "the guard refuses admin too" "homelab routes now" apply_as ka --dry-run=server < <(ing_doc p-demo g6 late-ingress.viktorbarzin.me)
expect_ok   "the guard admits a fresh host in p-demo" apply_as kr < <(ing_doc p-demo fresh fresh-app.viktorbarzin.me fresh-app.viktorbarzin.me)
expect_ok   "the guard admits an update of that Ingress (its own host does not clash)" \
  apply_as kr < <(ing_doc p-demo fresh fresh-app.viktorbarzin.me fresh-app.viktorbarzin.me | sed 's|path: /,|path: /v2,|')
expect_ok   "the guard leaves homelab namespaces alone (a second homelab Ingress on a homelab host)" \
  apply_as ka --dry-run=server < <(ing_doc homelab-app late2 late-ingress.viktorbarzin.me)
kr delete ingress fresh -n p-demo >/dev/null 2>&1
# Kyverno's webhook for the guard: Fail as the policy says, unless the chart
# forces every policy to Ignore (stacks/kyverno forceFailurePolicyIgnore).
fp="$(ka get validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg -o json \
  | python3 -c 'import json,sys; g=sys.argv[1]; print(" ".join(sorted({w["failurePolicy"] for w in json.load(sys.stdin)["webhooks"] if g in w["clientConfig"]["service"].get("path", "")})))' "$GUARD")"
want="$([ "$KYVERNO_FORCE_IGNORE" = "true" ] && echo Ignore || echo Fail)"
[ "$fp" = "$want" ] && ok "Kyverno registers the guard with failurePolicy $fp (forceFailurePolicyIgnore=$KYVERNO_FORCE_IGNORE)" \
  || bad "Kyverno registers the guard with failurePolicy '$fp', expected $want (forceFailurePolicyIgnore=$KYVERNO_FORCE_IGNORE)"

# The pass-through edge's guard (the cloud repo's spec 002-app-sign-in,
# Kyverno ValidatingPolicy cloud-edge-sign-in): it lists Deployments in
# Project namespaces through the chart's own `view` binding, and judges real
# writes only, so dump.sh's sign_in_probe.py checks it while each Project
# below exists.
SIGN_IN_GUARD="$(cat "$TMP/kyverno-sign-in-name")"
[ "$(ka auth can-i list deployments.apps -n p-demo --as="$KSA" 2>/dev/null)" = "yes" ] \
  && ok "Kyverno's admission controller lists Deployments in a Project namespace (no extra ClusterRole)" || bad "Kyverno's admission controller cannot list Deployments in p-demo"
ka apply -f "$TMP/kyverno-sign-in.yaml" >/dev/null || bad "Kyverno refused ValidatingPolicy $SIGN_IN_GUARD"
for _ in $(seq 1 120); do
  [ "$(ka get validatingpolicies.policies.kyverno.io "$SIGN_IN_GUARD" -o jsonpath='{.status.conditionStatus.ready}' 2>/dev/null)" = "true" ] \
    && ka get validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg -o json 2>/dev/null | grep -q "$SIGN_IN_GUARD" && break
  sleep 1
done
[ "$(ka get validatingpolicies.policies.kyverno.io "$SIGN_IN_GUARD" -o jsonpath='{.status.conditionStatus.ready}' 2>/dev/null)" = "true" ] \
  && ok "ValidatingPolicy $SIGN_IN_GUARD is Ready" || bad "ValidatingPolicy $SIGN_IN_GUARD is not Ready: $(ka get validatingpolicies.policies.kyverno.io "$SIGN_IN_GUARD" -o jsonpath='{.status}' 2>&1)"
fp="$(ka get validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg -o json \
  | python3 -c 'import json,sys; g=sys.argv[1]; print(" ".join(sorted({w["failurePolicy"] for w in json.load(sys.stdin)["webhooks"] if g in w["clientConfig"]["service"].get("path", "")})))' "$SIGN_IN_GUARD")"
[ "$fp" = "$want" ] && ok "Kyverno registers $SIGN_IN_GUARD with failurePolicy $fp (forceFailurePolicyIgnore=$KYVERNO_FORCE_IGNORE)" \
  || bad "Kyverno registers $SIGN_IN_GUARD with failurePolicy '$fp', expected $want"
# What sign_in_probe.py saw while a Project existed: each write admitted or
# refused as expected, refusals naming the guard's rule. Sets PROBE_ROWS.
sign_in_probe_check() { # <dump dir> <what>
  local expect got what out
  PROBE_ROWS=0
  [ -f "$1/sign-in-probe.tsv" ] || { bad "$2: no sign-in probe ran: $(cat "$1/sign-in-probe.log" 2>/dev/null)"; return; }
  while IFS=$'\t' read -r -u 4 expect got what out; do
    PROBE_ROWS=$((PROBE_ROWS + 1))
    if [ "$expect" != "$got" ]; then bad "$2: $what: expected $expect, got $got: $out"
    elif [ "$got" = "refused" ] && ! grep -qiE "needs Deployment app-<app> here with the same label" <<<"$out"; then bad "$2: $what: refused, but not by $SIGN_IN_GUARD: $out"
    else ok "$2: $what: $got"; fi
  done 4<"$1/sign-in-probe.tsv"
}

# --- Calico policies through calico-apiserver ----------------------------------------
# calico-apiserver runs the cluster's admission policies itself, so
# cloud-reconciler-scope reaches Calico writes, not only RBAC.
cnp_doc() { # ns
  printf 'apiVersion: projectcalico.org/v3\nkind: NetworkPolicy\nmetadata:\n  name: default.scope-probe\n  namespace: %s\nspec:\n  tier: default\n  order: 1\n  selector: all()\n  types: [Ingress]\n' "$1"
}
expect_ok   "reconciler writes a Calico policy in p-demo (dry run)" kr create --dry-run=server -f - < <(cnp_doc p-demo)
expect_fail "calico-apiserver refuses the reconciler a Calico policy in p-adopt, where only RBAC allows it" "cloud-reconciler may write only" \
  kr create --dry-run=server -f - < <(cnp_doc p-adopt)
pod_prio() { # ns priorityClassName
  ka run "prio-$2" -n "$1" --image=busybox --dry-run=server --overrides="{\"spec\":{\"priorityClassName\":\"$2\",\"containers\":[{\"name\":\"c\",\"image\":\"busybox\"}]}}"
}
expect_ok   "a tier-0-core pod outside managed namespaces is untouched" pod_prio default tier-0-core

# --- Cloud's real modules, applied as the reconciler ----------------------------
# render.ts wrote the root module and variables into $TMP/tofu. tofu test
# applies them with the real Kubernetes provider (the reconciler's token) and
# mocks for the rest, runs dump.sh before the destroy, then destroys.
NS="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["namespace"])' "$TMP/tofu/contract.json")"
SERVER="$(kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.server}')"
CA_DATA="$(kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')"
cat >"$TMP/reconciler.kubeconfig" <<EOF
apiVersion: v1
kind: Config
clusters: [{name: kind, cluster: {server: "$SERVER", certificate-authority-data: "$CA_DATA"}}]
users: [{name: cloud-reconciler, user: {token: "$(ka create token cloud-reconciler -n cloud --duration=1h)"}}]
contexts: [{name: cloud-reconciler, context: {cluster: kind, user: cloud-reconciler}}]
current-context: cloud-reconciler
EOF
mkdir -p "$TMP/dump"
ln -s "$CLOUD_REPO/modules" "$TMP/tofu/modules"
: >"$TMP/tofu/tofurc"
# A fixture applied in two runs (render.ts firstRun) dumps again after the
# second: a change of var.apps replaces the resource.
cat >"$TMP/tofu/zz_dump.tf.json" <<'EOF'
{"resource": {"terraform_data": {"cloud_access_dump": {
  "depends_on": ["module.project", "module.app", "module.postgres"],
  "triggers_replace": "${sha256(jsonencode(var.apps))}",
  "provisioner": [{"local-exec": {"command": "bash \"$CLOUD_DUMP_SCRIPT\""}}]
}}}}
EOF
cat >"$TMP/tofu/cloud-access.tftest.hcl" <<'EOF'
mock_provider "postgresql" {}
# modules/dns (Cloud spec 001-grants): no record here, and no token.
mock_provider "cloudflare" {}
mock_provider "random" {}
# The shared Cloud Apps client stacks/authentik writes to secret/cloud/system.
mock_provider "vault" {
  mock_data "vault_kv_secret_v2" {
    defaults = {
      data = {
        cloud_apps_client_id     = "cloud-apps"
        cloud_apps_client_secret = "s3cret"
      }
    }
  }
}
run "apply" {
  command = apply
}
EOF
# TOFU_DIR is the root module to run, DUMP_DIR where dump.sh saves its objects.
TOFU_DIR="$TMP/tofu" DUMP_DIR="$TMP/dump"
tofu() {
  # The reconciler refuses an apply without a pull token (registry_password
  # validation), so the test passes a dummy one the way the worker does.
  (cd "$TOFU_DIR" && env HOME="$TMP/home" TF_CLI_CONFIG_FILE="$TMP/tofu/tofurc" TF_IN_AUTOMATION=1 \
    TF_VAR_registry_password=test-pull-token KUBE_CONFIG_PATH="$TMP/reconciler.kubeconfig" ADMIN_KUBECONFIG="$KUBECONFIG" CLOUD_NAMESPACE="$NS" \
    CLOUD_DUMP_DIR="$DUMP_DIR" CLOUD_DUMP_SCRIPT="$HERE/tests/cloud-access/dump.sh" "$TOFU" "$@")
}
# What the dump of one apply shows: no pod refused, a pod for every
# Deployment, and (with all-kinds) every kind the combined Project has.
pods_check() { # <dump dir> <cases dir> [all-kinds]
  python3 - "$1" "$2" "${3:-}" <<'PY2'
import json, sys, pathlib
dump, cases, all_kinds = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3] == "all-kinds"
s = json.loads((cases / "summary.json").read_text())
events = json.loads((dump / "events.json").read_text())["items"]
failed = [e["message"] for e in events if e.get("reason") == "FailedCreate"]
want = {"Deployment", "Service", "Ingress", "ConfigMap", "ResourceQuota", "LimitRange", "PodDisruptionBudget", "SecretStore", "ExternalSecret", "RoleBinding", "NetworkPolicy", "Pod"}
problems = []
if failed: problems.append("pods refused: " + " | ".join(failed))
# One pod per replica: a suspended App's Deployment runs 0.
if len(s["pods"]) < s.get("replicas", len(s["deployments"])): problems.append(f"{len(s['pods'])} pods for {s.get('replicas')} replicas of Deployments {s['deployments']}")
if all_kinds and want - set(s["kinds"]): problems.append(f"kinds missing from the render: {sorted(want - set(s['kinds']))}")
print("; ".join(problems) if problems else f"{len(s['pods'])} pods for Deployments {', '.join(s['deployments']) or '(none)'}")
sys.exit(1 if problems else 0)
PY2
}
# Sends every case variants.py wrote as a server-side dry run; sets CASES_RUN.
run_cases() { # <cases dir>
  local file who expect what n=0
  while IFS=$'\t' read -r -u 3 file who expect what; do
    n=$((n + 1))
    if [ "$expect" = "ok" ]; then
      expect_ok "admitted: $what" "$who" create --dry-run=server -f "$1/$file"
    else
      expect_fail "refused: $what" "$expect" "$who" create --dry-run=server -f "$1/$file"
    fi
  done 3<"$1/cases.tsv"
  CASES_RUN=$n
}
if ! tofu init -backend=false -input=false -no-color -plugin-dir="$TOFU_PLUGINS" >"$TMP/tofu-init.log" 2>&1; then
  bad "tofu init of Cloud's modules: $(tail -20 "$TMP/tofu-init.log")"
elif tofu test -no-color >"$TMP/tofu-test.log" 2>&1 && grep -q "1 passed, 0 failed" "$TMP/tofu-test.log"; then
  ok "Cloud's modules apply and destroy a private App, a public App, an internal App and a Postgres Service in $NS as the reconciler"
else
  bad "Cloud's modules did not apply and destroy cleanly as the reconciler: $(grep -v '^\s*$' "$TMP/tofu-test.log" | tail -40)"
fi

# dump.sh records the APIService while the Project exists; check it again
# now that the destroy has run.
api_after() { # <dump dir> <what>
  if [ "$(cat "$1/apiservice.txt" 2>/dev/null)" = "True" ] && cloud_calico_api_available; then
    ok "$2: v3.projectcalico.org available after the apply and after the destroy"
  else
    bad "$2: v3.projectcalico.org after the apply: $(cat "$1/apiservice.txt" 2>/dev/null || echo unknown), after the destroy: $(kubectl get apiservice v3.projectcalico.org -o jsonpath='{.status.conditions[?(@.type=="Available")].status}')"
  fi
}
api_after "$TMP/dump" "combined Project"
# Its Apps run on the edge's sign-in: a pass-through edge for either, and
# one for an App with no Deployment, are refused.
sign_in_probe_check "$TMP/dump" "combined Project"
[ "$PROBE_ROWS" -ge 3 ] && ok "$PROBE_ROWS real writes checked $SIGN_IN_GUARD on the combined Project" || bad "only $PROBE_ROWS real writes checked $SIGN_IN_GUARD on the combined Project"
# The migrate Job Cloud's own code builds for the public App (render.ts),
# checked with the Project's objects (variants.py).
cp "$TMP/tofu/migrate-job.json" "$TMP/dump/" 2>/dev/null
# And the one-off job it builds for `cloud run` of the same App (B20).
cp "$TMP/tofu/one-off-job.json" "$TMP/dump/" 2>/dev/null
if [ -f "$CLOUD_REPO/src/reconciler/job-runs.ts" ]; then
  [ -s "$TMP/dump/one-off-job.json" ] && ok "Cloud's own code built a one-off job to check" || bad "Cloud has job-runs.ts but render.ts wrote no one-off job"
fi
# And the psql toolbox it builds for `cloud psql` of the Postgres (B22).
cp "$TMP/tofu/toolbox-job.json" "$TMP/dump/" 2>/dev/null
if [ -f "$CLOUD_REPO/src/reconciler/toolbox.ts" ]; then
  [ -s "$TMP/dump/toolbox-job.json" ] && ok "Cloud's own code built a toolbox Job to check" || bad "Cloud has toolbox.ts but render.ts wrote no toolbox Job"
  grep -q '"name": "cloud-console-exec"' "$TMP/dump/objects.json" && ok "Cloud's modules bound the console's exec role in the Project namespace" || bad "Cloud has toolbox.ts but its modules wrote no cloud-console-exec RoleBinding"
fi
TAILNET_IMAGE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["image"])' "$TMP/tailnet.json")"
if [ -s "$TMP/dump/objects.json" ] && TAILNET_IMAGE="$TAILNET_IMAGE" OAUTH2_PROXY_SHARED="$(cat "$TMP/oauth2_shared.json")" SIGN_IN="$(cat "$TMP/sign_in.json")" BASELINE_NS=p-base python3 "$HERE/tests/cloud-access/variants.py" "$TMP/dump" "$TMP/cases" p-demo >"$TMP/variants.log" 2>&1; then
  check="$(pods_check "$TMP/dump" "$TMP/cases" all-kinds)" && ok "every rendered Deployment's pod was admitted: $check" || bad "rendered pods: $check"
  # The SecretStore's service account must exist for a pod to name it.
  ka create serviceaccount cloud-secrets -n p-demo >/dev/null 2>&1
  # A Grant's service account (spec 001-grants, BD4), for the pods that name it.
  ka create serviceaccount "grant-$(python3 -c 'import json,sys; print([o for o in json.load(open(sys.argv[1]))["items"] if o["kind"] == "Deployment" and o["metadata"]["name"] == "app-menu"][0]["spec"]["template"]["metadata"]["labels"]["cloud.viktorbarzin.me/service"])' "$TMP/dump/objects.json")" -n p-demo >/dev/null 2>&1
  run_cases "$TMP/cases"
  [ "$CASES_RUN" -gt 80 ] && ok "$CASES_RUN cases built from Cloud's real objects" || bad "only $CASES_RUN cases built from Cloud's real objects"
else
  bad "no objects from Cloud's modules to check: $(cat "$TMP/variants.log" 2>/dev/null)"
fi

# --- Postgres task Jobs in namespace cloud (the cloud repo's B28b, B28c) --------
# render.ts built each kind's Job and credentials Secret with Cloud's own
# code; pg_tasks.py checks Cloud's image against infra's pin and writes the
# admitted shapes and the refused variants. The reconciler may run them in
# cloud only, create Secrets there but not read them, and create no pod.
if [ -f "$CLOUD_REPO/src/reconciler/pg-task-jobs.ts" ]; then
  if python3 "$HERE/tests/cloud-access/pg_tasks.py" "$TMP/tofu/pg-tasks.json" "$TMP/pg_task.json" "$TMP/pg-cases" >"$TMP/pg-tasks.log" 2>&1; then
    run_cases "$TMP/pg-cases"
    [ "$CASES_RUN" -gt 60 ] && ok "$CASES_RUN Postgres task cases built from Cloud's own Jobs" || bad "only $CASES_RUN Postgres task cases"
  else
    bad "Postgres task cases: $(cat "$TMP/pg-tasks.log")"
  fi
  can create jobs.batch -n cloud && ok "reconciler may create Jobs in cloud" || bad "reconciler cannot create Jobs in cloud"
  can patch jobs.batch -n cloud && ok "reconciler may patch Jobs in cloud (to let a suspended task go)" || bad "reconciler cannot patch Jobs in cloud"
  can create secrets -n cloud && ok "reconciler may create Secrets in cloud" || bad "reconciler cannot create Secrets in cloud"
  for verb in get list update delete; do
    can "$verb" secrets -n cloud && bad "reconciler may $verb Secrets in cloud" || ok "reconciler may not $verb Secrets in cloud"
  done
  # It deletes the task Jobs it gave up on, and no other Job in cloud.
  ka create -f "$TMP/pg-cases/delete-task-job.json" >/dev/null 2>&1 && ka create -f "$TMP/pg-cases/delete-other-job.json" >/dev/null 2>&1 \
    || bad "could not create the Jobs for the delete checks"
  expect_ok "reconciler may delete a task Job in cloud" kr delete job -n cloud "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["metadata"]["name"])' "$TMP/pg-cases/delete-task-job.json")" --dry-run=server
  expect_fail "reconciler may not delete another Job in cloud" "may write only in namespaces named p-" kr delete job -n cloud cloud-other-job --dry-run=server
  ka delete job -n cloud --all >/dev/null 2>&1
  can create pods -n cloud && bad "reconciler may create pods in cloud" || ok "reconciler creates no pod in cloud"
  can create deployments.apps -n cloud && bad "reconciler may create Deployments in cloud" || ok "reconciler may not create Deployments in cloud"
fi

# --- Bucket restore Jobs in namespace cloud (the cloud repo's B26c) -------------
# render.ts built the restore Job and its key Secret with Cloud's own code
# (bucket-task-jobs.ts); a cloud checkout from before B26 has none, and
# bucket_tasks.py then builds them to the B26 shape. It checks Cloud's image
# against infra's pin and writes the admitted shapes, the pod the Job
# controller makes, and the refused variants: the Job and Secret as the
# reconciler, the pods (cloud-bucket-backups-mount) as the cluster admin,
# since the Job controller, not the reconciler, makes them.
bucket_from=()
if [ -f "$CLOUD_REPO/src/reconciler/bucket-task-jobs.ts" ]; then
  [ -s "$TMP/tofu/bucket-tasks.json" ] && ok "Cloud's own code built a Bucket restore Job to check" || bad "Cloud has bucket-task-jobs.ts but render.ts wrote no Bucket restore Job"
  bucket_from=("$TMP/tofu/bucket-tasks.json")
fi
if python3 "$HERE/tests/cloud-access/bucket_tasks.py" "$TMP/bucket_task.json" "$TMP/bucket-cases" "${bucket_from[@]}" >"$TMP/bucket-tasks.log" 2>&1; then
  run_cases "$TMP/bucket-cases"
  [ "$CASES_RUN" -gt 80 ] && ok "$CASES_RUN Bucket restore cases" || bad "only $CASES_RUN Bucket restore cases"
  # Same Role as the Postgres tasks: create, patch and delete its Jobs,
  # create the Secret, read pods and logs, and nothing more.
  can patch jobs.batch -n cloud && can get pods/log -n cloud && can create secrets -n cloud \
    && ok "reconciler may patch Jobs, read pod logs and create Secrets in cloud (a restore's needs)" \
    || bad "reconciler lacks a right a Bucket restore needs in cloud"
  ka create -f "$TMP/bucket-cases/delete-bucket-job.json" >/dev/null 2>&1 || bad "could not create the Bucket restore Job for the delete check"
  expect_ok "reconciler may delete a Bucket restore Job in cloud" kr delete job -n cloud "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["metadata"]["name"])' "$TMP/bucket-cases/delete-bucket-job.json")" --dry-run=server
  ka delete job -n cloud --all >/dev/null 2>&1
else
  bad "Bucket restore cases: $(cat "$TMP/bucket-tasks.log")"
fi

# --- Cloud's snapshot fixtures, each applied as the reconciler -----------------
# The shapes Cloud's own tests render (render.fixtures.ts FIXTURES): one App,
# one Postgres (quota pods 0, no Deployment), an App connected to Postgres, a
# private App with an allow list, a public App, a Service removed, hostile env
# values. Each is applied and destroyed in turn in the same namespace, and its
# objects and a pod from each Deployment template are admitted again in p-demo.
n_fx="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$TMP/tofu/fixtures.json")"
[ "$n_fx" -ge 7 ] && ok "Cloud has $n_fx snapshot fixtures to apply" || bad "only $n_fx snapshot fixtures in Cloud's render.fixtures.ts"
for i in $(seq 0 $((n_fx - 1))); do
  IFS=$'\t' read -r fx_dir fx_name fx_ns < <(python3 -c 'import json,sys; f=json.load(open(sys.argv[1]))[int(sys.argv[2])]; print(f["dir"], f["name"], f["namespace"], sep="\t")' "$TMP/tofu/fixtures.json" "$i")
  # The previous destroy deletes the namespace; a new one with the same name
  # cannot be created while it terminates.
  ka wait --for=delete "namespace/$fx_ns" --timeout=300s >/dev/null 2>&1
  TOFU_DIR="$TMP/tofu/$fx_dir" DUMP_DIR="$TMP/dump-fx$i" NS="$fx_ns"
  mkdir -p "$DUMP_DIR"
  ln -s "$CLOUD_REPO/modules" "$TOFU_DIR/modules"
  cp "$TMP/tofu/zz_dump.tf.json" "$TOFU_DIR/"
  # A fixture whose Apps' pods already run on signIn app or oidc is applied
  # first as the reconciler's first apply renders it, with gated edges
  # (render.ts firstRun, edge.flip-after-rollout), then as it is.
  if [ -f "$TOFU_DIR/first-run.txt" ]; then
    awk -v first="$TOFU_DIR/first-run.txt" '/^run "apply"/ { while ((getline line < first) > 0) print line } { print }' \
      "$TMP/tofu/cloud-access.tftest.hcl" >"$TOFU_DIR/cloud-access.tftest.hcl"
    fx_runs=2
  else
    cp "$TMP/tofu/cloud-access.tftest.hcl" "$TOFU_DIR/"
    fx_runs=1
  fi
  if ! tofu init -backend=false -input=false -no-color -plugin-dir="$TOFU_PLUGINS" >"$TOFU_DIR/init.log" 2>&1; then
    bad "fixture \"$fx_name\": tofu init: $(tail -20 "$TOFU_DIR/init.log")"; continue
  fi
  fx_ok=0
  tofu test -no-color >"$TOFU_DIR/test.log" 2>&1 && grep -q "$fx_runs passed, 0 failed" "$TOFU_DIR/test.log" && fx_ok=1
  # Each init copies the whole provider mirror (about 250 MB); 18 fixtures'
  # copies outgrow a tmpfs /tmp, so drop each once its test has run.
  rm -rf "$TOFU_DIR/.terraform"
  if [ "$fx_ok" = 1 ]; then
    ok "fixture \"$fx_name\": Cloud's modules apply and destroy it in $fx_ns as the reconciler"
  else
    bad "fixture \"$fx_name\": did not apply and destroy cleanly: $(grep -v '^\s*$' "$TOFU_DIR/test.log" | tail -30)"; continue
  fi
  api_after "$DUMP_DIR" "fixture \"$fx_name\""
  sign_in_probe_check "$DUMP_DIR" "fixture \"$fx_name\""
  grep -q "written again as it is" "$DUMP_DIR/sign-in-probe.tsv" 2>/dev/null && SELF_SIGN_IN_FIXTURE="$fx_name"
  if [ -s "$DUMP_DIR/objects.json" ] && python3 "$HERE/tests/cloud-access/variants.py" "$DUMP_DIR" "$TMP/cases-fx$i" p-demo admitted-only >"$TMP/variants-fx$i.log" 2>&1; then
    check="$(pods_check "$DUMP_DIR" "$TMP/cases-fx$i")" && ok "fixture \"$fx_name\": every Deployment's pods were admitted: $check" || bad "fixture \"$fx_name\": $check"
    run_cases "$TMP/cases-fx$i"
  else
    bad "fixture \"$fx_name\": no objects to check: $(cat "$TMP/variants-fx$i.log" 2>/dev/null)"
  fi
done
TOFU_DIR="$TMP/tofu" DUMP_DIR="$TMP/dump"
# A fixture with Apps that sign people in themselves applied its
# pass-through edges for real past the guard (its second run, after the
# first wrote the App Deployments with their sign-in label).
[ -n "${SELF_SIGN_IN_FIXTURE:-}" ] && ok "$SIGN_IN_GUARD admits the pass-through edges of fixture \"$SELF_SIGN_IN_FIXTURE\", whose App pods carry the same label" \
  || bad "no fixture applied a pass-through edge past $SIGN_IN_GUARD (Cloud's \"App sign-in modes\")"

# --- shell and psql sessions (the cloud repo's B22) ---------------------------------
# The console execs as service account cloud/cloud-console, with only what
# Cloud's own RoleBinding (taken from the apply above) gives it, and
# cloud-console-exec decides what it may run. Real pods: an App pod with
# containers app, edge and oauth2-proxy stand-ins, and the toolbox Job
# Cloud builds, which pulls the pinned postgres image.
if [ -s "$TMP/dump/toolbox-job.json" ]; then
  kc() { kubectl --as="system:serviceaccount:cloud:cloud-console" "$@"; }
  BUSYBOX="docker.io/library/busybox:1.37.0-musl@sha256:f6a95d611e0a8780fabdb2aec43e31275b2720dfefa3e41b16835bfc42454478"
  exec_pod_doc() { # namespace component service container...
    local ns="$1" comp="$2" svc="$3"; shift 3
    python3 - "$ns" "$comp" "$svc" "$BUSYBOX" "$@" <<'PY2'
import json, sys
ns, comp, svc, image, *names = sys.argv[1:]
c = lambda n: {"name": n, "image": image, "command": ["sleep", "3600"],
               "resources": {"requests": {"cpu": "10m", "memory": "16Mi", "ephemeral-storage": "16Mi"},
                             "limits": {"cpu": "100m", "memory": "32Mi", "ephemeral-storage": "16Mi"}},
               "securityContext": {"allowPrivilegeEscalation": False, "capabilities": {"drop": ["ALL"]}}}
print(json.dumps({"apiVersion": "v1", "kind": "Pod",
  "metadata": {"name": "exec-" + comp, "namespace": ns, "labels": {"cloud.viktorbarzin.me/managed": "true", "cloud.viktorbarzin.me/component": comp, "cloud.viktorbarzin.me/service": svc}},
  "spec": {"automountServiceAccountToken": False, "enableServiceLinks": False,
           "securityContext": {"runAsNonRoot": True, "runAsUser": 10001, "runAsGroup": 10001, "seccompProfile": {"type": "RuntimeDefault"}},
           "containers": [c(n) for n in names]}}))
PY2
  }
  # Cloud's own binding, as the apply wrote it, moved into p-demo.
  python3 - "$TMP/dump/objects.json" >"$TMP/console-rb.json" <<'PY2'
import json, sys
rb = [o for o in json.load(open(sys.argv[1]))["items"] if o["kind"] == "RoleBinding" and o["metadata"]["name"] == "cloud-console-exec"][0]
md = rb["metadata"]
rb["metadata"] = {"name": md["name"], "namespace": "p-demo", "labels": md.get("labels", {})}
print(json.dumps(rb))
PY2
  expect_ok "the reconciler binds the console's exec role in p-demo, as Cloud's modules do" apply_as kr <"$TMP/console-rb.json"
  # The console's own token, for a WebSocket exec as Cloud runs it
  # (exec-ws.ts). `kubectl exec` falls back to SPDY when the WebSocket
  # upgrade is refused, and SPDY needs only create on pods/exec, while
  # Kubernetes authorizes a WebSocket exec as get and then create: only the
  # WebSocket client shows that cloud-console-exec is enough. The refusals
  # below use kubectl, which reaches the same admission policy.
  ka create token cloud-console -n cloud >"$TMP/console.token" 2>/dev/null
  kubectl config view --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d >"$TMP/cluster-ca.crt"
  API_SERVER="$(kubectl config view -o jsonpath='{.clusters[0].cluster.server}')"
  ws_exec() { (cd "$HERE/tests/cloud-access" && HOME="$TMP/home" "$BUN" exec-ws.ts "$API_SERVER" "$TMP/cluster-ca.crt" "$TMP/console.token" "$@"); }
  [ "$(kc auth can-i create pods/exec -n default 2>/dev/null)" = "no" ] && ok "the console may not exec in default" || bad "the console may exec in default"
  [ "$(kc auth can-i create pods/attach -n p-demo 2>/dev/null)" = "no" ] && ok "the console may not attach in p-demo" || bad "the console may attach in p-demo"
  [ "$(kc auth can-i create pods/portforward -n p-demo 2>/dev/null)" = "no" ] && ok "the console may not port-forward in p-demo" || bad "the console may port-forward in p-demo"
  [ "$(kc auth can-i get secrets -n p-demo 2>/dev/null)" = "no" ] && ok "the console may not read Secrets in p-demo" || bad "the console reads Secrets in p-demo"
  # The toolbox reads pg-<its Postgres>; a stand-in Secret with the keys
  # modules/postgres writes.
  tb_svc="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["metadata"]["labels"]["cloud.viktorbarzin.me/service"])' "$TMP/dump/toolbox-job.json")"
  ka create secret generic "pg-$tb_svc" -n p-demo --from-literal=host=pg.invalid --from-literal=port=5432 \
    --from-literal=username=p_demo --from-literal=password=x --from-literal=database=p_demo >/dev/null 2>&1
  python3 -c 'import json,sys; j=json.load(open(sys.argv[1])); j["metadata"]["namespace"]="p-demo"; j["spec"]["template"]["metadata"]["labels"]; print(json.dumps(j))' "$TMP/dump/toolbox-job.json" >"$TMP/toolbox-p-demo.json"
  expect_ok "the reconciler starts Cloud's toolbox Job in p-demo" kr create -f "$TMP/toolbox-p-demo.json"
  expect_ok "admin starts an App pod (app, edge and oauth2-proxy containers) in p-demo" ka create -f - < <(exec_pod_doc p-demo app menu app edge oauth2-proxy)
  ka create namespace exec-plain >/dev/null 2>&1
  ka create -f - >/dev/null < <(exec_pod_doc exec-plain app menu app)
  ka create -f - >/dev/null < <(exec_pod_doc cloud app menu app)
  for ns in exec-plain cloud; do
    ka create rolebinding console-mistake -n "$ns" --clusterrole=cloud-console-exec --serviceaccount=cloud:cloud-console >/dev/null 2>&1
  done
  tb_job="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["metadata"]["name"])' "$TMP/dump/toolbox-job.json")"
  ka wait --for=condition=Ready pod/exec-app -n p-demo --timeout=180s >/dev/null 2>&1 || bad "the App pod in p-demo did not get ready: $(ka get pod exec-app -n p-demo -o jsonpath='{.status}')"
  ka wait --for=condition=Ready pod -l "job-name=$tb_job" -n p-demo --timeout=300s >/dev/null 2>&1 \
    && ok "the toolbox pod runs, as the App uid with a read-only root and no token" \
    || bad "the toolbox pod did not run: $(ka get pods -n p-demo -l "job-name=$tb_job" -o jsonpath='{.items[*].status}') $(ka get events -n p-demo --field-selector reason=FailedCreate -o jsonpath='{.items[*].message}')"
  tb_pod="$(ka get pods -n p-demo -l "job-name=$tb_job" -o jsonpath='{.items[0].metadata.name}')"
  for ns in exec-plain cloud; do ka wait --for=condition=Ready pod/exec-app -n "$ns" --timeout=120s >/dev/null 2>&1; done
  EXEC_REFUSED="may exec only"
  expect_ok   "the console runs sh in an App pod's app container over a WebSocket, as Cloud does" ws_exec p-demo exec-app app sh
  expect_fail "over a WebSocket too, the console cannot run another command in the app container" "refused" ws_exec p-demo exec-app app cat /etc/hostname
  expect_fail "the console cannot run another command in the app container" "$EXEC_REFUSED" kc exec -n p-demo exec-app -c app -- cat /etc/hostname
  expect_fail "the console cannot run sh -c in the app container" "$EXEC_REFUSED" kc exec -n p-demo exec-app -c app -- sh -c id
  expect_fail "the console cannot exec into the edge container" "$EXEC_REFUSED" kc exec -n p-demo exec-app -c edge -- sh
  expect_fail "the console cannot exec into the oauth2-proxy container" "$EXEC_REFUSED" kc exec -n p-demo exec-app -c oauth2-proxy -- sh
  if [ -n "$tb_pod" ]; then
    if out="$(ws_exec p-demo "$tb_pod" toolbox psql --version 2>&1)" && grep -q "PostgreSQL" <<<"$out"; then
      ok "the console runs psql in the toolbox container over a WebSocket: $out"
    else bad "the console could not run psql in the toolbox: $out"; fi
    expect_fail "the console cannot run sh in the toolbox container" "$EXEC_REFUSED" kc exec -n p-demo "$tb_pod" -c toolbox -- sh
    if out="$(ka exec -n p-demo "$tb_pod" -c toolbox -- sh -c 'id -u; touch /x 2>&1; ls /var/run/secrets/kubernetes.io 2>&1; printenv PGUSER' 2>&1)" \
       && grep -q '^10001$' <<<"$out" && grep -qi "read-only" <<<"$out" && grep -qi "no such file" <<<"$out" && grep -q '^p_demo$' <<<"$out"; then
      ok "the toolbox runs as uid 10001 with a read-only root, no service account token and the Postgres role in PGUSER"
    else bad "the toolbox's identity, root or token: $out"; fi
  fi
  expect_fail "the console cannot exec in a namespace that is not managed, even with a binding there" "may exec only in namespaces named p-" kc exec -n exec-plain exec-app -c app -- sh
  expect_fail "the console cannot exec in the cloud namespace, even with a binding there" "may exec only in namespaces named p-" kc exec -n cloud exec-app -c app -- sh
  ka delete rolebinding console-mistake -n exec-plain >/dev/null 2>&1
  expect_fail "without a binding, RBAC refuses the console in a namespace that is not managed" "forbidden" kc exec -n exec-plain exec-app -c app -- sh
  expect_ok   "admin still execs anywhere (the policy binds only the console)" ka exec -n p-demo exec-app -c edge -- true
  ka delete namespace exec-plain --wait=false >/dev/null 2>&1
  ka delete rolebinding console-mistake -n cloud >/dev/null 2>&1
  ka delete pod exec-app -n cloud --wait=false >/dev/null 2>&1
  ka delete job "$tb_job" -n p-demo --wait=false >/dev/null 2>&1
  ka delete pod exec-app -n p-demo --wait=false >/dev/null 2>&1
fi

expect_ok   "reconciler deletes p-other" kr delete namespace p-other --wait=false

# --- control: a policy with a parameter takes calico-apiserver down -------------------
# Shows the APIService checks above can see the failure they guard against.
# calico-apiserver's service account may not list ConfigMaps, so a ConfigMap
# parameter leaves its informer unsynced and its readiness check failing.
ka apply -f - >/dev/null <<'YAML'
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: probe-param
spec:
  failurePolicy: Fail
  paramKind: {apiVersion: v1, kind: ConfigMap}
  matchConstraints:
    resourceRules: [{apiGroups: ["probe.example.com"], apiVersions: ["*"], operations: ["CREATE"], resources: ["*"]}]
  validations: [{expression: "true"}]
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: probe-param
spec:
  policyName: probe-param
  validationActions: [Deny]
  paramRef: {name: probe, namespace: default, parameterNotFoundAction: Deny}
YAML
down=""
for _ in $(seq 1 36); do cloud_calico_api_available || { down=1; break; }; sleep 5; done
[ -n "$down" ] && ok "control: a ConfigMap parameter makes v3.projectcalico.org unavailable" \
  || bad "control: v3.projectcalico.org stayed available with a ConfigMap parameter for 3 minutes, so the checks above may be blind"
# Deleting the policy is not enough: the informer stays in calico-apiserver,
# which did not recover in 5 minutes on 2026-11-13. A restart clears it.
ka delete validatingadmissionpolicybinding probe-param >/dev/null; ka delete validatingadmissionpolicy probe-param >/dev/null
ka get pods -n calico-system -o name | grep calico-apiserver | xargs -r kubectl delete -n calico-system --wait=false >/dev/null
for _ in $(seq 1 60); do cloud_calico_api_available && break; sleep 5; done
cloud_calico_api_available && ok "control: v3.projectcalico.org is available again once that policy is gone and calico-apiserver restarts" \
  || bad "control: v3.projectcalico.org did not recover after the parameter policy was deleted and calico-apiserver restarted"

# --- Vault -------------------------------------------------------------------
VPORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
export VAULT_ADDR="http://127.0.0.1:$VPORT" VAULT_TOKEN="root-$$"
# A dev server writes its root token to the token helper, ~/.vault-token by
# default, which on the devvm holds the user's real Vault token. Never let it:
# -dev-no-store-token, and every vault call runs with HOME in the temp dir.
vault() { HOME="$TMP/home" command vault "$@"; }
vtok() { local t="$1"; shift; HOME="$TMP/home" VAULT_TOKEN="$t" command vault "$@"; }
# `command`, not the function, so $! is Vault's own pid and cleanup stops it.
HOME="$TMP/home" command vault server -dev -dev-no-store-token -dev-root-token-id="$VAULT_TOKEN" -dev-listen-address="127.0.0.1:$VPORT" >"$TMP/vault.log" 2>&1 &
VAULT_PID=$!
for _ in $(seq 1 30); do vault status >/dev/null 2>&1 && break; sleep 1; done
vault status >/dev/null 2>&1 || { echo "FAIL: dev vault did not start"; tail "$TMP/vault.log"; exit 1; }

ka apply -f "$TMP/vault-sa.yaml" >/dev/null || { echo "FAIL: vault service account"; exit 1; }
for n in p-demo p-adopt default; do ka create serviceaccount cloud-secrets -n "$n" >/dev/null 2>&1; done
ka create serviceaccount other -n p-demo >/dev/null
kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d >"$TMP/ca.crt"
vault auth enable kubernetes >/dev/null
vault write auth/kubernetes/config kubernetes_host="$SERVER" kubernetes_ca_cert=@"$TMP/ca.crt" \
  token_reviewer_jwt="$(ka create token vault -n vault --duration=1h)" disable_local_ca_jwt=true >/dev/null
ACCESSOR="$(vault auth list -format=json | python3 -c 'import json,sys; print(json.load(sys.stdin)["kubernetes/"]["accessor"])')"
sed "s/@@KUBERNETES_ACCESSOR@@/$ACCESSOR/" "$TMP/project.hcl.tpl" >"$TMP/project.hcl"
vault policy write cloud-project "$TMP/project.hcl" >/dev/null
vault policy write cloud-reconciler "$TMP/reconciler.hcl" >/dev/null
vault policy write cloud-console-buckets "$TMP/console-buckets.hcl" >/dev/null
vault write auth/kubernetes/role/cloud-project bound_service_account_names=cloud-secrets \
  bound_service_account_namespace_selector="$(cat "$TMP/selector.json")" token_policies=cloud-project token_ttl=3600 >/dev/null 2>&1
vault write auth/kubernetes/role/cloud-reconciler bound_service_account_names=cloud-reconciler \
  bound_service_account_namespaces=cloud token_policies=cloud-reconciler token_ttl=3600 >/dev/null 2>&1
vault kv put secret/cloud/p-demo/app a=demo >/dev/null
vault kv put secret/cloud/p-demo/_cloud/registry server=ghcr.io username=u password=p >/dev/null
vault kv put secret/cloud/p-other/app a=other >/dev/null
vault kv put secret/cloud/p-other/_cloud/registry server=ghcr.io username=u password=p >/dev/null
vault kv put secret/cloud/system cloud_apps_client_id=cloud-apps cloud_apps_client_secret=s ghcr_pull_token=g >/dev/null
vault kv put secret/cloud/state-key passphrase=state-key-for-the-kind-test-0123456789 >/dev/null
vault kv put secret/viktor x=y >/dev/null
# B26: a Bucket's key, a Postgres Service's credentials, Garage's admin token.
vault kv put secret/cloud/p-demo/_cloud/bucket-files access_key_id=GK1 secret_access_key=s >/dev/null
vault kv put secret/cloud/p-other/_cloud/bucket-media access_key_id=GK2 secret_access_key=s >/dev/null
vault kv put secret/cloud/p-demo/db password=p >/dev/null
vault kv put secret/cloud/garage admin_token=t >/dev/null
# creds.own-path-only: a Grant's source paths (the copy of the lists names
# secret/fixture/mail and secret/fixture/vault-path), a path beside them, and
# the reconciler policy that copy renders.
vault kv put secret/fixture/mail password=smtp >/dev/null
vault kv put secret/fixture/vault-path token=t >/dev/null
vault kv put secret/fixture/other token=o >/dev/null
vault policy write cloud-reconciler-fixture "$TMP/reconciler-fixture.hcl" >/dev/null
vault write auth/kubernetes/role/cloud-reconciler-fixture bound_service_account_names=cloud-reconciler \
  bound_service_account_namespaces=cloud token_policies=cloud-reconciler-fixture token_ttl=3600 >/dev/null 2>&1
vault write auth/kubernetes/role/cloud-console-buckets bound_service_account_names=cloud-console \
  bound_service_account_namespaces=cloud token_policies=cloud-console-buckets token_ttl=3600 >/dev/null 2>&1

login() { # role namespace sa
  vault write -field=token auth/kubernetes/login role="$1" jwt="$(ka create token "$3" -n "$2" --duration=10m)"
}
expect_fail "cloud-project login fails while Vault cannot read namespaces" "namespace|forbidden|permission denied" login cloud-project p-demo cloud-secrets
ka apply -f "$TMP/vault-ns-reader-binding.yaml" >/dev/null
for _ in $(seq 1 15); do login cloud-project p-demo cloud-secrets >/dev/null 2>&1 && break; sleep 1; done
expect_ok   "cloud-project login works from a managed namespace once Vault reads namespaces" login cloud-project p-demo cloud-secrets
expect_fail "cloud-project login refused from an unlabelled namespace" "namespace|not authorized|permission denied" login cloud-project p-adopt cloud-secrets
expect_fail "cloud-project login refused from default" "namespace|not authorized|permission denied" login cloud-project default cloud-secrets
expect_fail "cloud-project login refused for another service account" "service account|not authorized|permission denied" login cloud-project p-demo other

PT="$(login cloud-project p-demo cloud-secrets 2>/dev/null)"
expect_ok   "p-demo token reads a Service entry, secret/cloud/p-demo/app" vtok "$PT" kv get -field=a secret/cloud/p-demo/app
expect_ok   "p-demo token reads Cloud's entry secret/cloud/p-demo/_cloud/registry" vtok "$PT" kv get -field=server secret/cloud/p-demo/_cloud/registry
expect_fail "p-demo token cannot read secret/cloud/p-other/app" "permission denied" vtok "$PT" kv get secret/cloud/p-other/app
expect_fail "p-demo token cannot read secret/cloud/p-other/_cloud/registry" "permission denied" vtok "$PT" kv get secret/cloud/p-other/_cloud/registry
expect_fail "p-demo token cannot read secret/cloud/system" "permission denied" vtok "$PT" kv get secret/cloud/system
expect_fail "p-demo token cannot read secret/viktor" "permission denied" vtok "$PT" kv get secret/viktor
expect_fail "p-demo token cannot read the state key secret/cloud/state-key" "permission denied" vtok "$PT" kv get secret/cloud/state-key
expect_fail "p-demo token cannot write its own tree" "permission denied" vtok "$PT" kv put secret/cloud/p-demo/app a=x
for path in secret/fixture/mail secret/fixture/vault-path; do
  expect_fail "creds.own-path-only: p-demo's SecretStore token cannot read the Grant source $path" "permission denied" vtok "$PT" kv get "$path"
done

RT="$(login cloud-reconciler cloud cloud-reconciler 2>/dev/null)"
[ -n "$RT" ] && ok "cloud-reconciler logs in from namespace cloud" || bad "cloud-reconciler login"
expect_ok   "reconciler writes a Service entry" vtok "$RT" kv put secret/cloud/p-demo/new a=1
expect_ok   "reconciler writes a _cloud/ entry" vtok "$RT" kv put secret/cloud/p-demo/_cloud/recipes-oauth2-proxy client_secret=c cookie_secret=k
expect_ok   "reconciler deletes a Project secret with all versions" vtok "$RT" kv metadata delete secret/cloud/p-demo/new
expect_fail "reconciler cannot write outside the p-* trees" "permission denied" vtok "$RT" kv put secret/cloud/homelab/x a=1
# M5: App secrets are KV v2 merge patches (HTTP PATCH), so other keys stay.
# -method=patch: the CLI's default falls back to read-then-write on a 403.
expect_ok   "reconciler patches an App secret (M5)" vtok "$RT" kv patch -method=patch secret/cloud/p-demo/app b=2
[ "$(vtok "$RT" kv get -field=a secret/cloud/p-demo/app 2>&1)" = "demo" ] && ok "the patch keeps the App secret's other keys" || bad "the patch dropped key a of secret/cloud/p-demo/app"
expect_fail "reconciler cannot patch secret/cloud/system" "permission denied" vtok "$RT" kv patch -method=patch secret/cloud/system ghcr_pull_token=x
expect_fail "reconciler cannot patch outside the p-* trees" "permission denied" vtok "$RT" kv patch -method=patch secret/cloud/homelab/x a=1
expect_ok   "reconciler reads the shared client from secret/cloud/system" vtok "$RT" kv get -field=cloud_apps_client_secret secret/cloud/system
expect_fail "reconciler cannot change secret/cloud/system" "permission denied" vtok "$RT" kv put secret/cloud/system cloud_apps_client_secret=x
expect_fail "reconciler cannot delete secret/cloud/system" "permission denied" vtok "$RT" kv metadata delete secret/cloud/system
expect_ok   "reconciler reads the state key from secret/cloud/state-key (B09)" vtok "$RT" kv get -field=passphrase secret/cloud/state-key
expect_fail "reconciler cannot change secret/cloud/state-key" "permission denied" vtok "$RT" kv put secret/cloud/state-key passphrase=x
expect_fail "reconciler cannot patch secret/cloud/state-key" "permission denied" vtok "$RT" kv patch -method=patch secret/cloud/state-key passphrase=x
expect_fail "reconciler cannot delete secret/cloud/state-key" "permission denied" vtok "$RT" kv metadata delete secret/cloud/state-key
expect_fail "reconciler cannot read secret/viktor" "permission denied" vtok "$RT" kv get secret/viktor
expect_fail "reconciler cannot write a Vault policy" "permission denied" vtok "$RT" policy write x "$TMP/project.hcl"
caps() { vtok "$RT" token capabilities "$1" 2>&1; }
[ "$(caps database/static-creds/pg-cloud-state)" = "read" ] && ok "reconciler reads pg-cloud-state" || bad "pg-cloud-state caps: $(caps database/static-creds/pg-cloud-state)"
[ "$(caps database/static-creds/pg-cloud-provisioner)" = "read" ] && ok "reconciler reads pg-cloud-provisioner" || bad "pg-cloud-provisioner caps"
[ "$(caps database/static-creds/pg-terraform-state)" = "deny" ] && ok "reconciler cannot read pg-terraform-state" || bad "pg-terraform-state caps: $(caps database/static-creds/pg-terraform-state)"
[ "$(caps auth/kubernetes/role/cloud-project)" = "deny" ] && ok "reconciler cannot touch auth roles" || bad "auth role caps"
expect_fail "creds.own-path-only: with no Grant source in the real lists, the reconciler reads no secret/fixture path" "permission denied" vtok "$RT" kv get secret/fixture/mail

# creds.own-path-only: the reconciler policy of the lists with two sources
# reads each of them, writes none, and reads nothing beside them.
RFT="$(login cloud-reconciler-fixture cloud cloud-reconciler 2>/dev/null)"
[ -n "$RFT" ] && ok "creds.own-path-only: cloud-reconciler logs in with the policy of the lists with Grant sources" || bad "creds.own-path-only: cloud-reconciler-fixture login"
expect_ok   "creds.own-path-only: the reconciler reads the Grant source secret/fixture/mail (a Homelab Service's credentials path)" vtok "$RFT" kv get -field=password secret/fixture/mail
expect_ok   "creds.own-path-only: the reconciler reads the Grant source secret/fixture/vault-path (a grantable Vault path)" vtok "$RFT" kv get -field=token secret/fixture/vault-path
expect_fail "creds.own-path-only: the reconciler cannot read secret/fixture/other, beside the sources" "permission denied" vtok "$RFT" kv get secret/fixture/other
expect_fail "creds.own-path-only: the reconciler cannot list secret/fixture" "permission denied" vtok "$RFT" kv list secret/fixture
expect_fail "creds.own-path-only: the reconciler cannot write a Grant source" "permission denied" vtok "$RFT" kv put secret/fixture/mail password=x
expect_fail "creds.own-path-only: the reconciler cannot delete a Grant source" "permission denied" vtok "$RFT" kv metadata delete secret/fixture/mail
expect_ok   "creds.own-path-only: the reconciler still writes a Project's own tree" vtok "$RFT" kv put secret/cloud/p-demo/grants-x SMTP_PASSWORD=smtp

# B26b: the console reads Bucket keys, every Project's, and nothing else.
CT="$(login cloud-console-buckets cloud cloud-console 2>/dev/null)"
[ -n "$CT" ] && ok "cloud-console-buckets logs in as cloud/cloud-console" || bad "cloud-console-buckets login"
expect_fail "cloud-console-buckets refuses another service account in cloud" "service account|not authorized|permission denied" login cloud-console-buckets cloud cloud-reconciler
expect_ok   "console token reads a Bucket key, secret/cloud/p-demo/_cloud/bucket-files" vtok "$CT" kv get -field=access_key_id secret/cloud/p-demo/_cloud/bucket-files
expect_ok   "console token reads another Project's Bucket key (it serves every Project)" vtok "$CT" kv get -field=access_key_id secret/cloud/p-other/_cloud/bucket-media
for path in secret/cloud/p-demo/app secret/cloud/p-demo/db secret/cloud/p-demo/_cloud/registry secret/cloud/system secret/cloud/garage secret/cloud/state-key secret/viktor; do
  expect_fail "console token cannot read $path" "permission denied" vtok "$CT" kv get "$path"
done
expect_fail "console token cannot write a Bucket key" "permission denied" vtok "$CT" kv put secret/cloud/p-demo/_cloud/bucket-files access_key_id=x
expect_fail "console token cannot list a Project's tree" "permission denied" vtok "$CT" kv list secret/cloud/p-demo/_cloud
expect_fail "reconciler token cannot read Garage's admin token (only its ExternalSecret does)" "permission denied" vtok "$RT" kv get secret/cloud/garage

# The client id the oauth2-proxy pin expects is the one stacks/authentik
# gives the shared provider (not a locals-only file, so read as text).
want_id="$(python3 -c 'import json,sys; print(json.loads(json.loads(open(sys.argv[1]).read()))["client_id"])' "$TMP/k8s.raw")"
grep -qE "^\s*cloud_apps_client_id\s*=\s*\"$want_id\"" "$HERE/stacks/authentik/cloud-apps.tf" \
  && grep -qE "^\s*client_id\s*=\s*local.cloud_apps_client_id" "$HERE/stacks/authentik/cloud-apps.tf" \
  && ok "stacks/authentik gives the shared client the id the oauth2-proxy pin expects ($want_id)" \
  || bad "stacks/authentik/cloud-apps.tf does not set client_id \"$want_id\""

[ "$(token_sum)" = "$TOKEN_BEFORE" ] && ok "~/.vault-token untouched" || bad "~/.vault-token CHANGED by this test"

echo
if [ "$FAILS" -eq 0 ]; then echo "PASS: cloud reconciler, Project namespaces and Project secret boundaries"; else echo "FAIL: $FAILS check(s)"; exit 1; fi
