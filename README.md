# authentik-server

The [authentik](https://goauthentik.io/) stack for the authentik VM: server,
worker and PostgreSQL, behind the Traefik + CrowdSec ingress stack
([traefik-crowdsec](https://github.com/PatrickH298/traefik-crowdsec)) at
**<https://auth.holderhub.net>**.

This repository is the deployed state. stack-sync on the VM
([cloud-infra](https://github.com/PatrickH298/cloud-infra)) fetches `main`
every 3 minutes and applies `compose.yml`; Renovate opens a pull request for
every image update; merging deploys it. The repository is **public**: it holds no secrets, and
must never hold one.

```
 internet ──► Traefik + CrowdSec (ingress stack) ──"edge"──► server :9000
                                                              │
                                    "backend" (internal) ─────┼─── worker ──"egress"──► SMTP, webhooks, sources
                                                              │
                                                          postgresql (no route out)
```

## Layout

| Path | What it is | Who changes it |
| --- | --- | --- |
| `compose.yml` | The file stack-sync deploys, adapted for this setup | Renovate (image tags and digests), you (everything else) |
| `upstream/compose.yml` | authentik's published compose file for the version in `compose.yml`, unmodified | The upstream workflow, on version-bump pull requests |
| `.github/workflows/upstream-compose-on-renovate.yml` | Puts upstream's file for the new version into Renovate pull requests | You |
| `.github/workflows/ci.yml` | Lint, static checks of `compose.yml`, and a smoke test that starts the stack and checks its security properties | You |
| `ci/` | The compose checks, the smoke test, and the lint tools' pinned versions and hashes | You, Renovate |
| `renovate.json` | Renovate settings | You |

## Differences from upstream

`compose.yml` differs from `upstream/compose.yml` on purpose. Keep these
differences on every upgrade.

| Upstream | Here | Why |
| --- | --- | --- |
| `${AUTHENTIK_TAG:-…}` image tags | Tag and digest, updated by Renovate | Reproducible, reviewable updates |
| Named volume for Postgres, `./data` and `./custom-templates` beside the compose file | Bind mounts under `/srv/authentik` on the data disk | Survives a VM rebuild. The checkout stack-sync deploys from is on the system disk and is recreated with the VM, so relative paths would lose the data. |
| `.env` file and `${VAR}` placeholders | `env_file: /srv/secrets/authentik.env` on every service; no placeholders; non-secret settings written out | Public repository; the only secret store is the host. authentik reads the database password from `POSTGRES_PASSWORD` (`env://`), so it is stored once. |
| Ports 9000 and 9443 published | No published ports; the server joins `edge` with the alias `authentik` | Nothing reaches authentik around CrowdSec, and nobody can forge `X-Forwarded-For` |
| authentik trusts `X-Forwarded-For` from every private range | Only from Traefik's fixed addresses on `edge` (`172.30.255.2`, `fd27:5cba:a08c:1::2`) | Any other container on `edge` could claim any client address |
| Worker with the Docker socket, `./certs` and `user: root` | None of them; a one-shot `init` service gives `/srv/authentik/data` to uid 1000 instead | The socket is root on the host. The embedded outpost needs neither, and certificates are managed in the UI. |
| Default container privileges | Read-only root filesystems, every capability dropped (Postgres keeps the five its entrypoint needs to drop to its own user), `no-new-privileges`, memory and process limits, rotated logs | Least privilege, as in the ingress stack |
| One default network | `backend` (internal) for all three, `egress` for the worker only; the server's way out is `edge` | Postgres has no route out and nothing outside the project reaches it |
| Startup analytics on | `AUTHENTIK_DISABLE_STARTUP_ANALYTICS=true` | No telemetry, as in the ingress stack |

authentik already sends `X-Frame-Options: DENY` and `Referrer-Policy:
same-origin`, which are stricter than the ingress's opt-in `secure-headers@file`,
so the router does not use it. Every router still gets the ingress's TLS,
CrowdSec bouncer and WAF, HSTS and header stripping.

## Secrets: `/srv/secrets/authentik.env`

The only secret store. On the data disk, owned by root, mode 0600, never in
this repository or in Terraform `user_data`.

| Variable | Required | What it is |
| --- | --- | --- |
| `POSTGRES_PASSWORD` | yes | Database password: Postgres sets it on first start, authentik reads it through `env://POSTGRES_PASSWORD` |
| `AUTHENTIK_SECRET_KEY` | yes | Signs sessions and tokens. Changing it signs everyone out. |
| `AUTHENTIK_BOOTSTRAP_PASSWORD` | new install, first start | Password of `akadmin`. Without it, a new install offers its setup page to whoever opens the site first (the smoke test checks this). Remove the line after the first sign-in. Not used for an [import](#importing-an-existing-authentik). |
| `AUTHENTIK_EMAIL__PASSWORD` | if email is set up | See [Email](#email-optional) |

Create it on the VM once per data disk: it survives VM rebuilds with the
rest of `/srv`. For a new install, create it before or after stack-sync's
first run (until it exists, Compose refuses to start anything and stack-sync
retries every 3 minutes).
To bring over an existing authentik, create it as in
[Importing an existing authentik](#importing-an-existing-authentik) instead.
`set -C` refuses to overwrite an existing file: a new `POSTGRES_PASSWORD` would
no longer match the database.

```bash
sudo install -d -m 0700 /srv/secrets
```

```bash
sudo sh -c 'set -C; umask 077; { echo "POSTGRES_PASSWORD=$(openssl rand -base64 36 | tr -d "\n")"; echo "AUTHENTIK_SECRET_KEY=$(openssl rand -base64 60 | tr -d "\n")"; echo "AUTHENTIK_BOOTSTRAP_PASSWORD=$(openssl rand -base64 24 | tr -d "\n")"; } > /srv/secrets/authentik.env'
```

The `akadmin` password, for the first sign-in:

```bash
sudo grep BOOTSTRAP /srv/secrets/authentik.env
```

Keep a copy of the file in your password manager: Borg holds the database but
not this file, and a restore needs the same `AUTHENTIK_SECRET_KEY`.
`POSTGRES_PASSWORD` only has to match the Postgres data directory: Postgres
reads it once, when it initialises an empty `/srv/authentik/postgres`. Never
change it while that directory exists; a restore into a fresh Postgres can use
a new one. Values must not contain `$` (Compose interpolates env files); base64
never does.

`docker compose config` prints the resolved environment, secrets included.
Use `--quiet`, and never paste its output anywhere.

## What the host must provide

The host bootstrap (cloud-infra) owns these; nothing here can do them:

- **`/srv` mounted from the data disk** before Docker starts. Everything in
  `compose.yml` points there, and the secrets file living there means nothing
  starts on an unmounted `/srv`. The disk outlives VM rebuilds, so the secrets
  file and all state are created once, not per rebuild, provided the disk
  resource has `prevent_destroy`, the bootstrap formats the disk only when it
  has no filesystem, and it waits for Terraform to attach the disk before
  mounting it.
- **The ingress stack running first**: it creates the `edge` network. On
  this host its `COMPOSE_FILE` includes `overlays/crowdsec-authentik.yaml`
  ([below](#crowdsec-bans-for-failed-sign-ins)).
- **stack-sync** deploying this repository's `main` (cloud-infra's
  `hosts/authentik/stacks.json`, with a 15-minute `wait_timeout` for the first
  start's migrations). It runs Compose on the host, so `env_file` and the bind
  mounts are read from the host's `/srv` directly.
- **DNS**: `auth.holderhub.net` A and AAAA records to the VM (Cloudflare, grey
  cloud). The ingress obtains the certificate.
- **Docker 28+ and Compose 2.30+** (`start_interval`, `env_file` with `required`).

## First deploy (new install)

To bring over an existing authentik instead, skip this and follow
[Importing an existing authentik](#importing-an-existing-authentik).

1. Create the secrets file (above), with `AUTHENTIK_BOOTSTRAP_PASSWORD`.
2. Let stack-sync deploy (`sudo stack-sync status`), or check from the VM:

   ```bash
   docker ps --filter label=com.docker.compose.project=authentik --format 'table {{.Names}}\t{{.Status}}'
   ```

   `authentik-server-1`, `-worker-1` and `-postgresql-1` healthy;
   `authentik-init-1` exited. The first start applies every migration: two
   minutes or more.
3. Sign in at <https://auth.holderhub.net> as `akadmin` with the bootstrap
   password. Create your own administrator account with MFA, then deactivate
   `akadmin`. Deactivate, don't delete: authentik recreates a missing
   `akadmin`, active and in the `authentik Admins` group.
4. Remove the `AUTHENTIK_BOOTSTRAP_PASSWORD` line from the secrets file. It
   only takes effect on the first start.

## Importing an existing authentik

To move an existing authentik onto this host instead of starting fresh. The
procedure was tested end to end, from authentik's own compose file on the old
side to this stack.

authentik must never start here on an empty database: that would be a new
install, offering its setup page to whoever opens the site first. So the
database is restored into Postgres before authentik starts, and no bootstrap
password is involved.

### Before you start

- **The same authentik version on both sides.** Upgrade the old server to the
  version in `compose.yml` (2026.8.7 today), following authentik's upgrade
  notes; if the old one is newer, update `compose.yml` first. authentik only
  migrates forward.
- **Postgres 16 or older on the old server**
  (`docker compose exec postgresql postgres --version`). A dump from a newer
  Postgres does not restore into 16.
- **DNS stays on the old server** until the new one is checked. Terraform
  manages the `auth.holderhub.net` records, so the apply that creates them is
  the cutover: add them in a later change than the VM, or expect them to move
  when the VM is created. Records for the name that already exist in
  Cloudflare outside Terraform must be deleted or `terraform import`ed then.
- **Downtime** runs from the dump to the DNS switch. Changes made on the old
  server after the dump would be lost, so its server and worker stay stopped
  from then on.

### On the old server

In its compose directory. If its `.env` sets `PG_USER` or `PG_DB`, use those
names instead of `authentik` here.

1. Check that it counts as set up. It must print `true`; anything else, stop:
   this host would offer its setup page publicly.

   ```bash
   docker compose exec -T postgresql psql --username authentik --dbname authentik --tuples-only --no-align --command "select flags->>'setup' from authentik_tenants_tenant where schema_name = 'public'"
   ```

2. Stop authentik, keeping Postgres running:

   ```bash
   docker compose stop server worker
   ```

3. Dump the database and archive the media:

   ```bash
   (umask 077; docker compose exec -T postgresql pg_dump --username authentik --format custom authentik > authentik.dump)
   ```

   ```bash
   (umask 077; sudo tar -czf - -C data . > authentik-data.tgz)
   ```

   If the old compose file still mounts `./media` rather than `./data`, archive
   that directory as `media` instead: `sudo tar -czf - media > authentik-data.tgz`.

4. Note the secret key, the value after `=`:

   ```bash
   grep '^AUTHENTIK_SECRET_KEY=' .env
   ```

5. Copy both files to the new VM:

   ```bash
   scp authentik.dump authentik-data.tgz admin@<new VM>:
   ```

The dump holds every user's password hash and authentik's private keys: keep
it off shared storage and out of any repository (this one ignores `*.dump`
and `*.tgz`), and delete every copy when done.

### On the new VM

Over SSH, in the directory holding the two files.

1. Pause stack-sync for the duration. Otherwise it may start authentik on
   the empty database, or restart it in the middle of the restore. The pause
   survives reboots; running containers are not touched:

   ```bash
   sudo stack-sync pause importing authentik
   ```

2. Create the secrets file: the old secret key, a new database password, no
   bootstrap password. Paste the key without quotes; if it contains `$`, write
   each one as `$$` in the file.

   ```bash
   sudo install -d -m 0700 /srv/secrets
   ```

   ```bash
   read -rsp 'AUTHENTIK_SECRET_KEY: ' OLD_KEY; echo
   ```

   ```bash
   printf '%s\n' "$OLD_KEY" | sudo sh -c 'set -C; umask 077; read -r key; { echo "POSTGRES_PASSWORD=$(openssl rand -base64 36 | tr -d "\n")"; echo "AUTHENTIK_SECRET_KEY=$key"; } > /srv/secrets/authentik.env'; unset OLD_KEY
   ```

3. Fetch this repository's compose file, to run the stack by hand until
   stack-sync takes over. Same project and container names as stack-sync's,
   so stack-sync adopts the containers instead of replacing them.

   ```bash
   curl -fsSLo /tmp/authentik-compose.yml https://raw.githubusercontent.com/PatrickH298/authentik-server/main/compose.yml
   ```

4. Start Postgres alone. It initialises an empty `authentik` database.

   ```bash
   docker compose -f /tmp/authentik-compose.yml up -d --wait postgresql
   ```

5. Restore the dump, all or nothing:

   ```bash
   docker exec -i authentik-postgresql-1 pg_restore --username authentik --dbname authentik --no-owner --role authentik --single-transaction < authentik.dump
   ```

6. Check the restored database counts as set up (`true`), as on the old server:

   ```bash
   docker exec authentik-postgresql-1 psql --username authentik --dbname authentik --tuples-only --no-align --command "select flags->>'setup' from authentik_tenants_tenant where schema_name = 'public'"
   ```

7. Put the media in place, owned by authentik's uid:

   ```bash
   sudo install -d -m 0750 -o 1000 -g 1000 /srv/authentik/data
   ```

   ```bash
   sudo tar -xzf authentik-data.tgz -C /srv/authentik/data && sudo chown -R 1000:1000 /srv/authentik/data
   ```

8. Start the rest and wait until it is healthy:

   ```bash
   docker compose -f /tmp/authentik-compose.yml up -d --wait
   ```

9. Hand over to stack-sync:

   ```bash
   sudo stack-sync resume
   ```

10. Test before switching DNS, from your own machine:

    ```bash
    curl --resolve auth.holderhub.net:443:<new VM IPv4> https://auth.holderhub.net/-/health/ready/
    ```

    With the ingress's wildcard certificate this works before DNS moves;
    without it, Traefik can only get a certificate once DNS points here (add
    `-k` until then). To sign in before the switch, add the name to your
    machine's hosts file. Your existing accounts and passwords work.

11. Switch DNS, then delete `authentik.dump`, `authentik-data.tgz` and
    `/tmp/authentik-compose.yml` on both hosts.

**If authentik already started here on an empty database** (the secrets file
existed before the import): pause stack-sync and then
`docker stop authentik-server-1 authentik-worker-1`. Put the old
`AUTHENTIK_SECRET_KEY` in the secrets file in place of the new one, and remove
any `AUTHENTIK_BOOTSTRAP_PASSWORD` line (`sudoedit /srv/secrets/authentik.env`;
leave `POSTGRES_PASSWORD` alone). Replace the empty database, then continue
from step 3. Step 8 recreates the server and worker with the changed secrets.

```bash
docker exec authentik-postgresql-1 dropdb --username authentik authentik && docker exec authentik-postgresql-1 createdb --username authentik --owner authentik authentik
```

**After the import:**

- If the old install had no `akadmin` (deleted or renamed), authentik
  recreates one: active, in `authentik Admins`, without a usable password.
  Deactivate it.
- Outposts on other hosts reconnect through the host name, with their
  existing tokens, once DNS moves. A *Local Docker connection* integration
  (the old server's Docker socket) has no socket here: delete it under
  **Outposts → Integrations** once no outpost depends on it.
- Keep the old server's data until you are satisfied, then shut it down.

## State and backups

| Path on the VM | Holds | Backup |
| --- | --- | --- |
| `/srv/secrets/authentik.env` | Secrets | Password manager (above) |
| `/srv/authentik/postgres` | Raw Postgres data | Excluded: the database is backed up with `pg_dump` instead |
| `/srv/authentik/data` | Uploaded media (icons, backgrounds), owned by uid 1000 | Files |
| `/srv/authentik/custom-templates` | Custom email and page templates (read-only in the containers) | Files |

For borgmatic on the host (in cloud-infra's configuration):

```yaml
source_directories:
  - /srv/authentik
exclude_patterns:
  - /srv/authentik/postgres
postgresql_databases:
  - name: authentik
    username: authentik
    pg_dump_command: docker exec authentik-postgresql-1 pg_dump
    pg_restore_command: docker exec -i authentik-postgresql-1 pg_restore
    psql_command: docker exec -i authentik-postgresql-1 psql
```

The dump runs over Postgres's local socket inside the container, so it needs
no password and no published port. The smoke test runs the same `pg_dump`.

**Restoring onto an empty data disk** works like an
[import](#importing-an-existing-authentik), with Borg in place of the old
server, and for the same reason never lets authentik start on an empty
database: pause stack-sync, put the secrets file back from your password manager,
start Postgres alone (import steps 3 and 4), restore the database with
`borgmatic restore --archive latest` and `/srv/authentik/data` and
`custom-templates` with `borgmatic extract` (ownership is kept), then start
the rest and resume stack-sync (import steps 8 and 9).

## Upgrading authentik

Renovate opens one pull request per update; the server, worker and `init`
images change together. On a pull request that changes the authentik version,
the upstream workflow commits authentik's compose file for the new version to
`upstream/compose.yml`, so the pull request shows what changed upstream.

| Outcome | What you see | What it means |
| --- | --- | --- |
| Version unchanged | Job summary: version unchanged | Digest-only or Postgres update: review it as a normal Renovate pull request |
| Upstream unchanged | Job summary: did not change | This release needs no compose changes |
| Upstream changed | A commit by `github-actions[bot]` touching `upstream/compose.yml`; the diff in the job summary | Port what applies to `compose.yml` |
| Version mismatch | Failed job | The fetched file is for another version: re-run the job later |

The workflow fetches the file from authentik's release tag
(`version/<version>/lifecycle/container/compose.yml` on GitHub), which is the
file docs.goauthentik.io publishes, byte for byte, and exists as soon as the
release does. The docs site only ever serves the newest release line, so a
patch for an older line could never match there. If authentik moves the file,
the workflow falls back to the docs URL.

Patches for the running line (2026.8.7 to 2026.8.8) and the next line (2026.8
to 2026.10) come as separate pull requests.

Before merging:

- [ ] Read authentik's release notes, and for a new release line its upgrade notes, especially anything breaking or needing manual steps.
- [ ] Check the `upstream/compose.yml` diff or the job summary. For each change:
  - new or changed environment variables: add them to `compose.yml`, or to the secrets file if they hold secrets;
  - new services or volumes: add them, bind-mounted under `/srv/authentik` (and check borgmatic covers them);
  - a changed volume path inside a container: change the container side of the bind mount;
  - Postgres's default image: never copy a major version change ([below](#postgres-major-upgrades));
  - published ports, the Docker socket, `/certs`, `user: root`, `.env` and `${VAR}`: leave them out, this setup replaces them on purpose.
- [ ] Commit your changes to `compose.yml` on the Renovate branch. Renovate keeps managing the branch after the workflow's commit (`gitIgnoredAuthors`), and if it rebases, the workflow commits again.
- [ ] Check CI on the pull request's latest commit: `Compose config` catches a port, placeholder or socket copied from upstream, and the smoke test boots the new version with this repository's hardening.
- [ ] For a new release line, confirm last night's borgmatic backup succeeded.
- [ ] Merge. stack-sync deploys within about 3 minutes.
- [ ] Sign in, check the version in the admin interface, and check whatever relies on authentik.

`Lint`, `Compose config` and `Smoke test` work as required status checks.
A commit pushed with the workflow's token starts no workflow by itself, so the
upstream workflow starts CI on its own commit through `workflow_dispatch`, and
the checks report on every head of the pull request.

### Postgres major upgrades

Renovate never proposes them (a major upgrade needs a dump and restore, never
a plain image bump). When upstream moves to a new major: take a fresh `pg_dump`,
stop the stack, start the new major on an empty `/srv/authentik/postgres`,
restore, and change the image in its own pull request.

## Forward authentication

The server's labels define the middleware `authentik@docker` (the embedded
outpost, forward auth in single-application mode). It serves applications **on
this VM only**: an application opts in with
`traefik.http.routers.<app>.middlewares=authentik@docker`, plus a router for
``Host(`<app host>`) && PathPrefix(`/outpost.goauthentik.io/`)`` pointing at
the `authentik` service.

ip-valet runs on its own VM, behind its own Traefik, and cannot use it. Nor can
its Traefik send forward-auth requests to `https://auth.holderhub.net`: this
VM's Traefik treats ip-valet's Traefik like any client and drops the
`X-Forwarded-Host` and `X-Forwarded-Uri` headers that tell authentik which
application and URL a request is for. Run an authentik **proxy outpost** on the
ip-valet VM instead (`ghcr.io/goauthentik/proxy`, with an outpost token from
this authentik in that VM's secrets), and point ip-valet's forward-auth
middleware at it.

## Base URL

authentik builds the links it generates from its **Base URL** setting, and
2026.11 and later refuse to start without one. `compose.yml` sets
`AUTHENTIK_WEB__BASE_URL` to `https://auth.holderhub.net`, the router's host,
on the server and the worker.

authentik copies that value into the setting only while the setting is
empty: on a new install, or on the first start of an install that had none.
After that the variable does nothing. A value set earlier in the admin
interface stays, so check it there (**System → Settings**). To move authentik
to another host name, change the setting there, then the router's host and
this variable to match.

`Compose config` checks that the variable is the router's host, on both
services: a wrong value would be copied once and then stay. The smoke test
checks that the setting holds it after the first start.

## Email (optional)

Not configured yet. To send email (recovery, notifications), add the
non-secret settings to `x-authentik-environment` in `compose.yml`, for example
`AUTHENTIK_EMAIL__HOST`, `AUTHENTIK_EMAIL__PORT`, `AUTHENTIK_EMAIL__USERNAME`,
`AUTHENTIK_EMAIL__USE_TLS` and `AUTHENTIK_EMAIL__FROM`, and
`AUTHENTIK_EMAIL__PASSWORD` to the secrets file. The worker sends mail through
the `egress` network.

## CrowdSec bans for failed sign-ins

The ingress's CrowdSec reads the server's log (its `crowdsec.*` labels) and
bans, for 4 hours on every site of this host, an address that:

- fails to sign in more than 5 times in quick succession (5 leak out every
  100 seconds), wrong passwords and unknown usernames alike;
- or tries more than 5 different usernames within about 5 minutes.

The parser and scenarios are the community hub collection `firix/authentik`,
vendored and pinned in the ingress repository
([`crowdsec/authentik/`](https://github.com/PatrickH298/traefik-crowdsec/tree/main/crowdsec/authentik))
and loaded through its `overlays/crowdsec-authentik.yaml`, which this host's
ingress `.env` (cloud-infra) lists in `COMPOSE_FILE`. Other hosts leave the
overlay out. Without it, the labels do nothing: CrowdSec reads the lines and
ignores them.

The address banned is the one authentik logs. That is the client's only
because authentik trusts `X-Forwarded-For` from Traefik's addresses alone
(`AUTHENTIK_LISTEN__TRUSTED_PROXY_CIDRS`): otherwise anyone could put an
address of their choice in the header and have it banned.

Allowlist your own addresses so a run of typos cannot lock you out
([operations.md](https://github.com/PatrickH298/traefik-crowdsec/blob/main/docs/operations.md#crowdsec-day-to-day)
in the ingress repository), and lift a ban if one happens:

```bash
docker exec ingress-crowdsec-1 cscli decisions delete --ip <address>
```

The smoke test fails real sign-ins and replays the server's log through the
ingress's CrowdSec image and vendored files, so an authentik release that
changes what it logs fails CI on its upgrade pull request.

## Day to day

stack-sync owns the deployment: change things through pull requests. On the
VM, for looking:

```bash
docker logs --tail 100 authentik-server-1
```

```bash
docker logs --tail 100 authentik-worker-1
```

```bash
docker stats --no-stream $(docker ps -q --filter label=com.docker.compose.project=authentik)
```

## CI

`ci.yml` runs on every pull request, on `main`, and on every commit the
upstream workflow pushes:

- **Lint**: yamllint, shellcheck, actionlint, zizmor, and a check that
  `upstream/compose.yml` is byte for byte authentik's file for its version.
- **Compose config** (`ci/check-compose.sh`): static checks of `compose.yml`
  against [Differences from upstream](#differences-from-upstream), in seconds
  and without starting anything or reading secrets: valid; images pinned by
  digest; no interpolation; no published ports; state only under
  `/srv/authentik`; no Docker socket; read-only, no capabilities and
  `no-new-privileges` on every service; nothing privileged; server and worker
  not root; only the server on `edge`; the base URL is the router's host; the
  server's log opted in to CrowdSec. It
  names the exact key that breaks a rule.
- **Smoke test** (`ci/smoke-test.sh`): starts `compose.yml` as deployed, on a
  runner with throwaway secrets and an `edge` network addressed like the
  ingress's, and checks every service healthy and the reported version; the
  Base URL setting; read-only root filesystems, no capabilities, no Docker
  socket, no published ports; authentik as uid 1000; only the server on `edge`; Postgres without a
  route out; `X-Forwarded-For` believed from Traefik's addresses only, over IPv4 and IPv6; initial
  setup closed; failed sign-ins getting the client banned by the ingress's
  CrowdSec image with its vendored `firix/authentik` files (taken from the
  ingress's `main`), and never Traefik's own addresses; `pg_dump` working; and
  a second start (as stack-sync does on every deploy) succeeding.

Actions are pinned by commit SHA and the lint tools by hash; Renovate keeps
them current in one grouped pull request, which merges itself once the
required checks pass (a major update waits for your review). No image update
merges itself.
