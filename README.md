# GitLab CE + Runner on Docker Compose

A self-hosted GitLab CE 19.6.2 with a GitLab Runner 19.6.2, set up with one command.
A demo project shows that CI works: its pipeline (lint → test → build) runs on the runner and passes.

## 1. Requirements

- Linux with Docker Engine 25+ and the Docker Compose plugin 2.24+
  (tested on Fedora 45, Docker 29.10.1, Compose 5.8.1)
- `bash`, `curl`, `git`, `jq`, `openssl`
- About 10 GB of free disk and 6 GB of free RAM
- Ports 8080 and 2222 free on `127.0.0.1` / `::1`

## 2. Start it

```bash
git clone https://github.com/antonstwork/gitlab-ci-stack.git
cd gitlab-ci-stack
./scripts/setup.sh
```

The first run downloads the images, then takes about 10 minutes. The script:

1. creates a random root password in `secrets/` (not in git)
2. starts the containers and waits until GitLab is ready
3. applies the security settings
4. registers the runner
5. pushes the demo project and waits for its pipeline to pass

It prints a summary at the end. You can run it again at any time: it only fixes what is missing.

**Check that it works:** `docker compose ps` shows all three containers up; in GitLab,
*Admin → CI/CD → Runners* shows `dind-runner` online; the `root/demo-app` pipeline has passed.

## 3. Sign in

- Open <http://gitlab.localhost:8080>. No `/etc/hosts` change is needed: `*.localhost` always points to your own machine.
- User: `root`
- Password: `cat secrets/gitlab_root_password.txt`

The Admin area asks for the password a second time ("admin mode"). That is intended.

## 4. Use it

**Demo project:** <http://gitlab.localhost:8080/root/demo-app>, then *Build → Pipelines*. Every push runs:

| Stage | What it does |
|---|---|
| lint | `ruff check` and `ruff format --check` |
| test | `pytest`; results in the pipeline's *Tests* tab, with coverage |
| build | builds a wheel (downloadable for 1 week), installs it and runs it |

**Clone and push:**

```bash
git clone http://gitlab.localhost:8080/root/demo-app.git        # sign in as root, or use a personal access token
git clone ssh://git@gitlab.localhost:2222/root/demo-app.git     # after adding your SSH key in GitLab
```

**Your own projects:** create a project, add a `.gitlab-ci.yml` and push. The runner takes jobs from
every project, two at a time, each with 512 MB of RAM and 1 CPU. Job images must be
Docker Official Images such as `python`, `node` or `alpine`;
other images are rejected.

## 5. Everyday commands

Run these in the project folder.

| Task | Command |
|---|---|
| Stop (keeps all data) | `docker compose down` |
| Start again | `docker compose up -d` (GitLab is ready after about 5 minutes) |
| Status | `docker compose ps` |
| Logs | `docker compose logs -f gitlab` (or `gitlab-runner`, `dind`) |
| Check the runner | `docker compose exec gitlab-runner gitlab-runner verify` |
| Back up | `./scripts/backup.sh` (writes `backups/<timestamp>/`) |
| Restore | `./scripts/restore.sh backups/<timestamp>` |
| Apply a change to `config/gitlab.rb` | `docker compose up -d --force-recreate gitlab` |
| Apply a change to `config/runner.toml.tmpl` | `./scripts/setup.sh` |

All data lives in Docker volumes, so it survives `docker compose down` and `up`. The containers
also start again by themselves after a reboot.

Backups contain secrets: keep them encrypted and off this machine. A restore needs exactly
the same GitLab version as the backup; `restore.sh` checks this.

## 6. Updating

Versions are pinned in `.env`. GitLab must be upgraded along its
[upgrade path](https://gitlab-com.gitlab.io/support/toolbox/upgrade-path/): some versions are
required stops that must not be skipped. For each stop:

1. Back up: `./scripts/backup.sh`
2. Set `GITLAB_VERSION` and `RUNNER_VERSION` (same minor version) in `.env`
3. Run:
   ```bash
   docker compose pull
   ./scripts/setup.sh
   docker compose exec gitlab gitlab-rake gitlab:background_migrations:wait
   ```

[Renovate](https://docs.renovatebot.com/) (`renovate.json`) opens update pull requests for these
versions once the Renovate app is enabled on the repository.

## 7. Remove it

```bash
docker compose down -v --rmi all    # deletes the containers, ALL GitLab data and the images
rm -rf secrets/ backups/
```

To only free the disk space used by CI images: `docker compose exec dind docker system prune -af`.

## 8. If something goes wrong

| Problem | What to do |
|---|---|
| 502 error page right after start | GitLab is still starting (5–10 minutes). Watch `docker compose logs -f gitlab`. |
| Port 8080 or 2222 already in use | Change `GITLAB_HTTP_PORT` / `GITLAB_SSH_PORT` in `.env`, then run `./scripts/setup.sh` |
| `Pool overlaps with other one on this host` | Change `STACK_SUBNET` and `GITLAB_IP` in `.env` |
| Runner shows offline | Run `./scripts/setup.sh`; it re-registers the runner if needed |
| Job: `not present on list of allowed images` | Use a Docker Official Image, or extend `allowed_images` in `config/runner.toml.tmpl` and run `./scripts/setup.sh` |
| Job killed with exit code 137 | It used more than 512 MB. Raise `memory` in `config/runner.toml.tmpl` (and `DIND_MEM_LIMIT` in `.env`). |
| Restore prints `must be owner of extension pg_trgm` | Expected and harmless |

---

## How it works

```
  browser, git, ssh (on this machine only)
        │  http://gitlab.localhost:8080, ssh port 2222
        ▼
 ┌────────────────────────────────────────────────────┐
 │ gitlab: GitLab CE (web UI, repositories, CI)       │
 └────────────────────────────────────────────────────┘
        ▲ polls for jobs           ▲ jobs clone code,
        │                          │ upload results
 ┌───────────────┐          ┌──────────────────────┐
 │ gitlab-runner │─────────►│ dind: Docker daemon  │
 │ 256 MB        │  starts  │ that runs CI jobs,   │
 └───────────────┘   jobs   │ 1.5 GB / 2 CPUs      │
                    (TLS)   └──────────────────────┘
```

- **gitlab**: the official all-in-one GitLab image, limited to 4 GB of RAM and 3 CPUs.
- **gitlab-runner**: takes jobs from GitLab and starts them on `dind`. It has no access to the host's Docker.
- **dind**: a Docker daemon used only for CI. Jobs run inside it, so they can't touch the host or its other containers.
- **Two URLs.** People use `http://gitlab.localhost:8080`; the runner and the jobs use `http://gitlab`,
  because inside a container every `*.localhost` name means the container itself.

| File | What it holds |
|---|---|
| `compose.yaml` | The three services, their network and volumes |
| `.env` | Versions, ports, network and memory/CPU limits (no secrets) |
| `config/gitlab.rb` | GitLab settings: memory tuning and security |
| `config/runner.toml.tmpl` | Runner settings: job limits and allowed images |
| `scripts/` | `setup.sh`, `backup.sh`, `restore.sh`, `measure.sh` |
| `demo-app/` | The demo project and its `.gitlab-ci.yml` |
| `measurements/` | Measured memory use, before and after tuning |

## Decisions and trade-offs

- **CI jobs run on a private Docker daemon (`dind`), not on the host's Docker.** Jobs can't control
  the host or its other containers, and all CI shares one memory limit.
  *Trade-off:* the `dind` container has to be privileged.
- **The official all-in-one GitLab image.** Simple to run and upgrade.
  *Trade-off:* all GitLab services share one container and one limit; separate services scale better but need much more RAM.
- **One runner for all projects** (tag `docker`, also takes untagged jobs).
  *Trade-off:* one shared pool instead of separate runners per team.
- **The runner is registered with GitLab's current token flow**; the old registration token is disabled.
  `setup.sh` uses a temporary admin token for this and revokes it at the end.
- **One script that can be re-run safely** instead of manual steps in the web UI.
- **Exact versions in `.env`, updated through Renovate.** Every setup is the same, and upgrades are deliberate.
  *Trade-off:* someone has to review the update pull requests and check GitLab's upgrade path.
- **Hard memory limits, no swap for containers.** GitLab can't push other services on the host out of memory.
  *Trade-off:* if GitLab ever needs more than 4 GB (for example a large migration), raise `GITLAB_MEM_LIMIT` for it.
- **Plain HTTP, reachable only from this machine.** No certificates needed locally; must change before any network exposure.
- **Named Docker volumes** instead of host folders. Portable, with no permission problems.
  *Trade-off:* the data is less visible on the host, so use `backup.sh`.

## Security and memory tuning

**Security**
- Ports listen on `127.0.0.1` and `::1` only. Sign-ups are off, new projects are private, admin actions
  need re-authentication, and there are rate limits, brute-force bans and a 12-character minimum password.
- The root password is random (40 characters) and passed as a Docker secret file, not an environment variable.
- CI jobs are unprivileged, can't gain new privileges, have 5 capabilities removed, are limited to
  512 MB / 1 CPU and 1 hour, and may only use Docker Official Images. Only the runner holds the
  certificate that `dind`'s API requires.
- Checked from inside a job: a `quay.io` image was rejected, there is no Docker socket, `dind`'s API
  refused the connection without the certificate, and GitLab's port was unreachable.
- Accepted for a local demo: the privileged `dind` container, plain HTTP and no enforced 2FA.

**Memory (8 GB host shared with other services)**
- Limits: GitLab 4 GB / 3 CPUs, `dind` (all CI) 1.5 GB / 2 CPUs, runner 256 MB / 0.5 CPU.
  That is 5.75 GB in total, leaving at least 2.25 GB for the system and other services.
- GitLab uses its official [memory-constrained settings](https://docs.gitlab.com/omnibus/settings/memory_constrained_envs/):
  one Puma process, 10 Sidekiq threads, built-in monitoring off, unused services off, 2 nginx workers.
- **Result:** idle GitLab went from 4,773 MiB (default settings) to 2,194 MiB (**−54 %**). The whole
  stack uses 2.2 GiB idle and 2.5 GiB at its peak during CI. Most of the saving is Puma: by default
  GitLab starts one worker per host CPU (8 here) and ignores the container's limit.
- Raw data is in `measurements/`. To measure again: `./scripts/measure.sh baseline` and `./scripts/measure.sh stack`.

## Before production

- HTTPS with a real domain name (one URL for people and runners)
- Enforced 2FA, single sign-on and fewer admins
- Runners on separate, short-lived machines (autoscaling VMs or Kubernetes) instead of a privileged `dind`
- Scheduled, encrypted, off-site backups, with restores tested regularly
- Secrets (`gitlab-secrets.json`, passwords) kept in a secrets manager
- Monitoring and alerts from outside the host, and central logs
- Sizing by user count (GitLab reference architectures): more Puma workers, host swap, external PostgreSQL and Redis
- A firewall allowing only ports 443 and 22, and outgoing email for notifications
