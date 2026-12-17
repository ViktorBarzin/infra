#!/usr/bin/env bash
# Checks install_sa_kubeconfig in t3-provision-users.sh: a user whose agent
# cannot sign in through a browser gets a ServiceAccount token as the default
# kubectl context, with their own OIDC sign-in kept as `oidc@homelab`.
#   <user>-browser in chrome-service  (stacks/chrome-service/rbac.tf)
#   <user>-agent in namespace <user>  (stacks/rbac/modules/rbac/agent-service-accounts.tf)
# A user with neither keeps the kubeconfig they have.
#
# Run: bash scripts/test-t3-provision-sa-kubeconfig.sh
#
# Pulls the function out of the script by name and runs it against a temp home,
# with stand-ins for kubectl, runuser and getent.
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$DIR/t3-provision-users.sh"

pass=0 fail=0
eq() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1 (want [$2] got [$3])"; fi; }
ok() { if "${@:2}"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }
no() { if "${@:2}"; then fail=$((fail+1)); echo "FAIL: $1"; else pass=$((pass+1)); fi; }

extract() {
  awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" {on=1} on {print} on && /^}/ {exit}' "$SCRIPT"
}
for fn in mkdir_as write_as install_sa_kubeconfig; do
  eval "$(extract "$fn")"
  declare -F "$fn" >/dev/null || { echo "FAIL: $fn not found in $SCRIPT"; exit 1; }
done

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/home"
printf '#!/usr/bin/env bash\n[[ "$1" == -u ]] && shift 2\n[[ "$1" == -- ]] && shift\nexec "$@"\n' > "$tmp/bin/runuser"
printf '#!/usr/bin/env bash\necho "$2:x:1000:1000::%s/$2:/bin/bash"\n' "$tmp/home" > "$tmp/bin/getent"
# kubectl: FAKE_SAS lists "<namespace>/<serviceaccount>" pairs that exist; each
# has a token secret <sa>-token whose token is "tok-<sa>".
cat > "$tmp/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
args=" $* "
if [[ "$args" == *" config view "* ]]; then
  [[ "$args" == *server* ]] && echo "https://k8s.test:6443" || echo "Q0E="
  exit 0
fi
ns=""; prev=""
for a in "$@"; do [[ "$prev" == -n ]] && ns="$a"; prev="$a"; done
if [[ "$args" == *" get serviceaccount "* ]]; then
  name="${@: -1}"
  [[ " $FAKE_SAS " == *" $ns/$name "* ]] && exit 0 || exit 1
fi
if [[ "$args" == *" get secret "* ]]; then
  for a in "$@"; do [[ "$a" == *-token ]] && name="${a%-token}"; done
  [[ " $FAKE_SAS " == *" $ns/$name "* ]] || exit 1
  printf 'tok-%s' "$name" | base64
  exit 0
fi
exit 1
EOF
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH"
ADMIN_KUBECONFIG="$tmp/admin.conf"; : > "$ADMIN_KUBECONFIG"
OIDC_ISSUER="https://authentik.test/application/o/kubernetes/"
DRY_RUN=0
log() { :; }

kc_of() { echo "$tmp/home/$1/.kube/config"; }
new_user() { mkdir -p "$tmp/home/$1"; }

# An agent ServiceAccount in the user's own namespace becomes the default context.
new_user ivan
FAKE_SAS="ivan/ivan-agent" install_sa_kubeconfig ivan
kc="$(kc_of ivan)"
ok "agent SA: kubeconfig written" test -f "$kc"
eq "agent SA: default context" "current-context: ivan-agent@homelab" "$(grep '^current-context:' "$kc")"
ok "agent SA: its token" grep -q "token: tok-ivan-agent" "$kc"
ok "agent SA: OIDC kept as a named context" grep -q "name: oidc@homelab" "$kc"
ok "agent SA: cluster server" grep -q "server: https://k8s.test:6443" "$kc"
eq "agent SA: mode 600" "600" "$(stat -c %a "$kc")"

# The browser ServiceAccount keeps working as before.
new_user emo
FAKE_SAS="chrome-service/emo-browser" install_sa_kubeconfig emo
kc="$(kc_of emo)"
eq "browser SA: default context" "current-context: emo-browser@homelab" "$(grep '^current-context:' "$kc")"
ok "browser SA: its token" grep -q "token: tok-emo-browser" "$kc"

# With both, the browser one stays the default, so `homelab browser` keeps working.
new_user both
FAKE_SAS="chrome-service/both-browser both/both-agent" install_sa_kubeconfig both
eq "both SAs: browser stays default" "current-context: both-browser@homelab" "$(grep '^current-context:' "$(kc_of both)")"

# Neither: the user's own kubeconfig is left alone.
new_user plain
mkdir -p "$tmp/home/plain/.kube"; echo "mine" > "$(kc_of plain)"
FAKE_SAS="" install_sa_kubeconfig plain
eq "no SA: kubeconfig untouched" "mine" "$(cat "$(kc_of plain)")"

# An agent SA in some other namespace does not count.
new_user other
FAKE_SAS="elsewhere/other-agent" install_sa_kubeconfig other
no "agent SA elsewhere: nothing written" test -f "$(kc_of other)"

echo "pass=$pass fail=$fail"
[[ "$fail" == 0 ]]
