# authentik-server

The [authentik](https://goauthentik.io/) stack for the authentik VM: server,
worker and PostgreSQL, behind the Traefik + CrowdSec ingress stack
([traefik-crowdsec](https://github.com/PatrickH298/traefik-crowdsec)) at
**<https://auth.holderhub.net>**.

This repository is the deployed state. doco-cd on the VM polls `main` and
applies `compose.yml`; Renovate opens a pull request for every image update;
merging deploys it. The repository is **public**: it holds no secrets, and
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
| `compose.yml` | The file doco-cd deploys, adapted for this setup | Renovate (image tags and digests), you (everything else) |
| `upstream/compose.yml` | authentik's published compose file for the version in `compose.yml`, unmodified | The upstream workflow, on version-bump pull requests |
| `.doco-cd.yml` | doco-cd deployment settings: project name, compose file, timeout | You |
| `.github/workflows/upstream-compose-on-renovate.yml` | Puts upstream's file for the new version into Renovate pull requests | You |
| `.github/workflows/ci.yml` | Lint, and a smoke test that starts the stack and checks its security properties | You |
| `ci/` | The smoke test and the lint tools' pinned versions and hashes | You, Renovate |
| `renovate.json` | Renovate settings | You |

## Differences from upstream

`compose.yml` differs from `upstream/compose.yml` on purpose. Keep these
differences on every upgrade.

| Upstream | Here | Why |
| --- | --- | --- |
| `${AUTHENTIK_TAG:-…}` image tags | Tag and digest, updated by Renovate | Reproducible, reviewable updates |
| Named volume for Postgres, `./data` and `./custom-templates` beside the compose file | Bind mounts under `/srv/authentik` on the data disk | Survives a VM rebuild. doco-cd checks out every revision into a new directory, so relative paths would lose the data at the next deploy. |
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
| `AUTHENTIK_BOOTSTRAP_PASSWORD` | first start | Password of `akadmin`. Without it, a new install offers `/if/flow/initial-setup/` to whoever opens the site first (the smoke test checks this). Remove the line after the first sign-in. |
| `AUTHENTIK_EMAIL__PASSWORD` | if email is set up | See [Email](#email-optional) |

Create it on the VM once, before or after doco-cd's first poll (until it
exists, Compose refuses to start anything and doco-cd retries). `set -C`
refuses to overwrite an existing file: a new `POSTGRES_PASSWORD` would no
longer match the database.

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
not this file, and a restore needs the same `POSTGRES_PASSWORD` and
`AUTHENTIK_SECRET_KEY`. Values must not contain `$` (Compose interpolates env
files); base64 never does.

`docker compose config` prints the resolved environment, secrets included.
Use `--quiet`, and never paste its output anywhere.

## What the host must provide

The host bootstrap (cloud-infra) owns these; nothing here can do them:

- **`/srv` mounted from the data disk** before Docker starts. Everything in
  `compose.yml` points there, and the secrets file living there means nothing
  starts on an unmounted `/srv`.
- **The ingress stack running first**: it creates the `edge` network. Its
  `.env` needs no change for authentik (CrowdSec log parsing is optional, below).
- **doco-cd** polling this repository's `main`, with **`/srv/secrets/authentik.env`
  mounted read-only at the same path** in the doco-cd container. Compose reads
  `env_file` where it runs, which is inside doco-cd; the bind mounts, by
  contrast, are resolved by Docker on the host and need nothing.
- **DNS**: `auth.holderhub.net` A and AAAA records to the VM (Cloudflare, grey
  cloud). The ingress obtains the certificate.
- **Docker 28+ and Compose 2.30+** (`start_interval`, `env_file` with `required`).

## First deploy

1. Create the secrets file (above), with `AUTHENTIK_BOOTSTRAP_PASSWORD`.
2. Let doco-cd deploy, or check from the VM:

   ```bash
   docker ps --filter label=com.docker.compose.project=authentik --format 'table {{.Names}}\t{{.Status}}'
   ```

   `authentik-server-1`, `-worker-1` and `-postgresql-1` healthy;
   `authentik-init-1` exited. The first start applies every migration: two
   minutes or more.
3. Sign in at <https://auth.holderhub.net> as `akadmin` with the bootstrap
   password. Create your own administrator account with MFA, then deactivate
   `akadmin`.
4. Remove the `AUTHENTIK_BOOTSTRAP_PASSWORD` line from the secrets file. It
   only takes effect on the first start.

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

**Restoring onto an empty data disk**: put the secrets file back, restore
`/srv/authentik/data` and `custom-templates` from Borg (ownership is kept), let
doco-cd start the stack (Postgres initialises an empty database), stop
`authentik-server-1` and `authentik-worker-1`, run `borgmatic restore`, then
start them again.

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
- [ ] Check the CI run for the latest commit you or Renovate pushed: the smoke test boots the new version with this repository's hardening.
- [ ] For a new release line, confirm last night's borgmatic backup succeeded.
- [ ] Merge. doco-cd deploys within its polling interval.
- [ ] Sign in, check the version in the admin interface, and check whatever relies on authentik.

No status check can be required in this repository: commits pushed with the
workflow's token start no other workflows, so a required check would never
report on them.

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

## Email (optional)

Not configured yet. To send email (recovery, notifications), add the
non-secret settings to `x-authentik-environment` in `compose.yml`, for example
`AUTHENTIK_EMAIL__HOST`, `AUTHENTIK_EMAIL__PORT`, `AUTHENTIK_EMAIL__USERNAME`,
`AUTHENTIK_EMAIL__USE_TLS` and `AUTHENTIK_EMAIL__FROM`, and
`AUTHENTIK_EMAIL__PASSWORD` to the secrets file. The worker sends mail through
the `egress` network.

## CrowdSec reading authentik's log (optional)

The ingress CrowdSec can ban addresses that keep failing to sign in. Uncomment
the two `crowdsec.*` labels on the server and add `firix/authentik` to
`CROWDSEC_EXTRA_COLLECTIONS` in the ingress stack's `.env`. It is a community
collection: read it on the CrowdSec hub before trusting it. Bans use the
address authentik logs, which is right only because authentik trusts Traefik
alone for `X-Forwarded-For`.

## Day to day

doco-cd owns the deployment: change things through pull requests. On the VM,
for looking:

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

`ci.yml` runs on every pull request and on `main`:

- **Lint**: yamllint, shellcheck, actionlint, zizmor, and a check that
  `upstream/compose.yml` is byte for byte authentik's file for its version.
- **Smoke test** (`ci/smoke-test.sh`): starts `compose.yml` as deployed, on a
  runner with throwaway secrets and an `edge` network addressed like the
  ingress's, and checks every service healthy and the reported version;
  read-only root filesystems, no capabilities, no Docker socket, no published
  ports; authentik as uid 1000; only the server on `edge`; Postgres without a
  route out; `X-Forwarded-For` believed from Traefik's address only; initial
  setup closed; `pg_dump` working; and a second start (as doco-cd does on every
  deploy) succeeding.

Actions are pinned by commit SHA and the lint tools by hash; Renovate keeps
them current in one grouped pull request.
