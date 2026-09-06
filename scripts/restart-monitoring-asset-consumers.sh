#!/usr/bin/env bash
set -Eeuo pipefail

readonly RUNTIME_ROOT="${MONITORING_RUNTIME_ROOT:-/opt/catchnexttrading/runtime}"
readonly CONFIG_ROOT="${MONITORING_CONFIG_ROOT:-/etc/catchnexttrading}"
readonly ASSET_ROOT="${MONITORING_ASSET_ROOT:-/opt/catchnexttrading/monitoring}"

for file in infra.env monitoring.env; do
  [[ -s "${CONFIG_ROOT}/${file}" ]] || {
    echo "Missing configuration: ${CONFIG_ROOT}/${file}" >&2
    exit 1
  }
done
[[ -L "${ASSET_ROOT}/current" ]] || {
  echo "No monitoring asset release is selected." >&2
  exit 1
}

env_value() {
  local key="$1"
  awk -v key="${key}" 'index($0, key "=") == 1 { print substr($0, length(key) + 2); exit }' \
    "${CONFIG_ROOT}/monitoring.env"
}

grafana_bind_address="$(env_value GRAFANA_BIND_ADDRESS)"
pmm_bind_address="$(env_value PMM_BIND_ADDRESS)"
grafana_bind_address="${grafana_bind_address:-127.0.0.1}"
pmm_bind_address="${pmm_bind_address:-127.0.0.1}"
readonly GRAFANA_URL="http://${grafana_bind_address}:13000"
readonly PMM_URL="http://${pmm_bind_address}:18081"
readonly PROMETHEUS_URL="http://127.0.0.1:19090"

docker compose \
  --env-file "${CONFIG_ROOT}/infra.env" \
  --env-file "${CONFIG_ROOT}/monitoring.env" \
  --file "${RUNTIME_ROOT}/compose/monitoring.yml" \
  up --detach --force-recreate --no-deps \
    prometheus grafana pmm-server postgres-exporter

wait_for_url() {
  local name="$1"
  local url="$2"
  local max_attempts="${3:-60}"
  local attempt=0
  while (( attempt < max_attempts )); do
    attempt=$((attempt + 1))
    if curl --fail --silent --show-error --max-time 3 "${url}" >/dev/null; then
      return 0
    fi
    sleep 2
  done
  echo "${name} did not become ready: ${url}" >&2
  return 1
}

wait_for_url Prometheus "${PROMETHEUS_URL}/-/ready"
wait_for_url Grafana "${GRAFANA_URL}/api/health"
wait_for_url PMM "${PMM_URL}/v1/server/readyz" 180

grafana_admin_password="$(env_value GRAFANA_ADMIN_PASSWORD)"
pmm_admin_password="$(env_value PMM_ADMIN_PASSWORD)"
[[ -n "${grafana_admin_password}" && -n "${pmm_admin_password}" ]] || {
  echo "Grafana or PMM administrator password is missing." >&2
  exit 1
}

wait_for_dashboard() {
  local name="$1"
  local url="$2"
  local password="$3"
  local attempt=0
  while (( attempt < 30 )); do
    attempt=$((attempt + 1))
    if curl --fail --silent --show-error --max-time 3 \
      --user "admin:${password}" "${url}" >/dev/null; then
      return 0
    fi
    sleep 2
  done
  echo "${name} was not provisioned: ${url}" >&2
  return 1
}

dashboard_count=0
while IFS= read -r -d '' dashboard; do
  uid="$(jq -r '.uid // empty' "${dashboard}")"
  [[ -n "${uid}" ]] || {
    echo "Dashboard UID is missing: ${dashboard}" >&2
    exit 1
  }
  wait_for_dashboard \
    "Grafana dashboard ${uid}" \
    "${GRAFANA_URL}/api/dashboards/uid/${uid}" \
    "${grafana_admin_password}"
  dashboard_count=$((dashboard_count + 1))
done < <(find "${ASSET_ROOT}/current/grafana/dashboards" -type f -name '*.json' -print0)
(( dashboard_count > 0 )) || {
  echo "No Grafana dashboards were rendered." >&2
  exit 1
}

pmm_dashboard_count=0
while IFS= read -r -d '' dashboard; do
  uid="$(jq -r '.uid // empty' "${dashboard}")"
  [[ -n "${uid}" ]] || {
    echo "PMM dashboard UID is missing: ${dashboard}" >&2
    exit 1
  }
  wait_for_dashboard \
    "PMM dashboard ${uid}" \
    "${PMM_URL}/graph/api/dashboards/uid/${uid}" \
    "${pmm_admin_password}"
  pmm_dashboard_count=$((pmm_dashboard_count + 1))
done < <(find "${ASSET_ROOT}/current/pmm/dashboards" -type f -name '*.json' -print0)
(( pmm_dashboard_count > 0 )) || {
  echo "No PMM dashboards were rendered." >&2
  exit 1
}

docker inspect catchnext-postgres-exporter \
  --format '{{if .State.Running}}running{{end}}' | grep -Fxq running
echo "Monitoring asset consumers are using the selected release."
