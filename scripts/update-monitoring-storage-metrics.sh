#!/usr/bin/env bash
set -Eeuo pipefail

readonly CONFIG_FILE="${MONITORING_CONFIG_FILE:-/etc/catchnexttrading/monitoring.env}"
readonly METRIC_ROOT="${MONITORING_TEXTFILE_ROOT:-/opt/catchnexttrading/state/monitoring/textfile}"
readonly LOKI_CONTAINER="${MONITORING_LOKI_CONTAINER:-catchnext-loki}"

if [[ ${EUID} -ne 0 ]] && {
  [[ -z "${MONITORING_CONFIG_FILE:-}" ]] ||
    [[ -z "${MONITORING_TEXTFILE_ROOT:-}" ]] ||
    [[ -z "${MONITORING_LOKI_CONTAINER:-}" ]]
}; then
  echo "Run with sudo: sudo bash $0" >&2
  exit 1
fi

env_value() {
  local key="$1"
  awk -v key="${key}" 'index($0, key "=") == 1 { print substr($0, length(key) + 2); exit }' \
    "${CONFIG_FILE}"
}

[[ -s "${CONFIG_FILE}" ]] || {
  echo "Missing monitoring configuration: ${CONFIG_FILE}" >&2
  exit 1
}
loki_budget_bytes="$(env_value LOKI_STORAGE_BUDGET_BYTES)"
[[ "${loki_budget_bytes}" =~ ^[1-9][0-9]*$ ]] || {
  echo "LOKI_STORAGE_BUDGET_BYTES must be a positive integer." >&2
  exit 1
}

loki_source="$(docker inspect "${LOKI_CONTAINER}" \
  --format '{{range .Mounts}}{{if eq .Destination "/loki"}}{{.Source}}{{end}}{{end}}')"
[[ -d "${loki_source}" ]] || {
  echo "Loki storage mount is unavailable: ${loki_source:-unknown}" >&2
  exit 1
}
loki_bytes="$(du --bytes --summarize -- "${loki_source}" | awk '{print $1}')"
[[ "${loki_bytes}" =~ ^[0-9]+$ ]] || {
  echo "Could not measure Loki storage usage." >&2
  exit 1
}

if [[ ${EUID} -eq 0 ]]; then
  install -d -o root -g root -m 0755 "${METRIC_ROOT}"
else
  install -d -m 0755 "${METRIC_ROOT}"
fi
temporary="$(mktemp "${METRIC_ROOT}/.storage.prom.XXXXXX")"
trap 'rm -f -- "${temporary}"' EXIT
{
  printf '# HELP catchnext_monitoring_storage_bytes Current monitoring storage usage in bytes.\n'
  printf '# TYPE catchnext_monitoring_storage_bytes gauge\n'
  printf 'catchnext_monitoring_storage_bytes{component="loki"} %s\n' "${loki_bytes}"
  printf '# HELP catchnext_monitoring_storage_budget_bytes Operational monitoring storage budget in bytes.\n'
  printf '# TYPE catchnext_monitoring_storage_budget_bytes gauge\n'
  printf 'catchnext_monitoring_storage_budget_bytes{component="loki"} %s\n' "${loki_budget_bytes}"
  printf '# HELP catchnext_monitoring_storage_metrics_timestamp_seconds Unix timestamp of the last successful storage measurement.\n'
  printf '# TYPE catchnext_monitoring_storage_metrics_timestamp_seconds gauge\n'
  printf 'catchnext_monitoring_storage_metrics_timestamp_seconds{component="loki"} %s\n' "$(date +%s)"
} > "${temporary}"
chmod 0644 "${temporary}"
mv -Tf -- "${temporary}" "${METRIC_ROOT}/catchnext-monitoring-storage.prom"
trap - EXIT
