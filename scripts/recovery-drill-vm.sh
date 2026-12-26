#!/usr/bin/env bash
# recovery-drill-vm.sh: the half of the recovery drill that runs inside the
# throwaway VM (docs/runbooks/recovery-drill.md). scripts/recovery-drill.sh
# copies it onto the drill's artifact disk, and cloud-init runs it once at
# first boot, as root. It refuses to run anywhere else.
#
# Inputs, on disks the host attached:
#   /drill (label DRILLART, read-only): manifest.env, bin/, pgroot.tar (the
#     rootfs of the Postgres image that wrote the dump), providers/ (an
#     OpenTofu filesystem mirror), repo.tar (master as git stores it, so the
#     git-crypt files stay encrypted), artifacts/ (the newest Vault raft
#     snapshot, terraform_state dump and etcd snapshot).
#   virtio-drillsec (read-only): a tar holding unseal-key and age-identity.
#     It is unpacked into a tmpfs, and neither value is printed or written to
#     any other place.
# Output, on /out (label DRILLOUT): report.txt, stacks.tsv, run.log. None of
# them holds a secret.
#
# Steps: refuse when anything outside the VM answers; restore and unseal
# Vault, then make a root token with generate-root; restore terraform_state
# into a local Postgres; `scripts/tg state list` on every Tier-1 stack;
# restore the etcd snapshot and query it. Each step records PASS or FAIL and
# the run goes on, so one report shows every failure. The VM powers off last.
set -uo pipefail

ART=/drill
OUT=/out
SEC=/run/drill-secrets
WORK=/var/lib/drill # a tmpfs: Vault, Postgres and etcd data, the repo copy
PLUGIN_CACHE=/var/cache/drill/plugin-cache
PGROOT=/opt/pgroot
LOG=$OUT/run.log
REPORT=$OUT/report.txt
STACKS=$OUT/stacks.tsv
VAULT_CONF=/etc/vault.d/vault.hcl
export VAULT_ADDR=http://127.0.0.1:8200

if [ "$(hostname)" != recovery-drill ] || [ ! -r "$ART/manifest.env" ]; then
  echo "recovery-drill-vm.sh runs only inside the recovery drill VM" >&2
  exit 2
fi
# manifest.env: KEY=value lines written by scripts/recovery-drill.sh.
manifest() { sed -n "s/^$1=//p" "$ART/manifest.env" | head -1; }
DRILL_RUN_ID=$(manifest DRILL_RUN_ID)
DRILL_REPO_SHA=$(manifest DRILL_REPO_SHA)
DRILL_VAULT_SNAPSHOT=$(manifest DRILL_VAULT_SNAPSHOT)
DRILL_STATE_DUMP=$(manifest DRILL_STATE_DUMP)
DRILL_ETCD_SNAPSHOT=$(manifest DRILL_ETCD_SNAPSHOT)
DRILL_PG_BIN=$(manifest DRILL_PG_BIN)
DRILL_PARALLEL=$(manifest DRILL_PARALLEL)

FAILED=()
REFUSED=""
VAULT_PID=""
ETCD_PID=""

log() {
  local line
  line="$(date -u +%H:%M:%S) $*"
  echo "$line" >>"$LOG"
  echo "drill: $line" >/dev/ttyS0 2>/dev/null || true
}
rep() { echo "$*" >>"$REPORT"; }
result() { # <step> <PASS|FAIL> [detail]
  rep "step.$1: $2${3:+ ($3)}"
  log "$1: $2${3:+ ($3)}"
  if [ "$2" = FAIL ]; then FAILED+=("$1"); fi
  return 0
}
wait_for() { # <seconds> <command...>: retry until it succeeds or time runs out
  local deadline=$(($(date +%s) + $1))
  shift
  until "$@" >/dev/null 2>&1; do
    [ "$(date +%s)" -lt "$deadline" ] || return 1
    sleep 2
  done
}

finish() {
  local overall=PASS
  [ "${#FAILED[@]}" -eq 0 ] || overall=FAIL
  [ -z "$REFUSED" ] || overall=REFUSED
  rep "overall: $overall${FAILED[*]:+ (failed: ${FAILED[*]})}"
  log "overall: $overall"
  [ -z "$ETCD_PID" ] || kill "$ETCD_PID" 2>/dev/null
  [ -z "$VAULT_PID" ] || kill "$VAULT_PID" 2>/dev/null
  # Server logs, for a failed run. They hold no key or token.
  install -d "$OUT/logs"
  cp "$WORK/vault.log" "$WORK/etcd.log" "$PGROOT/var/lib/postgresql/server.log" "$OUT/logs/" 2>/dev/null
  [ ! -d "$WORK/res" ] || tar -C "$WORK/res" -czf "$OUT/logs/stacks.tgz" . 2>/dev/null
  log "powering off"
  sync
  umount "$OUT" 2>/dev/null
  systemctl poweroff --no-block
}

mkdir -p "$OUT"
if ! mount LABEL=DRILLOUT "$OUT"; then
  echo "drill: cannot mount the output disk; powering off" >/dev/ttyS0
  systemctl poweroff --no-block
  exit 1
fi
: >"$REPORT"
: >"$LOG"
trap finish EXIT
rep "run_id: $DRILL_RUN_ID"
rep "repo_master: $DRILL_REPO_SHA"
rep "vm_started: $(date -u +%FT%TZ)"

# ── 1. Isolation: nothing outside the VM may answer ──
# A restored Vault keeps its database secrets engine, which rotates static
# roles on its own schedule. With a route to production it would change the
# live Postgres passwords, so the drill stops here if anything answers.
probe() { timeout 3 bash -c "exec 3<>/dev/tcp/${1% *}/${1#* }" 2>/dev/null; } # "<host> <port>"
isolation() {
  local t hits=() route
  route=$(ip route show default)
  rep "isolation.addresses: $(ip -br addr | awk '$1 != "lo" {print $1, $3}' | paste -sd ';')"
  rep "isolation.default_route: ${route:-none}"
  for t in "10.0.20.200 5432" "10.0.20.200 22" "10.0.20.203 443" "10.0.20.201 53" \
    "10.0.20.100 6443" "10.0.20.1 53" "10.0.20.3 22" "10.0.10.1 53" "10.0.10.10 22" \
    "192.168.1.1 53" "192.168.1.127 22" "192.168.1.127 8006" "192.168.1.13 22" \
    "2001:470:5a7f:20::203 443" "1.1.1.1 443"; do
    if probe "$t"; then hits+=("${t/ /:}"); fi
  done
  if getent ahosts vault.viktorbarzin.me >/dev/null 2>&1; then hits+=("DNS(vault.viktorbarzin.me)"); fi
  if curl -sk -o /dev/null --max-time 5 --resolve vault.viktorbarzin.me:443:10.0.20.203 \
    https://vault.viktorbarzin.me/v1/sys/health; then hits+=("https://vault.viktorbarzin.me"); fi
  if [ "${#hits[@]}" -gt 0 ]; then
    REFUSED=1
    result isolation FAIL "answered: ${hits[*]}"
    return 1
  fi
  result isolation PASS "15 production and internet endpoints, DNS and live Vault: none answered"
}
if ! isolation; then
  log "refusing to restore anything while production is reachable"
  exit 1
fi

# ── Secrets and tools ──
install -d -m 0700 "$SEC"
mountpoint -q "$SEC" || mount -t tmpfs -o size=1m,mode=0700 tmpfs "$SEC"
if ! tar -xf /dev/disk/by-id/virtio-drillsec -C "$SEC" unseal-key age-identity; then
  result secrets FAIL "the secrets disk did not unpack"
  exit 1
fi
install -m 0755 "$ART"/bin/* /usr/local/bin/
# The VM's disks sit on the HDD pool, where an fsync can wait seconds when the
# host is busy. etcd's restore fsyncs every write, so the data lives in RAM.
install -d -m 0700 "$WORK"
mount -t tmpfs -o size=3g,mode=0700 tmpfs "$WORK"
rep "tools: $(vault version | head -1); $(tofu version | head -1); $(terragrunt --version | head -1); etcdutl $(etcdutl version | sed -n 's/^etcdutl version: //p'); age $(age --version)"

# ── 2. Vault: restore the raft snapshot, unseal, generate a root token ──
vault_code() { curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$VAULT_ADDR/v1/sys/health"; }
vault_up() { case "$(vault_code)" in 200 | 429 | 472 | 473 | 501 | 503) return 0 ;; esac; return 1; }
vault_sealed() { [ "$(vault_code)" = 503 ]; }
vault_active() { [ "$(vault_code)" = 200 ]; }
# The key on stdin goes to sys/unseal in a request body, never in argv.
# `vault operator unseal -` cannot do this: on 2.2.0 it fails with "'key'
# must be a valid hex or base64 string" for a good key.
unseal() {
  jq -Rn '{key: (input | gsub("\\s"; ""))}' |
    curl -s -X PUT --data @- "$VAULT_ADDR/v1/sys/unseal" | jq -e '.sealed == false' >/dev/null
}
unauth_generate_root() { # on|off, then SIGHUP: Vault reloads this key without a restart
  sed -i '/^enable_unauthenticated_access/d' "$VAULT_CONF"
  [ "$1" = off ] || echo 'enable_unauthenticated_access = ["generate-root"]' >>"$VAULT_CONF"
  kill -HUP "$VAULT_PID"
  sleep 3
}
# Is generate-root refused without a token? Cancels an attempt that started.
generate_root_refused() {
  if env -u VAULT_TOKEN vault operator generate-root -init -format=json >/dev/null 2>&1; then
    env -u VAULT_TOKEN vault operator generate-root -cancel >/dev/null 2>&1
    return 1
  fi
}

vault_step() {
  local init snap="$ART/artifacts/$DRILL_VAULT_SNAPSHOT" gen enc decoded token marker
  install -d -m 0700 "$WORK/vault/raft" /etc/vault.d
  # The snapshot carries the live file audit device, and Vault fails closed
  # when it cannot open the file.
  install -d -m 0700 /vault/audit
  cat >"$VAULT_CONF" <<EOF
disable_mlock = true
api_addr      = "http://127.0.0.1:8200"
cluster_addr  = "http://127.0.0.1:8201"
listener "tcp" {
  address     = "127.0.0.1:8200"
  tls_disable = true
}
storage "raft" {
  path    = "$WORK/vault/raft"
  node_id = "recovery-drill"
}
EOF
  vault server -config="$VAULT_CONF" >>"$WORK/vault.log" 2>&1 &
  VAULT_PID=$!
  wait_for 60 vault_up || { result vault_restore FAIL "the server did not start"; return 1; }

  # A new one-key cluster takes the restore; its own key and token are
  # thrown away once the snapshot's keyring replaces them.
  init=$(vault operator init -key-shares=1 -key-threshold=1 -format=json) ||
    { result vault_restore FAIL "operator init failed"; return 1; }
  jq -r '.unseal_keys_b64[0]' <<<"$init" | unseal ||
    { result vault_restore FAIL "the new cluster did not unseal"; return 1; }
  wait_for 60 vault_active || { result vault_restore FAIL "the new cluster did not become active"; return 1; }
  if ! VAULT_TOKEN=$(jq -r .root_token <<<"$init") vault operator raft snapshot restore -force "$snap" >>"$LOG" 2>&1; then
    result vault_restore FAIL "snapshot restore was refused"
    return 1
  fi
  init=""
  # The restored keyring is the live one, so Vault seals and waits for the
  # live unseal key.
  if wait_for 120 vault_sealed; then
    rep "vault.sealed_after_restore: yes"
  else
    rep "vault.sealed_after_restore: no (health $(vault_code))"
  fi
  if vault_sealed; then
    unseal <"$SEC/unseal-key" ||
      { result vault_restore FAIL "the unseal key was refused"; return 1; }
  fi
  wait_for 120 vault_active || { result vault_restore FAIL "not active after unseal (health $(vault_code))"; return 1; }
  result vault_restore PASS "$DRILL_VAULT_SNAPSHOT restored and unsealed with the kit's unseal key"

  # generate-root needs a token from Vault 2.0 on. With no token at all,
  # enable_unauthenticated_access lets the unseal key alone mint one.
  if generate_root_refused; then
    rep "vault.generate_root_without_token: refused (Vault 2.x default)"
  else
    rep "vault.generate_root_without_token: allowed"
  fi
  unauth_generate_root on
  gen=$(env -u VAULT_TOKEN vault operator generate-root -init -format=json) ||
    { result vault_root_token FAIL "generate-root -init failed with enable_unauthenticated_access set"; return 1; }
  enc=$(tr -d '[:space:]' <"$SEC/unseal-key" |
    env -u VAULT_TOKEN vault operator generate-root -nonce="$(jq -r .nonce <<<"$gen")" -format=json - |
    jq -r '.encoded_token // .encoded_root_token // empty')
  [ -n "$enc" ] || { result vault_root_token FAIL "generate-root returned no encoded token"; return 1; }
  decoded=$(printf '%s' "$enc" | vault operator generate-root -decode=- -otp="$(jq -r .otp <<<"$gen")" -format=json)
  token=$(jq -r '.token // empty' <<<"$decoded" 2>/dev/null) || token=""
  [ -n "$token" ] || token=$(tr -d '[:space:]' <<<"$decoded")
  gen="" enc="" decoded=""
  unauth_generate_root off
  if generate_root_refused; then
    rep "vault.generate_root_after_revert: refused again"
  else
    rep "vault.generate_root_after_revert: still allowed"
  fi
  export VAULT_TOKEN=$token
  token=""
  if [ "$(vault token lookup -format=json 2>/dev/null | jq -r '.data.policies | join(",")')" != root ]; then
    result vault_root_token FAIL "the generated token is not a root token"
    return 1
  fi
  result vault_root_token PASS "generate-root with the unseal key, enable_unauthenticated_access on, then off again"

  rep "vault.version: $(vault status -format=json | jq -r .version)"
  rep "vault.raft_peers: $(vault operator raft list-peers -format=json | jq '.data.config.servers | length')"
  rep "vault.secret_engines: $(vault secrets list -format=json | jq length)"
  rep "vault.auth_methods: $(vault auth list -format=json | jq length)"
  rep "vault.kv_paths_under_secret: $(vault kv list -format=json secret/ | jq length)"
  rep "vault.secret_viktor_keys: $(vault kv get -format=json secret/viktor | jq '.data.data | length')"
  rep "vault.transit_tofu_state_version: $(vault read -format=json transit/keys/tofu-state | jq .data.latest_version)"
  marker=$(vault kv get -format=json secret/maintenance 2>/dev/null | jq -r '.data.data.active // empty')
  rep "vault.maintenance_marker: ${marker:-absent}"
}

# ── 3. Postgres: terraform_state from its age dump ──
PG_RUNNING=""
pg_stop() {
  [ -n "$PG_RUNNING" ] || return 0
  chroot --userspec="$PG_RUNNING" "$PGROOT" "$DRILL_PG_BIN/pg_ctl" -D /var/lib/postgresql/drill -m fast stop >>"$LOG" 2>&1
  PG_RUNNING=""
}
pg_step() {
  local uid gid pgb=$DRILL_PG_BIN q
  install -d "$PGROOT"
  tar -xpf "$ART/pgroot.tar" -C "$PGROOT" --numeric-owner || { result postgres FAIL "pgroot.tar did not unpack"; return 1; }
  mount -t proc proc "$PGROOT/proc"
  mount --rbind /dev "$PGROOT/dev"
  uid=$(awk -F: '$1 == "postgres" {print $3}' "$PGROOT/etc/passwd")
  gid=$(awk -F: '$1 == "postgres" {print $4}' "$PGROOT/etc/passwd")
  pgc() { chroot --userspec="$uid:$gid" "$PGROOT" env HOME=/var/lib/postgresql LANG=C.UTF-8 PGHOST=127.0.0.1 PGUSER=postgres "$@"; }
  install -d -o "$uid" -g "$gid" -m 0700 "$PGROOT/var/lib/postgresql/drill"
  install -d -o "$uid" -g "$gid" "$PGROOT/var/run/postgresql"
  # The data directory is in $WORK's tmpfs too.
  install -d -o "$uid" -g "$gid" -m 0700 "$WORK/pgdata"
  mount --bind "$WORK/pgdata" "$PGROOT/var/lib/postgresql/drill"
  pgc "$pgb/initdb" -D /var/lib/postgresql/drill -A trust -U postgres -E UTF8 --locale=C.UTF-8 --no-sync >>"$LOG" 2>&1 ||
    { result postgres FAIL "initdb failed"; return 1; }
  pgc "$pgb/pg_ctl" -D /var/lib/postgresql/drill -l /var/lib/postgresql/server.log -w \
    -o "-c listen_addresses=127.0.0.1 -c port=5432 -c fsync=off" start >>"$LOG" 2>&1 ||
    { result postgres FAIL "the server did not start"; return 1; }
  PG_RUNNING="$uid:$gid"
  pgc "$pgb/psql" -qc 'CREATE DATABASE terraform_state' >>"$LOG" 2>&1
  # Decrypted into the pipe, so no plaintext dump touches a disk. Roles are not
  # in a per-database dump, hence --no-owner --no-acl.
  age -d -i "$SEC/age-identity" "$ART/artifacts/$DRILL_STATE_DUMP" |
    pgc "$pgb/pg_restore" -d terraform_state --no-owner --no-acl >>"$LOG" 2>&1
  local rcs=("${PIPESTATUS[@]}")
  if [ "${rcs[0]}" != 0 ]; then
    result postgres FAIL "the offline age identity did not open $DRILL_STATE_DUMP"
    return 1
  fi
  rep "postgres.pg_restore_exit: ${rcs[1]}"
  # One schema per stack, each with a states table (the pg backend).
  q=$(pgc "$pgb/psql" -d terraform_state -At -c "SELECT string_agg(format('SELECT %L, count(*) FROM %I.states', table_schema, table_schema), ' UNION ALL ') FROM information_schema.tables WHERE table_name = 'states'")
  [ -n "$q" ] || { result postgres FAIL "the dump holds no states tables"; return 1; }
  pgc "$pgb/psql" -d terraform_state -At -F "$(printf '\t')" -c "$q" | sort >"$WORK/schemas.tsv"
  export PG_CONN_STR="postgres://postgres@127.0.0.1:5432/terraform_state?sslmode=disable"
  result postgres PASS "$DRILL_STATE_DUMP restored: $(wc -l <"$WORK/schemas.tsv") stack schemas, $(awk -F'\t' '$2 > 0' "$WORK/schemas.tsv" | wc -l) with a state"
}

# ── 4. Every Tier-1 stack: scripts/tg state list ──
run_stack() { # <stack>: one result line in $WORK/res/<stack>.tsv
  local s=$1 t0 rc n finished
  t0=$(date +%s)
  (cd "$WORK/infra/stacks/$s" && timeout 900 ../../scripts/tg state list) >"$WORK/res/$s.out" 2>"$WORK/res/$s.err"
  rc=$?
  n=$(grep -c . "$WORK/res/$s.out")
  printf '%s\t%s\t%s\t%s\n' "$s" "$rc" "$n" "$(($(date +%s) - t0))" >"$WORK/res/$s.tsv"
  finished=$(find "$WORK/res" -name '*.tsv' | wc -l)
  if [ "$rc" != 0 ]; then echo "drill: tier1 $s failed (exit $rc)" >/dev/ttyS0; fi
  if [ $((finished % 25)) = 0 ]; then echo "drill: tier1 $finished stacks done" >/dev/ttyS0; fi
}

tier1_step() {
  local tier0 s schema stacks=() r rc n secs rows note pass=0 fail=0 nostate=0 empty=0
  install -d "$WORK/infra" "$WORK/res" "$PLUGIN_CACHE"
  tar -xf "$ART/repo.tar" -C "$WORK/infra" || { result tier1 FAIL "repo.tar did not unpack"; return 1; }
  # terragrunt's get_repo_root() needs a git work tree.
  (cd "$WORK/infra" && git init -q && git add -A &&
    git -c user.name=recovery-drill -c user.email=drill@localhost commit -qm "master $DRILL_REPO_SHA") ||
    { result tier1 FAIL "git init of the repo copy failed"; return 1; }
  tier0=$(sed -n 's/^TIER0_STACKS="\(.*\)"$/\1/p' "$WORK/infra/scripts/tg")
  for s in "$WORK"/infra/stacks/*/terragrunt.hcl; do
    s=$(basename "$(dirname "$s")")
    case " $tier0 " in *" $s "*) continue ;; esac
    stacks+=("$s")
  done
  # Only the mirror on the artifact disk; with no direct block, tofu never
  # asks a registry.
  cat >"$WORK/tofurc" <<EOF
provider_installation {
  filesystem_mirror {
    path    = "$ART/providers"
    include = ["registry.opentofu.org/*/*"]
  }
}
EOF
  export HOME=/root TF_CLI_CONFIG_FILE="$WORK/tofurc" TF_PLUGIN_CACHE_DIR="$PLUGIN_CACHE" \
    TG_NON_INTERACTIVE=true TERRAGRUNT_NON_INTERACTIVE=true TF_IN_AUTOMATION=1 NO_COLOR=1 WORK
  export -f run_stack
  log "tier1: ${#stacks[@]} stacks, $DRILL_PARALLEL at a time"
  run_stack "${stacks[0]}" # fills the provider cache before the parallel runs
  printf '%s\n' "${stacks[@]:1}" | xargs -P "$DRILL_PARALLEL" -I{} bash -c "run_stack \"\$1\"" _ {}

  printf 'stack\tresult\tresources\tstate_rows_in_dump\tseconds\tnote\n' >"$STACKS"
  : >"$WORK/stack-schemas.txt"
  for s in "${stacks[@]}"; do
    # The root terragrunt.hcl names the schema after the stack; a standalone
    # stack may set its own.
    schema=$(sed -n 's/^ *schema_name *= *"\([^"]*\)".*/\1/p' "$WORK/infra/stacks/$s/terragrunt.hcl" | head -1)
    schema=${schema:-$s}
    echo "$schema" >>"$WORK/stack-schemas.txt"
    rows=$(awk -F'\t' -v s="$schema" '$1 == s {print $2}' "$WORK/schemas.tsv")
    rows=${rows:-0}
    if [ ! -f "$WORK/res/$s.tsv" ]; then
      rc=999 n=0 secs=0
    else
      IFS=$'\t' read -r _ rc n secs <"$WORK/res/$s.tsv"
    fi
    note=""
    if [ "$rc" != 0 ] && [ "$rows" -eq 0 ] && grep -q 'No state file was found' "$WORK/res/$s.err" 2>/dev/null; then
      r=NO_STATE nostate=$((nostate + 1)) note="no state for this stack in the dump"
    elif [ "$rc" != 0 ]; then
      r=FAIL fail=$((fail + 1))
      note=$(sed 's/\x1b\[[0-9;]*m//g' "$WORK/res/$s.err" 2>/dev/null | grep -iE 'error|refused|denied' | tail -1 | cut -c1-200)
    elif [ "$n" -gt 0 ]; then
      r=PASS pass=$((pass + 1))
    elif [ "$rows" -gt 0 ]; then
      r=EMPTY empty=$((empty + 1)) note="the dump holds a state, and it lists no resources"
    else
      r=NO_STATE nostate=$((nostate + 1)) note="no state for this stack in the dump"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$s" "$r" "$n" "$rows" "$secs" "$note" >>"$STACKS"
  done
  rep "tier1.stacks: ${#stacks[@]}"
  rep "tier1.pass: $pass"
  rep "tier1.fail: $fail$( ((fail)) && printf ' (%s)' "$(awk -F'\t' '$2 == "FAIL" {print $1}' "$STACKS" | paste -sd ' ')")"
  rep "tier1.empty: $empty$( ((empty)) && printf ' (%s)' "$(awk -F'\t' '$2 == "EMPTY" {print $1}' "$STACKS" | paste -sd ' ')")"
  rep "tier1.no_state: $nostate$( ((nostate)) && printf ' (%s)' "$(awk -F'\t' '$2 == "NO_STATE" {print $1}' "$STACKS" | paste -sd ' ')")"
  rep "tier1.schemas_without_stack: $(cut -f1 "$WORK/schemas.tsv" | grep -vxF -f "$WORK/stack-schemas.txt" -f <(tr ' ' '\n' <<<"$tier0") | paste -sd ' ')"
  if [ "$fail" -eq 0 ]; then
    result tier1 PASS "$pass of ${#stacks[@]} stacks listed their state"
  else
    result tier1 FAIL "$fail of ${#stacks[@]} stacks failed"
  fi
}

# ── 5. etcd: decrypt, decompress, restore, start, query ──
etcd_step() {
  local snap=$WORK/etcd/snapshot.db status keys ns nodes
  if [ -z "$DRILL_ETCD_SNAPSHOT" ]; then
    result etcd FAIL "no age-encrypted etcd snapshot on the share"
    return 1
  fi
  install -d -m 0700 "$WORK/etcd"
  # *.db.gz.age is gzip inside age; *.db.age, from 2026-12-26 only, is age alone.
  case $DRILL_ETCD_SNAPSHOT in
    *.db.gz.age) age -d -i "$SEC/age-identity" "$ART/artifacts/$DRILL_ETCD_SNAPSHOT" | gzip -dc >"$snap" ;;
    *) age -d -i "$SEC/age-identity" -o "$snap" "$ART/artifacts/$DRILL_ETCD_SNAPSHOT" ;;
  esac ||
    { result etcd FAIL "$DRILL_ETCD_SNAPSHOT did not decrypt with the offline age identity, or did not decompress"; return 1; }
  status=$(etcdutl snapshot status "$snap" -w json 2>>"$LOG") || { result etcd FAIL "snapshot status failed"; return 1; }
  rep "etcd.snapshot: revision $(jq .revision <<<"$status"), $(jq .totalKey <<<"$status") keys, $(jq .totalSize <<<"$status") bytes"
  etcdutl snapshot restore "$snap" --data-dir "$WORK/etcd/data" --name drill \
    --initial-cluster drill=http://127.0.0.1:2380 --initial-advertise-peer-urls http://127.0.0.1:2380 >>"$LOG" 2>&1 ||
    { result etcd FAIL "etcdutl snapshot restore failed"; return 1; }
  rm -f "$snap"
  etcd --name drill --data-dir "$WORK/etcd/data" \
    --listen-client-urls http://127.0.0.1:2379 --advertise-client-urls http://127.0.0.1:2379 \
    --listen-peer-urls http://127.0.0.1:2380 --initial-advertise-peer-urls http://127.0.0.1:2380 \
    --initial-cluster drill=http://127.0.0.1:2380 >>"$WORK/etcd.log" 2>&1 &
  ETCD_PID=$!
  wait_for 90 etcdctl --endpoints=127.0.0.1:2379 endpoint health ||
    { result etcd FAIL "the restored member did not become healthy"; return 1; }
  keys=$(etcdctl --endpoints=127.0.0.1:2379 get '' --from-key --keys-only | grep -c .)
  ns=$(etcdctl --endpoints=127.0.0.1:2379 get /registry/namespaces/ --prefix --keys-only | grep -c .)
  nodes=$(etcdctl --endpoints=127.0.0.1:2379 get /registry/minions/ --prefix --keys-only | grep -c .)
  rep "etcd.restored: $keys keys, $ns namespaces, $nodes nodes"
  if [ "$keys" -gt 0 ] && etcdctl --endpoints=127.0.0.1:2379 get /registry/namespaces/vault --keys-only | grep -q .; then
    result etcd PASS "$DRILL_ETCD_SNAPSHOT restored and served $keys keys"
  else
    result etcd FAIL "the restored data has no vault namespace"
  fi
}

if vault_step; then
  if pg_step; then tier1_step; fi
else
  result tier1 FAIL "skipped: Vault did not come back"
fi
# etcd needs the memory more than Vault and Postgres now.
pg_stop
[ -z "$VAULT_PID" ] || { kill "$VAULT_PID"; wait "$VAULT_PID" 2>/dev/null; VAULT_PID=""; }
rm -rf "$WORK/pgdata" "$WORK/vault/raft" "$WORK/infra" # frees the tmpfs for etcd
etcd_step
rep "vm_finished: $(date -u +%FT%TZ)"
