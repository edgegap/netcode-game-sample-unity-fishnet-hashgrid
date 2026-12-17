#!/usr/bin/env bash
# Sets up the Edgegap side of FishNet through the Edgegap API, no dashboard needed:
#   registry -> short-lived credentials -> docker push -> app + version -> matchmaker (create, start, URL + token)
#
#   export EDGEGAP_API_TOKEN="token <your API token>"      # dashboard: User Settings > Tokens
#   ./scripts/edgegap-setup.sh --image fishnet-server:<tag>   # the image the Edgegap plugin built (Containerize with Docker)
#
# Options: --image <local image>   push it and create the app version (omit to only prepare registry, app and matchmaker)
#          --tag <tag>             image tag and version name, default: UTC YYYYMMDD-HHMM
#          --app <name>            default: fishnet-webgl-matchmaker
#          --name <name>           matchmaker instance name, default: fishnet-webgl (reused when it exists)
#          --only registry|matchmaker
#          --delete                stop and delete the matchmaker instance
# Needs curl and jq. The matchmaker URL and token are printed only, never written to tracked files.
set -euo pipefail

IMAGE="${IMAGE:-}"; TAG="${EDGEGAP_TAG:-$(date -u +%Y%m%d-%H%M)}"
APP="${EDGEGAP_APP:-fishnet-webgl-matchmaker}"; NAME="${EDGEGAP_NAME:-fishnet-webgl}"; ONLY=all; DELETE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --image) IMAGE="$2"; shift 2;; --tag) TAG="$2"; shift 2;; --app) APP="$2"; shift 2;;
    --name) NAME="$2"; shift 2;; --only) ONLY="$2"; shift 2;; --delete) DELETE=1; shift;;
    *) echo "Unknown option $1" >&2; exit 1;;
  esac
done
: "${EDGEGAP_API_TOKEN:?Set EDGEGAP_API_TOKEN (the value starts with \"token \").}"
AUTH="$EDGEGAP_API_TOKEN"; case "$AUTH" in token\ *|Bearer\ *) ;; *) AUTH="token $AUTH";; esac
API="${EDGEGAP_API_URL:-https://api.edgegap.com}"
REPO="$(cd "$(dirname "$0")/.." && pwd)/Fishnet_v4.1.6R_WebGL_Matchmaker"
command -v jq >/dev/null || { echo "jq is required (https://jqlang.github.io/jq/)" >&2; exit 1; }

# call METHOD PATH [JSON]: prints the body, sets CODE; fails on >= 400 unless the status is in $OK
call() {
  local method="$1" path="$2" body="${3:-}" out
  if [ -n "$body" ]; then
    out="$(curl -sS -X "$method" "$API$path" -H "authorization: $AUTH" -H 'content-type: application/json' -d "$body" -w '\n%{http_code}')"
  else
    out="$(curl -sS -X "$method" "$API$path" -H "authorization: $AUTH" -w '\n%{http_code}')"
  fi
  CODE="${out##*$'\n'}"; BODY="${out%$'\n'*}"
  if [ "$CODE" -ge 400 ] && [[ " ${OK:-} " != *" $CODE "* ]]; then echo "$method $path -> $CODE ${BODY:0:400}" >&2; exit 1; fi
}

wait_status() { for _ in $(seq 60); do call GET "/v3/managed-services/matchmaking/instances/$1"; [ "$(jq -r .status <<<"$BODY")" = "$2" ] && return; sleep 5; done; }

registry() {
  call POST /v3/container-registry
  local host project; host="$(jq -r '.registry_host // "registry.edgegap.com"' <<<"$BODY")"; project="$(jq -r .project <<<"$BODY")"
  echo "Registry: $host/$project"
  OK=409 call POST /v1/app "$(jq -n --arg n "$APP" '{name:$n,is_active:true,image:"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="}')"
  echo "App: $APP"
  if [ -z "$IMAGE" ]; then echo "No --image given: registry and app are ready; run again with --image to push and create the version."; return; fi
  call POST /v3/container-registry/short-lived-credentials '{"label":"fishnet-setup"}'
  local cid cuser csecret remote="$host/$project/$APP:$TAG"
  cid="$(jq -r .id <<<"$BODY")"; cuser="$(jq -r .username <<<"$BODY")"; csecret="$(jq -r .secret <<<"$BODY")"
  cleanup() { OK=404 call DELETE "/v3/container-registry/short-lived-credentials/$cid" || true; docker logout "$host" >/dev/null 2>&1 || true; }
  trap cleanup EXIT
  docker tag "$IMAGE" "$remote"
  for i in 1 2 3 4; do # new credentials can take a few seconds to be accepted
    printf '%s' "$csecret" | docker login "$host" --username "$cuser" --password-stdin
    docker push "$remote" && break
    [ "$i" = 4 ] && { echo "docker push failed" >&2; exit 1; }
    sleep 5
  done
  cleanup; trap - EXIT
  local tagonly; tagonly="$(jq -n --arg t "$TAG" --arg i "$project/$APP" '{docker_tag:$t,docker_image:$i}')"
  OK=404 call PATCH "/v1/app/$APP/version/$TAG" "$tagonly"
  if [ "$CODE" = 404 ]; then
    call POST "/v1/app/$APP/version" "$(jq -n --arg t "$TAG" --arg h "$host" --arg i "$project/$APP" \
      '{name:$t,is_active:true,docker_repository:$h,registry_profile:"Edgegap",docker_tag:$t,docker_image:$i,req_cpu:1024,req_memory:2048,req_video:0,max_duration:60,
        ports:[{port:7770,protocol:"WS",to_check:true,tls_upgrade:true,name:"gameport"}]}')"
  fi
  echo "Version: $TAG (port gameport 7770/WS with TLS upgrade)"
}

matchmaker() {
  call GET '/v3/managed-services/matchmaking/instances?limit=100'
  local inst id status; inst="$(jq -c --arg n "$NAME" '[.data[]|select(.name==$n)][0] // empty' <<<"$BODY")"
  if [ "$DELETE" = 1 ]; then
    [ -z "$inst" ] && { echo "Matchmaker '$NAME' not found"; return; }
    id="$(jq -r .id <<<"$inst")"
    if [ "$(jq -r .status <<<"$inst")" != stopped ]; then call POST "/v3/managed-services/matchmaking/instances/$id/stop"; wait_status "$id" stopped; fi
    call DELETE "/v3/managed-services/matchmaking/instances/$id"; echo "Matchmaker '$NAME' deleted"; return
  fi
  if [ -z "$inst" ]; then
    local config; config="$(jq --arg a "$APP" --arg v "$TAG" 'del(.version)|.profiles|=map_values(.application.name=$a|.application.version=$v)' "$REPO/matchmaker-config.json")"
    call POST /v3/managed-services/matchmaking/instances "$(jq -n --arg n "$NAME" --argjson c "$config" \
      '{name:$n,description:"FishNet SpaceEdge sample",config:$c,tier:"free",location:null,service_version:"3.3.3"}')"
    inst="$BODY"; echo "Matchmaker '$NAME' created"
  else echo "Matchmaker '$NAME' reused (its profile keeps the application version it has; edit it with PATCH, or delete it with --delete)"; fi
  id="$(jq -r .id <<<"$inst")"; status="$(jq -r .status <<<"$inst")"
  [ "$status" != running ] && OK=409 call POST "/v3/managed-services/matchmaking/instances/$id/start"
  local url=""
  for _ in $(seq 60); do
    OK="404 409" call GET "/v3/managed-services/matchmaking/instances/$id/access"
    url="$(jq -r '.url // empty' <<<"$BODY" 2>/dev/null || true)"; [ -n "$url" ] && break; sleep 5
  done
  [ -z "$url" ] && { echo "The matchmaker did not start in time." >&2; exit 1; }
  echo; echo "Matchmaker URL:   $url"; echo "Matchmaker token: $(jq -r .token <<<"$BODY")"
  echo "Put both on the Edgegap object (Edgegap Matchmaking Client: Base Url, Auth Token), or pass -edgegapBaseUrl / -edgegapAuthToken to EdgegapSceneSetup, then tick Use Edgegap Matchmaker. Do not commit them."
  echo "Free-tier matchmakers run 3 hours; run this script again to start it again."
}

if [ "$DELETE" = 1 ]; then matchmaker
else
  [ "$ONLY" != matchmaker ] && registry
  [ "$ONLY" != registry ] && matchmaker
fi
