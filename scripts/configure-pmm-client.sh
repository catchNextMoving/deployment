#!/usr/bin/env bash
set -Eeuo pipefail
umask 0077

readonly RUNTIME_ROOT="${MONITORING_RUNTIME_ROOT:-/opt/catchnexttrading/runtime}"
readonly CONFIG_ROOT="${MONITORING_CONFIG_ROOT:-/etc/catchnexttrading}"
readonly POSTGRES_CONTAINER="${MONITORING_POSTGRES_CONTAINER:-catchnext-postgres}"
readonly PMM_CLIENT_CONTAINER="${MONITORING_PMM_CLIENT_CONTAINER:-catchnext-pmm-client}"
readonly PMM_SERVER_CONTAINER="${MONITORING_PMM_SERVER_CONTAINER:-catchnext-pmm-server}"
readonly COMPOSE_FILE="${RUNTIME_ROOT}/compose/monitoring.yml"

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

pmm_admin_password="$(env_value PMM_ADMIN_PASSWORD "${CONFIG_ROOT}/monitoring.env")"
postgres_monitor_password="$(env_value POSTGRES_MONITOR_PASSWORD "${CONFIG_ROOT}/monitoring.env")"
postgres_database="$(env_value POSTGRES_DB "${CONFIG_ROOT}/infra.env")"
[[ -n "${pmm_admin_password}" && -n "${postgres_monitor_password}" && -n "${postgres_database}" ]] || {
  echo "PMM or PostgreSQL monitoring values are missing." >&2
  exit 1
}

printf '%s\n' "${pmm_admin_password}" |
  docker exec --interactive "${PMM_SERVER_CONTAINER}" sh -ec '
    IFS= read -r password
    exec change-admin-password "${password}"
  ' >/dev/null

query_analytics_ready="$(docker exec "${POSTGRES_CONTAINER}" sh -ec '
  exec psql --no-psqlrc --tuples-only --no-align \
    --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" \
    --command "select (position('\''pg_stat_statements'\'' in current_setting('\''shared_preload_libraries'\'')) > 0 and exists (select 1 from pg_extension where extname = '\''pg_stat_statements'\''))::int"
')"
[[ "${query_analytics_ready}" == "1" ]] || {
  echo "PostgreSQL Query Analytics is not ready." >&2
  echo "Run enable-pmm-postgres-query-analytics.sh before starting PMM." >&2
  exit 1
}

compose() {
  docker compose \
    --env-file "${CONFIG_ROOT}/infra.env" \
    --env-file "${CONFIG_ROOT}/monitoring.env" \
    --file "${COMPOSE_FILE}" "$@"
}

client_status() {
  docker exec "${PMM_CLIENT_CONTAINER}" \
    /usr/local/percona/pmm/bin/pmm-admin status --wait=5s >/dev/null 2>&1
}

compose up --detach --force-recreate pmm-client >/dev/null 2>&1 || true
connected="false"
for _ in {1..12}; do
  if client_status; then
    connected="true"
    break
  fi
  sleep 2
done

if [[ "${connected}" != "true" ]]; then
  compose stop pmm-client >/dev/null 2>&1 || true
  compose run --rm --no-deps \
    --env PMM_AGENT_SERVER_ADDRESS=pmm-server:8443 \
    --env PMM_AGENT_SERVER_USERNAME=admin \
    --env PMM_AGENT_SERVER_PASSWORD="${pmm_admin_password}" \
    --env PMM_AGENT_SERVER_INSECURE_TLS=1 \
    --entrypoint /usr/local/percona/pmm/bin/pmm-agent \
    pmm-client \
    setup \
      --config-file=/usr/local/percona/pmm/config/pmm-agent.yaml \
      --server-address=pmm-server:8443 \
      --server-username=admin \
      --server-insecure-tls \
      --force \
      --metrics-mode=push \
      postgres container catchnext-postgres-prod
  compose up --detach --force-recreate pmm-client >/dev/null

  connected="false"
  for _ in {1..30}; do
    if client_status; then
      connected="true"
      break
    fi
    sleep 2
  done
  [[ "${connected}" == "true" ]] || {
    echo "PMM Client did not connect to PMM Server." >&2
    exit 1
  }
fi

service_inventory="$(docker exec "${PMM_CLIENT_CONTAINER}" \
  /usr/local/percona/pmm/bin/pmm-admin inventory list services \
    --service-type=postgresql --json)"
if ! jq --exit-status \
  '.. | objects | select((.service_name? // .serviceName? // .name? // "") == "catchnext-postgres-prod")' \
  <<< "${service_inventory}" >/dev/null; then
  docker exec \
    --env POSTGRES_MONITOR_PASSWORD="${postgres_monitor_password}" \
    --env POSTGRES_DATABASE="${postgres_database}" \
    "${PMM_CLIENT_CONTAINER}" sh -ec '
      exec /usr/local/percona/pmm/bin/pmm-admin add postgresql \
        catchnext-postgres-prod postgres:5432 \
        --username=weasel_monitor \
        --password="${POSTGRES_MONITOR_PASSWORD}" \
        --database="${POSTGRES_DATABASE}" \
        --query-source=pgstatements \
        --metrics-mode=push \
        --environment=prod \
        --cluster=catchnext-production \
        --max-exporter-connections=3 \
        --connection-timeout=5s
    '
fi

docker exec "${PMM_CLIENT_CONTAINER}" \
  /usr/local/percona/pmm/bin/pmm-admin status --wait=10s >/dev/null
echo "PMM Client and production PostgreSQL monitoring are configured."
