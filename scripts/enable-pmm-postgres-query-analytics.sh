#!/usr/bin/env bash
set -Eeuo pipefail

readonly CONFIG_ROOT="${MONITORING_CONFIG_ROOT:-/etc/catchnexttrading}"
readonly POSTGRES_CONTAINER="${MONITORING_POSTGRES_CONTAINER:-catchnext-postgres}"
SCRIPT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_ROOT
readonly SEARCH_RECOVERY_SCRIPT="${SEARCH_RECOVERY_SCRIPT:-${SCRIPT_ROOT}/recover-search-after-postgres-restart.sh}"
readonly STATE_ROOT="${CATCHNEXT_STATE_ROOT:-/opt/catchnexttrading/state}"
readonly DEPLOYMENT_LOCK_FILE="${STATE_ROOT}/deployment.lock"

if [[ ${EUID} -ne 0 ]]; then
  echo "Run with sudo: sudo bash $0" >&2
  exit 1
fi

env_value() {
  local key="$1"
  local file="$2"
  awk -v key="${key}" 'index($0, key "=") == 1 { print substr($0, length(key) + 2); exit }' "${file}"
}

for file in infra.env monitoring.env; do
  [[ -s "${CONFIG_ROOT}/${file}" ]] || {
    echo "Missing configuration: ${CONFIG_ROOT}/${file}" >&2
    exit 1
  }
done
[[ -d "${STATE_ROOT}" ]] || {
  echo "Deployment state directory is missing: ${STATE_ROOT}" >&2
  exit 1
}
exec 9>"${DEPLOYMENT_LOCK_FILE}"
flock 9

[[ "$(docker inspect "${POSTGRES_CONTAINER}" --format '{{.State.Running}}' 2>/dev/null || true)" == "true" ]] || {
  echo "PostgreSQL container is not running." >&2
  exit 1
}

postgres_user="$(env_value POSTGRES_USER "${CONFIG_ROOT}/infra.env")"
postgres_database="$(env_value POSTGRES_DB "${CONFIG_ROOT}/infra.env")"
postgres_password="$(env_value POSTGRES_PASSWORD "${CONFIG_ROOT}/infra.env")"
[[ -n "${postgres_user}" && -n "${postgres_database}" && -n "${postgres_password}" ]] || {
  echo "Required PostgreSQL values are missing." >&2
  exit 1
}

psql_query() {
  local query="$1"
  docker exec --env PGPASSWORD="${postgres_password}" --env QUERY="${query}" \
    "${POSTGRES_CONTAINER}" sh -ec \
    'exec psql --no-psqlrc --set=ON_ERROR_STOP=1 --tuples-only --no-align --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" --command "$QUERY"'
}

available="$(psql_query "select count(*) from pg_available_extensions where name = 'pg_stat_statements'")"
[[ "${available}" == "1" ]] || {
  echo "pg_stat_statements is not available in the running PostgreSQL image." >&2
  exit 1
}

preload="$(psql_query "show shared_preload_libraries")"
if [[ ",${preload// /}," != *",pg_stat_statements,"* ]]; then
  new_preload="${preload// /}"
  new_preload="${new_preload:+${new_preload},}pg_stat_statements"
  docker exec \
    --interactive \
    --env PGPASSWORD="${postgres_password}" \
    "${POSTGRES_CONTAINER}" \
    psql --no-psqlrc --set=ON_ERROR_STOP=1 \
      --username "${postgres_user}" --dbname "${postgres_database}" \
      --set=preload="${new_preload}" <<'SQL'
ALTER SYSTEM SET shared_preload_libraries = :'preload';
SQL

  echo "Restarting PostgreSQL once to preload pg_stat_statements."
  docker restart "${POSTGRES_CONTAINER}" >/dev/null
  ready="false"
  for _ in {1..60}; do
    if [[ "$(docker inspect "${POSTGRES_CONTAINER}" --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}' 2>/dev/null || true)" == "healthy" ]]; then
      ready="true"
      break
    fi
    sleep 2
  done
  [[ "${ready}" == "true" ]] || {
    echo "PostgreSQL did not become healthy after enabling pg_stat_statements." >&2
    exit 1
  }
  [[ -f "${SEARCH_RECOVERY_SCRIPT}" ]] || {
    echo "Search recovery script is missing: ${SEARCH_RECOVERY_SCRIPT}" >&2
    exit 1
  }
  SEARCH_RECOVERY_LOCK_HELD=true \
    bash "${SEARCH_RECOVERY_SCRIPT}" "pg_stat_statements preload restarted PostgreSQL"
fi

docker exec --env PGPASSWORD="${postgres_password}" \
  "${POSTGRES_CONTAINER}" \
  psql --no-psqlrc --set=ON_ERROR_STOP=1 \
    --username "${postgres_user}" --dbname "${postgres_database}" \
    --command 'CREATE EXTENSION IF NOT EXISTS pg_stat_statements' >/dev/null

[[ "$(psql_query "select count(*) from pg_stat_statements")" =~ ^[0-9]+$ ]] || {
  echo "pg_stat_statements verification failed." >&2
  exit 1
}

echo "PostgreSQL Query Analytics prerequisites are enabled."
