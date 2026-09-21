#!/usr/bin/env bash
set -Eeuo pipefail
umask 0077

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPOSITORY_ROOT
readonly RUNNER_USER="cnt-auto-deploy"
readonly CONFIG_ROOT="/etc/catchnexttrading"
readonly SECRET_ROOT="${CONFIG_ROOT}/monitoring"
readonly STATE_ROOT="/opt/catchnexttrading/state/monitoring"
readonly ASSET_ROOT="/opt/catchnexttrading/monitoring"

if [[ ${EUID} -ne 0 ]]; then
  echo "Run with sudo: sudo bash $0" >&2
  exit 1
fi
if ! id "${RUNNER_USER}" >/dev/null 2>&1; then
  echo "Runner account does not exist: ${RUNNER_USER}" >&2
  exit 1
fi
for file in infra.env weasel.env analyize.env; do
  [[ -s "${CONFIG_ROOT}/${file}" ]] || {
    echo "Run bootstrap-runtime.sh before monitoring bootstrap." >&2
    exit 1
  }
done

env_value() {
  local key="$1"
  local file="$2"
  awk -v key="${key}" 'index($0, key "=") == 1 { print substr($0, length(key) + 2); exit }' "${file}"
}

set_env_value() {
  local key="$1"
  local value="$2"
  local file="$3"
  local temporary
  temporary="$(mktemp "${file}.tmp.XXXXXX")"
  if ! awk -v key="${key}" -v value="${value}" '
    BEGIN { found = 0 }
    index($0, key "=") == 1 { print key "=" value; found = 1; next }
    { print }
    END { if (!found) print key "=" value }
  ' "${file}" > "${temporary}"; then
    rm -f -- "${temporary}"
    return 1
  fi
  if ! chown root:"${RUNNER_USER}" "${temporary}" ||
    ! chmod 0640 "${temporary}" ||
    ! mv -f -- "${temporary}" "${file}"; then
    rm -f -- "${temporary}"
    return 1
  fi
}

runner_gid="$(id -g "${RUNNER_USER}")"
install -d -o root -g "${RUNNER_USER}" -m 0750 "${SECRET_ROOT}"
install -d -o "${RUNNER_USER}" -g "${RUNNER_USER}" -m 0750 \
  "${STATE_ROOT}" "${ASSET_ROOT}" "${ASSET_ROOT}/releases"
install -d -o "${RUNNER_USER}" -g "${RUNNER_USER}" -m 0755 "${STATE_ROOT}/targets"
install -d -o root -g root -m 0755 "${STATE_ROOT}/textfile"

if [[ ! -s "${CONFIG_ROOT}/monitoring.env" ]]; then
  grafana_password="$(openssl rand -hex 32)"
  pmm_admin_password="$(openssl rand -hex 32)"
  postgres_monitor_password="$(openssl rand -hex 32)"
  weasel_monitoring_password="$(openssl rand -hex 32)"
  search_monitoring_password="$(openssl rand -hex 32)"
  temporary="$(mktemp "${CONFIG_ROOT}/monitoring.env.tmp.XXXXXX")"
  if ! sed \
    -e "s|^GRAFANA_ADMIN_PASSWORD=.*|GRAFANA_ADMIN_PASSWORD=${grafana_password}|" \
    -e "s|^PMM_ADMIN_PASSWORD=.*|PMM_ADMIN_PASSWORD=${pmm_admin_password}|" \
    -e "s|^POSTGRES_MONITOR_PASSWORD=.*|POSTGRES_MONITOR_PASSWORD=${postgres_monitor_password}|" \
    -e "s|^MONITORING_GID=.*|MONITORING_GID=${runner_gid}|" \
    -e "s|^WEASEL_MONITORING_PASSWORD=.*|WEASEL_MONITORING_PASSWORD=${weasel_monitoring_password}|" \
    -e "s|^SEARCH_MONITORING_PASSWORD=.*|SEARCH_MONITORING_PASSWORD=${search_monitoring_password}|" \
    "${REPOSITORY_ROOT}/config/monitoring.env.example" > "${temporary}"; then
    rm -f -- "${temporary}"
    exit 1
  fi
  if ! chown root:"${RUNNER_USER}" "${temporary}" ||
    ! chmod 0640 "${temporary}" ||
    ! mv -f -- "${temporary}" "${CONFIG_ROOT}/monitoring.env"; then
    rm -f -- "${temporary}"
    exit 1
  fi
fi

for key in \
  PMM_SERVER_IMAGE PMM_CLIENT_IMAGE PMM_DATA_RETENTION \
  PMM_METRICS_RESOLUTION PMM_STORAGE_BUDGET_BYTES; do
  if [[ -z "$(env_value "${key}" "${CONFIG_ROOT}/monitoring.env")" ]]; then
    set_env_value \
      "${key}" \
      "$(env_value "${key}" "${REPOSITORY_ROOT}/config/monitoring.env.example")" \
      "${CONFIG_ROOT}/monitoring.env"
  fi
done
if [[ -z "$(env_value PMM_ADMIN_PASSWORD "${CONFIG_ROOT}/monitoring.env")" ]]; then
  set_env_value PMM_ADMIN_PASSWORD "$(openssl rand -hex 32)" "${CONFIG_ROOT}/monitoring.env"
fi
if [[ -z "$(env_value PMM_BIND_ADDRESS "${CONFIG_ROOT}/monitoring.env")" ]]; then
  pmm_bind_address="$(env_value GRAFANA_BIND_ADDRESS "${CONFIG_ROOT}/monitoring.env")"
  set_env_value PMM_BIND_ADDRESS "${pmm_bind_address:-127.0.0.1}" "${CONFIG_ROOT}/monitoring.env"
fi

weasel_monitoring_password="$(env_value WEASEL_MONITORING_PASSWORD "${CONFIG_ROOT}/monitoring.env")"
search_monitoring_password="$(env_value SEARCH_MONITORING_PASSWORD "${CONFIG_ROOT}/monitoring.env")"
loki_storage_budget_bytes="$(env_value LOKI_STORAGE_BUDGET_BYTES "${CONFIG_ROOT}/monitoring.env")"
pmm_storage_budget_bytes="$(env_value PMM_STORAGE_BUDGET_BYTES "${CONFIG_ROOT}/monitoring.env")"
if [[ -z "${loki_storage_budget_bytes}" ]]; then
  set_env_value LOKI_STORAGE_BUDGET_BYTES 10737418240 "${CONFIG_ROOT}/monitoring.env"
  loki_storage_budget_bytes=10737418240
fi
[[ "${loki_storage_budget_bytes}" =~ ^[1-9][0-9]*$ ]] || {
  echo "LOKI_STORAGE_BUDGET_BYTES must be a positive integer." >&2
  exit 1
}
[[ "${pmm_storage_budget_bytes}" =~ ^[1-9][0-9]*$ ]] || {
  echo "PMM_STORAGE_BUDGET_BYTES must be a positive integer." >&2
  exit 1
}
set_env_value MONITORING_GID "${runner_gid}" "${CONFIG_ROOT}/monitoring.env"

[[ -n "${weasel_monitoring_password}" && -n "${search_monitoring_password}" ]] || {
  echo "Monitoring passwords are missing from ${CONFIG_ROOT}/monitoring.env" >&2
  exit 1
}

printf '%s\n' "${weasel_monitoring_password}" > "${SECRET_ROOT}/weasel-password"
printf '%s\n' "${search_monitoring_password}" > "${SECRET_ROOT}/search-password"
chown root:"${RUNNER_USER}" "${SECRET_ROOT}/weasel-password" "${SECRET_ROOT}/search-password"
chmod 0640 "${SECRET_ROOT}/weasel-password" "${SECRET_ROOT}/search-password"

set_env_value MONITORING_ENABLED true "${CONFIG_ROOT}/weasel.env"
set_env_value MONITORING_PASSWORD "${weasel_monitoring_password}" "${CONFIG_ROOT}/weasel.env"
set_env_value MONITORING_ENVIRONMENT prod "${CONFIG_ROOT}/weasel.env"

set_env_value MONITORING_ENABLED true "${CONFIG_ROOT}/analyize.env"
set_env_value MONITORING_USERNAME prometheus "${CONFIG_ROOT}/analyize.env"
set_env_value MONITORING_PASSWORD "${search_monitoring_password}" "${CONFIG_ROOT}/analyize.env"
set_env_value MONITORING_JSON_LOGS true "${CONFIG_ROOT}/analyize.env"
set_env_value MONITORING_ENVIRONMENT prod "${CONFIG_ROOT}/analyize.env"
set_env_value MONITORING_LOG_FILE "" "${CONFIG_ROOT}/analyize.env"

for target in weasel-api search-engine; do
  if [[ ! -e "${STATE_ROOT}/targets/${target}.json" ]]; then
    printf '[]\n' > "${STATE_ROOT}/targets/${target}.json"
  fi
done
chown "${RUNNER_USER}:${RUNNER_USER}" "${STATE_ROOT}/targets/"*.json
chmod 0644 "${STATE_ROOT}/targets/"*.json

bash "${REPOSITORY_ROOT}/scripts/sync-runtime.sh"

for unit in \
  catchnext-monitoring-storage-metrics.service \
  catchnext-monitoring-storage-metrics.timer \
  catchnext-pmm-recovery.service; do
  install -o root -g root -m 0644 \
    "${REPOSITORY_ROOT}/systemd/${unit}" "/etc/systemd/system/${unit}"
done
systemctl daemon-reload
systemctl enable catchnext-pmm-recovery.service

echo "Monitoring bootstrap completed."
echo "Next: sync-monitoring-assets.sh <main-server-source-sha>"
