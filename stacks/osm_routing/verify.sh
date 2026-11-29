# shellcheck shell=bash
# Verify checks for stacks/osm_routing (docs/runbooks/verify-jobs.md).
VERIFY_GROUP="app"
VERIFY_NAMESPACES="osm-routing"

# Bank to Westminster, inside the Greater London extract. A route comes back
# only when osrm-routed has loaded a graph built by its own osrm version.
ROUTE_COORDS="-0.0886,51.5133;-0.1246,51.5007"

_route() {
  local profile=$1 out dist
  out=$(curl -sS -A "$VERIFY_UA" --max-time 20 \
    "http://osrm-$profile.osm-routing.svc.cluster.local:5000/route/v1/$profile/$ROUTE_COORDS?overview=false") || {
    echo "request to osrm-$profile failed"
    return 1
  }
  dist=$(jq -r 'select(.code == "Ok") | .routes[0].distance' <<<"$out" 2>/dev/null)
  echo "osrm-$profile Bank->Westminster distance=${dist:-none}m"
  # The real distance is about 3.6 km; anything far off means a broken graph.
  [ -n "$dist" ] && awk -v d="$dist" 'BEGIN { exit !(d > 2000 && d < 8000) }'
}

_build_matches_serve() {
  # Build and serve must use one osrm version, or the next refresh writes a
  # graph the serving pods cannot read.
  local build serve
  build=$(kubectl -n osm-routing get cronjob osrm-refresh -o jsonpath='{.spec.jobTemplate.spec.template.spec.containers[0].image}')
  serve=$(kubectl -n osm-routing get deployment osrm-foot osrm-bicycle -o jsonpath='{.items[*].spec.template.spec.containers[0].image}')
  echo "build=$build serve=$serve"
  [ -n "$build" ] && [ "$serve" = "$build $build" ]
}

# A weekday morning inside the graph's window: the coming Tuesday at 08:30 UTC.
# The graph holds the trips that run on a Tuesday (files/gtfs_weekday_filter.py).
_next_tuesday_0830() {
  local now dow
  now=$(date -u +%s)
  dow=$(date -u +%u)
  date -u -d "@$((now + ((9 - dow) % 7) * 86400))" +%Y-%m-%dT08:30:00Z
}

_otp_transit() {
  local when body out modes
  when=$(_next_tuesday_0830)
  body=$(jq -cn --arg when "$when" '{query: ("{ planConnection(origin: {location: {stopLocation: {stopLocationId: \"1:940GZZLUBNK\"}}}, destination: {location: {stopLocation: {stopLocationId: \"1:940GZZLUWSM\"}}}, dateTime: {earliestDeparture: \"" + $when + "\"}, first: 3) { edges { node { legs { mode } } } } }")}')
  out=$(curl -sS -A "$VERIFY_UA" --max-time 60 -H 'Content-Type: application/json' --data "$body" \
    "http://otp.osm-routing.svc.cluster.local:8080/otp/gtfs/v1") || {
    echo "request to otp failed"
    return 1
  }
  modes=$(jq -r '[.data.planConnection.edges[].node.legs[].mode | select(. != "WALK")] | unique | join(",")' <<<"$out" 2>/dev/null)
  echo "otp Bank->Westminster at $when transit modes=${modes:-none}"
  [ -n "$modes" ]
}

_otp_build_matches_serve() {
  local build serve
  build=$(kubectl -n osm-routing get cronjob otp-refresh -o jsonpath='{.spec.jobTemplate.spec.template.spec.initContainers[?(@.name=="build")].image}')
  serve=$(kubectl -n osm-routing get deployment otp -o jsonpath='{.spec.template.spec.containers[0].image}')
  echo "build=$build serve=$serve"
  [ -n "$build" ] && [ "$serve" = "$build" ]
}

verify_component() {
  local p
  for p in foot bicycle; do
    check "osrm-$p converged" retry 300 10 workload_ready osm-routing "deployment/osrm-$p"
    check "osrm-$p answers a London route" retry 120 10 _route "$p"
  done
  check "osrm-refresh builds with the serving image" _build_matches_serve
  check "otp converged" retry 300 10 workload_ready osm-routing deployment/otp
  check "otp answers a London transit plan" retry 120 10 _otp_transit
  check "otp-refresh builds with the serving image" _otp_build_matches_serve
}
