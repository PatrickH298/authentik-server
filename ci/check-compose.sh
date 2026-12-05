#!/usr/bin/env bash
# Static checks of compose.yml: the README's "Differences from upstream" that
# porting an upstream change could undo (a published port, a ${VAR}, the
# Docker socket, an unpinned image...). Takes seconds and starts nothing.
# It drops the env files, so it needs no secrets file and prints no secret.
# ci/smoke-test.sh checks the same properties on running containers.
# The filters below are jq programs: their $names are jq variables.
# shellcheck disable=SC2016
set -euo pipefail
cd "$(dirname "$0")/.."

status=0
check() { # <what must hold> <jq filter printing each offender>
  local what=$1 filter=$2 offenders
  offenders=$(jq -r "$filter" <<<"$config")
  if [ -n "$offenders" ]; then
    echo "FAIL: $what. Offending:"
    while IFS= read -r line; do printf '        %s\n' "$line"; done <<<"$offenders"
    status=1
  else
    echo "ok:   $what"
  fi
}

# Compose versions differ on whether --no-env-resolution still requires the
# env files to exist (CI's does), so an override drops env_file from every
# service: no Compose version looks for the secrets file, none can read it.
override=$(mktemp)
trap 'rm -f "$override"' EXIT
services=$(awk '/^services:/ { inside = 1; next }
  /^[^[:space:]#]/ { inside = 0 }
  inside && /^  [A-Za-z0-9_.-]+:/ { sub(/:.*/, ""); sub(/^ +/, ""); print }' compose.yml)
{
  echo "services:"
  for svc in $services; do printf '  %s:\n    env_file: !reset []\n' "$svc"; done
} > "$override"
compose() { docker compose -f compose.yml -f "$override" "$@"; }

compose config --quiet
echo "ok:   compose.yml is valid"
[ "$(compose config --services | sort)" = "$(sort <<<"$services")" ] \
  || { echo "FAIL: the services found in compose.yml are not the services Compose sees"; exit 1; }
config=$(compose config --no-interpolate --format json)

check "every image pinned by tag and digest" \
  '.services | to_entries[] | select(.value.image | test("^[^@$]+:[^@$]+@sha256:[0-9a-f]{64}$") | not) | "\(.key): \(.value.image)"'
check "no interpolation: no \${VAR}, no \$\$, nothing for a .env file to fill in" \
  'paths(type == "string") as $p | select(getpath($p) | contains("$")) | $p | map(tostring) | join(".")'
check "no published ports" \
  '.services | to_entries[] | select(.value.ports) | .key'
check "state bind-mounted under /srv/authentik only (no named volumes)" \
  '.services | to_entries[] | .key as $svc | .value.volumes[]? | select(.type != "bind" or (.source | startswith("/srv/authentik/") | not)) | "\($svc): \(.source // .type)"'
check "no Docker socket" \
  '.services | to_entries[] | select([.value.volumes[]?.source // ""] | any(test("docker\\.sock"))) | .key'
check "read-only root filesystem on every service" \
  '.services | to_entries[] | select(.value.read_only != true) | .key'
check "every capability dropped on every service" \
  '.services | to_entries[] | select((.value.cap_drop // []) | index("ALL") | not) | .key'
check "no-new-privileges on every service" \
  '.services | to_entries[] | select((.value.security_opt // []) | index("no-new-privileges:true") | not) | .key'
check "nothing privileged, no host namespaces" \
  '.services | to_entries[] | select(.value.privileged == true or .value.network_mode == "host" or .value.pid == "host" or .value.ipc == "host") | .key'
check "server and worker not run as root" \
  '.services | to_entries[] | select((.key == "server" or .key == "worker") and ((.value.user // "") | test("^(root|0)(:|$)"))) | .key'
check "the server's log is opted in to the ingress's CrowdSec (type authentik)" \
  '.services.server.labels as $l
   | select(($l["crowdsec.enable"] // "") != "true" or ($l["crowdsec.labels.type"] // "") != "authentik")
   | "server: crowdsec.enable=\($l["crowdsec.enable"] // "unset"), crowdsec.labels.type=\($l["crowdsec.labels.type"] // "unset")"'
check "only the server joins edge" \
  '.services | to_entries[] | select(.key != "server" and ((.value.networks // {}) | has("edge"))) | .key'
# authentik copies the base URL into its settings once, so a wrong one stays
# wrong after this file is fixed (README.md, "Base URL").
check "server and worker have the router's host as AUTHENTIK_WEB__BASE_URL" \
  '.services as $s
   | ($s.server.labels["traefik.http.routers.authentik.rule"] // "" | capture("Host\\(`(?<host>[^`]+)`\\)").host // "(no host)") as $host
   | ("server", "worker")
   | select(($s[.].environment.AUTHENTIK_WEB__BASE_URL // "") != "https://\($host)")
   | "\(.): \($s[.].environment.AUTHENTIK_WEB__BASE_URL // "unset"), expected https://\($host)"'

exit "$status"
