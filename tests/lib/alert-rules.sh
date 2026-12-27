# Sourced by the tests that run promtool on Prometheus alert rules.
#
# Every rule group is one file in stacks/monitoring/modules/monitoring/alert_rules/,
# and each file is a complete Prometheus rules file (`groups:` with one group),
# so a test can hand the file to `promtool check rules` as it is.

ALERT_RULES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/stacks/monitoring/modules/monitoring/alert_rules"

# alert_rules_file <group name>: print the path of the file that holds the
# group. Prints an error and returns 1 when no file, or more than one, does.
alert_rules_file() {
  local files
  files="$(grep -lFx -e "  - name: $1" -e "  - name: \"$1\"" -e "  - name: '$1'" "$ALERT_RULES_DIR"/*.yaml)"
  if [ -z "$files" ] || [ "$(printf '%s\n' "$files" | wc -l)" -ne 1 ]; then
    echo "FAIL: want exactly one file with rule group \"$1\" in $ALERT_RULES_DIR, found: ${files:-none}" >&2
    return 1
  fi
  printf '%s\n' "$files"
}
