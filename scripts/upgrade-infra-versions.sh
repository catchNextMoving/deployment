#!/usr/bin/env bash
set -Eeuo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPOSITORY_ROOT
readonly RUNTIME_ROOT="/opt/catchnexttrading/runtime"
readonly CONFIG_FILE="/etc/catchnexttrading/infra.env"
readonly CONFIG_BACKUP="/etc/catchnexttrading/infra.env.pre-pg18-redis82"
readonly COMPOSE_FILE="${RUNTIME_ROOT}/compose/infra.yml"
readonly COMPOSE_BACKUP="${RUNTIME_ROOT}/compose/infra.yml.pre-pg18-redis82"
readonly RUNNER_USER="cnt-auto-deploy"
readonly TARGET_POSTGRES_IMAGE="pgvector/pgvector:pg18"
readonly TARGET_REDIS_IMAGE="redis:8.2-alpine"
readonly SEARCH_RECOVERY_SCRIPT="${REPOSITORY_ROOT}/scripts/recover-search-after-postgres-restart.sh"
readonly STATE_ROOT="${CATCHNEXT_STATE_ROOT:-/opt/catchnexttrading/state}"
readonly DEPLOYMENT_LOCK_FILE="${STATE_ROOT}/deployment.lock"

if [[ ${EUID} -ne 0 ]]; then
  echo "Run with sudo: sudo bash $0" >&2
  exit 1
fi

[[ -d "${STATE_ROOT}" ]] || {
  echo "Deployment state directory is missing: ${STATE_ROOT}" >&2
  exit 1
}
exec 9>"${DEPLOYMENT_LOCK_FILE}"
flock 9

if grep -qx "POSTGRES_IMAGE=${TARGET_POSTGRES_IMAGE}" "${CONFIG_FILE}" &&
   grep -qx "REDIS_IMAGE=${TARGET_REDIS_IMAGE}" "${CONFIG_FILE}"; then
  echo "Infrastructure configuration already targets PostgreSQL 18 and Redis 8.2."
  exit 0
fi

for container in catchnext-postgres catchnext-session-redis catchnext-search-redis; do
  docker inspect "${container}" >/dev/null
done

user_table_count="$(
  docker exec catchnext-postgres sh -ec     'psql --no-psqlrc --tuples-only --no-align --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" --command "select count(*) from pg_catalog.pg_tables where schemaname not in ('\''pg_catalog'\'', '\''information_schema'\'')"'
)"
[[ "${user_table_count}" == "0" ]] || {
  echo "PostgreSQL contains user tables; automatic empty-database replacement is refused." >&2
  exit 1
}

for container in catchnext-session-redis catchnext-search-redis; do
  key_count="$(docker exec "${container}" sh -ec 'redis-cli --no-auth-warning -a "$REDIS_PASSWORD" dbsize')"
  [[ "${key_count}" == "0" ]] || {
    echo "${container} contains keys; automatic replacement is refused." >&2
    exit 1
  }
done

docker pull "${TARGET_POSTGRES_IMAGE}"
docker pull "${TARGET_REDIS_IMAGE}"

install -o root -g "${RUNNER_USER}" -m 0640 "${CONFIG_FILE}" "${CONFIG_BACKUP}"
install -o "${RUNNER_USER}" -g "${RUNNER_USER}" -m 0644 "${COMPOSE_FILE}" "${COMPOSE_BACKUP}"

rollback() {
  local exit_code=$?
  trap - ERR
  echo "Upgrade failed; restoring PostgreSQL 16 and Redis 7.4 containers." >&2
  docker compose --env-file "${CONFIG_FILE}" --file "${COMPOSE_FILE}" down >/dev/null 2>&1 || true
  install -o root -g "${RUNNER_USER}" -m 0640 "${CONFIG_BACKUP}" "${CONFIG_FILE}"
  install -o "${RUNNER_USER}" -g "${RUNNER_USER}" -m 0644 "${COMPOSE_BACKUP}" "${COMPOSE_FILE}"
  docker compose --env-file "${CONFIG_FILE}" --file "${COMPOSE_FILE}" up --detach --wait
  if ! SEARCH_RECOVERY_LOCK_HELD=true \
    bash "${SEARCH_RECOVERY_SCRIPT}" "infrastructure upgrade rollback restarted PostgreSQL"; then
    echo "Infrastructure was restored, but analyize-server recovery failed." >&2
  fi
  exit "${exit_code}"
}
trap rollback ERR

docker compose --env-file "${CONFIG_FILE}" --file "${COMPOSE_FILE}" down

temporary_config="$(mktemp)"
sed   -e "s|^POSTGRES_IMAGE=.*|POSTGRES_IMAGE=${TARGET_POSTGRES_IMAGE}|"   -e "s|^REDIS_IMAGE=.*|REDIS_IMAGE=${TARGET_REDIS_IMAGE}|"   "${CONFIG_FILE}" > "${temporary_config}"
install -o root -g "${RUNNER_USER}" -m 0640 "${temporary_config}" "${CONFIG_FILE}"
rm -f -- "${temporary_config}"

bash "${REPOSITORY_ROOT}/scripts/sync-runtime.sh"
docker compose --env-file "${CONFIG_FILE}" --file "${COMPOSE_FILE}" up --detach --wait

docker exec catchnext-postgres postgres --version | grep -Eq 'PostgreSQL\) 18\.'
for container in catchnext-session-redis catchnext-search-redis; do
  docker exec "${container}" redis-server --version | grep -Eq 'v=8\.2\.'
done
SEARCH_RECOVERY_LOCK_HELD=true \
  bash "${SEARCH_RECOVERY_SCRIPT}" "infrastructure version upgrade restarted PostgreSQL"

trap - ERR
echo "Infrastructure upgrade completed."
echo "The previous empty PostgreSQL 16 and Redis 7.4 volumes were preserved for rollback."
