#!/usr/bin/env bash
# Test of the internal token keys and of what the local stack gives each backend. Covers: the key
# generator (refuses a missing file, writes one pair per issuer, changes nothing on a second run,
# prints without writing), keys that really sign and verify, and the environment Compose builds
# from them: each service trusts exactly the backends allowed to call it, each caller has its
# private key and the addresses of the services it calls. Also checks that the update feed's
# definition carries the hash of its nginx configuration and stays out of the backends' model.
#
#   bash compose/tests/service-wiring.sh
#
# It works on a copy of compose/.env.example in a temporary folder: compose/.env is never read or
# written. Nothing is started; the only containers are short-lived Node processes.
#
# The assertions are strings evaluated by `check`, so they expand late on purpose.
# shellcheck disable=SC2016,SC2034
set -euo pipefail
# Git Bash would rewrite the container paths given to `docker run`.
export MSYS_NO_PATHCONV=1

cd "$(dirname "$0")/.."
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
# The path Docker mounts: the Windows form under Git Bash, the path itself elsewhere.
host_path() { (cd "$1" && { pwd -W 2>/dev/null || pwd; }); }
MOUNT=$(host_path "$WORK")
STACK=$(host_path .)
readonly WORK MOUNT STACK
IMAGE=$(sed -n '/^  internal-token-keys:/,/^$/s/^ *image: //p' compose.local.yaml)
readonly IMAGE

# Runs Node in the image of the `internal-token-keys` service, without network, with the temporary
# folder as /work and the generator as /keys. Arguments: those of `node`. A script may come on stdin.
node_run() {
  docker run --rm -i --network none -v "$MOUNT:/work" -v "$STACK/internal-token:/keys:ro" \
    "$IMAGE" node "$@" 2>&1
}
generate() { node_run /keys/generate-keys.mjs "$@"; }

check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; FAILED=1; fi; }
FAILED=0
OUT=''

echo '=== 1. the generator'
OUT=$(generate /work/.env) && OUT="succeeded: $OUT"
check 'refuses a file that does not exist' '[[ $OUT == *"copy .env.example to .env first"* && $OUT != succeeded:* ]]'
cp .env.example "$WORK/.env"
OUT=$(generate /work/.env) || OUT="failed: $OUT"
check 'writes the pairs' '[[ $OUT == *"wrote the key pairs of API_GATEWAY, REALTIME_GATEWAY, IDENTITY_SERVICE, ORGANIZATION_SERVICE, AUTOMATION_SERVICE, INTEGRATION_SERVICE, TASK_SERVICE, DOCUMENT_SERVICE, SEARCH_SERVICE, NOTIFICATION_SERVICE, BILLING_SERVICE, STORAGE_SERVICE"* ]]'
OUT=$(grep -c '_INTERNAL_TOKEN_\(PRIVATE_JWK\|PUBLIC_JWKS\)=' "$WORK/.env")
check 'two variables per issuer' '[[ $OUT == 24 ]]'
BEFORE=$(sha256sum "$WORK/.env")
OUT=$(generate /work/.env) || OUT="failed: $OUT"
check 'a second run writes nothing' '[[ $OUT == *"nothing written"* && $(sha256sum "$WORK/.env") == "$BEFORE" ]]'
OUT=$(generate --print) || OUT="failed: $OUT"
check '--print prints twenty-four unquoted lines' \
  '[[ $(grep -c "^[A-Z_]*_INTERNAL_TOKEN_[A-Z_]*={\"kty\":\"OKP\"" <<<"$OUT") == 24 ]]'
check 'and leaves the file alone' '[[ $(sha256sum "$WORK/.env") == "$BEFORE" ]]'

echo '=== 2. the keys sign and verify'
OUT=$(node_run --input-type=module - <<'JS'
import { createPrivateKey, createPublicKey, sign, verify } from 'node:crypto';
import { readFileSync } from 'node:fs';

const variables = Object.fromEntries(
  readFileSync('/work/.env', 'utf8')
    .split('\n')
    .filter((line) => line.includes('_INTERNAL_TOKEN_'))
    .map((line) => [line.slice(0, line.indexOf('=')), line.slice(line.indexOf('=') + 1)]),
);
const message = Buffer.from('cadenway');
for (const issuer of ['API_GATEWAY', 'REALTIME_GATEWAY', 'IDENTITY_SERVICE', 'ORGANIZATION_SERVICE', 'AUTOMATION_SERVICE', 'INTEGRATION_SERVICE', 'TASK_SERVICE', 'DOCUMENT_SERVICE', 'SEARCH_SERVICE', 'NOTIFICATION_SERVICE', 'BILLING_SERVICE', 'STORAGE_SERVICE']) {
  const quotedPrivate = variables[`${issuer}_INTERNAL_TOKEN_PRIVATE_JWK`];
  const quotedPublic = variables[`${issuer}_INTERNAL_TOKEN_PUBLIC_JWKS`];
  if (!/^'.*'$/.test(quotedPrivate) || !/^'.*'$/.test(quotedPublic)) throw new Error('not quoted');
  const privateJwk = JSON.parse(quotedPrivate.slice(1, -1));
  const publicJwk = JSON.parse(quotedPublic.slice(1, -1));
  if (publicJwk.d !== undefined) throw new Error('a public key carries the private part');
  if (privateJwk.kid !== publicJwk.kid || privateJwk.kid.length < 8) throw new Error('key ids');
  if (privateJwk.kty !== 'OKP' || privateJwk.crv !== 'Ed25519') throw new Error('not Ed25519');
  const signature = sign(null, message, createPrivateKey({ key: privateJwk, format: 'jwk' }));
  if (!verify(null, message, createPublicKey({ key: publicJwk, format: 'jwk' }), signature)) {
    throw new Error('the public key does not verify the private one');
  }
}
console.log('verified');
JS
) || true
check 'each public key verifies a signature of its private key' '[[ $OUT == verified ]]'

echo '=== 3. what Compose gives each backend'
docker compose --env-file "$MOUNT/.env" -f compose.yaml -f compose.local.yaml --profile full \
  config --format json >"$WORK/config.json" 2>"$WORK/warnings"
# The same stack on another Traefik port, as a second stack on the machine runs: the web
# application's origin then carries the port.
TRAEFIK_HTTP_PORT=8080 docker compose --env-file "$MOUNT/.env" -f compose.yaml -f compose.local.yaml \
  --profile full config --format json >"$WORK/config-port.json" 2>/dev/null
# The same stack on another domain and scheme, as a workstation edits them in compose/.env: the
# values .env.example derives from them follow.
sed -e 's/^DOMAIN=.*/DOMAIN=example.test/' -e 's/^PUBLIC_SCHEME=.*/PUBLIC_SCHEME=https/' \
  "$WORK/.env" >"$WORK/domain.env"
docker compose --env-file "$MOUNT/domain.env" -f compose.yaml -f compose.local.yaml --profile full \
  config --format json >"$WORK/config-domain.json" 2>/dev/null
# The same stack from a compose/.env without any feature switch line, as a workstation's file that
# predates a switch: the defaults of compose.local.yaml apply.
grep -Ev '^([A-Z0-9_]+_(ENABLED|ENFORCED)|SALES_CONTACT_EMAIL)=' "$WORK/.env" >"$WORK/defaults.env"
docker compose --env-file "$MOUNT/defaults.env" -f compose.yaml -f compose.local.yaml --profile full \
  config --format json >"$WORK/config-defaults.json" 2>/dev/null
# The same stack with the prerequisites turned off in compose/.env: the realtime ownership
# invalidation, the API metering, Billing usage and the identity deletion; and the Stripe settlement
# turned on. What needs them follows them.
sed -e 's/^REALTIME_OWNERSHIP_TRANSFERS_ENABLED=.*/REALTIME_OWNERSHIP_TRANSFERS_ENABLED=false/' \
  -e 's/^API_USAGE_METERING_ENABLED=.*/API_USAGE_METERING_ENABLED=false/' \
  -e 's/^IDENTITY_ORGANIZATION_DELETION_ENABLED=.*/IDENTITY_ORGANIZATION_DELETION_ENABLED=false/' "$WORK/.env" >"$WORK/coupled.env"
printf 'BILLING_USAGE_ENABLED=false\nBILLING_STRIPE_SETTLEMENT_ENABLED=true\n' >>"$WORK/coupled.env"
docker compose --env-file "$MOUNT/coupled.env" -f compose.yaml -f compose.local.yaml --profile full \
  config --format json >"$WORK/config-coupled.json" 2>/dev/null
# A compose/.env copied from the previous .env.example, which set the four switches below on with the
# Stripe settlement off; then the same file upgraded as docs/development.md documents (the four
# lines deleted, whatever their value), and with the settlement turned on instead. Each prerequisite
# is then turned off in turn, on the previous file and on the upgraded one.
printf '%s\n' BILLING_NEW_FREE_LIMITS_ENABLED=true BILLING_SEAT_DECREASE_ENABLED=true \
  BILLING_SALES_REQUESTS_ENABLED=true IDENTITY_MEMBER_ACTIVITY_ENABLED=true >"$WORK/previous-lines"
cat "$WORK/.env" "$WORK/previous-lines" >"$WORK/previous.env"
docker compose --env-file "$MOUNT/previous.env" -f compose.yaml -f compose.local.yaml --profile full \
  config --format json >"$WORK/config-previous.json" 2>/dev/null
grep -Ev '^(BILLING_NEW_FREE_LIMITS_ENABLED|BILLING_SEAT_DECREASE_ENABLED|BILLING_SALES_REQUESTS_ENABLED|IDENTITY_MEMBER_ACTIVITY_ENABLED)=' \
  "$WORK/previous.env" >"$WORK/upgraded.env"
docker compose --env-file "$MOUNT/upgraded.env" -f compose.yaml -f compose.local.yaml --profile full \
  config --format json >"$WORK/config-upgraded.json" 2>/dev/null
{ cat "$WORK/previous.env"; echo BILLING_STRIPE_SETTLEMENT_ENABLED=true; } >"$WORK/settled.env"
docker compose --env-file "$MOUNT/settled.env" -f compose.yaml -f compose.local.yaml --profile full \
  config --format json >"$WORK/config-settled.json" 2>/dev/null
for file in previous upgraded; do
  for prerequisite in BILLING_USAGE_ENABLED IDENTITY_ORGANIZATION_DELETION_ENABLED; do
    { grep -v "^$prerequisite=" "$WORK/$file.env"; echo "$prerequisite=false"; } >"$WORK/$file-no-$prerequisite.env"
    docker compose --env-file "$MOUNT/$file-no-$prerequisite.env" -f compose.yaml -f compose.local.yaml \
      --profile full config --format json >"$WORK/config-$file-no-$prerequisite.json" 2>/dev/null
  done
done
# A compose/.env that predates the SSO re-authentication line, then the same file with the federated
# sign-in turned off, as docs/service-environment.md#linked-sign-in-providers documents
# (FEDERATED_CONTINUATION_URL= empty): the gateway refuses a re-authentication continuation without
# the sign-in one, so neither file may give it one.
grep -v '^FEDERATED_REAUTHENTICATION_CONTINUATION_URL=' "$WORK/.env" >"$WORK/federated-on.env"
docker compose --env-file "$MOUNT/federated-on.env" -f compose.yaml -f compose.local.yaml --profile full \
  config --format json >"$WORK/config-federated-on.json" 2>/dev/null
grep -Ev '^FEDERATED_(LINK_|REAUTHENTICATION_)?CONTINUATION_URL=' "$WORK/.env" >"$WORK/federated-off.env"
echo 'FEDERATED_CONTINUATION_URL=' >>"$WORK/federated-off.env"
docker compose --env-file "$MOUNT/federated-off.env" -f compose.yaml -f compose.local.yaml --profile full \
  config --format json >"$WORK/config-federated-off.json" 2>/dev/null
# A fresh copy of .env.example with the federated sign-in disabled as documented: the sign-in, link
# and re-authentication continuations all emptied, since each of the last two requires the first.
sed -e 's/^FEDERATED_CONTINUATION_URL=.*/FEDERATED_CONTINUATION_URL=/' \
  -e 's/^FEDERATED_LINK_CONTINUATION_URL=.*/FEDERATED_LINK_CONTINUATION_URL=/' \
  -e 's/^FEDERATED_REAUTHENTICATION_CONTINUATION_URL=.*/FEDERATED_REAUTHENTICATION_CONTINUATION_URL=/' \
  "$WORK/.env" >"$WORK/federated-disabled.env"
docker compose --env-file "$MOUNT/federated-disabled.env" -f compose.yaml -f compose.local.yaml --profile full \
  config --format json >"$WORK/config-federated-disabled.json" 2>/dev/null
OUT=$(grep -E 'INTERNAL_TOKEN|_SERVICE_URL|SMTP_|MAIL_FROM|STORAGE_S3_|MEILI_' "$WORK/warnings" || true)
check 'no variable of the wiring is left unset' '[[ -z $OUT ]]'
OUT=$(node_run --input-type=module - <<'JS'
import { readFileSync } from 'node:fs';

const { services } = JSON.parse(readFileSync('/work/config.json', 'utf8'));
// The same stack rendered on Traefik port 8080.
const portedStack = JSON.parse(readFileSync('/work/config-port.json', 'utf8')).services;
// The same stack rendered with DOMAIN=example.test and PUBLIC_SCHEME=https.
const domainStack = JSON.parse(readFileSync('/work/config-domain.json', 'utf8')).services;
// The same stack rendered from compose/.env without its feature switch lines.
const defaultStack = JSON.parse(readFileSync('/work/config-defaults.json', 'utf8')).services;
// The same stack with the prerequisites of the coupled switches turned off, and the Stripe settlement on.
const coupledStack = JSON.parse(readFileSync('/work/config-coupled.json', 'utf8')).services;
// The stack from a compose/.env copied from the previous .env.example, then upgraded as documented,
// then with the Stripe settlement turned on instead.
const previousStack = JSON.parse(readFileSync('/work/config-previous.json', 'utf8')).services;
const upgradedStack = JSON.parse(readFileSync('/work/config-upgraded.json', 'utf8')).services;
const settledStack = JSON.parse(readFileSync('/work/config-settled.json', 'utf8')).services;
// The stack from a compose/.env without the SSO re-authentication line, then also with the
// federated sign-in turned off (an empty FEDERATED_CONTINUATION_URL).
const federatedOnStack = JSON.parse(readFileSync('/work/config-federated-on.json', 'utf8')).services;
const federatedOffStack = JSON.parse(readFileSync('/work/config-federated-off.json', 'utf8')).services;
// A fresh .env.example copy with the three continuations emptied, the documented way to disable
// the federated sign-in.
const federatedDisabledStack = JSON.parse(readFileSync('/work/config-federated-disabled.json', 'utf8')).services;
// The previous and the upgraded files with Billing usage, then the identity deletion, turned off.
const withoutPrerequisite = (file, prerequisite) =>
  JSON.parse(readFileSync(`/work/config-${file}-no-${prerequisite}.json`, 'utf8')).services;
const gateway = ['api-gateway'];
const trusted = {
  'identity-service': ['api-gateway', 'realtime-gateway', 'organization-service'],
  'organization-service': ['api-gateway', 'realtime-gateway', 'identity-service'],
  'billing-service': gateway,
  'task-service': ['api-gateway', 'realtime-gateway', 'automation-service', 'integration-service'],
  'document-service': gateway,
  'storage-service': gateway,
  'notification-service': ['api-gateway', 'automation-service'],
  'automation-service': gateway,
  'integration-service': gateway,
  'search-service': gateway,
};
const called = {
  'api-gateway': Object.keys(trusted),
  'realtime-gateway': ['identity-service', 'organization-service', 'task-service'],
  'identity-service': ['organization-service'],
  // Billing's entitlements, for the audit purge (organization-service 0.4.0).
  'organization-service': ['identity-service', 'billing-service'],
  'automation-service': ['task-service', 'notification-service', 'billing-service', 'organization-service'],
  'integration-service': ['task-service', 'organization-service'],
  // Storage trusts the task-service issuer through TASK_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS, for the
  // files of the imports (docs/service-environment.md#onboarding-import).
  'task-service': ['organization-service', 'storage-service'],
  'document-service': ['task-service', 'organization-service'],
  'search-service': ['task-service', 'organization-service', 'document-service', 'storage-service'],
  'notification-service': ['identity-service', 'organization-service', 'task-service'],
  'billing-service': ['organization-service', 'storage-service', 'identity-service'],
  'storage-service': ['billing-service', 'organization-service'],
};
const port = (name) => /^\d+$/.test(services[name].environment.PORT);
const fail = (message) => {
  console.log(`wrong: ${message}`);
  process.exit(1);
};

for (const [name, issuers] of Object.entries(trusted)) {
  const environment = services[name].environment;
  if (environment.INTERNAL_TOKEN_AUDIENCE !== name) fail(`${name} audience`);
  const value = environment.INTERNAL_TOKEN_TRUSTED_ISSUERS;
  if (value.includes('\n')) fail(`${name} trusted issuers on several lines`);
  const parsed = JSON.parse(value);
  if (Object.keys(parsed).join() !== issuers.join()) fail(`${name} trusts ${Object.keys(parsed)}`);
  for (const keys of Object.values(parsed)) {
    if (keys.length !== 1 || keys[0].kty !== 'OKP' || keys[0].d !== undefined) fail(`${name} keys`);
  }
}
for (const [name, targets] of Object.entries(called)) {
  const environment = services[name].environment;
  const serviceSigner = ['identity-service', 'organization-service', 'task-service', 'storage-service'].includes(name);
  const keyVariable = serviceSigner
    ? `${name.toUpperCase().replaceAll('-', '_')}_INTERNAL_TOKEN_PRIVATE_JWK`
    : 'INTERNAL_TOKEN_PRIVATE_JWK';
  if (!serviceSigner && ['api-gateway', 'realtime-gateway', 'automation-service', 'integration-service'].includes(name) && environment.INTERNAL_TOKEN_ISSUER !== name) fail(`${name} issuer`);
  const privateKey = JSON.parse(environment[keyVariable]);
  if (privateKey.d === undefined) fail(`${name} private key`);
  for (const target of targets) {
    const targetEnv = services[target].environment;
    const fallback = targetEnv[`${name.toUpperCase().replaceAll('-', '_')}_INTERNAL_TOKEN_PUBLIC_JWKS`];
    const publicKey = JSON.parse(targetEnv.INTERNAL_TOKEN_TRUSTED_ISSUERS)[name]?.[0] ?? (fallback && JSON.parse(fallback));
    if (!publicKey || publicKey.x !== privateKey.x || publicKey.kid !== privateKey.kid) {
      fail(`${target} does not trust ${name}'s signing key`);
    }
  }
  for (const target of targets) {
    const variable = `${target.toUpperCase().replaceAll('-', '_')}_URL`;
    const expected = `http://${target}:${services[target].environment.PORT}`;
    if (!port(target) || environment[variable] !== expected) fail(`${name} ${variable}`);
  }
  const extra = Object.keys(environment).filter(
    (key) => key.endsWith('_SERVICE_URL') && !targets.includes(key.slice(0, -4).toLowerCase().replaceAll('_', '-')),
  );
  if (extra.length > 0) fail(`${name} also has ${extra}`);
}
for (const name of Object.keys(services)) {
  const environment = services[name].environment ?? {};
  if (!(name in called) && 'INTERNAL_TOKEN_PRIVATE_JWK' in environment) fail(`${name} has a private key`);
}
// These variables are required by the current service definitions and local features.
const required = {
  'api-gateway': ['FEDERATED_CONTINUATION_URL', 'FEDERATED_LINK_CONTINUATION_URL', 'API_USAGE_METERING_ENABLED', 'API_CALLS_QUOTA_ENFORCED', 'NATS_URL', 'NATS_USER', 'NATS_PASSWORD'],
  'realtime-gateway': ['REALTIME_PAGED_RECIPIENTS_ENABLED'],
  'identity-service': ['AUTHENTICATION_COUNTER_RETENTION_ENABLED', 'NOTIFICATION_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS', 'BILLING_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS'],
  'organization-service': ['SEARCH_PROJECTION_CURSOR_SECRET', 'BILLING_AUTHORITY_CURSOR_SECRET', 'ORGANIZATION_SEAT_QUOTA_ENABLED', 'ORGANIZATION_SEAT_ENTITLEMENT_EVENTS_ENABLED', 'AUDIT_LOG_BILLING_EVENTS_ENABLED', 'AUDIT_LOG_QUOTA_V2_ENABLED'],
  'billing-service': ['BILLING_USAGE_ENABLED', 'BILLING_NEW_FREE_LIMITS_ENABLED', 'BILLING_SEAT_DECREASE_ENABLED', 'BILLING_SALES_REQUESTS_ENABLED', 'BILLING_API_USAGE_METERING_ENABLED', 'BILLING_AUTOMATION_RUN_METERING_ENABLED', 'BILLING_QUOTA_THRESHOLD_V2_ENABLED', 'AUTOMATION_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS','BILLING_STRIPE_WEBHOOK_MODE', 'BILLING_STRIPE_SETTLEMENT_ENABLED', 'BILLING_STRIPE_FREE_RETURN_ENABLED', 'BILLING_STRIPE_WEBHOOK_INBOX_ENABLED'],
  'task-service': ['TASK_SERVICE_OUTBOX_MODE', 'TASK_MEMBERSHIP_AUTHORITY_MODE', 'SEARCH_PROJECTION_CURSOR_SECRET', 'TASK_IMPORTS_ENABLED'],
  'document-service': ['DOCUMENT_ACCESS_MODE', 'SEARCH_PROJECTION_CURSOR_SECRET'],
  'storage-service': ['SEARCH_PROJECTION_CURSOR_SECRET', 'BILLING_PROJECTION_CURSOR_SECRET', 'STORAGE_BYTE_QUOTA_ENABLED', 'STORAGE_BILLING_ENTITLEMENTS_ENABLED', 'STORAGE_ENTITLEMENT_RECONCILIATION_ENABLED', 'STORAGE_UPLOAD_TRANSFER_MODE', 'STORAGE_UPLOAD_RECEIPT_KEYS', 'STORAGE_IMPORTS_ENABLED', 'TASK_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS'],
  'notification-service': ['SITE_CONTACT_SUPPORT_ADDRESS', 'SALES_CONTACT_EMAIL', 'QUOTA_ALERTS_V2_ENABLED', 'SIGN_IN_PROVIDER_EMAILS_ENABLED'],
  'automation-service': ['AUTOMATION_TASK_TRIGGERS_ENABLED', 'AUTOMATION_COMMENT_AND_NOTIFICATION_ACTIONS_ENABLED', 'AUTOMATION_CURSOR_SIGNING_KEY', 'AUTOMATION_RUNS_QUOTA_ENFORCED'],
  'integration-service': ['GIT_WEBHOOK_RECEIVERS', 'GIT_LINK_EVENTS_ENABLED', 'GIT_LINK_PURGE_ENABLED'],
  'search-service': ['SEARCH_PALETTE_CURSOR_SECRET'],
};
for (const [name, variables] of Object.entries(required)) {
  const environment = services[name].environment;
  const common = name.endsWith('-service')
    ? ['PORT', 'DATABASE_URL', 'NATS_URL', 'NATS_USER', 'NATS_PASSWORD', 'INTERNAL_TOKEN_AUDIENCE', 'INTERNAL_TOKEN_TRUSTED_ISSUERS']
    : ['PORT', 'REDIS_URL', 'ALLOWED_ORIGINS'];
  for (const variable of [...common, ...variables]) {
    if (!(variable in environment) || environment[variable] == null ||
        (environment[variable] === '' && !['FEDERATED_CONTINUATION_URL', 'FEDERATED_LINK_CONTINUATION_URL', 'SITE_CONTACT_SUPPORT_ADDRESS', 'SALES_CONTACT_EMAIL'].includes(variable))) {
      fail(`${name} missing ${variable}`);
    }
  }
}
// The local feature switches (docs/development.md#local-feature-switches): every finished feature
// whose prerequisites the stack provides is on, under the name its service reads, both as
// .env.example sets it and as compose.local.yaml defaults it for a compose/.env without the line.
// Stripe stays off and in test mode until a workstation adds its own test keys, and so do the seat
// decreases, which billing-service refuses to start without the Stripe settlement.
const localSwitches = [
  ['api-gateway', 'API_USAGE_METERING_ENABLED', 'true'], ['api-gateway', 'API_CALLS_QUOTA_ENFORCED', 'true'],
  ['realtime-gateway', 'REALTIME_GIT_RELAYS_ENABLED', 'true'], ['realtime-gateway', 'REALTIME_PERSONAL_NOTICES_ENABLED', 'true'],
  ['realtime-gateway', 'REALTIME_STATUS_MESSAGE_RELAYS_ENABLED', 'true'],
  ['realtime-gateway', 'REALTIME_OWNERSHIP_TRANSFERS_ENABLED', 'true'], ['realtime-gateway', 'REALTIME_PAGED_RECIPIENTS_ENABLED', 'true'],
  ['identity-service', 'AUTHENTICATION_COUNTER_RETENTION_ENABLED', 'true'], ['identity-service', 'IDENTITY_MEMBER_ACTIVITY_ENABLED', 'true'],
  ['organization-service', 'ORGANIZATION_SEAT_QUOTA_ENABLED', 'true'], ['organization-service', 'ORGANIZATION_SEAT_ENTITLEMENT_EVENTS_ENABLED', 'true'],
  ['organization-service', 'AUDIT_LOG_BILLING_EVENTS_ENABLED', 'true'], ['organization-service', 'AUDIT_LOG_QUOTA_V2_ENABLED', 'true'],
  ['organization-service', 'ORGANIZATION_MEMBER_ACTIVITY_EVENTS_ENABLED', 'true'],
  ['organization-service', 'INVITATION_BATCH_BUDGET_ENFORCED', 'true'], ['organization-service', 'OWNERSHIP_TRANSFERS_ENABLED', 'true'],
  ['billing-service', 'BILLING_USAGE_ENABLED', 'true'], ['billing-service', 'BILLING_NEW_FREE_LIMITS_ENABLED', 'true'],
  ['billing-service', 'BILLING_SEAT_DECREASE_ENABLED', 'false'], ['billing-service', 'BILLING_SALES_REQUESTS_ENABLED', 'true'],
  ['billing-service', 'BILLING_API_USAGE_METERING_ENABLED', 'true'], ['billing-service', 'BILLING_AUTOMATION_RUN_METERING_ENABLED', 'true'],
  ['billing-service', 'BILLING_QUOTA_THRESHOLD_V2_ENABLED', 'true'],
  ['billing-service', 'BILLING_STRIPE_WEBHOOK_MODE', 'test'], ['billing-service', 'BILLING_STRIPE_SETTLEMENT_ENABLED', 'false'],
  ['billing-service', 'BILLING_STRIPE_FREE_RETURN_ENABLED', 'false'], ['billing-service', 'BILLING_STRIPE_WEBHOOK_INBOX_ENABLED', 'false'],
  ['task-service', 'TRASH_WRITES_ENABLED', 'true'], ['task-service', 'TASK_IMPORTS_ENABLED', 'true'],
  ['storage-service', 'STORAGE_BYTE_QUOTA_ENABLED', 'true'], ['storage-service', 'STORAGE_BILLING_ENTITLEMENTS_ENABLED', 'true'],
  ['storage-service', 'STORAGE_ENTITLEMENT_RECONCILIATION_ENABLED', 'true'], ['storage-service', 'STORAGE_IMPORTS_ENABLED', 'true'],
  ['notification-service', 'QUOTA_ALERTS_V2_ENABLED', 'true'], ['notification-service', 'SIGN_IN_PROVIDER_EMAILS_ENABLED', 'true'],
  ['notification-service', 'SALES_CONTACT_EMAIL', 'sales@cadenway.localhost'],
  ['automation-service', 'AUTOMATION_TASK_TRIGGERS_ENABLED', 'true'],
  ['automation-service', 'AUTOMATION_COMMENT_AND_NOTIFICATION_ACTIONS_ENABLED', 'true'],
  ['automation-service', 'AUTOMATION_RUNS_QUOTA_ENFORCED', 'true'],
  ['integration-service', 'GIT_LINK_EVENTS_ENABLED', 'true'], ['integration-service', 'GIT_LINK_PURGE_ENABLED', 'true'],
  // Organization deletion (docs/service-environment.md#organization-deletion): the ten consumers
  // and the scheduling.
  ['identity-service', 'IDENTITY_ORGANIZATION_DELETION_ENABLED', 'true'],
  ['notification-service', 'NOTIFICATION_ORGANIZATION_DELETION_ENABLED', 'true'],
  ['task-service', 'TASK_ORGANIZATION_DELETION_ENABLED', 'true'],
  ['automation-service', 'AUTOMATION_ORGANIZATION_DELETION_ENABLED', 'true'],
  ['integration-service', 'INTEGRATION_ORGANIZATION_DELETION_ENABLED', 'true'],
  ['storage-service', 'STORAGE_ORGANIZATION_DELETION_ENABLED', 'true'],
  ['document-service', 'DOCUMENT_ORGANIZATION_DELETION_ENABLED', 'true'],
  ['search-service', 'SEARCH_ORGANIZATION_DELETION_ENABLED', 'true'],
  ['realtime-gateway', 'REALTIME_ORGANIZATION_DELETION_ENABLED', 'true'],
  ['billing-service', 'BILLING_ORGANIZATION_DELETION_ENABLED', 'true'],
  ['organization-service', 'ORGANIZATION_DELETION_ENABLED', 'true'],
];
for (const [label, stack] of [['.env.example', services], ['the Compose defaults', defaultStack]]) {
  for (const [name, variable, expected] of localSwitches) {
    if (stack[name].environment[variable] !== expected) fail(`${name} ${variable} is not ${expected} with ${label}`);
  }
  // The latch watches the ownership transfer invalidation before the gateway gates on it.
  if (stack['nats-streams'].environment?.REALTIME_LOCAL_INVALIDATION_DURABLES !== 'relay-organization-ownership-transferred') {
    fail(`nats-streams does not latch the ownership transfer invalidation with ${label}`);
  }
}
// A switch whose feature needs another one follows it unless compose/.env sets it: the transfers
// of ownership need the realtime invalidation, and the gateway refuses to start with the API call
// allowance on and the metering off; billing-service refuses to start with the Free limits
// migration or the sales requests on and Billing usage off, or with the seat decreases on and the
// Stripe settlement off; identity-service, with the member activity on and the deletion off.
for (const [name, variable, expected] of [
  ['realtime-gateway', 'REALTIME_OWNERSHIP_TRANSFERS_ENABLED', 'false'], ['organization-service', 'OWNERSHIP_TRANSFERS_ENABLED', 'false'],
  ['api-gateway', 'API_USAGE_METERING_ENABLED', 'false'], ['api-gateway', 'API_CALLS_QUOTA_ENFORCED', 'false'],
  ['billing-service', 'BILLING_USAGE_ENABLED', 'false'], ['billing-service', 'BILLING_NEW_FREE_LIMITS_ENABLED', 'false'],
  ['billing-service', 'BILLING_SALES_REQUESTS_ENABLED', 'false'],
  ['billing-service', 'BILLING_STRIPE_SETTLEMENT_ENABLED', 'true'], ['billing-service', 'BILLING_SEAT_DECREASE_ENABLED', 'true'],
  ['identity-service', 'IDENTITY_ORGANIZATION_DELETION_ENABLED', 'false'], ['identity-service', 'IDENTITY_MEMBER_ACTIVITY_ENABLED', 'false'],
]) {
  if (coupledStack[name].environment[variable] !== expected) fail(`${name} ${variable} does not follow its prerequisite`);
}
// The start-up refusals of the backends that tie a switch to another switch or to a setting, from
// the validators of their configuration. With the switches of .env.example, and with none and no
// Stripe key, no switch is on while what it needs is off or unset, so every service starts.
// [service, switch, what it needs]: a switch of the same service, or one of its settings.
const startupRequirements = [
  ['billing-service', 'BILLING_SEAT_DECREASE_ENABLED', ['BILLING_STRIPE_SETTLEMENT_ENABLED']],
  ['billing-service', 'BILLING_STRIPE_FREE_RETURN_ENABLED', ['BILLING_STRIPE_SETTLEMENT_ENABLED']],
  ['billing-service', 'BILLING_STRIPE_WEBHOOK_INBOX_ENABLED', ['BILLING_STRIPE_SETTLEMENT_ENABLED']],
  ['billing-service', 'BILLING_STRIPE_SETTLEMENT_ENABLED', ['BILLING_STRIPE_API_KEY', 'BILLING_STRIPE_WEBHOOK_SECRETS', 'BILLING_STRIPE_TEAM_PRICE_IDS']],
  ['billing-service', 'BILLING_NEW_FREE_LIMITS_ENABLED', ['BILLING_USAGE_ENABLED']],
  ['billing-service', 'BILLING_SALES_REQUESTS_ENABLED', ['BILLING_USAGE_ENABLED', 'IDENTITY_SERVICE_URL', 'INTERNAL_TOKEN_PRIVATE_JWK']],
  ['billing-service', 'BILLING_USAGE_ENABLED', ['ORGANIZATION_SERVICE_URL', 'STORAGE_SERVICE_URL', 'INTERNAL_TOKEN_PRIVATE_JWK']],
  ['billing-service', 'BILLING_ORGANIZATION_DELETION_ENABLED', ['ORGANIZATION_SERVICE_URL', 'INTERNAL_TOKEN_PRIVATE_JWK']],
  ['api-gateway', 'API_CALLS_QUOTA_ENFORCED', ['API_USAGE_METERING_ENABLED']],
  ['api-gateway', 'API_USAGE_METERING_ENABLED', ['NATS_URL']],
  ['identity-service', 'IDENTITY_MEMBER_ACTIVITY_ENABLED', ['IDENTITY_ORGANIZATION_DELETION_ENABLED']],
  ['identity-service', 'IDENTITY_ORGANIZATION_DELETION_ENABLED', ['ORGANIZATION_SERVICE_URL']],
  ['organization-service', 'ORGANIZATION_DELETION_ENABLED', ['SEARCH_PROJECTION_CURSOR_SECRET']],
  ['notification-service', 'NOTIFICATION_ORGANIZATION_DELETION_ENABLED', ['ORGANIZATION_SERVICE_URL', 'IDENTITY_SERVICE_URL', 'INTERNAL_TOKEN_PRIVATE_JWK']],
  ['task-service', 'TASK_IMPORTS_ENABLED', ['STORAGE_SERVICE_URL', 'TASK_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK']],
  ['storage-service', 'STORAGE_ENTITLEMENT_RECONCILIATION_ENABLED', ['BILLING_SERVICE_URL', 'STORAGE_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK']],
  ['storage-service', 'STORAGE_ORGANIZATION_DELETION_ENABLED', ['ORGANIZATION_SERVICE_URL', 'STORAGE_SERVICE_INTERNAL_TOKEN_PRIVATE_JWK']],
  ['storage-service', 'STORAGE_IMPORTS_ENABLED', ['S3_ENDPOINT', 'TASK_SERVICE_INTERNAL_TOKEN_PUBLIC_JWKS']],
  ['automation-service', 'AUTOMATION_ORGANIZATION_DELETION_ENABLED', ['ORGANIZATION_SERVICE_URL', 'INTERNAL_TOKEN_PRIVATE_JWK']],
  ['automation-service', 'AUTOMATION_RUNS_QUOTA_ENFORCED', ['BILLING_SERVICE_URL', 'INTERNAL_TOKEN_PRIVATE_JWK']],
  ['automation-service', 'AUTOMATION_TASK_TRIGGERS_ENABLED', ['TASK_SERVICE_URL', 'INTERNAL_TOKEN_PRIVATE_JWK']],
  ['automation-service', 'AUTOMATION_COMMENT_AND_NOTIFICATION_ACTIONS_ENABLED', ['TASK_SERVICE_URL', 'INTERNAL_TOKEN_PRIVATE_JWK']],
  ['integration-service', 'INTEGRATION_ORGANIZATION_DELETION_ENABLED', ['ORGANIZATION_SERVICE_URL', 'INTERNAL_TOKEN_PRIVATE_JWK']],
  ['document-service', 'DOCUMENT_ORGANIZATION_DELETION_ENABLED', ['ORGANIZATION_SERVICE_URL', 'INTERNAL_TOKEN_PRIVATE_JWK']],
  ['search-service', 'SEARCH_ORGANIZATION_DELETION_ENABLED', ['MEILI_URL', 'MEILI_API_KEY']],
];
for (const [label, stack] of [['.env.example', services], ['the Compose defaults', defaultStack], ['the upgraded previous .env', upgradedStack]]) {
  for (const [name, variable, needs] of startupRequirements) {
    const { environment } = stack[name];
    if (environment[variable] !== 'true') continue;
    for (const need of needs) {
      if (environment[need] === undefined || environment[need] === '' || environment[need] === 'false') {
        fail(`${name} ${variable} is on without ${need} with ${label}`);
      }
    }
  }
}
// The previous .env.example set BILLING_SEAT_DECREASE_ENABLED=true with the settlement off. A
// compose/.env copied from it keeps that line over the fallback, so billing-service refuses to
// start (the conflict the upgrade step of docs/development.md removes); deleting the line, or
// turning the settlement on, gives a consistent pair.
const pair = (stack) => {
  const { BILLING_SEAT_DECREASE_ENABLED: decreases, BILLING_STRIPE_SETTLEMENT_ENABLED: settlement } = stack['billing-service'].environment;
  return `${decreases}/${settlement}`;
};
if (pair(previousStack) !== 'true/false') fail('the previous .env no longer reproduces the seat decreases conflict');
if (pair(upgradedStack) !== 'false/false') fail('the upgraded previous .env does not leave the seat decreases off');
if (pair(settledStack) !== 'true/true') fail('the previous .env with the settlement on is not consistent');
// The previous example also set the other three switches on. Kept as explicit lines, they stay on
// when a workstation later turns their prerequisite off, and the service refuses to start; deleted
// as documented, each follows its prerequisite.
const dependents = [
  ['BILLING_USAGE_ENABLED', 'billing-service', 'BILLING_NEW_FREE_LIMITS_ENABLED'],
  ['BILLING_USAGE_ENABLED', 'billing-service', 'BILLING_SALES_REQUESTS_ENABLED'],
  ['IDENTITY_ORGANIZATION_DELETION_ENABLED', 'identity-service', 'IDENTITY_MEMBER_ACTIVITY_ENABLED'],
];
for (const [prerequisite, name, variable] of dependents) {
  const kept = withoutPrerequisite('previous', prerequisite)[name].environment;
  if (kept[prerequisite] !== 'false' || kept[variable] !== 'true') {
    fail(`the previous .env no longer reproduces ${variable} on with ${prerequisite} off`);
  }
  const followed = withoutPrerequisite('upgraded', prerequisite)[name].environment;
  if (followed[prerequisite] !== 'false' || followed[variable] !== 'false') {
    fail(`the upgraded previous .env keeps ${variable} on with ${prerequisite} off`);
  }
}
// The publishers of what notification-service e-mails, and task-service for the automation
// triggers, start once those consumers are ready: their durables start from new events.
for (const name of ['identity-service', 'organization-service', 'billing-service', 'task-service']) {
  const dependency = services[name].depends_on?.['notification-service'];
  if (dependency?.condition !== 'service_healthy' || dependency.required === false) {
    fail(`${name} does not wait for notification-service`);
  }
}
const automation = services['task-service'].depends_on?.['automation-service'];
if (automation?.condition !== 'service_healthy' || automation.required !== false) {
  fail('task-service does not wait for automation-service when it runs');
}
if ('MEMBER_ACTIVITY_EVENTS_ENABLED' in services['organization-service'].environment) {
  fail('organization-service still has MEMBER_ACTIVITY_EVENTS_ENABLED');
}// The browser posts signed forms to Garage from the web application, another origin: Traefik
// answers its CORS for that origin only, with the Traefik port when it is not the default one.
const corsOrigins = (labels) =>
  labels['traefik.http.middlewares.garage-cors.headers.accesscontrolalloworiginlist'].split(',').sort().join();
const garage = services.garage.labels;
if (garage['traefik.http.routers.garage.middlewares'] !== 'garage-cors' ||
    corsOrigins(garage) !== 'http://app.cadenway.localhost,http://app.cadenway.localhost:80' ||
    !garage['traefik.http.middlewares.garage-cors.headers.accesscontrolallowmethods'].split(',').includes('POST')) {
  fail('Garage CORS');
}
const ported = portedStack.garage.labels;
if (corsOrigins(ported) !== 'http://app.cadenway.localhost,http://app.cadenway.localhost:8080') {
  fail('Garage CORS on another Traefik port');
}
// Social sign-in (docs/service-environment.md#social-sign-in): declared, and empty, so every
// provider stays off, unless a workstation sets its own.
if (services['identity-service'].environment.SOCIAL_SIGN_IN_CONFIG !== '') fail('social sign-in');
// Linked sign-in providers (docs/service-environment.md#linked-sign-in-providers): the gateway sends
// the browser back to the exact routes of the web application, the link one beside the sign-in
// one, as it requires at start-up, both on the web application's origin in ALLOWED_ORIGINS, which
// they follow when a workstation changes DOMAIN or PUBLIC_SCHEME.
const continuations = (stack) => {
  const gatewayEnv = stack['api-gateway'].environment;
  return [gatewayEnv.ALLOWED_ORIGINS.split(',')[0], gatewayEnv.FEDERATED_CONTINUATION_URL,
    gatewayEnv.FEDERATED_LINK_CONTINUATION_URL].join(' ');
};
const onOrigin = (origin) =>
  `${origin} ${origin}/auth/federated/continue ${origin}/account/security/sign-in-providers/continue`;
if (continuations(services) !== onOrigin('http://app.cadenway.localhost')) fail('federated continuations');
if (continuations(domainStack) !== onOrigin('https://app.example.test')) {
  fail('federated continuations on another domain and scheme');
}
// The known limit of a second stack (docs/development.md#local-setup): ALLOWED_ORIGINS carries no
// Traefik port, so the continuations of a stack on port 8080 still name the first stack's web
// application, and that stack cannot complete a federated sign-in or a link.
if (continuations(portedStack) !== onOrigin('http://app.cadenway.localhost')) {
  fail('federated continuations on another Traefik port');
}
// SSO re-authentication (docs/service-environment.md#sso-re-authentication): .env.example sets the
// continuation on the origin of the sign-in one, which the gateway requires, and the identity
// switch stays off. Compose gives the continuation no default, so a compose/.env without the line,
// or with the federated sign-in turned off, leaves it empty and the gateway starts.
const reauthentication = (stack) => stack['api-gateway'].environment.FEDERATED_REAUTHENTICATION_CONTINUATION_URL;
if (reauthentication(services) !== 'http://app.cadenway.localhost/auth/reauthentication/continue') fail('re-authentication continuation');
if (reauthentication(domainStack) !== 'https://app.example.test/auth/reauthentication/continue') {
  fail('re-authentication continuation on another domain and scheme');
}
if (reauthentication(federatedOnStack) !== '') fail('re-authentication continuation defaults to a value');
if (federatedOnStack['api-gateway'].environment.FEDERATED_CONTINUATION_URL !== 'http://app.cadenway.localhost/auth/federated/continue') {
  fail('the sign-in continuation without the re-authentication line');
}
if (federatedOffStack['api-gateway'].environment.FEDERATED_CONTINUATION_URL !== '' ||
    reauthentication(federatedOffStack) !== '') {
  fail('a re-authentication continuation without the sign-in one');
}
const disabledGateway = federatedDisabledStack['api-gateway'].environment;
if (['FEDERATED_CONTINUATION_URL', 'FEDERATED_LINK_CONTINUATION_URL', 'FEDERATED_REAUTHENTICATION_CONTINUATION_URL']
  .some((variable) => disabledGateway[variable] !== '')) {
  fail('the documented way to disable the federated sign-in leaves a continuation set');
}
if (services['identity-service'].environment.IDENTITY_SSO_REAUTHENTICATION_ENABLED !== 'false') fail('SSO re-authentication switch');
// The broker grants the two e-mail durables, so their switch is on.
if (services['notification-service'].environment.SIGN_IN_PROVIDER_EMAILS_ENABLED !== 'true') fail('sign-in provider e-mails');
if (services['billing-service'].environment.BILLING_STRIPE_WEBHOOK_MODE !== 'test') fail('Stripe mode');
// With metering on, the gateway publishes its usage event as its own NATS user, granted that event
// only (docs/service-environment.md#monthly-usage-metering).
const gatewayNats = services['api-gateway'].environment;
if (gatewayNats.NATS_USER !== 'api-gateway' || gatewayNats.NATS_URL !== 'nats://nats:4222' ||
    !gatewayNats.NATS_PASSWORD) fail('api-gateway NATS connection');
if (!services['api-gateway'].depends_on?.['nats-streams']) fail('api-gateway does not wait for the streams');
for (const [name, variable] of [
  ['organization-service', 'SEARCH_PROJECTION_CURSOR_SECRET'], ['organization-service', 'BILLING_AUTHORITY_CURSOR_SECRET'],
  ['organization-service', 'INVITATION_LINK_SECRET'],
  ['task-service', 'SEARCH_PROJECTION_CURSOR_SECRET'], ['document-service', 'SEARCH_PROJECTION_CURSOR_SECRET'],
  ['storage-service', 'SEARCH_PROJECTION_CURSOR_SECRET'], ['storage-service', 'BILLING_PROJECTION_CURSOR_SECRET'],
  ['search-service', 'SEARCH_PALETTE_CURSOR_SECRET'],
]) {
  const value = services[name].environment[variable];
  if (!value || Buffer.from(value, 'base64url').length !== 32 || Buffer.from(value, 'base64url').toString('base64url') !== value) fail(`${name} ${variable}`);
}
if (!/^[a-f0-9]{64}$/.test(services['automation-service'].environment.AUTOMATION_CURSOR_SIGNING_KEY)) fail('automation cursor key');
const receipt = JSON.parse(services['storage-service'].environment.STORAGE_UPLOAD_RECEIPT_KEYS);
if (receipt.keys.length !== 1 || receipt.activeKeyId !== receipt.keys[0].id || Buffer.from(receipt.keys[0].key, 'base64url').length !== 32 || Buffer.from(receipt.keys[0].key, 'base64url').toString('base64url') !== receipt.keys[0].key) fail('storage receipt keyring');
const storage = services['storage-service'].environment;
if (storage.S3_ENDPOINT !== 'http://garage:3900') fail('storage endpoint');
// The public endpoint carries the Traefik port, which the S3 client drops from signed URLs when it
// is the default one, so a second stack on another port signs URLs that reach its own Garage.
if (storage.S3_PUBLIC_ENDPOINT !== 'http://s3.cadenway.localhost:80') fail('storage public endpoint');
if (portedStack['storage-service'].environment.S3_PUBLIC_ENDPOINT !== 'http://s3.cadenway.localhost:8080') {
  fail('storage public endpoint on another Traefik port');
}
if (storage.S3_BUCKET !== 'cadenway-local' || !storage.S3_ACCESS_KEY_ID.startsWith('GK')) fail('bucket');
const notification = services['notification-service'].environment;
if (notification.SMTP_HOST !== 'mailpit' || notification.SMTP_PORT !== '1025') fail('SMTP');
const search = services['search-service'].environment;
if (search.MEILI_URL !== 'http://meilisearch:7700' || !search.MEILI_API_KEY) fail('Meilisearch');
// The relying party is the host of the web application, also its only origin.
const identity = services['identity-service'].environment;
if (identity.WEBAUTHN_RP_ID !== 'app.cadenway.localhost') fail('WebAuthn relying party');
if (identity.WEBAUTHN_ORIGINS !== 'http://app.cadenway.localhost') fail('WebAuthn origins');
console.log('wired');
JS
) || true
check 'trusted issuers, private keys, addresses, switches, SMTP, S3, Garage CORS, Meilisearch and WebAuthn' '[[ $OUT == wired ]]'

echo '=== 4. the update feed restarts when its configuration changes'
OUT=$(sed -n 's/^ *NGINX_CONF_SHA256: *//p' updates.yaml)
check 'NGINX_CONF_SHA256 is the hash of updates/nginx.conf' \
  '[[ $OUT == $(sha256sum updates/nginx.conf | cut -c1-64) ]]'

echo '=== 5. the update feed is a project of its own on a host, part of the stack locally'
# The backends' model never holds the feed: a feed definition that does not load or start must not
# hold back a backend, and an agent that predates the feed must not wait for it.
OUT=$(grep -c 'updates.yaml' compose.yaml) || true
check 'compose.yaml does not include the feed' '[[ $OUT == 0 ]]'
OUT=$(DOMAIN=example.com docker compose -f updates.yaml config --services 2>/dev/null) || OUT=error
check 'updates.yaml alone defines the feed' '[[ $OUT == desktop-updates ]]'
# The agent names the router after the environment and the domain: two containers of one feed
# serving two domains during a change of domain never declare one router with two Host rules.
OUT=$(DOMAIN=new.example CADENWAY_DESKTOP_FEED_ROUTE=desktop-updates-staging-new-example \
  docker compose -f updates.yaml config --format json 2>/dev/null |
  jq -r '.services["desktop-updates"].labels | keys[] | select(startswith("traefik.http."))' |
  sort | tr '\n' ' ') || OUT=error
check 'the router and service carry the name the agent gives' \
  '[[ $OUT == "traefik.http.routers.desktop-updates-staging-new-example.rule traefik.http.services.desktop-updates-staging-new-example.loadbalancer.server.port " ]]'
OUT=$(jq -r '.services["desktop-updates"].volumes[] | select(.target == "/srv/desktop") | .source' \
  "$WORK/config.json" 2>/dev/null) || OUT=error
check 'the local stack starts it with the staging manifest' '[[ $OUT == */environments/staging/desktop ]]'

exit "$FAILED"
