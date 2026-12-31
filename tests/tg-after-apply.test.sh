#!/usr/bin/env bash
# Checks scripts/tg-after-apply, which scripts/tg runs after an apply: it reads
# the apply's output and starts a run of a sync job only when the apply
# changed something that job copies (a Cloudflare record for
# internal-view-sync, a Service for internal-monitor-sync, or the job's own resources). A fake kubectl records
# each call.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }

E=$'\e'
# Terragrunt 0.99 prefixes every OpenTofu line and colours it, as in CI.
ci() { printf '%s[0;90m10:02:13.025%s[0m %s[0;37mSTDOUT%s[0m %s[0;36mtofu: %s[0m%s\n' "$E" "$E" "$E" "$E" "$E" "$E" "$1"; }

list() { python3 "$HERE/scripts/tg-after-apply" --list "$1" 2>"$T/err"; }

{
  ci "module.ingress.data.kubernetes_service.svc: Read complete after 0s [id=a/b]"
  ci "module.ingress.kubernetes_deployment.app: Modifications complete after 3s [id=a/app]"
  ci '  # module.ingress.cloudflare_dns_record.proxied[0] will be created'
  ci "module.ingress.cloudflare_dns_record.proxied[0]: Creating..."
  ci "Apply complete! Resources: 1 added, 1 changed, 0 destroyed."
} > "$T/planned-only.log"
check "a record that was only planned or still creating starts nothing" '[ -z "$(list "$T/planned-only.log")" ]'

{
  ci "module.ingress.kubernetes_deployment.app: Modifications complete after 3s [id=a/app]"
  ci "kubernetes_cron_job_v1.backup: Modifications complete after 0s [id=a/backup]"
} > "$T/unrelated.log"
check "an apply that changed no DNS or Service starts nothing" '[ -z "$(list "$T/unrelated.log")" ]'

ci "module.ingress.cloudflare_dns_record.proxied[0]: Creation complete after 1s [id=abc]" > "$T/dns.log"
check "a created Cloudflare record starts internal-view-sync" '[ "$(list "$T/dns.log")" = "technitium/internal-view-sync" ]'

printf '%s\n' 'cloudflare_workers_route.outage["a.viktorbarzin.me"]: Destruction complete after 0s' > "$T/route.log"
check "a destroyed Worker route starts internal-view-sync (plain, uncoloured output)" '[ "$(list "$T/route.log")" = "technitium/internal-view-sync" ]'

ci "module.technitium.kubernetes_config_map.internal_view: Modifications complete after 0s [id=technitium/internal-view-sync]" > "$T/ivs.log"
check "a change to internal-view-sync itself starts it" '[ "$(list "$T/ivs.log")" = "technitium/internal-view-sync" ]'

ci 'module.app["a.b c"].module.ingress.kubernetes_ingress_v1.proxied-ingress: Modifications complete after 0s [id=a/b]' > "$T/ing.log"
check "a changed Ingress starts nothing" '[ -z "$(list "$T/ing.log")" ]'

ci 'module.app["a.b c"].module.ingress.kubernetes_service_v1.svc: Modifications complete after 0s [id=a/b]' > "$T/svc-key.log"
check "a changed Service (key with dots and spaces) starts internal-monitor-sync" '[ "$(list "$T/svc-key.log")" = "uptime-kuma/internal-monitor-sync" ]'

{
  ci "module.ingress.kubernetes_service.proxied-service[0]: Destruction complete after 0s"
  ci "module.ingress.kubernetes_service.proxied-service[0]: Creation complete after 0s [id=a/b]"
  ci "module.uptime-kuma.kubernetes_config_map_v1.internal_monitor_targets: Modifications complete after 0s [id=uptime-kuma/internal-monitor-targets]"
} > "$T/svc.log"
check "a replaced Service starts internal-monitor-sync once" '[ "$(list "$T/svc.log")" = "uptime-kuma/internal-monitor-sync" ]'

{
  ci "module.ingress.cloudflare_dns_record.proxied[0]: Creation complete after 1s [id=abc]"
  ci "module.ingress.kubernetes_ingress_v1.proxied-ingress: Creation complete after 0s [id=a/b]"
  ci "module.ingress.kubernetes_service_v1.svc: Creation complete after 0s [id=a/b]"
} > "$T/new-app.log"
check "a new public app starts both, in a fixed order" '[ "$(list "$T/new-app.log" | tr "\n" " ")" = "technitium/internal-view-sync uptime-kuma/internal-monitor-sync " ]'

: > "$T/empty.log"
check "a missing or empty log starts nothing" '[ -z "$(list "$T/empty.log")" ] && [ -z "$(list "$T/nope.log")" ]'

# ── starting runs, with a fake kubectl ──
mkdir -p "$T/bin"
cat > "$T/bin/kubectl" <<'EOF'
#!/bin/sh
echo "$*" >> "$FAKE_LOG"
case "$*" in
  *"get jobs"*) cat "$FAKE_JOBS" ;;
  *"create job"*"--dry-run=client"*)
    printf '{"apiVersion":"batch/v1","kind":"Job","metadata":{"name":"x","namespace":"technitium"},"spec":{"template":{"spec":{"containers":[{"name":"sync","image":"ghcr.io/viktorbarzin/job-runtime:latest"}]}}}}\n' ;;
  *"create -f -"*) cat > "$FAKE_CREATED"; [ -z "${FAKE_CREATE_FAIL:-}" ] || exit 1 ;;
  *" exec "*) [ -z "${FAKE_CREATE_FAIL:-}" ] || exit 1 ;;
esac
EOF
chmod +x "$T/bin/kubectl"

start() {
  rm -f "$T/kube.log" "$T/created.json"
  env PATH="$T/bin:$PATH" FAKE_LOG="$T/kube.log" FAKE_JOBS="$T/jobs.json" FAKE_CREATED="$T/created.json" \
    TG_AFTER_APPLY_DEBOUNCE=120 "$@" python3 "$HERE/scripts/tg-after-apply" "${APPLY_LOG:-$T/svc-key.log}" > "$T/out" 2>&1
  echo $? > "$T/rc"
}
iso() { date -u -d "@$(( $(date +%s) - $1 ))" +%Y-%m-%dT%H:%M:%SZ; }

echo '{"items":[]}' > "$T/jobs.json"
start
check "no recent run: creates one" '[ -s "$T/created.json" ] && grep -q "internal-monitor-sync" "$T/out"'
check "the run waits out the debounce before it reads anything" \
  'jq -e ".spec.template.spec.initContainers[0].command == [\"sleep\", \"120\"]" "$T/created.json" >/dev/null'
check "the wait uses the job's own image" \
  'jq -e ".spec.template.spec.initContainers[0].image == .spec.template.spec.containers[0].image" "$T/created.json" >/dev/null'
check "the wait never pulls: a :latest@sha256 image would default an init container to Always" \
  'jq -e ".spec.template.spec.initContainers[0].imagePullPolicy == \"IfNotPresent\"" "$T/created.json" >/dev/null'
check "the run is labelled for the next apply to find" \
  'jq -e ".metadata.labels[\"tg.viktorbarzin.me/after-apply\"] == \"internal-monitor-sync\"" "$T/created.json" >/dev/null'
check "the run is named after the CronJob" 'grep -q "create job --from=cronjob/internal-monitor-sync internal-monitor-sync-apply-" "$T/kube.log"'

printf '{"items":[{"metadata":{"creationTimestamp":"%s"}},{"metadata":{"creationTimestamp":"%s"}}]}\n' "$(iso 3000)" "$(iso 30)" > "$T/jobs.json"
start
check "a run started 30 s ago covers this apply: nothing created" '[ ! -e "$T/created.json" ] && grep -q "covers this apply" "$T/out"'

printf '{"items":[{"metadata":{"creationTimestamp":"%s"}}]}\n' "$(iso 300)" > "$T/jobs.json"
start
check "a run started 300 s ago has read already: a new one is created" '[ -s "$T/created.json" ]'

echo '{"items":[]}' > "$T/jobs.json"
start FAKE_CREATE_FAIL=1
check "kubectl refused: warns and still exits 0 (best effort)" '[ "$(cat "$T/rc")" = 0 ] && grep -q "WARN" "$T/out"'

# internal-view-sync is a Loop task: a request file, no Job.
echo '{"items":[]}' > "$T/jobs.json"
APPLY_LOG="$T/dns.log" start
check "internal-view-sync: asks the technitium Loop for a run, creates no Job" \
  'grep -qx -- "-n technitium exec deploy/technitium -c loop -- touch /tmp/internal-view-sync.requested" "$T/kube.log" && [ ! -e "$T/created.json" ] && ! grep -q "get jobs" "$T/kube.log"'
APPLY_LOG="$T/dns.log" start FAKE_CREATE_FAIL=1
check "internal-view-sync: exec refused: warns and still exits 0" '[ "$(cat "$T/rc")" = 0 ] && grep -q "WARN" "$T/out"'

echo
[ "$fails" = 0 ] && echo "all passed" || echo "$fails failed"
[ "$fails" = 0 ]
