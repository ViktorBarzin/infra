#!/usr/bin/env bash
# Checks stacks/uptime-kuma offline: the interval floor that
# internal-monitor-sync applies to hand-made monitors
# (files/interval_floor.py) against a fake Kuma API. Needs python3 (stdlib).
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
python3 -I "$HERE/tests/uptime-kuma/interval_floor_test.py"
