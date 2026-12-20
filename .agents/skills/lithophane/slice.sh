#!/usr/bin/env bash
# Slice a lithophane 3MF for the P2S with the profiles in ./profiles, on the
# bambu-studio-api sidecar of the Bambuddy pod, then print the settings the
# G-code really carries.
# Usage: slice.sh lithophane.3mf out.gcode.3mf
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
in=$1
out=$2
port=${SLICER_PORT:-13001}

pod=$(kubectl -n bambuddy get pods -l app=bambuddy -o name | head -1)
kubectl -n bambuddy port-forward "$pod" "$port:3001" >/dev/null 2>&1 &
pf=$!
trap 'kill $pf 2>/dev/null' EXIT
for _ in $(seq 40); do curl -sf -o /dev/null "localhost:$port/health" && break; sleep 0.5; done

hdr=$(mktemp)
curl -sf -D "$hdr" -o "$out" "localhost:$port/slice" \
  -F "file=@$in;type=model/3mf" \
  -F "presetProfile=@$here/profiles/process.json;type=application/json" \
  -F "printerProfile=@$here/profiles/printer.json;type=application/json" \
  -F "filamentProfile=@$here/profiles/filament.json;type=application/json" \
  --form-string "exportType=3mf" \
  --form-string "bedType=Textured PEI Plate" \
  --form-string "arrange=1"
grep -i '^x-' "$hdr" | tr -d '\r'
rm -f "$hdr"

unzip -p "$out" Metadata/plate_1.gcode | grep -m 11 -E '^; (model printing time|total layer number|max_z_height|layer_height|sparse_infill_density|sparse_infill_pattern|brim_type|brim_width|filament_type|curr_bed_type|nozzle_temperature)( =|:)' || true
ls -la "$out"
