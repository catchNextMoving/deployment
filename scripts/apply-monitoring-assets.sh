#!/usr/bin/env bash
set -Eeuo pipefail

readonly RUNTIME_ROOT="${MONITORING_RUNTIME_ROOT:-/opt/catchnexttrading/runtime}"
readonly STATE_ROOT="${MONITORING_STATE_ROOT:-/opt/catchnexttrading/state}"
readonly ASSET_ROOT="${MONITORING_ASSET_ROOT:-/opt/catchnexttrading/monitoring}"
readonly SYNC_SCRIPT="${RUNTIME_ROOT}/scripts/sync-monitoring-assets.sh"
readonly RESTART_SCRIPT="${RUNTIME_ROOT}/scripts/restart-monitoring-asset-consumers.sh"
readonly ROLLBACK_SCRIPT="${RUNTIME_ROOT}/scripts/rollback-monitoring-assets.sh"

usage() {
  echo "Usage: $0 <40-character-main-server-sha>" >&2
  exit 2
}

[[ $# -eq 1 ]] || usage
readonly source_sha="$1"
[[ "${source_sha}" =~ ^[0-9a-f]{40}$ ]] || usage

[[ -e "${STATE_ROOT}/monitoring-enabled" ]] || {
  echo "Monitoring is not enabled; skipped monitoring asset synchronization."
  exit 0
}
for script in "${SYNC_SCRIPT}" "${RESTART_SCRIPT}" "${ROLLBACK_SCRIPT}"; do
  [[ -x "${script}" ]] || {
    echo "Required monitoring script is unavailable: ${script}" >&2
    exit 1
  }
done
[[ -L "${ASSET_ROOT}/current" ]] || {
  echo "No monitoring asset release is selected." >&2
  exit 1
}

old_target="$(readlink "${ASSET_ROOT}/current")"
bash "${SYNC_SCRIPT}" "${source_sha}"
new_target="$(readlink "${ASSET_ROOT}/current")"

if bash "${RESTART_SCRIPT}"; then
  echo "Monitoring assets applied for main-server@${source_sha}."
  exit 0
fi

echo "Monitoring asset activation failed." >&2
if [[ "${new_target}" == "${old_target}" ]]; then
  echo "The selected release did not change; automatic asset rollback is unavailable." >&2
  exit 1
fi

echo "Rolling monitoring assets back to ${old_target}." >&2
MONITORING_ASSET_ROOT="${ASSET_ROOT}" \
MONITORING_START_SCRIPT="${RESTART_SCRIPT}" \
  bash "${ROLLBACK_SCRIPT}"
echo "The application deployment remains active, but monitoring assets were restored." >&2
exit 1
