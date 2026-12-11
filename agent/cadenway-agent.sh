#!/usr/bin/env bash
# GitOps agent of a Cadenway host: applies what cadenway-ops `main` describes, one run per timer tick.
#
# Pull-only: the host fetches the repository with a read-only deploy key; nothing reaches the VPS from
# outside. One host runs one or several environments (CADENWAY_ENVIRONMENTS), each as the Compose
# project cadenway-<env> with its own definitions (environments/<env>/services/), behind the single
# Traefik of the cadenway-edge project.
#
# For each environment, on a new commit:
#   1. check out the commit in the environment's worktree and decrypt its secrets into /run (tmpfs);
#   2. validate (no missing variable), pull, bring the infrastructure services up (idempotent);
#   3. for every deployable whose version is set and whose fingerprint changed or whose container is
#      not healthy: run its migrations in a one-off container, to which the agent gives the migrator
#      URL of its database, start the new container beside the old one, wait for `healthy`, then
#      remove the old one. A failure keeps the old container;
#      reconcile allowlisted companion replicas after their owners, with migrations on owners only;
#   4. record the commit as applied; or as failed when the desired state itself is wrong (never
#      retried); or retry on the next tick when the failure is transient (registry, network), and
#      notify once per commit. A migration that exits with 75 is transient too, but its retries
#      back off and are bounded: once they run out, the commit fails.
#
# Then, once the backends of every environment are done, the desktop update feed of each
# environment (the Compose project cadenway-<env>-desktop, compose/updates.yaml, never part of the
# backends' model) is brought to the commit recorded as applied, from a checkout of its own
# (feeds/<env>): its manifest (environments/<env>/desktop/update.json) is checked, then published
# with the feed's nginx configuration outside the worktree, and the feed gets a new container beside
# the old one. That attempt and the cleanup after it run as bounded processes (FEED_TIMEOUT,
# FEED_CLEANUP_TIMEOUT), so no docker call of the feed holds the lock past them. A manifest that is
# not valid is said once and not published (the previous one keeps being offered) without holding
# back any backend, rollbacks included; a feed that is not done is said once and finished on the
# next ticks.
#
# Configuration: /etc/cadenway/agent.env (written by Ansible). Decrypted values are never logged.
set -euo pipefail

readonly CONFIG_FILE=${CADENWAY_AGENT_CONFIG:-/etc/cadenway/agent.env}
# Plain KEY=value lines, exported so git sees GIT_SSH_COMMAND.
if [[ -r $CONFIG_FILE ]]; then
  set -a
  # shellcheck source=/dev/null
  source "$CONFIG_FILE"
  set +a
fi

: "${CADENWAY_REPO_URL:?CADENWAY_REPO_URL is required}"
readonly BRANCH=${CADENWAY_BRANCH:-main}
readonly ENVIRONMENTS=${CADENWAY_ENVIRONMENTS:?CADENWAY_ENVIRONMENTS is required}
readonly ROOT=${CADENWAY_ROOT:-/opt/cadenway}
readonly SETTINGS_DIR=${CADENWAY_SETTINGS_DIR:-/etc/cadenway}
readonly STATE_DIR=${CADENWAY_STATE_DIR:-/var/lib/cadenway-agent}
readonly SECRETS_DIR=${CADENWAY_SECRETS_DIR:-/run/cadenway}
readonly HEALTH_TIMEOUT=${CADENWAY_HEALTH_TIMEOUT:-60}
readonly LOCK_FILE=${CADENWAY_LOCK_FILE:-/run/lock/cadenway-agent.lock}
readonly MIRROR=$ROOT/ops.git
# Exit status of a failure worth retrying on the next tick (sysexits EX_TEMPFAIL).
readonly TRANSIENT=75
# The contract of a migration container (docs/deployment.md#migration-exit-codes): exit TRANSIENT
# means "nothing to fix, run me again as is" (a lock wait ran out, every step being idempotent);
# any other nonzero exit means "fix the cause first". The same image runs again for the same
# desired state, the first time after MIGRATION_RETRY_DELAY seconds, then after a delay doubled
# each time up to 16 times the first, MIGRATION_ATTEMPTS runs in all. The defaults wait 1, 2, 4, 8
# and 16 minutes: a timer tick each at first, about half an hour in all, enough for a nightly dump
# or a long transaction to release its locks, without a broken migration blocking its service for
# hours. The previous version keeps serving meanwhile.
readonly MIGRATION_ATTEMPTS=${CADENWAY_MIGRATION_ATTEMPTS:-6}
readonly MIGRATION_RETRY_DELAY=${CADENWAY_MIGRATION_RETRY_DELAY:-60}
# Companions are defined in their owner's Compose file and share its release and database.
declare -Ar COMPANION_OWNERS=(
  [task-service-relay]=task-service
  [notification-service-worker]=notification-service
)
# Positive replica counts require the owner's inline background process to be disabled.
declare -Ar COMPANION_OWNER_MODES=(
  [task-service-relay]=TASK_SERVICE_OUTBOX_MODE=dedicated
  [notification-service-worker]=NOTIFICATION_SERVICE_PROCESS_ROLE=api
)
# The update feed of the desktop application (compose/updates.yaml), a Compose project of its own:
# it serves what the agent publishes after a commit is applied, and its failure never blocks a
# backend.
readonly FEED_SERVICE=desktop-updates
# Seconds one attempt at the feed may take, image pull and health wait included, then the cleanup
# after it: a stalled registry or daemon costs a tick about their sum (plus 10 s each before a
# kill), never the systemd timeout of the whole run.
readonly FEED_TIMEOUT=${CADENWAY_FEED_TIMEOUT:-300}
readonly FEED_CLEANUP_TIMEOUT=${CADENWAY_FEED_CLEANUP_TIMEOUT:-90}
# This script, run again for the bounded steps of the feed (--feed-attempt, --feed-cleanup).
readonly SELF=${BASH_SOURCE[0]}
export SOPS_AGE_KEY_FILE=${SOPS_AGE_KEY_FILE:-/etc/cadenway/age.key}

ALERT_WEBHOOK_URL=''

log() { printf '%s\n' "$*" >&2; }

# Posts a one-line message to the environment's webhook (Slack-compatible `text`); logs it always.
# The URL is a secret: it reaches curl through a config file descriptor, never through its arguments.
notify() {
  local message=$1
  log "$message"
  [[ -n $ALERT_WEBHOOK_URL ]] || return 0
  jq -cn --arg text "$message" '{text: $text}' |
    curl -fsS --max-time 10 -H 'Content-Type: application/json' --data @- \
      --config <(printf 'url = "%s"\n' "$ALERT_WEBHOOK_URL") >/dev/null ||
    log "notify: the webhook did not accept the message"
}

# Keeps a bare mirror of the repository up to date with the branch.
fetch() {
  if [[ ! -d $MIRROR ]]; then
    git clone --quiet --bare "$CADENWAY_REPO_URL" "$MIRROR" || return 1
  fi
  git -C "$MIRROR" fetch --quiet --prune origin "+refs/heads/$BRANCH:refs/heads/$BRANCH"
}

# Checks out a commit, detached, in a stable worktree: Compose sees the same paths on every run.
# A worktree whose link to the mirror broke (mirror recreated) is created again.
checkout() {
  local worktree=$1 commit=$2
  if [[ -e $worktree/.git ]] && git -C "$worktree" checkout --quiet --detach --force "$commit"; then
    return 0
  fi
  rm -rf "$worktree"
  git -C "$MIRROR" worktree prune
  git -C "$MIRROR" worktree add --quiet --detach --force "$worktree" "$commit"
}

read_state() { cat "$1" 2>/dev/null || true; }

# Records a value by an atomic rename onto the file (never into a directory of that name): a full
# disk or a run stopped midway leaves the previous record, never a partial one. Fails when the value
# is not recorded. Arguments: file, value.
write_state() {
  if printf '%s\n' "$2" >"$1.new" && mv -fT "$1.new" "$1"; then
    return 0
  fi
  rm -f "$1.new"
  return 1
}

# Reads one variable from a dotenv file without sourcing it.
dotenv_value() {
  local file=$1 name=$2
  sed -n "s/^${name}=//p" "$file" | tail -n 1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"
}

# The single Traefik of the host; Compose recreates it only when its definition changed.
apply_edge() {
  local commit=$1 worktree=$ROOT/edge applied
  applied=$(read_state "$STATE_DIR/edge/applied")
  [[ $applied == "$commit" ]] && return 0
  checkout "$worktree" "$commit" || return 1
  docker compose -p cadenway-edge --project-directory "$worktree/compose" \
    -f "$worktree/compose/edge.yaml" --env-file "$SETTINGS_DIR/edge.env" \
    up -d --wait --wait-timeout 120 --remove-orphans || return 1
  mkdir -p "$STATE_DIR/edge"
  printf '%s\n' "$commit" >"$STATE_DIR/edge/applied"
}

# The directory the update feed serves and the nginx configuration it runs, outside the worktree:
# a checkout of a commit that is not applied yet, or a worktree created again, never changes what
# clients are offered, even when the feed's container restarts.
feed_dir() { printf '%s\n' "$ROOT/published/$1/desktop"; }
feed_conf_dir() { printf '%s\n' "$ROOT/published/$1/nginx"; }

# The feed's own checkout of the applied commit. The backends' worktree (envs/<env>) only moves to a
# commit being applied or, after a commit fails, back to the applied one: services that mount files
# from it (the NATS configuration) never restart on an older checkout because a feed is finished.
feed_tree() { printf '%s\n' "$ROOT/feeds/$1"; }

# The nginx configuration of the feed's checkout, by the SHA-256 of its content. Each revision has
# its own file, never rewritten: a container keeps the file it was created with, so the one that
# serves still starts after a restart or a reboot when a newer configuration failed, and Compose sees
# a changed configuration as a changed definition. A commit without the file names one that never
# exists (it has no feed).
feed_conf() {
  local source sum=none
  source=$(feed_tree "$1")/compose/updates/nginx.conf
  if [[ -f $source ]]; then
    sum=$(sha256sum "$source" | cut -d' ' -f1) || return 1
  fi
  printf '%s/%s.conf\n' "$(feed_conf_dir "$1")" "$sum"
}

# The host settings of an environment the feed is brought up with, by the SHA-256 of their file
# (written by Ansible), `none` without one. The `feed` record carries it beside the commit: settings
# that change while an attempt runs leave a record of the old ones, so the next tick brings the feed
# up again, without Ansible touching the agent's state outside its lock. Arguments: environment.
feed_settings() {
  local file=$SETTINGS_DIR/env/$1.env
  if [[ -f $file ]]; then
    sha256sum "$file" | cut -d' ' -f1
  else
    echo none
  fi
}

# The Traefik router and service of the feed: the environment and its domain, dots made dashes. A
# container brought up for a new domain beside the one still serving the old domain declares a
# router of its own, never the same router with another Host rule (a conflict that disables both).
# Arguments: environment.
feed_route() {
  local domain
  domain=$(dotenv_value "$SETTINGS_DIR/env/$1.env" DOMAIN 2>/dev/null) || domain=''
  domain=$(tr -c 'A-Za-z0-9\n' '-' <<<"${domain:-none}")
  printf 'desktop-updates-%s-%s\n' "$1" "$domain"
}

# Runs docker compose for the update feed of one environment, from the feed's checkout: the project
# cadenway-<env>-desktop, with the environment's public settings (domain, environment name), its
# router name (feed_route) and the published directory and configuration. Arguments: environment,
# Compose arguments.
feed_compose() {
  local env=$1 tree conf route
  shift
  tree=$(feed_tree "$env")
  conf=$(feed_conf "$env") || return 1
  route=$(feed_route "$env")
  CADENWAY_DESKTOP_FEED=$(feed_dir "$env") CADENWAY_DESKTOP_FEED_CONF=$conf \
    CADENWAY_DESKTOP_FEED_ROUTE=$route \
    docker compose -p "cadenway-$env-desktop" --project-directory "$tree/compose" \
    -f "$tree/compose/updates.yaml" --env-file "$SETTINGS_DIR/env/$env.env" "$@"
}

# Runs docker compose for one environment with its definitions, settings, versions and secrets.
env_compose() {
  local env=$1
  shift
  local worktree=$ROOT/envs/$env
  local process_file=$worktree/environments/$env/processes.env
  local -a process_settings=()
  [[ ! -f $process_file ]] || process_settings=(--env-file "$process_file")
  CADENWAY_SERVICES=../environments/$env/services \
    docker compose -p "cadenway-$env" --project-directory "$worktree/compose" \
    -f "$worktree/compose/compose.yaml" \
    --env-file "$SETTINGS_DIR/env/$env.env" \
    --env-file "$worktree/environments/$env/versions.env" \
    --env-file "$SECRETS_DIR/$env/secrets.env" \
    "${process_settings[@]}" \
    "$@"
}

# Replica counts and owner modes are desired Git state, independent of image releases. Keep the
# optional file limited to these literal, non-secret settings before Compose interpolates it.
valid_process_settings() {
  local file=$ROOT/envs/$1/environments/$1/processes.env line key
  local -A seen=()
  [[ ! -L $file ]] || return 1
  [[ -e $file ]] || return 0
  [[ -f $file ]] || return 1
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%$'\r'}
    case $line in
      '' | \#*) continue ;;
      TASK_SERVICE_RELAY_REPLICAS=[012] | NOTIFICATION_SERVICE_WORKER_REPLICAS=[012] | \
        TASK_SERVICE_OUTBOX_MODE=legacy | TASK_SERVICE_OUTBOX_MODE=dedicated | \
        NOTIFICATION_SERVICE_PROCESS_ROLE=combined | NOTIFICATION_SERVICE_PROCESS_ROLE=api) ;;
      *) return 1 ;;
    esac
    key=${line%%=*}
    [[ ! -v seen[$key] ]] || return 1
    seen[$key]=1
  done <"$file"
}

# Deployables are the files of environments/<env>/services/; their version is <NAME>_VERSION.
version_variable() { printf '%s_VERSION' "$(tr '[:lower:]-' '[:upper:]_' <<<"$1")"; }
# The secret that holds the URL of a deployable's database migrator, as the definitions named it
# when they referenced it: TASK_SERVICE_MIGRATION_DATABASE_URL for task-service.
migration_variable() {
  printf '%s_MIGRATION_DATABASE_URL' "$(tr '[:lower:]-' '[:upper:]_' <<<"$1")"
}

# Deployables of the environment whose definition connects to a database (declares DATABASE_URL):
# their migrations run as the migrator of that database, so each one needs its migrator URL.
database_deployables() {
  local env=$1
  env_compose "$env" config --format json 2>/dev/null |
    jq -r '.services | to_entries[] | select(.value.environment.DATABASE_URL != null) | .key' |
    grep -xF -f <(basename -s .yaml "$ROOT/envs/$env/environments/$env/services"/*.yaml) || true
}

# Container ids of one service of the environment, oldest first. Only companions reconcile stopped
# containers as well, so abandoned rollout candidates cannot accumulate across commits.
service_containers() {
  local -a states=()
  [[ ${3:-} != all ]] || states=(--all)
  docker ps "${states[@]}" --filter "label=com.docker.compose.project=cadenway-$1" \
    --filter "label=com.docker.compose.service=$2" --format '{{.CreatedAt}}|{{.ID}}' |
    sort | cut -d'|' -f2
}

container_health() {
  docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$1"
}

# Waits until every given container reports `healthy` or, for owners without a healthcheck,
# `running`. Fails on an unhealthy status, an exit or a timeout.
wait_healthy() {
  local required=$1 deadline=$((SECONDS + HEALTH_TIMEOUT)) id status
  shift
  for id in "$@"; do
    while :; do
      status=$(container_health "$id") || return 1
      case $status in
        healthy) break ;;
        running) [[ $required == yes ]] || break ;;
        unhealthy | exited | dead) return 1 ;;
      esac
      ((SECONDS < deadline)) || return 1
      sleep 2
    done
  done
}

# Fingerprint of what a service should run: Compose's own hash (image, environment, definition)
# plus the contents of the configs it mounts, which that hash leaves out.
fingerprint() {
  local env=$1 service=$2 hash configs
  hash=$(env_compose "$env" config --hash "$service" | awk '{print $2}') || return 1
  [[ -n $hash ]] || return 1
  configs=$(env_compose "$env" config --format json | jq -r --arg s "$service" '
    [.services[$s].configs // [] | .[] | .source] as $used
    | [.configs // {} | to_entries[] | select(.key as $k | $used | index($k)) | .value.content // ""]
    | tostring' | sha256sum | cut -d' ' -f1) || return 1
  printf '%s %s\n' "$hash" "$configs"
}

# Applies the service's migrations in a one-off container; images without dist/migrate.js have none.
# The agent gives that container the migrator URL of the service (migration_variable, from the
# secrets) as MIGRATION_DATABASE_URL, so no definition has to declare it: once a definition drops
# the entry, its long-running container connects as the application role only and never holds the
# owner of its schema (docs/database.md). `-e` without a value makes Compose read it from the
# environment of this one command, so it never appears in an argument list; it overrides the entry
# a definition may still carry. A deployable without a database has no such secret and gets nothing.
migrate() {
  local env=$1 service=$2 url
  local -a forward=()
  url=$(dotenv_value "$SECRETS_DIR/$env/secrets.env" "$(migration_variable "$service")")
  if [[ -n $url ]]; then
    forward=(-e MIGRATION_DATABASE_URL)
  fi
  MIGRATION_DATABASE_URL=$url env_compose "$env" run --rm --no-deps -T "${forward[@]}" "$service" \
    sh -c 'if [ -f dist/migrate.js ]; then exec node dist/migrate.js; fi'
}

# Starts the new container beside the old ones, then removes the old ones once it is healthy.
# Compose keeps the old containers (`--no-recreate`) and adds one with the desired configuration;
# Traefik only routes to healthy containers, the Docker DNS of the internal network to both.
roll_out() {
  local env=$1 service=$2 old new id
  mapfile -t old < <(service_containers "$env" "$service")
  env_compose "$env" up -d --no-deps --no-recreate \
    --scale "$service=$((${#old[@]} + 1))" "$service" || return 1
  mapfile -t new < <(comm -13 <(printf '%s\n' "${old[@]}" | sort) \
    <(service_containers "$env" "$service" | sort))
  if ((${#new[@]} == 0)) || ! wait_healthy no "${new[@]}"; then
    log "$env/$service: the new container is not healthy; the old one keeps serving"
    for id in "${new[@]}"; do docker rm -f "$id" >/dev/null || true; done
    return 1
  fi
  for id in "${old[@]}"; do
    docker stop --time 30 "$id" >/dev/null && docker rm "$id" >/dev/null || return 1
  done
}

# The retry record of a deployable's migrations, "<attempts> <not before, epoch seconds>
# <fingerprint>", belongs to one desired state: a changed fingerprint starts with a full budget, as
# does every migration after a failed commit. Prints the attempts made, the time before which the
# next one waits and whether the record is sound: "0 0 ok" without a record for this desired state.
# A record that exists but cannot be read or parsed counts as exhausted, "<MIGRATION_ATTEMPTS - 1>
# 0 corrupt": one last attempt, never a fresh budget, so lost state cannot make retries unbounded.
# Numbers are decimal without a leading zero, which Bash arithmetic would read as octal.
# Arguments: environment, service, desired fingerprint.
migration_retry_state() {
  local file=$STATE_DIR/$1/migration-retries/$2 record
  if [[ ! -e $file && ! -L $file ]]; then
    printf '0 0 ok\n'
    return
  fi
  record=$(cat "$file" 2>/dev/null) || record=''
  if [[ ! $record =~ ^(0|[1-9][0-9]{0,2})\ (0|[1-9][0-9]{0,11})\ ([0-9a-f]+\ [0-9a-f]+)$ ]]; then
    printf '%s 0 corrupt\n' "$((MIGRATION_ATTEMPTS - 1))"
  elif [[ ${BASH_REMATCH[3]} == "$3" ]]; then
    printf '%s %s ok\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
  else
    printf '0 0 ok\n'
  fi
}

# Saves the retry record of a deployable's migrations atomically: a crash or a full disk leaves the
# previous record or the new one, never a truncated one. Fails when the record cannot be saved.
# Arguments: record file, attempts, not before, fingerprint.
save_migration_retry() {
  local file=$1 tmp
  mkdir -p "${file%/*}" || return 1
  tmp=$(mktemp "${file%/*}/.${file##*/}.XXXXXX") || return 1
  if ! printf '%s %s %s\n' "$2" "$3" "$4" >"$tmp" || ! mv -f "$tmp" "$file"; then
    rm -f "$tmp"
    return 1
  fi
}

# Succeeds, and says so, while the next migration attempt of a deployable has to wait.
# Arguments: environment, service, desired fingerprint.
migration_waits() {
  local attempts not_before _ now
  read -r attempts not_before _ < <(migration_retry_state "$1" "$2" "$3")
  printf -v now '%(%s)T' -1
  ((now < not_before)) || return 1
  log "$1/$2: migration attempt $((attempts + 1)) of $MIGRATION_ATTEMPTS in $((not_before - now)) s; the running version, if any, keeps serving"
}

# Runs the migrations of a deployable under the retry contract of MIGRATION_ATTEMPTS.
# Arguments: environment, service, desired fingerprint.
# Returns 0 once migrated; TRANSIENT after an attempt that exited with TRANSIENT while attempts are
# left and the retry record is saved; 1 on any other failure, when no attempt is left or when the
# retry record cannot be saved.
migrate_with_retries() {
  local env=$1 service=$2 desired=$3 retry attempts _ soundness now code=0 delay
  retry=$STATE_DIR/$env/migration-retries/$service
  read -r attempts _ soundness < <(migration_retry_state "$env" "$service" "$desired")
  if [[ $soundness != ok ]]; then
    notify "cadenway $env: the migration retry record of $service cannot be read; counted as exhausted, one last attempt"
  fi
  migrate "$env" "$service" || code=$?
  if ((code == 0)); then
    rm -f "$retry"
    return 0
  fi
  if ((code != TRANSIENT)); then
    rm -f "$retry"
    log "$env/$service: the migrations failed (exit $code)"
    return 1
  fi
  attempts=$((attempts + 1))
  if ((attempts >= MIGRATION_ATTEMPTS)); then
    rm -f "$retry"
    log "$env/$service: the migrations failed temporarily (exit $TRANSIENT) $attempts times; no attempt left"
    return 1
  fi
  # Doubled after each attempt, up to 16 times the first delay.
  delay=$((MIGRATION_RETRY_DELAY << (attempts < 5 ? attempts - 1 : 4)))
  printf -v now '%(%s)T' -1
  # Without a durable count the next attempt would start from zero: fail now rather than retry
  # without a bound.
  if ! save_migration_retry "$retry" "$attempts" "$((now + delay))" "$desired"; then
    notify "cadenway $env: the migrations of $service failed temporarily (exit $TRANSIENT), but the retry state cannot be saved in ${retry%/*}; failing instead of retrying"
    return 1
  fi
  log "$env/$service: the migrations failed temporarily (exit $TRANSIENT), attempt $attempts of $MIGRATION_ATTEMPTS; retrying the same image in $delay s, the running version, if any, keeps serving"
  return "$TRANSIENT"
}

# Brings one deployable to its desired state. A no-op when its fingerprint is the one applied and
# every container runs that configuration and is healthy. Returns 1 when the desired state fails
# (migrations, health), TRANSIENT when its image cannot be pulled or its migrations will run again.
apply_service() {
  local env=$1 service=$2 record desired hash container code
  local -a running
  record=$STATE_DIR/$env/services/$service
  desired=$(fingerprint "$env" "$service") || return 1
  hash=${desired%% *}
  mapfile -t running < <(service_containers "$env" "$service")
  if ((${#running[@]})) && [[ $(read_state "$record") == "$desired" ]]; then
    local unchanged=true
    for container in "${running[@]}"; do
      [[ $(docker inspect --format '{{index .Config.Labels "com.docker.compose.config-hash"}}' \
        "$container") == "$hash" ]] || unchanged=false
      [[ $(container_health "$container") =~ ^(healthy|running)$ ]] || unchanged=false
    done
    [[ $unchanged == true ]] && return 0
  fi

  if migration_waits "$env" "$service" "$desired"; then
    return "$TRANSIENT"
  fi
  env_compose "$env" pull --quiet "$service" || {
    log "$env/$service: the image cannot be pulled"
    return "$TRANSIENT"
  }
  code=0
  migrate_with_retries "$env" "$service" "$desired" || code=$?
  ((code == 0)) || return "$code"
  if ((${#running[@]} == 0)); then
    if ! env_compose "$env" up -d --no-deps --wait --wait-timeout "$HEALTH_TIMEOUT" "$service"; then
      # An unhealthy first container would later look applied: it goes.
      env_compose "$env" rm --stop --force "$service" >/dev/null || true
      log "$env/$service: the first container is not healthy"
      return 1
    fi
  else
    roll_out "$env" "$service" || return 1
  fi
  mkdir -p "${record%/*}"
  printf '%s\n' "$desired" >"$record"
}

# A companion is an internal process, using its owner's image and application database. A missing
# definition is equivalent to zero replicas, including when rolling back to an older Compose file.
companion_replicas() {
  local env=$1 service=$2 owner=${COMPANION_OWNERS[$2]}
  local owner_mode=${COMPANION_OWNER_MODES[$service]}
  env_compose "$env" config --format json | jq -er --arg service "$service" --arg owner "$owner" \
    --arg mode_variable "${owner_mode%%=*}" --arg mode "${owner_mode#*=}" '
    .services[$service] as $companion | .services[$owner] as $owner
    | if $companion == null then 0
      elif $owner == null or $companion.image != $owner.image
        or ($companion.networks // {} | keys) != ["internal"]
        or ($companion.labels // {} | length) != 0
        or ($companion.ports // [] | length) != 0
        or $companion.network_mode != null
        or ($companion.healthcheck.test // ["NONE"])[0] == "NONE"
        or $companion.healthcheck.disable == true
        or ($companion.environment.DATABASE_URL // "") == ""
        or $companion.environment.DATABASE_URL != $owner.environment.DATABASE_URL
        or ($companion.environment // {} | has("MIGRATION_DATABASE_URL"))
        or ([0, 1, 2] | index($companion.deploy.replicas)) == null
        or ($companion.deploy.replicas > 0 and (
          $owner.environment[$mode_variable] != $mode
          or ($owner.healthcheck.test // ["NONE"])[0] == "NONE"
          or $owner.healthcheck.disable == true))
      then error("invalid companion definition")
      else $companion.deploy.replicas end'
}

# Stops only containers identified by this environment and companion's Compose labels. A longer
# grace than for HTTP services lets Nest close the worker and settle an in-flight attempt.
stop_companion() {
  local id
  for id in "$@"; do
    docker stop --time 60 "$id" >/dev/null && docker rm "$id" >/dev/null || return 1
  done
}

# Reconciles a companion after its owner applied. Keep healthy matching replicas on scale changes.
# Start replacement candidates together and wait for all of them before touching older instances.
apply_companion() {
  local env=$1 service=$2 replicas=$3 inventory record desired hash id count code=0
  local -a before=() kept=() obsolete=() new=()
  inventory=$(service_containers "$env" "$service" all) || return 1
  mapfile -t before < <(printf '%s' "$inventory")
  if ((replicas == 0)); then
    stop_companion "${before[@]}"
    return
  fi

  record=$STATE_DIR/$env/services/$service
  desired=$(fingerprint "$env" "$service") || return 1
  hash=${desired%% *}
  for id in "${before[@]}"; do
    if ((${#kept[@]} < replicas)) && [[ $(read_state "$record") == "$desired" ]] &&
      [[ $(container_health "$id") == healthy ]] &&
      [[ $(docker inspect --format '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$id") == "$hash" ]]; then
      kept+=("$id")
    else
      obsolete+=("$id")
    fi
  done

  count=$((replicas - ${#kept[@]}))
  if ((count > 0)); then
    env_compose "$env" pull --quiet "$service" || return "$TRANSIENT"
    # Create without starting, so Compose cannot restart a stopped container from an older release.
    env_compose "$env" up --no-start --no-deps --no-recreate \
      --scale "$service=$((${#before[@]} + count))" "$service" || code=$?
    inventory=$(service_containers "$env" "$service" all) || return 1
    mapfile -t new < <(comm -13 <(printf '%s\n' "${before[@]}" | sort) <(printf '%s\n' "$inventory" | sort))
    if ((code != 0 || ${#new[@]} != count)) || ! docker start "${new[@]}" >/dev/null ||
      ! wait_healthy yes "${new[@]}"; then
      log "$env/$service: companion candidates failed; retaining the earlier instances"
      for id in "${new[@]}"; do docker rm -f "$id" >/dev/null || true; done
      return 1
    fi
  fi
  stop_companion "${obsolete[@]}" || return 1
  mkdir -p "${record%/*}"
  printf '%s\n' "$desired" >"$record"
}

# Decrypts the environment's secrets into tmpfs, readable by root only. Values are written
# single-quoted so Compose takes them literally: a `$` in a password is neither expanded nor logged.
# Arguments: environment, optional worktree (the backends' by default).
decrypt_secrets() {
  local env=$1 worktree=${2:-$ROOT/envs/$1} plain line key value
  install -d -m 0700 "$SECRETS_DIR/$env" || return 1
  plain=$(sops --decrypt --input-type dotenv --output-type dotenv \
    "$worktree/environments/$env/secrets.sops.env") || return 1
  (
    umask 077
    while IFS= read -r line; do
      [[ -z $line || $line == \#* ]] && continue
      key=${line%%=*}
      value=${line#*=}
      if [[ $value == *"'"* ]]; then
        log "$env: the secret $key contains a single quote, which an env file cannot carry"
        exit 1
      fi
      printf "%s='%s'\n" "$key" "$value"
    done <<<"$plain" >"$SECRETS_DIR/$env/secrets.env"
  )
}

# Logs in to GHCR when the environment has a pull token (private images). The credentials live in a
# per-run Docker configuration under /run, never in /root/.docker.
login_registry() {
  local env=$1 secrets=$SECRETS_DIR/$1/secrets.env user token
  token=$(dotenv_value "$secrets" GHCR_PULL_TOKEN)
  [[ -n $token ]] || return 0
  user=$(dotenv_value "$secrets" GHCR_PULL_USER)
  export DOCKER_CONFIG=$SECRETS_DIR/$env/docker
  install -d -m 0700 "$DOCKER_CONFIG"
  docker login ghcr.io --username "${user:-cadenway}" --password-stdin <<<"$token" >/dev/null
}

# Names of the variables the stack uses but nobody set (versions excepted: unreleased is allowed),
# and of the migrator URLs missing from the secrets. No definition has to reference a migrator URL:
# the agent gives it to the migration container itself, so it checks each one as Compose checks a
# referenced variable, and a commit without it is refused before anything changes.
missing_variables() {
  local env=$1 secrets=$SECRETS_DIR/$1/secrets.env service variable
  {
    env_compose "$env" config -q 2>&1 >/dev/null |
      grep -o 'The [^ ]* variable is not set' | tr -d '\\"' | awk '{print $2}' |
      grep -v '_VERSION$' || true
    for service in $(database_deployables "$env"); do
      variable=$(migration_variable "$service")
      [[ -n $(dotenv_value "$secrets" "$variable") ]] || printf '%s\n' "$variable"
    done
  } | sort -u
}

# Refuses a desktop update manifest that is not the static JSON of the Tauri updater: exactly one
# JSON document, an object whose `version` is a SemVer 2.0.0 version (no leading zero in a numeric
# identifier, no empty identifier), whose optional `pub_date` is an RFC 3339 date and time that
# exists (no 31 February, no leap second, at most 9 decimals) and whose optional `notes` is a
# string, and whose `platforms` names at least one target, each with an `https://` installer `url`
# whose host is a domain name (non-empty labels, a last label that is not a number: neither decimal
# nor hexadecimal like `0x1`, which the updater's URL parser reads as an IPv4 address and refuses)
# with an optional port up to 65535, and a non-empty `signature`. The updater parses the date and
# every platform's address before it picks its own, so one bad field would fail every update check:
# the host has no copy of the updater's parser, so these checks mirror what it refuses. The feed
# serves the file as it is, so a stream of several documents is refused too. No manifest is valid
# (no update offered). Arguments: environment.
valid_feed_manifest() {
  local manifest
  manifest=$(feed_tree "$1")/environments/$1/desktop/update.json
  [[ ! -e $manifest ]] ||
    jq -e -s '
      def identifier: "(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)";
      def semver: "^(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)"
        + "(-" + identifier + "(\\." + identifier + ")*)?"
        + "(\\+[0-9A-Za-z-]+(\\.[0-9A-Za-z-]+)*)?$";
      def rfc3339: "^(?<y>[0-9]{4})-(?<m>0[1-9]|1[0-2])-(?<d>0[1-9]|[12][0-9]|3[01])"
        + "T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](\\.[0-9]{1,9})?"
        + "(Z|[+-]([01][0-9]|2[0-3]):[0-5][0-9])$";
      def days($y; $m):
        if $m == 2 then
          (if ($y % 4 == 0 and $y % 100 != 0) or $y % 400 == 0 then 29 else 28 end)
        elif [4, 6, 9, 11] | index($m) then 30
        else 31 end;
      def real_date: test(rfc3339) and
        (capture(rfc3339) | (.y | tonumber) as $y | (.m | tonumber) as $m
          | (.d | tonumber) <= days($y; $m));
      def dns_label: "[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?";
      def installer: "^https://(" + dns_label + "\\.)*(?<last>" + dns_label + ")"
        + "(:(?<port>[0-9]{1,5}))?(/[^\\s]*)?$";
      def installer_url: test(installer) and
        (capture(installer) | (.last | test("^([0-9]+|0[xX][0-9A-Fa-f]*)$") | not)
          and (.port == null or (.port | tonumber) <= 65535));
      length == 1 and (.[0] | type == "object" and
        (.version | type == "string" and test(semver)) and
        ((has("pub_date") | not) or (.pub_date | type == "string" and real_date)) and
        ((has("notes") | not) or (.notes | type == "string")) and
        (.platforms | type == "object" and length > 0 and all(.[];
          type == "object" and
          (.url | type == "string" and installer_url) and
          (.signature | type == "string" and length > 0))))' \
      "$manifest" >/dev/null 2>&1
}

# Publishes the feed's nginx configuration of the feed's checkout and, unless told to keep the
# previous one (a manifest that was refused), its manifest, each by an atomic rename: the feed serves
# either the previous file or the new one, never a partial one. A commit without a manifest
# withdraws it. Arguments: environment, `manifest` or `configuration`.
publish_feed() {
  local env=$1 tree dir conf manifest source_conf
  tree=$(feed_tree "$env")
  manifest=$tree/environments/$env/desktop/update.json
  source_conf=$tree/compose/updates/nginx.conf
  dir=$(feed_dir "$env")
  conf=$(feed_conf "$env") || return 1
  mkdir -p "$dir" "$(feed_conf_dir "$env")" || return 1
  # A revision already published is the same content: it is never rewritten under a container.
  if [[ -f $source_conf && ! -e $conf ]]; then
    cp "$source_conf" "$conf.new" && chmod 0644 "$conf.new" && mv -fT "$conf.new" "$conf" ||
      return 1
  fi
  [[ $2 == manifest ]] || return 0
  if [[ ! -e $manifest ]]; then
    rm -f "$dir/update.json"
    return
  fi
  cp "$manifest" "$dir/.update.json.new" && chmod 0644 "$dir/.update.json.new" &&
    mv -fT "$dir/.update.json.new" "$dir/update.json"
}

# Says once per commit that its feed is not done; the next ticks try again (finish_applied_feed).
# Arguments: environment, commit, what went wrong.
feed_not_done() {
  local env=$1 commit=$2 state=$STATE_DIR/$1
  if [[ $(read_state "$state/feed-retrying") != "$commit" ]]; then
    write_state "$state/feed-retrying" "$commit" || true
    notify "cadenway $env: $3 at ${commit:0:12}; the backends are applied; retrying"
  fi
}

# The Compose configuration hash a container was created with. Arguments: container id.
config_hash() {
  docker inspect --format '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$1"
}

# Brings a container of the feed's checkout definition up and records it in `feed-container` once it
# is healthy; the container recorded before keeps serving until then. Runs in a feed attempt (its
# own process, under FEED_TIMEOUT), so every docker call is bounded; what it leaves behind when it
# fails or is cut off, the cleanup removes (feed_cleanup). A checkout without the feed's definition
# (a commit older than the feed) records no container: the cleanup removes them all.
# - The recorded container, when it has the desired definition (its Compose hash) and is healthy,
#   is kept as is.
# - Any other container (the leftover of an interrupted attempt) is removed before Compose runs:
#   with `--no-recreate` it would start a stopped one instead of creating one from the definition.
# Arguments: environment.
start_feed() {
  local env=$1 state=$STATE_DIR/$1 hash serving list id
  local -a all=() new=()
  if [[ ! -f $(feed_tree "$env")/compose/updates.yaml ]]; then
    rm -f "$state/feed-container"
    return
  fi
  hash=$(feed_compose "$env" config --hash "$FEED_SERVICE" | awk '{print $2}') || return 1
  [[ -n $hash ]] || return 1
  # A listing that fails is not an empty one: nothing is removed or recorded from it.
  list=$(service_containers "$env-desktop" "$FEED_SERVICE" all) || return 1
  [[ -z $list ]] || mapfile -t all <<<"$list"
  serving=$(read_state "$state/feed-container")
  [[ -n $serving ]] && printf '%s\n' "${all[@]}" | grep -qxF -- "$serving" || serving=''
  if [[ -n $serving && $(config_hash "$serving") == "$hash" &&
    $(container_health "$serving") == healthy ]]; then
    return 0
  fi
  for id in "${all[@]}"; do
    [[ $id == "$serving" ]] || docker rm -f "$id" >/dev/null || return 1
  done
  feed_compose "$env" pull --quiet "$FEED_SERVICE" || return 1
  feed_compose "$env" up -d --no-deps --no-recreate \
    --scale "$FEED_SERVICE=$((${serving:+1} + 1))" "$FEED_SERVICE" || return 1
  list=$(service_containers "$env-desktop" "$FEED_SERVICE" all) || return 1
  mapfile -t new < <(grep -vxF -e "${serving:-^}" <<<"$list")
  ((${#new[@]} == 1)) && [[ $(config_hash "${new[0]}") == "$hash" ]] &&
    wait_healthy yes "${new[0]}" || return 1
  write_state "$state/feed-container" "${new[0]}"
}

# Removes every feed container but the recorded one, stopping each first so the requests it serves
# end. Runs after each attempt, success or failure, in a process of its own under
# FEED_CLEANUP_TIMEOUT: a candidate that failed, was cut off or was never recorded goes, and so
# does the container a new one replaced. Arguments: environment.
feed_cleanup() {
  local env=$1 keep list id status=0
  keep=$(read_state "$STATE_DIR/$env/feed-container")
  list=$(service_containers "$env-desktop" "$FEED_SERVICE" all) || return 1
  for id in $list; do
    [[ $id != "$keep" ]] || continue
    docker stop --time 10 "$id" >/dev/null 2>&1 || true
    docker rm -f "$id" >/dev/null || status=1
  done
  return "$status"
}

# Removes the nginx configurations no feed container of the environment mounts any more, keeping
# the one of the checked-out commit. Runs once the feed serves that commit; a listing or an
# inspection that fails removes nothing. Arguments: environment.
prune_feed_conf() {
  local env=$1 dir current ids mounts file
  local -A used=()
  dir=$(feed_conf_dir "$env")
  current=$(feed_conf "$env") || return 0
  used[$current]=1
  ids=$(timeout --kill-after=10 60 docker ps -aq \
    --filter "label=com.docker.compose.project=cadenway-$env-desktop") || return 0
  if [[ -n $ids ]]; then
    # shellcheck disable=SC2086 # one container id per word
    mounts=$(timeout --kill-after=10 60 docker inspect \
      --format '{{range .Mounts}}{{println .Source}}{{end}}' $ids) || return 0
    while IFS= read -r file; do
      [[ -z $file ]] || used[$file]=1
    done <<<"$mounts"
  fi
  for file in "$dir"/*.conf; do
    [[ -e $file && ! -v "used[$file]" ]] || continue
    rm -f "$file"
  done
}

# One attempt at the feed, in a process of its own that reconcile_feed runs under FEED_TIMEOUT:
# GNU timeout signals the whole process group, so a docker call that hangs (an inventory, an
# inspection, a stop, a pull) ends with it. Exits 2 when the files cannot be published, 1 when the
# feed is not up. Arguments: environment, `manifest` or `configuration` (publish_feed).
feed_attempt() {
  publish_feed "$1" "$2" || exit 2
  start_feed "$1" || exit 1
}

# Brings the feed to the recorded applied commit from a checkout of its own (feeds/<env>), never the
# backends' worktree, and as a Compose project of its own (cadenway-<env>-desktop, file
# compose/updates.yaml), never part of the backends' model: a feed definition that does not load or
# start never holds a backend back. Decrypts the secrets for the alert webhook only. A manifest that
# is not valid is said once for its commit and not published: the previous one keeps being offered,
# and the rest of the feed (its configuration and container) still follows the commit. The `feed`
# record is removed before anything is published, so a commit whose feed is not done, a rollback to
# an older one included, is tried again on the next tick. Every docker call runs in a bounded
# process: the attempt (FEED_TIMEOUT), then the cleanup (FEED_CLEANUP_TIMEOUT), whatever the
# attempt's outcome. The record names the commit and the host settings read before the attempt
# (feed_settings). Arguments: environment, applied commit.
reconcile_feed() {
  local env=$1 commit=$2 state=$STATE_DIR/$1 tree publish=manifest status=0 settings
  tree=$(feed_tree "$env")
  settings=$(feed_settings "$env") || {
    log "$env: the host settings cannot be read to bring the update feed up"
    return 1
  }
  ALERT_WEBHOOK_URL=''
  if ! checkout "$tree" "$commit"; then
    log "$env: ${commit:0:12} cannot be checked out to bring its update feed up"
    return 1
  fi
  if ! decrypt_secrets "$env" "$tree"; then
    log "$env: the secrets of ${commit:0:12} cannot be decrypted to bring its update feed up"
    rm -rf "${SECRETS_DIR:?}/$env"
    return 1
  fi
  ALERT_WEBHOOK_URL=$(dotenv_value "$SECRETS_DIR/$env/secrets.env" ALERT_WEBHOOK_URL)
  rm -rf "${SECRETS_DIR:?}/$env"
  if ! valid_feed_manifest "$env"; then
    publish=configuration
    if [[ $(read_state "$state/feed-refused") != "$commit" ]]; then
      write_state "$state/feed-refused" "$commit" || true
      notify "cadenway $env: ${commit:0:12} has an invalid environments/$env/desktop/update.json; the backends are applied, the feed keeps the previous manifest"
    fi
  fi
  if ! rm -f "$state/feed"; then
    log "$env: the feed record cannot be removed; publishing nothing"
    return 1
  fi
  timeout --kill-after=10 "$FEED_TIMEOUT" "$SELF" --feed-attempt "$env" "$publish" || status=$?
  if ! timeout --kill-after=10 "$FEED_CLEANUP_TIMEOUT" "$SELF" --feed-cleanup "$env"; then
    log "$env: the update feed containers of an earlier attempt cannot all be removed yet"
    ((status != 0)) || status=1
  fi
  case $status in
    0) ;;
    2) feed_not_done "$env" "$commit" 'the desktop update feed cannot be published' ;;
    124 | 137) feed_not_done "$env" "$commit" "the desktop update feed is not up within ${FEED_TIMEOUT} s" ;;
    *) feed_not_done "$env" "$commit" 'the desktop update feed did not come up' ;;
  esac
  if ((status == 0)) && ! write_state "$state/feed" "$commit $settings"; then
    log "$env: the update feed of ${commit:0:12} is up but cannot be recorded"
    status=1
  fi
  if ((status != 0)); then
    log "$env: the desktop update feed of ${commit:0:12} is not done; trying again on the next tick"
    return 1
  fi
  rm -f "$state/feed-retrying"
  prune_feed_conf "$env"
}

# Applies one environment at a commit. Returns 0 when applied, 1 when the commit failed (recorded,
# not retried), TRANSIENT when it will be tried again on the next tick.
apply_environment() {
  local env=$1 commit=$2
  local worktree=$ROOT/envs/$env state=$STATE_DIR/$env
  local applied failed start=$SECONDS file service version missing code owner replicas result=0
  local -a deployables=() infrastructure=() changed=()
  local -A companion_targets=() owners_applied=()
  mkdir -p "$state"
  applied=$(read_state "$state/applied")
  failed=$(read_state "$state/failed")
  if [[ $commit == "$applied" || $commit == "$failed" ]]; then
    [[ $commit == "$applied" ]] || log "$env: ${commit:0:12} failed before; waiting for a new commit"
    return 0
  fi
  if ! docker network inspect "cadenway-edge-$env" >/dev/null 2>&1; then
    log "$env: the edge network cadenway-edge-$env does not exist yet; waiting for the edge"
    return "$TRANSIENT"
  fi

  ALERT_WEBHOOK_URL=''
  if ! checkout "$worktree" "$commit"; then
    log "$env: ${commit:0:12} cannot be checked out; trying again on the next tick"
    return "$TRANSIENT"
  fi
  if ! valid_process_settings "$env"; then
    result=1
    log "$env: invalid process settings in processes.env"
  elif ! decrypt_secrets "$env"; then
    result=1
    log "$env: the secrets of ${commit:0:12} cannot be decrypted by this host"
  else
    ALERT_WEBHOOK_URL=$(dotenv_value "$SECRETS_DIR/$env/secrets.env" ALERT_WEBHOOK_URL)
    missing=$(missing_variables "$env")
    if [[ -n $missing ]]; then
      result=1
      notify "cadenway $env: ${commit:0:12} misses $(tr '\n' ' ' <<<"$missing")"
    elif ! env_compose "$env" config -q; then
      result=1
    elif ! login_registry "$env"; then
      result=$TRANSIENT
      log "$env: the GHCR login failed"
    fi
  fi

  if ((result == 0)); then
    for service in "${!COMPANION_OWNERS[@]}"; do
      owner=${COMPANION_OWNERS[$service]}
      if [[ -e $worktree/environments/$env/services/$service.yaml ]] ||
        ! replicas=$(companion_replicas "$env" "$service"); then
        log "$env/$service: invalid companion declaration for $owner"
        result=1
        break
      fi
      version=$(dotenv_value "$worktree/environments/$env/versions.env" "$(version_variable "$owner")")
      companion_targets[$service]=${replicas:-0}
      [[ -n $version ]] || companion_targets[$service]=0
    done
  fi

  if ((result == 0)); then
    # A deployable without a version (never released) is not started.
    for file in "$worktree/environments/$env/services"/*.yaml; do
      service=$(basename "$file" .yaml)
      version=$(dotenv_value "$worktree/environments/$env/versions.env" "$(version_variable "$service")")
      [[ -n $version ]] && deployables+=("$service")
    done
    mapfile -t infrastructure < <(env_compose "$env" config --services |
      grep -vxF -f <(basename -s .yaml "$worktree/environments/$env/services"/*.yaml) |
      grep -vxF -f <(printf '%s\n' "${!COMPANION_OWNERS[@]}"))
    if ((${#infrastructure[@]} == 0)); then
      result=1
    elif ! env_compose "$env" pull --quiet "${infrastructure[@]}" ||
      ! env_compose "$env" up -d --wait --wait-timeout 120 "${infrastructure[@]}"; then
      result=$TRANSIENT
      log "$env: the infrastructure services did not come up"
    fi
  fi

  if ((result == 0)); then
    # Stop disabled companions first. A rollback may re-enable background processing in the owner.
    for service in "${!companion_targets[@]}"; do
      if [[ ${companion_targets[$service]} == 0 ]] && ! apply_companion "$env" "$service" 0; then
        log "$env/$service: unable to stop the companion before applying its owner"
        result=1
      fi
    done
  fi

  if ((result == 0)); then
    for service in "${deployables[@]}"; do
      code=0
      apply_service "$env" "$service" || code=$?
      if ((code == 0)); then
        owners_applied[$service]=1
        changed+=("$service")
      elif ((code == TRANSIENT)); then
        ((result == 1)) || result=$TRANSIENT
      else
        result=1
        notify "cadenway $env: $service failed at ${commit:0:12}; the previous container keeps serving"
      fi
    done
    for service in "${!companion_targets[@]}"; do
      owner=${COMPANION_OWNERS[$service]}
      replicas=${companion_targets[$service]}
      if ((replicas == 0)) || [[ ! -v owners_applied[$owner] ]]; then
        continue
      fi
      code=0
      apply_companion "$env" "$service" "$replicas" || code=$?
      if ((code == 0)); then
        changed+=("$service")
      elif ((code == TRANSIENT)); then
        ((result == 1)) || result=$TRANSIENT
      else
        result=1
        notify "cadenway $env: $service failed at ${commit:0:12}; the previous containers keep serving"
      fi
    done
  fi

  # The feed follows this record (finish_applied_feed): a record that cannot be written publishes
  # nothing, and the commit is tried again, its deployables already in place.
  if ((result == 0)) && ! write_state "$state/applied" "$commit"; then
    result=$TRANSIENT
    log "$env: ${commit:0:12} is in place but cannot be recorded as applied; publishing nothing"
  fi

  rm -rf "${SECRETS_DIR:?}/$env"
  unset DOCKER_CONFIG
  case $result in
    0)
      rm -f "$state/failed" "$state/retrying"
      rm -rf "$state/migration-retries"
      notify "cadenway $env: ${commit:0:12} applied in $((SECONDS - start)) s; checked ${changed[*]:-no deployable} ($(git -C "$worktree" log -1 --format=%s))"
      ;;
    "$TRANSIENT")
      # Tried again every tick; said once per commit.
      if [[ $(read_state "$state/retrying") != "$commit" ]]; then
        printf '%s\n' "$commit" >"$state/retrying"
        notify "cadenway $env: ${commit:0:12} not fully applied (registry, network, start-up or a temporary migration failure); retrying"
      fi
      ;;
    *)
      printf '%s\n' "$commit" >"$state/failed"
      rm -f "$state/retrying"
      # The next commit gives every migration a full budget again.
      rm -rf "$state/migration-retries"
      # The worktree goes back to what runs, so a manual `docker compose` sees the applied state.
      [[ -n $applied ]] && checkout "$worktree" "$applied"
      notify "cadenway $env: ${commit:0:12} FAILED after $((SECONDS - start)) s; not retried until a new commit"
      ;;
  esac
  return "$result"
}

# Whether the feed recorded as done still serves: the recorded container exists and is healthy, or
# the feed's checkout has no feed and none is recorded. A container removed or turned unhealthy
# since (by hand, by the daemon, after a reboot) makes the feed not done. The inspection is bounded
# like every docker call of the feed, and one that fails or hangs counts as not serving.
# Arguments: environment.
feed_serves() {
  local env=$1 serving
  serving=$(read_state "$STATE_DIR/$env/feed-container")
  if [[ -z $serving ]]; then
    [[ ! -f $(feed_tree "$env")/compose/updates.yaml ]]
    return
  fi
  [[ $(timeout --kill-after=5 30 docker inspect \
    --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' \
    "$serving" 2>/dev/null) == healthy ]]
}

# Brings the feed to the commit recorded as applied when it does not serve it yet (reconcile_feed):
# when the record names another commit or other host settings, or when its container no longer
# serves (feed_serves). Runs once the backends of every environment are done, so a feed that is
# slow or stuck (a stalled image pull) never delays the backends of another environment of the
# host, and a newer commit that fails or is retried never leaves the feed of the applied one behind.
# Its outcome never changes the run's exit status. Arguments: environment.
finish_applied_feed() {
  local env=$1 state=$STATE_DIR/$1 applied settings
  applied=$(read_state "$state/applied")
  [[ -n $applied ]] || return 0
  settings=$(feed_settings "$env") || settings=unreadable
  if [[ $(read_state "$state/feed") == "$applied $settings" ]]; then
    feed_serves "$env" && return 0
    log "$env: the update feed of ${applied:0:12} no longer serves; bringing it up again"
  fi
  reconcile_feed "$env" "$applied" || true
}

main() {
  local commit env status=0
  # Decimal without a leading zero: Bash arithmetic reads 010 as 8 and refuses 08.
  if [[ ! $MIGRATION_ATTEMPTS =~ ^[1-9][0-9]{0,2}$ || ! $MIGRATION_RETRY_DELAY =~ ^(0|[1-9][0-9]{0,5})$ ]]; then
    log 'CADENWAY_MIGRATION_ATTEMPTS must be 1 to 999 and CADENWAY_MIGRATION_RETRY_DELAY 0 to 999999 s, in decimal without a leading zero'
    exit 1
  fi
  # GNU timeout reads 0 as no limit at all.
  if [[ ! $FEED_TIMEOUT =~ ^[1-9][0-9]{0,4}$ || ! $FEED_CLEANUP_TIMEOUT =~ ^[1-9][0-9]{0,4}$ ]]; then
    log 'CADENWAY_FEED_TIMEOUT and CADENWAY_FEED_CLEANUP_TIMEOUT must be 1 to 99999 s, in decimal without a leading zero'
    exit 1
  fi
  exec 9>"$LOCK_FILE"
  flock -n 9 || {
    log 'another run is in progress'
    exit 0
  }
  # Only the run holding the lock cleans up: decrypted secrets never outlive it.
  trap 'rm -rf "${SECRETS_DIR:?}"/*' EXIT
  mkdir -p "$ROOT/envs" "$ROOT/feeds" "$STATE_DIR"
  if ! fetch; then
    log "cannot fetch $BRANCH from $CADENWAY_REPO_URL: check the deploy key and the network"
    exit 1
  fi
  commit=$(git -C "$MIRROR" rev-parse "refs/heads/$BRANCH")
  apply_edge "$commit" || {
    log "edge: ${commit:0:12} failed; environments without their edge network wait"
    status=1
  }
  for env in $ENVIRONMENTS; do
    apply_environment "$env" "$commit" || status=1
  done
  for env in $ENVIRONMENTS; do
    finish_applied_feed "$env"
  done
  return "$status"
}

case ${1:-} in
  # The bounded steps of reconcile_feed, run by the run that holds the lock.
  --feed-attempt) feed_attempt "$2" "$3" ;;
  --feed-cleanup) feed_cleanup "$2" ;;
  *) main "$@" ;;
esac
