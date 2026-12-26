#!/bin/sh
# Resilience drill for the Sofia home router (docs/runbooks/home-resilience-drill.md).
#
# Runs ON the router (busybox ash), detached from any SSH session, because the
# devvm loses the router or the internet in some cases. Each case breaks one
# thing for a fixed time, measures how the house copes, puts it back and checks
# that it is back. Every change is runtime only (kmwan force_dead, iptables
# rules in our own chain, kill -9), never uci commit, so a reboot also undoes
# it. Three layers put things back:
#   1. the drill itself, at the end of each case;
#   2. a detached timer per case, armed BEFORE the change, which reverts that
#      case GRACE seconds after its planned end if the drill has not;
#   3. a detached dead-man, armed before the first case, which reverts every
#      case still applied at the end of the planned run.
# After each case the drill checks the revert and stops the run if it failed.
#
# Cases: a1-cut, homelab-gone, both, agh-crashloop, router-reboot (only with
# --with-reboot, always last). Usage (the ctl script copies this file to
# /tmp/sofia-drill.sh on the router):
#   sofia-drill.sh start [--dry-run] [--case NAME]... [--with-reboot]
#   sofia-drill.sh status | verify | revert-all | stop
# Log: /tmp/sofia-drill/drill.log (RAM) and syslog tag sofia-drill (reaches
# the NAS Log Center and Loki). Every setting can be set from the environment
# (the tests in sofia_resilience_drill_test.py do).

SELF=$(readlink -f "$0")
D=${DRILL_DIR:-/tmp/sofia-drill}
LOG=$D/drill.log
LOCK=${DRILL_LOCK:-/tmp/sofia-drill.lock}
PROVLOCK=${PROVLOCK:-/tmp/provision.lock}
AGH_MARK=${AGH_MARK:-/tmp/sofia-agh-failover}
KMWAN=${KMWAN:-/proc/gl-kmwan/config}
KMWAN_LIB=${KMWAN_LIB:-/lib/functions/kmwan.sh}
TAG=sofia-drill
CHAIN=sofia_drill_hl
# Case lengths and waits, in seconds.
A1_SECS=${A1_SECS:-120}
HL_SECS=${HL_SECS:-180}
BOTH_SECS=${BOTH_SECS:-120}
BASELINE=${BASELINE:-30}
SETTLE=${SETTLE:-60}
GRACE=${GRACE:-60}
RECOVER_WAIT=${RECOVER_WAIT:-120}
KILL_PHASE=${KILL_PHASE:-120}
FAILOVER_WAIT=${FAILOVER_WAIT:-90}
FAILBACK_WAIT=${FAILBACK_WAIT:-240}
# CI's hourly router-provision run starts at :17 UTC and can reload the
# firewall and dnsmasq; no case may overlap minutes :12 to :25.
QUIET_FROM=${QUIET_FROM:-720}
QUIET_TO=${QUIET_TO:-1560}
DRY=0

now() { date +%s; }

log() {
	stamp=$(date -u '+%s %Y-%m-%dT%H:%M:%SZ')
	mkdir -p "$D"
	echo "$stamp $*" >>"$LOG"
	logger -t "$TAG" "$*"
	[ "$DRY" = 1 ] || [ -n "${QUIET:-}" ] || echo "$stamp $*"
}

# say: what a dry run prints instead of doing.
say() { echo "  [dry-run] $*"; }

ipt() { iptables -w 5 "$@"; }

# GL's own helpers, the way the 2026-12-26 failover tests cut A1.
kmwan_op() { sh -c ". '$KMWAN_LIB' && $1 wan"; }

kmwan_state() { tr '\n' ' ' <"$KMWAN" 2>/dev/null; }
kmwan_is() { grep -q "^$1:$2" "$KMWAN" 2>/dev/null; }

agh_running() {
	[ "$(ubus call service list '{"name":"adguardhome"}' 2>/dev/null | jsonfilter -q -e '@.adguardhome.instances.instance1.running')" = true ]
}
agh_pid() {
	ubus call service list '{"name":"adguardhome"}' 2>/dev/null | jsonfilter -q -e '@.adguardhome.instances.instance1.pid'
}
agh_answers() {
	[ "$(dig +short +time=2 +tries=1 @127.0.0.1 -p 3053 agh-watchdog.invalid 2>/dev/null)" = 127.0.0.1 ]
}
set_agh_true() {
	ubus call gl-session call '{"module":"adguardhome","func":"set_config","params":{"enabled":true,"dns_enabled":true}}' >/dev/null
}

# Minimum length of each case in the worst case, for the quiet-window check
# and the dead-man: change + revert wait + settle (+ kill and failover phases).
case_max() {
	case "$1" in
	a1-cut) echo $((A1_SECS + RECOVER_WAIT + SETTLE)) ;;
	homelab-gone) echo $((HL_SECS + RECOVER_WAIT + SETTLE)) ;;
	both) echo $((BOTH_SECS + RECOVER_WAIT + SETTLE)) ;;
	agh-crashloop) echo $((KILL_PHASE + FAILOVER_WAIT + FAILBACK_WAIT + RECOVER_WAIT + SETTLE)) ;;
	router-reboot) echo 30 ;;
	esac
}

# Seconds to wait before a span of LEN seconds starting at T stays clear of
# the quiet window in this hour and the next; 0 if it is clear now.
quiet_wait() {
	t=$1 len=$2
	s=$((t % 3600))
	e=$((s + len))
	if { [ "$s" -lt "$QUIET_TO" ] && [ "$e" -ge "$QUIET_FROM" ]; } ||
		{ [ "$e" -ge $((QUIET_FROM + 3600)) ]; }; then
		if [ "$s" -lt "$QUIET_TO" ]; then
			echo $((QUIET_TO - s + 60))
		else
			echo $((3600 - s + QUIET_TO + 60))
		fi
		return
	fi
	echo 0
}

# ---------------------------------------------------------------- changes --
# Each apply_* writes $D/applied.<what> BEFORE the change, so every revert
# knows what to undo. Each revert_* is a no-op when nothing is applied.

apply_a1() {
	if [ "$DRY" = 1 ]; then
		say "apply: . $KMWAN_LIB; force_dead wan   (kmwan marks A1 dead; household moves to secondwan)"
		say "revert: . $KMWAN_LIB; restore_detect wan"
		return
	fi
	touch "$D/applied.a1"
	kmwan_op force_dead
}

revert_a1() {
	[ -e "$D/applied.a1" ] || return 0
	kmwan_op restore_detect
	rm -f "$D/applied.a1"
	log "${CASE:--}" revert what=a1
}

hl_rules() {
	ipt -N "$CHAIN" 2>/dev/null
	ipt -F "$CHAIN"
	# OPNsense (transit 172.31.255.2) and everything behind it, both ways.
	ipt -A "$CHAIN" -s 172.31.255.2 -j DROP
	ipt -A "$CHAIN" -d 172.31.255.2 -j DROP
	ipt -A "$CHAIN" -s 10.0.0.0/8 -j DROP
	ipt -A "$CHAIN" -d 10.0.0.0/8 -j DROP
}

hl_jumps() {
	# FORWARD: household <-> homelab. INPUT: replies to the router's own
	# traffic (AGH to Technitium 10.0.20.201, bans mirror, syslog) are dropped
	# silently, as when the R730 is off. Not OUTPUT: a DROP there fails at
	# once with EPERM, which would make AGH fall back faster than for real.
	ipt -C FORWARD -j "$CHAIN" 2>/dev/null || ipt -I FORWARD 1 -j "$CHAIN"
	ipt -C INPUT -j "$CHAIN" 2>/dev/null || ipt -I INPUT 1 -j "$CHAIN"
}

apply_hl() {
	if [ "$DRY" = 1 ]; then
		say "apply: iptables -N $CHAIN; DROP -s/-d 172.31.255.2 and -s/-d 10.0.0.0/8; -I FORWARD 1 and -I INPUT 1 -j $CHAIN"
		say "apply: conntrack -D for 172.31.255.2 and 10.0.0.0/8 (hardware NAT keeps established flows past the rules)"
		say "during: re-insert the jumps each second if a firewall reload removed them"
		say "revert: iptables -D FORWARD/INPUT -j $CHAIN; -F and -X $CHAIN"
		return
	fi
	touch "$D/applied.hl"
	hl_rules
	hl_jumps
	conntrack -D -s 172.31.255.2 >/dev/null 2>&1
	conntrack -D -d 172.31.255.2 >/dev/null 2>&1
	conntrack -D -s 10.0.0.0 --mask-src 255.0.0.0 >/dev/null 2>&1
	conntrack -D -d 10.0.0.0 --mask-dst 255.0.0.0 >/dev/null 2>&1
}

# A firewall reload (GL does them on WAN and AdGuard Home events) drops
# rules it does not own; put ours back while the case runs.
reassert_hl() {
	[ -e "$D/applied.hl" ] && [ ! -e "$D/abort" ] || return 0
	if ! ipt -C FORWARD -j "$CHAIN" 2>/dev/null || ! ipt -C INPUT -j "$CHAIN" 2>/dev/null; then
		ipt -S "$CHAIN" 2>/dev/null | grep -q 10.0.0.0/8 || hl_rules
		hl_jumps
		log "$CASE" reasserted what=homelab-rules
	fi
}

revert_hl() {
	# Unconditional: our chain name is ours alone.
	while ipt -D FORWARD -j "$CHAIN" 2>/dev/null; do :; done
	while ipt -D INPUT -j "$CHAIN" 2>/dev/null; do :; done
	ipt -F "$CHAIN" 2>/dev/null
	ipt -X "$CHAIN" 2>/dev/null
	if [ -e "$D/applied.hl" ]; then
		rm -f "$D/applied.hl"
		log "${CASE:--}" revert what=homelab-rules
	fi
}

# AdGuard Home back through GL's own path: set_config when the watchdog (or
# anything) turned it off, else a service restart, which re-arms procd after
# it gave up on a crash loop.
revert_agh() {
	[ -e "$D/applied.agh" ] || return 0
	if [ -e "$AGH_MARK" ] || [ "$(uci -q get adguardhome.config.enabled)" != 1 ]; then
		set_agh_true
		log "${CASE:--}" revert what=agh via=set_config
		# The watchdog sees AGH on and clears its marker within one step.
		i=0
		while [ -e "$AGH_MARK" ] && [ $i -lt 30 ]; do sleep 1; i=$((i + 1)); done
		[ -e "$AGH_MARK" ] && rm -f "$AGH_MARK" && log "${CASE:--}" revert what=agh-mark removed=by-drill
	elif ! agh_running; then
		/etc/init.d/adguardhome restart
		log "${CASE:--}" revert what=agh via=init-restart
	fi
	rm -f "$D/applied.agh"
}

revert_all() {
	revert_hl
	revert_a1
	revert_agh
}

# ----------------------------------------------------------------- verify --
# Prints each problem; status 0 when the router is back to normal:
# A1 online in kmwan and the default route on it, no drill rules, AdGuard Home
# on, running and answering, its redirect in place, the watchdog running, no
# failover marker and nothing marked applied.
problems() {
	p=
	kmwan_is wan online || p="$p kmwan-wan-not-online"
	r=$(ip route show default 2>/dev/null | head -1)
	case "$r" in *"dev eth2"*) ;; *) p="$p default-route-not-eth2" ;; esac
	case "$r" in *dead* | *linkdown*) p="$p default-route-dead" ;; esac
	iptables-save 2>/dev/null | grep -q "$CHAIN" && p="$p drill-rules-left"
	[ "$(uci -q get adguardhome.config.enabled)$(uci -q get adguardhome.config.dns_enabled)" = 11 ] || p="$p agh-off-in-uci"
	agh_running || p="$p agh-not-running"
	agh_answers || p="$p agh-not-answering"
	iptables -w 5 -t nat -S adg_redirect >/dev/null 2>&1 || p="$p agh-redirect-missing"
	[ "$(ubus call service list '{"name":"sofia-agh-watchdog"}' 2>/dev/null | jsonfilter -q -e '@["sofia-agh-watchdog"].instances.instance1.running')" = true ] || p="$p watchdog-not-running"
	[ ! -e "$AGH_MARK" ] || p="$p agh-failover-marker"
	ls "$D"/applied.* >/dev/null 2>&1 && p="$p drill-applied-markers"
	echo "$p"
	[ -z "$p" ]
}

# Wait up to RECOVER_WAIT seconds for problems() to clear; log the result.
verify_case() {
	t0=$(now)
	while :; do
		p=$(problems)
		if [ -z "$p" ]; then
			log "$CASE" verify result=ok secs=$(($(now) - t0))
			return 0
		fi
		[ $(($(now) - t0)) -ge "$RECOVER_WAIT" ] && break
		sleep 2
	done
	log "$CASE" verify result=fail secs=$(($(now) - t0)) problems="$(echo "$p" | tr ' ' ,)"
	return 1
}

# ----------------------------------------------------------------- timers --
# Detached with start-stop-daemon -b (setsid, stdio to /dev/null), so neither
# an SSH logout nor the drill's own death stops them.
spawn() {
	name=$1
	shift
	start-stop-daemon -S -b -m -p "$D/$name.pid" -x /bin/sh -- "$SELF" "$@"
}

cancel() {
	[ -f "$D/$1.pid" ] && kill "$(cat "$D/$1.pid")" 2>/dev/null
	rm -f "$D/$1.pid"
}

sleep_until() {
	while [ "$(now)" -lt "$1" ]; do sleep 2; done
}

timer_main() {
	# revert-at EPOCH CASE
	sleep_until "$1"
	CASE=$2
	touch "$D/abort"
	log "$CASE" timer-fired
	revert_all
	verify_case || true
	rm -f "$D/timer.$CASE.pid"
}

deadman_main() {
	sleep_until "$1"
	CASE=-
	touch "$D/abort"
	log - deadman fired
	revert_all
	verify_case || true
	release_provlock
	rm -f "$D/deadman.pid"
	# The drill is dead or stuck past its plan; let a new one start.
	pid=$(cat "$LOCK/pid" 2>/dev/null)
	if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then rm -rf "$LOCK"; fi
}

# Hold provision.sh's own lock while cases run, so a CI run after a push
# skips instead of resetting the firewall mid-case. provision.sh removes a
# lock older than 15 minutes, so keep it fresh.
take_provlock() {
	i=0
	while ! mkdir "$PROVLOCK" 2>/dev/null; do
		[ $i -eq 0 ] && log - wait reason=provision-running
		i=$((i + 5))
		[ $i -ge 600 ] && return 1
		sleep 5
	done
	touch "$D/provlock.ours"
}
keep_provlock() { [ -e "$D/provlock.ours" ] && touch "$PROVLOCK"; }
release_provlock() {
	[ -e "$D/provlock.ours" ] || return 0
	rmdir "$PROVLOCK" 2>/dev/null
	rm -f "$D/provlock.ours"
}

# ------------------------------------------------------------------ cases --
aborted() { [ -e "$D/abort" ]; }

# Hold for SECS, polling every second: log kmwan changes, keep the homelab
# rules in, keep provision's lock fresh. Returns 1 if a timer aborted the run.
hold() {
	until_t=$(($(now) + $1))
	last=${KM_BEFORE:-$(kmwan_state)}
	while [ "$(now)" -lt "$until_t" ]; do
		aborted && return 1
		reassert_hl
		keep_provlock
		k=$(kmwan_state)
		if [ "$k" != "$last" ]; then
			log "$CASE" kmwan state="$(echo "$k" | tr ' ' ,)"
			last=$k
			if [ -z "${FAILED_OVER:-}" ] && ! kmwan_is wan online; then
				FAILED_OVER=1
				log "$CASE" failover secs=$(($(now) - T_APPLY)) what=kmwan-wan-offline
			fi
		fi
		sleep 1
	done
}

# Wait for kmwan to report A1 online again after the revert.
await_a1() {
	t0=$(now)
	while [ $(($(now) - t0)) -lt "$RECOVER_WAIT" ]; do
		if kmwan_is wan online; then
			log "$CASE" recovered secs=$(($(now) - t0)) what=kmwan-wan-online
			return 0
		fi
		keep_provlock
		sleep 1
	done
}

run_timed() {
	# run_timed CASE SECS APPLY... : the shared shape of the first three cases.
	CASE=$1 secs=$2
	shift 2
	if [ "$DRY" = 1 ]; then
		echo "case $CASE: $secs s"
		case "$*" in *apply_a1*) say "check: kmwan secondwan online (else skip: the house would have no internet)" ;; esac
		say "arm: timer reverts $CASE at apply + $((secs + GRACE)) s"
		for a in "$@"; do "$a"; done
		say "hold $secs s, logging kmwan changes"
		say "revert, then verify (up to $RECOVER_WAIT s), then settle $SETTLE s"
		return 0
	fi
	case "$*" in *apply_a1*)
		if ! kmwan_is secondwan online; then
			log "$CASE" skip reason=secondwan-not-online
			return 0
		fi
		;;
	esac
	T_APPLY=$(now)
	FAILED_OVER=
	KM_BEFORE=$(kmwan_state)
	spawn "timer.$CASE" revert-at $((T_APPLY + secs + GRACE)) "$CASE"
	log "$CASE" apply secs="$secs"
	for a in "$@"; do "$a"; done
	hold "$secs" || return 1
	cancel "timer.$CASE"
	log "$CASE" revert
	revert_hl
	revert_a1
	case "$*" in *apply_a1*) await_a1 ;; esac
	verify_case || return 1
	log "$CASE" end
}

case_agh() {
	CASE=agh-crashloop
	if [ "$DRY" = 1 ]; then
		echo "case $CASE: kill -9 AdGuard Home's procd instance until procd gives up (respawn 3600/5/5)"
		say "arm: timer reverts at apply + $((KILL_PHASE + FAILOVER_WAIT + FAILBACK_WAIT + GRACE)) s"
		say "apply: kill -9 \$(ubus service list adguardhome instance1 pid) each time procd respawns it, up to $KILL_PHASE s"
		say "expect: sofia-agh-watchdog writes $AGH_MARK (3 misses x 10 s) and GL hands DNS to dnsmasq"
		say "expect: the watchdog's trial copy answers after ~120 s and turns AGH back on (failback)"
		say "revert if no failback in $FAILBACK_WAIT s: set_config enabled true (GL), or /etc/init.d/adguardhome restart"
		say "verify (up to $RECOVER_WAIT s), settle $SETTLE s"
		return 0
	fi
	T_APPLY=$(now)
	spawn "timer.$CASE" revert-at $((T_APPLY + KILL_PHASE + FAILOVER_WAIT + FAILBACK_WAIT + GRACE)) "$CASE"
	touch "$D/applied.agh"
	log "$CASE" apply
	kills=0
	last_kill=$T_APPLY
	gave_up=
	while [ $(($(now) - T_APPLY)) -lt "$KILL_PHASE" ]; do
		aborted && return 1
		keep_provlock
		[ -e "$AGH_MARK" ] && break
		pid=$(agh_pid)
		if agh_running && [ -n "$pid" ]; then
			kill -9 "$pid" 2>/dev/null && kills=$((kills + 1)) && last_kill=$(now)
			log "$CASE" kill n=$kills pid="$pid"
		elif [ $(($(now) - last_kill)) -ge 15 ]; then
			gave_up=$(now)
			log "$CASE" procd-gave-up kills=$kills secs=$((gave_up - T_APPLY))
			break
		fi
		sleep 1
	done
	t_dead=${gave_up:-$(now)}
	while [ ! -e "$AGH_MARK" ] && [ $(($(now) - t_dead)) -lt "$FAILOVER_WAIT" ]; do
		aborted && return 1
		keep_provlock
		sleep 1
	done
	if [ -e "$AGH_MARK" ]; then
		t_fo=$(now)
		log "$CASE" failover secs=$((t_fo - T_APPLY)) after_dead=$((t_fo - t_dead)) what=watchdog-marker
		while [ -e "$AGH_MARK" ] && [ $(($(now) - t_fo)) -lt "$FAILBACK_WAIT" ]; do
			aborted && return 1
			keep_provlock
			sleep 1
		done
		if [ ! -e "$AGH_MARK" ]; then
			log "$CASE" failback secs=$(($(now) - t_fo)) what=watchdog-trial
		else
			log "$CASE" no-failback secs="$FAILBACK_WAIT"
		fi
	else
		log "$CASE" no-failover secs="$FAILOVER_WAIT"
	fi
	cancel "timer.$CASE"
	log "$CASE" revert
	# Give GL's restart a moment before deciding a manual revert is needed.
	i=0
	while ! agh_running && [ $i -lt 20 ]; do sleep 1; i=$((i + 1)); done
	revert_agh
	verify_case || return 1
	log "$CASE" end
}

case_reboot() {
	CASE=router-reboot
	if [ "$DRY" = 1 ]; then
		echo "case $CASE: reboot the router (the ctl script's verify-boot checks it afterwards)"
		say "apply: log, sync, reboot. Nothing to revert: every drill change is runtime only"
		return 0
	fi
	log "$CASE" apply
	release_provlock
	cancel deadman
	rm -rf "$LOCK"
	sleep 3
	sync
	reboot
}

run_case() {
	case "$1" in
	a1-cut) run_timed a1-cut "$A1_SECS" apply_a1 ;;
	homelab-gone) run_timed homelab-gone "$HL_SECS" apply_hl ;;
	both) run_timed both "$BOTH_SECS" apply_hl apply_a1 ;;
	agh-crashloop) case_agh ;;
	router-reboot) case_reboot ;;
	esac
}

# ------------------------------------------------------------------- main --
plan_total() {
	tot=$BASELINE
	for c in $CASES; do tot=$((tot + $(case_max "$c"))); done
	echo "$tot"
}

run_main() {
	CASE=-
	echo $$ >"$LOCK/pid"
	total=$(plan_total)
	w=$(quiet_wait "$(now)" "$total")
	if [ "$w" -gt 0 ]; then
		log - wait secs="$w" reason=ci-provision-window
		sleep_until $(($(now) + w))
	fi
	# Re-check after the wait: the router must be healthy before anything breaks.
	if p=$(problems); then :; else
		log - abort reason=not-healthy-before-start problems="$(echo "$p" | tr ' ' ,)"
		rm -rf "$LOCK"
		return 1
	fi
	take_provlock || {
		log - abort reason=provision-lock-busy
		rm -rf "$LOCK"
		return 1
	}
	deadline=$(($(now) + total + 180))
	spawn deadman deadman "$deadline"
	log - start cases="$(echo "$CASES" | tr ' ' ,)" deadman="$deadline"
	sleep "$BASELINE"
	rc=0
	for c in $CASES; do
		CASE=$c
		if aborted; then
			log - abort reason=timer-or-deadman-fired
			rc=1
			break
		fi
		if [ $(($(now) + $(case_max "$c"))) -gt "$deadline" ]; then
			log "$c" skip reason=past-deadman
			continue
		fi
		w=$(quiet_wait "$(now)" "$(case_max "$c")")
		if [ "$w" -gt 0 ]; then
			if [ $(($(now) + w + $(case_max "$c"))) -gt "$deadline" ]; then
				log "$c" skip reason=quiet-window-past-deadman
				continue
			fi
			log "$c" wait secs="$w" reason=ci-provision-window
			while [ "$w" -gt 0 ]; do keep_provlock; sleep 5; w=$((w - 5)); done
		fi
		if ! run_case "$c"; then
			log "$c" abort reason=revert-not-verified-or-aborted
			revert_all
			rc=1
			break
		fi
		[ "$c" = router-reboot ] || sleep "$SETTLE"
	done
	CASE=-
	revert_all
	cancel deadman
	for f in "$D"/timer.*.pid; do [ -e "$f" ] && kill "$(cat "$f")" 2>/dev/null && rm -f "$f"; done
	release_provlock
	log - finished rc=$rc
	rm -rf "$LOCK"
	return $rc
}

# Refuse when another drill runs or a previous one's timers are pending.
take_lock() {
	if ! mkdir "$LOCK" 2>/dev/null; then
		pid=$(cat "$LOCK/pid" 2>/dev/null)
		if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
			echo "refused: drill $pid is running ($LOCK)" >&2
			return 1
		fi
		for f in "$D"/deadman.pid "$D"/timer.*.pid; do
			[ -e "$f" ] && kill -0 "$(cat "$f")" 2>/dev/null && {
				echo "refused: a revert timer of an earlier drill is pending ($f)" >&2
				return 1
			}
		done
		rm -rf "$LOCK"
		mkdir "$LOCK" || return 1
	fi
	echo $$ >"$LOCK/pid"
}

start() {
	CASES=
	REBOOT=0
	while [ $# -gt 0 ]; do
		case "$1" in
		--dry-run) DRY=1 ;;
		--case)
			CASES="$CASES $2"
			shift
			;;
		--with-reboot) REBOOT=1 ;;
		*)
			echo "unknown option $1" >&2
			return 2
			;;
		esac
		shift
	done
	[ -n "$CASES" ] || CASES="a1-cut homelab-gone both agh-crashloop"
	for c in $CASES; do
		case "$c" in
		a1-cut | homelab-gone | both | agh-crashloop) ;;
		router-reboot) [ "$REBOOT" = 1 ] || {
			echo "router-reboot needs --with-reboot" >&2
			return 2
		} ;;
		*)
			echo "unknown case $c" >&2
			return 2
			;;
		esac
	done
	if [ "$REBOOT" = 1 ]; then
		CASES="$(echo "$CASES" | tr ' ' '\n' | grep -v '^router-reboot$' | tr '\n' ' ') router-reboot"
	fi
	CASES=$(echo "$CASES" | tr -s ' ' | sed 's/^ //; s/ $//')
	take_lock || return 1
	total=$(plan_total)
	w=$(quiet_wait "$(now)" "$total")
	if [ "$DRY" = 1 ]; then
		rm -rf "$LOCK"
		echo "plan: $CASES"
		echo "worst case $total s; quiet-window wait now: $w s (no case may overlap :$((QUIET_FROM / 60))-:$((QUIET_TO / 60 - 1)) UTC)"
		echo "dead-man: start + $((total + 180)) s reverts everything still applied"
		if hp=$(problems); then hp=ok; else hp="problems:$hp"; fi
		echo "health now: $hp"
		echo "kmwan: $(kmwan_state)"
		for c in $CASES; do run_case "$c"; done
		return 0
	fi
	p=$(problems) || {
		rm -rf "$LOCK"
		echo "refused: router not healthy before the drill:$p" >&2
		return 1
	}
	mkdir -p "$D"
	[ -f "$LOG" ] && mv "$LOG" "$LOG.prev"
	rm -f "$D/abort" "$D"/applied.* "$D"/timer.*.pid "$D/deadman.pid"
	# Hand the lock to the detached run, which rewrites the pid.
	export CASES
	start-stop-daemon -S -b -m -p "$D/run.pid" -x /bin/sh -- "$SELF" run "$CASES"
	sleep 1
	echo "started: $CASES; log $LOG; first case after $w s wait + ${BASELINE} s baseline"
	echo "planned end at the latest: $(date -u -d @$(($(now) + w + total)) '+%Y-%m-%dT%H:%M:%SZ')"
}

stop() {
	touch "$D/abort" 2>/dev/null
	CASE=-
	[ -f "$D/run.pid" ] && kill "$(cat "$D/run.pid")" 2>/dev/null
	log - stop by-hand
	revert_all
	cancel deadman
	for f in "$D"/timer.*.pid; do [ -e "$f" ] && kill "$(cat "$f")" 2>/dev/null && rm -f "$f"; done
	release_provlock
	rm -rf "$LOCK"
	problems && echo "verified: router back to normal"
}

case "${1:-}" in
start)
	shift
	start "$@"
	;;
run)
	mkdir -p "$D"
	CASES=$2
	run_main
	;;
revert-at) timer_main "$2" "$3" ;;
deadman) deadman_main "$2" ;;
revert-all)
	CASE=-
	revert_all
	;;
verify)
	if p=$(problems); then echo ok; else
		echo "problems:$p"
		exit 1
	fi
	;;
quiet-wait) quiet_wait "${2:-$(now)}" "${3:-0}" ;;
status)
	[ -f "$LOG" ] && tail -n 20 "$LOG"
	for f in "$D"/*.pid; do [ -e "$f" ] && echo "$(basename "$f") $(cat "$f") $(kill -0 "$(cat "$f")" 2>/dev/null && echo alive || echo gone)"; done
	ls "$D"/applied.* 2>/dev/null
	;;
stop) stop ;;
*)
	echo "usage: $0 start [--dry-run] [--case NAME]... [--with-reboot] | status | verify | revert-all | stop" >&2
	exit 2
	;;
esac
