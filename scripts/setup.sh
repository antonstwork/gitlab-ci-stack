#!/usr/bin/env bash
# =============================================================================
# setup.sh: bring the stack up and configure it end to end.
#
#   ./scripts/setup.sh
#
# 1. Preflight checks (tools, versions, ports, disk, memory)
# 2. Generate the root password secret (first run only)
# 3. docker compose up --wait
# 4. Create a short-lived admin token (revoked when the script exits)
# 5. Apply instance hardening settings through the API
# 6. Register the instance runner (only if not registered yet)
# 7. Create the demo project, push demo-app/, wait for its pipeline
#
# Idempotent: every step checks the current state first, so re-running is safe.
# It also repairs things, e.g. it re-registers the runner if its token was lost.
# =============================================================================
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# Same settings docker compose uses.
set -a
# shellcheck source=/dev/null
. ./.env
set +a

GITLAB_URL="http://${GITLAB_HOST}:${GITLAB_HTTP_PORT}"
PASSWORD_FILE="secrets/gitlab_root_password.txt"
RUNNER_DESCRIPTION="dind-runner"
DEMO_PROJECT="demo-app"
DEMO_PATH_ENC="root%2F${DEMO_PROJECT}"

TOKEN=""      # temporary admin token: kept only in memory, revoked on exit
WORKDIR=""    # temporary git checkout used to push the demo project

# --- output helpers -----------------------------------------------------------
log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ✔\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m  ✘ %s\033[0m\n' "$*" >&2; exit 1; }

# --- helpers ------------------------------------------------------------------
version_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]; }

# "4g" / "1536m" / "256m" -> MiB
to_mib() {
  local v=${1,,}
  case $v in
    *g) echo $(( ${v%g} * 1024 )) ;;
    *m) echo "${v%m}" ;;
    *)  echo $(( v / 1024 / 1024 )) ;;
  esac
}

# api METHOD PATH [curl args...] -> response body on stdout; fails on HTTP errors.
# The token goes to curl on stdin (--config -), so it never appears in `ps`.
api() {
  local method=$1 path=$2
  shift 2
  printf 'header = "PRIVATE-TOKEN: %s"\n' "$TOKEN" |
    curl --silent --show-error --fail-with-body --config - \
         --request "$method" "$@" "${GITLAB_URL}/api/v4${path}"
}

# api_code METHOD PATH -> HTTP status code only (never fails).
api_code() {
  printf 'header = "PRIVATE-TOKEN: %s"\n' "$TOKEN" |
    curl --silent --output /dev/null --write-out '%{http_code}' --config - \
         --request "$1" "${GITLAB_URL}/api/v4$2" || true
}

cleanup() {
  local rc=$?
  [[ -n $WORKDIR && -d $WORKDIR ]] && rm -rf "$WORKDIR"
  if [[ -n $TOKEN ]]; then
    if api DELETE /personal_access_tokens/self >/dev/null 2>&1; then
      ok "Temporary admin token revoked"
    else
      warn "Could not revoke the temporary admin token; it expires within 24 h anyway"
    fi
  fi
  exit "$rc"
}
trap cleanup EXIT

# --- 1. preflight -----------------------------------------------------------------
preflight() {
  log "Preflight checks"
  local cmd
  for cmd in docker curl git jq openssl; do
    command -v "$cmd" >/dev/null || die "'$cmd' is required but not installed"
  done
  docker info >/dev/null 2>&1 \
    || die "Cannot reach the Docker daemon (is it running, and may your user use it?)"

  local engine compose_v
  engine=$(docker version --format '{{.Server.Version}}')
  compose_v=$(docker compose version --short 2>/dev/null) || die "The Docker Compose v2 plugin is required"
  version_ge "$engine" 25.0.0 || die "Docker Engine >= 25 required (found $engine)"
  version_ge "${compose_v#v}" 2.24.0 || die "Docker Compose >= 2.24 required (found $compose_v)"
  ok "Docker Engine $engine, Compose $compose_v"

  if ! docker compose ps --status running --services 2>/dev/null | grep -cx gitlab >/dev/null; then
    # GitLab isn't running yet, so its ports must be free.
    local port
    for port in "$GITLAB_HTTP_PORT" "$GITLAB_SSH_PORT"; do
      if (exec 3<>"/dev/tcp/${BIND_IPV4}/${port}") 2>/dev/null; then
        die "Port ${BIND_IPV4}:${port} is already in use; change it in .env"
      fi
    done
    ok "Ports ${GITLAB_HTTP_PORT} and ${GITLAB_SSH_PORT} are free"
  fi

  # Disk: the GitLab image is ~3.5 GB unpacked; first-run data adds ~1.5 GB.
  local root free_gb need_gb=2
  docker image inspect "gitlab/gitlab-ce:${GITLAB_VERSION}" >/dev/null 2>&1 || need_gb=8
  root=$(docker info --format '{{.DockerRootDir}}')
  if free_gb=$(df -Pk "$root" 2>/dev/null | awk 'NR==2 {printf "%d", $4/1024/1024}') && [[ -n $free_gb ]]; then
    (( free_gb >= need_gb )) || die "Only ${free_gb} GB free under ${root}; at least ${need_gb} GB needed"
    ok "Disk: ${free_gb} GB free under ${root}"
  fi

  # Memory: warn if the containers' combined caps don't fit in what is free now.
  if [[ -r /proc/meminfo ]]; then
    local avail caps
    avail=$(awk '/^MemAvailable:/ {printf "%d", $2/1024}' /proc/meminfo)
    caps=$(( $(to_mib "$GITLAB_MEM_LIMIT") + $(to_mib "$DIND_MEM_LIMIT") + $(to_mib "$RUNNER_MEM_LIMIT") ))
    if (( avail < caps )); then
      warn "Only ${avail} MiB RAM available; the stack may use up to ${caps} MiB"
    else
      ok "Memory: ${avail} MiB available, stack capped at ${caps} MiB"
    fi
  fi
}

# --- 2. secrets ----------------------------------------------------------------
ensure_secrets() {
  log "Secrets"
  if [[ -s $PASSWORD_FILE ]]; then
    ok "Root password already exists: $PASSWORD_FILE"
  else
    (
      umask 077
      mkdir -p "$(dirname "$PASSWORD_FILE")"
      # 30 random bytes -> 40 URL-safe characters
      openssl rand -base64 30 | tr '+/' '-_' > "$PASSWORD_FILE"
    )
    ok "Generated root password: $PASSWORD_FILE (mode 600, git-ignored)"
  fi
  chmod 700 "$(dirname "$PASSWORD_FILE")"
  chmod 600 "$PASSWORD_FILE"
  # SELinux hosts (Fedora/RHEL with enforcing): let containers read bind-mounted files.
  if command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled; then
    chcon -t container_file_t "$PASSWORD_FILE" config/gitlab.rb \
      || warn "Could not set the SELinux label on bind-mounted files"
  fi
}

# --- 3. start ------------------------------------------------------------------
start_stack() {
  log "Starting containers (GitLab's first boot takes about 5-10 minutes)"
  docker compose up --detach --wait --wait-timeout 1200
  ok "All containers are running and healthy"

  # GitLab's healthcheck turns green while `gitlab-ctl reconfigure` (DB migrations
  # included) is still running at container start. Wait until it reports completion.
  local c started booted=false
  c=$(docker compose ps --format '{{.Name}}' gitlab)
  started=$(docker inspect --format '{{.State.StartedAt}}' "$c")
  for _ in $(seq 1 120); do
    if docker logs --since "$started" "$c" 2>&1 | grep -c "gitlab Reconfigured!" >/dev/null; then
      booted=true
      break
    fi
    sleep 10
  done
  [[ $booted == true ]] || die "GitLab's reconfigure did not finish; see: docker compose logs gitlab"
  ok "GitLab finished reconfiguring"

  for _ in $(seq 1 60); do
    curl --silent --fail --output /dev/null "${GITLAB_URL}/users/sign_in" && {
      ok "GitLab answers at ${GITLAB_URL}"
      return
    }
    sleep 5
  done
  die "GitLab is healthy but ${GITLAB_URL} does not answer from this host"
}

# --- 4. temporary admin token ----------------------------------------------------
create_admin_token() {
  log "Creating a temporary admin token (valid 1 day, revoked when this script exits)"
  # Runs inside the GitLab container through the official service object.
  # The token is printed once and only captured into this shell's memory.
  TOKEN=$(docker compose exec -T gitlab gitlab-rails runner '
    user = User.find_by_username!("root")
    result = PersonalAccessTokens::CreateService.new(
      current_user: user,
      target_user: user,
      organization_id: user.organization_id || Organizations::Organization.first.id,
      params: {
        name: "setup-#{Time.now.utc.strftime("%Y%m%d-%H%M%S")}",
        description: "Temporary token used by scripts/setup.sh; revoked when it finishes",
        scopes: [:api, :admin_mode],
        expires_at: Date.tomorrow
      }
    ).execute
    abort("token creation failed: #{result.message}") unless result.success?
    puts result.payload[:personal_access_token].token
  ' 2>&1) || true
  # Rails also prints warnings; the token is the last line. Show the output only on failure.
  if [[ $(tail -n1 <<<"$TOKEN") == glpat-* ]]; then
    TOKEN=$(tail -n1 <<<"$TOKEN")
  else
    printf '%s\n' "$TOKEN" >&2
    TOKEN=""
    die "Could not create the temporary admin token (output above)"
  fi
  ok "Token created"
}

# --- 5. hardening settings ------------------------------------------------------------
apply_settings() {
  log "Applying instance settings (hardening + resource savings)"
  local before
  before=$(api GET /application/settings | jq -r '.prometheus_metrics_enabled')

  api PUT /application/settings \
    --data signup_enabled=false \
    --data default_project_visibility=private \
    --data default_group_visibility=private \
    --data default_snippet_visibility=private \
    --data 'restricted_visibility_levels[]=public' \
    --data minimum_password_length=12 \
    --data allow_runner_registration_token=false \
    --data throttle_unauthenticated_api_enabled=true \
    --data throttle_unauthenticated_web_enabled=true \
    --data usage_ping_enabled=false \
    --data prometheus_metrics_enabled=false \
    --data auto_devops_enabled=false \
    --data admin_mode=true \
    >/dev/null
  ok "Sign-ups off, private by default, public visibility restricted, admin mode on"
  ok "Unauthenticated rate limits on, service ping off, in-app metrics off, Auto DevOps off"

  # Puma/Sidekiq read the in-app metrics flag only at boot; restart them once.
  if [[ $before == true ]]; then
    log "Restarting Puma and Sidekiq so the in-app metrics change takes effect"
    docker compose exec -T gitlab gitlab-ctl restart puma >/dev/null
    docker compose exec -T gitlab gitlab-ctl restart sidekiq >/dev/null
    for _ in $(seq 1 60); do
      [[ $(api_code GET /version) == 200 ]] && { ok "Back up"; return; }
      sleep 5
    done
    die "GitLab did not come back after restarting Puma"
  fi
}

# --- 6. runner -------------------------------------------------------------------
RUNNER_CONFIG=/etc/gitlab-runner/config.toml

# Token currently stored in the runner-config volume (empty if not registered yet).
stored_runner_token() {
  docker compose exec -T gitlab-runner \
    sed -n 's/^[[:space:]]*token = "\(glrt-[^"]*\)".*/\1/p' "$RUNNER_CONFIG" 2>/dev/null | head -n1 || true
}

# Render config/runner.toml.tmpl with the given token and write it into the runner's volume,
# only when the content changed. The runner reloads config.toml by itself.
# Bash string replacement and stdin are used, so the token never appears in process arguments.
write_runner_config() {
  local cfg current
  cfg=$(<config/runner.toml.tmpl)
  cfg=${cfg//__GITLAB_IP__/$GITLAB_IP}
  cfg=${cfg//__RUNNER_TOKEN__/$1}
  current=$(docker compose exec -T gitlab-runner cat "$RUNNER_CONFIG" 2>/dev/null || true)
  if [[ $cfg == "$current" ]]; then
    ok "config.toml matches config/runner.toml.tmpl"
    return
  fi
  printf '%s\n' "$cfg" | docker compose exec -T gitlab-runner sh -c \
    "umask 077 && cat > ${RUNNER_CONFIG}.new && mv ${RUNNER_CONFIG}.new ${RUNNER_CONFIG}"
  ok "config.toml written from config/runner.toml.tmpl"
}

wait_runner_online() {
  local status=""
  for _ in $(seq 1 30); do
    status=$(api GET "/runners/$1" | jq -r '.status')
    [[ $status == online ]] && { ok "Runner #$1 is online"; return; }
    sleep 2
  done
  die "Runner #$1 did not come online (status: ${status}); see: docker compose logs gitlab-runner"
}

register_runner() {
  log "GitLab Runner"
  local token resp runner_id id

  token=$(stored_runner_token)
  if [[ -n $token ]]; then
    # Does GitLab still accept the stored token? (Not after GitLab's data was reset, for example.)
    if resp=$(printf '%s' "$token" |
              curl --silent --fail --data-urlencode "token@-" "${GITLAB_URL}/api/v4/runners/verify"); then
      runner_id=$(jq -r '.id' <<<"$resp")
      ok "Runner #${runner_id} already registered (token in the runner-config volume)"
      write_runner_config "$token"     # applies edits made to the template since last run
      wait_runner_online "$runner_id"
      return
    fi
    warn "The stored runner token is no longer valid; registering a new runner"
  fi

  # Runners with our name that have no working local config are orphans: remove them.
  for id in $(api GET "/runners/all?type=instance_type&per_page=100" |
              jq -r --arg d "$RUNNER_DESCRIPTION" '.[] | select(.description == $d) | .id'); do
    api DELETE "/runners/${id}" >/dev/null && warn "Removed orphaned runner #${id}"
  done

  # GitLab >= 16 flow: create the runner in GitLab first, then hand its token to the runner.
  # (The old shared registration token is deprecated and disabled in apply_settings.)
  resp=$(api POST /user/runners \
    --data runner_type=instance_type \
    --data-urlencode "description=${RUNNER_DESCRIPTION}" \
    --data tag_list=docker \
    --data run_untagged=true \
    --data access_level=not_protected \
    --data maximum_timeout=3600)
  runner_id=$(jq -r '.id' <<<"$resp")
  token=$(jq -r '.token' <<<"$resp")
  [[ $token == glrt-* ]] || die "Runner creation did not return a token"
  ok "Runner #${runner_id} created in GitLab"

  write_runner_config "$token"
  wait_runner_online "$runner_id"
}

# --- 7. demo project -----------------------------------------------------------------
setup_demo_project() {
  log "Demo project"
  if [[ $(api_code GET "/projects/${DEMO_PATH_ENC}") == 200 ]]; then
    ok "Project root/${DEMO_PROJECT} already exists; not pushing again"
    return
  fi

  api POST /projects \
    --data-urlencode "name=${DEMO_PROJECT}" \
    --data visibility=private \
    --data-urlencode "description=Demo Python package whose pipeline runs on the instance runner" \
    >/dev/null
  ok "Created project root/${DEMO_PROJECT}"

  WORKDIR=$(mktemp -d)
  cp -R demo-app/. "$WORKDIR/"
  find "$WORKDIR" \( -name __pycache__ -o -name .pytest_cache -o -name .ruff_cache \
                     -o -name dist -o -name '*.egg-info' \) -prune -exec rm -rf {} +
  git -C "$WORKDIR" init --quiet --initial-branch=main
  git -C "$WORKDIR" add --all
  git -C "$WORKDIR" -c user.name="GitLab bootstrap" -c user.email="root@${GITLAB_HOST}" \
    commit --quiet --message "Add demo app with CI pipeline"

  # The token comes from the environment through a one-off credential helper.
  # The empty helper first disables your global helpers, so the token is never
  # saved to your keyring and never appears in process arguments.
  # shellcheck disable=SC2016
  GIT_TERMINAL_PROMPT=0 GITLAB_PUSH_TOKEN="$TOKEN" git -C "$WORKDIR" \
    -c credential.helper= \
    -c 'credential.helper=!f() { echo username=root; echo "password=${GITLAB_PUSH_TOKEN}"; }; f' \
    push --quiet "${GITLAB_URL}/root/${DEMO_PROJECT}.git" main
  ok "Pushed demo-app/ to ${GITLAB_URL}/root/${DEMO_PROJECT}"
}

wait_for_pipeline() {
  log "Waiting for the demo pipeline (pulls CI images on the first run)"
  local resp status url
  for _ in $(seq 1 180); do
    resp=$(api GET "/projects/${DEMO_PATH_ENC}/pipelines?ref=main&per_page=1")
    status=$(jq -r '.[0].status // "none"' <<<"$resp")
    url=$(jq -r '.[0].web_url // ""' <<<"$resp")
    case $status in
      success)                  ok "Pipeline passed: ${url}"; return ;;
      failed|canceled|skipped)  die "Pipeline ${status}: ${url}" ;;
    esac
    sleep 5
  done
  die "Timed out waiting for the pipeline (last status: ${status}) ${url}"
}

summary() {
  cat <<EOF

  GitLab     ${GITLAB_URL}
  Login      root / password in ${PASSWORD_FILE}
  Runner     ${RUNNER_DESCRIPTION} (Admin > CI/CD > Runners)
  Demo       ${GITLAB_URL}/root/${DEMO_PROJECT}/-/pipelines
  Clone      git clone ${GITLAB_URL}/root/${DEMO_PROJECT}.git
             git clone ssh://git@${GITLAB_HOST}:${GITLAB_SSH_PORT}/root/${DEMO_PROJECT}.git

EOF
}

main() {
  preflight
  ensure_secrets
  start_stack
  create_admin_token
  apply_settings
  register_runner
  setup_demo_project
  wait_for_pipeline
  summary
}

main "$@"
