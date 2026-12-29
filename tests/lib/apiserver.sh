# shellcheck shell=bash
# Sourced by tests that need a Kubernetes API server but no running pods:
# RBAC, ValidatingAdmissionPolicies, CRDs, impersonation, and what the
# controllers do to objects (namespace deletion, garbage collection).
#
#   . "$HERE/tests/lib/apiserver.sh"
#   apiserver_up "$TMP" || exit 1     # sets KUBECONFIG to an admin kubeconfig
#                                     # and APISERVER_CA to the serving CA file
#   ...                               # kubectl, tofu, as on the cluster
#   apiserver_down                    # from the test's EXIT trap
#
# It runs etcd, kube-apiserver and kube-controller-manager as plain processes
# on 127.0.0.1, with etcd's data in /dev/shm. There is no node, kubelet,
# scheduler, container runtime or CNI, so a Pod is stored but never runs,
# and nothing is written to the disk. It is ready in a few seconds. It
# replaced the kind clusters these tests used until 2026-12-29: a kind node
# boots a containerd that pulls images onto the devvm's shared disk, 21 MB to
# 2.75 GB a run, and only a test that checks real pod traffic needs that.
#
# The binaries are the versions the cluster runs, downloaded once into
# ${XDG_CACHE_HOME:-~/.cache}/infra-tests and checked against the sha256
# pinned here. Bump them with the cluster: K8S_VERSION from
# `kubectl version`, ETCD_VERSION from that release's
# build/dependencies.yaml, and both sums from dl.k8s.io and etcd's SHA256SUMS.
APISERVER_K8S_VERSION="v1.35.12"
APISERVER_ETCD_VERSION="v3.6.6"
_APISERVER_SUMS="
kube-apiserver 57d75da7387441efaef8ccd590da49d15631743c194cd1898f72072260dab9a7
kube-controller-manager c2675eef59704cb567105c51c3a83299aa330578dd6a48526d5749f726e117dc
etcd-${APISERVER_ETCD_VERSION}-linux-amd64.tar.gz 887afaa4a99f22d802ccdfbe65730a5e79aa5c9ce2c8799c67e9d804c50ecedb
"
APISERVER_ADMIN_TOKEN="apiserver-test-admin"
_APISERVER_PIDS=""
_APISERVER_SHM=""

_apiserver_sum() { awk -v f="$1" '$1 == f { print $2 }' <<<"$_APISERVER_SUMS"; }

# _apiserver_fetch <url> <file> <dest>: download and check against the pin.
_apiserver_fetch() {
  local url="$1" file="$2" dest="$3"
  [ -f "$dest" ] && return 0
  curl -fsSL --retry 3 -o "$dest.part" "$url" || { echo "FAIL: cannot download $url"; return 1; }
  echo "$(_apiserver_sum "$file")  $dest.part" | sha256sum -c --quiet - \
    || { rm -f "$dest.part"; echo "FAIL: $file does not match its pinned sha256"; return 1; }
  mv "$dest.part" "$dest"
}

_apiserver_bins() {
  local dir="${XDG_CACHE_HOME:-$HOME/.cache}/infra-tests/k8s-$APISERVER_K8S_VERSION-etcd-$APISERVER_ETCD_VERSION"
  mkdir -p "$dir" || return 1
  local b
  for b in kube-apiserver kube-controller-manager; do
    _apiserver_fetch "https://dl.k8s.io/release/$APISERVER_K8S_VERSION/bin/linux/amd64/$b" "$b" "$dir/$b" || return 1
    chmod +x "$dir/$b"
  done
  if [ ! -x "$dir/etcd" ]; then
    local tgz="etcd-$APISERVER_ETCD_VERSION-linux-amd64.tar.gz"
    _apiserver_fetch "https://github.com/etcd-io/etcd/releases/download/$APISERVER_ETCD_VERSION/$tgz" "$tgz" "$dir/$tgz" || return 1
    tar -xzf "$dir/$tgz" -C "$dir" --strip-components=1 "${tgz%.tar.gz}/etcd" && rm -f "$dir/$tgz" || return 1
  fi
  echo "$dir"
}

_apiserver_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }

# apiserver_up <work dir>: starts the three processes, writes
# <work dir>/kubeconfig with the admin user (group system:masters) and exports
# KUBECONFIG, and APISERVER_CA: the file with the API server's self-signed
# serving certificate and its CA, for a client that checks TLS (Vault, a
# provider). Prints the reason and returns 1 on failure.
apiserver_up() {
  local work="$1" bins
  bins="$(_apiserver_bins)" || { echo "$bins"; return 1; }
  _APISERVER_SHM="$(mktemp -d -p /dev/shm apiserver-test.XXXXXX)" || return 1
  local pki="$_APISERVER_SHM/pki" etcd_port peer_port api_port
  mkdir -p "$pki"
  etcd_port="$(_apiserver_port)"; peer_port="$(_apiserver_port)"; api_port="$(_apiserver_port)"
  openssl genrsa -out "$pki/sa.key" 2048 2>/dev/null && openssl rsa -in "$pki/sa.key" -pubout -out "$pki/sa.pub" 2>/dev/null \
    || { echo "FAIL: openssl could not make the service account key"; return 1; }
  echo "$APISERVER_ADMIN_TOKEN,admin,admin,system:masters" >"$pki/tokens.csv"

  "$bins/etcd" --data-dir "$_APISERVER_SHM/etcd" --unsafe-no-fsync \
    --listen-client-urls "http://127.0.0.1:$etcd_port" --advertise-client-urls "http://127.0.0.1:$etcd_port" \
    --listen-peer-urls "http://127.0.0.1:$peer_port" --initial-advertise-peer-urls "http://127.0.0.1:$peer_port" \
    --initial-cluster "default=http://127.0.0.1:$peer_port" >"$work/etcd.log" 2>&1 &
  _APISERVER_PIDS="$!"

  "$bins/kube-apiserver" --etcd-servers "http://127.0.0.1:$etcd_port" \
    --bind-address 127.0.0.1 --secure-port "$api_port" --cert-dir "$pki" \
    --token-auth-file "$pki/tokens.csv" --authorization-mode RBAC \
    --service-account-issuer https://kubernetes.default.svc.cluster.local \
    --service-account-key-file "$pki/sa.pub" --service-account-signing-key-file "$pki/sa.key" \
    --service-cluster-ip-range 10.96.0.0/12 --allow-privileged=true >"$work/apiserver.log" 2>&1 &
  _APISERVER_PIDS="$_APISERVER_PIDS $!"

  export KUBECONFIG="$work/kubeconfig"
  cat >"$KUBECONFIG" <<EOF
apiVersion: v1
kind: Config
clusters:
- name: test
  cluster:
    server: https://127.0.0.1:$api_port
    insecure-skip-tls-verify: true
users:
- name: admin
  user:
    token: $APISERVER_ADMIN_TOKEN
contexts:
- name: test
  context: {cluster: test, user: admin}
current-context: test
EOF


  for _ in $(seq 1 120); do
    [ "$(kubectl get --raw /readyz 2>/dev/null)" = ok ] && break
    sleep 0.5
  done
  [ "$(kubectl get --raw /readyz 2>/dev/null)" = ok ] \
    || { echo "FAIL: kube-apiserver did not become ready"; tail -20 "$work/apiserver.log"; return 1; }
  export APISERVER_CA="$pki/apiserver.crt"

  # The controller manager runs as the admin user with the kubeconfig above:
  # it gives namespace deletion, garbage collection and the Deployment and
  # ReplicaSet controllers. Its service account token controller signs with
  # the same key.
  "$bins/kube-controller-manager" --kubeconfig "$KUBECONFIG" \
    --bind-address 127.0.0.1 --secure-port 0 --leader-elect=false \
    --service-account-private-key-file "$pki/sa.key" --use-service-account-credentials=false \
    --controllers '*,-nodeipam,-nodelifecycle,-cloud-node-lifecycle,-service-lb-controller,-route' \
    >"$work/controller-manager.log" 2>&1 &
  _APISERVER_PIDS="$_APISERVER_PIDS $!"
  for _ in $(seq 1 60); do
    kubectl get serviceaccount default -n default >/dev/null 2>&1 && return 0
    sleep 0.5
  done
  echo "FAIL: kube-controller-manager did not start"; tail -20 "$work/controller-manager.log"; return 1
}

apiserver_down() {
  # Newest first: the API server shuts down cleanly only while etcd still
  # runs, and waits for it for minutes otherwise.
  local p rev=""
  for p in $_APISERVER_PIDS; do rev="$p $rev"; done
  for p in $rev; do kill "$p" 2>/dev/null && wait "$p" 2>/dev/null; done
  _APISERVER_PIDS=""
  [ -n "$_APISERVER_SHM" ] && rm -rf "$_APISERVER_SHM"
  _APISERVER_SHM=""
}
