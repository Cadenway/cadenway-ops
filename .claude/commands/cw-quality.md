---
description: "Run the static checks, stopping at the first failure."
allowed-tools: Read, Bash(cp compose/.env.example /tmp/cadenway-ops-gate.env), Bash(node compose/internal-token/generate-keys.mjs /tmp/cadenway-ops-gate.env), Bash(pnpm format:check), Bash(docker compose --env-file /tmp/cadenway-ops-gate.env -f compose/compose.yaml -f compose/compose.local.yaml --profile full config -q), Bash(ACME_EMAIL=ci@example.com docker compose -f compose/edge.yaml config -q), Bash(ENVIRONMENT=staging CADENWAY_SERVICES=../environments/staging/services docker compose -p cadenway-staging --env-file /tmp/cadenway-ops-gate.env --env-file environments/staging/versions.env -f compose/compose.yaml config -q), Bash(ENVIRONMENT=prod CADENWAY_SERVICES=../environments/prod/services docker compose -p cadenway-prod --env-file /tmp/cadenway-ops-gate.env --env-file environments/prod/versions.env -f compose/compose.yaml config -q), Bash(rm -f /tmp/cadenway-ops-gate.env), Bash(yamllint --strict .), Bash(ansible-lint ansible/), Bash(ansible-playbook -i ansible/inventory/hosts.example.yml --syntax-check ansible/playbooks/*.yml), Bash(terraform -chdir=terraform fmt -check), Bash(terraform -chdir=terraform validate), Bash(shellcheck agent/cadenway-agent.sh agent/tests/e2e.sh ansible/tests/run.sh ansible/roles/backup/files/cadenway-backup.sh ansible/roles/backup/files/cadenway-restore.sh ansible/roles/backup/tests/e2e.sh)
---

Run the [full local gate](../../docs/development.md#full-local-quality-gate) from this checkout. Follow its order and
stop at the first failure. Report passed, failed, not run or unavailable for each check and
explain gaps. For targeted work, use the [minimum checks](../../AGENTS.md#commands-and-quality-gates).
Use only the local example inputs listed in the gate, with the throwaway keys it generates into a
temporary copy; delete that copy at the end, even after a failure. Compose validation does not start the stack.
