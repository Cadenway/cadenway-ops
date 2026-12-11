#!/usr/bin/env bash
# End-to-end test of cadenway-agent against a real Docker daemon, with a throwaway ops repository.
# Covers: first run, no-op run, rolling update, failed health check that keeps the old container,
# failed commit not retried, fix with a secret rotation, `$` kept in a secret, a config content
# change, a missing secret, an unpullable image (retried, the others still deployed), an unhealthy
# first container (removed), a concurrent run that leaves the running one alone, and the migrator
# URL of a database given to the migration container only, never on a command line, with a commit
# that misses it refused. Companion cases cover activation and scaling, failure isolation,
# rollback to a definition with only the owner, and validation of process settings. A migration
# that exits with 75 is retried with backoff, then applied; one that keeps exiting with 75 fails
# once its attempts run out; one that exits with 1 fails at once. A retry that cannot be saved fails,
# a corrupt retry record counts as exhausted, and retry settings with a leading zero are refused.
# The desktop update manifest is published only once its commit is recorded as applied, kept
# through a failed or retried commit, refused and said once when it is not one valid manifest (the
# backends, a rollback included, still applied), withdrawn with the file, published again by the
# next tick when a run stopped before, never published when the applied record cannot be written,
# and brought back by going back to an older commit. The feed is a Compose project of its own, out
# of the backends' model: a definition that does not load holds back no backend. It reads its own
# checkout, never the backends' worktree; one that does not start is said once and finished from
# the applied commit even while a newer commit is retried, after the backends of every environment
# of the host; a first container cut off by the budget goes; a stopped leftover candidate is never
# promoted; a new definition that does not turn healthy leaves the serving container in place; new
# host settings bring it up again; a docker call that hangs ends at the bounds of the attempt and
# its cleanup and releases the lock; a definition without the feed removes it.
#
#   docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v "$PWD/agent:/agent:ro" \
#     docker:28.5.2-cli sh -c "apk add --no-cache bash >/dev/null && bash /agent/tests/e2e.sh"
#
# It creates and removes the Compose projects cadenway-test and cadenway-edge: never run it on a
# Cadenway host.
#
# The assertions are strings evaluated by `check`, so they expand late on purpose.
# shellcheck disable=SC2016,SC2034,SC2329
set -euo pipefail
apk add --quiet --no-cache bash git jq curl age util-linux coreutils >/dev/null
curl -fsSL -o /usr/local/bin/sops https://github.com/getsops/sops/releases/download/v3.13.3/sops-v3.13.3.linux.amd64
echo "e5bec3346a873ae91d871550f3e698c1aad962aff462a080e40f25fde17fef6b  /usr/local/bin/sops" | sha256sum -c - >/dev/null
chmod +x /usr/local/bin/sops
mkdir -p /run/lock /etc/cadenway/env /src
cp /agent/cadenway-agent.sh /usr/local/bin/cadenway-agent && chmod +x /usr/local/bin/cadenway-agent

age-keygen -o /etc/cadenway/age.key 2>/dev/null
RECIPIENT=$(age-keygen -y /etc/cadenway/age.key)

# A minimal ops repository with the same layout: edge, infra, deployables, one environment.
R=/src/ops
S=$R/environments/test/services
mkdir -p $R/compose $S
cat >$R/compose/edge.yaml <<'EOF'
name: cadenway-edge
services:
  edge:
    image: busybox:1.37.0
    command: ['sleep', 'infinity']
    healthcheck: { test: ['CMD', 'true'], interval: 2s, retries: 3 }
    networks: [edge-test]
networks:
  edge-test:
    name: cadenway-edge-test
EOF
cat >$R/compose/infra.yaml <<'EOF'
services:
  db:
    image: busybox:1.37.0
    command: ['sleep', 'infinity']
    healthcheck: { test: ['CMD', 'true'], interval: 2s, retries: 3 }
    networks: [internal]
networks:
  internal: {}
EOF
cat >$R/compose/compose.yaml <<'EOF'
name: cadenway
include:
  - infra.yaml
  - ${CADENWAY_SERVICES:-../environments/test/services}/web-service.yaml
  - ${CADENWAY_SERVICES:-../environments/test/services}/other-service.yaml
EOF
# web-service: health command, served config content.
write_web() {
  cat >$S/web-service.yaml <<EOF
services:
  web-service:
    image: busybox:\${WEB_SERVICE_VERSION}
    command: ['sh', '-c', 'httpd -f -p 8080 -h /srv']
    environment:
      SECRET_VALUE: \${SECRET_VALUE}
    configs:
      - source: web-config
        target: /srv/config.txt
    healthcheck: { test: ['CMD', '$1'], interval: 2s, retries: 2, start_period: 1s }
    networks: [edge, internal]
configs:
  web-config:
    content: '$2'
networks:
  edge:
    name: cadenway-edge-\${ENVIRONMENT}
    external: true
  internal: {}
EOF
}
write_other() {
  cat >$S/other-service.yaml <<EOF
services:
  other-service:
    image: busybox:\${OTHER_SERVICE_VERSION}
    command: ['sleep', 'infinity']
    healthcheck: { test: ['CMD', '$1'], interval: 2s, retries: 2, start_period: 1s }
    networks: [internal]
networks:
  internal: {}
EOF
}
write_web true first
write_other true
versions() { printf 'WEB_SERVICE_VERSION=%s\nOTHER_SERVICE_VERSION=%s\n' "$1" "$2" >$R/environments/test/versions.env; }
secrets() {
  printf '%s\n' "$@" 'ALERT_WEBHOOK_URL=' >/tmp/plain.env
  sops --encrypt --age "$RECIPIENT" --input-type dotenv --output-type dotenv /tmp/plain.env \
    >$R/environments/test/secrets.sops.env
  rm /tmp/plain.env
}
versions 1.36.1 ''
secrets 'SECRET_VALUE=first'
git -C $R init -q -b main && git -C $R add -A && git -C $R -c user.name=t -c user.email=t@t commit -qm init

cat >/etc/cadenway/agent.env <<EOF
CADENWAY_REPO_URL=$R
CADENWAY_ENVIRONMENTS=test
CADENWAY_HEALTH_TIMEOUT=20
EOF
echo 'ACME_EMAIL=unused@example.com' >/etc/cadenway/edge.env
echo 'ENVIRONMENT=test' >/etc/cadenway/env/test.env

commit() { git -C $R add -A && git -C $R -c user.name=t -c user.email=t@t commit -qm "$1"; }
containers() { docker ps --filter label=com.docker.compose.project=cadenway-test --filter "label=com.docker.compose.service=$1" --format '{{.ID}} {{.Image}}'; }
web() { containers web-service; }
head_is() { [[ $(cat "/var/lib/cadenway-agent/test/$1" 2>/dev/null) == $(git -C "$R" rev-parse HEAD) ]]; }
run_agent() {
  set +e
  OUT=$(cadenway-agent 2>&1)
  RESULT=$?
  set -e
}
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; echo "$OUT" | tail -5; FAILED=1; fi; }
FAILED=0
OUT=''

echo '=== 1. first run'
run_agent
check 'run succeeds' '[[ $RESULT == 0 ]]'
check 'web starts at 1.36.1' '[[ $(web | wc -l) == 1 && $(web) == *busybox:1.36.1* ]]'
check 'unreleased other-service not started' '[[ -z $(containers other-service) ]]'
check 'commit recorded' 'head_is applied'
check 'no decrypted secret left' '[[ -z $(ls -A /run/cadenway 2>/dev/null) ]]'
FIRST=$(web | cut -d" " -f1)

echo '=== 2. same commit again: no-op'
run_agent
check 'container untouched' '[[ $(web | cut -d" " -f1) == "$FIRST" ]]'

echo '=== 3. new version: rolling update'
versions 1.37.0 ''
commit 'deploy 1.37.0'
run_agent
check 'one container at 1.37.0' '[[ $(web | wc -l) == 1 && $(web) == *busybox:1.37.0* ]]'
check 'old container replaced' '[[ $(web | cut -d" " -f1) != "$FIRST" ]]'
SECOND=$(web | cut -d" " -f1)

echo '=== 4. broken definition: the old container keeps serving'
write_web false first
commit 'break the healthcheck'
run_agent
check 'run reports a failure' '[[ $RESULT != 0 ]]'
check 'old container still the only one' '[[ $(web | wc -l) == 1 && $(web | cut -d" " -f1) == "$SECOND" ]]'
check 'commit recorded as failed' 'head_is failed'
check 'worktree back on the applied commit' '[[ $(git -C /opt/cadenway/envs/test rev-parse HEAD) == $(cat /var/lib/cadenway-agent/test/applied) ]]'

echo '=== 5. failed commit is not retried'
run_agent
check 'skipped' '[[ $OUT == *"failed before"* ]]'

echo '=== 6. fix, and a rotated secret with a dollar sign'
write_web true first
secrets 'SECRET_VALUE=pa$word$HOME'
commit 'fix and rotate'
run_agent
check 'secret kept literally' '[[ $(docker exec "$(web | cut -d" " -f1)" printenv SECRET_VALUE) == "pa\$word\$HOME" ]]'
check 'secret not leaked to the logs' '[[ $OUT != *word* ]]'
check 'failed marker cleared' '[[ ! -e /var/lib/cadenway-agent/test/failed ]]'

echo '=== 7. config content change: rolled out'
BEFORE=$(web | cut -d" " -f1)
write_web true second
commit 'change the config content'
run_agent
check 'new container' '[[ $(web | wc -l) == 1 && $(web | cut -d" " -f1) != "$BEFORE" ]]'
check 'new content served' '[[ $(docker exec "$(web | cut -d" " -f1)" cat /srv/config.txt) == second ]]'

echo '=== 8. missing secret: refused before anything changes'
BEFORE=$(web | cut -d" " -f1)
secrets 'OTHER=1'
commit 'drop SECRET_VALUE'
run_agent
check 'commit failed' 'head_is failed'
check 'names the variable' '[[ $OUT == *"misses SECRET_VALUE"* ]]'
check 'web untouched' '[[ $(web | cut -d" " -f1) == "$BEFORE" ]]'
secrets 'SECRET_VALUE=pa$word$HOME'
commit 'restore SECRET_VALUE'
run_agent
check 'restored' 'head_is applied'

echo '=== 9. unpullable image: retried, the others still deployed'
versions 1.37.0 0.0.0-does-not-exist
commit 'release other-service with a missing image'
run_agent
check 'not applied' '! head_is applied'
check 'not recorded as failed' '! head_is failed'
check 'retrying noted once' 'head_is retrying && [[ $OUT == *"not fully applied"* ]]'
run_agent
check 'said once' '[[ $OUT != *"not fully applied"* ]]'
check 'web still serving' '[[ $(web | wc -l) == 1 ]]'

echo '=== 10. unhealthy first container: removed, not left looking applied'
write_other false
versions 1.37.0 1.37.0
commit 'release a broken other-service'
run_agent
check 'commit failed' 'head_is failed'
check 'no container left' '[[ -z $(containers other-service) ]]'
write_other true
commit 'fix other-service'
run_agent
check 'deployed once fixed' 'head_is applied && [[ $(containers other-service | wc -l) == 1 ]]'

echo '=== 11. a run while another holds the lock'
mkdir -p /run/cadenway/sentinel && touch /run/cadenway/sentinel/secrets.env
flock /run/lock/cadenway-agent.lock sleep 3 &
sleep 1
run_agent
wait
check 'second run steps aside' '[[ $RESULT == 0 && $OUT == *"another run is in progress"* ]]'
check 'the running one keeps its secrets' '[[ -e /run/cadenway/sentinel/secrets.env ]]'
rm -rf /run/cadenway/sentinel

# data-service connects to a database. Its image stands in for a service image: dist/migrate.js,
# and a `node` that prints the hash of the migrator URL it receives. Written with the
# MIGRATION_DATABASE_URL entry the definitions carry until each service drops it (`carried`), or
# without it.
write_data() {
  cat >$S/data-service.yaml <<'EOF'
services:
  data-service:
    image: busybox:${DATA_SERVICE_VERSION}
    command: ['sleep', 'infinity']
    environment:
      DATABASE_URL: ${DATA_SERVICE_DATABASE_URL}
      MIGRATION_DATABASE_URL: ${DATA_SERVICE_MIGRATION_DATABASE_URL}
    configs:
      - source: migrate
        target: /dist/migrate.js
      - source: node
        target: /usr/local/bin/node
        mode: 0555
    healthcheck: { test: ['CMD', 'true'], interval: 2s, retries: 2, start_period: 1s }
    networks: [internal]
configs:
  migrate:
    content: 'run by the stand-in node'
  node:
    content: |
      #!/bin/sh
      printf 'migrated with %s\n' "$$(printf %s "$$MIGRATION_DATABASE_URL" | sha256sum | cut -c1-64)"
networks:
  internal: {}
EOF
  [[ $1 == carried ]] || sed -i '/^      MIGRATION_DATABASE_URL:/d' $S/data-service.yaml
}
readonly MIGRATOR_URL='postgres://data_migrator:mi$grat0r@db:5432/data'
MIGRATED="migrated with $(printf %s "$MIGRATOR_URL" | sha256sum | cut -c1-64)"
data_secrets() {
  secrets 'SECRET_VALUE=pa$word$HOME' 'DATA_SERVICE_DATABASE_URL=postgres://data_app:app@db:5432/data' "$@"
}
data() { containers data-service; }
data_id() { data | cut -d" " -f1; }

echo '=== 12. migrations while the definition still carries the migrator URL'
echo '  - ${CADENWAY_SERVICES:-../environments/test/services}/data-service.yaml' >>$R/compose/compose.yaml
write_data carried
echo 'DATA_SERVICE_VERSION=1.37.0' >>$R/environments/test/versions.env
data_secrets "DATA_SERVICE_MIGRATION_DATABASE_URL=$MIGRATOR_URL"
commit 'release data-service'
run_agent
check 'applied' 'head_is applied && [[ $(data | wc -l) == 1 ]]'
check 'the migration container gets the migrator URL' '[[ $OUT == *"$MIGRATED"* ]]'
check 'the service gets it from its definition, as before' \
  '[[ $(docker exec "$(data_id)" printenv MIGRATION_DATABASE_URL) == "$MIGRATOR_URL" ]]'

echo '=== 13. migrations once the definition no longer carries it'
# Records every docker command line of the agent, to show that no secret reaches an argument list:
# /usr/local/sbin comes first in the PATH of the image.
REAL_DOCKER=$(command -v docker)
mkdir -p /usr/local/sbin
cat >/usr/local/sbin/docker <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>/tmp/docker-arguments
exec $REAL_DOCKER "\$@"
EOF
chmod +x /usr/local/sbin/docker
BEFORE=$(data_id)
write_data dropped
# web-service rolls out in the same run: it has no database, so its migration gets nothing.
write_web true third
commit 'drop MIGRATION_DATABASE_URL from the definition'
run_agent
rm -f /usr/local/sbin/docker
check 'applied, with a new container' 'head_is applied && [[ $(data | wc -l) == 1 && $(data_id) != "$BEFORE" ]]'
check 'the migration container still gets the migrator URL' '[[ $OUT == *"$MIGRATED"* ]]'
check 'the service container does not' \
  '! docker exec "$(data_id)" printenv MIGRATION_DATABASE_URL >/dev/null'
check 'and keeps its own database URL' \
  '[[ $(docker exec "$(data_id)" printenv DATABASE_URL) == postgres://data_app:* ]]'
check 'passed by name to docker compose run' \
  'grep -qF -- "run --rm --no-deps -T -e MIGRATION_DATABASE_URL data-service" /tmp/docker-arguments'
check 'a deployable without a database is migrated without it' \
  'grep -qF -- "run --rm --no-deps -T web-service sh" /tmp/docker-arguments'
check 'never in a docker argument list' '! grep -qF grat0r /tmp/docker-arguments'
check 'nor in the logs' '[[ $OUT != *grat0r* ]]'

echo '=== 14. a missing migrator URL: refused before anything changes'
BEFORE=$(data_id)
data_secrets
commit 'drop DATA_SERVICE_MIGRATION_DATABASE_URL'
run_agent
check 'commit failed' 'head_is failed'
check 'names the variable' '[[ $OUT == *"misses DATA_SERVICE_MIGRATION_DATABASE_URL"* ]]'
check 'data-service untouched' '[[ $(data_id) == "$BEFORE" ]]'
data_secrets "DATA_SERVICE_MIGRATION_DATABASE_URL=$MIGRATOR_URL"
commit 'restore DATA_SERVICE_MIGRATION_DATABASE_URL'
run_agent
check 'restored' 'head_is applied && [[ $(data_id) == "$BEFORE" ]]'

# Both Task processes intentionally share the owner's version and application database. The
# fixture's executable records every migration, even if mistakenly run with the companion.
write_task() {
  local replicas=$1 owner_health=$2 relay_health=$3 relay_image=${4:-'busybox:${TASK_SERVICE_VERSION}'}
  cat >"$S/task-service.yaml" <<EOF
services:
  task-service:
    image: busybox:\${TASK_SERVICE_VERSION}
    command: ['sh', '-c', 'trap "exit 0" TERM; while :; do sleep 1 & wait; done']
    environment:
      DATABASE_URL: \${TASK_SERVICE_DATABASE_URL}
      TASK_SERVICE_OUTBOX_MODE: \${TASK_SERVICE_OUTBOX_MODE:-legacy}
    configs:
      - { source: task-migrate, target: /dist/migrate.js }
      - { source: task-node, target: /usr/local/bin/node, mode: 0555 }
    networks: [internal]
    healthcheck: { test: ['CMD', '$owner_health'], interval: 2s, retries: 2 }
EOF
  if [[ $replicas != absent ]]; then
    cat >>"$S/task-service.yaml" <<EOF
  task-service-relay:
    image: $relay_image
    command: ['sh', '-c', 'trap "exit 0" TERM; while :; do sleep 1 & wait; done']
    environment:
      DATABASE_URL: \${TASK_SERVICE_DATABASE_URL}
    configs:
      - { source: task-migrate, target: /dist/migrate.js }
      - { source: task-node, target: /usr/local/bin/node, mode: 0555 }
    deploy:
      replicas: $replicas
    networks: [internal]
    healthcheck: { test: ['CMD', '$relay_health'], interval: 2s, retries: 2 }
EOF
  fi
  cat >>"$S/task-service.yaml" <<'EOF'
configs:
  task-migrate:
    content: 'run by the stand-in node'
  task-node:
    content: |
      #!/bin/sh
      printf 'task fixture migration ran\n'
networks:
  internal: {}
EOF
}
task_id() { containers task-service | cut -d' ' -f1; }
relay_ids() { containers task-service-relay | cut -d' ' -f1 | sort; }
task_settings() {
  printf 'TASK_SERVICE_OUTBOX_MODE=%s\nTASK_SERVICE_RELAY_REPLICAS=%s\n' "$1" "$2" \
    >"$R/environments/test/processes.env"
}
readonly TASK_REPLICAS='${TASK_SERVICE_RELAY_REPLICAS:-0}'

echo '=== 15. stage the owner with its companion disabled'
echo '  - ${CADENWAY_SERVICES:-../environments/test/services}/task-service.yaml' >>"$R/compose/compose.yaml"
echo 'TASK_SERVICE_VERSION=1.37.0' >>"$R/environments/test/versions.env"
data_secrets "DATA_SERVICE_MIGRATION_DATABASE_URL=$MIGRATOR_URL" \
  'TASK_SERVICE_DATABASE_URL=postgres://fixture@db/task' \
  'TASK_SERVICE_MIGRATION_DATABASE_URL=postgres://fixture-owner@db/task'
write_task "$TASK_REPLICAS" true true
task_settings dedicated 0
commit 'stage task without companion'
run_agent
check 'task is healthy and relay is absent' 'head_is applied && [[ -n $(task_id) && -z $(relay_ids) ]]'
check 'only the task owner migrated' '[[ $(grep -cF "task fixture migration ran" <<<"$OUT") == 1 ]]'
check 'task reads the owner role from Git' '[[ $(docker exec "$(task_id)" printenv TASK_SERVICE_OUTBOX_MODE) == dedicated ]]'
TASK=$(task_id)

echo '=== 16. activate the companion, then scale it up to two instances'
task_settings dedicated 1
commit 'activate task relay'
run_agent
check 'relay starts without rolling its owner' 'head_is applied && [[ $(task_id) == "$TASK" && $(relay_ids | wc -l) == 1 ]]'
check 'a companion never runs a migration' '[[ $OUT != *"task fixture migration ran"* ]]'
RELAY=$(relay_ids)
task_settings dedicated 2
commit 'scale task relay to two'
run_agent
check 'scale-up keeps the healthy replica' 'head_is applied && [[ $(relay_ids | wc -l) == 2 ]] && relay_ids | grep -Fxq "$RELAY"'
check 'scale-up keeps the owner and runs no migration' '[[ $(task_id) == "$TASK" && $OUT != *"task fixture migration ran"* ]]'
RELAYS=$(relay_ids)

echo '=== 17. a failed owner keeps its companions untouched'
write_task "$TASK_REPLICAS" false true
task_settings dedicated 1
commit 'deploy an unhealthy task owner'
run_agent
check 'failed owner and healthy companions keep serving' 'head_is failed && [[ $(task_id) == "$TASK" && $(relay_ids) == "$RELAYS" ]]'

echo '=== 18. a failed companion rollout keeps both earlier replicas'
write_task "$TASK_REPLICAS" true false
task_settings dedicated 2
commit 'deploy unhealthy task relays'
run_agent
check 'failed candidates removed, the earlier replicas kept' 'head_is failed && [[ $(relay_ids) == "$RELAYS" ]]'
check 'replacement never restarted the owner' '[[ $(task_id) == "$TASK" ]]'

echo '=== 19. scale down, and roll back to the owner-only definition'
write_task "$TASK_REPLICAS" true true
task_settings dedicated 1
commit 'scale down task relay'
run_agent
check 'scale-down keeps the oldest healthy replica without migrating' 'head_is applied && [[ $(relay_ids) == "$RELAY" && $OUT != *"task fixture migration ran"* ]]'
write_task absent true true
task_settings legacy 0
sed -i 's/^TASK_SERVICE_VERSION=.*/TASK_SERVICE_VERSION=1.36.1/' "$R/environments/test/versions.env"
commit 'roll back the task deployment'
run_agent
check 'roll back the owner and remove the absent companion' 'head_is applied && [[ -z $(relay_ids) && $(containers task-service) == *busybox:1.36.1* ]]'

echo '=== 20. refuse a companion with a different image'
TASK=$(task_id)
write_task "$TASK_REPLICAS" true true busybox:1.37.0
task_settings dedicated 1
commit 'misconfigure the task relay image'
run_agent
check 'invalid companion rejected without touching owner' 'head_is failed && [[ $(task_id) == "$TASK" && -z $(relay_ids) && $OUT == *"invalid companion declaration"* ]]'

echo '=== 21. refuse overlap with inline processing'
write_task "$TASK_REPLICAS" true true
task_settings legacy 1
commit 'attempt to run the legacy and dedicated relays together'
run_agent
check 'overlapping owner mode rejected' 'head_is failed && [[ $(task_id) == "$TASK" && -z $(relay_ids) && $OUT == *"invalid companion declaration"* ]]'

echo '=== 22. reject unknown settings before configuring the deployment'
task_settings dedicated 1
echo 'UNRECOGNIZED_SETTING=1' >>"$R/environments/test/processes.env"
commit 'add an unsupported process setting'
run_agent
check 'unsupported setting refused before any replacement' 'head_is failed && [[ $(task_id) == "$TASK" && -z $(relay_ids) && $OUT == *"invalid process settings"* ]]'

# gated-service has no database. Its stand-in migration exits with the status written in a volume
# the test controls, so the desired state, and the fingerprint, stay the same between attempts.
readonly GATE=cadenway-test-migration-gate
docker volume create "$GATE" >/dev/null
gate() { docker run --rm -v "$GATE:/gate" busybox:1.37.0 sh -c "echo $1 >/gate/exit"; }
write_gated() {
  cat >"$S/gated-service.yaml" <<EOF
services:
  gated-service:
    image: busybox:\${GATED_SERVICE_VERSION}
    command: ['sleep', 'infinity']
    configs:
      - { source: gated-migrate, target: /dist/migrate.js }
      - { source: gated-node, target: /usr/local/bin/node, mode: 0555 }
    volumes:
      - gate:/gate:ro
    healthcheck: { test: ['CMD', 'true'], interval: 2s, retries: 2, start_period: 1s }
    networks: [internal]
configs:
  gated-migrate:
    content: '$1'
  gated-node:
    content: |
      #!/bin/sh
      code=\$\$(cat /gate/exit)
      printf 'gated migration exits %s\n' "\$\$code"
      exit "\$\$code"
volumes:
  gate:
    name: $GATE
    external: true
networks:
  internal: {}
EOF
}
gated() { containers gated-service; }
retry_record() { cat /var/lib/cadenway-agent/test/migration-retries/gated-service 2>/dev/null; }
agent_settings() {
  sed -i '/^CADENWAY_MIGRATION_/d' /etc/cadenway/agent.env
  printf 'CADENWAY_MIGRATION_ATTEMPTS=%s\nCADENWAY_MIGRATION_RETRY_DELAY=%s\n' "$1" "$2" >>/etc/cadenway/agent.env
}

echo '=== 23. a migration that exits with 75: retried with backoff, then applied'
write_task absent true true
task_settings legacy 0
echo '  - ${CADENWAY_SERVICES:-../environments/test/services}/gated-service.yaml' >>"$R/compose/compose.yaml"
echo 'GATED_SERVICE_VERSION=1.37.0' >>"$R/environments/test/versions.env"
write_gated first
gate 75
agent_settings 3 15
commit 'release gated-service while its migration cannot take its locks'
run_agent
check 'not applied, not failed' '! head_is applied && ! head_is failed && head_is retrying'
check 'the first attempt is logged with its delay' '[[ $OUT == *"gated migration exits 75"* && $OUT == *"attempt 1 of 3; retrying the same image in 15 s"* ]]'
check 'no gated container started' '[[ -z $(gated) ]]'
check 'the other services are untouched' '[[ $(task_id) == "$TASK" && $(web | wc -l) == 1 ]]'
run_agent
check 'the next tick waits for the delay' '[[ $OUT == *"gated-service: migration attempt 2 of 3 in "* && $OUT != *"gated migration exits"* ]]'
check 'still retrying, not failed' 'head_is retrying && ! head_is failed'
gate 0
sleep 15
run_agent
check 'applied once the migration succeeds' 'head_is applied && [[ $(gated | wc -l) == 1 && $OUT == *"gated migration exits 0"* ]]'
check 'the retry record is gone' '[[ -z $(retry_record) ]]'
GATED=$(gated | cut -d' ' -f1)

echo '=== 24. a migration that keeps exiting with 75: failed once its attempts run out'
write_gated second
gate 75
agent_settings 3 1
commit 'change gated-service while its migration still cannot take its locks'
run_agent
check 'first attempt retried' 'head_is retrying && [[ $OUT == *"attempt 1 of 3; retrying the same image in 1 s"* ]]'
sleep 2
run_agent
check 'second attempt waits twice as long' 'head_is retrying && [[ $OUT == *"attempt 2 of 3; retrying the same image in 2 s"* ]]'
sleep 3
run_agent
check 'the last attempt fails the commit' 'head_is failed && [[ $OUT == *"failed temporarily (exit 75) 3 times; no attempt left"* ]]'
check 'the previous container keeps serving' '[[ $(gated | wc -l) == 1 && $(gated | cut -d" " -f1) == "$GATED" ]]'
check 'the retry record is cleared for the next commit' '[[ -z $(retry_record) ]]'

echo '=== 25. a migration that exits with 1: failed at once'
write_gated third
gate 1
commit 'change gated-service with a broken migration'
run_agent
check 'failed on the first attempt' 'head_is failed && [[ $OUT == *"gated-service: the migrations failed (exit 1)"* ]]'
check 'not retried' '[[ $OUT != *"retrying the same image"* && -z $(retry_record) ]]'
check 'the previous container still serves' '[[ $(gated | cut -d" " -f1) == "$GATED" ]]'

RETRIES=/var/lib/cadenway-agent/test/migration-retries
echo '=== 26. a retry that cannot be saved: failed, never retried without a bound'
write_gated fourth
gate 75
# A file where the directory of the records goes: root ignores permissions, but not this.
rm -rf "$RETRIES" && touch "$RETRIES"
commit 'change gated-service while the retry state cannot be written'
run_agent
check 'failed at once' 'head_is failed && [[ $OUT == *"the retry state cannot be saved"* ]]'
check 'not retried' '[[ $OUT != *"retrying the same image"* ]]'
check 'the previous container serves on' '[[ $(gated | cut -d" " -f1) == "$GATED" ]]'
check 'no temporary record left' '[[ ! -d $RETRIES || -z $(ls -A "$RETRIES") ]]'

echo '=== 27. a corrupt retry record counts as exhausted, never as a fresh budget'
write_gated fifth
mkdir -p "$RETRIES" && echo 'garbage' >"$RETRIES/gated-service"
commit 'change gated-service with a corrupt retry record'
run_agent
check 'one last attempt, then failed' 'head_is failed && [[ $OUT == *"counted as exhausted"* && $OUT == *"gated migration exits 75"* && $OUT == *"no attempt left"* ]]'
check 'not retried' '[[ $OUT != *"retrying the same image"* ]]'
write_gated sixth
gate 0
# Leading zeros would be octal to Bash arithmetic; 08 would abort the run.
mkdir -p "$RETRIES" && echo '08 09 abc def' >"$RETRIES/gated-service"
commit 'change gated-service with a retry record in octal-looking numbers'
run_agent
check 'the last attempt can still succeed' 'head_is applied && [[ $OUT == *"counted as exhausted"* && $OUT == *"gated migration exits 0"* ]]'
check 'the corrupt record is gone' '[[ -z $(retry_record) ]]'

echo '=== 28. settings with a leading zero: refused, never read as octal'
agent_settings 3 08
run_agent
check 'a delay of 08 refused' '[[ $RESULT != 0 && $OUT == *"without a leading zero"* ]]'
agent_settings 03 1
run_agent
check 'attempts of 03 refused' '[[ $RESULT != 0 && $OUT == *"without a leading zero"* ]]'
agent_settings 3 1
run_agent
check 'decimal settings accepted' '[[ $RESULT == 0 ]] && head_is applied'

echo '=== 29. the desktop update feed: published once applied, never blocking a backend'
FEED=/opt/cadenway/published/test/desktop/update.json
STATE=/var/lib/cadenway-agent/test
# The real feed mounts the published directory; this one cannot (the agent runs in a container
# beside the daemon), so the published file is checked where the agent writes it. It turns healthy
# once the file its definition names exists in a volume: a failure that clears without a new
# commit, and a definition whose new container never turns healthy. A second argument holds the
# container in `starting` that long. Its labels carry the DOMAIN of the host settings and the router
# name the agent derives from it.
readonly FEED_GATE=cadenway-test-feed-gate
docker volume create "$FEED_GATE" >/dev/null
feed_gate() { docker run --rm -v "$FEED_GATE:/gate" busybox:1.37.0 touch "/gate/$1"; }
write_feed() {
  cat >$R/compose/updates.yaml <<EOF2
services:
  desktop-updates:
    image: busybox:1.37.0
    command: ['sleep', 'infinity']
    environment:
      FEED_READY: $1
    labels:
      test.domain: \${DOMAIN:-none}
      test.route: \${CADENWAY_DESKTOP_FEED_ROUTE:-none}
    healthcheck: { test: ['CMD', 'test', '-e', '/gate/$1'], interval: 2s, retries: 2, start_period: ${2:-1s} }
    volumes:
      - feed-gate:/gate
    networks: [internal]
volumes:
  feed-gate:
    name: $FEED_GATE
    external: true
networks:
  internal: {}
EOF2
}
manifest() {
  mkdir -p $R/environments/test/desktop
  printf '%s\n' "$1" >$R/environments/test/desktop/update.json
}
release() {
  manifest "{\"version\":\"$1\",\"platforms\":{\"linux-x86_64\":{\"url\":\"https://example.com/cadenway_$1.AppImage\",\"signature\":\"c2lnbmF0dXJl\"}}}"
}
here() { git -C "$R" rev-parse HEAD; }
# The `feed` record names the commit, then the digest of the host settings it was brought up with.
feed_is() { [[ $(cut -d' ' -f1 "$STATE"/feed 2>/dev/null) == "$1" ]]; }
served() { [[ $(jq -r .version "$FEED" 2>/dev/null) == "$1" ]]; }
# Feed containers (the project cadenway-test-desktop) running, in any state, and the FEED_READY and
# domain label of the one that runs.
feeds() { docker ps --filter label=com.docker.compose.project=cadenway-test-desktop --format '{{.ID}}'; }
all_feeds() { docker ps -a --filter label=com.docker.compose.project=cadenway-test-desktop --format '{{.ID}}'; }
feed_ready() { docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$(feeds)" | sed -n 's/^FEED_READY=//p'; }
feed_domain() { docker inspect --format '{{index .Config.Labels "test.domain"}}' "$(feeds)"; }
feed_route() { docker inspect --format '{{index .Config.Labels "test.route"}}' "$(feeds)"; }
# The commit at HEAD is applied, its manifest refused (not served) and the feed done otherwise.
refused() { head_is applied && [[ $(cat "$STATE"/feed-refused 2>/dev/null) == $(here) ]] && feed_is "$(here)" && served "$1"; }
# The published nginx configuration of the commit at HEAD, named by the SHA-256 of its content.
conf_of() { printf '/opt/cadenway/published/test/nginx/%s.conf\n' "$(sha256sum $R/compose/updates/nginx.conf | cut -d' ' -f1)"; }
lock_free() { flock -n /run/lock/cadenway-agent.lock true; }
write_feed ok
mkdir -p $R/compose/updates
echo 'server { listen 8080; }' >$R/compose/updates/nginx.conf
check 'the feed is not in the backends model' '! docker compose -f $R/compose/compose.yaml config --services 2>/dev/null | grep -qxF desktop-updates'
release 1.0.0
write_web true third
commit 'release desktop 1.0.0 with a feed that does not start yet'
run_agent
check 'the backends are applied' 'head_is applied && [[ $(docker exec "$(web | cut -d" " -f1)" cat /srv/config.txt) == third ]]'
check 'the manifest is published' 'served 1.0.0'
check 'the nginx configuration is published under its hash' '[[ -f $(conf_of) ]]'
check 'the feed failure is said' '[[ $RESULT == 0 && $OUT == *"update feed did not come up"* ]] && ! feed_is "$(here)"'
check 'the feed comes after the backends' '[[ $OUT == *"applied in"*"update feed did not come up"* ]]'
check 'an unhealthy first feed container goes' '[[ -z $(all_feeds) ]]'
check 'the feed reads its own checkout of the applied commit' '[[ $(git -C /opt/cadenway/feeds/test rev-parse HEAD) == $(here) ]]'
run_agent
check 'tried again on the next tick, said once' '[[ $OUT == *"is not done; trying again"* && $OUT != *"did not come up"* ]] && ! feed_is "$(here)"'
# A first container still starting when the budget of the attempt runs out: the cleanup after the
# attempt removes it.
write_feed ok 120s
commit 'a feed whose first container is still starting when its budget runs out'
CADENWAY_FEED_TIMEOUT=15 run_agent
check 'a first container cut off by the budget goes' 'head_is applied && ! feed_is "$(here)" && [[ -z $(all_feeds) && $OUT == *"is not up within 15 s"* ]]'
write_feed ok
commit 'the feed back to its definition'
FIRST_FEED=$(here)
run_agent
release 1.1.0
versions 1.37.0 0.0.0-does-not-exist
commit 'release desktop 1.1.0 with a backend that cannot be pulled'
run_agent
check 'a commit being retried publishes nothing' 'head_is retrying && served 1.0.0'
check 'the unfinished feed comes after the backends of the newer commit' '[[ $OUT == *"not fully applied"*"is not done; trying again"* ]]'
check 'the backends worktree stays at the commit being retried' '[[ $(git -C /opt/cadenway/envs/test rev-parse HEAD) == $(here) ]]'
feed_gate ok
run_agent
check 'the feed of the applied commit finishes while a newer one is retried' 'head_is retrying && feed_is "$FIRST_FEED" && served 1.0.0 && [[ $(feeds | wc -l) == 1 ]]'
check 'from its own checkout, the backends worktree untouched' '[[ $(git -C /opt/cadenway/feeds/test rev-parse HEAD) == "$FIRST_FEED" && $(git -C /opt/cadenway/envs/test rev-parse HEAD) == $(here) ]]'
versions 1.37.0 1.37.0
manifest 'not json'
commit 'an invalid manifest'
run_agent
check 'an invalid manifest holds back no backend' 'refused 1.0.0'
check 'it is said' '[[ $OUT == *"invalid environments/test/desktop/update.json"* ]]'
run_agent
check 'a refused manifest is said once' '[[ $OUT != *"invalid environments"* ]] && refused 1.0.0'
write_web true rolled-back
commit 'a backend rollback with the invalid manifest still present'
run_agent
check 'a backend rollback applies with an invalid manifest present' 'refused 1.0.0 && [[ $(docker exec "$(web | cut -d" " -f1)" cat /srv/config.txt) == rolled-back ]]'
release 1.1.0
cat $R/environments/test/desktop/update.json $R/environments/test/desktop/update.json >/tmp/two.json
mv /tmp/two.json $R/environments/test/desktop/update.json
commit 'two manifests in one file'
run_agent
check 'two concatenated manifests are refused' 'refused 1.0.0'
manifest '{"version":"1.1.0","platforms":{}}'
commit 'a manifest without an installer'
run_agent
check 'a manifest without an installer is refused' 'refused 1.0.0'
manifest '{"version":"1.1.0-beta.01","platforms":{"linux-x86_64":{"url":"https://example.com/a","signature":"c2ln"}}}'
commit 'a prerelease with a leading zero'
run_agent
check 'a version that is not SemVer is refused' 'refused 1.0.0'
manifest '{"version":"1.1.0","pub_date":"2026-02-31T12:00:00Z","platforms":{"linux-x86_64":{"url":"https://example.com/a","signature":"c2ln"}}}'
commit 'a publication date that does not exist'
run_agent
check 'an impossible date is refused' 'refused 1.0.0'
manifest '{"version":"1.1.0","platforms":{"linux-x86_64":{"url":"https://example.com/a","signature":"c2ln"},"windows-x86_64":{"url":"https://example.com:99999/a","signature":"c2ln"}}}'
commit 'an installer address with a port out of range on another platform'
run_agent
check 'a port out of range is refused' 'refused 1.0.0'
manifest '{"version":"1.1.0","platforms":{"linux-x86_64":{"url":"https://10.0.0.999/a","signature":"c2ln"}}}'
commit 'an installer address whose host is not a domain name'
run_agent
check 'a numeric host is refused' 'refused 1.0.0'
manifest '{"version":"1.1.0","platforms":{"linux-x86_64":{"url":"https://example.com/a","signature":"c2ln"},"darwin-aarch64":{"url":"https://example.0x1/a","signature":"c2ln"}}}'
commit 'an installer host whose last label is hexadecimal'
run_agent
check 'a hexadecimal last label is refused' 'refused 1.0.0'
manifest '{"version":"1.1.0","pub_date":"2028-02-29T23:59:59.123456789+01:00","platforms":{"linux-x86_64":{"url":"https://example.com:8443/a","signature":"c2ln"},"darwin-aarch64":{"url":"https://downloads.0xcafe-example.com/a","signature":"c2ln"}}}'
commit 'a leap day, a port, an offset and a label that only starts like a number'
run_agent
check 'a manifest with a real date and a port in range is published' 'head_is applied && feed_is "$(here)" && served 1.1.0'
release 1.1.0
commit 'release desktop 1.1.0'
run_agent
check 'applied, the feed up' 'head_is applied && feed_is "$(here)" && [[ $(feeds | wc -l) == 1 ]] && served 1.1.0'
# A candidate an interrupted attempt left created but stopped, with another definition: Compose
# (`--no-recreate`) would start it as the new container instead of creating one.
docker create --name cadenway-test-desktop-desktop-updates-9 \
  --label com.docker.compose.project=cadenway-test-desktop --label com.docker.compose.service=desktop-updates \
  --label com.docker.compose.oneoff=False --label com.docker.compose.container-number=9 \
  --label com.docker.compose.config-hash=stale -e FEED_READY=stale busybox:1.37.0 sleep infinity >/dev/null
feed_gate ok2
write_feed ok2
commit 'a new feed definition after an interrupted attempt'
run_agent
check 'a stopped leftover is never promoted' 'feed_is "$(here)" && [[ $(all_feeds | wc -l) == 1 && $(feed_ready) == ok2 ]]'
FEED_CONTAINER=$(feeds)
OLD_CONF=$(conf_of)
write_feed never
echo '# a second revision' >>$R/compose/updates/nginx.conf
commit 'a feed definition and configuration whose new container never turns healthy'
run_agent
check 'the backends are applied, the feed not' 'head_is applied && ! feed_is "$(here)" && [[ $OUT == *"update feed did not come up"* ]]'
check 'the feed that serves stays, alone' '[[ $(all_feeds) == "$FEED_CONTAINER" ]]'
check 'its configuration stays beside the rejected one, for a restart' '[[ -f $OLD_CONF && -f $(conf_of) && $OLD_CONF != "$(conf_of)" ]]'
write_feed ok
commit 'the feed definition fixed'
run_agent
check 'the fixed feed replaces it' 'head_is applied && feed_is "$(here)" && [[ $(all_feeds | wc -l) == 1 && $(feed_ready) == ok ]]'
check 'a configuration no container mounts goes' '[[ ! -e $OLD_CONF && -f $(conf_of) ]]'
FEED_CONTAINER=$(feeds)
printf 'services: [\n' >$R/compose/updates.yaml
write_web true malformed-feed
commit 'a feed definition that does not load, with a backend change'
run_agent
check 'a feed definition that does not load holds back no backend' 'head_is applied && [[ $RESULT == 0 && $(docker exec "$(web | cut -d" " -f1)" cat /srv/config.txt) == malformed-feed ]]'
check 'the feed that serves keeps serving' '! feed_is "$(here)" && [[ $(all_feeds) == "$FEED_CONTAINER" ]] && served 1.1.0'
write_feed ok
commit 'the feed definition loads again'
run_agent
check 'the feed comes back to the commit, kept as it was' 'feed_is "$(here)" && [[ $(all_feeds) == "$FEED_CONTAINER" ]]'
# The recorded container removed behind the agent's back: the commit's record alone does not keep
# the next tick from bringing the feed up again.
docker rm -f "$FEED_CONTAINER" >/dev/null
run_agent
check 'a feed container that is gone is brought up again' '[[ $OUT == *"no longer serves"* ]] && feed_is "$(here)" && [[ $(feeds | wc -l) == 1 && $(feeds) != "$FEED_CONTAINER"* ]]'
check 'and the next tick leaves it be' 'run_agent; [[ $OUT != *"no longer serves"* ]] && feed_is "$(here)"'
FEED_CONTAINER=$(feeds)
# A run stopped after recording the commit and before publishing its manifest.
rm -f "$FEED" "$STATE"/feed
run_agent
check 'the next tick publishes the manifest of the recorded commit' 'served 1.1.0 && feed_is "$(here)"'
# A record of the applied commit that cannot be written: a directory where the file goes.
release 1.2.0
commit 'release desktop 1.2.0 while the applied record cannot be written'
rm -f "$STATE"/applied && mkdir -p "$STATE"/applied/blocker
run_agent
check 'retried, nothing published' 'head_is retrying && [[ $OUT == *"cannot be recorded as applied"* ]] && served 1.1.0'
check 'no temporary record left' '[[ ! -e "$STATE"/applied.new ]]'
rm -r "$STATE"/applied
run_agent
check 'recorded and published once it can be' 'head_is applied && served 1.2.0'
ROLLBACK=$(here)
# A newer manifest whose feed is not done, then main moved back to the commit before: the feed
# record went before the newer manifest was published, so the older commit's manifest comes back.
release 1.3.0
write_feed never
commit 'release desktop 1.3.0 with a feed that does not start'
run_agent
check 'the newer manifest is offered, its feed not done' 'served 1.3.0 && ! feed_is "$(here)"'
git -C $R reset -q --hard "$ROLLBACK"
run_agent
check 'going back to the commit before brings its manifest back' 'head_is applied && feed_is "$ROLLBACK" && served 1.2.0 && [[ $(all_feeds | wc -l) == 1 ]]'
# New host settings (the domain): the record names the settings it was brought up with, so the
# agent brings the feed up again by itself, under its own router name.
OLD_ROUTE=$(feed_route)
echo 'DOMAIN=new.example' >>/etc/cadenway/env/test.env
run_agent
check 'new host settings bring the feed up again with them' 'feed_is "$ROLLBACK" && [[ $(all_feeds | wc -l) == 1 && $(feed_domain) == new.example ]]'
check 'under a router named after the new domain' '[[ $(feed_route) == desktop-updates-test-new-example && $OLD_ROUTE != "$(feed_route)" ]]'
sed -i '/^DOMAIN=/d' /etc/cadenway/env/test.env
# A docker call of the feed that hangs: the attempt and the cleanup each end at their bound, and the
# run releases the lock.
cat >/usr/local/sbin/docker <<'EOF2'
#!/bin/sh
if [ -e /tmp/hang-feed ]; then
  case "$*" in *cadenway-test-desktop*) exec sleep 600 ;; esac
fi
exec /usr/local/bin/docker "$@"
EOF2
chmod +x /usr/local/sbin/docker
touch /tmp/hang-feed
release 1.2.1
commit 'release desktop 1.2.1 while the docker calls of the feed hang'
STARTED=$SECONDS
CADENWAY_FEED_TIMEOUT=5 CADENWAY_FEED_CLEANUP_TIMEOUT=5 run_agent
check 'a hung docker call holds back neither the backends nor the lock' 'head_is applied && ((SECONDS - STARTED < 60)) && lock_free && [[ $OUT == *"is not up within 5 s"* ]] && ! feed_is "$(here)"'
check 'no hung call outlives the run' '! pgrep -f "sleep 600" >/dev/null'
rm -f /tmp/hang-feed /usr/local/sbin/docker
run_agent
check 'the next tick finishes it' 'feed_is "$(here)" && served 1.2.1'
CADENWAY_FEED_TIMEOUT=0 run_agent
check 'a feed bound of 0 (no limit for timeout) is refused' '[[ $RESULT != 0 && $OUT == *"CADENWAY_FEED_TIMEOUT"* ]]'
# A host that runs a second environment, whose backends wait for its edge network: they are tried
# before any feed work of the first, so a slow feed never delays them.
write_feed never
release 1.3.0
commit 'release desktop 1.3.0 with a feed that does not start, on a host with a second environment'
cp /etc/cadenway/agent.env /tmp/agent.env
echo "CADENWAY_ENVIRONMENTS='test second'" >>/etc/cadenway/agent.env
echo 'ENVIRONMENT=second' >/etc/cadenway/env/second.env
run_agent
check 'the backends of every environment come before any feed' '[[ $OUT == *"cadenway-edge-second does not exist yet"*"update feed did not come up"* ]]'
mv /tmp/agent.env /etc/cadenway/agent.env
rm /etc/cadenway/env/second.env
write_feed ok
commit 'the feed fixed on the shared host'
run_agent
check 'the feed comes up' 'head_is applied && feed_is "$(here)" && served 1.3.0'
rm -r $R/environments/test/desktop
commit 'withdraw the desktop release'
run_agent
check 'a commit without a manifest withdraws it' 'head_is applied && [[ ! -e $FEED ]]'
rm $R/compose/updates.yaml
commit 'a definition without the feed'
run_agent
check 'the feed container goes with its definition' 'head_is applied && feed_is "$(here)" && [[ -z $(all_feeds) ]]'

echo '=== cleanup'
docker compose -p cadenway-test down -v --remove-orphans >/dev/null 2>&1 || true
docker ps -aq --filter label=com.docker.compose.project=cadenway-test-desktop | xargs -r docker rm -f >/dev/null 2>&1 || true
docker network rm cadenway-test-desktop_internal >/dev/null 2>&1 || true
docker volume rm -f "$GATE" "$FEED_GATE" >/dev/null 2>&1 || true
docker compose -p cadenway-edge -f /opt/cadenway/edge/compose/edge.yaml down -v >/dev/null 2>&1 || true
exit $FAILED
