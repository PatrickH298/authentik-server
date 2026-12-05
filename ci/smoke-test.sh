#!/usr/bin/env bash
# Starts compose.yml exactly as deployed and checks what README.md promises:
# the Base URL setting, no root, no capabilities, read-only filesystems, no
# published ports, only the server on "edge", X-Forwarded-For trusted from
# Traefik alone, Postgres without a route out, initial setup closed, failed
# sign-ins getting the client banned by the ingress's CrowdSec, idempotent
# re-deploys, and pg_dump working for backups.
#
# CI only. It creates /srv/secrets/authentik.env and /srv/authentik with
# throwaway values, and removes the stack and those directories at the end:
# never run it on the authentik VM.
set -euo pipefail
cd "$(dirname "$0")/.."

SECRETS=/srv/secrets/authentik.env
# The ingress stack's edge network and Traefik's addresses on it
# (traefik-crowdsec compose.yaml), and an untrusted client's. All outside the
# ranges Docker assigns from, so nothing else can hold them.
TRAEFIK_IPV4=172.30.255.2
TRAEFIK_IPV6=fd27:5cba:a08c:1::2
OTHER_IPV4=172.30.255.100
OTHER_IPV6=fd27:5cba:a08c:1::100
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
  docker rm -f authentik-smoke-crowdsec authentik-smoke-crowdsec-staging >/dev/null 2>&1 || true
  docker compose down --remove-orphans >/dev/null 2>&1 || true
  docker network rm edge >/dev/null 2>&1 || true
  sudo rm -rf /srv/authentik /srv/secrets
  if [ -n "${work:-}" ]; then sudo rm -rf "$work"; fi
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

# authentik fills its Base URL setting from AUTHENTIK_WEB__BASE_URL while the
# setting is empty. 2026.11 and later refuse to start without one, and keep it
# in their own table; 2026.8 kept it in the tenant row.
sql() { docker exec authentik-postgresql-1 psql --username authentik --dbname authentik --tuples-only --no-align --command "$1"; }
base_url=$(sql "select base_url from authentik_admin_systemsettings" 2>/dev/null) \
  || base_url=$(sql "select base_url from authentik_tenants_tenant where schema_name = 'public'")
[ "$base_url" = "https://auth.holderhub.net" ] || fail "the Base URL setting is '$base_url', expected https://auth.holderhub.net"
pass "Base URL setting: $base_url"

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
# Source addresses come from $from (docker run options); the client connects
# to <target>, a name or an address.
probe() { # <target> <path> [header: value]...
  local target=$1 path=$2
  shift 2
  docker run --rm --network edge "${from[@]}" --entrypoint python "$image" -c '
import http.client, sys
headers = {"Host": "auth.holderhub.net", "X-Forwarded-Proto": "https"}
headers.update(h.split(": ", 1) for h in sys.argv[3:])
c = http.client.HTTPConnection(sys.argv[1], 9000, timeout=10)
c.request("GET", sys.argv[2], headers=headers)
r = c.getresponse()
print(r.status, r.getheader("Location") or "")
' "$target" "$path" "$@"
}
# Traefik's addresses, in every family edge has.
traefik_from=(--ip "$TRAEFIK_IPV4")
[ "$SMOKE_IPV6" != "true" ] || traefik_from+=(--ip6 "$TRAEFIK_IPV6")

from=("${traefik_from[@]}")
[ "$(probe authentik /-/health/ready/)" = "200 " ] || fail "server not ready at http://authentik:9000 over edge"
pass "server answers over edge as 'authentik'"

# Traefik may reach the server over either family: check the trust boundary
# in each, aimed at the server's own address so the family is certain.
edge_ip() { docker inspect -f "{{with index .NetworkSettings.Networks \"edge\"}}{{.$1}}{{end}}" authentik-server-1; }
check_trust() { # <family> <server address> <trusted source> <untrusted source>
  local family=$1 server=$2 trusted_ip=$3 other_ip=$4 run=$RANDOM$RANDOM flag
  [ "$family" = v4 ] && flag=--ip || flag=--ip6
  from=("$flag" "$trusted_ip")
  probe "$server" /-/health/live/ "X-Forwarded-For: 203.0.113.9" "User-Agent: smoke-trusted-$family-$run" >/dev/null
  from=("$flag" "$other_ip")
  probe "$server" /-/health/live/ "X-Forwarded-For: 198.51.100.7" "User-Agent: smoke-untrusted-$family-$run" >/dev/null
  sleep 2
  logs=$(logs_server)
  trusted=$(grep "smoke-trusted-$family-$run" <<<"$logs") || fail "$family: no log line for the trusted probe"
  untrusted=$(grep "smoke-untrusted-$family-$run" <<<"$logs") || fail "$family: no log line for the untrusted probe"
  grep -q '"remote":"203.0.113.9"' <<<"$trusted" \
    || fail "$family: X-Forwarded-For from Traefik's address $trusted_ip was not used"
  # A dual-stack listener may see an IPv4 client as ::ffff:<address>.
  grep -qE "\"remote\":\"(::ffff:)?$other_ip\"" <<<"$untrusted" \
    || fail "$family: X-Forwarded-For from another container on edge ($other_ip) was believed"
  pass "$family: X-Forwarded-For believed from $trusted_ip only"
}
check_trust v4 "$(edge_ip IPAddress)" "$TRAEFIK_IPV4" "$OTHER_IPV4"
if [ "$SMOKE_IPV6" = "true" ]; then
  server_v6=$(edge_ip GlobalIPv6Address)
  [ -n "$server_v6" ] || fail "the server has no IPv6 address on edge"
  check_trust v6 "$server_v6" "$TRAEFIK_IPV6" "$OTHER_IPV6"
fi

# The bootstrap password marks a new install as set up. Since 2026.11 each
# server process keeps the setting in memory for 15 s
# (AUTHENTIK_CACHE__TIMEOUT_SYSTEM_SETTINGS), then answers once more from the
# old copy while it refreshes it: a process that read it before the bootstrap
# still sends / to /setup for a while. So ask until a minute has passed; a
# setup page still open then fails.
from=("${traefik_from[@]}")
waited=0
while root=$(probe authentik /); [[ $root == "302 /setup"* ]] && [ "$waited" -lt 60 ]; do
  sleep 2
  waited=$((waited + 2))
done
case $root in
  "302 /setup"*) fail "initial setup is still open ${waited} s later, despite AUTHENTIK_BOOTSTRAP_PASSWORD" ;;
  "302 "*) pass "initial setup closed: / redirects to ${root#302 } (after ${waited} s)" ;;
  *) fail "unexpected answer for /: $root" ;;
esac

# --- CrowdSec: failed sign-ins get the client banned ---------------------------
# On the authentik VM, the ingress's CrowdSec reads this server's log (the
# crowdsec.* labels in compose.yml) with the parser and scenarios that
# traefik-crowdsec loads through overlays/crowdsec-authentik.yaml. Fail
# sign-ins through the real login flow, then replay the server's log through
# that CrowdSec image and those files, both taken from the ingress's main
# branch: an authentik release that changes what it logs fails here, on its
# upgrade pull request, instead of silently ending the bans.
# INGRESS_RAW: another copy of the ingress repository, such as a branch's.
ingress_raw=${INGRESS_RAW:-https://raw.githubusercontent.com/PatrickH298/traefik-crowdsec/main}
fetch() { curl --fail --silent --show-error --proto '=https' --retry 3 --max-time 60 "$@"; }
work=$(mktemp -d)
mkdir -p "$work/vendored"
ingress_compose=$(fetch "$ingress_raw/compose.yaml")
crowdsec_image=$(grep -m1 -oE 'crowdsecurity/crowdsec:[^[:space:]]+' <<<"$ingress_compose") \
  || fail "no CrowdSec image in the ingress's compose.yaml"
for file in authentik-logs.yaml authentik-bf.yaml SHA256SUMS; do
  fetch -o "$work/vendored/$file" "$ingress_raw/crowdsec/authentik/$file"
done
(cd "$work/vendored" && sha256sum --check --strict --quiet SHA256SUMS) \
  || fail "the ingress's vendored CrowdSec files do not match its SHA256SUMS"
pass "the ingress's CrowdSec ($crowdsec_image) and its vendored firix/authentik files"

# One failed sign-in per username, walking the login flow as the web
# interface does, from Traefik's addresses with the given client in
# X-Forwarded-For. Prints the challenge each attempt ends on.
login_py='
import http.client, json, sys, time
client, usernames = sys.argv[1], sys.argv[2:]
flow = "/api/v3/flows/executor/default-authentication-flow/?query=next%3D%2F"
def request(cookies, method, path, body=None, tries=15):
    headers = {"Host": "auth.holderhub.net", "X-Forwarded-Proto": "https",
               "X-Forwarded-For": client, "Content-Type": "application/json",
               "Accept": "application/json", "Origin": "https://auth.holderhub.net"}
    if cookies:
        headers["Cookie"] = "; ".join(f"{k}={v}" for k, v in cookies.items())
    c = http.client.HTTPConnection("authentik", 9000, timeout=20)
    c.request(method, path, body=None if body is None else json.dumps(body), headers=headers)
    r = c.getresponse()
    for k, v in r.getheaders():
        if k.lower() == "set-cookie":
            name, value = v.split(";", 1)[0].split("=", 1)
            cookies[name] = value
    data = r.read()
    # A submission is answered with a redirect to fetch the next challenge.
    if r.status in (301, 302, 303) and r.getheader("Location"):
        return request(cookies, "GET", r.getheader("Location"))
    try:
        if r.status < 500:
            return json.loads(data)
    except ValueError:
        pass
    # While a backend worker restarts, the server answers with its HTML
    # "starting" page: wait and ask again.
    if tries > 1:
        time.sleep(2)
        return request(cookies, method, path, body, tries - 1)
    sys.exit(f"{method} {path}: {r.status} {data[:200]!r}")
for username in usernames:
    cookies = {}
    request(cookies, "GET", flow)
    challenge = request(cookies, "POST", flow, {"component": "ak-stage-identification", "uid_field": username})
    if challenge.get("component") == "ak-stage-password":
        challenge = request(cookies, "POST", flow, {"component": "ak-stage-password", "password": "wrong-password"})
    print(username, challenge.get("component"), json.dumps(challenge.get("response_errors", {})))
'
login_failures() { # <client address> <username>...
  docker run --rm --network edge "${traefik_from[@]}" --entrypoint python "$image" -c "$login_py" "$@"
}
attacker=203.0.113.50 # wrong passwords for a real user
prober=198.51.100.60  # usernames that do not exist
attempts=$(login_failures "$attacker" akadmin akadmin akadmin akadmin akadmin akadmin)
attempts+=$'\n'$(login_failures "$prober" admin root alice bob carol dave)
[ "$(grep -c 'ak-stage-password .*"invalid"' <<<"$attempts")" = 12 ] \
  || fail "expected 12 refused passwords, got: $attempts"
pass "12 sign-ins refused through the login flow"

sleep 2
logs_server > "$work/server.log"
failed_by=$(jq -Rr 'fromjson? | select(.action == "login_failed") | .client_ip' "$work/server.log" | sort | uniq -c)
failed_count() { awk -v ip="$1" '$2 == ip { print $1 }' <<<"$failed_by"; }
if [ "$(failed_count "$attacker")" != 6 ] || [ "$(failed_count "$prober")" != 6 ]; then
  fail "authentik did not log 6 login_failed events for each client: $failed_by"
fi
pass "authentik logs each failure with the client's address, not Traefik's"

# CrowdSec as the ingress runs it, minus the image's start script, which
# would fetch hub updates: its staged configuration, the two vendored files
# where the overlay mounts them, and the log read once from a file.
docker create --name authentik-smoke-crowdsec-staging "$crowdsec_image" >/dev/null
docker cp -q authentik-smoke-crowdsec-staging:/staging/etc/crowdsec "$work/etc"
docker cp -q authentik-smoke-crowdsec-staging:/staging/var/lib/crowdsec "$work/var"
docker rm authentik-smoke-crowdsec-staging >/dev/null
cp "$work/vendored/authentik-logs.yaml" "$work/etc/parsers/s01-parse/firix-authentik-logs.yaml"
cp "$work/vendored/authentik-bf.yaml" "$work/etc/scenarios/firix-authentik-bf.yaml"
printf '%s\n' 'source: file' 'filenames: [/logs/server.log]' 'mode: cat' 'labels:' '  type: authentik' \
  > "$work/etc/acquis.d/authentik-smoke.yaml"
docker run -d --name authentik-smoke-crowdsec --network none \
  -v "$work/etc:/etc/crowdsec" -v "$work/var:/var/lib/crowdsec" -v "$work/server.log:/logs/server.log:ro" \
  --entrypoint sh "$crowdsec_image" \
  -c 'cscli machines add smoke --auto --force >/dev/null && exec crowdsec -c /etc/crowdsec/config.yaml' >/dev/null
cscli() { docker exec authentik-smoke-crowdsec cscli "$@"; }
decisions='null'
for _ in $(seq 1 45); do
  decisions=$(cscli decisions list -o json 2>/dev/null || echo null)
  jq -e --arg a "$attacker" --arg p "$prober" \
    '[.[]?.decisions[]?.value] | index($a) != null and index($p) != null' <<<"$decisions" >/dev/null && break
  sleep 2
done
banned_for() { # <address> <scenario prefix>
  jq -e --arg ip "$1" --arg s "$2" \
    '[.[]?.decisions[]? | select(.value == $ip and (.scenario | startswith($s)))] | length > 0' <<<"$decisions" >/dev/null
}
banned_for "$attacker" firix/authentik-bf || fail "no firix/authentik-bf ban for $attacker; decisions: $decisions"
pass "6 wrong passwords: $attacker banned by firix/authentik-bf"
alerts=$(cscli alerts list -o json)
jq -e --arg ip "$prober" '[.[] | select(.source.ip == $ip and .scenario == "firix/authentik-bf_user-enum")] | length > 0' \
  <<<"$alerts" >/dev/null || fail "no firix/authentik-bf_user-enum alert for $prober"
banned_for "$prober" firix/authentik-bf || fail "no ban for $prober"
pass "6 unknown usernames: $prober banned (user enumeration)"
for traefik in "$TRAEFIK_IPV4" "$TRAEFIK_IPV6"; do
  ! banned_for "$traefik" "" || fail "Traefik's address $traefik was banned"
done
pass "no ban on Traefik's own addresses"
docker rm -f authentik-smoke-crowdsec >/dev/null

# --- backups ---------------------------------------------------------------------
dump_bytes=$(docker exec authentik-postgresql-1 pg_dump --username authentik --format custom authentik | wc -c)
[ "$dump_bytes" -gt 100000 ] || fail "pg_dump produced only $dump_bytes bytes"
pass "pg_dump through docker exec: $dump_bytes bytes"

# --- re-deploy, as stack-sync does on every change -------------------------------
docker compose up -d --wait --wait-timeout 300
[ "$(docker inspect -f '{{.State.ExitCode}}' authentik-init-1)" = 0 ] || fail "init failed on the second start"
pass "second start: init idempotent, every service healthy"

echo "smoke test passed"
