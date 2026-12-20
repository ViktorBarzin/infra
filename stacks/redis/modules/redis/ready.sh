# Readiness command of the redis container (main.tf), run with sh -c. It is
# probe.sh plus one rule: while Redis loads its dataset after a restart (the
# AOF took ~13 s on 2026-12-20) it answers every command with
# "LOADING Redis is loading the dataset in memory", and the pod must not be
# Ready then. Before this the readiness probe was probe.sh, which passes on
# any reply, so the Service sent clients to a Redis that could only answer
# LOADING, and the verify checks after a restart failed (infra#315). Like
# probe.sh, a refused AUTH does not fail it: redis-cli carries on as default
# and gets PONG. The liveness probe stays probe.sh, so a long load is never
# a restart.
reply=$(REDISCLI_AUTH="$REDIS_PROBE_PASSWORD" redis-cli --no-auth-warning --user probe PING) || exit 1
echo "$reply"
case "$reply" in
  *LOADING*) exit 1 ;;
esac
