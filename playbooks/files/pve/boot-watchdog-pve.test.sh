#!/usr/bin/env bash
# Tests for playbooks/files/pve/boot-watchdog-pve (spec 008, access.wrapper).
# Stub qm, pvesh, kubectl and journalctl on PATH record what they are asked,
# so the tests touch no VM and no cluster.
#
#   bash playbooks/files/pve/boot-watchdog-pve.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
WRAPPER="$HERE/boot-watchdog-pve"

fails=0 passes=0
ok() { passes=$((passes + 1)); echo "ok   $1"; }
bad() { fails=$((fails + 1)); echo "FAIL $1"; [ $# -gt 1 ] && printf '     %s\n' "${@:2}"; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want: $(printf %q "$2")" "got:  $(printf %q "$3")"; fi; }

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/conf" "$T/proc/sys/kernel/random"
echo 7ee650d3-de80-4670-810d-b2e1c46cbf2b >"$T/proc/sys/kernel/random/boot_id"
echo '17394.52 812345.10' >"$T/proc/uptime"

# --- fixtures: VM configs in the shapes the host has ----------------------
cat >"$T/conf/100.conf" <<'EOF'
agent: enabled=0,fstrim_cloned_disks=0,type=virtio
name: opnsense
onboot: 1
startup: order=1,up=30,down=60
EOF
cat >"$T/conf/300.conf" <<'EOF'
agent: 1
name: Windows10
onboot: 1
startup: order=30,up=0,down=120

[before-upgrade]
agent: 1
name: Windows10
onboot: 1
startup: order=32,up=15,down=120
EOF
cat >"$T/conf/205.conf" <<'EOF'
agent: 1
name: k8s-node5
onboot: 1
startup: order=20,up=0,down=180
EOF
cat >"$T/conf/105.conf" <<'EOF'
name: pbs
EOF

for tool in kubectl systemctl; do
  cat >"$T/bin/$tool" <<EOF
#!/usr/bin/env bash
echo "$tool \$*" >>"$T/calls"
EOF
  chmod +x "$T/bin/$tool"
done
# qm records its call; a ping answers as $T/qm-ping says: dead or other.
cat >"$T/bin/qm" <<EOF
#!/usr/bin/env bash
echo "qm \$*" >>"$T/calls"
if [ "\$2" = cmd ] && [ -f "$T/qm-ping" ]; then
  case \$(cat "$T/qm-ping") in
    dead) echo "QEMU guest agent is not running" >&2; exit 255 ;;
    other) echo "unable to read config" >&2; exit 2 ;;
  esac
fi
exit 0
EOF
chmod +x "$T/bin/qm"
cat >"$T/bin/journalctl" <<EOF
#!/usr/bin/env bash
echo "journalctl \$*" >>"$T/calls"
case " \$* " in *" -o export "*) echo "_BOOT_ID=b0b0"; exit 0 ;; esac
printf '%s\\n' \\
  '2026-12-26T12:30:55+02:00 pve blazer_ser[120287]: No supported UPS detected' \\
  '2026-12-26T12:30:58+02:00 pve kernel: thin: Data device (dm-3) discard unsupported' \\
  '2026-12-26T12:31:00+02:00 pve snoopy[4242]: [uid:0 sid:1 tty:(none) cwd:/root]: bash -c emergency-tool --token=abc' \\
  '2026-12-26T12:31:22+02:00 pve blazer_ser[120573]: No supported UPS detected'
EOF
chmod +x "$T/bin/journalctl"
cat >"$T/bin/pvesh" <<'EOF'
#!/usr/bin/env bash
echo '[{"vmid":100,"status":"running","qmpstatus":"running","uptime":11292},{"vmid":205,"status":"running","qmpstatus":"paused","uptime":11214},{"vmid":300,"status":"stopped","qmpstatus":"stopped","uptime":0},{"vmid":105,"status":"stopped","uptime":0}]'
EOF
chmod +x "$T/bin/pvesh"

run() { # the command as ssh would deliver it
  : >"$T/calls"
  SSH_ORIGINAL_COMMAND="$1" SSH_CLIENT="192.168.1.13 50000 22" BWP_CONF_DIR="$T/conf" BWP_LOG="$T/log" BWP_PROC="$T/proc" \
    PATH="$T/bin:$PATH" bash "$WRAPPER" 2>"$T/stderr"
}
calls() { cat "$T/calls"; }

# --- allowed verbs ------------------------------------------------------------

eq "vms lists the boot VMs in their main section's terms, with their status" \
  "$(printf '100\topnsense\t1\t0\trunning\trunning\t11292\n205\tk8s-node5\t20\t1\trunning\tpaused\t11214\n300\tWindows10\t30\t1\tstopped\tstopped\t0')" \
  "$(run vms)"

run "start 300" >/dev/null
eq "start runs qm start on a boot VM" "qm start 300" "$(calls)"
run "reset 205" >/dev/null
eq "reset runs qm reset" "qm reset 205" "$(calls)"
run "resume 205" >/dev/null
eq "resume runs qm resume" "qm resume 205" "$(calls)"
eq "agent-ping says ok when the agent answers" "ok" "$(run "agent-ping 300")"
eq "agent-ping pings the guest agent" "qm guest cmd 300 ping" "$(calls)"
echo dead >"$T/qm-ping"
eq "agent-ping says silent when qm says the agent is not running" "silent" "$(run "agent-ping 300")"
echo other >"$T/qm-ping"
eq "agent-ping says unknown for any other qm failure" "unknown" "$(run "agent-ping 300")"
rm -f "$T/qm-ping"
eq "boot-id prints the boot ID and the uptime in seconds" "7ee650d3-de80-4670-810d-b2e1c46cbf2b 17394.52" "$(run boot-id)"
out=$(run "journal previous")
eq "journal leaves out snoopy's command lines" "0" "$(grep -c snoopy <<<"$out")"
eq "journal previous reads boot -1 only" "4" "$(grep -c -- '-b -1' "$T/calls")"
eq "journal names the boot it read first" "--- boot b0b0 ---" "$(head -n 1 <<<"$out")"
eq "journal folds a repeated message into its last line with a count" \
  "$(printf '%s\n' '2026-12-26T12:31:22+02:00 pve blazer_ser[120573]: No supported UPS detected  (2 times)' '2026-12-26T12:30:58+02:00 pve kernel: thin: Data device (dm-3) discard unsupported')" \
  "$(sed -n '3,4p' <<<"$out")"
run nodes >/dev/null
eq "nodes is a read-only kubectl get" "kubectl get" "$(calls | cut -d' ' -f1-2)"

# --- refused: exit 2, nothing run, logged -------------------------------------

refused() { # name command
  run "$2" >/dev/null
  local rc=$?
  if [ "$rc" = 2 ] && [ ! -s "$T/calls" ] && tail -1 "$T/log" | grep -q REFUSED; then ok "$1"; else
    bad "$1" "rc=$rc calls=$(calls | tr '\n' ' ') log=$(tail -1 "$T/log")"
  fi
}
refused "qm list is refused" "qm list"
refused "a VM that is not a boot VM is refused" "start 105"
refused "a VM ID that is not a number is refused" "start 300x"
refused "an unknown verb is refused" "stop 300"
refused "shell characters are refused" "boot-id; rm -rf /"
refused "a second VM is refused" "reset 300 205"
refused "an upper-case namespace is refused" "pods Immich"
refused "journal of another boot is refused" "journal -2"
refused "an empty command is refused" ""
refused "pod logs are refused: the issues are public" "logs immich immich-server-6d4-x2"
refused "a newline is refused and logged on one line" $'boot-id\nforged line'

echo
echo "$passes passed, $fails failed"
[ "$fails" = 0 ]
