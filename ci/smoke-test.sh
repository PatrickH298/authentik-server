#!/usr/bin/env bash
# Starts compose.yml exactly as deployed and checks what README.md promises:
# no root, no capabilities, read-only filesystems, no published ports, only
# the server on "edge", X-Forwarded-For trusted from Traefik alone, Postgres
# without a route out, initial setup closed, idempotent re-deploys, and
# pg_dump working for backups.
#
# CI only. It creates /srv/secrets/authentik.env and /srv/authentik with
# throwaway values, and removes the stack and those directories at the end:
# never run it on the authentik VM.
set -euo pipefail
cd "$(dirname "$0")/.."

SECRETS=/srv/secrets/authentik.env
# The ingress stack's edge network and Traefik's address on it
# (traefik-crowdsec compose.yaml).
TRAEFIK_IPV4=172.30.255.2
OTHER_IPV4=172.30.255.200
# Set to false where the kernel has no IPv6 (some sandboxes); CI has it.
SMOKE_IPV6=${SMOKE_IPV6:-true}

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok:   $*"; }

[ "${CI:-}" = "true" ] || fail "CI only: set CI=true on a disposable machine, never on the authentik VM"
[ ! -e "$SECRETS" ] || fail "$SECRETS exists: refusing to touch a real host"
[ ! -e /srv/authentik ] || fail "/srv/authentik exists: refusing to touch a real host"

sudo() { if [ "$(id -u)" -eq 0 ]; then "$@"; else command sudo "$@"; fi; }

cleanup() {
  local status=$?
  if [ "$status" -ne 0 ]; then
    docker compose ps -a || true
    docker compose logs --no-color --tail 150 || true
  fi
  docker compose down --remove-orphans >/dev/null 2>&1 || true
  docker network rm edge >/dev/null 2>&1 || true
  sudo rm -rf /srv/authentik /srv/secrets
  exit "$status"
}
trap cleanup EXIT

# --- the host, as cloud-infra and README.md's first-boot steps leave it ------
sudo install -d -m 0700 -o "$(id -u)" -g "$(id -g)" /srv/secrets
(
  umask 077
  {
    echo "POSTGRES_PASSWORD=$(openssl rand -base64 36 | tr -d '\n')"
    echo "AUTHENTIK_SECRET_KEY=$(openssl rand -base64 60 | tr -d '\n')"
    echo "AUTHENTIK_BOOTSTRAP_PASSWORD=$(openssl rand -base64 24 | tr -d '\n')"
  } > "$SECRETS"
)
if [ "$SMOKE_IPV6" = "true" ]; then
  ipv6=(--ipv6 --subnet fd27:5cba:a08c:1::/64 --ip-range fd27:5cba:a08c:1:8000::/65)
else
  ipv6=()
fi
docker network create --driver bridge \
  --subnet 172.30.255.0/24 --ip-range 172.30.255.128/25 "${ipv6[@]}" edge >/dev/null

# --- configuration -------------------------------------------------------------
# --quiet throughout: the resolved configuration contains the secrets.
docker compose config --quiet
pass "compose.yml is valid"
# Captured before grep throughout: with pipefail, `cmd | grep -q` can fail
# when grep exits early and cmd gets SIGPIPE.
images=$(docker compose config --images)
image=$(grep -m1 'goauthentik/server' <<<"$images")
tag=${image#*:}
tag=${tag%%@*}

# --- first start ----------------------------------------------------------------
docker compose up -d --wait --wait-timeout 600
pass "first start: every service healthy"

[ "$(docker inspect -f '{{.State.ExitCode}}' authentik-init-1)" = 0 ] || fail "init did not exit 0"
pass "init exited 0"

logs_server() { docker compose logs --no-log-prefix server 2>&1; }
logs=$(logs_server)
grep -q "\"version\":\"$tag\"" <<<"$logs" || fail "server does not report version $tag"
pass "server reports version $tag"

# --- privileges -------------------------------------------------------------------
for svc in postgresql server worker; do
  c=authentik-$svc-1
  [ "$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' "$c")" = true ] || fail "$svc: root filesystem is writable"
  status=$(docker exec "$c" cat /proc/1/status)
  grep -qE '^CapEff:[[:space:]]+0+$' <<<"$status" || fail "$svc: main process has capabilities"
  grep -qE '^NoNewPrivs:[[:space:]]+1$' <<<"$status" || fail "$svc: no-new-privileges is off"
  mounts=$(docker inspect -f '{{range .Mounts}}{{.Source}} {{end}}' "$c")
  [[ $mounts != *docker.sock* ]] || fail "$svc: Docker socket mounted"
  [ -z "$(docker port "$c")" ] || fail "$svc: publishes ports"
done
for svc in server worker; do
  [ "$(docker inspect -f '{{.Config.User}}' "authentik-$svc-1")" != "root" ] || fail "$svc: runs as root"
  grep -qE '^Uid:[[:space:]]+1000[[:space:]]' <<<"$(docker exec "authentik-$svc-1" cat /proc/1/status)" || fail "$svc: not uid 1000"
done
pass "read-only, no capabilities, no-new-privileges, no socket, no ports; authentik as uid 1000"

[ "$(sudo stat -c %u /srv/authentik/data)" = 1000 ] || fail "/srv/authentik/data is not owned by uid 1000"
pass "/srv/authentik/data belongs to authentik"

# --- networks ----------------------------------------------------------------------
on_edge=$(docker network inspect edge -f '{{range .Containers}}{{.Name}} {{end}}')
[ "$on_edge" = "authentik-server-1 " ] || fail "edge holds '$on_edge', expected only authentik-server-1"
pass "only the server is on edge"

has_default_route() { docker exec "$1" awk 'NR > 1 && $2 == "00000000" { found = 1 } END { exit !found }' /proc/net/route; }
! has_default_route authentik-postgresql-1 || fail "postgresql has a route out"
has_default_route authentik-worker-1 || fail "worker has no route out"
pass "postgresql has no route out; the worker has one"

# A client on edge, using the authentik image's Python (no other image).
probe() { # <source address> <path> [header: value]...
  local ip=$1 path=$2
  shift 2
  docker run --rm --network edge --ip "$ip" --entrypoint python "$image" -c '
import http.client, sys
headers = {"Host": "auth.holderhub.net", "X-Forwarded-Proto": "https"}
headers.update(h.split(": ", 1) for h in sys.argv[2:])
c = http.client.HTTPConnection("authentik", 9000, timeout=10)
c.request("GET", sys.argv[1], headers=headers)
r = c.getresponse()
print(r.status, r.getheader("Location") or "")
' "$path" "$@"
}

[ "$(probe "$TRAEFIK_IPV4" /-/health/ready/)" = "200 " ] || fail "server not ready at http://authentik:9000 over edge"
pass "server answers over edge as 'authentik'"

run=$RANDOM$RANDOM
probe "$TRAEFIK_IPV4" /-/health/live/ "X-Forwarded-For: 203.0.113.9" "User-Agent: smoke-trusted-$run" >/dev/null
probe "$OTHER_IPV4" /-/health/live/ "X-Forwarded-For: 198.51.100.7" "User-Agent: smoke-untrusted-$run" >/dev/null
sleep 2
logs=$(logs_server)
trusted=$(grep "smoke-trusted-$run" <<<"$logs") || fail "no log line for the trusted probe"
untrusted=$(grep "smoke-untrusted-$run" <<<"$logs") || fail "no log line for the untrusted probe"
grep -q '"remote":"203.0.113.9"' <<<"$trusted" || fail "X-Forwarded-For from Traefik's address was not used"
grep -q "\"remote\":\"$OTHER_IPV4\"" <<<"$untrusted" || fail "X-Forwarded-For from another container on edge was believed"
pass "X-Forwarded-For believed from $TRAEFIK_IPV4 only"

root=$(probe "$TRAEFIK_IPV4" /)
case $root in
  "302 /setup"*) fail "initial setup is open despite AUTHENTIK_BOOTSTRAP_PASSWORD" ;;
  "302 "*) pass "initial setup closed: / redirects to ${root#302 }" ;;
  *) fail "unexpected answer for /: $root" ;;
esac

# --- backups ---------------------------------------------------------------------
dump_bytes=$(docker exec authentik-postgresql-1 pg_dump --username authentik --format custom authentik | wc -c)
[ "$dump_bytes" -gt 100000 ] || fail "pg_dump produced only $dump_bytes bytes"
pass "pg_dump through docker exec: $dump_bytes bytes"

# --- re-deploy, as doco-cd does on every change ----------------------------------
docker compose up -d --wait --wait-timeout 300
[ "$(docker inspect -f '{{.State.ExitCode}}' authentik-init-1)" = 0 ] || fail "init failed on the second start"
pass "second start: init idempotent, every service healthy"

echo "smoke test passed"
