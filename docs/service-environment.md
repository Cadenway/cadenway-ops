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

| Source                                            | Holds                                                                                                                                                                 | Locally                                      |
| ------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------- |
| `/etc/cadenway/env/<env>.env`, written by Ansible | Public settings: `DOMAIN`, `PUBLIC_SCHEME`, `DESKTOP_SCHEME`, `DESKTOP_ENVIRONMENT`, `GHCR_OWNER`, `NATS_URL`, `REDIS_URL`, `MEILI_URL`, the ten `<NAME>_SERVICE_URL` | `compose/.env`, copied from `.env.example`   |
| `environments/<env>/versions.env`                 | `<NAME>_VERSION`                                                                                                                                                      | `compose/.env`                               |
| `environments/<env>/secrets.sops.env`             | Everything secret or specific to the environment                                                                                                                      | `compose/.env`; the token keys are generated |

The GitOps agent refuses a commit that leaves a variable unset. A definition that reads a new
variable is therefore released after the variable exists on the host: the secret merged, or
`ansible/playbooks/setup.yml` applied for a public setting.

`DESKTOP_SCHEME` is the address scheme of the desktop build of an environment: the web
application's `config.json` carries it as `desktopScheme`, and its browser sign-in page hands the
code back to `<scheme>://auth/callback`. Each build registers its own scheme so that staging and
production install side by side: `cadenway` for production (the default when the setting is
absent), `cadenway-staging` for staging and `cadenway-dev` locally. The webapp definition reads it
with that default, so a host that predates the setting keeps working.

`DESKTOP_ENVIRONMENT` names the desktop builds, `staging` or `production`, that the public site's
Download section accepts from the update feed on `updates.<domain>`: a manifest of the other builds
keeps the section's links to the latest release on GitHub. Production is the default when the
setting is absent; staging and the local stack set `staging`. The site reads the feed from the
browser, so the feed answers every origin (`Access-Control-Allow-Origin: *`); the manifest is public
and read without credentials.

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

With its deletion switch on, each of the ten services of the
[organization deletion](#organization-deletion) also calls organization-service, signed with its
own key: the issuers above, and `task-service`, `document-service`, `search-service` and
`notification-service`, whose pairs `TASK_SERVICE_`, `DOCUMENT_SERVICE_`, `SEARCH_SERVICE_` and
`NOTIFICATION_SERVICE_INTERNAL_TOKEN_*` the generator also writes.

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

The local overrides also configure Task to call Organization and Storage, Document to call Task, Search to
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
`http://s3.cadenway.localhost:<TRAEFIK_HTTP_PORT>`, signed without the port when it is 80).

### Realtime relays

The realtime gateway always relays the session, member, space, list, task and comment events through
the consumers its NATS user is granted ([messaging](messaging.md#consumers)). Four switches start the
other relays, each once the broker grants their durables, which it does in every environment:

| Variable                                 | Starts                                                                                          | Definition default | Locally | Hosted                        |
| ---------------------------------------- | ----------------------------------------------------------------------------------------------- | ------------------ | ------- | ----------------------------- |
| `REALTIME_OWNERSHIP_TRANSFERS_ENABLED`   | the ownership transfer invalidation (`organization.ownership-transferred`), which gates sockets | `false`            | `true`  | not yet (see below)           |
| `REALTIME_GIT_RELAYS_ENABLED`            | the seven Git branch, pull request, link update and checks relays (`git.links-changed`)         | `false`            | `true`  | optional                      |
| `REALTIME_PERSONAL_NOTICES_ENABLED`      | the inbox and reminder notices (`notification.created`, `reminder.due`)                         | `false`            | `true`  | optional                      |
| `REALTIME_STATUS_MESSAGE_RELAYS_ENABLED` | the status message notices (`user.status-message-changed`, `member.status-message-changed`)     | `false`            | `true`  | optional, once its needs hold |

The gateway's `deploy/compose.yaml` declares each as `${<VARIABLE>:-false}`, so a hosted environment
runs without them until it sets the variable. To enable one in an environment, once the gateway
release that has the relay runs there, add `<VARIABLE>=true` to its `secrets.sops.env` (edited with
`sops`, like any setting specific to the environment); once the agent applies that commit, Compose
recreates the gateway with it. Remove the line, or set `false`, to stop an optional relay: its
durable stays on the broker until an operator removes it.

`REALTIME_OWNERSHIP_TRANSFERS_ENABLED` stays off in staging and production for now. Its durable,
`realtime-gateway__relay-organization-ownership-transferred` (cadenway-realtime-gateway#37), is an
authorization invalidation: while the switch is on, the gateway admits sockets only if
`REALTIME_AUTHORIZATION_ADVISORIES` watches it, and the hosted list of
`compose/nats/ensure-streams.sh` does not name it yet. The broker already grants the durable;
enabling it on a host is a [later step](messaging.md#adding-the-ownership-transfer-invalidation),
taken once every environment runs a gateway release that checks its latch in the covers mode of
`@cadenway/nest-messaging` (cadenway-realtime-gateway#37, after 0.3.0): the latch subjects first,
then this switch in each environment's `secrets.sops.env`. It must be on wherever
organization-service accepts transfers of ownership ([ownership transfers](#ownership-transfers)).
The local stack, whose gateway is built from its sources, already does both.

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
only once every replica answers the paged recipient protocol, and keeps its default on a host. The
local stack runs one replica built from the sources, so it turns it on.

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

`compose/compose.local.yaml` gives the local stack the same switches, on, billing's key trusted by
identity-service, storage's key trusted by billing-service, the Identity address of billing-service,
the Billing address of storage-service and the sales mailbox `sales@cadenway.localhost`, in Mailpit.
Stripe's switches stay off, in test mode, until a workstation adds its own Stripe test keys, and
`BILLING_SEAT_DECREASE_ENABLED`, which billing-service refuses without the settlement, follows
`BILLING_STRIPE_SETTLEMENT_ENABLED`; `BILLING_NEW_FREE_LIMITS_ENABLED` and
`BILLING_SALES_REQUESTS_ENABLED` follow `BILLING_USAGE_ENABLED` the same way.
`compose/.env.example` lists them ([local feature switches](development.md#local-feature-switches)).

### Monthly usage metering

Step B15 counts, per organization and UTC calendar month, the public API calls and the automation
runs (contract Cadenway/cadenway-api-contracts#147). The API gateway publishes
`api-usage.recorded.v1` to `EVENTS` directly, with `Nats-Msg-Id`, and billing-service consumes it
and `automation.executed.v1` through two durables
([monthly counters](messaging.md#monthly-counters)).

Three switches start the step, each declared by its service with a default that keeps it off:

| Variable                                  | Read by         | Definition default | Locally | Starts                                                                     |
| ----------------------------------------- | --------------- | ------------------ | ------- | -------------------------------------------------------------------------- |
| `BILLING_AUTOMATION_RUN_METERING_ENABLED` | billing-service | `false`            | `true`  | `billing-service__count-automation-runs`                                   |
| `BILLING_API_USAGE_METERING_ENABLED`      | billing-service | `false`            | `true`  | `billing-service__count-api-usage`                                         |
| `API_USAGE_METERING_ENABLED`              | api-gateway     | `false`            | `true`  | The metering of personal API token calls and the gateway's NATS connection |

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
switch, on, and makes it wait for `nats-streams`; `compose/.env.example` lists the three switches.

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
| `BILLING_QUOTA_THRESHOLD_V2_ENABLED`            | billing-service                                        | `false`            | `true`  | The monthly crossings and the publication of `quota.threshold-reached.v2`                                                                                                    |
| `NOTIFICATION_QUOTA_ALERTS_V2_ENABLED`          | notification-service, as `QUOTA_ALERTS_V2_ENABLED`     | `false`            | `true`  | `notification-service__notify-quota-threshold-v2`, the alerts of the monthly allowances                                                                                      |
| `AUDIT_LOG_BILLING_EVENTS_ENABLED`              | organization-service                                   | `false`            | `true`  | `organization-service__record-subscription-change` and `organization-service__record-quota-threshold`, the audit entries of plan changes and seat and storage crossings (v1) |
| `AUDIT_LOG_QUOTA_V2_ENABLED`                    | organization-service                                   | `false`            | `true`  | `organization-service__record-quota-threshold-v2`, the audit entries of the monthly crossings                                                                                |
| `API_CALLS_QUOTA_ENFORCED`                      | api-gateway                                            | `false`            | `true`  | The monthly API call allowance; requires `API_USAGE_METERING_ENABLED`, or the gateway refuses to start                                                                       |
| `AUTOMATION_RUNS_QUOTA_ENFORCED`                | automation-service                                     | `false`            | `true`  | The monthly run allowance, read at `BILLING_SERVICE_URL`                                                                                                                     |
| `AUTOMATION_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS` | billing-service, beside its `api-gateway` trusted keys | empty              | set     | Billing's trust of the issuer `automation-service` for `getBillingQuotaStatusInternal`; not a switch, a key                                                                  |

automation-service reaches Billing at `BILLING_SERVICE_URL`, one of the ten `<NAME>_SERVICE_URL`
that Ansible already writes on each host, and signs with the key pair it already holds
(`AUTOMATION_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, the [internal token](#internal-token) of its calls
to Task and Notification). Billing trusts its public half, `AUTOMATION_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS`,
which every environment's secrets already hold for task-service and notification-service: a host
needs no new key. An environment that lacks the pair gets only the two
`AUTOMATION_SERVICE_INTERNAL_TOKEN_*` lines of an `internal-token-keys --print` run
([keys](#keys-of-staging-and-production)). `compose/compose.local.yaml` gives the local stack the
six switches, on, Billing's trust of the automation key and Automation's Billing address;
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

### Organization deletion

Gap B12 lets an owner delete an organization: organization-service schedules the deletion, keeps it
cancellable for 30 days, then deletes the organization for good
(Cadenway/cadenway-api-contracts#155, `@cadenway/contracts` 0.56.0). Ten services keep data of
organizations and follow the three deletion events
([organization deletion](messaging.md#organization-deletion)); each also recovers the deletions it
missed from organization-service's `GET /internal/v1/deleted-organizations`
(`listDeletedOrganizationsInternal`), signed with its own internal token key. The contract enables
the scheduling only once every one of them runs ("Rollout of the deletion",
`asyncapi/organization-service.yaml`): **every consumer switch first, `ORGANIZATION_DELETION_ENABLED`
last.** Until then the four public routes answer `404`, which the API gateway
(Cadenway/cadenway-api-gateway#72) turns into `503 upstream.unavailable` and the web application
(Cadenway/cadenway-webapp#141) shows as not available yet. The gateway has no switch of its own.

Every switch is declared by its service with a default that keeps it off; each environment's
`secrets.sops.env` (edited with `sops`) sets it to `false` before the release that reads it, and to
`true` only at its step of the [enable order](#organization-deletion-enable-order).

| Variable in `secrets.sops.env`               | Read by              | Release                                   | Also needs, before its switch                                                                                                                                      |
| -------------------------------------------- | -------------------- | ----------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `IDENTITY_ORGANIZATION_DELETION_ENABLED`     | identity-service     | Cadenway/cadenway-identity-service#50     | `ORGANIZATION_SERVICE_URL` (Ansible) and `IDENTITY_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, which its definition already requires                                      |
| `NOTIFICATION_ORGANIZATION_DELETION_ENABLED` | notification-service | Cadenway/cadenway-notification-service#50 | `NOTIFICATION_ORGANIZATION_SERVICE_URL`, `NOTIFICATION_IDENTITY_SERVICE_URL`, `NOTIFICATION_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`                                    |
| `TASK_ORGANIZATION_DELETION_ENABLED`         | task-service         | Cadenway/cadenway-task-service#70         | `ORGANIZATION_SERVICE_URL` (Ansible), `TASK_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`                                                                                    |
| `AUTOMATION_ORGANIZATION_DELETION_ENABLED`   | automation-service   | Cadenway/cadenway-automation-service#38   | `AUTOMATION_ORGANIZATION_SERVICE_URL`; its key pair already exists                                                                                                 |
| `INTEGRATION_ORGANIZATION_DELETION_ENABLED`  | integration-service  | Cadenway/cadenway-integration-service#37  | `ORGANIZATION_SERVICE_URL` (Ansible); its key pair already exists                                                                                                  |
| `STORAGE_ORGANIZATION_DELETION_ENABLED`      | storage-service      | Cadenway/cadenway-storage-service#43      | `STORAGE_ORGANIZATION_SERVICE_URL`, `STORAGE_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, and the [object storage permissions](#object-storage-permissions-of-the-erasure) |
| `DOCUMENT_ORGANIZATION_DELETION_ENABLED`     | document-service     | Cadenway/cadenway-document-service#36     | `DOCUMENT_ORGANIZATION_SERVICE_URL`, `DOCUMENT_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`                                                                                 |
| `SEARCH_ORGANIZATION_DELETION_ENABLED`       | search-service       | Cadenway/cadenway-search-service#36       | `SEARCH_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, which also turns on its `ORGANIZATION_SERVICE_URL`; Meilisearch and its authority settings                            |
| `REALTIME_ORGANIZATION_DELETION_ENABLED`     | realtime-gateway     | Cadenway/cadenway-realtime-gateway#38     | `ORGANIZATION_SERVICE_URL` (Ansible); its key pair already exists                                                                                                  |
| `BILLING_ORGANIZATION_DELETION_ENABLED`      | billing-service      | Cadenway/cadenway-billing-service#41      | `BILLING_ORGANIZATION_SERVICE_URL`, `BILLING_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`                                                                                   |
| `ORGANIZATION_DELETION_ENABLED`              | organization-service | Cadenway/cadenway-organization-service#63 | `ORGANIZATION_SEARCH_PROJECTION_CURSOR_SECRET` (the service refuses to start with the switch on without it), and the ten public keys below                         |

The service-specific addresses follow the [billing rollout](#billing-rollout): a service whose
definition reads `ORGANIZATION_SERVICE_URL` from `<NAME>_ORGANIZATION_SERVICE_URL` gets
`http://organization-service:3011` in `secrets.sops.env` at its step, like
`BILLING_ORGANIZATION_SERVICE_URL`; notification-service reads `NOTIFICATION_IDENTITY_SERVICE_URL`
the same way (`http://identity-service:3010`). The others read `ORGANIZATION_SERVICE_URL`, which
Ansible already writes on each host.

**Trust of the export.** organization-service serves `listDeletedOrganizationsInternal` whatever its
switch, to the system actor of each erasing issuer, and signs its cursor with
`SEARCH_PROJECTION_CURSOR_SECRET`, which its definition reads from
`ORGANIZATION_SEARCH_PROJECTION_CURSOR_SECRET`; without it every export read answers
`503 organization.unavailable` and no consumer recovers anything. Its definition trusts the
`api-gateway` issuer in `INTERNAL_TOKEN_TRUSTED_ISSUERS` and each other issuer through its own
public-key variable: `IDENTITY_SERVICE_`, `REALTIME_GATEWAY_`, `TASK_SERVICE_`, `SEARCH_SERVICE_`,
`NOTIFICATION_SERVICE_`, `BILLING_SERVICE_`, `STORAGE_SERVICE_`, `DOCUMENT_SERVICE_`,
`AUTOMATION_SERVICE_` and `INTEGRATION_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS`. Each must hold the public
half of the private key the consumer signs with, or its export reads are refused. An environment
that lacks a pair gets only its two lines from an `internal-token-keys --print` run
([keys](#keys-of-staging-and-production)), and keeps every existing pair. The cursor secret is a
canonical base64url 32-byte key (`openssl rand 32 | basenc --base64url | tr -d =`); it must stay the
same on every organization-service replica, and replacing it makes the consumers' saved cursors
fail once (`400`), after which they read the export from its first page again.

`compose/compose.local.yaml` gives the local stack every switch, on, the organization-service
address of document, storage, automation and integration, and organization-service's trust of
their keys; `compose/.env.example` lists the switches. A fresh local stack starts them together:
no owner schedules a deletion before the consumers run, and each consumer recovers from the export
the deletions it missed, the services of the `full` profile included when it starts later. To turn
them off, set `ORGANIZATION_DELETION_ENABLED=false` first, in `compose/.env`.

#### Object storage permissions of the erasure

storage-service erases, at the final deletion, every object under `org/<organizationId>/` and
`attachment-restore-pins/org/<organizationId>/`, the `intake/` keys and the logos
(`profile-media/`) of the organization, by prefix, and reads the versioning state of the bucket
before each erasure (Cadenway/cadenway-storage-service#43). Its object storage user therefore needs,
on the attachments bucket (`STORAGE_S3_BUCKET`), before `STORAGE_ORGANIZATION_DELETION_ENABLED`:

| Action                   | Why                                                                             |
| ------------------------ | ------------------------------------------------------------------------------- |
| `s3:ListBucket`          | Lists each prefix to erase                                                      |
| `s3:DeleteObject`        | Deletes the current objects                                                     |
| `s3:GetBucketVersioning` | Read afresh at every erasure; an unreadable state fails the step, which retries |
| `s3:ListBucketVersions`  | Lists every version and delete marker when versioning is, or was, enabled       |
| `s3:DeleteObjectVersion` | Deletes them                                                                    |

`s3:GetObjectVersion` is needed only with `S3_ERASE_TRANSIENT_VERSIONS`, which stays unset. This
repository does not manage that user yet (`terraform/` does not exist): an operator grants the
actions in the OVH Control Panel (Public Cloud, Object Storage, the user's S3 policy), scoped to the
bucket and its objects, for example:

```json
{
  "Statement": [
    {
      "Sid": "StorageOrganizationErasure",
      "Effect": "Allow",
      "Action": [
        "s3:ListBucket",
        "s3:GetBucketVersioning",
        "s3:ListBucketVersions",
        "s3:DeleteObject",
        "s3:DeleteObjectVersion"
      ],
      "Resource": ["arn:aws:s3:::<bucket>", "arn:aws:s3:::<bucket>/*"]
    }
  ]
}
```

Merge it with the actions the user already holds (the uploads and reads of the attachments), never
replace them. Locally, storage-service uses the default key of the Garage bucket, which already
lists and deletes there: storage-service's own erasure tests run against the same
`--single-node --default-bucket` setup, so the local stack needs no change.

#### Organization deletion enable order

Each step needs the previous one in the environment, on every replica.

1. **Broker, secrets and switches.** This repository's grants, applied by the agent (the broker
   restarts with the new `NATS_SERVER_CONF_SHA256`): the 28 durables of the ten consumers
   ([messaging](messaging.md#organization-deletion)). The operator adds to `secrets.sops.env`:
   the eleven switches set to `false`; `ORGANIZATION_SEARCH_PROJECTION_CURSOR_SECRET` if the
   environment lacks it; the missing key pairs among the ten readers; and the addresses
   `NOTIFICATION_ORGANIZATION_SERVICE_URL`, `NOTIFICATION_IDENTITY_SERVICE_URL`,
   `STORAGE_ORGANIZATION_SERVICE_URL`, `DOCUMENT_ORGANIZATION_SERVICE_URL`,
   `AUTOMATION_ORGANIZATION_SERVICE_URL` and `BILLING_ORGANIZATION_SERVICE_URL`. Then the
   [object storage permissions](#object-storage-permissions-of-the-erasure).
2. **Releases, switches off.** Each release of the table above runs on every replica, the
   organization-service one included (its access cut and export do not depend on its switch), and
   identity-service's, whose API token fence by `apiTokenGeneration` is always on.
3. **Consumers, one at a time, in any order.** For each of the ten, set its switch to `true` and
   check that it is ready before the next:
   - its container is healthy again after the agent recreated it (a missing variable stops it at
     start-up and names the variable);
   - each of its durables exists, created by its subscription, and has nothing pending
     ([consumer checks](messaging.md#organization-deletion-durables));
   - within its recovery interval (10 minutes, 15 for notification-service), its logs show no
     failed read of the export: no `503 organization.unavailable` (the cursor secret is missing),
     no refused internal token (organization-service does not trust its key), no connection error
     (its address is wrong).
4. **Scheduling.** Once the ten consumers are ready, set `ORGANIZATION_DELETION_ENABLED=true`. Check
   that `GET /v1/organization/deletion-impact` of an owner no longer answers `503`. No consumer
   joins after this step: a service added later goes through the same steps before it keeps data
   of organizations.

Rollback.

- **Scheduling.** Setting `ORGANIZATION_DELETION_ENABLED` to `false` stops new schedulings and
  cancellations by the owners; the deletions already scheduled are still carried out at their
  `deleteAt` by organization-service. Never roll organization-service back below
  Cadenway/cadenway-organization-service#63 while a deletion is pending or an erasure unfinished:
  turn the switch off first, wait until every pending deletion is cancelled or carried out, and run
  the check of its `src/modules/organizations/MODULE.md` ("Deletion of an organization") until it
  returns `0` and `0`. A deletion that must not wait for its date blocks the rollback: roll forward.
- **identity-service.** Once `ORGANIZATION_DELETION_ENABLED` has been on, its release with
  Cadenway/cadenway-identity-service#50 is the minimum rollback target (the API token fence): roll
  forward only.
- **search-service and realtime-gateway.** Never roll back below their deletion release while a
  deletion is pending or an erasure is unfinished (their `MODULE.md`, "Rollout").
- **billing-service.** The previous release ignores the tombstones, which must stay for the deletion
  to remain final.
- **The other consumers** document no rollback floor. Since the previous releases neither consume
  the events nor check the tombstones, treat them the same way: no rollback below the deletion
  release while a deletion is pending or an erasure unfinished.
- **A consumer switch.** Turn it off only while `ORGANIZATION_DELETION_ENABLED` is off and no
  deletion is pending: off, the service ignores the events, which wait in `EVENTS` for at most
  seven days, and the final deletions it missed are recovered once it is on again. Its durables
  stay on the broker until an operator removes them; keep the grants until no running release uses
  them.

Watch the 28 durables daily with the
[organization deletion checks](messaging.md#organization-deletion-durables), and the erasures in
each service's logs: no environment runs an alerting stack yet.

#### Git webhook receivers of a deleted organization

integration-service erases the Git data of a deleted organization and disables its receivers, but
their signing secrets live in `GIT_WEBHOOK_RECEIVERS`, in `secrets.sops.env`, which the service
cannot change. A delivery they sign is already refused. When the erasure finds receivers of the
organization still configured, it logs the warning
`Remove the receivers of an erased organization from GIT_WEBHOOK_RECEIVERS`, with the
`organizationId` and the `bindingIds`, never a secret. On that warning:

1. Open the environment's secrets with `sops edit environments/<env>/secrets.sops.env`.
2. Remove from the JSON array of `GIT_WEBHOOK_RECEIVERS` each entry whose binding id is listed,
   keeping the others unchanged, and save; commit through a pull request.
3. Once the agent applied it, the integration-service containers restart with the shorter list.
   Delete the webhooks on the Git provider side too, if the organization's owner did not.

The `git-binding` command of integration-service refuses to register a deleted organization again.

### Member last activity

The activity column of the member list (`lastActiveAt` of `openapi/public/members.yaml`,
`@cadenway/contracts` 0.58.0, Cadenway/cadenway-api-contracts#161) needs three releases: the API
gateway marks the session introspection of the requests that count (`recordActivity`,
Cadenway/cadenway-api-gateway#74), identity-service records at most one five-minute window per
membership and publishes `user.activity-recorded.v1` from its outbox
(Cadenway/cadenway-identity-service#51), and organization-service consumes it with the durable
`organization-service__project-member-activity` (Cadenway/cadenway-organization-service#65,
[messaging](messaging.md#consumers)). identity already publishes `evt.user.>`; only the consumer
is granted here.

| Variable in `secrets.sops.env`                | Read by              | Definition default | Locally | Starts                                                                                    |
| --------------------------------------------- | -------------------- | ------------------ | ------- | ----------------------------------------------------------------------------------------- |
| `ORGANIZATION_MEMBER_ACTIVITY_EVENTS_ENABLED` | organization-service | `false`            | `true`  | `organization-service__project-member-activity`, the last activity consumer               |
| `IDENTITY_MEMBER_ACTIVITY_ENABLED`            | identity-service     | `false`            | `true`  | Recording the windows of marked introspections and publishing `user.activity-recorded.v1` |

Mixed versions break nothing: a gateway without the marker records no activity, an identity-service
without the release or with its switch off ignores the marker, and an organization-service without
the release or with its switch off does not consume the event, so the column stays empty (`null`,
never recorded) until a window reaches it. Nothing earlier is recovered (the contract's "Last
activity").

Each step needs the previous one in the environment, on every replica.

1. **Broker and secrets.** This repository's grant, applied by the agent (the broker restarts with
   the new `NATS_SERVER_CONF_SHA256`). The operator adds both switches, set to `false`, to
   `secrets.sops.env`.
2. **Releases, switches off.** Deploy identity-service, organization-service and the API gateway
   releases above.
3. **Consumer.** Set `ORGANIZATION_MEMBER_ACTIVITY_EVENTS_ENABLED=true`; check that the container
   is healthy again and that the durable exists with nothing pending.
4. **Recording.** Set `IDENTITY_MEMBER_ACTIVITY_ENABLED=true`. Identity then records the windows of
   the requests the gateway marks, and the durable receives them within seconds.

Rollback: set `IDENTITY_MEMBER_ACTIVITY_ENABLED` to `false` first, so that no window is recorded,
then the organization switch once the durable has nothing pending. The durable stays on the
broker until an operator removes it, and the grant stays until no running release uses it.

### Ownership transfers

An owner can transfer the ownership of an organization to a member, who accepts or declines it.
organization-service serves the routes (`/internal/v1/organization/ownership-transfer` and
`/internal/v1/users/{userId}/ownership-transfers`) and publishes
`organization.ownership-transferred.v1` once a transfer is accepted.

| Variable                               | Read by              | Definition default | Locally | Starts                                                                                                                   |
| -------------------------------------- | -------------------- | ------------------ | ------- | ------------------------------------------------------------------------------------------------------------------------ |
| `OWNERSHIP_TRANSFERS_ENABLED`          | organization-service | `false`            | `true`  | The transfer of ownership routes; off, they answer `404`, which the gateway turns into `503 upstream.unavailable`        |
| `REALTIME_OWNERSHIP_TRANSFERS_ENABLED` | realtime-gateway     | `false`            | `true`  | `realtime-gateway__relay-organization-ownership-transferred`, an authorization invalidation ([relays](#realtime-relays)) |

organization-service turns the routes on only once identity-service, task-service and the realtime
gateway consume `organization.ownership-transferred.v1` (its `.env.example`). identity-service
(`identity-service__project-ownership-transferred`) and task-service
(`task-service__project-ownership-transferred`) do in every release that has the handler, without a
switch; the broker grants the three durables ([messaging](messaging.md#consumers)). The realtime
gateway does only with its switch, which needs its latch first.

Staging and production keep both off, absent from `secrets.sops.env`, until every environment runs
a gateway release with the covers mode of its latch check. Then, in this order:
[the latch subjects](messaging.md#adding-the-ownership-transfer-invalidation),
`REALTIME_OWNERSHIP_TRANSFERS_ENABLED=true`, and `OWNERSHIP_TRANSFERS_ENABLED=true`.

The local stack builds the gateway from its sources, which have the covers mode
(Cadenway/cadenway-realtime-gateway#37), so it turns both on. Unless `compose/.env` sets it,
`OWNERSHIP_TRANSFERS_ENABLED` follows `REALTIME_OWNERSHIP_TRANSFERS_ENABLED`: turning the
invalidation off turns the transfers off. `compose.local.yaml` gives `nats-streams` the durable in
`REALTIME_LOCAL_INVALIDATION_DURABLES`, which only the local stack sets: the latch then watches 28
subjects before the gateway starts, since the gateway waits for
`nats-streams`. A gateway checkout or image older than #37 checks the latch exactly and admits no
socket: pull and rebuild `realtime-gateway`. The latch never drops a subject in place, so turning
the switches off later leaves it watching the durable, which a covers-mode gateway accepts.

### Social sign-in

identity-service reads its OAuth sign-in providers from `SOCIAL_SIGN_IN_CONFIG`, one line of JSON:
`gatewayOrigin`, the exact public origin of the API gateway (`https://api.<domain>`;
`http://api.cadenway.localhost` on a workstation), `activeKeyVersion`, `stateKeys`, the keys that
protect the state of a sign-in in progress, and `providers`, each with its `clientId` and
`clientSecret`. The full shape is in the service's `.env.example`. Its definition declares
`SOCIAL_SIGN_IN_CONFIG: ${SOCIAL_SIGN_IN_CONFIG:-}` from the release of
Cadenway/cadenway-identity-service#52; `compose.local.yaml` passes the same variable to the local
stack, whichever staging definition it overrides.

The value holds the OAuth client secret and the state keys, so it is a secret: staging and
production keep it in `secrets.sops.env`, a workstation in `compose/.env` only. Empty or unset,
every provider stays off and the service starts as before, so the definition can be released before
the secret exists. Only GitHub is configured for now. Register the callback
`<gateway origin>/v1/auth/sign-in/federated/providers/github/callback` with the GitHub OAuth app of
each environment.

Keep it empty in staging and production until [account linking](#linked-sign-in-providers) is
deployed there: a provider sign-in only reaches an account already linked in
`federated_account_links`, and only the linking path of step B8 creates a link. The prerequisite to
set it is a staging sign-in with an account linked through that path.

Rotate a state key in two rollouts: add the new key to `stateKeys` on every replica while
`activeKeyVersion` still names the old one, then make the new key active in a second rollout. Keep
both keys through the longest sign-in flow lifetime and any rollback window.

### Linked sign-in providers

Step B8 lets a signed-in person link a sign-in provider to the account, list the links and remove
one, from the security section of the account in the web application
(Cadenway/cadenway-webapp#146). The API gateway serves the routes and starts the link flow
(Cadenway/cadenway-api-gateway#76); the provider returns through the sign-in callback, and the
gateway then sends the browser to the link continuation of the web application. identity-service
records the link in `federated_account_links` and publishes `user.sign-in-provider-linked.v1` or
`user.sign-in-provider-unlinked.v1` (Cadenway/cadenway-identity-service#53, follow-up #54), which
notification-service turns into a security e-mail (Cadenway/cadenway-notification-service#52,
[messaging](messaging.md#consumers)). identity already publishes `evt.user.>`; only the two
consumers are granted here.

| Variable                                       | Read by                                                    | Definition default | Locally                                                                     | Starts                                                                                                                                                          |
| ---------------------------------------------- | ---------------------------------------------------------- | ------------------ | --------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `FEDERATED_CONTINUATION_URL`                   | API gateway                                                | empty              | `http://app.cadenway.localhost/auth/federated/continue`                     | Where the browser lands after a provider sign-in; empty, the gateway starts and completes no federated flow                                                     |
| `FEDERATED_LINK_CONTINUATION_URL`              | API gateway                                                | empty              | `http://app.cadenway.localhost/account/security/sign-in-providers/continue` | Where the browser lands after linking a provider; empty, the link start answers `503 upstream.unavailable` before any flow exists                               |
| `NOTIFICATION_SIGN_IN_PROVIDER_EMAILS_ENABLED` | notification-service, as `SIGN_IN_PROVIDER_EMAILS_ENABLED` | `false`            | `true`                                                                      | `notification-service__request-sign-in-provider-linked-email` and `notification-service__request-sign-in-provider-unlinked-email`, the security e-mail durables |

The gateway validates both URLs at start-up: each must be exactly `<web application origin><path>`,
on an origin of `ALLOWED_ORIGINS`, over HTTPS (HTTP only on a loopback or `.localhost` host),
with no query or trailing slash. The link one is optional, but once set it requires
`FEDERATED_CONTINUATION_URL` on the same origin, since a link flow returns through the sign-in
callback; otherwise the gateway refuses to start. In staging and production they are
`https://app.<domain>/auth/federated/continue` and
`https://app.<domain>/account/security/sign-in-providers/continue`, the `app.` host of
`ALLOWED_ORIGINS`. Neither is a secret, but both are specific to the environment, so they go in
`secrets.sops.env` beside the switches. The gateway definition declares both with an empty default
from the release of #76, so it can be released before they exist. Locally `.env.example` builds
both from `PUBLIC_SCHEME` and `DOMAIN`, like the web application's origin in `ALLOWED_ORIGINS`, so
they stay on an allowed origin when a workstation changes either. That origin carries no Traefik
port, so a second stack on another port cannot complete a provider sign-in or a link
([development](development.md#local-setup)). When `FEDERATED_CONTINUATION_URL` is unset, the local
Compose override builds it from the same origin. An explicit empty value disables provider sign-in,
and then `FEDERATED_LINK_CONTINUATION_URL` and `FEDERATED_REAUTHENTICATION_CONTINUATION_URL`
([SSO re-authentication](#sso-re-authentication)) must be emptied too, since each requires the
sign-in continuation and a fresh copy of `.env.example` sets both: the gateway otherwise refuses
to start. When `FEDERATED_LINK_CONTINUATION_URL` is unset or empty, linking answers 503.

identity-service reads no new variable: the providers come from `SOCIAL_SIGN_IN_CONFIG`
([social sign-in](#social-sign-in)). Its migrations `0016_sign_in_provider_links` and, from #54,
`0017_sign_in_provider_client_id` only expand the schema and run in the one-off migration container
like any other; `src/migrate.ts` builds the unique index of one active link per account and provider
concurrently after `0016` commits.

notification-service sends these e-mails through its own pg-boss queue,
`email.send-sign-in-provider` (five attempts, as `email.send-security`), whose failed jobs move to
`email.send-sign-in-provider.dead-letter`; its migrator provisions both. Every replica logs the
count of a non-empty dead-letter queue as an error: watch that one with the other security
e-mails.

Each step needs the previous one in the environment, on every replica.

1. **Broker.** This repository's grant, applied by the agent (the broker restarts with the new
   `NATS_SERVER_CONF_SHA256`). The operator adds
   `NOTIFICATION_SIGN_IN_PROVIDER_EMAILS_ENABLED=false` to `secrets.sops.env`.
2. **Releases.** Deploy the identity-service release with #53 (and #54 once merged; its migrations
   run first), the notification-service release with #52, and the API gateway release with #76,
   the continuation URLs still empty.
3. **E-mails.** Set `NOTIFICATION_SIGN_IN_PROVIDER_EMAILS_ENABLED=true`; check that the container is
   healthy again and that both durables exist with nothing pending. Their consumers start with new
   events, so this comes before anyone can link a provider.
4. **Web application.** Deploy the web application release with #146, which serves both
   continuation routes.
5. **Continuations.** Set `FEDERATED_CONTINUATION_URL` and `FEDERATED_LINK_CONTINUATION_URL`
   together, to the values above.
6. **Providers.** Set `SOCIAL_SIGN_IN_CONFIG` ([social sign-in](#social-sign-in)), in staging first:
   link a GitHub account from the security section, check the linked e-mail, sign out and sign in
   with GitHub, then unlink and check the unlinked e-mail. Production follows once staging passes.

Rollback: empty `FEDERATED_LINK_CONTINUATION_URL` first, so that no link flow starts (a flow
started before goes to the sign-in continuation, which refuses it). Only linking is gated: removing
a link stays available and still publishes `user.sign-in-provider-unlinked.v1`.

To roll back notification-service without losing a notice:

1. Check that both durables have nothing pending, in the `nats-streams` container as `admin`
   ([watching the consumers](messaging.md#watching-the-consumers)): both counts read 0.

   ```bash
   for durable in notification-service__request-sign-in-provider-linked-email \
     notification-service__request-sign-in-provider-unlinked-email; do
     docker compose exec -T nats-streams sh -c 'nats consumer info EVENTS "$1" --json | jq -r \
       "[.name, .num_pending, .num_ack_pending] | @tsv"' - "$durable"
   done
   ```

2. Set `NOTIFICATION_SIGN_IN_PROVIDER_EMAILS_ENABLED=false`, then wait until this query, run as the
   migrator role of notification-service, returns 0:

   ```sql
   select count(*) from pgboss.job
    where name = 'email.send-sign-in-provider' and state in ('created', 'retry', 'active');
   ```

3. Deploy the older notification-service release.

With the switch off, or on a release without it, notification-service registers neither consumer
and deletes neither: `@cadenway/nest-messaging` never deletes a consumer, so both durables keep
their position, and the events published meanwhile, removals included, wait on them. A release
with the switch on consumes them when it runs again. `EVENTS` keeps them 7 days, or less once it
reaches 1 GiB ([streams](messaging.md#streams)), but notification-service sends a security notice
only within a day of its event and skips it after. Turn the switch back on, on a release that
knows these events, within a day of the first event published after it went off.

A rollback that lasts longer loses the notices of the events older than a day: no release before
#52 can send them, whatever its switch. Accept and record the loss: before turning the switch back
on, note `num_pending` of both durables, then read the skipped deliveries in
`security_email_deliveries` of notification-service. The durables stay on the broker until an
operator removes them, and the grants stay until no running release uses them.

### SSO re-authentication

An account that signs in only through the company SSO of its organization (SAML) confirms its
identity at the identity provider before a sensitive action, instead of by e-mail code.
identity-service starts and finishes the flow (Cadenway/cadenway-identity-service#61 and #63, its
migration `0021` only expands the schema) and answers the shared SAML callback with a receipt whose
`purpose` is `reauthentication`. The API gateway serves `POST /v1/auth/reauthentication/sso` and
`POST /v1/auth/reauthentication/sso/finish` and sends such a receipt to the re-authentication
continuation of the web application (Cadenway/cadenway-api-gateway#90). No broker grant is needed.

| Variable                                      | Read by          | Definition default | Locally                                                                                   | Starts                                                                                                                                                     |
| --------------------------------------------- | ---------------- | ------------------ | ----------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `FEDERATED_REAUTHENTICATION_CONTINUATION_URL` | API gateway      | empty              | empty; `.env.example` sets `http://app.cadenway.localhost/auth/reauthentication/continue` | Where the browser lands after re-authenticating at the SSO; empty, the start answers `503 upstream.unavailable` and a re-authentication receipt is refused |
| `IDENTITY_SSO_REAUTHENTICATION_ENABLED`       | identity-service | `false`            | `false`                                                                                   | Offers the `sso` method to SSO-only accounts in `auth.reauthentication-required`; off, they keep the e-mail methods                                        |

The gateway validates the URL at start-up like the other continuations
([linked sign-in providers](#linked-sign-in-providers)): exactly
`<web application origin>/auth/reauthentication/continue`, and, once set, on the origin of
`FEDERATED_CONTINUATION_URL`, which must be set too, or the gateway refuses to start. In staging and
production it is `https://app.<domain>/auth/reauthentication/continue`. The operator provides it, and
the switch, in `secrets.sops.env` beside the other continuations: the gateway and identity-service
definitions their deploy workflows copy declare both with an empty or `false` default, so either
release can ship before the values exist. Locally `.env.example` builds the URL from
`PUBLIC_SCHEME` and `DOMAIN`, so a fresh `compose/.env` copy sets it beside
`FEDERATED_CONTINUATION_URL`. `compose.local.yaml` defaults it to empty, unlike the sign-in
continuation: a `compose/.env` that sets `FEDERATED_CONTINUATION_URL=` (federated sign-in off) and
has no line for this one would otherwise get a re-authentication continuation without the sign-in
one, and the gateway would refuse to start. A workstation whose `compose/.env` predates the line
therefore keeps SSO re-authentication off until it adds the line. A fresh copy sets the line, so
emptying `FEDERATED_CONTINUATION_URL` there means emptying this variable too
([linked sign-in providers](#linked-sign-in-providers)). To turn it on locally, set both
`FEDERATED_REAUTHENTICATION_CONTINUATION_URL` (the value of `.env.example`, with
`FEDERATED_CONTINUATION_URL` set) and `IDENTITY_SSO_REAUTHENTICATION_ENABLED=true` in
`compose/.env`. Like the other continuations it carries no Traefik port, since it must share the
origin of the sign-in continuation and of `ALLOWED_ORIGINS`. The local switch stays off until the
web application serves the continuation.

Each step needs the previous one in the environment, on every replica.

1. **Releases.** Deploy the identity-service release with #61 and #63 (its migration runs first),
   the switch still `false`, and the API gateway release with #90 on every instance that serves the
   SAML callback: a gateway that predates it would read a re-authentication receipt as a sign-in.
2. **Web application.** Deploy the web application release that serves
   `/auth/reauthentication/continue`.
3. **Continuation.** Set `FEDERATED_REAUTHENTICATION_CONTINUATION_URL` to the value above.
4. **Switch.** Set `IDENTITY_SSO_REAUTHENTICATION_ENABLED=true`, in staging first: with an SSO-only
   account, start a sensitive action, confirm at the identity provider and check that the action
   completes. Production follows once staging passes.

Rollback: set the switch to `false` on every identity-service replica first. Once the last replica
has it off, wait at least 15 minutes (the flow lifetime of 10 minutes, then the callback and receipt
windows of 2 minutes each) before rolling the gateway or identity-service back, or emptying the
continuation, so that no re-authentication in flight reaches a release that cannot finish it.

### Onboarding import

Step B18 imports Trello, Jira and CSV exports into a space (`openapi/public/imports.yaml`,
`@cadenway/contracts` 0.59.0). The web application has the API gateway reserve an upload at
task-service and then storage-service sign a form for the file
(Cadenway/cadenway-api-gateway#75); the browser posts the file to the object storage under
`import-sources/staging/`; task-service's jobs read it through storage-service, which copies it
once to `import-sources/stored/`, and delete it when the import ends
(Cadenway/cadenway-task-service#72, Cadenway/cadenway-storage-service#44). storage-service erases
what is left at the latest 48 hours after the transfer expired.

| Variable in `secrets.sops.env`            | Read by         | Definition default | Locally | Starts                                                                                                                      |
| ----------------------------------------- | --------------- | ------------------ | ------- | --------------------------------------------------------------------------------------------------------------------------- |
| `STORAGE_IMPORTS_ENABLED`                 | storage-service | `false`            | `true`  | The signing, read and deletion of the import sources; off, the three routes answer `503 storage.unavailable`                |
| `TASK_IMPORTS_ENABLED`                    | task-service    | `false`            | `true`  | The import routes; off, they answer `404 http.not-found`, which the gateway turns into `503 upstream.unavailable`           |
| `TASK_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS` | storage-service | empty              | set     | Storage's trust of the issuer `task-service` for the read and deletion; not a switch, a key, required by its switch         |
| `TASK_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK` | task-service    | empty              | set     | The key task-service signs those calls with, the one of its [organization deletion](#organization-deletion) calls; a secret |

task-service reaches storage-service at `STORAGE_SERVICE_URL`, one of the ten `<NAME>_SERVICE_URL`
that Ansible already writes on each host, and its start-up refuses `TASK_IMPORTS_ENABLED` without
it or without its private key. storage-service's start-up refuses `STORAGE_IMPORTS_ENABLED` without
object storage or without the `task-service` issuer, which its definition takes from
`TASK_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS` beside the `api-gateway` keys of
`INTERNAL_TOKEN_TRUSTED_ISSUERS`. Both already trust the `api-gateway` issuer, whose user actor
reserves and signs: the gateway has no switch and reads no new variable. No NATS grant changes. The
job queues, `storage.clean-import-sources` and task-service's `task.analyze-import`,
`task.run-import`, `task.delete-import-source` and `task.reconcile-imports`, are provisioned by each
service's migrator.

#### Object storage permissions of the import sources

The first signing of each storage-service process reads the versioning state of the bucket and, on
a versioned bucket, lists the versions under `import-sources/`; until that succeeds, every signing
answers `503 storage.unavailable`, and a failure is not cached. Its object storage user therefore
needs, on the attachments bucket (`STORAGE_S3_BUCKET`), before its release is deployed (below):

| Action                   | On                 | Why                                                                               |
| ------------------------ | ------------------ | --------------------------------------------------------------------------------- |
| `s3:PutObject`           | `import-sources/*` | The browser's signed form writes the staged file; the copy writes the stored one  |
| `s3:GetObject`           | `import-sources/*` | Inspects the staged file, copies it and streams the stored one to task-service    |
| `s3:DeleteObject`        | `import-sources/*` | Erases both keys when the import ends, at the latest after 48 hours               |
| `s3:ListBucket`          | the bucket         | Lists the prefixes of an organization to erase                                    |
| `s3:GetBucketVersioning` | the bucket         | Checked by the first signing of each process                                      |
| `s3:GetObjectVersion`    | `import-sources/*` | On a versioned bucket only: copies exactly the inspected version                  |
| `s3:ListBucketVersions`  | the bucket         | On a versioned bucket only: checked by the first signing, then lists the versions |
| `s3:DeleteObjectVersion` | `import-sources/*` | On a versioned bucket only: erases every version for good                         |

As for the [erasure](#object-storage-permissions-of-the-erasure), an operator grants them in the
OVH Control Panel (Public Cloud, Object Storage, the user's S3 policy), merged with the actions the
user already holds, never replacing them, for example:

```json
{
  "Statement": [
    {
      "Sid": "StorageImportSourceObjects",
      "Effect": "Allow",
      "Action": [
        "s3:PutObject",
        "s3:GetObject",
        "s3:DeleteObject",
        "s3:GetObjectVersion",
        "s3:DeleteObjectVersion"
      ],
      "Resource": ["arn:aws:s3:::<bucket>/import-sources/*"]
    },
    {
      "Sid": "StorageImportSourceBucket",
      "Effect": "Allow",
      "Action": ["s3:ListBucket", "s3:GetBucketVersioning", "s3:ListBucketVersions"],
      "Resource": ["arn:aws:s3:::<bucket>"]
    }
  ]
}
```

The three version actions may be left out of an unversioned bucket, but they cost nothing and keep
imports working if versioning is ever enabled.

Grant them before the storage-service release is deployed, not only before its switch: from that
release on, the cleanup job of the import sources runs every minute whatever
`STORAGE_IMPORTS_ENABLED` says, and the `intake-objects` phase of the
[organization erasure](#organization-deletion) lists and deletes an organization's import sources,
reading the bucket's versioning state first. Without the grants, an erasure fails that step and
retries it until they exist. Then check them with the storage user's own credentials, from an
operator's shell, never written to a file of this repository (AWS CLI v2; `<endpoint>`, `<region>`
and `<bucket>` are the environment's `STORAGE_S3_ENDPOINT`, `STORAGE_S3_REGION` and
`STORAGE_S3_BUCKET`):

```bash
s3() { aws --endpoint-url <endpoint> --region <region> s3api "$@"; }
s3 get-bucket-versioning --bucket <bucket>    # no error; note the status
s3 list-objects-v2 --bucket <bucket> --prefix import-sources/ --max-keys 1
printf 'probe' >probe.txt
s3 put-object --bucket <bucket> --key import-sources/ops-check/probe --body probe.txt
s3 copy-object --bucket <bucket> --key import-sources/ops-check/copy \
  --copy-source <bucket>/import-sources/ops-check/probe
s3 get-object --bucket <bucket> --key import-sources/ops-check/copy probe-copy.txt
s3 delete-object --bucket <bucket> --key import-sources/ops-check/probe
s3 delete-object --bucket <bucket> --key import-sources/ops-check/copy
rm probe.txt probe-copy.txt
```

On a versioned bucket (status `Enabled` or `Suspended`), storage-service reads and copies one exact
version and erases every version, so also check those actions on the probe's own version:

```bash
printf 'probe' >probe.txt
version=$(s3 put-object --bucket <bucket> --key import-sources/ops-check/probe --body probe.txt \
  --query VersionId --output text)
s3 get-object --bucket <bucket> --key import-sources/ops-check/probe --version-id "$version" \
  probe-version.txt
s3 copy-object --bucket <bucket> --key import-sources/ops-check/copy \
  --copy-source "<bucket>/import-sources/ops-check/probe?versionId=$version"
s3 list-object-versions --bucket <bucket> --prefix import-sources/ops-check/ \
  --query '{versions: Versions[].[Key, VersionId], markers: DeleteMarkers[].[Key, VersionId]}'
# Then, for each key and version id listed above, versions and delete markers alike:
s3 delete-object --bucket <bucket> --key <key> --version-id <version id>
# Finally, the listing shows no version and no marker left:
s3 list-object-versions --bucket <bucket> --prefix import-sources/ops-check/
rm probe.txt probe-version.txt
```

Every command of both blocks must succeed before the release is deployed; an `AccessDenied` names
the action still missing, and a version left behind means `s3:DeleteObjectVersion` is.

The browser posts the file to `STORAGE_S3_PUBLIC_ENDPOINT` from the web application's origin, a
signed form like an attachment upload: the bucket needs a CORS rule allowing `POST` from
`https://app.<domain>`, the one attachment uploads already need. This repository does not manage
the bucket's CORS: check it in the OVH Control Panel if attachment uploads were never tried in the
environment.

Locally, storage-service uses the default key of the Garage bucket, which reads, writes and owns it
(`RWO`), so it signs, copies, lists and deletes under `import-sources/`; Garage never enables
versioning (`GetBucketVersioning` answers without a status), so the version actions, which it does
not implement, are never called. Garage has no command for the CORS of a bucket: the local Traefik
answers it for `http://app.cadenway.localhost`, with or without the `TRAEFIK_HTTP_PORT` of the
stack (`garage-cors` in `compose/compose.local.yaml`). `STORAGE_S3_PUBLIC_ENDPOINT` of
`compose/.env.example` carries that port too, so a second stack on another port signs URLs that
reach its own Garage; the S3 client drops the default port 80 from what it signs.

#### Onboarding import enable order

Each step needs the previous one in the environment, on every replica.

1. **Secrets and switches.** The operator adds both switches, set to `false`, to `secrets.sops.env`
   (edited with `sops`). The environment's secrets already hold the task-service key pair if its
   [organization deletion](#organization-deletion-enable-order) step 1 ran; otherwise add only the
   two `TASK_SERVICE_INTERNAL_TOKEN_*` lines of an `internal-token-keys --print` run
   ([keys](#keys-of-staging-and-production)) and keep every existing pair.
2. **Object storage, before any release.** The
   [permissions](#object-storage-permissions-of-the-import-sources) above are applied to the storage
   user in OVH, and the bucket's CORS rule allows the web application. Run the checks of that
   section with the storage user's credentials; go on only once every command succeeded. The
   storage-service release starts the cleanup and the erasure of the import sources whatever its
   switch.
3. **Releases, switches off.** The storage-service release with Cadenway/cadenway-storage-service#44
   (migration `0012_import_sources`), the task-service release with Cadenway/cadenway-task-service#72
   (migrations 0029 and 0030) and the api-gateway release with Cadenway/cadenway-api-gateway#75 run
   everywhere, each container healthy again once the agent applied it.
4. **Storage serves.** Set `STORAGE_IMPORTS_ENABLED=true`. Check that the container is healthy again
   after the agent recreated it: a missing object storage group or task-service key stops it at
   start-up and names the variable.
5. **Task serves.** Set `TASK_IMPORTS_ENABLED=true`, and check its container the same way. Never
   before step 4: an import created meanwhile could not be uploaded, and its jobs could not read it.
6. **Web application.** The release with the import step. It needs both switches: until then the
   gateway answers `503 upstream.unavailable` (task-service off) or `503 storage.unavailable`
   (storage-service off, or its permission check failing). Once on, `POST /v1/import-uploads`
   answers `201`; a `503 storage.unavailable` there points at the permissions of step 2, and a
   transfer the browser cannot read at the bucket's CORS.

Rollback.

- **Switches.** Turn `TASK_IMPORTS_ENABLED` off first: its routes answer `404` again, while its
  workers stay registered and finish the analyses and runs already started. Turn
  `STORAGE_IMPORTS_ENABLED` off only once those ended (a phase times out after 10 minutes, which
  `task.reconcile-imports` settles every five): off, storage answers their reads and deletions
  `503`. An import left analyzed but not started expires after 24 hours; whatever task-service
  could not delete, the cleanup of the import sources erases within 48 hours of the transfer, since
  it keeps running whatever the switch.
- **storage-service.** Migration `0012_import_sources` only adds tables; the previous release ignores
  them and stays a rollback target. Drop them only once no release reads them. After a re-upgrade,
  the start-up fences any organization deleted in between.
- **task-service.** Migrations 0029 and 0030 only add tables and indexes; the previous release
  ignores them and stays a rollback target.
- **api-gateway.** No state: rolling it back removes the public routes.

`compose/compose.local.yaml` gives the local stack both switches, on, storage-service's trust of
the task-service key and task-service's Storage address; `compose/.env.example` lists the switches.
The import step needs the `full` profile, which starts storage-service and Garage.

## Secrets

Besides those of the [database](database.md#variables) and of the
[broker](messaging.md#secrets), `secrets.sops.env` of each environment holds:

| Variable                                                                                                                                                                                                                                                                                     | Used by                                                                                                                                                                                                              |
| -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `API_GATEWAY_INTERNAL_TOKEN_PRIVATE_JWK`, `REALTIME_GATEWAY_INTERNAL_TOKEN_PRIVATE_JWK`, `IDENTITY_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, `ORGANIZATION_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, `AUTOMATION_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, `INTEGRATION_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK` | the issuer named by the variable                                                                                                                                                                                     |
| `API_GATEWAY_INTERNAL_TOKEN_PUBLIC_JWKS`, `REALTIME_GATEWAY_INTERNAL_TOKEN_PUBLIC_JWKS`, `IDENTITY_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS`, `ORGANIZATION_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS`, `AUTOMATION_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS`, `INTEGRATION_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS` | the services that trust it                                                                                                                                                                                           |
| `IDENTITY_PASSWORD_PEPPER`                                                                                                                                                                                                                                                                   | identity-service                                                                                                                                                                                                     |
| `SOCIAL_SIGN_IN_CONFIG`                                                                                                                                                                                                                                                                      | identity-service: its OAuth client secrets and state keys ([social sign-in](#social-sign-in))                                                                                                                        |
| `SMTP_HOST`, `SMTP_PORT`, `SMTP_USER`, `SMTP_PASSWORD`, `MAIL_FROM`                                                                                                                                                                                                                          | notification-service                                                                                                                                                                                                 |
| `STORAGE_S3_ENDPOINT`, `STORAGE_S3_PUBLIC_ENDPOINT`, `STORAGE_S3_REGION`, `STORAGE_S3_BUCKET`, `STORAGE_S3_ACCESS_KEY_ID`, `STORAGE_S3_SECRET_ACCESS_KEY`, `STORAGE_S3_FORCE_PATH_STYLE`                                                                                                     | storage-service                                                                                                                                                                                                      |
| `BILLING_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, `BILLING_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS`                                                                                                                                                                                                   | billing-service, and the services that trust it ([billing rollout](#billing-rollout))                                                                                                                                |
| `STORAGE_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK`, `STORAGE_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS`                                                                                                                                                                                                   | storage-service, and billing-service, which trusts it ([billing rollout](#billing-rollout))                                                                                                                          |
| `STORAGE_ENTITLEMENT_RECONCILIATION_ENABLED`, `STORAGE_BILLING_SERVICE_URL`                                                                                                                                                                                                                  | storage-service, at step 4 of the [enable order](#enable-order)                                                                                                                                                      |
| `BILLING_STRIPE_API_KEY`, `BILLING_STRIPE_WEBHOOK_SECRETS`, `BILLING_STRIPE_INVOICE_CURSOR_KEY`, and the billing switches and settings of its step                                                                                                                                           | billing-service ([billing rollout](#billing-rollout))                                                                                                                                                                |
| `SALES_CONTACT_EMAIL`                                                                                                                                                                                                                                                                        | notification-service, at step 3 of the [enable order](#enable-order)                                                                                                                                                 |
| `BILLING_API_USAGE_METERING_ENABLED`, `BILLING_AUTOMATION_RUN_METERING_ENABLED`, `API_USAGE_METERING_ENABLED`                                                                                                                                                                                | billing-service and api-gateway ([usage metering](#monthly-usage-metering))                                                                                                                                          |
| `BILLING_QUOTA_THRESHOLD_V2_ENABLED`, `NOTIFICATION_QUOTA_ALERTS_V2_ENABLED`, `AUDIT_LOG_BILLING_EVENTS_ENABLED`, `AUDIT_LOG_QUOTA_V2_ENABLED`, `API_CALLS_QUOTA_ENFORCED`, `AUTOMATION_RUNS_QUOTA_ENFORCED`                                                                                 | billing-service, notification-service, organization-service, api-gateway and automation-service ([quota enforcement](#quota-enforcement-and-alerts))                                                                 |
| The eleven `…ORGANIZATION_DELETION_ENABLED` switches, `ORGANIZATION_SEARCH_PROJECTION_CURSOR_SECRET`                                                                                                                                                                                         | the ten consumers and organization-service ([organization deletion](#organization-deletion))                                                                                                                         |
| `NOTIFICATION_ORGANIZATION_SERVICE_URL`, `NOTIFICATION_IDENTITY_SERVICE_URL`, `STORAGE_ORGANIZATION_SERVICE_URL`, `DOCUMENT_ORGANIZATION_SERVICE_URL`, `AUTOMATION_ORGANIZATION_SERVICE_URL`                                                                                                 | the same consumers, at their step of the [enable order](#organization-deletion-enable-order)                                                                                                                         |
| `TASK_SERVICE_INTERNAL_TOKEN_*`, `DOCUMENT_SERVICE_INTERNAL_TOKEN_*`, `SEARCH_SERVICE_INTERNAL_TOKEN_*`, `NOTIFICATION_SERVICE_INTERNAL_TOKEN_*`                                                                                                                                             | the issuer, and organization-service, which trusts it for the export of the deleted organizations; storage-service also trusts the task-service key for the import sources ([onboarding import](#onboarding-import)) |
| `STORAGE_IMPORTS_ENABLED`, `TASK_IMPORTS_ENABLED`                                                                                                                                                                                                                                            | storage-service and task-service ([onboarding import](#onboarding-import))                                                                                                                                           |
| `ORGANIZATION_INVITATION_LINK_SECRET`                                                                                                                                                                                                                                                        | organization-service, as `INVITATION_LINK_SECRET`: the key of the invitation link tokens, a canonical base64url 32-byte key shared by its replicas; empty, the invitation link routes are not served                 |
| `GIT_WEBHOOK_RECEIVERS`                                                                                                                                                                                                                                                                      | integration-service: the signing secrets of its Git webhook receivers ([deleted organizations](#git-webhook-receivers-of-a-deleted-organization))                                                                    |

The public keys are not secret; they sit with the private ones so that an environment's keys are
edited in one place. JSON values need no quoting in the file: the agent writes each value between
single quotes, and a JSON Web Key contains none.

## Checks

`compose/tests/service-wiring.sh` generates keys in a temporary folder, checks that they sign and
verify, and checks the environment Compose builds for each backend; CI runs it on every pull
request.
