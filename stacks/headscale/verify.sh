# shellcheck shell=bash
# Verify checks for stacks/headscale (docs/runbooks/verify-jobs.md). The floor
# covers headscale and the tailscale-subnet-router-probe Deployment (its
# tailscaled and loop containers). The probe is a Loop that runs every 6 h;
# the runner cannot exec into it, so these read its last push: it joined the
# tailnet, requested three LAN addresses through the subnet router and pushed
# the result to Pushgateway. The same run is the negative check for Device
# role grants (ADR-0059 phase 2): the role-less probe node must not reach the
# k8s API server.
VERIFY_GROUP="app"
VERIFY_NAMESPACES="headscale"
VERIFY_ALERTNAMES="^(Headscale.*|Tailscale.*)$"

verify_component() {
  check "the probe pushed within 7 h" expect_prom 'time() - max(tailscale_subnet_router_probe_last_run_timestamp{job="tailscale-subnet-router-probe"})' -lt 25200
  check "the probe sees the subnet router up" expect_prom 'min(tailscale_subnet_router_up{job="tailscale-subnet-router-probe"})' -eq 1
  check "the role-less probe node cannot reach the k8s API server" expect_prom 'max(tailscale_probe_apiserver_reachable{job="tailscale-subnet-router-probe"})' -eq 0
}
