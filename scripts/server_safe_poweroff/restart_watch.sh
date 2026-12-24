#!/usr/bin/env bash
# restart_watch.sh: watches a planned restart of the R730 from the Synology NAS.
#
# Runbook: docs/runbooks/proxmox-host-restart.md. The NAS sits on the home LAN,
# outside every VM, so it sees the whole restart while the devvm is down.
#
# Every 5 s it checks the iDRAC power state and a list of TCP and HTTP targets.
# It writes each change to a timeline file and posts the milestones to Slack.
# When the iDRAC reports Off, it runs the power watchdog (powercheck-armv8)
# once, which powers the host on through its own UPS-safe gate.
#
# Start (from the devvm, before the shutdown):
#   ssh Administrator@nas 'cd ~/server-power-cycle && setsid nohup ./restart_watch.sh >/dev/null 2>&1 &'
# Mark the shutdown time just before the GracefulShutdown POST:
#   ssh Administrator@nas 'date +%s > ~/server-power-cycle/restart-watch.t0'
#
# Env: powercheck.env (IDRAC_USERNAME, IDRAC_PASSWORD) and restart-watch.env
# (SLACK_BOT_TOKEN, optional SLACK_CHANNEL, default "alerts"). The runbook
# writes restart-watch.env from Vault and deletes it after the run.
# Hardware work with the host off: create powercheck.disable first. The
# watchdog then only logs, so nothing powers the host on, and the watcher
# keeps watching until someone presses the power button.

set -u
cd "$(dirname "$0")"
set -a
. ./powercheck.env
[ -f ./restart-watch.env ] && . ./restart-watch.env
set +a

IDRAC_HOST="${IDRAC_HOST:-192.168.1.4}"
SLACK_CHANNEL="${SLACK_CHANNEL:-alerts}"
INTERVAL="${INTERVAL:-5}"
STUCK_SECS="${STUCK_SECS:-900}"      # warn if still On this long after t0
GIVE_UP_SECS="${GIVE_UP_SECS:-3600}" # stop watching this long after t0
T0_FILE=./restart-watch.t0
TIMELINE="./logs/restart-watch-$(date +%Y%m%d-%H%M%S).log"
mkdir -p ./logs
rm -f "$T0_FILE"

# name|kind|target. kind tcp = host:port opens; http = URL answers 2xx-4xx.
TARGETS=(
  "pve-host|http|https://192.168.1.127:8006/"
  "opnsense|tcp|10.0.20.1:53"
  "docker-registry|tcp|10.0.20.10:22"
  "k8s-apiserver|http|https://10.0.20.100:6443/livez"
  "k8s-node1|tcp|10.0.20.101:10250"
  "k8s-node2|tcp|10.0.20.102:10250"
  "k8s-node3|tcp|10.0.20.103:10250"
  "k8s-node4|tcp|10.0.20.104:10250"
  "k8s-node5|tcp|10.0.20.105:10250"
  "devvm|tcp|10.0.10.10:22"
  # Authentik is restart group 1, so it answers before `homelab restart release`
  # brings back the blog (group 3). See docs/runbooks/proxmox-host-restart.md.
  "public-web|http|https://authentik.viktorbarzin.me/-/health/live/"
)

now() { date +%s; }
log() { echo "$(now) $(date '+%H:%M:%S') $*" >> "$TIMELINE"; }

slack() {
  log "SLACK $*"
  [ -n "${SLACK_BOT_TOKEN:-}" ] || return 0
  curl -s --max-time 10 -X POST https://slack.com/api/chat.postMessage \
    -H "Authorization: Bearer $SLACK_BOT_TOKEN" \
    -H 'Content-Type: application/json; charset=utf-8' \
    --data "$(jq -cn --arg c "$SLACK_CHANNEL" --arg t ":repeat: R730 restart: $*" '{channel:$c,text:$t}')" \
    >/dev/null || log "slack post failed"
}

idrac_state() {
  curl -sk --max-time 5 -u "$IDRAC_USERNAME:$IDRAC_PASSWORD" \
    "https://$IDRAC_HOST/redfish/v1/Systems/System.Embedded.1" | jq -r '.PowerState // "unknown"' 2>/dev/null || echo unknown
}

check() { # kind target -> exit 0 when up
  case "$1" in
    tcp) timeout 3 bash -c "exec 3<>/dev/tcp/${2%:*}/${2##*:}" 2>/dev/null ;;
    http)
      code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 4 "$2")
      [ "$code" -ge 200 ] 2>/dev/null && [ "$code" -lt 500 ] ;;
  esac
}

mmss() { printf '%dm%02ds' $(($1 / 60)) $(($1 % 60)); }
since_t0() { [ -n "$t0" ] && mmss $(($(now) - t0)) || echo "t0 unset"; }

declare -A up start_up
for t in "${TARGETS[@]}"; do
  IFS='|' read -r name kind target <<< "$t"
  if check "$kind" "$target"; then up[$name]=1; else up[$name]=0; fi
  start_up[$name]=${up[$name]}
done
# Targets that were up at the start and are not up now. "Back" means this is empty.
still_down() { for n in "${!start_up[@]}"; do [ "${start_up[$n]}" = 1 ] && [ "${up[$n]}" = 0 ] && printf '%s ' "$n"; done; }
power=$(idrac_state)
down_list=$(for t in "${TARGETS[@]}"; do n=${t%%|*}; [ "${up[$n]}" = 0 ] && printf '%s ' "$n"; done)
log "ARMED power=$power down_at_start=[$down_list]"
slack "watcher armed on the NAS. iDRAC power $power. Down before the restart: ${down_list:-none}."

t0=""; stuck_warned=0; power_on_sent=0; went_dark=0; all_back=0
while :; do
  [ -z "$t0" ] && [ -f "$T0_FILE" ] && t0=$(cat "$T0_FILE") && log "T0 shutdown sent"

  p=$(idrac_state)
  if [ "$p" != "$power" ]; then
    log "IDRAC $power -> $p"
    slack "iDRAC power $power -> $p at +$(since_t0)."
    power=$p
  fi

  if [ "$power" = "Off" ] && [ "$power_on_sent" = 0 ]; then
    log "running powercheck once to power on"
    ./powercheck-armv8 -log_dir=./logs >> "$TIMELINE" 2>&1
    power_on_sent=1
    if [ -f ./powercheck.disable ]; then
      slack "host is off at +$(since_t0). Power-on is held (powercheck.disable is set): press the power button when the work is done."
    else
      slack "host is off at +$(since_t0). Ran the power watchdog once to power it on."
    fi
  fi

  if [ -n "$t0" ] && [ "$stuck_warned" = 0 ] && [ "$power_on_sent" = 0 ] && [ $(($(now) - t0)) -ge "$STUCK_SECS" ]; then
    stuck_warned=1
    slack ":warning: iDRAC still reports $power $(mmss "$STUCK_SECS") after the shutdown. Nothing forced. Check the iDRAC console and decide."
  fi

  changed=0
  for t in "${TARGETS[@]}"; do
    IFS='|' read -r name kind target <<< "$t"
    if check "$kind" "$target"; then s=1; else s=0; fi
    if [ "$s" != "${up[$name]}" ]; then
      up[$name]=$s; changed=1
      if [ "$s" = 1 ]; then log "UP $name"; else log "DOWN $name"; fi
      # Slack gets only the comebacks; the goings are in the timeline.
      [ "$s" = 1 ] && [ "$went_dark" = 1 ] && slack "$name is back at +$(since_t0)."
    fi
  done
  [ "${up[pve-host]}" = 0 ] && went_dark=1

  if [ "$changed" = 1 ] && [ "$went_dark" = 1 ] && [ "$power" = "On" ]; then
    missing=$(still_down)
    if [ -z "$missing" ] && [ "$all_back" = 0 ]; then
      all_back=1
      log "ALL_BACK"
      slack ":white_check_mark: every watched target is back at +$(since_t0). Claude takes over from the devvm."
      exit 0
    fi
  fi

  if [ -n "$t0" ] && [ $(($(now) - t0)) -ge "$GIVE_UP_SECS" ]; then
    slack ":x: stopped watching after $(mmss "$GIVE_UP_SECS"). Still down: $(still_down)"
    exit 1
  fi
  sleep "$INTERVAL"
done
