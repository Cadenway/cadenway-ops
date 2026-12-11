# Environments

Each folder is the desired state of one environment, applied by the GitOps agent of the host that
runs it (see [deployment](../docs/deployment.md)).

| File               | Written by                                    | Holds                                                                          |
| ------------------ | --------------------------------------------- | ------------------------------------------------------------------------------ |
| `services/`        | the deploy workflow of each service (bot)     | the definitions this environment runs; local development runs the staging ones |
| `versions.env`     | the deploy workflow of each service (bot)     | `<DEPLOYABLE>_VERSION=1.4.0`, one per line                                     |
| `secrets.sops.env` | an operator, with `sops`                      | the secrets below, encrypted with SOPS and age                                 |
| `desktop/`         | the Deploy workflow of cadenway-desktop (bot) | `update.json`, the update feed served on `updates.<domain>`                    |

A deployable without a line in `versions.env` is not started. Nobody edits `versions.env` or
`services/` by hand, not even to roll back: the definitions pin the image digest, so only the
service's Deploy workflow (`workflow_dispatch` with the older version) changes what a host runs.

`desktop/update.json` is the same for the desktop application: its Deploy workflow writes the
version, the notes and, per platform, the address and signature of the installer published on the
GitHub release. The agent checks that it is one JSON object with a SemVer 2.0.0 `version`, an
optional RFC 3339 `pub_date` that exists (no 31 February, no leap second, at most 9 decimals),
optional string `notes` and, for each platform, an `https://` installer address whose host is a
domain name (its last label neither a decimal nor a hexadecimal number such as `0x1`, which the
updater reads as an IPv4 address and refuses), with a port up to 65535 if any, and a signature. The
updater parses every platform's entry before it picks its own, so one bad field would fail the
update check everywhere: any other file is refused for its commit, said once, and the feed keeps
offering the previous one, while the backends of the commit, a rollback included, apply as usual. It
publishes the file of a commit, with the feed's nginx configuration (named by its SHA-256), only
once that commit is recorded as applied, into `/opt/cadenway/published/<env>/`, which
`compose/updates.yaml` serves as a Compose project of its own; a commit that fails or is being
retried never offers its version.
Until the first deploy the file is absent and the feed answers 204, which the application reads as
no update.

Rolling back is a Deploy of the older version. The desktop application installs the version the
feed offers whenever it differs from its own, lower included (its updater does not keep Tauri's
default "newer only" comparison), so installed applications go back too. A release of the
application without that comparison only stops being offered: the applications that installed it
stay on it until a higher version ships.

The public settings of an environment (domain, scheme, image owner) are not here: Ansible writes
them on the host from `ansible/inventory/group_vars/cadenway.yml`.

## Secrets

`secrets.sops.env` is a dotenv file encrypted value by value. It holds:

| Variable                                                                           | Used by                                                                                 |
| ---------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------- |
| `POSTGRES_PASSWORD`                                                                | PostgreSQL superuser                                                                    |
| `<NAME>_DB_MIGRATOR_PASSWORD`, `<NAME>_DB_APP_PASSWORD`, per service database      | `compose/postgres/init`: the two roles of the service ([database](../docs/database.md)) |
| `<NAME>_SERVICE_DATABASE_URL`, with the password of `<service>_app`                | each service, as `DATABASE_URL`                                                         |
| `<NAME>_SERVICE_MIGRATION_DATABASE_URL`, with the password of `<service>_migrator` | the migrations of each service, as `MIGRATION_DATABASE_URL`                             |
| `MEILI_MASTER_KEY`                                                                 | Meilisearch and search-service                                                          |
| `ALERT_WEBHOOK_URL` (optional, Slack-compatible)                                   | the agent's notifications                                                               |
| `GHCR_PULL_USER`, `GHCR_PULL_TOKEN` (optional, `read:packages`)                    | the agent, for private images                                                           |
| `BACKUP_S3_ENDPOINT`, `BACKUP_S3_REGION`, `BACKUP_S3_BUCKET`                       | the nightly backup                                                                      |
| `BACKUP_S3_ACCESS_KEY_ID`, `BACKUP_S3_SECRET_ACCESS_KEY`                           | the nightly backup                                                                      |

Values are taken literally; a value cannot contain a single quote (`'`).

The message broker adds `NATS_ADMIN_PASSWORD` and one `<NAME>_NATS_PASSWORD` per backend, with their
own constraint on the values: see [messaging](../docs/messaging.md#secrets).

The stack variables match [`compose/.env.example`](../compose/.env.example), which holds the local
values.

The keys of the internal token, the outgoing e-mail and the object storage of the attachments add
the secrets listed in [environment of the backends](../docs/service-environment.md#secrets).

## Registry access

The images on GHCR are private: the agent logs in with `GHCR_PULL_USER` and `GHCR_PULL_TOKEN` before
pulling, with a Docker configuration kept in `/run` for the run only. Without them it pulls
anonymously, which works only for public images.

1. Create a personal access token **(classic)** with the `read:packages` scope only: GitHub Packages
   does not accept fine-grained tokens for the container registry. Prefer an account used only for
   this, member of the organization with read access to the packages, over a personal account; set
   an expiry and note the date to rotate it.
2. Put it in the secrets of each environment the host runs:

   ```bash
   sops edit environments/staging/secrets.sops.env    # GHCR_PULL_USER=<login>, GHCR_PULL_TOKEN=<token>
   sops edit environments/prod/secrets.sops.env
   ```

3. Merge: the agent uses it on its next run. A login failure is reported as transient and retried.

Making the packages public instead (package settings, Danger Zone) removes the need for a token.

## SOPS recipients

Only the hosts that run an environment, and the operators, can decrypt it. Create `.sops.yaml` at
the repository root once the age recipients are known (the setup playbook prints each host's):

```yaml
creation_rules:
  - path_regex: environments/staging/secrets\.sops\.env$
    age: >-
      age1<staging host>,
      age1<operator>
  - path_regex: environments/prod/secrets\.sops\.env$
    age: >-
      age1<production host>,
      age1<operator>
```

When staging and production share one VPS, the same host recipient appears in both rules. Then:

```bash
sops edit environments/staging/secrets.sops.env
sops updatekeys environments/prod/secrets.sops.env
```

`sops updatekeys` re-encrypts a file after a recipient is added or removed, for example when a host
is replaced.
