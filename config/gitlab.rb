# =============================================================================
# Omnibus GitLab configuration
# -----------------------------------------------------------------------------
# Mounted read-only via a Compose `config` and loaded with
#   GITLAB_OMNIBUS_CONFIG="from_file('/omnibus_config.rb')"
# The image runs `gitlab-ctl reconfigure` on every container start, so changes
# here take effect with:  docker compose up -d --force-recreate gitlab
#
# Machine-specific values (host name, ports) come from environment variables
# set in compose.yaml, which takes them from .env.
# =============================================================================

host      = ENV.fetch('GITLAB_HOST', 'gitlab.localhost')
http_port = ENV.fetch('GITLAB_HTTP_PORT', '8080')
ssh_port  = ENV.fetch('GITLAB_SSH_PORT', '2222')

# -----------------------------------------------------------------------------
# URL and ports
# -----------------------------------------------------------------------------
# Users see http://gitlab.localhost:8080 (external_url). nginx inside the container
# listens on port 80, and compose.yaml publishes 8080 -> 80.
# Without this, nginx would listen on the external_url port (8080) and collide with
# Puma's internal listener on 127.0.0.1:8080: Puma crash-loops and every page is a 502.
# The runner reaches the same nginx as http://gitlab (internal Docker name).
external_url "http://#{host}:#{http_port}"
nginx['listen_port'] = 80
# sshd listens on 22 in the container; clone URLs must show the published port.
gitlab_rails['gitlab_shell_ssh_port'] = ssh_port.to_i
# Plain HTTP on loopback. TLS is listed under "Before production" in the README.
letsencrypt['enable'] = false

# -----------------------------------------------------------------------------
# Initial root password: a Docker secret, never an environment variable
# -----------------------------------------------------------------------------
# Read only when the database is first seeded; changing the file later does nothing.
gitlab_rails['initial_root_password'] = File.read('/run/secrets/gitlab_root_password').strip
gitlab_rails['store_initial_root_password'] = false
gitlab_rails['display_initial_root_password'] = false

# -----------------------------------------------------------------------------
# Memory tuning: GitLab's "memory-constrained environments" profile
# https://docs.gitlab.com/omnibus/settings/memory_constrained_envs/
# -----------------------------------------------------------------------------
# Puma single mode: one process, no cluster manager or forked workers. Saves
# 100-400 MB per worker. Trade-off: lower request concurrency, and no phased
# (zero-downtime) restarts.
puma['worker_processes'] = 0

# Default is 20 threads; 10 is enough for a small team and lowers the memory peak.
sidekiq['concurrency'] = 10

# The bundled Prometheus stack (Prometheus, Alertmanager and the exporters) costs
# ~300 MB. Production monitoring belongs outside this host (README).
prometheus_monitoring['enable'] = false
prometheus['enable'] = false
alertmanager['enable'] = false
gitlab_exporter['enable'] = false
node_exporter['enable'] = false
postgres_exporter['enable'] = false
redis_exporter['enable'] = false
puma['exporter_enabled'] = false
sidekiq['metrics_enabled'] = false

# jemalloc returns freed memory to the OS sooner: more stable RSS for a little CPU.
gitlab_rails['env'] = {
  'MALLOC_CONF' => 'dirty_decay_ms:1000,muzzy_decay_ms:1000'
}

# Gitaly: limit concurrent push/clone operations per repository and git process spawns.
gitaly['configuration'] = {
  concurrency: [
    {
      'rpc' => "/gitaly.SmartHTTPService/PostReceivePack",
      'max_per_repo' => 3,
    }, {
      'rpc' => "/gitaly.SSHService/SSHUploadPack",
      'max_per_repo' => 3,
    },
  ],
}
gitaly['env'] = {
  'MALLOC_CONF' => 'dirty_decay_ms:1000,muzzy_decay_ms:1000',
  'GITALY_COMMAND_SPAWN_MAX_PARALLEL' => '2'
}

# Omnibus starts one nginx worker per *host* CPU (8 on the test machine), not per CPU
# the container may use. 2 is plenty behind a single Puma process.
nginx['worker_processes'] = 2

# Components this setup does not use. Each one off means less memory and less attack surface.
gitlab_kas['enable'] = false            # Kubernetes agent server
registry['enable'] = false              # container registry
gitlab_pages['enable'] = false          # static site hosting
gitlab_rails['gitlab_default_projects_features_container_registry'] = false

# -----------------------------------------------------------------------------
# Security
# -----------------------------------------------------------------------------
# Don't send usage data from this instance.
gitlab_rails['usage_ping_enabled'] = false

# Ban an IP for 1 h after 10 failed Git HTTP basic-auth attempts within 1 min
# (brute-force protection for Git over HTTP).
gitlab_rails['rack_attack_git_basic_auth'] = {
  'enabled' => true,
  'ip_whitelist' => ['127.0.0.1'],
  'maxretry' => 10,
  'findtime' => 60,
  'bantime' => 3600
}

# Application-level settings (sign-ups, default visibility, admin mode, rate limits,
# password length) live in the database, not in this file. scripts/setup.sh
# applies them through the API.
