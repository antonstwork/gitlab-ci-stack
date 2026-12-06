#!/usr/bin/env bash
# =============================================================================
# backup.sh: back up everything needed to rebuild this GitLab instance.
#
#   ./scripts/backup.sh          -> backups/<timestamp>/
#
#   <id>_gitlab_backup.tar   database, repositories, uploads, CI artifacts, ...
#   etc-gitlab.tar.gz        /etc/gitlab: gitlab-secrets.json + SSH host keys.
#                            NOT part of the tar above. Without it, encrypted data
#                            (CI variables, 2FA, runner tokens) can't be decrypted.
#   runner-config.toml       runner registration (contains its auth token)
#
# The output contains secrets and is created with mode 700/600.
# Copy it off this machine, encrypted.
# Restore with: ./scripts/restore.sh backups/<timestamp>
# =============================================================================
set -Eeuo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }

umask 077
dest="backups/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$dest"

log "Creating the application backup (gitlab-backup create)"
# STRATEGY=copy snapshots files first, so a live instance doesn't cause "file changed" errors.
docker compose exec -T gitlab gitlab-backup create STRATEGY=copy CRON=1
archive=$(docker compose exec -T gitlab sh -c 'ls -t /var/opt/gitlab/backups/*_gitlab_backup.tar | head -n1')
docker compose cp "gitlab:${archive}" "$dest/"
# Don't keep a second copy inside the data volume.
docker compose exec -T gitlab rm -f "$archive"

log "Saving /etc/gitlab (gitlab-secrets.json, SSH host keys)"
docker compose exec -T gitlab tar -C /etc -czf - gitlab > "$dest/etc-gitlab.tar.gz"

log "Saving the runner configuration"
docker compose exec -T gitlab-runner cat /etc/gitlab-runner/config.toml > "$dest/runner-config.toml"

log "Backup complete: $dest"
ls -lh "$dest"
