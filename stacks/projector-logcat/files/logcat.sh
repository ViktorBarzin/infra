#!/bin/sh
# Streams the London projector's logcat to stdout. Alloy ships this pod's
# stdout to Loki: {namespace="projector-logcat"}.
#
# Each (re)connect dumps the device's whole ring buffer first, then follows.
# After a reboot that buffer is the boot log; after a network blip it repeats
# up to ~8 MB of lines already sent. The projector keeps nothing across a
# reboot, so this stream is the only record of what it did before it froze
# (2026-12-06).
#
# Its default 256 KiB buffers last about 3 s during video playback (~600
# lines/s of per-frame Gralloc4 and a2dp errors), and logd skipped this reader
# 26 times in 10 minutes ("Skipping entries from slow reader"). Each connect
# raises them to 2 MiB with logcat -G. The shell user cannot set
# persist.logd.size, so the size resets on reboot and the next connect sets it
# again.
#
# A frozen projector does not close the TCP connection, so logcat would block
# forever. The watchdog runs a trivial shell command every 60 s and drops the
# connection when it fails, which ends logcat and restarts the loop.
set -u

DEVICE="${PROJECTOR_HOST:-projector-london.viktorbarzin.lan}:5555"
FILTER="${LOGCAT_FILTER:-*:D}"
# Tags silenced on top of FILTER. mali_winsys logs one identical error per
# video frame ("get_private_data_from_egl_image"), about 60 lines/s and 80% of
# this stream on 2026-12-06. Set LOGCAT_SILENCE="" to ship it again.
SILENCE="${LOGCAT_SILENCE-mali_winsys:S}"
KEYS="${ADBKEY_DIR:-/adbkey}"
BUFFER_SIZE="${LOGD_BUFFER_SIZE:-2M}"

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
    timeout 15 adb -s "$DEVICE" shell logcat -G "$BUFFER_SIZE" >/dev/null 2>&1 \
      || note "could not set the log buffer size"
    watchdog &
    wd=$!
    adb -s "$DEVICE" logcat -b main,system,crash,kernel -v threadtime -v year "$FILTER" ${SILENCE:+"$SILENCE"}
    kill "$wd" 2>/dev/null
    wait "$wd" 2>/dev/null
    note "stream ended"
  else
    note "cannot reach $DEVICE: $out"
  fi
  adb disconnect "$DEVICE" >/dev/null 2>&1
  sleep 30
done
