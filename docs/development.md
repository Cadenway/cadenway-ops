# Development and verification

[Documentation index](README.md) · [Repository overview](../.github/README.md) · [Repository instructions](../AGENTS.md)

## Bootstrap status

The Compose stack (local and server), the shared edge Traefik, the Ansible roles and playbooks, the GitOps agent with its end-to-end test, and the CI exist in this checkout. Terraform and `seed/` do not exist yet. Nothing has been applied to a real host: see [deployment](deployment.md) for the operator steps.

Run Git, pnpm, build, and test commands with this repository as the working directory. The
[full local quality gate](#full-local-quality-gate) lists the commands available in this checkout
and the checks that apply when Terraform files are present.

## Before making a change

- `environments/<env>/versions.env` and `compose/compose.yaml` before any deployment change.
- `ansible/roles/<role>/` before changing the machine.
- The [repositories document](https://claude.ai/artifact/BPinmYxoF3mbK8w9BMB43N), sections "Exploitation" and "Déploiement".

## Local setup

Clone this repository next to the other Cadenway repositories, flat, in one folder: the local
stack builds each service from its sibling folder.

```bash
cd compose
cp .env.example .env                        # once
docker compose run --rm internal-token-keys # generate missing local keys and secrets
docker compose up -d                        # start (stop: docker compose down)
docker compose watch task-service           # rebuild a service when its sources change
```

`compose/.env` sets Compose's own `COMPOSE_FILE` and `COMPOSE_PROFILES`, so the plain commands use
the local overrides and the `core` profile; set `COMPOSE_PROFILES=full` there for every service.

After pulling updates to this repository and the service checkouts, refresh the local keys and
existing PostgreSQL volume, then apply each database service's migrations. From `compose/`:

```bash
set -e
docker compose run --rm internal-token-keys
docker compose up -d --wait postgres
docker compose exec postgres sh /docker-entrypoint-initdb.d/10-service-databases.sh
for service in identity organization billing task document storage notification automation integration search; do
  docker compose --profile full run --rm --no-deps "${service}-service" node dist/migrate.js     || { echo "migration failed: ${service}-service" >&2; exit 1; }
done
```

The generator preserves existing values; the role script preserves data. Rebuild the service images
before migrating if their sources changed.

A second stack can run beside the first one, to check a branch for example, under another project
name and Traefik port: `TRAEFIK_HTTP_PORT=8080 docker compose -p cadenway-check up -d`. It has its
own volumes, its own edge network (`<project>-edge-local`) and a Traefik that serves the containers
of its own project only, so neither Traefik routes to the other stack
(`compose/tests/local-isolation.sh`). A stack started before this rule runs a Traefik that still
reads every project: `docker compose up -d` in it first recreates that Traefik. Reach the second
stack with `curl` or the API on its port (`http://api.cadenway.localhost:8080`): the addresses it
publishes carry no port, so its web application, its allowed origins, the links of its e-mails and
its federated continuations still name the first stack. A second stack therefore cannot complete a
provider sign-in or the link of a sign-in provider: the gateway sends the browser back to the first
stack's web application. The gateway accepts exact origins only, which `:80` is not, and Compose
cannot leave out a default port, so they stay without one. The object storage is the exception:
`STORAGE_S3_PUBLIC_ENDPOINT` of `.env.example` and Garage's CORS carry the port, the S3 client
dropping 80 from the URLs it signs. Both stacks build the same image names
(`ghcr.io/local/cadenway-<x>:local`): a stack runs the image last built by either one when its
containers are next created.

The backends sign their calls to each other with Ed25519 keys, and no private key is committed:
`internal-token-keys` generates the pairs of this workstation into `compose/.env`. See
[environment of the backends](service-environment.md) for these keys and for every variable a
backend receives.

The images install the private `@cadenway/*` packages, so their build needs to read GitHub
Packages. Compose passes the `NPMRC` environment variable to each build as a secret: one line of
user-level npmrc, mounted for the install steps only. Set it in the shell that runs Compose, never
in a file of this repository:

```bash
export NPMRC="//npm.pkg.github.com/:_authToken=$(gh auth token)"
```

Without it the build stops on `401 Unauthorized` when pnpm fetches the first Cadenway package.

The `core` profile starts the infrastructure, the identity, organization, task and notification
services, the API gateway and the web application: open `http://app.cadenway.localhost`, and
`http://mail.cadenway.localhost` for the e-mails the stack sends (Mailpit). The `full` profile adds
Garage, the local object store: its S3 API answers on `http://s3.cadenway.localhost`, with the
placeholder key and bucket of `compose/.env.example`. Terraform applies through GitHub Actions.
The Terraform and Ansible credentials are managed outside this repository.

## Local feature switches

The local stack turns on every finished feature whose prerequisites it provides, so each can be
tried on a workstation; staging and production keep their own switches in `secrets.sops.env`
([environment of the backends](service-environment.md)). `compose.local.yaml` defaults each switch
to the value below and `compose/.env.example` sets it; a line in `compose/.env` overrides both.
Some switches follow the one they need unless `compose/.env` sets them, and `.env.example` leaves
them out, because the service refuses to start with one on and its prerequisite off (the prerequisite
column names each): `OWNERSHIP_TRANSFERS_ENABLED` follows `REALTIME_OWNERSHIP_TRANSFERS_ENABLED`, so
turning the realtime invalidation off turns the transfers off; `API_CALLS_QUOTA_ENFORCED` follows
`API_USAGE_METERING_ENABLED`; `BILLING_NEW_FREE_LIMITS_ENABLED` and `BILLING_SALES_REQUESTS_ENABLED`
follow `BILLING_USAGE_ENABLED`; `IDENTITY_MEMBER_ACTIVITY_ENABLED` follows
`IDENTITY_ORGANIZATION_DELETION_ENABLED`; and `BILLING_SEAT_DECREASE_ENABLED` follows
`BILLING_STRIPE_SETTLEMENT_ENABLED`, which stays off without Stripe keys, so the seat decreases stay
off until the workstation turns the settlement on. A `compose/.env` without any switch line and
without Stripe keys starts every service.
`AUTOMATION_RUNS_QUOTA_ENFORCED` stays independent: automation-service runs its executions whenever
Billing cannot answer, a metering switch off included. The features of a service outside `core`
need the `full` profile.

A fresh stack starts the switches together, in an order that loses no event:

- A consumer that starts from new events comes up before its publisher. notification-service creates
  its e-mail durables that way (security, sign-in provider, invitation, inbox and quota alert
  e-mails) and is healthy once each exists, so identity-service, organization-service, task-service
  and billing-service wait for it (`depends_on`, `service_healthy`). task-service also waits for
  automation-service, whose trigger durables start from new events, when the `full` profile runs it.
- The other consumers start from what `EVENTS` still holds (member activity, the audit entries, the
  usage counters, the ownership transfer projections and relay) or recover what they missed from
  organization-service's export (the organization deletion), so their order does not matter. The
  realtime notices that start from new events go to connected sockets only, and none exists before
  the gateway runs.
- The realtime gateway waits for `nats-streams`, which latches the ownership transfer invalidation
  first.

| Switch (in `compose/.env`)                                                                                                                                                                                   | Service                                                      | Local default                      | Prerequisite the stack provides                                                                                                                                                                         |
| ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------ | ---------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `REALTIME_GIT_RELAYS_ENABLED`, `REALTIME_PERSONAL_NOTICES_ENABLED`, `REALTIME_STATUS_MESSAGE_RELAYS_ENABLED`                                                                                                 | realtime-gateway                                             | `true`                             | The relay durables, granted ([realtime relays](service-environment.md#realtime-relays))                                                                                                                 |
| `REALTIME_PAGED_RECIPIENTS_ENABLED`                                                                                                                                                                          | realtime-gateway                                             | `true`                             | A single replica built from the sources                                                                                                                                                                 |
| `REALTIME_OWNERSHIP_TRANSFERS_ENABLED`, `OWNERSHIP_TRANSFERS_ENABLED`                                                                                                                                        | realtime-gateway, organization-service                       | `true`                             | The invalidation durable, granted and latched by `nats-streams` ([ownership transfers](service-environment.md#ownership-transfers))                                                                     |
| `IDENTITY_AUTHENTICATION_COUNTER_RETENTION_ENABLED`                                                                                                                                                          | identity-service                                             | `true`                             | A single identity-service built from the sources                                                                                                                                                        |
| `ORGANIZATION_SEAT_QUOTA_ENABLED`, `ORGANIZATION_SEAT_ENTITLEMENT_EVENTS_ENABLED`                                                                                                                            | organization-service                                         | `true`                             | The gateway's quota refusals and the seat entitlement durable, granted                                                                                                                                  |
| `INVITATION_BATCH_BUDGET_ENFORCED`                                                                                                                                                                           | organization-service                                         | `true`                             | A gateway that relays `429 invitation.keyed-batch-limit-reached` (Cadenway/cadenway-api-gateway#60)                                                                                                     |
| `STORAGE_BYTE_QUOTA_ENABLED`, `STORAGE_BILLING_ENTITLEMENTS_ENABLED`                                                                                                                                         | storage-service                                              | `true`                             | The gateway's quota refusals and the storage entitlement durable, granted                                                                                                                               |
| `BILLING_NEW_FREE_LIMITS_ENABLED`, `BILLING_SALES_REQUESTS_ENABLED`, `STORAGE_ENTITLEMENT_RECONCILIATION_ENABLED`, `SALES_CONTACT_EMAIL`                                                                     | billing-service, storage-service, notification-service       | `true`, `sales@cadenway.localhost` | The billing and storage keys, the sales durable, Mailpit; the first two follow `BILLING_USAGE_ENABLED`, which they need ([billing rollout](service-environment.md#billing-rollout))                     |
| `API_USAGE_METERING_ENABLED`, `BILLING_API_USAGE_METERING_ENABLED`, `BILLING_AUTOMATION_RUN_METERING_ENABLED`                                                                                                | api-gateway, billing-service                                 | `true`                             | The counter durables and the gateway's publication, granted ([usage metering](service-environment.md#monthly-usage-metering))                                                                           |
| `BILLING_QUOTA_THRESHOLD_V2_ENABLED`, `NOTIFICATION_QUOTA_ALERTS_V2_ENABLED`, `AUDIT_LOG_BILLING_EVENTS_ENABLED`, `AUDIT_LOG_QUOTA_V2_ENABLED`, `API_CALLS_QUOTA_ENFORCED`, `AUTOMATION_RUNS_QUOTA_ENFORCED` | billing, notification, organization, api-gateway, automation | `true`                             | The alert and audit durables, Billing's trust of the automation key ([quota enforcement](service-environment.md#quota-enforcement-and-alerts))                                                          |
| The eleven `…_ORGANIZATION_DELETION_ENABLED` and `ORGANIZATION_DELETION_ENABLED`                                                                                                                             | the ten consumers, organization-service                      | `true`                             | The 28 durables, the keys and the cursor secret, Garage ([organization deletion](service-environment.md#organization-deletion))                                                                         |
| `ORGANIZATION_MEMBER_ACTIVITY_EVENTS_ENABLED`, `IDENTITY_MEMBER_ACTIVITY_ENABLED`                                                                                                                            | organization-service, identity-service                       | `true`                             | The activity durable, granted; identity-service follows `IDENTITY_ORGANIZATION_DELETION_ENABLED`, which it needs ([member last activity](service-environment.md#member-last-activity))                  |
| `STORAGE_IMPORTS_ENABLED`, `TASK_IMPORTS_ENABLED`                                                                                                                                                            | storage-service, task-service                                | `true`                             | The task-service key, Garage ([onboarding import](service-environment.md#onboarding-import))                                                                                                            |
| `NOTIFICATION_SIGN_IN_PROVIDER_EMAILS_ENABLED`                                                                                                                                                               | notification-service                                         | `true`                             | The two e-mail durables, granted ([linked sign-in providers](service-environment.md#linked-sign-in-providers))                                                                                          |
| `AUTOMATION_TASK_TRIGGERS_ENABLED`, `AUTOMATION_COMMENT_AND_NOTIFICATION_ACTIONS_ENABLED`                                                                                                                    | automation-service                                           | `true`                             | The trigger durables, granted, and the trust of the automation key by task-service and notification-service                                                                                             |
| `GIT_LINK_EVENTS_ENABLED`, `GIT_LINK_PURGE_ENABLED`                                                                                                                                                          | integration-service                                          | `true`                             | The purge durable, granted; no Git delivery is accepted while `GIT_WEBHOOK_RECEIVERS` stays empty                                                                                                       |
| `TASK_SERVICE_TRASH_WRITES_ENABLED`                                                                                                                                                                          | task-service                                                 | `true`                             | Its migrations                                                                                                                                                                                          |
| `BILLING_STRIPE_SETTLEMENT_ENABLED`, `BILLING_STRIPE_FREE_RETURN_ENABLED`, `BILLING_STRIPE_WEBHOOK_INBOX_ENABLED`, `BILLING_SEAT_DECREASE_ENABLED`                                                           | billing-service                                              | `false`                            | Not provided: the workstation's own Stripe test keys, prices and webhook secrets. The free return, the inbox and the seat decreases need the settlement, and `BILLING_SEAT_DECREASE_ENABLED` follows it |
| `IDENTITY_SSO_REAUTHENTICATION_ENABLED`                                                                                                                                                                      | identity-service                                             | `false`                            | Not provided yet: the web application's `/auth/reauthentication/continue`, and the gateway's continuation, empty by default ([SSO re-authentication](service-environment.md#sso-re-authentication))     |
| `SOCIAL_SIGN_IN_CONFIG`                                                                                                                                                                                      | identity-service                                             | empty                              | Not provided: the workstation's own OAuth app and state keys ([social sign-in](service-environment.md#social-sign-in))                                                                                  |

The keys and secrets these features need come from `internal-token-keys`, which adds the missing
ones to `compose/.env` and keeps every value already there, without printing any: run
`docker compose run --rm internal-token-keys` after pulling, for example to add
`ORGANIZATION_INVITATION_LINK_SECRET`, without which the invitation link of the member list cannot
load. The ownership transfer invalidation also needs a `realtime-gateway` built from sources that
check the latch in covers mode (Cadenway/cadenway-realtime-gateway#37): pull and rebuild it, or no
socket is admitted.

A `compose/.env` copied from an earlier `.env.example` keeps a feature off with its old line, and
keeps an old `true` line over the fallbacks of `compose.local.yaml`. Upgrade it in two steps, then
`docker compose up -d`.

1. Delete the lines below from `compose/.env` when they hold `false` (or set them to `true`, and the
   address to `sales@cadenway.localhost`).
2. Delete these four lines from `compose/.env`, whatever their value:
   `BILLING_NEW_FREE_LIMITS_ENABLED`, `BILLING_SALES_REQUESTS_ENABLED`,
   `BILLING_SEAT_DECREASE_ENABLED` and `IDENTITY_MEMBER_ACTIVITY_ENABLED`. `compose.local.yaml` now
   derives each from the switch it needs (`BILLING_USAGE_ENABLED` for the first two,
   `BILLING_STRIPE_SETTLEMENT_ENABLED` for the seat decreases,
   `IDENTITY_ORGANIZATION_DELETION_ENABLED` for the member activity), but an explicit line
   overrides that. The previous `.env.example` set all four to `true`, and the service refuses to
   start while one is on and its prerequisite is off. For the seat decreases that is the case
   already: the settlement stays `false` without Stripe keys, so billing-service stops at start-up
   and restarts in a loop, logging:

   ```text
   ConfigError: BILLING_SEAT_DECREASE_ENABLED: Stripe settlement is required to schedule seat decreases.
   ```

   For the other three it happens as soon as the workstation turns Billing usage or the identity
   organization deletion off. Without the lines each switch follows its prerequisite, so the seat
   decreases stay off until the settlement is on. To have the seat decreases on, set
   `BILLING_STRIPE_SETTLEMENT_ENABLED=true` with the workstation's own Stripe test keys, prices and
   webhook secrets, and leave the line out.

The other lines of step 1:

```text
API_CALLS_QUOTA_ENFORCED=false
API_USAGE_METERING_ENABLED=false
AUDIT_LOG_BILLING_EVENTS_ENABLED=false
AUDIT_LOG_QUOTA_V2_ENABLED=false
AUTOMATION_ORGANIZATION_DELETION_ENABLED=false
AUTOMATION_RUNS_QUOTA_ENFORCED=false
BILLING_API_USAGE_METERING_ENABLED=false
BILLING_AUTOMATION_RUN_METERING_ENABLED=false
BILLING_ORGANIZATION_DELETION_ENABLED=false
BILLING_QUOTA_THRESHOLD_V2_ENABLED=false
DOCUMENT_ORGANIZATION_DELETION_ENABLED=false
IDENTITY_ORGANIZATION_DELETION_ENABLED=false
INTEGRATION_ORGANIZATION_DELETION_ENABLED=false
NOTIFICATION_ORGANIZATION_DELETION_ENABLED=false
NOTIFICATION_QUOTA_ALERTS_V2_ENABLED=false
ORGANIZATION_DELETION_ENABLED=false
ORGANIZATION_MEMBER_ACTIVITY_EVENTS_ENABLED=false
REALTIME_ORGANIZATION_DELETION_ENABLED=false
SALES_CONTACT_EMAIL=
SEARCH_ORGANIZATION_DELETION_ENABLED=false
STORAGE_ENTITLEMENT_RECONCILIATION_ENABLED=false
STORAGE_IMPORTS_ENABLED=false
STORAGE_ORGANIZATION_DELETION_ENABLED=false
TASK_IMPORTS_ENABLED=false
TASK_ORGANIZATION_DELETION_ENABLED=false
```

To turn a feature off, set its switch to `false` in `compose/.env`; for the organization deletion,
`ORGANIZATION_DELETION_ENABLED` first.

## Minimum checks by change

Use the [checks by change in AGENTS.md](../AGENTS.md#commands-and-quality-gates) to select and report the smallest applicable verification.

## Full local quality gate

Run these steps from the repository root. The same procedure backs `/cw-quality` in Claude Code
and `$cw-quality` in Codex.

Run these examples in Bash. For the Compose checks, use a checkout and shell without live
environment files or values. Compose resolves only the checked-in placeholders and version files.
Record any missing-variable warnings in the check result. A successful configuration check
verifies the Compose definitions before runtime credentials are supplied.

The service definitions require the internal token signing keys, which `compose/.env.example`
leaves to the key generator. Like CI, generate throwaway keys into a temporary copy of the example,
outside the checkout, and delete it afterwards; never point the checks at `compose/.env`. The copy
has a fixed path so that each command stands alone, as an assistant runs it, and `cp` resets a copy
left by an interrupted run before the generator appends fresh keys.

```bash
cp compose/.env.example /tmp/cadenway-ops-gate.env
node compose/internal-token/generate-keys.mjs /tmp/cadenway-ops-gate.env
pnpm format:check
docker compose --env-file /tmp/cadenway-ops-gate.env -f compose/compose.yaml -f compose/compose.local.yaml --profile full config -q
ACME_EMAIL=ci@example.com docker compose -f compose/edge.yaml config -q
```

Validate the staging and production definitions with their version files, then delete the copy.

```bash
ENVIRONMENT=staging CADENWAY_SERVICES=../environments/staging/services docker compose -p cadenway-staging --env-file /tmp/cadenway-ops-gate.env --env-file environments/staging/versions.env -f compose/compose.yaml config -q
ENVIRONMENT=prod CADENWAY_SERVICES=../environments/prod/services docker compose -p cadenway-prod --env-file /tmp/cadenway-ops-gate.env --env-file environments/prod/versions.env -f compose/compose.yaml config -q
rm -f /tmp/cadenway-ops-gate.env
```

For the operations checks, use the same example inventory and shell files as CI.

```bash
yamllint --strict .
ansible-playbook -i ansible/inventory/hosts.example.yml --syntax-check ansible/playbooks/*.yml
ansible-lint ansible/
shellcheck agent/cadenway-agent.sh agent/tests/e2e.sh ansible/tests/run.sh \
  ansible/roles/backup/files/cadenway-backup.sh ansible/roles/backup/files/cadenway-restore.sh \
  ansible/roles/backup/tests/e2e.sh
```

When `terraform/` exists, use `terraform -chdir=terraform fmt -check` and
`terraform -chdir=terraform validate` with the required providers available. Report missing
tools, collections, providers, or files as unavailable.

## Collaboration and release

- Trunk-based: work branches come from `main`, named `<type>/<lowercase-kebab-description>` with a
  type among `feat`, `fix`, `docs`, `style`, `refactor`, `perf`, `test`, `build`, `ci`, `chore`,
  `revert`; put the Cadenway task id first when there is one (`feat/cad-482-sso-screen`). Never an
  agent name as a prefix. Validate with `git check-ref-format --branch <name>`.
- Commits and PR titles follow Conventional Commits: `type(scope): subject`, English, imperative,
  lowercase subject, no trailing period, at most 100 characters; `!` only for a breaking change.
- Pull requests target `main` and are squash-merged after review and green CI. Not versioned: every merge to `main` is the new desired state. Bot commits update `environments/staging/` and `environments/prod/` only when someone runs a service's Deploy workflow by hand (production after its approval); a release deploys nothing.
- Stage only the files of your task; preserve other people's changes in the working tree.

Keep credentials, private keys, decrypted environment files and Terraform state out of documentation and logs. Follow the hard limits in [AGENTS.md](../AGENTS.md); setup instructions do not authorize deployments or changes to real infrastructure.
