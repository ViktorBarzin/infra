#!/usr/bin/env bash
# Run the Sofia router resilience drill from the devvm
# (docs/runbooks/home-resilience-drill.md):
#
#   resilience-drill-ctl.sh dry-run [--case NAME]...   print every step, change nothing
#   resilience-drill-ctl.sh start [--case NAME]... [--with-reboot]
#   resilience-drill-ctl.sh wait                       until the router logs the end
#   resilience-drill-ctl.sh status
#   resilience-drill-ctl.sh collect                    fetch logs, print one table per case
#   resilience-drill-ctl.sh verify-boot                after the router-reboot case
#   resilience-drill-ctl.sh stop                       revert everything now, stop probes
#
# start copies resilience-drill.sh to the router's /tmp and the probe to the
# Proxmox host and the break-glass VM, starts the probes detached, then starts
# the drill detached on the router. Nothing it starts depends on this shell or
# on the devvm: the devvm loses the internet during an A1 cut and the router
# during homelab-gone. Results land in $OUT (one directory per run).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROUTER=${ROUTER:-root@192.168.1.1}
PVE=${PVE:-root@192.168.1.127}
BG_KEY=${BG_KEY:-$HOME/.ssh/breakglass-vm}
BG=${BG:-ubuntu@92.5.37.10}
STATE=${STATE:-$HOME/.local/state/sofia-resilience-drill}
PROBE_SECS=${PROBE_SECS:-5400}
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=8)

r() { "${SSH[@]}" "$ROUTER" "$@"; }
pve() { "${SSH[@]}" "$PVE" "$@"; }
vm() { "${SSH[@]}" -i "$BG_KEY" "$BG" "$@"; }

# Write a new file and rename it: a running drill keeps reading the old one,
# where overwriting in place would change the script under it.
push() {
	r 'cat > /tmp/sofia-drill.sh.new && chmod 755 /tmp/sofia-drill.sh.new && mv -f /tmp/sofia-drill.sh.new /tmp/sofia-drill.sh' <"$HERE/resilience-drill.sh"
}

latest() { find "$STATE" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort | tail -n 1; }

start_probes() {
	local end=$1
	pve 'cat > /tmp/sofia-drill-probe.sh.new && mv -f /tmp/sofia-drill-probe.sh.new /tmp/sofia-drill-probe.sh && mkdir -p /tmp/sofia-drill-probe' <"$HERE/resilience-drill-probe.sh"
	pve "setsid nohup sh /tmp/sofia-drill-probe.sh household $end /tmp/sofia-drill-probe/household.log </dev/null >/dev/null 2>&1 &"
	vm 'cat > /tmp/sofia-drill-probe.sh.new && chmod 755 /tmp/sofia-drill-probe.sh.new && mv -f /tmp/sofia-drill-probe.sh.new /tmp/sofia-drill-probe.sh' <"$HERE/resilience-drill-probe.sh"
	vm "sudo -u breakglass mkdir -p /tmp/sofia-drill-probe-bg && sudo -u breakglass setsid nohup sh /tmp/sofia-drill-probe.sh breakglass $end /tmp/sofia-drill-probe-bg/breakglass.log </dev/null >/dev/null 2>&1 &"
}

stop_probes() {
	pve 'touch /tmp/sofia-drill-probe/household.log.stop' || echo "warning: could not stop the PVE probe" >&2
	vm 'sudo -u breakglass touch /tmp/sofia-drill-probe-bg/breakglass.log.stop' || echo "warning: could not stop the break-glass probe" >&2
}

cmd=${1:-}
shift || true
case "$cmd" in
dry-run)
	push
	r sh /tmp/sofia-drill.sh start --dry-run "$@"
	;;
start)
	push
	# Refuse early (lock, health) before any probe starts.
	r sh /tmp/sofia-drill.sh start --dry-run "$@" >/dev/null || {
		r sh /tmp/sofia-drill.sh start --dry-run "$@" | tail -n 5
		exit 1
	}
	out="$STATE/$(date -u +%Y%m%dT%H%M%SZ)"
	mkdir -p "$out"
	end=$(($(date +%s) + PROBE_SECS))
	# Earlier probe logs belong to an earlier run.
	pve 'rm -f /tmp/sofia-drill-probe/household.log*' || true
	vm 'sudo rm -f /tmp/sofia-drill-probe-bg/breakglass.log*' || true
	start_probes "$end"
	echo "probes running until $(date -u -d "@$end" +%FT%TZ)"
	sleep 10
	r sh /tmp/sofia-drill.sh start "$@" | tee "$out/start.txt"
	echo "run directory: $out"
	;;
wait)
	# The devvm loses the router during homelab-gone; keep asking.
	deadline=$(($(date +%s) + ${WAIT_SECS:-4500}))
	while [ "$(date +%s)" -lt "$deadline" ]; do
		if line=$(r "grep -E ' - (finished|abort|deadman) ' /tmp/sofia-drill/drill.log | tail -n 1" 2>/dev/null) && [ -n "$line" ]; then
			if ! r '[ -d /tmp/sofia-drill.lock ]' 2>/dev/null; then
				echo "$line"
				exit 0
			fi
		fi
		sleep 30
	done
	echo "still running after ${WAIT_SECS:-4500} s" >&2
	exit 1
	;;
status)
	r sh /tmp/sofia-drill.sh status || true
	pve 'tail -n 4 /tmp/sofia-drill-probe/household.log' || true
	vm 'sudo tail -n 2 /tmp/sofia-drill-probe-bg/breakglass.log' || true
	;;
collect)
	out=$(latest)
	[ -n "$out" ] || {
		out="$STATE/$(date -u +%Y%m%dT%H%M%SZ)"
		mkdir -p "$out"
	}
	stop_probes
	r 'cat /tmp/sofia-drill/drill.log' >"$out/drill.log" || echo "warning: no router log (after a reboot it is gone; the NAS Log Center has the syslog copy, tag sofia-drill)" >&2
	pve 'cat /tmp/sofia-drill-probe/household.log' >"$out/household.log"
	vm 'sudo cat /tmp/sofia-drill-probe-bg/breakglass.log' >"$out/breakglass.log"
	python3 "$HERE/resilience_drill_collect.py" "$out" | tee "$out/report.txt"
	echo "logs and report: $out"
	;;
verify-boot)
	fails=0
	check() {
		local name=$1
		shift
		if out=$("$@" 2>&1); then
			echo "ok    $name: $(echo "$out" | tail -n 1)"
		else
			echo "FAIL  $name: $(echo "$out" | tail -n 1)"
			fails=$((fails + 1))
		fi
	}
	check "router up" r 'cut -d" " -f1 /proc/uptime'
	check "agh serving" r '[ "$(dig +short +time=2 +tries=1 @127.0.0.1 -p 3053 agh-watchdog.invalid)" = 127.0.0.1 ] && echo answers'
	check "agh real client ips" r 'sofia-agh-querylog limit=200 | jsonfilter -e "@.data[*].client" | sort | uniq -c | sort -rn | head -n 5 | tr "\n" " " | grep -E "192\.168\.(1|11)\.[0-9]+" '
	check "watchdog running" r 'ubus call service list "{\"name\":\"sofia-agh-watchdog\"}" | jsonfilter -e "@[\"sofia-agh-watchdog\"].instances.instance1.running" | grep -x true'
	check "no dns failover" r '[ ! -e /tmp/sofia-agh-failover ] && echo none'
	check "tailscale logged in" r 'sofia-tailscale status --json | jsonfilter -e "@.BackendState" | grep -x Running'
	check "tailscale route approved" r 'sofia-tailscale status --json | jsonfilter -e "@.Self.PrimaryRoutes[*]" | grep -x 192.168.1.0/24'
	check "kmwan both lines online" r 'grep -c ":online" /proc/gl-kmwan/config | grep -x 2'
	check "nas syslog sender" r 'pgrep -f "logread.*192.168.1.13" >/dev/null && echo running'
	check "route 10/8 via opnsense" r 'ip route show 10.0.0.0/8 | grep "via 172.31.255.2"'
	check "netsec-agh rows" bash -c 'kubectl -n netsec logs deploy/netsec-agh --since=10m | grep -E "inserted=[1-9]" | tail -n 1 | grep .'
	check "break-glass selftest" vm 'sudo -u breakglass -i breakglass-selftest --no-push'
	push
	check "drill verify" r 'sh /tmp/sofia-drill.sh verify'
	if [ "$fails" -gt 0 ]; then
		echo "verify-boot: $fails check(s) failed"
		exit 1
	fi
	echo "verify-boot: all checks passed"
	;;
stop)
	push
	r sh /tmp/sofia-drill.sh stop || echo "warning: router unreachable; its own timers and dead-man still revert" >&2
	stop_probes
	;;
*)
	sed -n '2,13p' "$0" >&2
	exit 2
	;;
esac
