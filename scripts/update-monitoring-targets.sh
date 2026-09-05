#!/usr/bin/env bash
set -Eeuo pipefail

readonly STATE_ROOT="${MONITORING_STATE_ROOT:-/opt/catchnexttrading/state/monitoring}"
readonly TARGET_ROOT="${STATE_ROOT}/targets"
readonly CONFIG_FILE="${MONITORING_CONFIG_FILE:-/etc/catchnexttrading/monitoring.env}"

env_value() {
  local key="$1"
  awk -v key="${key}" 'index($0, key "=") == 1 { print substr($0, length(key) + 2); exit }' "${CONFIG_FILE}"
}

is_running() {
  [[ "$(docker inspect "$1" --format '{{.State.Running}}' 2>/dev/null || true)" == "true" ]]
}

write_targets() {
  local service="$1"
  local container_prefix="$2"
  local instance_prefix="$3"
  local port="$4"
  local enabled="$5"
  local result='[]'
  local color container instance temporary
  if [[ "${enabled}" == "true" ]]; then
    for color in blue green; do
      container="${container_prefix}-${color}"
      instance="${instance_prefix}-${color}"
      if is_running "${container}"; then
        result="$(jq \
          --arg target "${container}:${port}" \
          --arg service "${service}" \
          --arg instance "${instance}" \
          --arg slot "${color}" \
          '. + [{targets:[$target],labels:{service:$service,environment:"prod",instance:$instance,deployment_slot:$slot}}]' \
          <<< "${result}")"
      fi
    done
  fi
  temporary="$(mktemp "${TARGET_ROOT}/.${service}.XXXXXX")"
  printf '%s\n' "${result}" > "${temporary}"
  chmod 0644 "${temporary}"
  mv -Tf -- "${temporary}" "${TARGET_ROOT}/${service}.json"
}

install -d -m 0755 "${TARGET_ROOT}"
write_targets weasel-api weasel-api weasel-api 8080 true
search_enabled="false"
if [[ -s "${CONFIG_FILE}" ]]; then
  search_enabled="$(env_value SEARCH_MONITORING_ENABLED)"
fi
write_targets search-engine analyize-server search-engine 8000 "${search_enabled:-false}"

echo "Monitoring targets refreshed. Search enabled: ${search_enabled:-false}"
