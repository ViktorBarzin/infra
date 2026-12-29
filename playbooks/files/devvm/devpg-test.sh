#!/usr/bin/env bash
# Tests for devpg, the throwaway Postgres in RAM.
#
# What matters is the docker run it builds: every directory the image declares
# as a VOLUME, and PGDATA, must be a tmpfs, or Docker gives the data an
# anonymous volume on the devvm's disk. On 2026-12-11 one initdb on disk cost
# 1,996 fsyncs, and agents started more than 220 such containers in a week.
# A fake docker records each call, so the tests need no daemon.
set -uo pipefail
SCRIPT="$(cd "$(dirname "$0")" && pwd)/devpg"
pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL %s\n     %s\n' "$1" "$2"; fail=$((fail+1)); }

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
# The caller's /proc/<pid>/cgroup; tests that care write their own.
echo "0::/user.slice/user-1000.slice/session-1.scope" > "$T/cgroup"
cat > "$T/docker" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_LOG"
case "$1 $2" in
  "image inspect")
    for v in $FAKE_VOLUMES; do echo "$v"; done
    echo "PATH=/usr/bin"
    [ -n "$FAKE_PGDATA" ] && echo "PGDATA=$FAKE_PGDATA"
    exit 0 ;;
  "container inspect")
    [ -n "${FAKE_RUNNING:-}" ] || exit 1
    echo "true $FAKE_RUNNING"; exit 0 ;;
esac
case "$1" in
  run)  echo 0123456789ab ;;
  port) echo "127.0.0.1:49153" ;;
  exec|rm|ps|pull) : ;;
esac
EOF
chmod +x "$T/docker"

# start <env...> -- <devpg args...>: runs devpg in $T/repo, stdout to $T/out.
run() {
  : > "$T/log"
  mkdir -p "$T/repo"
  (cd "$T/repo" && env DEVPG_DOCKER="$T/docker" FAKE_LOG="$T/log" USER=tester \
     DEVPG_CGROUP="$T/cgroup" DEVPG_RUN_DIR="$T/run" \
     FAKE_VOLUMES="${VOLS-/var/lib/postgresql/data}" \
     FAKE_PGDATA="${PGD-/var/lib/postgresql/data}" \
     FAKE_RUNNING="${RUNNING-}" \
     bash "$SCRIPT" "$@" > "$T/out" 2> "$T/err")
}
runline() { grep '^run ' "$T/log"; }

# --- postgres:16: the data VOLUME is a tmpfs, fsync is off ------------------
run start mydb --image postgres:16
r=$(runline)
if [[ "$r" == *"--tmpfs /var/lib/postgresql/data:rw,size=1g"* ]]; then ok "postgres:16 data dir is a tmpfs"
else bad "postgres:16 data dir is a tmpfs" "$r"; fi
for want in "--rm" "-p 127.0.0.1::5432" "--name devpg-tester-mydb" "--label devpg.owner=tester" \
            "-c fsync=off" "-c synchronous_commit=off" "-c full_page_writes=off" "postgres:16"; do
  [[ "$r" == *"$want"* ]] && ok "run has $want" || bad "run has $want" "$r"
done
if [[ "$(cat "$T/out")" == "postgresql://postgres:dev@127.0.0.1:49153/postgres" ]]; then ok "stdout is only the URL"
else bad "stdout is only the URL" "$(cat "$T/out")"; fi
grep -q '^exec devpg-tester-mydb pg_isready' "$T/log" && ok "waits for pg_isready" || bad "waits for pg_isready" "$(cat "$T/log")"

# --- postgres:18: VOLUME is the parent of PGDATA, one tmpfs covers both ------
VOLS=/var/lib/postgresql PGD=/var/lib/postgresql/18/docker run start x --image postgres:18
r=$(runline)
n=$(grep -o -- '--tmpfs' <<<"$r" | wc -l)
if [[ "$r" == *"--tmpfs /var/lib/postgresql:rw"* && "$n" == 1 ]]; then ok "postgres:18 gets one tmpfs on its VOLUME"
else bad "postgres:18 gets one tmpfs on its VOLUME" "$r"; fi

# --- an image with no VOLUME still gets PGDATA in RAM -----------------------
VOLS="" PGD=/pgdata run start x --image some/postgres
r=$(runline)
[[ "$r" == *"--tmpfs /pgdata:rw"* ]] && ok "PGDATA without a VOLUME is a tmpfs" || bad "PGDATA without a VOLUME is a tmpfs" "$r"

# --- PGDATA outside the VOLUME: both get a tmpfs ------------------------------
VOLS=/var/lib/postgresql/data PGD=/srv/pg run start x
r=$(runline)
if [[ "$r" == *"--tmpfs /var/lib/postgresql/data:rw"* && "$r" == *"--tmpfs /srv/pg:rw"* ]]; then ok "VOLUME and a separate PGDATA both in RAM"
else bad "VOLUME and a separate PGDATA both in RAM" "$r"; fi

# --- --db names the database in the URL and the container ------------------
run start x --db app_test --size 3g
r=$(runline)
[[ "$r" == *"-e POSTGRES_DB=app_test"* ]] && ok "--db sets POSTGRES_DB" || bad "--db sets POSTGRES_DB" "$r"
[[ "$r" == *"size=3g"* ]] && ok "--size sets the tmpfs cap" || bad "--size sets the tmpfs cap" "$r"
[[ "$(cat "$T/out")" == */app_test ]] && ok "--db is in the URL" || bad "--db is in the URL" "$(cat "$T/out")"

# --- arguments after -- reach postgres --------------------------------------
run start x -- -c max_connections=300
r=$(runline)
[[ "$r" == *"-c full_page_writes=off -c max_connections=300" ]] && ok "extra postgres args go last" || bad "extra postgres args go last" "$r"

# --- the default name comes from the checkout directory ---------------------
run start
r=$(runline)
[[ "$r" == *"--name devpg-tester-repo "* ]] && ok "default name is the directory" || bad "default name is the directory" "$r"

# --- already running with the same image: reuse it, start nothing -----------
RUNNING=postgres:16 run start mydb --image postgres:16
if ! grep -q '^run ' "$T/log" && [[ "$(cat "$T/out")" == postgresql://*49153/postgres ]]; then ok "a running container is reused"
else bad "a running container is reused" "$(cat "$T/log")"; fi

# --- running with another image: refuse, never recreate it under an agent ---
RUNNING=postgres:16 run start mydb --image postgres:18; rc=$?
if [[ $rc -ne 0 ]] && ! grep -q '^run \|^rm ' "$T/log"; then ok "a different image is refused, not replaced"
else bad "a different image is refused, not replaced" "rc=$rc $(cat "$T/log")"; fi

# --- url and stop ------------------------------------------------------------
RUNNING=postgres:16 run url mydb
[[ "$(cat "$T/out")" == postgresql://*49153/postgres ]] && ok "url prints the URL" || bad "url prints the URL" "$(cat "$T/out")"
run url mydb; rc=$?
[[ $rc -ne 0 ]] && ok "url fails when it is not running" || bad "url fails when it is not running" "rc=$rc"
run stop mydb
grep -q '^rm -f -v devpg-tester-mydb$' "$T/log" && ok "stop removes the container" || bad "stop removes the container" "$(cat "$T/log")"

# --- a bad name is refused before docker sees it -----------------------------
run start 'a b'; rc=$?
[[ $rc -ne 0 ]] && ! grep -q '^run ' "$T/log" && ok "a name with a space is refused" || bad "a name with a space is refused" "rc=$rc"

# --- each agent conversation that uses a database is recorded ----------------
# devpg-reaper removes the container once every recorded conversation scope
# has ended. A caller outside an agent conversation records nothing, so the
# reaper never touches a database a person started from a pane.
conv=/user.slice/user-1000.slice/user@1000.service/app.slice/claude-aaaa-1111.scope
owners="$T/run/devpg-tester-mydb.owners"
rm -rf "$T/run"
run start mydb
[[ ! -e "$owners" ]] && ok "a pane's database records no owner" || bad "a pane's database records no owner" "$(cat "$owners")"
echo "0::$conv" > "$T/cgroup"
run start mydb
[[ "$(cat "$owners" 2>/dev/null)" == "$conv" ]] && ok "start records the conversation scope" || bad "start records the conversation scope" "$(cat "$owners" 2>&1)"
echo "0::$conv/build-gate-hold-42" > "$T/cgroup"
RUNNING=postgres:16 run start mydb
[[ "$(cat "$owners")" == "$conv" ]] && ok "a nested cgroup records its conversation scope once" || bad "a nested cgroup records its conversation scope once" "$(cat "$owners")"
echo "0::/user.slice/user-1000.slice/user@1000.service/app.slice/pi-bbbb-2222.scope" > "$T/cgroup"
RUNNING=postgres:16 run url mydb
if [[ "$(wc -l < "$owners")" == 2 ]] && grep -q 'pi-bbbb-2222.scope$' "$owners"; then ok "url adds a second conversation"
else bad "url adds a second conversation" "$(cat "$owners")"; fi
run stop mydb
[[ ! -e "$owners" ]] && ok "stop forgets the owners" || bad "stop forgets the owners" "$(cat "$owners")"
echo "0::/user.slice/user-1000.slice/user@1000.service/app.slice/run-u7.scope" > "$T/cgroup"
run start mydb
[[ ! -e "$owners" ]] && ok "a per-command scope records no owner" || bad "a per-command scope records no owner" "$(cat "$owners")"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ $fail -eq 0 ]]
