#!/usr/bin/env bash
# =============================================================================
# restore.sh: restore a backup made by backup.sh into the running stack.
#
#   ./scripts/restore.sh backups/<timestamp> [--yes]
#
# DESTRUCTIVE: replaces all GitLab data with the backup's content.
# The running GitLab version must be exactly the version that made the backup
# (set GITLAB_VERSION in .env first if needed).
# =============================================================================
set -Eeuo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

dir=${1:-}
[[ -n $dir && -d $dir ]] || die "usage: scripts/restore.sh backups/<timestamp> [--yes]"
archive=$(find "$dir" -maxdepth 1 -name '*_gitlab_backup.tar' -print -quit)
[[ -n $archive ]] || die "no *_gitlab_backup.tar in $dir"
[[ -s $dir/etc-gitlab.tar.gz ]] || die "no etc-gitlab.tar.gz in $dir (needed for gitlab-secrets.json)"

file=$(basename "$archive")
backup_id=${file%_gitlab_backup.tar}            # e.g. 1765051200_2026_12_06_19.6.2
backup_version=${backup_id##*_}
running_version=$(docker compose exec -T gitlab cat /opt/gitlab/embedded/service/gitlab-rails/VERSION | tr -d '\r\n')
[[ $backup_version == "$running_version" ]] \
  || die "backup is from GitLab ${backup_version} but ${running_version} is running; they must match"

if [[ ${2:-} != --yes ]]; then
  read -r -p "This REPLACES all data in the running GitLab with ${dir}. Type 'yes' to continue: " answer
  [[ $answer == yes ]] || die "aborted"
fi

log "Restoring /etc/gitlab (gitlab-secrets.json, SSH host keys)"
docker compose exec -T gitlab tar -C /etc -xzf - < "$dir/etc-gitlab.tar.gz"

log "Copying the archive into the container"
docker compose cp "$archive" "gitlab:/var/opt/gitlab/backups/${file}"
docker compose exec -T gitlab chown git:git "/var/opt/gitlab/backups/${file}"

log "Stopping the services that write to the database"
docker compose exec -T gitlab gitlab-ctl stop puma
docker compose exec -T gitlab gitlab-ctl stop sidekiq

log "Restoring (gitlab-backup restore)"
docker compose exec -T gitlab gitlab-backup restore BACKUP="$backup_id" force=yes
docker compose exec -T gitlab rm -f "/var/opt/gitlab/backups/${file}"

log "Restarting GitLab (reconfigure picks up the restored secrets)"
docker compose restart --timeout 120 gitlab
docker compose up --detach --wait --wait-timeout 900 gitlab

if [[ -s $dir/runner-config.toml ]]; then
  log "Restoring the runner registration"
  docker compose exec -T gitlab-runner sh -c \
    'umask 077 && cat > /etc/gitlab-runner/config.toml.new && mv /etc/gitlab-runner/config.toml.new /etc/gitlab-runner/config.toml' \
    < "$dir/runner-config.toml"
fi

log "Running GitLab's self-check"
docker compose exec -T gitlab gitlab-rake gitlab:check SANITIZE=true

log "Restore complete"
