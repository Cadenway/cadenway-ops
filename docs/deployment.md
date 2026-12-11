# Deployment and operations

[Documentation index](README.md) · [Architecture](architecture.md) · [Environments](../environments/README.md)

## Release and deployment are separate

A release only builds and publishes an image; it deploys nothing. Deploying a released version, to
staging or to production, is always a manual decision.

1. A pull request merged on a service's `main` updates its release pull request (release-please).
2. Merging the release pull request tags `vX.Y.Z` and creates the GitHub release; the service's
   `release.yml` builds the image `ghcr.io/<org>/cadenway-<service>:X.Y.Z` (linux/amd64) and pushes
   it to GHCR. Nothing else happens: no environment changes.
3. To deploy, an operator runs the service's **Deploy** workflow by hand (Actions > Deploy > Run
   workflow, from `main`) with two inputs: `version` (`X.Y.Z`, without the `v`) and `environment`
   (`staging` or `production`). Its first job refuses a version that is not a published release of
   the service, whose tag is missing or whose image is not on GHCR, and checks the release's
   `deploy/compose.yaml` (only the keys, image, networks and Traefik rules a Cadenway service needs:
   no volume, no privilege, no other domain). For `production`, a reviewer then approves the
   `production` environment. The deploy job commits to `cadenway-ops` `main` with the deploy app:
   the definition into `environments/<env>/services/` and the version into
   `environments/<env>/versions.env` (`staging`, which local development runs too, or `prod`). Each
   environment runs its own copy: a staging deploy never changes what production runs. The deploy
   job writes the commit the check resolved from the tag, never the tag again, and pins the image of
   the copied definition to the digest it checked (`…:${<SERVICE>_VERSION}@sha256:…`): hosts pull
   exactly that image, even if the tag later moved, and `versions.env` keeps the bare version. The check also refuses
   an image not built from that commit (its `org.opencontainers.image.revision` label), and the
   deploy job checks the release, tag commit and image digest again after the approval. The release
   workflow refuses to overwrite a published version. Requests are ordered where they land: each
   deploy commits to `cadenway-ops` with a `Deploy-Run: <repository> <env> <run number>` trailer,
   even when the environment already runs that version, starts again from `main` until its push
   lands, and refuses to land after a later run of the same service in the same environment, so an
   earlier request never undoes a later one (a rollback included), whatever the order of approvals.
   Several production requests can wait for approval at once; approve the one you want.

   Release runs started before releases stopped deploying still hold the old deploy jobs, which read
   the environment secret `CADENWAY_DEPLOY_APP_PRIVATE_KEY`. Deploy reads `CADENWAY_DEPLOY_KEY`
   instead: once `staging` and `production` hold only `CADENWAY_DEPLOY_KEY`, re-running an old job
   fails without writing anything.

4. On each host, the GitOps agent (`agent/cadenway-agent.sh`, a systemd timer every minute) fetches
   `main`, and for each environment it runs: decrypts the secrets into `/run`, refuses a commit that
   leaves a variable unset, brings the infrastructure up, then for each deployable whose fingerprint
   changed (image, environment, definition, mounted config contents) or whose container is not
   healthy, runs its migrations in a one-off container (`node dist/migrate.js` when the image has
   it), to which it gives the migrator URL of its database ([database](database.md#variables)),
   starts the new container beside the old one, waits up to 60 s for `healthy` and removes the old
   one. Once every deployable is applied, it records the commit (a record it cannot write retries
   the commit and publishes nothing). Once the backends of every environment of the host are done,
   it brings each environment's update feed to the commit recorded as applied, from a checkout of
   its own (`/opt/cadenway/feeds/<env>`), never the backends' worktree, which services such as NATS
   mount files from, and as a Compose project of its own (`cadenway-<env>-desktop`,
   `compose/updates.yaml`), never part of the backends' model: a feed definition that does not load
   or start never holds a backend back, in its environment or another. It checks the desktop update
   manifest ([environments](../environments/README.md)), publishes it with the feed's nginx
   configuration, and brings the feed to that commit, a new container beside the recorded one,
   which keeps serving until the new one is healthy and was created from the commit's definition.
   A manifest that is not valid is said once for its commit and not published: the feed keeps
   offering the previous one, while its configuration and container still follow the commit. Each
   nginx configuration is published under the SHA-256 of its content and never rewritten, so the
   container that serves keeps its own file and still starts after a restart when a newer
   configuration was rejected; files no feed container mounts are removed once the feed serves the
   commit. The attempt runs as a process of its own within `CADENWAY_FEED_TIMEOUT` (300 s by
   default, image pull and health wait included), then a cleanup within
   `CADENWAY_FEED_CLEANUP_TIMEOUT` (90 s) removes every feed container but the recorded one, after
   a success as after a failure: a docker call that hangs ends with its process and never holds the
   agent's lock. A feed that is not done is said once and finished on the next ticks from the
   recorded commit; its record is removed before anything is published, so a rollback to an older
   commit always brings that commit's manifest back. The record names the commit and the digest of
   the host settings the feed was brought up with, and the feed counts as done only while its
   recorded container is healthy: changing the host settings (the domain) with Ansible, or a feed
   container that is gone or unhealthy, makes the next run bring the feed up again. Its Traefik
   router and service are named after the environment and the domain, so a container for a new
   domain never redefines the router of the one still serving the old domain.
5. The outcome of a commit, posted to `ALERT_WEBHOOK_URL`:
   - **applied**: with the duration;
   - **failed** when the desired state itself is wrong (unhealthy container, failed migration,
     missing variable, secrets this host cannot decrypt): the old containers keep serving, the commit
     is not retried, the next commit is;
   - **retrying** when the cause is transient (image not pullable yet, registry login, infrastructure
     slow to start, edge network missing, a migration that exits with 75): tried again on the next
     ticks, said once. Other services of the environment still deploy.

Nothing connects to a host to deploy: the host pulls with a read-only deploy key.

### Migration exit codes

The exit status of a service's migration container (`node dist/migrate.js`) is a contract between
the service and the agent. It applies to every service with migrations:

| Exit | Meaning                                                                                       | The agent                                                                       |
| ---- | --------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------- |
| 0    | Migrated                                                                                      | starts the new version                                                          |
| 75   | Transient (`EX_TEMPFAIL`), for example lock waits ran out: retry as is, every step idempotent | runs the same image again for the same desired state, with backoff, up to a cap |
| 1    | Anything else, and any other nonzero status: fix the cause first                              | fails the commit at once                                                        |

While a migration that exited with 75 waits for its next attempt, the running version keeps serving,
the commit is neither applied nor failed, and each tick logs the attempt and its delay
(`journalctl -u cadenway-agent`). The first retry waits 60 s, each next one twice as long, up to 16
times the first; six attempts in all, so about half an hour from the first to the last. These are
the agent's defaults (`CADENWAY_MIGRATION_RETRY_DELAY`, `CADENWAY_MIGRATION_ATTEMPTS`); the end to
end test lowers them, the Ansible role does not set them. Long enough
for a nightly dump or a long transaction to release its locks, short enough that a migration that
cannot finish does not hold its service back for hours. When the attempts run out, the commit fails
like any other: notified, not retried, and the next commit, or a fingerprint change of the service,
starts with a full budget. A service must not exit with 75 for a failure that a rerun cannot fix.

The count lives in `/var/lib/cadenway-agent/<env>/migration-retries/<service>`, written atomically.
The agent never lets lost state reset it: when it cannot save the count (full or read-only disk),
the commit fails at once, and a record it cannot read counts as exhausted, so the next attempt is the
last. Both are notified.

Roll back only with the Deploy workflow, never by editing `versions.env`: the definitions pin
the image digest, so a hand-edited version changes the tag but not the image hosts run.

Rollback: first check that the older version is a safe target. Some services must never go below
a given release once a switch has been on or a migration has run (see the rollback rules in
[service environment](service-environment.md)); when the target is below such a floor, roll forward
instead. Then run the service's **Deploy** workflow by hand with that older released version and
the environment to roll back (production still needs its approval). It writes the older definition
and version through the same path; the other environment is left as it is.

## Topologies

The same files serve both; the inventory decides (`ansible/inventory/hosts.example.yml`).

| Topology                | Inventory                                                  | On the host                                                  |
| ----------------------- | ---------------------------------------------------------- | ------------------------------------------------------------ |
| One VPS per environment | two hosts, `cadenway_environments: [staging]` and `[prod]` | one Traefik (`cadenway-edge`), one stack (`cadenway-<env>`)  |
| One VPS for both        | one host, `cadenway_environments: [staging, prod]`         | one Traefik, two stacks side by side, each with its own data |

Traefik runs once per host from `compose/edge.yaml` and owns ports 80 and 443. It creates one edge
network per environment (`cadenway-edge-staging`, `cadenway-edge-prod`); the exposed services of an
environment join only theirs, so staging and production containers never share a network. Router,
service and network names carry the environment (`api-gateway-staging`), and each environment answers
on its own domain.

## Setting up a host

Prerequisites, once: the GitHub organization, a GitHub App (the deploy app) installed on every
service repository and on `cadenway-ops`, with contents and pull requests write; DNS records
pointing at its host for each environment's domain itself and its `www.`, `app.`, `api.`,
`realtime.` and `updates.` (production: `cadenway.com`, `www.cadenway.com`, `app.cadenway.com`,
`api.cadenway.com`, `realtime.cadenway.com`, `updates.cadenway.com`; staging: the same under
`staging.cadenway.com`). The images are amd64:
the host must be too.

1. Fill `ansible/inventory/hosts.yml` from `hosts.example.yml`, and
   `ansible/inventory/group_vars/cadenway.yml` (admin keys, repository URL, image owner, domains,
   backup recipient).
2. From the repository root, preview then apply (an operator, never an agent):

   ```bash
   ansible-galaxy collection install -r ansible/requirements.yml
   ansible-playbook ansible/playbooks/setup.yml --check --diff -e ansible_user=ubuntu
   ansible-playbook ansible/playbooks/setup.yml -e ansible_user=ubuntu
   ```

   Before it restricts SSH to the admin user, the play logs in as that user from the controller with
   its key, and stops if it cannot. Later runs connect as the admin user and need no `-e` (add
   `-e ansible_port=22` on the first run when `cadenway_ssh_port` is another port). The preview of a
   fresh host skips the steps that need an earlier one to have run, such as the firewall before ufw
   is installed.

3. The play prints the host's **age recipient** and **deploy key**:
   - add the deploy key to `cadenway-ops` as a read-only deploy key;
   - add the recipient to `.sops.yaml` and re-encrypt (see [environments](../environments/README.md)).
4. Create or update `environments/<env>/secrets.sops.env` with `sops`, then merge. The agent applies
   it within a minute: `journalctl -u cadenway-agent -f` on the host.

A later change of a host's settings (domain, image owner, environments) through `setup.yml` makes the
agent apply the current commit again at once.

`ansible/tests/run.sh` runs these four steps (fresh preview, apply, idempotent apply, preview) against
a throwaway Ubuntu 24.04 container in CI.

## GitHub settings the workflows rely on

| Where                                 | Setting                                                                                                                                                             |
| ------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Organization variables                | `CADENWAY_DEPLOY_APP_CLIENT_ID`                                                                                                                                     |
| Each service repository, environments | `release`, `staging`, `production`, each limited to the `main` branch; required reviewers on `production`                                                           |
| The same three environments           | the deploy app key, never an organization or repository secret: `CADENWAY_DEPLOY_APP_PRIVATE_KEY` in `release`, `CADENWAY_DEPLOY_KEY` in `staging` and `production` |
| `cadenway-ops` `main` rules           | the deploy app may push (bypass), everyone else goes through a pull request                                                                                         |
| GHCR packages                         | public, or `GHCR_PULL_USER` and `GHCR_PULL_TOKEN` in the environment's secrets                                                                                      |

Limited to `main`, the environments keep the app key out of any workflow run from a pull request
branch: the key writes the desired state of every host.

## Backups

`cadenway-backup.timer` dumps every service database of every environment of the host each night
(`pg_dump --format=custom`), encrypts each dump to `cadenway_backup_age_recipient` and streams it to
`<bucket>/<env>/<timestamp>/<database>.dump.age`. Older backups (30 days) are deleted only after every
database was saved; a failure leaves them, fails the unit and posts to `ALERT_WEBHOOK_URL`. Run one now
with `ansible-playbook ansible/playbooks/backup.yml --limit <host>`.

A restore overwrites live data; the playbook asks for the environment twice and the backup private
key, which it removes from the host afterwards:

```bash
ansible-playbook ansible/playbooks/restore.yml --limit cadenway-prod \
  -e cadenway_restore_environment=prod -e cadenway_restore_confirm=prod \
  -e cadenway_restore_timestamp=20261112T030512Z \
  -e cadenway_restore_identity_file=~/.config/cadenway/backup.key
```

It holds the agent's lock throughout (no deployment meanwhile), checks each dump before touching
anything, then drops and recreates the database before restoring it, so tables added by later
migrations do not survive next to an older migration journal. `ansible/roles/backup/tests/e2e.sh`
covers backup and restore against a real PostgreSQL in CI.

NATS JetStream streams, Meilisearch indexes and Traefik certificates are not backed up: the outbox
replays events, search-service rebuilds its index, Let's Encrypt issues certificates again.

## Limits to know

- A change to `compose/infra.yaml` or `compose/edge.yaml` reaches every host at once, with a restart
  of the changed container (PostgreSQL included): merge such changes at a quiet time.
- During a rollout the internal Docker DNS already resolves the service name to the new container
  while it starts; Traefik only routes to healthy containers.
- The agent checks a failed commit once. To retry it unchanged, delete
  `/var/lib/cadenway-agent/<env>/failed` on the host. To retry a migration that exited with 75
  before its delay ends, delete `/var/lib/cadenway-agent/<env>/migration-retries/<service>`: the
  next tick runs it with a full budget.
- A secret value cannot contain a single quote (`'`): env files carry values literally between
  single quotes. The agent refuses such a commit and says which variable.
