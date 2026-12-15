#!/usr/bin/env bash
# Show what decides whether a lithophane can start now: printer state, errors,
# and what each AMS slot holds. Read-only.
set -euo pipefail
key=${BAMBUDDY_API_KEY:-$(vault kv get -field=api_key secret/bambuddy-agent)}
curl -sf -H "X-API-Key: $key" https://bambuddy.viktorbarzin.me/api/v1/printers/1/status | python3 -c '
import json, sys
d = json.load(sys.stdin)
print("connected", d.get("connected"), "| state", d.get("state"), "| hms", d.get("hms_errors"),
      "| awaiting_plate_clear", d.get("awaiting_plate_clear"), "| door_open", d.get("door_open"))
for unit in d.get("ams") or []:
    for t in unit.get("tray", []):
        slot = "ABCD"[unit["id"]] + str(t["id"] + 1)
        print(slot, t.get("tray_type"), t.get("tray_sub_brands"), t.get("tray_color"), "remain", t.get("remain"))
'
