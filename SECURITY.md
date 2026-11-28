# Security policy

This repository deploys an internet-facing identity provider (authentik). A
weakness in it can expose every service that signs in through it.

## Reporting a vulnerability

Please report privately, through GitHub: the repository's **Security** tab,
then **Report a vulnerability**. Do not open a public issue or pull request for
a security problem.

Useful details: the file and setting concerned, what an attacker can do, and
how to reproduce it against a stack started from this repository.

## Scope

- In scope: the compose file, workflows, Renovate and doco-cd configuration
  in this repository.
- Out of scope: vulnerabilities in authentik or PostgreSQL themselves; report
  those to their projects (authentik: <https://github.com/goauthentik/authentik/security>).
  Updates to them arrive here through Renovate.
