#!/bin/bash
# viber-session entrypoint (specs/003-viber, contracts/pod-helper.md).
#
# 1. Install the pinned Viber build onto the volume on first start: download
#    VIBER_DEB_URL, check VIBER_DEB_SHA256, dpkg -x into
#    $HOME/viber-pkg/$VIBER_VERSION, delete the .deb (build.pinned-viber).
#    The image itself carries no Viber binary (research.md R3).
# 2. Start Xvfb :1, a D-Bus session bus and the AT-SPI bus.
# 3. Start Viber with the key shim preloaded (key.memory-only), and the idle
#    watchdog (sleep.idle-stop).
# 4. Exit when Viber or Xvfb dies, so the pod restarts. Viber ignores
#    SIGTERM, so a SIGTERM to this script kills it with SIGKILL.
set -euo pipefail

RUN_DIR="${VIBER_RUN_DIR:-/run/viber}"
PKG_ROOT="$HOME/viber-pkg"
SHIM=/usr/local/lib/hexkey_shim.so
export DISPLAY=:1
xvfb_pid="" dbus_pid="" atspi_pid="" viber_pid="" watchdog_pid=""

log() { printf '%s viber-session: %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }

install_viber() {
  : "${VIBER_VERSION:?}" "${VIBER_DEB_URL:?}" "${VIBER_DEB_SHA256:?}"
  local pkg="$PKG_ROOT/$VIBER_VERSION"
  if [ -x "$pkg/opt/viber/Viber" ]; then
    return 0
  fi
  mkdir -p "$PKG_ROOT"
  local deb="$PKG_ROOT/.download.deb"
  rm -rf "$deb" "$pkg.partial"
  log "downloading Viber $VIBER_VERSION"
  if ! curl -fsSL --retry 3 --connect-timeout 20 -o "$deb" "$VIBER_DEB_URL"; then
    rm -f "$deb"
    log "download failed: $VIBER_DEB_URL"
    return 1
  fi
  local got
  got="$(sha256sum "$deb" | cut -d' ' -f1)"
  if [ "$got" != "$VIBER_DEB_SHA256" ]; then
    rm -f "$deb"
    log "checksum mismatch for $VIBER_DEB_URL: want $VIBER_DEB_SHA256, got $got; the CDN has moved on, re-pin on purpose"
    return 1
  fi
  dpkg -x "$deb" "$pkg.partial"
  rm -f "$deb"
  mv "$pkg.partial" "$pkg"
  # Older pinned builds are 480 MB each on a 5 Gi volume.
  find "$PKG_ROOT" -mindepth 1 -maxdepth 1 -not -name "$VIBER_VERSION" -exec rm -rf {} +
  log "installed Viber $VIBER_VERSION"
}

# A failed install must not loop: the kubelet would restart the container
# into a fresh 480 MB download every few minutes and the pod would never
# sleep. Scale this account to 0 and park until the pod is stopped
# (build.pinned-viber, sleep.idle-stop). Without a working stop, exit 1.
on_install_failure() {
  log "install failed; scaling this account to 0 (see the log line above)"
  if "${VIBER_WATCHDOG:-/usr/local/bin/idle_watchdog.sh}" --stop-now; then
    local park
    read -ra park <<< "${VIBER_PARK_CMD:-sleep infinity}"
    exec "${park[@]}"
  fi
  exit 1
}

wait_for() { # wait_for <seconds> <test args...>
  local n=$(( $1 * 10 ))
  shift
  while ! "$@"; do
    n=$(( n - 1 ))
    if [ "$n" -le 0 ]; then return 1; fi
    sleep 0.1
  done
}

display_up() { xdotool getdisplaygeometry >/dev/null 2>&1; }

# Viber ignores SIGTERM: kill it outright, then the helpers.
stop() {
  log "SIGTERM: stopping Viber"
  kill -9 "$viber_pid" 2>/dev/null || true
  kill "$watchdog_pid" "$atspi_pid" "$dbus_pid" "$xvfb_pid" 2>/dev/null || true
  exit 0
}

main() {
  # No core files: Viber and the store harness hold the key in memory
  # (key.memory-only).
  ulimit -c 0
  install_viber || on_install_failure

  mkdir -p "$RUN_DIR/tmp"
  # In the pod /run/viber is an emptyDir owned by root; the key file itself
  # is mode 600 either way.
  chmod 700 "$RUN_DIR" 2>/dev/null || true
  chmod 700 "$RUN_DIR/tmp"
  rm -rf "${RUN_DIR:?}/tmp/"*
  touch "$RUN_DIR/last-call"

  # A lock left by an earlier run of this container keeps Xvfb from starting.
  rm -f /tmp/.X1-lock /tmp/.X11-unix/X1
  Xvfb :1 -screen 0 1280x800x24 -nolisten tcp &
  xvfb_pid=$!
  if ! wait_for 15 display_up; then
    log "Xvfb did not start"
    exit 1
  fi

  rm -f "$RUN_DIR/dbus.sock"
  dbus-daemon --session --address="unix:path=$RUN_DIR/dbus.sock" --nofork --nopidfile &
  dbus_pid=$!
  export DBUS_SESSION_BUS_ADDRESS="unix:path=$RUN_DIR/dbus.sock"
  wait_for 10 test -S "$RUN_DIR/dbus.sock" || { log "dbus did not start"; exit 1; }
  /usr/libexec/at-spi-bus-launcher --launch-immediately &
  atspi_pid=$!

  local viber_dir="$PKG_ROOT/$VIBER_VERSION/opt/viber"
  log "starting Viber"
  (
    cd "$viber_dir"
    export LD_PRELOAD="$SHIM"
    export VIBER_KEY_FILE="$RUN_DIR/key"
    # English UI, so the accessible names viber-helper looks for are English.
    # No glibc locale is installed; Qt reads the language from LANG anyway.
    export LANG=en_US.UTF-8 LANGUAGE=en
    export QT_LINUX_ACCESSIBILITY_ALWAYS_ON=1
    export QT_ACCESSIBILITY=1
    export QTWEBENGINE_DISABLE_SANDBOX=1
    export QTWEBENGINE_CHROMIUM_FLAGS="--no-sandbox --disable-gpu"
    export LIBGL_ALWAYS_SOFTWARE=1
    exec ./Viber
  ) &
  viber_pid=$!

  /usr/local/bin/idle_watchdog.sh &
  watchdog_pid=$!

  trap stop TERM INT

  local status=0
  wait -n "$viber_pid" "$xvfb_pid" || status=$?
  if ! kill -0 "$viber_pid" 2>/dev/null; then
    log "Viber exited (status $status); exiting so the pod restarts"
  else
    log "Xvfb exited (status $status); exiting so the pod restarts"
    kill -9 "$viber_pid" 2>/dev/null || true
  fi
  kill "$watchdog_pid" "$atspi_pid" "$dbus_pid" "$xvfb_pid" 2>/dev/null || true
  exit 1
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
