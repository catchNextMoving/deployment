#!/usr/bin/env bash
set -Eeuo pipefail

readonly STATE_ROOT="${CATCHNEXT_STATE_ROOT:-/opt/catchnexttrading/state}"
readonly STATE_FILE="${STATE_ROOT}/analyize-server.env"
readonly LOCK_FILE="${STATE_ROOT}/deployment.lock"
readonly SEARCH_GATEWAY_CONTAINER="${SEARCH_GATEWAY_CONTAINER:-catchnext-search-gateway}"
readonly READINESS_ATTEMPTS="${SEARCH_RECOVERY_READINESS_ATTEMPTS:-60}"
readonly GATEWAY_ATTEMPTS="${SEARCH_RECOVERY_GATEWAY_ATTEMPTS:-10}"
readonly RETRY_INTERVAL_SECONDS="${SEARCH_RECOVERY_RETRY_INTERVAL_SECONDS:-2}"
readonly REASON="${1:-PostgreSQL restarted}"

state_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "${STATE_FILE}" | head -n 1
}

expected_port() {
  case "$1" in
    blue) echo 18000 ;;
    green) echo 18001 ;;
    *) return 1 ;;
  esac
}

wait_for_search_readiness() {
  local port="$1"
  local attempt

  for ((attempt = 1; attempt <= READINESS_ATTEMPTS; attempt++)); do
    if curl --fail --silent --show-error --max-time 3 \
      "http://127.0.0.1:${port}/api/v1/health/readiness" >/dev/null; then
      return 0
    fi
    sleep "${RETRY_INTERVAL_SECONDS}"
  done
  return 1
}

wait_for_gateway_readiness() {
  local attempt

  for ((attempt = 1; attempt <= GATEWAY_ATTEMPTS; attempt++)); do
    if docker exec "${SEARCH_GATEWAY_CONTAINER}" \
      wget -q -T 3 -t 1 -O /dev/null \
      http://127.0.0.1:8000/api/v1/health/readiness; then
      return 0
    fi
    sleep "${RETRY_INTERVAL_SECONDS}"
  done
  return 1
}

[[ -d "${STATE_ROOT}" ]] || {
  echo "Deployment state directory is missing: ${STATE_ROOT}" >&2
  exit 1
}

if [[ "${SEARCH_RECOVERY_LOCK_HELD:-false}" != "true" ]]; then
  exec 9>"${LOCK_FILE}"
  flock 9
fi

if [[ ! -s "${STATE_FILE}" ]]; then
  echo "No active analyize-server deployment; skipped PostgreSQL restart recovery."
  exit 0
fi

service="$(state_value service)"
color="$(state_value color)"
port="$(state_value port)"
resolved_port="$(expected_port "${color}")" || {
  echo "Invalid analyize-server color in ${STATE_FILE}: ${color}" >&2
  exit 1
}

[[ "${service}" == "analyize-server" && "${port}" == "${resolved_port}" ]] || {
  echo "Invalid analyize-server deployment state: ${STATE_FILE}" >&2
  exit 1
}

container="analyize-server-${color}"
[[ "$(docker inspect "${container}" --format '{{.State.Running}}' 2>/dev/null || true)" == "true" ]] || {
  echo "Active analyize-server container is not running: ${container}" >&2
  exit 1
}

echo "Restarting ${container} after PostgreSQL lifecycle change: ${REASON}"
docker restart --time 30 "${container}" >/dev/null

if ! wait_for_search_readiness "${port}"; then
  echo "analyize-server did not become ready after PostgreSQL restart recovery: ${container}" >&2
  exit 1
fi

[[ "$(docker inspect "${SEARCH_GATEWAY_CONTAINER}" --format '{{.State.Running}}' 2>/dev/null || true)" == "true" ]] || {
  echo "Search gateway container is not running: ${SEARCH_GATEWAY_CONTAINER}" >&2
  exit 1
}

if ! wait_for_gateway_readiness; then
  echo "Search gateway could not reach the recovered analyize-server: ${container}" >&2
  exit 1
fi

echo "PostgreSQL restart recovery completed for ${container}."
