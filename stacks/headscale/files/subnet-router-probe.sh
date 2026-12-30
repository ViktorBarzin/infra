#!/bin/sh
# Tailscale subnet-router probe: Loop task `probe` in the
# tailscale-subnet-router-probe Deployment (stacks/headscale/subnet-router-probe.tf
# says why it exists and why it is built this way). It runs in the `loop`
# container (curl image) and drives the long-running tailscaled container of
# the same pod over its socket on the shared emptyDir.
set -u
# The tailscale CLI, copied from the tailscale image by the tailscale-cli init
# container.
PATH="/tsbin:$PATH"

# tailscaled runs in userspace netstack: no NET_ADMIN, no /dev/net/tun, no host
# network. Its outbound HTTP proxy (127.0.0.1:1055) sends a request through
# the tunnel only when a peer's route covers its address; otherwise it dials
# from the pod. route_in_netmap gates every check except MGMT on that; MGMT is
# ungated, so it can pass by a direct dial.
# 127.0.0.1 not "localhost": busybox wget resolves localhost to ::1 first, and
# the proxy listens on IPv4 only -> instant "Connection refused" that looks
# exactly like a broken tunnel.

# The node stays joined between runs. `up` changes nothing when it already is;
# it uses the auth key only when tailscaled needs a login (first run, or after
# Headscale reaped the ephemeral node while tailscaled was down 30 min or
# more). --timeout keeps an unreachable Headscale from hanging the run.
tailscale up --login-server=https://headscale.viktorbarzin.me \
  --authkey="$TS_AUTHKEY" \
  --hostname=tailnet-probe \
  --accept-routes \
  --timeout=60s >/tmp/up.log 2>&1

ENROLLED=0
TS_IP="$(tailscale ip -4 2>/dev/null || true)"
case "$TS_IP" in 100.*) ENROLLED=1 ;; esac

ROUTER_UP=0
SOFIA=0
K8S=0
MGMT=0
APISERVER=unknown

# True when some peer serves route $1 as its primary route, so
# the proxy sends a request inside it through the tunnel.
route_in_netmap() {
  re=$(printf '%s' "$1" | sed 's/[.]/[.]/g')
  printf '%s' "$NETMAP" | grep -q "\"PrimaryRoutes\":\[[^]]*\"$re\""
}

if [ "$ENROLLED" = "1" ]; then
  # Liveness of the subnet router itself over the tunnel.
  if tailscale ping --c 4 --timeout=5s 100.64.0.17 2>/dev/null | grep -q '^pong'; then
    ROUTER_UP=1
  fi

  # After the ping the netmap is in. Whitespace removed, so
  # one grep can find a CIDR inside a PrimaryRoutes array.
  NETMAP="$(tailscale status --json 2>/dev/null | tr -d ' \t\n')"

  export http_proxy=http://127.0.0.1:1055
  # ANY HTTP response proves the round trip: request reached the
  # LAN host through the subnet route and the reply came back.
  # Status code is irrelevant — traefik answers a bare-IP request
  # with 502 (no matching router), which is still proof of path,
  # so grep for the status line instead of trusting wget's exit.
  if route_in_netmap 192.168.1.0/24 &&
    wget -S -q -O /dev/null --timeout=20 http://192.168.1.8:8123/ 2>&1 | grep -q 'HTTP/1'; then
    SOFIA=1
  fi
  if route_in_netmap 10.0.20.0/24 &&
    wget -S -q -O /dev/null --timeout=20 http://10.0.20.203:80/ 2>&1 | grep -q 'HTTP/1'; then
    K8S=1
  fi
  # 10.0.10.0/24 is the mgmt VLAN, where the devvm lives. It was
  # advertised and approved all along but never probed, so a
  # roaming client that could not reach it still saw a green
  # alert. Target is the devvm's ttyd (Terminal Lobby, a systemd
  # unit shipped in its package); it answers 407, which is a
  # status line and therefore proof of path. Swap the port if
  # ttyd ever moves.
  if wget -S -q -O /dev/null --timeout=20 http://10.0.10.10:7681/ 2>&1 | grep -q 'HTTP/1'; then
    MGMT=1
  fi
  # The negative check (stacks/headscale/subnet-router-probe.tf), only through
  # the tunnel. The API server answers plain HTTP on its TLS
  # port with "HTTP/1.0 400 Bad Request", so " 400 " means the
  # request reached it. Do not match 'HTTP/1' here: when the
  # tunnel drops the request, tailscaled's proxy itself answers
  # "HTTP/1.1 502 Bad Gateway".
  if route_in_netmap 10.0.20.0/24; then
    APISERVER=0
    if wget -S -q -O /dev/null --timeout=10 http://10.0.20.100:6443/ 2>&1 | grep -q ' 400 '; then
      APISERVER=1
    fi
  fi
else
  echo "NOT ENROLLED — reporting failure rather than a false green"
  cat /tmp/up.log 2>/dev/null | tail -5
fi

SUCCESS=0
if [ "$ENROLLED" = "1" ] && [ "$SOFIA" = "1" ] && [ "$K8S" = "1" ] && [ "$MGMT" = "1" ]; then
  SUCCESS=1
fi

{
  echo "# HELP tailscale_subnet_router_probe_enrolled 1 if the probe joined the tailnet (a 0 makes all other series meaningless)."
  echo "# TYPE tailscale_subnet_router_probe_enrolled gauge"
  echo "tailscale_subnet_router_probe_enrolled $ENROLLED"
  echo "# HELP tailscale_subnet_router_up 1 if the OPNsense subnet router answered a tailnet ping."
  echo "# TYPE tailscale_subnet_router_up gauge"
  echo "tailscale_subnet_router_up $ROUTER_UP"
  echo "# HELP tailscale_subnet_route_reachable 1 if an HTTP round trip through that advertised subnet route succeeded."
  echo "# TYPE tailscale_subnet_route_reachable gauge"
  echo "tailscale_subnet_route_reachable{route=\"192.168.1.0/24\",target=\"ha-sofia:8123\"} $SOFIA"
  echo "tailscale_subnet_route_reachable{route=\"10.0.20.0/24\",target=\"traefik-lb:80\"} $K8S"
  echo "tailscale_subnet_route_reachable{route=\"10.0.10.0/24\",target=\"devvm-ttyd:7681\"} $MGMT"
  if [ "$APISERVER" != "unknown" ]; then
    echo "# HELP tailscale_probe_apiserver_reachable 1 if the role-less probe node reached the k8s API server through the tunnel. Must be 0: a 1 means a Device role grant leaked. Absent when 10.0.20.0/24 was not in the netmap."
    echo "# TYPE tailscale_probe_apiserver_reachable gauge"
    echo "tailscale_probe_apiserver_reachable{target=\"k8s-master:6443\"} $APISERVER"
  fi
  echo "# HELP tailscale_subnet_router_probe_success 1 only if enrolled AND all three routes carried traffic."
  echo "# TYPE tailscale_subnet_router_probe_success gauge"
  echo "tailscale_subnet_router_probe_success $SUCCESS"
  echo "# HELP tailscale_subnet_router_probe_last_run_timestamp Unix time of the last completed probe."
  echo "# TYPE tailscale_subnet_router_probe_last_run_timestamp gauge"
  echo "tailscale_subnet_router_probe_last_run_timestamp $(date +%s)"
} > /tmp/metrics.prom

echo "enrolled=$ENROLLED ip=$TS_IP router_up=$ROUTER_UP sofia=$SOFIA k8s=$K8S mgmt=$MGMT apiserver=$APISERVER success=$SUCCESS"

# The metrics carry the verdict, so a failed check still exits 0; only a failed
# push fails the run (LoopTaskFailing). PUT, not POST: PUT replaces the whole
# group, so a series a run leaves out (apiserver when it could not be
# measured) is gone rather than keeping the previous run's value. The push
# goes straight to Pushgateway, not through tailscaled's proxy.
unset http_proxy
exec curl -sSf -m 20 -X PUT --data-binary @/tmp/metrics.prom \
  http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/tailscale-subnet-router-probe
