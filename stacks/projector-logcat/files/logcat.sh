#!/bin/sh
# Streams the London projector's logcat to stdout. Alloy ships this pod's
# stdout to Loki: {namespace="projector-logcat"}.
#
# Each (re)connect dumps the device's whole ring buffer first, then follows.
# After a reboot that buffer is the boot log; after a network blip it repeats
# up to ~1 MB of lines already sent. The projector keeps ~256 KiB per buffer
# and nothing across a reboot, so this stream is the only record of what it
# did before it froze (2026-12-06).
#
# A frozen projector does not close the TCP connection, so logcat would block
# forever. The watchdog runs a trivial shell command every 60 s and drops the
# connection when it fails, which ends logcat and restarts the loop.
set -u

DEVICE="${PROJECTOR_HOST:-projector-london.viktorbarzin.lan}:5555"
FILTER="${LOGCAT_FILTER:-*:D}"
KEYS="${ADBKEY_DIR:-/adbkey}"

mkdir -p "$HOME/.android"
cp "$KEYS/adbkey" "$HOME/.android/adbkey"
cp "$KEYS/adbkey.pub" "$HOME/.android/adbkey.pub"
chmod 600 "$HOME/.android/adbkey"
adb start-server >/dev/null 2>&1

note() { echo "projector-logcat: $*"; }

watchdog() {
  while sleep 60; do
    if ! timeout 20 adb -s "$DEVICE" shell true >/dev/null 2>&1; then
      note "device stopped answering; dropping the connection"
      adb disconnect "$DEVICE" >/dev/null 2>&1
      return
    fi
  done
}

while true; do
  out=$(timeout 15 adb connect "$DEVICE" 2>&1)
  if [ "$(timeout 10 adb -s "$DEVICE" get-state 2>/dev/null)" = "device" ]; then
    note "connected to $DEVICE"
    watchdog &
    wd=$!
    adb -s "$DEVICE" logcat -b main,system,crash,kernel -v threadtime -v year "$FILTER"
    kill "$wd" 2>/dev/null
    wait "$wd" 2>/dev/null
    note "stream ended"
  else
    note "cannot reach $DEVICE: $out"
  fi
  adb disconnect "$DEVICE" >/dev/null 2>&1
  sleep 30
done
