#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_ROOT
readonly RUNTIME_ROOT="${CATCHNEXT_RUNTIME_ROOT:-/opt/catchnexttrading/runtime}"
readonly CONFIG_FILE="${CATCHNEXT_INFRA_CONFIG_FILE:-/etc/catchnexttrading/infra.env}"
readonly POSTGRES_CONTAINER="${CATCHNEXT_POSTGRES_CONTAINER:-catchnext-postgres}"
readonly SEARCH_RECOVERY_SCRIPT="${SEARCH_RECOVERY_SCRIPT:-${SCRIPT_ROOT}/recover-search-after-postgres-restart.sh}"
readonly STATE_ROOT="${CATCHNEXT_STATE_ROOT:-/opt/catchnexttrading/state}"
readonly DEPLOYMENT_LOCK_FILE="${STATE_ROOT}/deployment.lock"

[[ -s "${CONFIG_FILE}" ]] || {
  echo "Missing configuration: ${CONFIG_FILE}" >&2
  exit 1
}
if grep -Eq '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=.*change-me' "${CONFIG_FILE}"; then
  echo "Unresolved change-me value: ${CONFIG_FILE}" >&2
  exit 1
fi

[[ -d "${STATE_ROOT}" ]] || {
  echo "Deployment state directory is missing: ${STATE_ROOT}" >&2
  exit 1
}
exec 9>"${DEPLOYMENT_LOCK_FILE}"
flock 9

postgres_generation_before="$(
  docker inspect "${POSTGRES_CONTAINER}" \
    --format '{{.Id}}|{{.State.StartedAt}}' 2>/dev/null || true
)"

docker compose \
  --env-file "${CONFIG_FILE}" \
  --file "${RUNTIME_ROOT}/compose/infra.yml" \
  up --detach --wait
docker exec "${POSTGRES_CONTAINER}" sh -ec \
  'psql --no-psqlrc --set=ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" --command "create extension if not exists vector"'

postgres_generation_after="$(
  docker inspect "${POSTGRES_CONTAINER}" \
    --format '{{.Id}}|{{.State.StartedAt}}'
)"
if [[ "${postgres_generation_before}" != "${postgres_generation_after}" ]]; then
  [[ -f "${SEARCH_RECOVERY_SCRIPT}" ]] || {
    echo "Search recovery script is missing: ${SEARCH_RECOVERY_SCRIPT}" >&2
    exit 1
  }
  SEARCH_RECOVERY_LOCK_HELD=true \
    bash "${SEARCH_RECOVERY_SCRIPT}" "start-infra changed the PostgreSQL container generation"
fi
