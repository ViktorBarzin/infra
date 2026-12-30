#!/bin/bash
# The emulator's idle sleeper: a Loop task in the `loop` container of the
# emulator pod (main.tf), hourly at :27. Since it lives in that pod, it runs
# only while the emulator runs.
#
# How long since the emulator was actually USED: dumpsys power's last
# user-activity time (taps, keys, app launches, noVNC clicks) against guest
# uptime, both in ms on the guest uptime clock. Open adb or noVNC connections
# are deliberately ignored: a forgotten `adb connect` stays ESTABLISHED
# forever, so a connection count kept the emulator awake for days. No
# activity for 1h: scale the Deployment to zero, with the same replicas patch
# the wake gate scales it up with (gate.py), so the pod's ServiceAccount needs
# only `patch` on this one Deployment. Fail-safe: any read error, no sleep.
#
# adb is the SDK's own client from the PVC, talking to the adb server the
# emulator container runs on 127.0.0.1:5037 (the pod shares one network
# namespace). Capture first, then parse: no pipefail and no early `exit` in
# awk, so a streaming `dumpsys` cannot SIGPIPE the read and trip set -e.
set -eu
IDLE_LIMIT_SECONDS=3600
ADB=/sdk/platform-tools/adb

# With no server up, an adb client starts its own, which would then live in
# this container. The emulator container starts the server while it boots.
if ! (exec 3<>/dev/tcp/127.0.0.1/5037) 2>/dev/null; then
  echo "adb server not up yet (emulator booting): not sleeping"
  exit 0
fi
uptime_raw=$("$ADB" shell cat /proc/uptime 2>/dev/null || true)
dump=$("$ADB" shell dumpsys power 2>/dev/null || true)
uptime_ms=$(printf '%s' "$uptime_raw" | awk '{printf "%d", $1*1000}')
last_ms=$(printf '%s' "$dump" | awk -F= '/mLastUserActivityTime\(excludingAttention\)/{v=$2} END{gsub(/[^0-9]/,"",v); print v}')
if [ -z "$uptime_ms" ] || [ -z "$last_ms" ]; then
  echo "could not read activity (emulator booting, adb not ready): not sleeping"
  exit 0
fi
idle_s=$(( (uptime_ms - last_ms) / 1000 ))
echo "idle for $idle_s s (limit $IDLE_LIMIT_SECONDS s)"
if [ "$idle_s" -ge "$IDLE_LIMIT_SECONDS" ]; then
  echo "no user activity for 1h: scaling to zero"
  kubectl -n android-emulator patch deploy android-emulator --type=merge -p '{"spec":{"replicas":0}}'
else
  echo "used within 1h: staying up"
fi
