# Environment of the backends

[Documentation index](README.md) · [Environments](../environments/README.md) · [Development](development.md)

What each backend reads from its environment, where the value comes from, and what its
`deploy/compose.yaml` has to declare. The variables are those of `@cadenway/nest-common`
(configuration, internal token, internal HTTP client, database) and of the infrastructure of this
repository.

A service definition may only use `environment` (its deploy workflow refuses `command`,
`entrypoint`, `volumes` and `secrets`), so everything below reaches a container as an environment
variable.

## Where a value comes from

A definition writes either a literal or `${VARIABLE}`. Compose resolves the variable from:

| Source                                            | Holds                                                                                                                        | Locally                                      |
| ------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------- |
| `/etc/cadenway/env/<env>.env`, written by Ansible | Public settings: `DOMAIN`, `PUBLIC_SCHEME`, `GHCR_OWNER`, `NATS_URL`, `REDIS_URL`, `MEILI_URL`, the ten `<NAME>_SERVICE_URL` | `compose/.env`, copied from `.env.example`   |
| `environments/<env>/versions.env`                 | `<NAME>_VERSION`                                                                                                             | `compose/.env`                               |
| `environments/<env>/secrets.sops.env`             | Everything secret or specific to the environment                                                                             | `compose/.env`; the token keys are generated |

The GitOps agent refuses a commit that leaves a variable unset. A definition that reads a new
variable is therefore released after the variable exists on the host: the secret merged, or
`ansible/playbooks/setup.yml` applied for a public setting.

## Internal token

Every call between backends carries a token signed by the caller with its own Ed25519 key and
checked by the called service against the keys of the issuers it trusts.

| Issuer                 | Calls                                                   | Its key pair in the stack                                                                           |
| ---------------------- | ------------------------------------------------------- | --------------------------------------------------------------------------------------------------- |
| `api-gateway`          | every service                                           | `API_GATEWAY_INTERNAL_TOKEN_PRIVATE_JWK`, `API_GATEWAY_INTERNAL_TOKEN_PUBLIC_JWKS`                  |
| `realtime-gateway`     | identity-service, organization-service, task-service    | `REALTIME_GATEWAY_INTERNAL_TOKEN_PRIVATE_JWK`, `…_PUBLIC_JWKS`                                      |
| `identity-service`     | organization-service                                    | `IDENTITY_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, `…_PUBLIC_JWKS`                                      |
| `organization-service` | identity-service                                        | `ORGANIZATION_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, `…_PUBLIC_JWKS`                                  |
| `automation-service`   | task-service, notification-service, billing-service     | `AUTOMATION_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, `…_PUBLIC_JWKS`                                    |
| `integration-service`  | task-service                                            | `INTEGRATION_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, `…_PUBLIC_JWKS`                                   |
| `billing-service`      | organization-service, storage-service, identity-service | `BILLING_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, `…_PUBLIC_JWKS` ([billing rollout](#billing-rollout)) |
| `storage-service`      | billing-service                                         | `STORAGE_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, `…_PUBLIC_JWKS` ([billing rollout](#billing-rollout)) |

- `<NAME>_INTERNAL_TOKEN_PRIVATE_JWK` is one line of JSON, a secret, read by that issuer only, as
  `INTERNAL_TOKEN_PRIVATE_JWK` for gateways, automation, integration, document, search, notification and billing; identity, storage,
  organization and task read their own `<NAME>_INTERNAL_TOKEN_PRIVATE_JWK` variable.
- `<NAME>_INTERNAL_TOKEN_PUBLIC_JWKS` is the public key as one line of JSON; several keys separated
  by commas during a rotation. A called service builds `INTERNAL_TOKEN_TRUSTED_ISSUERS` from the
  public keys of the issuers it trusts, in its own definition or from separate public-key variables.
  Who a service trusts is reviewed in the repository of that service.

```yaml
INTERNAL_TOKEN_AUDIENCE: task-service
INTERNAL_TOKEN_TRUSTED_ISSUERS: >-
  {"api-gateway": [${API_GATEWAY_INTERNAL_TOKEN_PUBLIC_JWKS}],
  "realtime-gateway": [${REALTIME_GATEWAY_INTERNAL_TOKEN_PUBLIC_JWKS}],
  "automation-service": [${AUTOMATION_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS}],
  "integration-service": [${INTEGRATION_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS}]}
```

The folded scalar (`>-`) gives the service one line of JSON.

### Keys of a workstation

No private key is committed, not even a development one. Once, after `cp .env.example .env`:

```bash
docker compose run --rm internal-token-keys
```

The container runs `compose/internal-token/generate-keys.mjs`, which appends the twelve key pairs to
`compose/.env` (never committed), plus independent cursor secrets and the Storage upload receipt
keyring. Search projection and palette cursors use canonical unpadded base64url 32-byte keys;
Automation uses a 32-byte hexadecimal key. The receipt keyring is JSON with `activeKeyId` and a
`keys` array containing an `id` and a base64url 32-byte `key`. Compose then reads them like any other variable, exactly as it
reads the secrets on a host. A later run only appends the pairs that are missing and keeps the
others, so run it again after an update adds an issuer (the identity-service and
organization-service pairs, or the storage-service pair, for a workstation set up before them); to replace a pair, delete its
two lines and run it again. Without the keys, Compose warns that the variables are not set and the backends
refuse to start, naming `INTERNAL_TOKEN_PRIVATE_JWK` or `INTERNAL_TOKEN_TRUSTED_ISSUERS`.

### Keys of staging and production

An operator generates them and puts them in the secrets, each environment with its own:

```bash
docker compose run --rm internal-token-keys --print   # twenty-four lines, on the terminal only
sops edit environments/staging/secrets.sops.env       # paste them
```

For a new environment, paste the twenty-four lines. For an existing one, paste only the lines of the
issuers it lacks and keep every existing pair: replacing a pair outside the rotation procedure below
breaks internal authentication while services run with different keys.

Before the next organization-service and identity-service releases, each hosted environment needs
identity-service and organization-service key pairs in its encrypted secrets: paste only the four
`IDENTITY_SERVICE_INTERNAL_TOKEN_*` and `ORGANIZATION_SERVICE_INTERNAL_TOKEN_*` lines of a
`--print` run. Their definitions
require `ORGANIZATION_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK` and
`IDENTITY_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, respectively. Release the ops keys first,
then organization-service (which must trust identity-service), then identity-service, and finally
realtime-gateway.

To rotate the key of an issuer: add the new public key to its `…_PUBLIC_JWKS` after a comma and
merge; replace its `…_PRIVATE_JWK` and merge; then remove the old public key.

The local overrides also configure Task to call Organization, Document to call Task, Search to
call Task, Organization, Document and Storage, Notification to call Identity, Organization and
Task, and Billing to call Organization and Storage. Their recipients receive the corresponding
issuer public keys through their service-specific public-key inputs. Projection cursor secrets are
independent per service. The local feature switches use the service defaults unless explicitly
overridden; the existing local trash and realtime relay defaults remain enabled. Storage uses
`presigned-post` and its generated upload receipt keyring with Garage.

## What each definition declares

Every backend keeps what it has today (`PORT`, and `DATABASE_URL`, `NATS_URL` or `REDIS_URL`).
`NODE_ENV`, `LOG_LEVEL` and `LOG_PRETTY` have defaults fit for a server and stay unset.
`OTEL_EXPORTER_OTLP_ENDPOINT` stays unset until an environment has a collector.

### Every service

`<name>` is the service without `-service` (`task`), `<NAME>` the same in capitals.

| Variable                         | Value in `deploy/compose.yaml`                                       |
| -------------------------------- | -------------------------------------------------------------------- |
| `NATS_USER`                      | `<name>` ([messaging](messaging.md))                                 |
| `NATS_PASSWORD`                  | `${<NAME>_NATS_PASSWORD}`                                            |
| `INTERNAL_TOKEN_AUDIENCE`        | `<name>-service`                                                     |
| `INTERNAL_TOKEN_TRUSTED_ISSUERS` | The JSON above, with the issuers of the service (see the next table) |

`MIGRATION_DATABASE_URL` is not declared: the GitOps agent gives it, from
`<NAME>_SERVICE_MIGRATION_DATABASE_URL` of the secrets, to the one-off container that runs the
migrations, and to no other ([database](database.md)). A definition that still declares it keeps
working, but its running container then holds the credentials that own its schema: each service
removes the line from its `deploy/compose.yaml`.

### Per backend

The table describes the released definitions; the local additions used with current service sources
are listed above.

| Backend              | Trusts                                                                         | Also declares                                                                                                                                                                                                                                                                                                                                                                                                             |
| -------------------- | ------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| identity-service     | `api-gateway`, `realtime-gateway`, `organization-service`                      | `PASSWORD_PEPPER: ${IDENTITY_PASSWORD_PEPPER}`, the secret its keys derive from, kept outside the database; `WEBAUTHN_RP_ID: app.${DOMAIN}`, `WEBAUTHN_ORIGINS: ${PUBLIC_SCHEME:-https}://app.${DOMAIN}`, the relying party of its security keys; `ORGANIZATION_SERVICE_URL` and `IDENTITY_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK` for membership authorization                                                               |
| organization-service | `api-gateway`, `realtime-gateway`, `identity-service`                          | `IDENTITY_SERVICE_URL` and `ORGANIZATION_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK` for identity lookups                                                                                                                                                                                                                                                                                                                         |
| billing-service      | `api-gateway`                                                                  |                                                                                                                                                                                                                                                                                                                                                                                                                           |
| task-service         | `api-gateway`, `realtime-gateway`, `automation-service`, `integration-service` |                                                                                                                                                                                                                                                                                                                                                                                                                           |
| document-service     | `api-gateway`                                                                  |                                                                                                                                                                                                                                                                                                                                                                                                                           |
| storage-service      | `api-gateway`                                                                  | `S3_ENDPOINT`, `S3_PUBLIC_ENDPOINT`, `S3_REGION`, `S3_BUCKET`, `S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY`, `S3_FORCE_PATH_STYLE`, each from `${STORAGE_S3_…}`                                                                                                                                                                                                                                                             |
| notification-service | `api-gateway`, `automation-service`                                            | `SMTP_HOST`, `SMTP_PORT`, `SMTP_USER`, `SMTP_PASSWORD`, `MAIL_FROM`, each from the variable of the same name; `WEB_APP_URL: ${PUBLIC_SCHEME:-https}://app.${DOMAIN}`, the origin of the links in its e-mails                                                                                                                                                                                                              |
| automation-service   | `api-gateway`                                                                  | `INTERNAL_TOKEN_ISSUER: automation-service`, `INTERNAL_TOKEN_PRIVATE_JWK: ${AUTOMATION_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK}`, `TASK_SERVICE_URL`, `NOTIFICATION_SERVICE_URL`                                                                                                                                                                                                                                               |
| integration-service  | `api-gateway`                                                                  | `INTERNAL_TOKEN_ISSUER: integration-service`, `INTERNAL_TOKEN_PRIVATE_JWK: ${INTEGRATION_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK}`, `TASK_SERVICE_URL`                                                                                                                                                                                                                                                                         |
| search-service       | `api-gateway`                                                                  | `MEILI_URL: ${MEILI_URL}`, `MEILI_API_KEY: ${MEILI_MASTER_KEY}`                                                                                                                                                                                                                                                                                                                                                           |
| api-gateway          | nobody: it authenticates the applications itself                               | `ALLOWED_ORIGINS: ${PUBLIC_SCHEME:-https}://app.${DOMAIN},${PUBLIC_SCHEME:-https}://${DOMAIN}`, `INTERNAL_TOKEN_ISSUER: api-gateway`, `INTERNAL_TOKEN_PRIVATE_JWK: ${API_GATEWAY_INTERNAL_TOKEN_PRIVATE_JWK}`, the ten `<NAME>_SERVICE_URL`; `API_USAGE_METERING_ENABLED`, `NATS_URL`, `NATS_USER: api-gateway`, `NATS_PASSWORD: ${API_GATEWAY_NATS_PASSWORD}` from the [usage metering](#monthly-usage-metering) release |
| realtime-gateway     | nobody: it authenticates the sockets itself                                    | `ALLOWED_ORIGINS: ${PUBLIC_SCHEME:-https}://app.${DOMAIN}`, `INTERNAL_TOKEN_ISSUER: realtime-gateway`, `INTERNAL_TOKEN_PRIVATE_JWK: ${REALTIME_GATEWAY_INTERNAL_TOKEN_PRIVATE_JWK}`, `IDENTITY_SERVICE_URL`, `ORGANIZATION_SERVICE_URL`, `TASK_SERVICE_URL`, `NATS_USER: realtime-gateway`, `NATS_PASSWORD: ${REALTIME_GATEWAY_NATS_PASSWORD}`; the [relay switches](#realtime-relays)                                    |

`ALLOWED_ORIGINS` lists, comma-separated, the exact origins a browser may call a gateway from: CORS
and the CSRF check of the API gateway read it. The API gateway accepts the web application and the
public site; the realtime gateway, which only the web application opens, accepts the web
application. Both values are built from `PUBLIC_SCHEME` and `DOMAIN`, so no environment sets it.

`WEBAUTHN_RP_ID` is the relying-party id of the security keys identity-service registers, to which
a browser binds each key: the host of the web application, `app.${DOMAIN}`. A browser lets a page
ask only for the keys of its own host or of a parent domain, so no other page under the domain, the
web application of staging (`app.staging.cadenway.com`) included, can ask for a key of production
(`app.cadenway.com`): the keys of staging and production stay apart. The id is final once keys
exist: changing it makes every registered key unusable. `WEBAUTHN_ORIGINS` lists, comma-separated,
the exact origins a key may be registered or used from, the web application only, and
identity-service still checks the origin of every answer against it exactly. Both values come from
`DOMAIN` and `PUBLIC_SCHEME`, like `ALLOWED_ORIGINS`, so no environment sets them and a host needs
nothing new.

`PASSWORD_PEPPER` is kept outside the database of identity-service. The service derives from it,
each with its own HKDF-SHA-256 label, the secret key of the password hashes and the key of the code
hashes. The two-step verification release of identity-service adds two derivations, the key that
encrypts the authenticator-app secrets and the key of the backup code hashes; the releases before it
have neither. Changing the pepper makes every stored password and pending code unusable, and, from
that release, every authenticator app and backup code too: there is no rotation.

A `<NAME>_SERVICE_URL` is declared as `${<NAME>_SERVICE_URL}`: `http://<name>-service:<port>` on the
internal network, the same in every environment.

`S3_ENDPOINT` is where the service reaches the object storage; `S3_PUBLIC_ENDPOINT` is the host the
browser follows in a signed URL. They differ on a workstation only (`http://garage:3900` and
`http://s3.cadenway.localhost`).

### Realtime relays

The realtime gateway always relays the session, member, space, list, task and comment events through
the consumers its NATS user is granted ([messaging](messaging.md#consumers)). Four switches start the
other relays, each once the broker grants their durables, which it does in every environment:

| Variable                                 | Starts                                                                                          | Definition default | Locally | Hosted                        |
| ---------------------------------------- | ----------------------------------------------------------------------------------------------- | ------------------ | ------- | ----------------------------- |
| `REALTIME_OWNERSHIP_TRANSFERS_ENABLED`   | the ownership transfer invalidation (`organization.ownership-transferred`), which gates sockets | `false`            | unset   | not yet (see below)           |
| `REALTIME_GIT_RELAYS_ENABLED`            | the seven Git branch, pull request, link update and checks relays (`git.links-changed`)         | `false`            | `true`  | optional                      |
| `REALTIME_PERSONAL_NOTICES_ENABLED`      | the inbox and reminder notices (`notification.created`, `reminder.due`)                         | `false`            | `true`  | optional                      |
| `REALTIME_STATUS_MESSAGE_RELAYS_ENABLED` | the status message notices (`user.status-message-changed`, `member.status-message-changed`)     | `false`            | `true`  | optional, once its needs hold |

The gateway's `deploy/compose.yaml` declares each as `${<VARIABLE>:-false}`, so a hosted environment
runs without them until it sets the variable. To enable one in an environment, once the gateway
release that has the relay runs there, add `<VARIABLE>=true` to its `secrets.sops.env` (edited with
`sops`, like any setting specific to the environment); once the agent applies that commit, Compose
recreates the gateway with it. Remove the line, or set `false`, to stop an optional relay: its
durable stays on the broker until an operator removes it.

`REALTIME_OWNERSHIP_TRANSFERS_ENABLED` stays off everywhere for now, locally included. Its durable,
`realtime-gateway__relay-organization-ownership-transferred` (cadenway-realtime-gateway#37), is an
authorization invalidation: while the switch is on, the gateway admits sockets only if
`REALTIME_AUTHORIZATION_ADVISORIES` watches it, and `compose/nats/ensure-streams.sh` does not list it
yet. The broker already grants the durable; enabling it is a
[later step](messaging.md#adding-the-ownership-transfer-invalidation) taken once the gateway checks
its latch in the covers mode of `@cadenway/nest-messaging`: the latch subjects first, then this
switch in each environment's `secrets.sops.env`. It must be on wherever organization-service accepts
transfers of ownership, which it does not yet.

`REALTIME_STATUS_MESSAGE_RELAYS_ENABLED` starts the status message relay of the gateway, whose
durable starts at new facts. Enable it in an environment only once every gateway replica there runs
a release with it (cadenway-realtime-gateway#35 or later) and organization-service serves
`GET /internal/v1/users/{userId}/memberships` there (cadenway-organization-service#55 or later):
the relay signs that call as `realtime-gateway`, which organization-service already trusts.
identity-service publishes `evt.user.status-message-changed.v1` under its `evt.user.>` grant.

`@cadenway/nest-messaging` creates a missing durable from the start of `EVENTS`, which keeps seven
days: the first start of a relay in an environment sends the notices of the events still stored to
the connected users, and a relay started again resumes from where it stopped. To start from new
events only, create the durable with the `admin` user just before enabling the relay; the kit then
uses it and aligns its acknowledgement wait and delivery limit:

```bash
docker compose exec nats-streams nats consumer add EVENTS realtime-gateway__<handler> \
  --filter evt.<event> --pull --ack explicit --deliver new --defaults
```

`REALTIME_PAGED_RECIPIENTS_ENABLED` is a rollout switch of the gateway, not a relay: it is enabled
only once every replica answers the paged recipient protocol, and keeps its default here.

`compose/compose.local.yaml` repeats these entries for the local stack, which runs the definitions
of the last release with images built from the sources: keep the two in step. It also gives each
service `MIGRATION_DATABASE_URL`, from the placeholders of `compose/.env.example`, so that
`docker compose run --rm --no-deps <service> node dist/migrate.js` applies the migrations on a
workstation: the one exception to the rule above ([database](database.md)).

### Billing rollout

The billing B14 rollout (new Free limits, seat decreases at renewal, Enterprise sales requests,
the entitlement reconciliation of Storage) spans billing-service and four consumers. Every switch
below is declared by its service with a default that keeps it off, so a host needs none of these
variables to run a release; each is set, in the environment's `secrets.sops.env` (edited with
`sops`), only at its step of the [enable order](#enable-order). The broker grants are already in
every environment once this repository's change is applied: the `billing` user publishes
`restricted.sales-request.submitted.v1` and reads the information of `EVENTS_RESTRICTED`, and
`notification-service__email-sales-request` is granted ([messaging](messaging.md#consumers)).

| Variable                                     | Read by                                                 | Definition default | Purpose and prerequisite                                                                                                                                                                                                                                   |
| -------------------------------------------- | ------------------------------------------------------- | ------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `BILLING_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS` | identity-service, organization-service, storage-service | empty              | The public key of billing's internal token key. identity-service trusts billing with it for the verified address of a sales request: stage it before billing calls Identity. organization-service and storage-service trust it for billing's signed reads. |
| `BILLING_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK` | billing-service, as `INTERNAL_TOKEN_PRIVATE_JWK`        | empty              | billing's signing key, required by `BILLING_USAGE_ENABLED` and `BILLING_SALES_REQUESTS_ENABLED`; a secret.                                                                                                                                                 |
| `BILLING_ORGANIZATION_SERVICE_URL`           | billing-service, as `ORGANIZATION_SERVICE_URL`          | empty              | `http://organization-service:3011`, with `BILLING_USAGE_ENABLED`.                                                                                                                                                                                          |
| `BILLING_STORAGE_SERVICE_URL`                | billing-service, as `STORAGE_SERVICE_URL`               | empty              | `http://storage-service:3015`, with `BILLING_USAGE_ENABLED`.                                                                                                                                                                                               |
| `BILLING_IDENTITY_SERVICE_URL`               | billing-service, as `IDENTITY_SERVICE_URL`              | empty              | `http://identity-service:3010`, with `BILLING_SALES_REQUESTS_ENABLED`.                                                                                                                                                                                     |
| `BILLING_USAGE_ENABLED`                      | billing-service                                         | `false`            | The usage projections and signed reads; required by `BILLING_NEW_FREE_LIMITS_ENABLED` and `BILLING_SALES_REQUESTS_ENABLED`.                                                                                                                                |
| `BILLING_NEW_FREE_LIMITS_ENABLED`            | billing-service                                         | `false`            | Commits the current Free allowance (ten seats, 5 GB) and migrates the organizations still on five seats and 2 GB. See the rollback rule below.                                                                                                             |
| `BILLING_SEAT_DECREASE_ENABLED`              | billing-service                                         | `false`            | Scheduled seat decreases, and Team seat limits equal to the billed quantity, once organization-service applies a lower Team seat limit under its seat admission lock.                                                                                      |
| `BILLING_SALES_REQUESTS_ENABLED`             | billing-service                                         | `false`            | Accepts Enterprise sales requests and publishes `restricted.sales-request.submitted.v1`.                                                                                                                                                                   |
| `SALES_CONTACT_EMAIL`                        | notification-service                                    | empty              | The sales mailbox. Empty, `notification-service__email-sales-request` and its send worker do not start.                                                                                                                                                    |
| `STORAGE_ENTITLEMENT_RECONCILIATION_ENABLED` | storage-service                                         | `false`            | Recovers missed Billing snapshots every ten minutes through Billing's signed `getBillingEntitlementInternal`. Requires the two variables below and Billing's trust of the storage-service key.                                                             |
| `STORAGE_BILLING_SERVICE_URL`                | storage-service, as `BILLING_SERVICE_URL`               | empty              | `http://billing-service:3012`, with `STORAGE_ENTITLEMENT_RECONCILIATION_ENABLED`.                                                                                                                                                                          |
| `STORAGE_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK` | storage-service                                         | empty              | The storage-service issuer key (Ed25519 private JWK, one line), with `STORAGE_ENTITLEMENT_RECONCILIATION_ENABLED`; a secret.                                                                                                                               |
| `STORAGE_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS` | billing-service                                         | empty              | Its public half: billing-service trusts it for the issuer `storage-service`. Stage it before the reconciliation is enabled.                                                                                                                                |

billing-service also declares its Stripe settings, all off or empty by default:
`BILLING_STRIPE_WEBHOOK_MODE` (default `test`), the switches `BILLING_STRIPE_SETTLEMENT_ENABLED`,
`BILLING_STRIPE_FREE_RETURN_ENABLED` and `BILLING_STRIPE_WEBHOOK_INBOX_ENABLED`, the secrets
`BILLING_STRIPE_API_KEY`, `BILLING_STRIPE_WEBHOOK_SECRETS` (up to two during a rotation) and
`BILLING_STRIPE_INVOICE_CURSOR_KEY` (canonical base64url 32-byte key), and
`BILLING_STRIPE_TEAM_PRICE_IDS`, `BILLING_STRIPE_TEAM_MONTHLY_PRICE_ID`,
`BILLING_STRIPE_TEAM_YEARLY_PRICE_ID`, `BILLING_STRIPE_CHECKOUT_PRICE_ID`,
`BILLING_STRIPE_CHECKOUT_SUCCESS_URL`, `BILLING_STRIPE_CHECKOUT_CANCEL_URL`,
`BILLING_STRIPE_PORTAL_CONFIGURATION_ID`, `BILLING_WEB_ORIGIN` and `BILLING_WEB_BILLING_PATH`
(default `/organization/billing`). Their meaning is documented by billing-service's
`.env.example`. Staging and workstations use Stripe test mode keys and prices only.

`BILLING_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, the three `BILLING_*_SERVICE_URL`,
`BILLING_USAGE_ENABLED`, `BILLING_SEAT_DECREASE_ENABLED` and `BILLING_SALES_REQUESTS_ENABLED` are
declared by billing-service's definition on `main`, with `STORAGE_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS`
(its trust of the issuer `storage-service`), and `BILLING_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS` by
those of identity-service, organization-service and storage-service;
`BILLING_NEW_FREE_LIMITS_ENABLED`, `SALES_CONTACT_EMAIL` and the three `STORAGE_*` reconciliation
variables arrive with the billing, notification and storage releases that add them
(Cadenway/cadenway-storage-service#41 for storage). That storage release also declares
`S3_ERASE_TRANSIENT_VERSIONS: ${STORAGE_S3_ERASE_TRANSIENT_VERSIONS:-false}`, for versioned buckets
only; it stays unset.

The organization-service release with migration 0020 retries a lock timeout or a deadlock by
exiting 75, which the GitOps agent already retries with a bounded back-off
([migration exit codes](deployment.md#migration-exit-codes)): it needs no action.

#### Enable order

Each step needs the previous one in the environment, on every replica:

1. **Broker and keys.** This repository's grants, applied by the agent (the broker restarts with
   the new `NATS_SERVER_CONF_SHA256`). An operator adds billing's key pair to the environment's
   secrets: only the two `BILLING_SERVICE_INTERNAL_TOKEN_*` lines of an
   `internal-token-keys --print` run ([keys](#keys-of-staging-and-production)); identity-service,
   organization-service and storage-service then read `BILLING_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS`.
   The same applies to storage-service's pair, its two `STORAGE_SERVICE_INTERNAL_TOKEN_*` lines,
   whose public half billing-service reads.
2. **New Free limits.** organization-service and storage-service releases that accept a Free
   snapshot of ten seats and 5 GB run everywhere, and so does the billing-service release that
   contains Cadenway/cadenway-billing-service#38 (dual Free allowance acceptance). Then, with
   `BILLING_USAGE_ENABLED`, set `BILLING_NEW_FREE_LIMITS_ENABLED=true`, and
   `BILLING_SEAT_DECREASE_ENABLED=true` once organization-service applies a lower Team seat limit.
3. **Sales requests.** The notification-service release with the sales request consumer runs, with
   `SALES_CONTACT_EMAIL` set; identity-service trusts billing (step 1). Then set
   `BILLING_IDENTITY_SERVICE_URL` and `BILLING_SALES_REQUESTS_ENABLED=true`. Never the other way:
   `EVENTS_RESTRICTED` keeps a message one hour, so a request published while notification does not
   consume it is lost after that hour.

   The same hour applies once enabled: a notification-service outage longer than an hour loses the
   sales e-mail of the requests published during it. billing-service keeps each request, by its
   `salesRequestId`, until 30 days after its event was published, so an operator can recover a
   lost request from billing's records within that time. Before enabling
   `BILLING_SALES_REQUESTS_ENABLED`, watch the lag of `notification-service__email-sales-request`
   (its pending messages on `EVENTS_RESTRICTED`), well under the hour: no environment runs an
   alerting stack yet, so an operator runs the [consumer checks](messaging.md#watching-the-consumers)
   every 30 minutes while the switch is on.

4. **Entitlement reconciliation.** With the storage-service release of
   Cadenway/cadenway-storage-service#41 everywhere, and billing-service running with
   `STORAGE_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS` set (step 1), set `STORAGE_BILLING_SERVICE_URL` and
   `STORAGE_ENTITLEMENT_RECONCILIATION_ENABLED=true`. Before Billing trusts the key, every
   reconciliation call is refused.

Rollback. Once `BILLING_NEW_FREE_LIMITS_ENABLED` has been on in an environment, never roll
billing-service back below the release that contains Cadenway/cadenway-billing-service#38: turning
the switch off is the supported rollback. Once billing has migrated the Free organizations, never
roll organization-service or storage-service back below the releases that accept the ten seat and
5 GB Free snapshot. The other switches are turned off by removing their line or setting `false`;
a consumer left without its switch keeps its durable on the broker until an operator removes it.

`compose/compose.local.yaml` gives the local stack the same switches, off, Stripe in test mode,
billing's key trusted by identity-service, storage's key trusted by billing-service, and the
Identity address of billing-service and the Billing address of storage-service;
`compose/.env.example` lists them for a workstation that turns one on.

### Monthly usage metering

Step B15 counts, per organization and UTC calendar month, the public API calls and the automation
runs (contract Cadenway/cadenway-api-contracts#147). The API gateway publishes
`api-usage.recorded.v1` to `EVENTS` directly, with `Nats-Msg-Id`, and billing-service consumes it
and `automation.executed.v1` through two durables
([monthly counters](messaging.md#monthly-counters)).

Three switches start the step, each declared by its service with a default that keeps it off:

| Variable                                  | Read by         | Definition default | Locally | Starts                                                                     |
| ----------------------------------------- | --------------- | ------------------ | ------- | -------------------------------------------------------------------------- |
| `BILLING_AUTOMATION_RUN_METERING_ENABLED` | billing-service | `false`            | `false` | `billing-service__count-automation-runs`                                   |
| `BILLING_API_USAGE_METERING_ENABLED`      | billing-service | `false`            | `false` | `billing-service__count-api-usage`                                         |
| `API_USAGE_METERING_ENABLED`              | api-gateway     | `false`            | `false` | The metering of personal API token calls and the gateway's NATS connection |

A disabled switch never starts its consumer, and with `API_USAGE_METERING_ENABLED` off the gateway
opens no NATS connection and ignores its NATS entries. Each environment's `secrets.sops.env`
(edited with `sops`) sets the three to `false` before the releases that read them, so that every
release reads a value the environment chose, and to `true` only at its step of the
[enable order](#usage-metering-enable-order).

The gateway connects to the broker with the same three variables as every backend, declared by its
`deploy/compose.yaml` (Cadenway/cadenway-api-gateway `feat/billing-usage-and-metering`):

| Variable        | Value in `deploy/compose.yaml`   | Where the value comes from                                                                                                                                                                                            |
| --------------- | -------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `NATS_URL`      | `${NATS_URL:-}`                  | The environment file Ansible writes on each host, as for every backend                                                                                                                                                |
| `NATS_USER`     | `api-gateway`                    | The user of `compose/nats/nats-server.conf`, which may publish `evt.api-usage.recorded.v1` and read what the kit checks at start-up (`$JS.API.INFO`, the stream names, the information of `EVENTS`), and nothing else |
| `NATS_PASSWORD` | `${API_GATEWAY_NATS_PASSWORD:-}` | `secrets.sops.env` of each environment, which already holds it: the broker reads it at start-up ([messaging](messaging.md#secrets)), so a host needs nothing new                                                      |

The client must use the inbox prefix `_INBOX.api-gateway`, which `@cadenway/nest-messaging` sets
from the user. `compose/compose.local.yaml` gives the local gateway the three variables and its
switch, off, and makes it wait for `nats-streams`; `compose/.env.example` lists the three switches.

#### Usage metering enable order

Each step needs the previous one in the environment, on every replica:

1. **Broker and switches.** This repository's grants, applied by the agent (the broker restarts
   with the new `NATS_SERVER_CONF_SHA256`): `billing-service__count-api-usage` and
   `billing-service__count-automation-runs` on the `billing` user, and the exact subject
   `evt.api-usage.recorded.v1` on the `api-gateway` user. The three switches set to `false`.
2. **Billing consumes.** The billing-service release with the two counters runs; then set
   `BILLING_AUTOMATION_RUN_METERING_ENABLED=true` and `BILLING_API_USAGE_METERING_ENABLED=true`.
   Each durable is created from the start of `EVENTS`, so its first start counts the runs the
   stream still holds, up to seven days. To count from new events only, create the durable with the
   `admin` user just before turning its switch on, as for a [realtime relay](#realtime-relays)
   (`--filter evt.automation.executed.v1` or `evt.api-usage.recorded.v1`, `--deliver new`).
3. **Gateway publishes.** The api-gateway release with the metering runs; then set
   `API_USAGE_METERING_ENABLED=true`. Records published before step 2 would only wait in `EVENTS`,
   for at most seven days, and a durable created with `--deliver new` would skip them.
4. **Web application.** The release that shows the monthly counters of `getBillingUsage`.

Rollback. Turning `API_USAGE_METERING_ENABLED` off, or rolling the gateway back, stops the
records: the month's API call count becomes a lower bound, which the contract accepts. Turning a
billing switch off, or rolling billing-service back, leaves its durable on the broker, accumulating
until it is consumed again or an operator removes it; keep the grants until no running release uses
them.

Watch both counters for lag and dead letters with the
[consumer checks](messaging.md#watching-the-consumers): no environment runs an alerting stack yet,
and a stalled or lossy counter reports nothing by itself.

### Quota enforcement and alerts

The rest of step B15 alerts on the monthly allowances and enforces two of them. billing-service
publishes the 80 % crossings of every allowance as `quota.threshold-reached.v2`
([monthly threshold crossings](messaging.md#monthly-threshold-crossings)), notification-service
alerts the administrators and organization-service records them in the audit log; the API gateway
refuses personal API token calls over the monthly allowance (`429 quota.api-calls-exceeded`) and
automation-service skips executions over the monthly run allowance. Both read
`getBillingQuotaStatusInternal` of billing-service (Cadenway/cadenway-billing-service#40).

Every switch is declared by its service with a default that keeps it off:

| Variable in `secrets.sops.env`                  | Read by                                                | Definition default | Locally | Starts                                                                                                                                                                       |
| ----------------------------------------------- | ------------------------------------------------------ | ------------------ | ------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `BILLING_QUOTA_THRESHOLD_V2_ENABLED`            | billing-service                                        | `false`            | `false` | The monthly crossings and the publication of `quota.threshold-reached.v2`                                                                                                    |
| `NOTIFICATION_QUOTA_ALERTS_V2_ENABLED`          | notification-service, as `QUOTA_ALERTS_V2_ENABLED`     | `false`            | `false` | `notification-service__notify-quota-threshold-v2`, the alerts of the monthly allowances                                                                                      |
| `AUDIT_LOG_BILLING_EVENTS_ENABLED`              | organization-service                                   | `false`            | `false` | `organization-service__record-subscription-change` and `organization-service__record-quota-threshold`, the audit entries of plan changes and seat and storage crossings (v1) |
| `AUDIT_LOG_QUOTA_V2_ENABLED`                    | organization-service                                   | `false`            | `false` | `organization-service__record-quota-threshold-v2`, the audit entries of the monthly crossings                                                                                |
| `API_CALLS_QUOTA_ENFORCED`                      | api-gateway                                            | `false`            | `false` | The monthly API call allowance; requires `API_USAGE_METERING_ENABLED`, or the gateway refuses to start                                                                       |
| `AUTOMATION_RUNS_QUOTA_ENFORCED`                | automation-service                                     | `false`            | `false` | The monthly run allowance, read at `BILLING_SERVICE_URL`                                                                                                                     |
| `AUTOMATION_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS` | billing-service, beside its `api-gateway` trusted keys | empty              | set     | Billing's trust of the issuer `automation-service` for `getBillingQuotaStatusInternal`; not a switch, a key                                                                  |

automation-service reaches Billing at `BILLING_SERVICE_URL`, one of the ten `<NAME>_SERVICE_URL`
that Ansible already writes on each host, and signs with the key pair it already holds
(`AUTOMATION_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, the [internal token](#internal-token) of its calls
to Task and Notification). Billing trusts its public half, `AUTOMATION_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS`,
which every environment's secrets already hold for task-service and notification-service: a host
needs no new key. An environment that lacks the pair gets only the two
`AUTOMATION_SERVICE_INTERNAL_TOKEN_*` lines of an `internal-token-keys --print` run
([keys](#keys-of-staging-and-production)). `compose/compose.local.yaml` gives the local stack the
six switches, off, Billing's trust of the automation key and Automation's Billing address;
`compose/.env.example` lists the switches.

Enforcement is best effort on lower-bound counts. A count misses the calls and runs whose events
were given up or dropped by the retention of `EVENTS` ([monthly counters](messaging.md#monthly-counters)),
the gateway and Automation keep a status 30 to 60 seconds, and both serve or run whenever Billing
cannot answer, a metering switch off included. Calls and runs can therefore exceed an allowance;
neither switch should be read as a hard limit.

#### Quota enforcement enable order

Each step needs the previous one in the environment, on every replica, and the
[usage metering](#usage-metering-enable-order) enabled: the monthly crossings and the quota status
are computed from its counters, and Billing answers the quota status `503` while a metering switch
is off.

1. **Broker, keys and switches.** This repository's grants, applied by the agent (the broker
   restarts with the new `NATS_SERVER_CONF_SHA256`): `notification-service__notify-quota-threshold-v2`
   on the `notification` user and `organization-service__record-quota-threshold-v2` on the
   `organization` user, both filtered on `evt.quota.threshold-reached.v2`, which `billing` already
   publishes under `evt.quota.>`; and, on the `organization` user, the v1 audit durables
   `organization-service__record-subscription-change` (`evt.subscription.changed.v1`) and
   `organization-service__record-quota-threshold` (`evt.quota.threshold-reached.v1`). Each
   environment's secrets hold the automation key pair (above) and set the six switches to `false`.
2. **Billing release.** The billing-service release with the quota status and the threshold v2
   (Cadenway/cadenway-billing-service#40) runs everywhere, with
   `AUTOMATION_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS` set. `BILLING_QUOTA_THRESHOLD_V2_ENABLED` stays
   off.
3. **Audit and alert consumers.** The organization-service release with the billing audit
   consumers (Cadenway/cadenway-organization-service#62, which also has the v1 ones of #59) runs;
   then set `AUDIT_LOG_BILLING_EVENTS_ENABLED=true` and `AUDIT_LOG_QUOTA_V2_ENABLED=true`. The v1
   switch is independent of the rest of this order and may be set any time after step 1: its
   consumers read facts billing-service already publishes. Both start from what `EVENTS` holds and
   skip the facts older than the audit log. The notification-service release with the v2 alert
   consumer (Cadenway/cadenway-notification-service `feat/quota-alerts-v2`) runs; then set
   `NOTIFICATION_QUOTA_ALERTS_V2_ENABLED=true`. Never after step 4: the alert consumer starts with
   new events, so a crossing published before it exists never alerts. The v1 alert consumer keeps
   running: seats and storage keep their v1 alerts, and the twins alert once.
4. **Billing publishes v2.** Set `BILLING_QUOTA_THRESHOLD_V2_ENABLED=true` on every replica at once,
   in one commit of the environment's secrets: a replica with the switch off records no monthly
   crossing for the counts it handles. Prefer the start of a UTC month: a month crosses only when a
   count moves from below 80 % of the allowance to at least 80 % while the switch is on, so an
   organization already above 80 % when it turns on gets no alert and no audit entry until the next
   month (or a plan change that raises its allowance above its count).
5. **API calls.** With `API_USAGE_METERING_ENABLED=true` (metering step 3), the api-gateway release
   with the allowance (Cadenway/cadenway-api-gateway#70) runs everywhere; then set
   `API_CALLS_QUOTA_ENFORCED=true`. The gateway refuses to start with enforcement on and metering
   off, so turn metering off only after enforcement.
6. **Automation runs.** The automation-service release with execution claims and the run allowance
   (Cadenway/cadenway-automation-service#37, migration `0006_automation_run_claims`) runs on every
   replica, and Billing trusts its key (step 2); then set `AUTOMATION_RUNS_QUOTA_ENFORCED=true`.

Rollback.

- `API_CALLS_QUOTA_ENFORCED`: remove the line or set `false`; the gateway keeps no state of it.
- `AUTOMATION_RUNS_QUOTA_ENFORCED`: once it has been on, never roll automation-service back below
  Cadenway/cadenway-automation-service#37 while undecided execution claims exist: an older release
  executes a claim still waiting for its quota decision. Set the switch to `false` on every replica
  first, then drain the undecided claims with the SQL of the automation module's rollback steps
  (`src/modules/automations/MODULE.md` of automation-service, "Rollout and rollback of the execution
  claims"), run as the migrator role until the count is 0, and only then roll the release back.
- `BILLING_QUOTA_THRESHOLD_V2_ENABLED`: setting it `false` stops new monthly crossings; the pending
  ones are confirmed once it is on again, and a crossing in between is not recorded for that month.
- `NOTIFICATION_QUOTA_ALERTS_V2_ENABLED`, `AUDIT_LOG_QUOTA_V2_ENABLED`: turn off only after
  billing's switch, or the v2 crossings published meanwhile wait in `EVENTS` for at most seven
  days. Their durables stay on the broker until an operator removes them; keep the grants until no
  running release uses them.
- `AUDIT_LOG_BILLING_EVENTS_ENABLED`: remove the line or set `false`; the facts published meanwhile
  wait in `EVENTS` and are recorded when it is on again, within the seven days of the stream. The
  v1 and v2 quota consumers never record one crossing twice, and turning either off loses nothing
  the other records.

Watch the two v2 consumers with the [consumer checks](messaging.md#watching-the-consumers), as the
counters.

## Secrets

Besides those of the [database](database.md#variables) and of the
[broker](messaging.md#secrets), `secrets.sops.env` of each environment holds:

| Variable                                                                                                                                                                                                                                                                                     | Used by                                                                                                                                              |
| -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------- |
| `API_GATEWAY_INTERNAL_TOKEN_PRIVATE_JWK`, `REALTIME_GATEWAY_INTERNAL_TOKEN_PRIVATE_JWK`, `IDENTITY_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, `ORGANIZATION_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, `AUTOMATION_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, `INTEGRATION_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK` | the issuer named by the variable                                                                                                                     |
| `API_GATEWAY_INTERNAL_TOKEN_PUBLIC_JWKS`, `REALTIME_GATEWAY_INTERNAL_TOKEN_PUBLIC_JWKS`, `IDENTITY_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS`, `ORGANIZATION_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS`, `AUTOMATION_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS`, `INTEGRATION_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS` | the services that trust it                                                                                                                           |
| `IDENTITY_PASSWORD_PEPPER`                                                                                                                                                                                                                                                                   | identity-service                                                                                                                                     |
| `SMTP_HOST`, `SMTP_PORT`, `SMTP_USER`, `SMTP_PASSWORD`, `MAIL_FROM`                                                                                                                                                                                                                          | notification-service                                                                                                                                 |
| `STORAGE_S3_ENDPOINT`, `STORAGE_S3_PUBLIC_ENDPOINT`, `STORAGE_S3_REGION`, `STORAGE_S3_BUCKET`, `STORAGE_S3_ACCESS_KEY_ID`, `STORAGE_S3_SECRET_ACCESS_KEY`, `STORAGE_S3_FORCE_PATH_STYLE`                                                                                                     | storage-service                                                                                                                                      |
| `BILLING_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, `BILLING_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS`                                                                                                                                                                                                   | billing-service, and the services that trust it ([billing rollout](#billing-rollout))                                                                |
| `STORAGE_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, `STORAGE_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS`                                                                                                                                                                                                   | storage-service, and billing-service, which trusts it ([billing rollout](#billing-rollout))                                                          |
| `STORAGE_ENTITLEMENT_RECONCILIATION_ENABLED`, `STORAGE_BILLING_SERVICE_URL`                                                                                                                                                                                                                  | storage-service, at step 4 of the [enable order](#enable-order)                                                                                      |
| `BILLING_STRIPE_API_KEY`, `BILLING_STRIPE_WEBHOOK_SECRETS`, `BILLING_STRIPE_INVOICE_CURSOR_KEY`, and the billing switches and settings of its step                                                                                                                                           | billing-service ([billing rollout](#billing-rollout))                                                                                                |
| `SALES_CONTACT_EMAIL`                                                                                                                                                                                                                                                                        | notification-service, at step 3 of the [enable order](#enable-order)                                                                                 |
| `BILLING_API_USAGE_METERING_ENABLED`, `BILLING_AUTOMATION_RUN_METERING_ENABLED`, `API_USAGE_METERING_ENABLED`                                                                                                                                                                                | billing-service and api-gateway ([usage metering](#monthly-usage-metering))                                                                          |
| `BILLING_QUOTA_THRESHOLD_V2_ENABLED`, `NOTIFICATION_QUOTA_ALERTS_V2_ENABLED`, `AUDIT_LOG_BILLING_EVENTS_ENABLED`, `AUDIT_LOG_QUOTA_V2_ENABLED`, `API_CALLS_QUOTA_ENFORCED`, `AUTOMATION_RUNS_QUOTA_ENFORCED`                                                                                 | billing-service, notification-service, organization-service, api-gateway and automation-service ([quota enforcement](#quota-enforcement-and-alerts)) |

The public keys are not secret; they sit with the private ones so that an environment's keys are
edited in one place. JSON values need no quoting in the file: the agent writes each value between
single quotes, and a JSON Web Key contains none.

## Checks

`compose/tests/service-wiring.sh` generates keys in a temporary folder, checks that they sign and
verify, and checks the environment Compose builds for each backend; CI runs it on every pull
request.
