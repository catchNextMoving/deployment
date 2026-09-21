#!/usr/bin/env bash
set -Eeuo pipefail

readonly RUNTIME_ROOT="/opt/catchnexttrading/runtime"
readonly CONFIG_ROOT="/etc/catchnexttrading"
readonly STATE_ROOT="/opt/catchnexttrading/state"

if [[ ${EUID} -ne 0 ]]; then
  echo "Run with sudo: sudo bash $0" >&2
  exit 1
fi

for file in infra.env monitoring.env; do
  [[ -s "${CONFIG_ROOT}/${file}" ]] || {
    echo "Missing configuration: ${CONFIG_ROOT}/${file}" >&2
    exit 1
  }
  if grep -Eq '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=.*change-me' "${CONFIG_ROOT}/${file}"; then
    echo "Unresolved change-me value: ${CONFIG_ROOT}/${file}" >&2
    exit 1
  fi
done

env_value() {
  local key="$1"
  awk -v key="${key}" 'index($0, key "=") == 1 { print substr($0, length(key) + 2); exit }' \
    "${CONFIG_ROOT}/monitoring.env"
}

validate_bind_address() {
  local key="$1"
  local value="$2"
  case "${value}" in
    127.0.0.1|10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) ;;
    *)
      echo "${key} must be loopback or an RFC1918 IPv4 address." >&2
      exit 1
      ;;
  esac
  if [[ "${value}" != "127.0.0.1" ]] \
    && ! ip -4 -o address show | grep -Fq " ${value}/"; then
    echo "${key} is not assigned to this host: ${value}" >&2
    exit 1
  fi
}

grafana_bind_address="$(env_value GRAFANA_BIND_ADDRESS)"
pmm_bind_address="$(env_value PMM_BIND_ADDRESS)"
grafana_bind_address="${grafana_bind_address:-127.0.0.1}"
pmm_bind_address="${pmm_bind_address:-127.0.0.1}"
validate_bind_address GRAFANA_BIND_ADDRESS "${grafana_bind_address}"
validate_bind_address PMM_BIND_ADDRESS "${pmm_bind_address}"
readonly GRAFANA_URL="http://${grafana_bind_address}:13000"
readonly PMM_URL="http://${pmm_bind_address}:18081"

[[ -L /opt/catchnexttrading/monitoring/current ]] || {
  echo "No monitoring asset release is selected. Run sync-monitoring-assets.sh first." >&2
  exit 1
}

bash "${RUNTIME_ROOT}/scripts/configure-monitoring-database.sh"
bash "${RUNTIME_ROOT}/scripts/update-monitoring-targets.sh"

docker compose \
  --env-file "${CONFIG_ROOT}/infra.env" \
  --env-file "${CONFIG_ROOT}/monitoring.env" \
  --file "${RUNTIME_ROOT}/compose/monitoring.yml" \
  up --detach --force-recreate \
    prometheus grafana pmm-server loki alloy alertmanager \
    postgres-exporter redis-session-exporter redis-search-exporter node-exporter

bash "${RUNTIME_ROOT}/scripts/recover-pmm-after-unclean-shutdown.sh"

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

wait_for_url Prometheus http://127.0.0.1:19090/-/ready
wait_for_url Grafana "${GRAFANA_URL}/api/health"
wait_for_url PMM "${PMM_URL}/v1/server/readyz" 180
wait_for_url Loki http://127.0.0.1:13100/ready
wait_for_url Alloy http://127.0.0.1:12345/-/ready
wait_for_url Alloy http://127.0.0.1:12345/-/healthy
wait_for_url Alertmanager http://127.0.0.1:19093/-/ready

bash "${RUNTIME_ROOT}/scripts/configure-pmm-client.sh"
bash "${RUNTIME_ROOT}/scripts/update-monitoring-storage-metrics.sh"
touch "${STATE_ROOT}/monitoring-enabled"
chmod 0640 "${STATE_ROOT}/monitoring-enabled"
systemctl enable --now catchnext-monitoring-storage-metrics.timer

echo "Monitoring is running with restricted host bindings."
echo "Grafana: ${GRAFANA_URL}"
echo "PMM: ${PMM_URL}"
echo "Prometheus: http://127.0.0.1:19090"
