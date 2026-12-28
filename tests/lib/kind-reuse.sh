# shellcheck shell=bash
# Sourced by the tests that need a kind cluster: one cluster per base (kind
# image, kind config, what the test installs first) and per user, kept
# stopped between runs and reset to the base before each run.
#
# Why: `kind create cluster` copies the node image's /var into a new volume,
# and the base install pulls its images again. On the devvm's shared disk 147
# such clusters wrote 246 GB in 7 days
# (docs/research/2026-12-27-devvm-disk/writes.md, section 5.2).
#
# How a run gets its cluster (kind_reuse_up):
#   1. It takes the first free slot lock of the base, or waits for slot 1.
#      Two runs never share a cluster.
#   2. A cluster with a saved base gets its etcd data directory restored from
#      that save while the node is stopped, then starts. Every object a
#      previous run made or changed is gone, and the images stay in the
#      node's containerd. The test sees exactly the API state the base
#      install left.
#   3. Without one, or when the reset cluster does not come back healthy, it
#      creates the cluster, runs the base install, stops the node, saves
#      /var/lib/etcd as the base, and starts it again.
# kind_reuse_down, from the test's EXIT trap, stops the node: a stopped node
# writes nothing. A node left running by a killed run is stopped by the next
# run, and a stopped cluster unused for KIND_REUSE_TTL_HOURS (24) is deleted.
# devvm-cleanup removes stopped containers older than a day as well.
#
# KIND_REUSE=0 gives a throwaway cluster, created and deleted as before.

# Prints the user's name as it may appear in a cluster name.
_kind_reuse_user() { id -un | tr -c 'a-z0-9\n' '-' | cut -c1-12; }

_kind_reuse_lockdir() {
  local d="${XDG_RUNTIME_DIR:-/tmp}/kind-reuse"
  [ -n "${XDG_RUNTIME_DIR:-}" ] || d="/tmp/kind-reuse-$(id -u)"
  mkdir -p "$d" && printf '%s\n' "$d"
}

# Prints "running", "exited" (or another docker state), or nothing.
_kind_reuse_state() { docker inspect -f '{{.State.Status}}' "$1-control-plane" 2>/dev/null </dev/null; }

# Waits until the API server answers, every pod is Ready with its containers
# started since <epoch>, and the node is Ready. A restored etcd still says
# Ready for everything that ran when the base was saved, so only containers
# newer than the start count.
_kind_reuse_wait_live() {
  local since="$1" deadline=$((SECONDS + 600))
  until kubectl get --raw /readyz >/dev/null 2>&1; do
    [ $SECONDS -lt $deadline ] || { echo "FAIL: kind API server not ready"; return 1; }
    sleep 2
  done
  until kubectl get pods -A -o json 2>/dev/null | python3 -c '
import json, sys
from datetime import datetime
since = int(sys.argv[1])
def t(s): return datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").timestamp()
pods = json.load(sys.stdin)["items"]
for p in pods:
    st = p.get("status", {})
    if st.get("phase") == "Succeeded":
        continue
    if not any(c["type"] == "Ready" and c["status"] == "True" for c in st.get("conditions", [])):
        sys.exit(1)
    for c in st.get("containerStatuses", []):
        run = c.get("state", {}).get("running")
        if not run or t(run["startedAt"]) < since:
            sys.exit(1)
sys.exit(0 if pods else 1)
' "$since"; do
    [ $SECONDS -lt $deadline ] || { echo "FAIL: kind pods did not all restart and become Ready"; kubectl get pods -A 2>&1 | tail -20; return 1; }
    sleep 3
  done
  kubectl wait --for=condition=Ready nodes --all --timeout=60s >/dev/null || { echo "FAIL: kind node not Ready"; return 1; }
}

# Starts the stopped node of <cluster>, writes its kubeconfig to $KUBECONFIG
# and waits until it runs on the state it started from.
_kind_reuse_start() {
  local cluster="$1" since
  since="$(date +%s)"
  docker start "$cluster-control-plane" >/dev/null </dev/null || { echo "FAIL: docker start $cluster-control-plane"; return 1; }
  kind get kubeconfig --name "$cluster" >"$KUBECONFIG" 2>/dev/null || { echo "FAIL: kind get kubeconfig $cluster"; return 1; }
  _kind_reuse_wait_live "$since"
}

# Runs <sh command> in a throwaway container that holds the node's /var, so
# the node's etcd directory can change while etcd is not running.
_kind_reuse_on_var() {
  local cluster="$1" cmd="$2" image
  image="$(docker inspect -f '{{.Config.Image}}' "$cluster-control-plane" </dev/null)" || return 1
  docker run --rm --volumes-from "$cluster-control-plane" --entrypoint /bin/sh "$image" -c "$cmd" </dev/null
}

# Stops the node and returns once it no longer runs. On a busy disk the kill
# after the 30 s grace can outlast docker's own deadline, so `docker stop`
# reports an error while the node still goes down; the state decides.
_kind_reuse_stop() {
  docker stop -t 30 "$1-control-plane" >/dev/null 2>&1 </dev/null
  for _ in $(seq 1 60); do
    [ "$(_kind_reuse_state "$1")" != running ] && return 0
    sleep 2
  done
  echo "FAIL: $1-control-plane still runs after docker stop"
  return 1
}

# Stops this user's reuse clusters that a killed run left running, and deletes
# the ones stopped for longer than KIND_REUSE_TTL_HOURS. A cluster whose slot
# lock is held belongs to a run in progress and is left alone.
_kind_reuse_reap() {
  local user dir cluster state finished fd
  user="$(_kind_reuse_user)"; dir="$(_kind_reuse_lockdir)" || return 0
  docker ps -a --filter label=io.x-k8s.kind.cluster --format '{{.Label "io.x-k8s.kind.cluster"}}' </dev/null 2>/dev/null \
    | grep -E -- "-$user-[0-9a-f]{8}-[0-9]+\$" | sort -u | while read -r cluster; do
    exec {fd}>"$dir/$cluster.lock"
    if flock -n "$fd"; then
      state="$(_kind_reuse_state "$cluster")"
      if [ "$state" = running ]; then
        _kind_reuse_stop "$cluster"
      else
        finished="$(docker inspect -f '{{.State.FinishedAt}}' "$cluster-control-plane" </dev/null 2>/dev/null)"
        if [ -n "$finished" ] && [ $(( $(date +%s) - $(date -d "$finished" +%s 2>/dev/null || echo 0) )) -gt $(( ${KIND_REUSE_TTL_HOURS:-24} * 3600 )) ]; then
          kind delete cluster --name "$cluster" >/dev/null 2>&1
        fi
      fi
    fi
    exec {fd}>&-
  done
}

# kind_reuse_up <family> <kind image> <kind config file or ""> <base key> <base install command...>
# Gives this run a cluster of the base, with its kubeconfig at $KUBECONFIG,
# and sets KIND_REUSE_CLUSTER. <base key> names everything the base install
# depends on beyond the image and the config (versions, the install script's
# hash); a new key means a new cluster. The base install command runs with
# $KUBECONFIG set, after the cluster is created, and returns non-zero on
# failure. Prints the reason and returns 1 on failure.
kind_reuse_up() {
  local family="$1" image="$2" config="$3" key="$4"; shift 4
  local hash cluster dir slot fd slots="${KIND_REUSE_SLOTS:-2}"
  local create=(kind create cluster --image "$image" --kubeconfig "$KUBECONFIG")
  [ -n "$config" ] && create+=(--config "$config")
  if [ "${KIND_REUSE:-1}" = 0 ]; then
    KIND_REUSE_CLUSTER="$family-$$"
    "${create[@]}" --name "$KIND_REUSE_CLUSTER" >"${TMPDIR:-/tmp}/kind-$KIND_REUSE_CLUSTER.log" 2>&1 \
      || { echo "FAIL: kind create cluster"; tail -20 "${TMPDIR:-/tmp}/kind-$KIND_REUSE_CLUSTER.log"; return 1; }
    "$@"; return
  fi
  _kind_reuse_reap
  hash="$( { printf '%s\n%s\n' "$image" "$key"; [ -n "$config" ] && cat "$config"; } | sha256sum | cut -c1-8)"
  dir="$(_kind_reuse_lockdir)" || { echo "FAIL: no directory for the kind slot locks"; return 1; }
  fd=""
  for slot in $(seq 1 "$slots"); do
    cluster="$family-$(_kind_reuse_user)-$hash-$slot"
    exec {fd}>"$dir/$cluster.lock"
    flock -n "$fd" && break
    exec {fd}>&-; fd=""
  done
  if [ -z "$fd" ]; then
    cluster="$family-$(_kind_reuse_user)-$hash-1"
    echo "kind-reuse: all $slots clusters of $family are in use; waiting for $cluster"
    exec {fd}>"$dir/$cluster.lock"
    flock "$fd"
  fi
  KIND_REUSE_CLUSTER="$cluster"
  # The lock lasts as long as this shell holds descriptor $fd.

  if [ -n "$(_kind_reuse_state "$cluster")" ]; then
    _kind_reuse_stop "$cluster"
    if _kind_reuse_on_var "$cluster" '[ -d /var/lib/etcd-base ] && rm -rf /var/lib/etcd && cp -a --sparse=always /var/lib/etcd-base /var/lib/etcd' \
      && _kind_reuse_start "$cluster" >"${TMPDIR:-/tmp}/kind-reuse-$cluster.log" 2>&1; then
      echo "kind-reuse: $cluster reset to its base"
      return 0
    fi
    echo "kind-reuse: $cluster did not reset ($(tail -1 "${TMPDIR:-/tmp}/kind-reuse-$cluster.log" 2>/dev/null)); creating it again"
    kind delete cluster --name "$cluster" >/dev/null 2>&1
  fi
  "${create[@]}" --name "$cluster" >"${TMPDIR:-/tmp}/kind-$cluster.log" 2>&1 \
    || { echo "FAIL: kind create cluster"; tail -20 "${TMPDIR:-/tmp}/kind-$cluster.log"; kind delete cluster --name "$cluster" >/dev/null 2>&1; return 1; }
  # The base is saved only once every pod of it runs.
  if ! { "$@" && _kind_reuse_wait_live 0; }; then kind delete cluster --name "$cluster" >/dev/null 2>&1; return 1; fi
  # Save the base with etcd stopped, so the copy is consistent, and start
  # from it as every later run does.
  _kind_reuse_stop "$cluster" \
    && _kind_reuse_on_var "$cluster" 'rm -rf /var/lib/etcd-base && cp -a --sparse=always /var/lib/etcd /var/lib/etcd-base' \
    && _kind_reuse_start "$cluster" \
    || { echo "FAIL: saving the base of $cluster"; kind delete cluster --name "$cluster" >/dev/null 2>&1; return 1; }
  echo "kind-reuse: $cluster created with its base saved"
}

# kind_reuse_down: from the test's EXIT trap. Stops the reuse cluster, or
# deletes the throwaway one.
kind_reuse_down() {
  [ -n "${KIND_REUSE_CLUSTER:-}" ] || return 0
  if [ "${KIND_REUSE:-1}" = 0 ]; then kind delete cluster --name "$KIND_REUSE_CLUSTER" >/dev/null 2>&1
  else _kind_reuse_stop "$KIND_REUSE_CLUSTER"; fi
}
