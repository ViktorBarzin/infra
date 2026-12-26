#!/usr/bin/env bash
# Run the Sofia router resilience drill (docs/runbooks/home-resilience-drill.md):
#
#   resilience-drill-ctl.sh dry-run [--case NAME]...   print every step, change nothing
#   resilience-drill-ctl.sh start [--case NAME]... [--with-reboot]
#   resilience-drill-ctl.sh wait                       until the router logs the end
#   resilience-drill-ctl.sh status
#   resilience-drill-ctl.sh collect                    fetch logs, print one table per case
#   resilience-drill-ctl.sh verify-boot                after the router-reboot case
#   resilience-drill-ctl.sh stop                       revert everything now, stop probes
#   resilience-drill-ctl.sh run-all [--dry-run] [--case NAME]... [--with-reboot]
#   resilience-drill-ctl.sh launch [--at 'YYYY-MM-DD HH:MM:SS UTC'] [run-all options]
#   resilience-drill-ctl.sh probe-pve [stop]           devvm only: the household probe
#   resilience-drill-ctl.sh collect-vm                 devvm only: fetch the VM's last run
#
# It runs on the break-glass VM as user breakglass (DRILL_HOST=breakglass,
# the default for that user) or on the devvm (DRILL_HOST=devvm). Drive the
# drill from the VM: it keeps its own internet in every case, where the devvm
# loses the internet during an A1 cut and the router during homelab-gone. On
# the VM the router is the ssh alias "router" over the tailnet, the
# break-glass probe runs locally, and the Proxmox host is never touched: start
# the household probe there from the devvm with probe-pve, so the VM does not
# use its root key on the Proxmox host.
#
# run-all is the whole drill in one command: start, wait, collect, then, only
# if every revert verified and --with-reboot is given, the router-reboot case,
# the wait for the router to answer again, verify-boot and a second collect.
# launch starts run-all as a transient systemd unit, so it outlives the SSH
# session that started it. Results land in $STATE (one directory per run).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SELF="$HERE/$(basename "$0")"
if [ -z "${DRILL_HOST:-}" ]; then
	if [ "$(id -un)" = breakglass ]; then DRILL_HOST=breakglass; else DRILL_HOST=devvm; fi
fi
case "$DRILL_HOST" in
breakglass) ROUTER=${ROUTER:-router} ;;
devvm) ROUTER=${ROUTER:-root@192.168.1.1} ;;
*)
	echo "DRILL_HOST must be devvm or breakglass" >&2
	exit 2
	;;
esac
PVE=${PVE:-root@192.168.1.127}
BG_KEY=${BG_KEY:-$HOME/.ssh/breakglass-vm}
BG=${BG:-breakglass@92.5.37.10}
STATE=${STATE:-$HOME/.local/state/sofia-resilience-drill}
# The VM's $STATE, for collect-vm.
VM_STATE=${VM_STATE:-/home/breakglass/.local/state/sofia-resilience-drill}
PROBE_SECS=${PROBE_SECS:-5400}
# Waits, in seconds; the tests shorten them.
POLL=${POLL:-30}
PROBE_LEAD=${PROBE_LEAD:-10}
DRY_PROBE_SECS=${DRY_PROBE_SECS:-20}
REBOOT_WAIT=${REBOOT_WAIT:-900}
BOOT_SETTLE=${BOOT_SETTLE:-90}
BOOT_RETRY=${BOOT_RETRY:-120}
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=8)

PVE_LOG=/tmp/sofia-drill-probe/household.log
BG_DIR=${BG_DIR:-/tmp/sofia-drill-probe-bg}
BG_LOG=$BG_DIR/breakglass.log

r() { "${SSH[@]}" "$ROUTER" "$@"; }
pve() { "${SSH[@]}" "$PVE" "$@"; }
vm() { "${SSH[@]}" -i "$BG_KEY" "$BG" "$@"; }
# bgsh CMD: run a shell command as user breakglass on the VM.
bgsh() { if [ "$DRILL_HOST" = breakglass ]; then bash -c "$1"; else vm "$1"; fi; }
devvm_only() { [ "$DRILL_HOST" = devvm ] || {
	echo "$1 runs from the devvm (it needs the Proxmox host or the cluster)" >&2
	exit 2
}; }
stamp() { date -u '+%s %Y-%m-%dT%H:%M:%SZ'; }

# Write a new file and rename it: a running drill keeps reading the old one,
# where overwriting in place would change the script under it.
push() {
	r 'cat > /tmp/sofia-drill.sh.new && chmod 755 /tmp/sofia-drill.sh.new && mv -f /tmp/sofia-drill.sh.new /tmp/sofia-drill.sh' <"$HERE/resilience-drill.sh"
}

latest() { find "$STATE" -mindepth 1 -maxdepth 1 -type d -name '2*' 2>/dev/null | sort | tail -n 1; }

# Each start replaces a probe still running from an earlier run. The bracket
# keeps pkill from matching the shell that runs it.
start_pve_probe() {
	pve "pkill -f '/tmp/[s]ofia-drill-probe.sh household'; mkdir -p ${PVE_LOG%/*} && cat > /tmp/sofia-drill-probe.sh.new && mv -f /tmp/sofia-drill-probe.sh.new /tmp/sofia-drill-probe.sh && rm -f $PVE_LOG $PVE_LOG.stop" <"$HERE/resilience-drill-probe.sh"
	pve "setsid nohup sh /tmp/sofia-drill-probe.sh household $1 $PVE_LOG </dev/null >/dev/null 2>&1 &"
}

start_bg_probe() {
	bgsh "pkill -f '$BG_DIR/[p]robe.sh breakglass'; mkdir -p $BG_DIR && cat > $BG_DIR/probe.sh.new && mv -f $BG_DIR/probe.sh.new $BG_DIR/probe.sh && rm -f $BG_LOG $BG_LOG.stop" <"$HERE/resilience-drill-probe.sh"
	bgsh "setsid nohup sh $BG_DIR/probe.sh breakglass $1 $BG_LOG </dev/null >/dev/null 2>&1 &"
}

stop_probes() {
	if [ "$DRILL_HOST" = devvm ]; then
		pve "touch $PVE_LOG.stop" || echo "warning: could not stop the PVE probe" >&2
	fi
	bgsh "touch $BG_LOG.stop" || echo "warning: could not stop the break-glass probe" >&2
}

# precheck ARGS: the router's own refusal (lock, health) before any probe starts.
precheck() {
	r sh /tmp/sofia-drill.sh start --dry-run "$@" >/dev/null || {
		r sh /tmp/sofia-drill.sh start --dry-run "$@" | tail -n 5
		return 1
	}
}

# wait_end: until the router logs the end of the run and drops its lock.
wait_end() {
	local deadline line
	deadline=$(($(date +%s) + ${WAIT_SECS:-4500}))
	while [ "$(date +%s)" -lt "$deadline" ]; do
		if line=$(r "grep -E ' - (finished|abort|deadman) ' /tmp/sofia-drill/drill.log | tail -n 1" 2>/dev/null) && [ -n "$line" ]; then
			if ! r '[ -d /tmp/sofia-drill.lock ]' 2>/dev/null; then
				echo "$line"
				return 0
			fi
		fi
		sleep "$POLL"
	done
	echo "still running after ${WAIT_SECS:-4500} s" >&2
	return 1
}

report() { python3 "$HERE/resilience_drill_collect.py" "$1" | tee "$1/report.txt" || true; }

# fetch DIR: the router log and the probe logs this host can reach, then the report.
fetch() {
	local out=$1
	r 'cat /tmp/sofia-drill/drill.log' >"$out/drill.log" || echo "warning: no router log (after a reboot it is gone; the NAS Log Center has the syslog copy, tag sofia-drill)" >&2
	if [ "$DRILL_HOST" = devvm ]; then
		pve "cat $PVE_LOG" >"$out/household.log" || echo "warning: no household probe log" >&2
	fi
	bgsh "cat $BG_LOG" >"$out/breakglass.log" || echo "warning: no break-glass probe log" >&2
	report "$out"
}

verify_boot() {
	local fails=0
	check() {
		local name=$1 res
		shift
		if res=$("$@" 2>&1); then
			echo "ok    $name: $(echo "$res" | tail -n 1)"
		else
			echo "FAIL  $name: $(echo "$res" | tail -n 1)"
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
	if [ "$DRILL_HOST" = devvm ]; then
		check "netsec-agh rows" bash -c 'kubectl -n netsec logs deploy/netsec-agh --since=10m | grep -E "inserted=[1-9]" | tail -n 1 | grep .'
	else
		echo "skip  netsec-agh rows: needs the cluster; run verify-boot from the devvm"
	fi
	check "break-glass selftest" bgsh 'bash -lc "breakglass-selftest --no-push"'
	push
	check "drill verify" r 'sh /tmp/sofia-drill.sh verify'
	if [ "$fails" -gt 0 ]; then
		echo "verify-boot: $fails check(s) failed"
		return 1
	fi
	echo "verify-boot: all checks passed"
}

# reboot_phase DIR: the router-reboot case, from the start to verify-boot.
# Its drill.log holds the router's apply line, kept before the reboot empties
# /tmp, and this host's down and back times, so the collector can cut the
# probe logs to the reboot.
reboot_phase() {
	local out=$1 deadline t0 res line="" t_down="" t_back=""
	push
	r sh /tmp/sofia-drill.sh start --case router-reboot --with-reboot | tee "$out/start.txt" || return 1
	t0=$(date +%s)
	deadline=$((t0 + 300))
	while [ "$(date +%s)" -lt "$deadline" ]; do
		if res=$(r "grep ' router-reboot apply' /tmp/sofia-drill/drill.log || true" 2>/dev/null); then
			if [ -n "$res" ]; then
				line=$res
				break
			fi
		else
			t_down=$(date +%s)
			break
		fi
		sleep 2
	done
	if [ -n "$line" ]; then
		echo "$line" >"$out/drill.log"
	else
		echo "$(stamp) router-reboot apply source=ctl-first-failed-ssh" >"$out/drill.log"
	fi
	while [ -z "$t_down" ] && [ "$(date +%s)" -lt "$deadline" ]; do
		r true 2>/dev/null || t_down=$(date +%s)
		[ -n "$t_down" ] || sleep 2
	done
	if [ -z "$t_down" ]; then
		echo "$(stamp) router-reboot abort reason=router-never-went-down" | tee -a "$out/drill.log"
		return 1
	fi
	echo "$(stamp) router-reboot down" >>"$out/drill.log"
	deadline=$((t_down + REBOOT_WAIT))
	while [ "$(date +%s)" -lt "$deadline" ]; do
		if r true 2>/dev/null; then
			t_back=$(date +%s)
			break
		fi
		sleep 5
	done
	if [ -z "$t_back" ]; then
		echo "$(stamp) router-reboot abort reason=no-answer-after-${REBOOT_WAIT}s" | tee -a "$out/drill.log"
		return 1
	fi
	echo "$(stamp) router-reboot back secs=$((t_back - t_down))" | tee -a "$out/drill.log"
	sleep "$BOOT_SETTLE"
	if verify_boot >"$out/verify-boot.txt" 2>&1; then
		cat "$out/verify-boot.txt"
		return 0
	fi
	cat "$out/verify-boot.txt"
	echo "retrying verify-boot in $BOOT_RETRY s"
	sleep "$BOOT_RETRY"
	verify_boot 2>&1 | tee -a "$out/verify-boot.txt"
}

# The whole drill. Exit 0 only when every case reverted and, with
# --with-reboot, the router came back and verify-boot passed.
run_all() {
	local dry=0 reboot=0 args=() run main_end rc=0 rb=skipped
	while [ $# -gt 0 ]; do
		case "$1" in
		--dry-run) dry=1 ;;
		--with-reboot) reboot=1 ;;
		--case)
			args+=(--case "$2")
			shift
			;;
		*)
			echo "unknown option $1" >&2
			return 2
			;;
		esac
		shift
	done
	mkdir -p "$STATE"
	# One run at a time on this host; the router's own lock covers the rest.
	exec 9>"$STATE/run-all.lock"
	flock -n 9 || {
		echo "refused: another run-all holds $STATE/run-all.lock" >&2
		return 1
	}
	run="$STATE/$(date -u +%Y%m%dT%H%M%SZ)"
	mkdir -p "$run/main"
	exec > >(tee -a "$run/run-all.log") 2>&1
	echo "$(stamp) run-all host=$DRILL_HOST router=$ROUTER dry=$dry reboot=$reboot dir=$run"
	push
	if [ "$dry" = 1 ]; then
		r sh /tmp/sofia-drill.sh start --dry-run "${args[@]}" | tee "$run/main/plan.txt"
		[ "$reboot" = 0 ] || r sh /tmp/sofia-drill.sh start --dry-run --case router-reboot --with-reboot | tee "$run/reboot-plan.txt"
		echo "then: wait (poll every $POLL s), collect; reboot only if the drill log says 'finished rc=0'; wait up to $REBOOT_WAIT s for the router; verify-boot after $BOOT_SETTLE s"
		echo "break-glass probe for $DRY_PROBE_SECS s:"
		start_bg_probe $(($(date +%s) + DRY_PROBE_SECS))
		sleep $((DRY_PROBE_SECS + 6))
		bgsh "cat $BG_LOG" | tee "$run/main/breakglass.log"
		grep -q ' ssh-router ok ' "$run/main/breakglass.log" || rc=1
		grep -q 'health now: ok' "$run/main/plan.txt" || rc=1
		echo "$(stamp) dry-run rc=$rc dir=$run" | tee "$run/RESULT" >>"$STATE/runs.log"
		return "$rc"
	fi
	precheck "${args[@]}" || {
		echo "$(stamp) refused-before-start rc=1 dir=$run" | tee "$run/RESULT" >>"$STATE/runs.log"
		return 1
	}
	start_bg_probe $(($(date +%s) + PROBE_SECS))
	sleep "$PROBE_LEAD"
	r sh /tmp/sofia-drill.sh start "${args[@]}" | tee "$run/main/start.txt" || rc=1
	if [ "$rc" = 0 ]; then
		main_end=$(wait_end) || rc=1
		echo "$main_end"
	fi
	fetch "$run/main"
	cp "$run/main/breakglass.log" "$run/main/breakglass.log.at-collect" 2>/dev/null || true
	# A refused start leaves the previous run's log on the router: only this
	# run's own clean finish lets the reboot go ahead.
	if [ "$rc" != 0 ] || ! grep -qE ' - finished rc=0$' "$run/main/drill.log"; then
		rc=1
		[ "$reboot" = 0 ] || echo "no reboot: the run did not end with every revert verified ('finished rc=0')"
	elif [ "$reboot" = 1 ]; then
		mkdir -p "$run/reboot"
		if reboot_phase "$run/reboot"; then rb=ok; else
			rb=failed
			rc=1
		fi
		bgsh "cat $BG_LOG" >"$run/reboot/breakglass.log" || true
		report "$run/reboot"
	fi
	stop_probes
	echo "$(stamp) rc=$rc main=$(grep -oE ' - (finished|abort|deadman) .*' "$run/main/drill.log" | tail -n 1 | sed 's/^ - //; s/ /:/g') reboot=$rb dir=$run" | tee "$run/RESULT" >>"$STATE/runs.log"
	return "$rc"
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
	precheck "$@" || exit 1
	out="$STATE/$(date -u +%Y%m%dT%H%M%SZ)"
	mkdir -p "$out"
	end=$(($(date +%s) + PROBE_SECS))
	if [ "$DRILL_HOST" = devvm ]; then start_pve_probe "$end"; fi
	start_bg_probe "$end"
	echo "probes running until $(date -u -d "@$end" +%FT%TZ)"
	sleep "$PROBE_LEAD"
	r sh /tmp/sofia-drill.sh start "$@" | tee "$out/start.txt"
	echo "run directory: $out"
	;;
wait)
	# The devvm loses the router during homelab-gone; keep asking.
	wait_end
	;;
status)
	r sh /tmp/sofia-drill.sh status || true
	if [ "$DRILL_HOST" = devvm ]; then pve "tail -n 4 $PVE_LOG" || true; fi
	bgsh "tail -n 2 $BG_LOG" || true
	;;
collect)
	out=$(latest)
	[ -n "$out" ] || {
		out="$STATE/$(date -u +%Y%m%dT%H%M%SZ)"
		mkdir -p "$out"
	}
	stop_probes
	fetch "$out"
	echo "logs and report: $out"
	;;
verify-boot)
	verify_boot
	;;
stop)
	push
	r sh /tmp/sofia-drill.sh stop || echo "warning: router unreachable; its own timers and dead-man still revert" >&2
	stop_probes
	;;
run-all)
	run_all "$@"
	;;
launch)
	[ "$DRILL_HOST" = breakglass ] || {
		echo "launch runs on the break-glass VM" >&2
		exit 2
	}
	at=
	args=()
	while [ $# -gt 0 ]; do
		if [ "$1" = --at ]; then
			at=$2
			shift
		else
			args+=("$1")
		fi
		shift
	done
	unit=sofia-drill-$(date -u +%Y%m%dT%H%M%SZ)
	opts=(--uid="$(id -un)" --gid="$(id -gn)" --unit="$unit" -p WorkingDirectory="$HOME" --setenv=DRILL_HOST=breakglass --setenv=STATE="$STATE")
	[ -z "$at" ] || opts+=(--on-calendar="$at" --timer-property=AccuracySec=1s)
	sudo systemd-run "${opts[@]}" "$SELF" run-all "${args[@]}"
	echo "unit $unit; follow: journalctl -u $unit -f; one line per run: $STATE/runs.log"
	;;
probe-pve)
	devvm_only probe-pve
	if [ "${1:-}" = stop ]; then
		pve "touch $PVE_LOG.stop"
		exit 0
	fi
	end=$(($(date +%s) + PROBE_SECS))
	start_pve_probe "$end"
	sleep 5
	pve "tail -n 4 $PVE_LOG"
	echo "household probe on $PVE running until $(date -u -d "@$end" +%FT%TZ); stop early: $0 probe-pve stop"
	;;
collect-vm)
	devvm_only collect-vm
	name=$(vm "ls -1 $VM_STATE | grep -E '^2[0-9]{7}T' | tail -n 1")
	[ -n "$name" ] || {
		echo "no run on the VM under $VM_STATE" >&2
		exit 1
	}
	mkdir -p "$STATE"
	vm "tar -C $VM_STATE -cf - $name" | tar -C "$STATE" -xf -
	pve "touch $PVE_LOG.stop" || true
	sleep 3
	pve "cat $PVE_LOG" >"$STATE/$name/household.log" || echo "warning: no household probe log on $PVE" >&2
	cat "$STATE/$name/RESULT" 2>/dev/null || echo "no RESULT: the run has not finished"
	for d in "$STATE/$name"/main "$STATE/$name"/reboot; do
		[ -d "$d" ] || continue
		cp "$STATE/$name/household.log" "$d/household.log"
		echo
		echo "# ${d##*/}"
		report "$d"
	done
	echo "logs and reports: $STATE/$name"
	;;
*)
	sed -n '2,15p' "$0" >&2
	exit 2
	;;
esac
