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
  up --detach --force-recreate

wait_for_url() {
  local name="$1"
  local url="$2"
  local attempt=0
  while (( attempt < 60 )); do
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
wait_for_url Grafana http://127.0.0.1:13000/api/health
wait_for_url Loki http://127.0.0.1:13100/ready
wait_for_url Alloy http://127.0.0.1:12345/-/ready
wait_for_url Alloy http://127.0.0.1:12345/-/healthy
wait_for_url Alertmanager http://127.0.0.1:19093/-/ready

bash "${RUNTIME_ROOT}/scripts/update-monitoring-storage-metrics.sh"
touch "${STATE_ROOT}/monitoring-enabled"
chmod 0640 "${STATE_ROOT}/monitoring-enabled"
systemctl enable --now catchnext-monitoring-storage-metrics.timer

echo "Monitoring is running on loopback-only ports."
echo "Grafana: http://127.0.0.1:13000"
echo "Prometheus: http://127.0.0.1:19090"
