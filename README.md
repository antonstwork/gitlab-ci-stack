# GitLab CE + GitLab Runner on Docker Compose

A self-hosted GitLab CE instance with a GitLab Runner, tuned for a small shared host
(8 GB RAM), hardened, and reproducible with one command. A demo project proves CI works:
its pipeline (lint → test → build) runs on the runner and passes.

| | |
|---|---|
| GitLab | **CE 19.6.2** at <http://gitlab.localhost:8080> (SSH on port 2222). Loopback only. |
| Runner | **19.6.2**, Docker executor on a private Docker-in-Docker daemon |
| Footprint | Measured **2.2 GiB idle, 2.5 GiB during CI** (untuned GitLab alone: 4.7 GiB). Hard caps 4 GB + 1.5 GB + 256 MB. |
| Setup | `./scripts/setup.sh`: idempotent, about 5–10 minutes on first run |

## Contents
1. [Quick start](#quick-start)
2. [Architecture](#architecture)
3. [Usage](#usage)
4. [Verify it works](#verify-it-works)
5. [Persistence](#persistence)
6. [Teardown](#teardown)
7. [Configuration](#configuration)
8. [Decisions and trade-offs](#decisions-and-trade-offs)
9. [Security](#security)
10. [Resource tuning](#resource-tuning)
11. [Updating](#updating)
12. [Backup and restore](#backup-and-restore)
13. [Troubleshooting](#troubleshooting)
14. [Before production](#before-production)
15. [Repository layout](#repository-layout)

---

## Quick start

**Requirements**
- Linux with Docker Engine ≥ 25 and the Compose plugin ≥ 2.24.
  Tested on Fedora 45 with Docker 29.10.1 and Compose 5.8.1.
- `bash`, `curl`, `git`, `jq`, `openssl`.
- About 10 GB of free disk and 6 GB of free RAM.
- Ports `8080` and `2222` free on `127.0.0.1`/`::1`.

```bash
git clone <this-repo> gitlab-stack && cd gitlab-stack
./scripts/setup.sh
```

When it finishes, open <http://gitlab.localhost:8080> and sign in as `root`.
The password was generated into `secrets/gitlab_root_password.txt`:

```bash
cat secrets/gitlab_root_password.txt
```

`*.localhost` always resolves to the loopback address (RFC 6761), so you don't need to edit
`/etc/hosts`. Browsers, `curl` and `git` all handle it.

### What `setup.sh` does
Every step checks the current state first, so the script is safe to run again at any time.

| Step | What happens |
|---|---|
| Preflight | Checks the tools, Docker/Compose versions, free ports, free disk and available RAM |
| Secrets | Generates a 40-character root password into `secrets/` (mode 600, git-ignored), first run only |
| Start | `docker compose up --wait`, then waits until GitLab's first `reconfigure` (including DB migrations) has finished |
| Admin token | Creates a **1-day** admin token inside the container (`gitlab-rails runner`). It lives only in the script's memory and is **revoked on exit**, even if the script fails. |
| Settings | Applies the hardening settings through the API (see [Security](#security)) |
| Runner | Creates an instance runner through the API (GitLab ≥ 16 token flow) and writes `config.toml` from `config/runner.toml.tmpl` into the runner's volume. If already registered, it only re-applies template changes. |
| Demo | Creates `root/demo-app`, pushes `demo-app/` to it, and waits for the pipeline to pass |

---

## Architecture

```
  this machine only: browser · git · ssh
        │  http://gitlab.localhost:8080      ssh://git@gitlab.localhost:2222
        │  (published on 127.0.0.1 and ::1 only)
┌───────▼──────────────────────── network gitlab-net (172.29.0.0/24) ─────────────────────────┐
│                                                                                             │
│  gitlab (172.29.0.10)          gitlab-runner                     dind                       │
│  GitLab CE (Omnibus):  ◄─────  polls for jobs   ──── TLS ─────►  private Docker daemon      │
│  Puma, Sidekiq, Gitaly,        no Docker socket,    tcp :2376    privileged, 1.5 GB / 2 CPU │
│  PostgreSQL, Redis, nginx      read-only FS,        client cert  ┌────────────────────────┐ │
│  4 GB / 3 CPU                  no capabilities                   │ job containers         │ │
│        ▲                       256 MB                            │ 512 MB / 1 CPU each    │ │
│        │                                                         │ unprivileged           │ │
│        └────────────── git clone / artifacts: http://gitlab ─────┴────────────────────────┘ │
└─────────────────────────────────────────────────────────────────────────────────────────────┘
```

- **gitlab**: the official Omnibus image; all services run in one container.
  It's configured through `config/gitlab.rb`, which is mounted as a Compose `config`
  and loaded with `GITLAB_OMNIBUS_CONFIG="from_file(...)"`.
- **gitlab-runner**: polls GitLab for jobs and starts them on the `dind` daemon over
  mutual TLS. It never gets the host's Docker socket.
- **dind**: a Docker daemon dedicated to CI. Job containers run inside it, so they can't
  see or control the host's containers (GitLab, or anything else running on the machine),
  and all CI work together is capped by this one container's limits.

**Two URLs, on purpose.** People use `http://gitlab.localhost:8080`. The runner and the
jobs use `http://gitlab` (`url` and `clone_url` in the runner config), because
`curl`/`git` resolve every `*.localhost` name to the *container's own* loopback and
ignore `/etc/hosts`. Verified with curl 8.23 in the runner image. Inside job containers,
`gitlab` is mapped to GitLab's fixed IP through `extra_hosts`, because containers nested
in DinD can't use Docker's embedded DNS. In production, one real DNS name removes this split.

---

## Usage

**Sign in:** <http://gitlab.localhost:8080>, user `root`, password in `secrets/gitlab_root_password.txt`.
Admin actions need re-authentication (admin mode is on).

**Clone the demo project**
```bash
# HTTP: user root + its password, or (better) a personal access token as the password
git clone http://gitlab.localhost:8080/root/demo-app.git
# SSH: add your public key first (User settings > SSH keys)
git clone ssh://git@gitlab.localhost:2222/root/demo-app.git
```

**Run a pipeline:** push a commit, or *Build > Pipelines > Run pipeline*. Jobs:

| Stage | Job | What it shows |
|---|---|---|
| lint | `lint` | `ruff check` + `ruff format --check` |
| test | `test` | `pytest` with a JUnit report (pipeline **Tests** tab) and coverage (cobertura) |
| build | `build` | builds a wheel (kept as a 1-week artifact), installs it, smoke-tests the CLI |

Tool versions are pinned in `demo-app/pyproject.toml`. The pip cache is reused between
jobs, and a newer commit cancels an outdated pipeline (`interruptible`).

**Any other project** on this instance can use the runner: it is an *instance* runner
with tag `docker` that also takes untagged jobs. Images must be Docker Official Images
(see [Security](#security)).

**Day to day**

| Task | Command |
|---|---|
| Start / stop | `docker compose up -d` / `docker compose down` |
| Status | `docker compose ps` |
| Logs | `docker compose logs -f gitlab` (or `gitlab-runner`, `dind`) |
| Apply a `config/gitlab.rb` change | `docker compose up -d --force-recreate gitlab` (reconfigure runs at start) |
| Apply a `config/runner.toml.tmpl` change | `./scripts/setup.sh` (re-renders `config.toml`; the runner reloads it by itself) |
| Rails console | `docker compose exec gitlab gitlab-rails console` |
| Health details | `docker compose exec gitlab gitlab-rake gitlab:check SANITIZE=true` |
| Memory now | `docker stats --no-stream` or `./scripts/measure.sh stack` |

---

## Verify it works

These checks map to the task's Definition of Done.

```bash
# 1. GitLab is up on a local URL
curl -fsS -o /dev/null -w '%{http_code}\n' http://gitlab.localhost:8080/users/sign_in   # 200

# 2. All containers healthy/running
docker compose ps

# 3. Runner connected and online. In the UI: Admin > CI/CD > Runners shows "dind-runner" Online.
docker compose exec gitlab-runner gitlab-runner verify      # "is valid"

# 4. Demo pipeline passed. In the UI: root/demo-app > Build > Pipelines.

# 5. Persistence: data survives down + up
docker compose down && docker compose up -d --wait
#    -> same users, project, pipeline history; runner online again without re-registering
```

---

## Persistence

All state lives in named volumes. `docker compose down` keeps them; only `down -v` deletes them.
The project name is fixed (`name: gitlab-stack`), so volume names don't depend on the folder
you cloned into.

| Volume | Contents |
|---|---|
| `gitlab-stack_gitlab-data` | repositories, PostgreSQL, Redis, uploads, CI artifacts, job logs |
| `gitlab-stack_gitlab-config` | `gitlab-secrets.json` (encryption keys), SSH host keys |
| `gitlab-stack_gitlab-logs` | GitLab logs (rotated by Omnibus' logrotate) |
| `gitlab-stack_runner-config` | runner `config.toml` with its auth token: the registration survives |
| `gitlab-stack_dind-data` | CI image cache and per-project cache volumes |
| `gitlab-stack_dind-certs-ca` / `-client` | DinD CA (dind only) / client certificate (runner, read-only) |

Named volumes rather than bind mounts: Docker sets ownership and permissions itself, there
are no SELinux relabeling issues, and no host paths to adapt on another machine.
The trade-off: the data is less visible on the host, so use `scripts/backup.sh`.

---

## Teardown

```bash
docker compose down                     # stop and remove containers; ALL data is kept
docker compose down -v                  # ...and delete all volumes: GitLab data is GONE
rm -rf secrets/ backups/                # generated password and local backups
docker image rm gitlab/gitlab-ce:19.6.2-ce.0 gitlab/gitlab-runner:alpine-v19.6.2 docker:29.10.1-dind

# Only free the CI image cache (safe; images are pulled again when needed):
docker compose exec dind docker system prune -af
```

After `down -v`, delete `secrets/` as well, or re-run `setup.sh` with the same password.
The root password is only applied when the database is first created.

---

## Configuration

Everything machine-specific is in `.env`. It holds no secrets and is committed.

| Variable | Default | Notes |
|---|---|---|
| `GITLAB_VERSION` | `19.6.2-ce.0` | Upgrade together with `RUNNER_VERSION` (see [Updating](#updating)) |
| `RUNNER_VERSION` | `alpine-v19.6.2` | Keep on the same minor version as GitLab |
| `DIND_VERSION` | `29.10.1-dind` | Docker daemon used by CI jobs |
| `GITLAB_HOST` | `gitlab.localhost` | Host name in GitLab's URLs |
| `GITLAB_HTTP_PORT` | `8080` | Host port for the web UI. Inside the container nginx always listens on 80. |
| `GITLAB_SSH_PORT` | `2222` | Published port for Git over SSH (container port 22) |
| `BIND_IPV4` / `BIND_IPV6` | `127.0.0.1` / `::1` | Host addresses the ports are published on |
| `STACK_SUBNET` / `GITLAB_IP` | `172.29.0.0/24` / `172.29.0.10` | Change both if the subnet collides |
| `GITLAB_MEM_LIMIT` / `GITLAB_CPUS` | `4g` / `3` | Hard caps for GitLab |
| `DIND_MEM_LIMIT` / `DIND_CPUS` | `1536m` / `2` | Hard caps for **all CI jobs together** |
| `RUNNER_MEM_LIMIT` / `RUNNER_CPUS` | `256m` / `0.5` | Hard caps for the runner process |

GitLab settings: `config/gitlab.rb`. Runner settings: `config/runner.toml.tmpl`.
Per-job limits (512 MB / 1 CPU) and the image allowlist are in the runner template.

---

## Decisions and trade-offs

| Decision | Why | Trade-off / alternative |
|---|---|---|
| **Omnibus image** (`gitlab/gitlab-ce`) | Official and supported; one container is easy to run and upgrade | All services share one container and cap; the Helm chart / separate services scale better but are much heavier |
| **Docker executor on a dedicated DinD daemon** | Jobs are isolated from the host's Docker daemon and its other containers. All CI shares one RAM/CPU cap. CI image cache is wiped with one volume. | The `dind` container must be `privileged`. Mounting `/var/run/docker.sock` is lighter but gives the runner (and any job that gets the socket) root on the host. See [Security](#security). |
| **Instance runner**, tag `docker`, untagged jobs allowed | The runner serves every project on the instance, as the task asks | One shared pool; project-specific runners would isolate teams better |
| **GitLab ≥ 16 runner auth tokens** (`glrt-…`) | The legacy registration token is deprecated, so it's disabled here | The runner is created via the API first, which needs an admin token (temporary, revoked) |
| **`setup.sh`** instead of an init container | Easy to read and debug; runs once on the host; idempotent | One command besides `docker compose`; plain `up`/`down` work afterwards |
| **Pinned versions in `.env` + Renovate** | Reproducible; upgrades are deliberate and reviewable | Someone must merge the update MRs; GitLab's upgrade path still needs a human check |
| **HTTP on loopback** | Nothing leaves the machine, so TLS adds little locally, and there are no certificate warnings | Must change before exposing it: see [Before production](#before-production) |
| **Named volumes** | Portable; no permission/SELinux issues | Less visible than bind mounts; use the backup script |
| **Puma single mode** (memory profile) | Saves hundreds of MB on a small host | Fewer concurrent web requests, and no zero-downtime Puma restarts |
| **Hard memory caps, no container swap** | GitLab can't push other services on the host into OOM | If GitLab needs more than 4 GB (e.g. a large migration), GitLab itself is OOM-killed: raise `GITLAB_MEM_LIMIT` temporarily |
| **`pull_policy = if-not-present`** | Faster jobs, fewer Docker Hub pulls (rate limits) | A cached tag may be stale; jobs may set `pull_policy: always` (allowed) |

---

## Security

| Risk | Mitigation |
|---|---|
| Instance reachable from the network | Ports published on `127.0.0.1`/`::1` only; nothing listens on LAN interfaces |
| Strangers create accounts | Sign-ups disabled |
| Accidental public data | New projects/groups/snippets private by default; *public* visibility restricted to admins |
| Admin session hijack / misuse | Admin mode: admin actions require re-authentication |
| Brute force | Git HTTP basic-auth ban (10 failures/min → 1 h ban); unauthenticated web/API rate limits on; minimum password length 12 |
| Root password leaks | Random 40-char password in a Docker **secret** file (mode 600, git-ignored), not an env var, so not visible in `docker inspect`. GitLab doesn't store or display it. |
| Bootstrap credentials linger | The admin token expires after 1 day **and** is revoked at the end of `setup.sh`. It is never written to disk or passed as a process argument, and git's credential helpers are bypassed so it isn't saved to a keyring. |
| A CI job escapes to the host | No Docker socket anywhere. Jobs run unprivileged inside DinD, with `no-new-privileges` and dropped capabilities (`NET_RAW`, `MKNOD`, `SYS_CHROOT`, `SETFCAP`, `AUDIT_WRITE`). |
| A job controls Docker | DinD's API needs a TLS client certificate that only the runner has (read-only mount). The CA key never leaves `dind`. |
| Malicious / typosquatted images | `allowed_images`/`allowed_services`: only Docker Official Images (e.g. `python:3.14`). Other namespaces and registries are rejected. Pull policies are restricted too. |
| A job exhausts the host | Per job: 512 MB / 1 CPU. All CI together: the DinD cap (1.5 GB / 2 CPU / 2048 PIDs). Job timeout ≤ 1 h. |
| Runner compromise | The runner container is read-only, has **all** capabilities dropped and `no-new-privileges`, and only makes outbound connections |
| Log files fill the disk | Docker logs rotated (3 × 10 MB per container); GitLab rotates its own logs |
| Data on unencrypted channels | Loopback HTTP only locally. TLS is required before production. |
| Telemetry | Service ping disabled |

The CI rows were verified from inside a job, in a throwaway project that was deleted afterwards:

| Check | Result |
|---|---|
| Image from `quay.io/…` | Rejected: *"not present on list of allowed images"* |
| Job capabilities | `CapEff 0x5fb`: `NET_RAW`, `MKNOD`, `SYS_CHROOT`, `SETFCAP`, `AUDIT_WRITE` dropped |
| `NoNewPrivs` / seccomp | `1` / `2` (filter active) |
| Per-job cgroup limits | 512 MiB memory, 1 CPU |
| `/var/run/docker.sock` in a job | Does not exist |
| DinD API on port 2376 from a job | TLS handshake refused without the client certificate; port 2375 closed |
| GitLab's published port via the bridge gateway | Connection refused (published on loopback only) |

`ping` still works in jobs: Docker allows unprivileged ICMP sockets, which don't need
`NET_RAW`. Dropping `NET_RAW` still blocks raw packet crafting, such as ARP spoofing.

**Accepted residual risks (local demo):**
- The `dind` container is privileged, so a kernel-level escape from a job would land there.
  The alternatives are Sysbox, rootless DinD, or ephemeral VM runners (autoscaling) in production.
- Plain HTTP is used, and 2FA isn't enforced.
- GitLab runs as root inside its container, which is how the Omnibus image is designed.

---

## Resource tuning

**Budget on an 8 GB host shared with other services**

| Container | Cap (RAM / CPU) | Why |
|---|---|---|
| gitlab | 4 GB / 3 | Tuned GitLab uses 2.2 GB idle (measured); the rest is headroom for Rails console, backups, restores, migrations |
| dind (all CI) | 1.5 GB / 2 | 2 concurrent jobs × 512 MB + daemon |
| gitlab-runner | 256 MB / 0.5 | The Go binary only uses tens of MB |
| **Total** | **≈ 5.75 GB** | Leaves ≥ 2.25 GB for the OS and other services, even at the caps |

**What changed** (`config/gitlab.rb`, following GitLab's official
[memory-constrained guide](https://docs.gitlab.com/omnibus/settings/memory_constrained_envs/)):
- Puma single mode (`worker_processes = 0`); Sidekiq concurrency 20 → 10
- The bundled Prometheus, Alertmanager and exporters are off; in-app Prometheus metrics are off
- jemalloc `MALLOC_CONF` returns freed memory sooner (Rails and Gitaly)
- Gitaly concurrency limits; KAS, registry and Pages off
- **nginx workers 8 → 2.** Omnibus starts one worker per *host* CPU, ignoring the
  container's CPU limit. (PostgreSQL `shared_buffers` already defaults to a fixed 256 MB,
  as measured, so it's left alone.)

**Measured effect**

Same image (19.6.2), same machine, each sampled every 5 s for 2 minutes after boot
finished and settled. The untuned run used Omnibus defaults (only `external_url` set)
with a 6 GB safety cap.

| GitLab container | Untuned defaults | Tuned (this repo) | Difference |
|---|---:|---:|---:|
| **Memory, idle (docker stats avg)** | **4773 MiB** | **2194 MiB** | **−2579 MiB (−54 %)** |
| Puma (Rails web) | 2819 MiB · master + 8 workers | 970 MiB · single process | −1849 MiB |
| Sidekiq (background jobs) | 1004 MiB · 20 threads | 954 MiB · 10 threads | −50 MiB |
| Bundled monitoring (Prometheus, exporters) | 410 MiB · 5 services | 0 | −410 MiB |
| PostgreSQL | 378 MiB | 162 MiB | −216 MiB |
| Gitaly | 327 MiB | 315 MiB | −12 MiB |
| KAS (Kubernetes agent server) | 71 MiB | 0 | −71 MiB |
| nginx | 41 MiB · 8 workers | 15 MiB · 2 workers | −26 MiB |
| Workhorse, Redis, sshd, runit | 105 MiB | 106 MiB | ≈ 0 |

Per-component values are PSS (shared pages split fairly). Their sum is a little higher than
the container figure, which excludes page cache.

**Whole tuned stack:**

| | GitLab | dind (all CI) | gitlab-runner | **Total** |
|---|---:|---:|---:|---:|
| Idle | 2194 MiB | 28 MiB | 20 MiB | **2.2 GiB** |
| During a pipeline (peak) | 2391 MiB | 116 MiB | 27 MiB | **2.5 GiB** |
| Cap | 4096 MiB | 1536 MiB | 256 MiB | 5.75 GiB |

What this shows:
- **Puma is the big lever.** Omnibus sizes Puma workers from the *host's* CPUs and RAM (8 workers
  here), regardless of the container's 3-CPU / 4 GB limits. Single mode alone saves ~1.8 GB.
- Untuned, GitLab alone needs ~4.7 GB, which is more than half of an 8 GB host. The whole tuned
  stack, including CI, peaks at ~2.5 GB, leaving ~5.5 GB for the OS and other services.
- Fewer Puma processes also mean fewer PostgreSQL connections (−216 MiB).
- There was headroom under the 4 GB cap for everything tested, including a backup, a full
  restore and `gitlab:check`. No OOM kills were recorded in any container.

Raw data and method: `measurements/`. To reproduce: `./scripts/measure.sh baseline` (boots
an untuned GitLab with a 6 GB safety cap, measures it, deletes it) and
`./scripts/measure.sh stack`.

---

## Updating

GitLab must be upgraded along its **upgrade path**: some versions are *required stops*
that run background migrations. Never jump over them.

1. Back up: `./scripts/backup.sh`.
2. Check the path: <https://gitlab-com.gitlab.io/support/toolbox/upgrade-path/>
   (19.6.2 → target). Read the release notes.
3. Set `GITLAB_VERSION` (and `RUNNER_VERSION` to the same minor) in `.env`, one stop at a time:
   ```bash
   docker compose pull
   ./scripts/setup.sh      # recreates the containers, waits for reconfigure/migrations, re-checks runner + pipeline
   # Before the next stop, let the batched background migrations finish:
   docker compose exec gitlab gitlab-rake gitlab:background_migrations:wait
   ```
4. Run the [verification](#verify-it-works) checks.

**Staying current.** `renovate.json` lets [Renovate](https://docs.renovatebot.com/) open one
grouped merge request when GitLab CE and Runner release a new version (versions are parsed
from `.env`). It also covers `docker:dind` and the demo's Python image and tools.
Patch releases are security fixes: apply them promptly. Subscribe to GitLab's security
release announcements.

---

## Backup and restore

```bash
./scripts/backup.sh                              # -> backups/<timestamp>/
./scripts/restore.sh backups/<timestamp>         # asks for confirmation; --yes to skip
```

A backup contains `gitlab-backup create` (database, repositories, uploads, CI artifacts),
`/etc/gitlab` (`gitlab-secrets.json` and SSH host keys, which the GitLab archive does **not**
include), and the runner `config.toml`. It contains secrets: keep it encrypted and off this host.
Restoring requires **exactly** the same GitLab version; the script checks this.

Tested on this setup:
- backup: 37 s (900 KB archive)
- restore into the running stack: 6.5 min, including the restart and `gitlab:check`

A project created after the backup was gone afterwards, and `demo-app` with its pipeline
and artifacts was back. During restore, `ERROR: must be owner of extension pg_trgm`
(also `btree_gist`, `amcheck`) is expected and harmless: the restore runs as a non-superuser
database user and the extensions already exist.

---

## Troubleshooting

| Symptom | Fix |
|---|---|
| `Port 127.0.0.1:8080 is already in use` | Change `GITLAB_HTTP_PORT` in `.env`. Only the host side changes; nginx stays on 80 inside the container. |
| Every page is a **502** and never recovers | Puma is crash-looping; see `docker compose exec gitlab tail /var/log/gitlab/puma/current`. One known cause, avoided here: nginx listening on 8080 inside the container, where Puma already listens. That's why `nginx['listen_port'] = 80` is set. |
| `Pool overlaps with other one on this host` | Change `STACK_SUBNET` and `GITLAB_IP` in `.env` |
| 502 page right after start | GitLab is still booting (first boot about 5–10 min). `docker compose logs -f gitlab` |
| Runner shows *offline* | `docker compose logs gitlab-runner`; re-run `./scripts/setup.sh` (re-registers if the token is invalid) |
| Job: `image is not present on list of allowed images` | Intended: only Docker Official Images. Extend `allowed_images` in `config/runner.toml.tmpl`, then run `setup.sh`. |
| Job: `toomanyrequests` from Docker Hub | Anonymous pull limit. Wait, or configure a registry mirror / Docker Hub credentials for the runner. |
| Job killed with exit code 137 | It hit the 512 MB per-job limit. Raise `memory` in the runner template (and `DIND_MEM_LIMIT`). |
| Container can't read `config/gitlab.rb` or the secret (SELinux) | `setup.sh` labels both files `container_file_t`. Re-run it, or run `chcon -t container_file_t <file>`. |

---

## Before production

- **TLS and a real DNS name**: `external_url "https://gitlab.example.com"` with Let's Encrypt,
  or a TLS-terminating reverse proxy. Then a single URL serves people and runners alike.
- **2FA enforced** for all users, SSO (SAML/OIDC), and a narrower set of admins.
- **Runners on separate machines**, ideally ephemeral (autoscaling VMs or Kubernetes), so jobs
  never share a host with GitLab. Use Sysbox or rootless builders instead of privileged DinD.
- **Backups**: scheduled `backup.sh`, uploaded encrypted off-site, with restore tested regularly.
- **Secrets**: store `gitlab-secrets.json` and passwords in a secrets manager (Vault, SOPS, cloud KMS).
- **Monitoring**: re-enable metrics or scrape them from an external Prometheus, alert on disk
  and memory, ship logs centrally.
- **Capacity**: size by user count (GitLab reference architectures). Enable Puma clustered
  mode again when RAM allows, add swap on the host, and consider external PostgreSQL/Redis and
  object storage for artifacts/LFS/uploads.
- **Firewall / network**: only 443 (and 22 for Git SSH) reachable. Restrict SSH on the host itself.
- **Updates**: patch releases within days, following the upgrade path; Renovate is enabled
  on the hosted repo.
- **Outgoing email** (SMTP) for notifications and password resets.

---

## Repository layout

```
.
├── compose.yaml           # the whole stack
├── .env                   # versions, ports, network, resource caps (no secrets)
├── config/
│   ├── gitlab.rb          # GitLab settings: memory tuning + security
│   └── runner.toml.tmpl   # Runner settings (token filled in by setup.sh)
├── scripts/
│   ├── setup.sh           # one-command, idempotent setup
│   ├── backup.sh          # backup -> backups/<timestamp>/
│   ├── restore.sh         # restore a backup
│   └── measure.sh         # memory measurements (untuned vs tuned)
├── demo-app/              # pushed into GitLab as root/demo-app
│   ├── .gitlab-ci.yml     # lint -> test -> build
│   ├── pyproject.toml
│   ├── demo_app.py
│   └── test_demo_app.py
├── measurements/          # measured results
├── renovate.json          # automated update MRs
└── README.md
```
