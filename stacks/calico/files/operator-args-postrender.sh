#!/usr/bin/env bash
# Helm post-renderer for the tigera-operator chart (stacks/calico/main.tf).
#
# The chart hard-codes the operator's args (-manage-crds, -zap-devel) and has
# no value for extra ones, so this appends each argument it is given right
# after the `- -zap-devel=` line of the operator container. Helm passes the
# rendered manifests on stdin and applies what this prints.
#
# It fails instead of passing the manifests through unchanged when that line
# is missing (a chart upgrade that renames it), so the flags cannot be dropped
# silently.
set -euo pipefail

found=0
while IFS= read -r line || [[ -n $line ]]; do
  printf '%s\n' "$line"
  if [[ $line =~ ^([[:space:]]*)-\ -zap-devel= ]]; then
    for arg in "$@"; do
      printf '%s- %s\n' "${BASH_REMATCH[1]}" "$arg"
    done
    found=$((found + 1))
  fi
done

if [[ $found -ne 1 ]]; then
  echo "operator-args-postrender: expected one '- -zap-devel=' line in the rendered chart, found $found" >&2
  exit 1
fi
