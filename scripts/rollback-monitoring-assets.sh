#!/usr/bin/env bash
set -Eeuo pipefail

readonly ASSET_ROOT="${MONITORING_ASSET_ROOT:-/opt/catchnexttrading/monitoring}"
readonly START_SCRIPT="${MONITORING_START_SCRIPT:-/opt/catchnexttrading/runtime/scripts/start-monitoring.sh}"

if [[ ${EUID} -ne 0 ]] && {
  [[ -z "${MONITORING_ASSET_ROOT:-}" ]] ||
    [[ -z "${MONITORING_START_SCRIPT:-}" ]]
}; then
  echo "Run with sudo: sudo bash $0" >&2
  exit 1
fi
for link in current previous; do
  [[ -L "${ASSET_ROOT}/${link}" ]] || {
    echo "Monitoring ${link} release link is missing." >&2
    exit 1
  }
done

previous_target="$(readlink "${ASSET_ROOT}/previous")"
current_target="$(readlink "${ASSET_ROOT}/current")"
for target in "${previous_target}" "${current_target}"; do
  [[ "${target}" =~ ^releases/[0-9a-f]{40}(-[0-9a-f]{12})?$ ]] || {
    echo "Monitoring release link is outside the release root: ${target}" >&2
    exit 1
  }
  release="${ASSET_ROOT}/${target}"
  [[ -d "${release}" && -s "${release}/manifest.json" ]] || {
    echo "Monitoring release is invalid: ${release}" >&2
    exit 1
  }
  release_id="${target#releases/}"
  release_sha="$(jq -r .source_sha "${release}/manifest.json")"
  render_config_sha256="$(jq -r '.render_config_sha256 // empty' "${release}/manifest.json")"
  expected_release_id="${release_sha}"
  if [[ -n "${render_config_sha256}" ]]; then
    expected_release_id="${release_sha}-${render_config_sha256:0:12}"
  fi
  [[ "${release_id}" == "${expected_release_id}" ]] || {
    echo "Monitoring release manifest does not match its directory: ${release}" >&2
    exit 1
  }
done

previous_release_id="${previous_target#releases/}"
cleanup() {
  rm -f -- "${ASSET_ROOT}/current.next" "${ASSET_ROOT}/previous.next"
}
trap cleanup EXIT
cleanup
ln -s "${previous_target}" "${ASSET_ROOT}/current.next"
ln -s "${current_target}" "${ASSET_ROOT}/previous.next"
mv -Tf -- "${ASSET_ROOT}/current.next" "${ASSET_ROOT}/current"
mv -Tf -- "${ASSET_ROOT}/previous.next" "${ASSET_ROOT}/previous"
trap - EXIT

bash "${START_SCRIPT}"
echo "Monitoring assets rolled back to ${previous_release_id}."
