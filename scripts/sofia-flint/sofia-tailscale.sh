#!/bin/sh
# The tailscale CLI for sofia-tailscale (/etc/init.d/sofia-tailscale), the
# Flint's own tailscaled on its own socket: sofia-tailscale status. Plain
# `tailscale` talks to GL's app, which is off.
# Installed by scripts/sofia-flint/provision.sh as /usr/bin/sofia-tailscale.
exec /usr/sbin/tailscale --socket=/var/run/sofia-tailscale/tailscaled.sock "$@"
