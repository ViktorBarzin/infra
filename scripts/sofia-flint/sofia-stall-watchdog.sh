#!/bin/sh
# Reboot the Sofia Flint when a CPU stays stuck in the kernel
# (docs/architecture/networking.md, "Sofia home router").
#
# On 2026-12-22 a CPU hung for 21 minutes in GL's closed kernel module
# gl_sdk4_tertf, while gl_clients_update read /proc/oui-tertf/term. That CPU
# stopped handling packets, so every flow the router gave it died: about 30%
# of new connections from the house and the cluster. Only a reboot cleared it.
# While a stall lasts, the kernel reports it once a minute after it starts and
# then every 3 minutes, so NEED reports within WINDOW seconds mean a stall of
# about 4 minutes or more. The watchdog then logs "stall reboot: ..." (Loki
# alert FlintKernelStall) and reboots. If procd does not get the router down
# within REBOOT_WAIT seconds, it resets it through sysrq.
#
# It never reboots within MIN_UPTIME seconds of boot, so a check that misfires
# cannot loop and leaves a window to log in and stop it. The reports come from
# dmesg and from logread, because the Wi-Fi driver's lines can push them out of
# the kernel's ring buffer. Every setting can be overridden from the
# environment; the tests do (sofia_stall_watchdog_test.py).
#
# provision.sh installs this as /usr/bin/sofia-stall-watchdog, and cron runs it
# every minute.

UPTIME=${UPTIME:-/proc/uptime}
WINDOW=${WINDOW:-420}
NEED=${NEED:-2}
MIN_UPTIME=${MIN_UPTIME:-600}
REBOOT_WAIT=${REBOOT_WAIT:-90}
SYSRQ_ENABLE=${SYSRQ_ENABLE:-/proc/sys/kernel/sysrq}
SYSRQ_TRIGGER=${SYSRQ_TRIGGER:-/proc/sysrq-trigger}
LOCK=${LOCK:-/tmp/sofia-stall-watchdog.lock}
TAG=sofia-stall-watchdog

read -r up _ <"$UPTIME"
up=${up%.*}
since=$((up - WINDOW))

# Each report's kernel timestamp, once, however many logs hold it.
count=0
for t in $(
	{
		dmesg 2>/dev/null
		logread -e 'self-detected stall' 2>/dev/null
	} | sed -n 's/.*\[ *\([0-9]*\.[0-9]*\)\] rcu: INFO: rcu_[a-z]* self-detected stall on CPU.*/\1/p' | sort -u
); do
	[ "${t%.*}" -ge "$since" ] && count=$((count + 1))
done
[ "$count" -ge "$NEED" ] || exit 0

if [ "$up" -lt "$MIN_UPTIME" ]; then
	logger -t "$TAG" "stall reboot held back: $count stall reports in ${WINDOW}s, but uptime ${up}s is under ${MIN_UPTIME}s"
	exit 0
fi

# One reboot at a time: the next cron run starts while this one waits.
mkdir "$LOCK" 2>/dev/null || exit 0
logger -t "$TAG" "stall reboot: $count stall reports in ${WINDOW}s, a CPU is stuck in the kernel"
sleep 5 # give logd time to send the line to Loki
reboot
sleep "$REBOOT_WAIT"
echo 1 >"$SYSRQ_ENABLE"
echo b >"$SYSRQ_TRIGGER"
