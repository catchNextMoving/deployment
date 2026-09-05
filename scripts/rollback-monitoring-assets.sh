#!/usr/bin/env bash
set -Eeuo pipefail

readonly ASSET_ROOT="/opt/catchnexttrading/monitoring"

[[ -L "${ASSET_ROOT}/previous" ]] || {
  echo "No previous monitoring asset release is recorded." >&2
  exit 1
}
previous_target="$(readlink "${ASSET_ROOT}/previous")"
previous_release="${ASSET_ROOT}/${previous_target}"
[[ -d "${previous_release}" && -s "${previous_release}/manifest.json" ]] || {
  echo "Previous monitoring release is invalid: ${previous_release}" >&2
  exit 1
}
previous_sha="$(jq -r .source_sha "${previous_release}/manifest.json")"
[[ "${previous_sha}" =~ ^[0-9a-f]{40}$ ]] || {
  echo "Previous monitoring source SHA is invalid." >&2
  exit 1
}

current_target="$(readlink "${ASSET_ROOT}/current")"
rm -f -- "${ASSET_ROOT}/current.next" "${ASSET_ROOT}/previous.next"
ln -s "${previous_target}" "${ASSET_ROOT}/current.next"
ln -s "${current_target}" "${ASSET_ROOT}/previous.next"
mv -Tf -- "${ASSET_ROOT}/current.next" "${ASSET_ROOT}/current"
mv -Tf -- "${ASSET_ROOT}/previous.next" "${ASSET_ROOT}/previous"

bash /opt/catchnexttrading/runtime/scripts/start-monitoring.sh
echo "Monitoring assets rolled back to ${previous_sha}."
