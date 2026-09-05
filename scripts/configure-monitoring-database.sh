#!/usr/bin/env bash
set -Eeuo pipefail

readonly CONFIG_ROOT="${MONITORING_CONFIG_ROOT:-/etc/catchnexttrading}"
readonly POSTGRES_CONTAINER="${MONITORING_POSTGRES_CONTAINER:-catchnext-postgres}"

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
[[ "$(docker inspect "${POSTGRES_CONTAINER}" --format '{{.State.Running}}' 2>/dev/null || true)" == "true" ]] || {
  echo "PostgreSQL container is not running." >&2
  exit 1
}

postgres_user="$(env_value POSTGRES_USER "${CONFIG_ROOT}/infra.env")"
postgres_database="$(env_value POSTGRES_DB "${CONFIG_ROOT}/infra.env")"
postgres_password="$(env_value POSTGRES_PASSWORD "${CONFIG_ROOT}/infra.env")"
monitor_password="$(env_value POSTGRES_MONITOR_PASSWORD "${CONFIG_ROOT}/monitoring.env")"
[[ -n "${postgres_user}" && -n "${postgres_database}" && -n "${postgres_password}" && -n "${monitor_password}" ]] || {
  echo "Required PostgreSQL monitoring values are missing." >&2
  exit 1
}

docker exec \
  --interactive \
  --env PGPASSWORD="${postgres_password}" \
  --env MONITOR_PASSWORD="${monitor_password}" \
  "${POSTGRES_CONTAINER}" \
  psql --no-psqlrc --set=ON_ERROR_STOP=1 \
    --username "${postgres_user}" --dbname "${postgres_database}" \
    --set=monitor_password="${monitor_password}" <<'SQL'
SELECT 'CREATE ROLE weasel_monitor LOGIN'
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'weasel_monitor') \gexec
ALTER ROLE weasel_monitor WITH LOGIN PASSWORD :'monitor_password';
ALTER ROLE weasel_monitor SET default_transaction_read_only = on;
ALTER ROLE weasel_monitor SET statement_timeout = '10s';
GRANT pg_monitor TO weasel_monitor;
SQL

echo "PostgreSQL monitoring role is configured."
