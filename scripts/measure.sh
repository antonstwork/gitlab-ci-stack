#!/usr/bin/env bash
# =============================================================================
# measure.sh: measure memory use, as evidence for the README's tuning section.
#
#   scripts/measure.sh baseline
#       Starts an UNTUNED GitLab on its own (same image, Omnibus defaults, 6 GB
#       safety cap, no ports), lets it settle, measures it, then deletes it.
#
#   scripts/measure.sh stack [label] [seconds]
#       Measures the running stack (defaults: label "tuned-idle", 120 s).
#       Start a pipeline meanwhile to capture usage under CI load.
#
# Writes measurements/<label>.txt with:
#   - docker stats per container: min / avg / max MiB vs limit
#   - GitLab memory per component (PSS, so shared pages aren't counted twice)
#   - how the services are sized (Puma, Sidekiq, PostgreSQL, nginx, monitoring)
#   - OOM kills recorded by each container's cgroup
# =============================================================================
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
set -a
# shellcheck source=/dev/null
. ./.env
set +a

SETTLE_SECONDS=${SETTLE_SECONDS:-300}   # post-boot background work finishes first
INTERVAL=5
BASELINE=gitlab-baseline

log() { printf '\033[1;34m==>\033[0m %s\n' "$*" >&2; }

# sample SECONDS CONTAINER...: docker stats summary in MiB
sample() {
  local end=$((SECONDS + $1))
  shift
  while ((SECONDS < end)); do
    docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$@"
    sleep "$INTERVAL"
  done | awk '
    function mib(v,  n) { n = v + 0
      if (v ~ /GiB$/) return n * 1024; if (v ~ /MiB$/) return n
      if (v ~ /KiB$/) return n / 1024;  return n / 1048576 }
    { m = mib($2); k = $1; sum[k] += m; cnt[k]++; lim[k] = $4
      if (!(k in lo) || m < lo[k]) lo[k] = m; if (m > hi[k]) hi[k] = m }
    END { printf "%-30s %7s %7s %7s %8s\n", "container", "min", "avg", "max", "limit"
          for (k in sum) printf "%-30s %7.0f %7.0f %7.0f %8s\n", k, lo[k], sum[k]/cnt[k], hi[k], lim[k] }'
}

# breakdown CONTAINER: proportional memory (PSS) per GitLab component, largest first.
# --privileged only gives this one read-only exec CAP_SYS_PTRACE: without it, root can't
# read smaps of processes owned by other users (git, gitlab-psql, ...).
breakdown() {
  docker exec --privileged "$1" sh -c '
    for d in /proc/[0-9]*; do
      pss=$(awk "/^Pss:/ {print \$2}" "$d/smaps_rollup" 2>/dev/null) || continue
      cmd=$(tr "\0" " " < "$d/cmdline" 2>/dev/null | cut -c1-200)
      [ -n "$pss" ] && [ -n "$cmd" ] && echo "$pss $cmd"
    done' | awk '
    { kb = $1; $1 = ""; c = $0
      if      (c ~ /prometheus|alertmanager|exporter/) k = "monitoring (prometheus, exporters)"
      else if (c ~ /gitlab-kas/)                       k = "kas (kubernetes agent server)"
      else if (c ~ /puma/)                             k = "puma (rails web)"
      else if (c ~ /sidekiq/)                          k = "sidekiq (background jobs)"
      else if (c ~ /gitaly|bin\/git /)                 k = "gitaly (git storage)"
      else if (c ~ /postgres/)                         k = "postgresql"
      else if (c ~ /redis/)                            k = "redis"
      else if (c ~ /workhorse/)                        k = "workhorse"
      else if (c ~ /nginx/)                            k = "nginx"
      else if (c ~ /sshd/)                             k = "sshd"
      else                                             k = "other (runit, logging, shells)"
      sum[k] += kb; n[k]++; total += kb }
    END { for (k in sum) printf "%d\t%-36s %6.0f MiB  (%d processes)\n", sum[k], k, sum[k]/1024, n[k]
          printf "0\t%-36s %6.0f MiB\n", "TOTAL", total/1024 }' |
    sort -t$'\t' -k1,1nr | cut -f2- | awk '/^TOTAL/ {t = $0; next} {print} END {print t}'
}

# sizing CONTAINER: what Omnibus actually started. The process list is taken once and
# filtered here on the host, so the search patterns can't match the measuring commands.
sizing() {
  local c=$1 procs
  procs=$(docker exec "$c" ps -eo args)
  count() { grep -cE "$1" <<<"$procs" || true; }
  printf 'puma processes:            %s (1 = single mode; cluster mode = master + workers)\n' "$(count '^puma')"
  printf 'sidekiq threads:           %s\n' \
    "$(grep -oE 'of [0-9]+ busy' <<<"$procs" | grep -oE '[0-9]+' | tail -n1 || true)"
  printf 'nginx worker processes:    %s\n' "$(count '^nginx: worker')"
  printf 'monitoring processes:      %s\n' \
    "$(count 'bin/(prometheus|alertmanager|node_exporter|redis_exporter|postgres_exporter|gitlab-exporter)( |$)')"
  printf 'kas processes:             %s\n' "$(count 'bin/gitlab-kas( |$)')"
  printf 'postgresql shared_buffers: %s\n' \
    "$(docker exec "$c" gitlab-psql -Atc 'show shared_buffers' 2>/dev/null || echo n/a)"
}

# oom_kills CONTAINER...: oom_kill counter from each container's cgroup (v2)
oom_kills() {
  local c
  for c in "$@"; do
    printf '%-30s oom_kill=%s\n' "$c" \
      "$(docker exec "$c" awk '/^oom_kill /{print $2}' /sys/fs/cgroup/memory.events 2>/dev/null || echo n/a)"
  done
}

header() {
  cat <<EOF
# Memory measurement: $1
date:         $(date -u '+%Y-%m-%d %H:%M UTC')
image:        gitlab/gitlab-ce:${GITLAB_VERSION}
host:         $(awk '/^MemTotal:/ {printf "%.1f GiB RAM", $2/1048576}' /proc/meminfo), $(nproc) CPUs (Omnibus sees the host's RAM/CPUs, not the container limits)
method:       docker stats every ${INTERVAL}s (cgroup usage minus page cache); per-process PSS from /proc/*/smaps_rollup

EOF
}

# wait_booted CONTAINER TIMEOUT_SECONDS: until the first `gitlab-ctl reconfigure` has
# finished ("gitlab Reconfigured!" in the logs) and the healthcheck passes. The
# healthcheck alone turns green while reconfigure and migrations are still running.
wait_booted() {
  local deadline=$((SECONDS + $2))
  while ((SECONDS < deadline)); do
    if docker logs "$1" 2>&1 | grep -c "gitlab Reconfigured!" >/dev/null &&
       [[ $(docker inspect --format '{{.State.Health.Status}}' "$1") == healthy ]]; then
      return 0
    fi
    sleep 10
  done
  return 1
}

baseline() {
  local out=measurements/baseline-untuned.txt start boot
  mkdir -p measurements
  # Always remove the baseline (and its anonymous volumes), even on Ctrl-C or error.
  trap 'log "Removing ${BASELINE} and its volumes"; docker rm -f -v "$BASELINE" >/dev/null 2>&1 || true' EXIT
  docker rm -f -v "$BASELINE" >/dev/null 2>&1 || true

  log "Starting untuned GitLab (Omnibus defaults, 6 GB safety cap)"
  start=$SECONDS
  docker run --detach --name "$BASELINE" --hostname "$GITLAB_HOST" \
    --memory 6g --memory-swap 6g --cpus 3 --shm-size 256m \
    --env GITLAB_OMNIBUS_CONFIG="external_url 'http://${GITLAB_HOST}'" \
    "gitlab/gitlab-ce:${GITLAB_VERSION}" >/dev/null
  wait_booted "$BASELINE" 1800 || log "Boot did not complete in 30 min; recording what is there"
  boot=$((SECONDS - start))
  log "Booted (reconfigured + healthy) after ${boot}s; settling ${SETTLE_SECONDS}s, then sampling 120s"
  sleep "$SETTLE_SECONDS"
  {
    header "baseline: UNTUNED Omnibus defaults (only external_url set), 6 GB cap"
    echo "first boot (reconfigure done + healthy): ${boot}s, then ${SETTLE_SECONDS}s settle"
    echo
    echo "## docker stats (MiB)"
    sample 120 "$BASELINE"
    echo
    echo "## GitLab components (PSS)"
    breakdown "$BASELINE"
    echo
    echo "## Sizing chosen by Omnibus"
    sizing "$BASELINE"
    echo
    echo "## OOM kills"
    oom_kills "$BASELINE"
  } > "$out"
  log "Written: $out"
}

stack() {
  local label=${1:-tuned-idle} duration=${2:-120} names gitlab_c
  local out="measurements/${label}.txt"
  mkdir -p measurements
  mapfile -t names < <(docker compose ps --format '{{.Name}}')
  ((${#names[@]})) || { echo "The stack is not running" >&2; exit 1; }
  gitlab_c=$(docker compose ps --format '{{.Name}}' gitlab)
  log "Sampling ${names[*]} for ${duration}s"
  {
    header "${label}: tuned stack (config/gitlab.rb + caps from .env)"
    echo "## docker stats (MiB)"
    sample "$duration" "${names[@]}"
    echo
    echo "## GitLab components (PSS)"
    breakdown "$gitlab_c"
    echo
    echo "## Sizing (set in config/gitlab.rb)"
    sizing "$gitlab_c"
    echo
    echo "## OOM kills"
    oom_kills "${names[@]}"
  } > "$out"
  log "Written: $out"
}

case ${1:-} in
  baseline) baseline ;;
  stack)    shift; stack "$@" ;;
  *)        sed -n '3,18p' "$0"; exit 1 ;;
esac
