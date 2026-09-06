#!/usr/bin/env bash
set -Eeuo pipefail

readonly SOURCE_REPOSITORY="catchNextMoving/main-server"
readonly DEFAULT_BRANCH="main"
readonly ASSET_ROOT="${MONITORING_ASSET_ROOT:-/opt/catchnexttrading/monitoring}"
readonly RENDER_CONFIG="${MONITORING_RENDER_CONFIG:-/opt/catchnexttrading/runtime/monitoring/render.production.json}"
readonly MONITORING_CONFIG="${MONITORING_CONFIG_FILE:-/etc/catchnexttrading/monitoring.env}"
readonly INFRA_CONFIG="${MONITORING_INFRA_CONFIG_FILE:-/etc/catchnexttrading/infra.env}"
readonly RUNTIME_USER="cnt-auto-deploy"
readonly API_STATUS_CONFIGURATOR="$(dirname -- "${BASH_SOURCE[0]}")/configure-api-status-dashboard.py"

usage() {
  echo "Usage: $0 <40-character-main-server-sha> [--allow-unreleased]" >&2
  exit 2
}

[[ $# -ge 1 && $# -le 2 ]] || usage
source_sha="$1"
allow_unreleased="false"
if [[ $# -eq 2 ]]; then
  [[ "$2" == "--allow-unreleased" ]] || usage
  allow_unreleased="true"
fi
[[ "${source_sha}" =~ ^[0-9a-f]{40}$ ]] || {
  echo "Invalid source SHA: ${source_sha}" >&2
  exit 2
}
if [[ "${allow_unreleased}" == "true" && "${ASSET_ROOT}" == "/opt/catchnexttrading/monitoring" ]]; then
  echo "--allow-unreleased is forbidden for the production monitoring asset root." >&2
  exit 1
fi
[[ -s "${RENDER_CONFIG}" ]] || {
  echo "Missing render configuration: ${RENDER_CONFIG}" >&2
  exit 1
}
[[ -s "${MONITORING_CONFIG}" ]] || {
  echo "Missing monitoring configuration: ${MONITORING_CONFIG}" >&2
  exit 1
}
[[ -s "${INFRA_CONFIG}" ]] || {
  echo "Missing infrastructure configuration: ${INFRA_CONFIG}" >&2
  exit 1
}

gh_as_calling_user() {
  if [[ ${EUID} -eq 0 && -n "${SUDO_USER:-}" && "${SUDO_USER}" != root ]]; then
    if [[ -n "${GH_TOKEN:-}" ]]; then
      sudo --preserve-env=GH_TOKEN -u "${SUDO_USER}" -- gh "$@"
    else
      sudo -u "${SUDO_USER}" -- gh "$@"
    fi
  else
    gh "$@"
  fi
}

resolved_sha="$(gh_as_calling_user api "repos/${SOURCE_REPOSITORY}/commits/${source_sha}" --jq .sha)"
[[ "${resolved_sha}" == "${source_sha}" ]] || {
  echo "GitHub resolved a different commit: ${resolved_sha}" >&2
  exit 1
}

if [[ "${allow_unreleased}" != "true" ]]; then
  comparison="$(gh_as_calling_user api "repos/${SOURCE_REPOSITORY}/compare/${source_sha}...${DEFAULT_BRANCH}" --jq .status)"
  if [[ "${comparison}" != "ahead" && "${comparison}" != "identical" ]]; then
    echo "Source SHA is not contained in ${SOURCE_REPOSITORY}:${DEFAULT_BRANCH}." >&2
    echo "Use --allow-unreleased only for a non-production rehearsal." >&2
    exit 1
  fi
fi

env_value() {
  local key="$1"
  local file="$2"
  awk -v key="${key}" 'index($0, key "=") == 1 { print substr($0, length(key) + 2); exit }' \
    "${file}"
}

grafana_bind_address="$(env_value GRAFANA_BIND_ADDRESS "${MONITORING_CONFIG}")"
pmm_bind_address="$(env_value PMM_BIND_ADDRESS "${MONITORING_CONFIG}")"
postgres_database="$(env_value POSTGRES_DB "${INFRA_CONFIG}")"
postgres_username="$(env_value POSTGRES_USER "${INFRA_CONFIG}")"
grafana_bind_address="${grafana_bind_address:-127.0.0.1}"
pmm_bind_address="${pmm_bind_address:-127.0.0.1}"
[[ -n "${postgres_database}" && -n "${postgres_username}" ]] || {
  echo "PostgreSQL database or username is missing from ${INFRA_CONFIG}." >&2
  exit 1
}

effective_render_config="$(mktemp)"
temporary_root=""
staging=""
cleanup() {
  rm -f -- "${effective_render_config}"
  if [[ -n "${temporary_root}" && -d "${temporary_root}" ]]; then
    rm -rf -- "${temporary_root}"
  fi
  if [[ -n "${staging}" && -d "${staging}" ]]; then
    rm -rf -- "${staging}"
  fi
}
trap cleanup EXIT

api_status_sha256="$(sha256sum "${API_STATUS_CONFIGURATOR}" | awk '{print $1}')"

jq \
  --arg grafana_url "http://${grafana_bind_address}:13000" \
  --arg pmm_url "http://${pmm_bind_address}:18081" \
  --arg database "${postgres_database}" \
  --arg username "${postgres_username}" \
  --arg api_status_sha256 "${api_status_sha256}" \
  '.GRAFANA_URL = $grafana_url | .PMM_URL = $pmm_url | .DATABASE = $database | .USERNAME = $username | .API_STATUS_SHA256 = $api_status_sha256' \
  "${RENDER_CONFIG}" > "${effective_render_config}"
render_config_sha256="$(sha256sum "${effective_render_config}" | awk '{print $1}')"
release_id="${source_sha}-${render_config_sha256:0:12}"

install -d -m 0750 "${ASSET_ROOT}" "${ASSET_ROOT}/releases"
release="${ASSET_ROOT}/releases/${release_id}"
if [[ ! -d "${release}" ]]; then
  temporary_root="$(mktemp -d)"
  staging="$(mktemp -d "${ASSET_ROOT}/releases/.${release_id}.staging.XXXXXX")"

  gh_as_calling_user api \
    -H 'Accept: application/vnd.github+json' \
    "repos/${SOURCE_REPOSITORY}/tarball/${source_sha}" > "${temporary_root}/source.tar.gz"
  mkdir "${temporary_root}/source"
  tar --extract --gzip --no-same-owner --no-same-permissions \
    --file "${temporary_root}/source.tar.gz" --directory "${temporary_root}/source"
  source_root="$(find "${temporary_root}/source" -mindepth 1 -maxdepth 1 -type d -print -quit)"
  [[ -n "${source_root}" && -s "${source_root}/monitoring/render.py" ]] || {
    echo "Downloaded commit does not contain the monitoring renderer." >&2
    exit 1
  }

  python3 "${source_root}/monitoring/render.py" \
    --config "${effective_render_config}" \
    --output "${staging}" \
    --components grafana alerts pmm
  python3 "${API_STATUS_CONFIGURATOR}" "${staging}/grafana/dashboards/overview.json"
  install -d -m 0750 "${staging}/postgres"
  install -m 0640 "${source_root}/monitoring/local/postgres/queries.yml" \
    "${staging}/postgres/queries.yml"

  find "${staging}/grafana/dashboards" -type f -name '*.json' -print0 \
    | xargs -0 -r jq empty
  find "${staging}/pmm/dashboards" -type f -name '*.json' -print0 \
    | xargs -0 -r jq empty
  jq -n \
    --arg repository "${SOURCE_REPOSITORY}" \
    --arg source_sha "${source_sha}" \
    --arg render_config_sha256 "${render_config_sha256}" \
    --arg rendered_at "$(date --iso-8601=seconds)" \
    '{source_repository:$repository,source_sha:$source_sha,render_config_sha256:$render_config_sha256,rendered_at:$rendered_at}' \
    > "${staging}/manifest.json"

  chmod -R a=rX,u+w "${staging}"
  mv -- "${staging}" "${release}"
  staging=""
  rm -rf -- "${temporary_root}"
  temporary_root=""
fi

[[ "$(jq -r .source_sha "${release}/manifest.json")" == "${source_sha}" ]] || {
  echo "Existing monitoring release manifest is invalid: ${release}" >&2
  exit 1
}
[[ "$(jq -r .render_config_sha256 "${release}/manifest.json")" == "${render_config_sha256}" ]] || {
  echo "Existing monitoring render configuration is invalid: ${release}" >&2
  exit 1
}

old_target=""
if [[ -L "${ASSET_ROOT}/current" ]]; then
  old_target="$(readlink "${ASSET_ROOT}/current")"
  [[ "${old_target}" =~ ^releases/[0-9a-f]{40}(-[0-9a-f]{12})?$ && -d "${ASSET_ROOT}/${old_target}" ]] || {
    echo "Current monitoring release link is invalid: ${old_target}" >&2
    exit 1
  }
fi
rm -f -- "${ASSET_ROOT}/current.next"
ln -s "releases/${release_id}" "${ASSET_ROOT}/current.next"
mv -Tf -- "${ASSET_ROOT}/current.next" "${ASSET_ROOT}/current"
if [[ -n "${old_target}" && "${old_target}" != "releases/${release_id}" ]]; then
  rm -f -- "${ASSET_ROOT}/previous"
  ln -s "${old_target}" "${ASSET_ROOT}/previous"
fi

if id "${RUNTIME_USER}" >/dev/null 2>&1 && [[ ${EUID} -eq 0 ]]; then
  chown -R "${RUNTIME_USER}:${RUNTIME_USER}" "${release}"
  chown -h "${RUNTIME_USER}:${RUNTIME_USER}" "${ASSET_ROOT}/current"
  [[ ! -L "${ASSET_ROOT}/previous" ]] || chown -h "${RUNTIME_USER}:${RUNTIME_USER}" "${ASSET_ROOT}/previous"
fi

trap - EXIT
rm -f -- "${effective_render_config}"

echo "Monitoring assets selected: ${SOURCE_REPOSITORY}@${source_sha} (${render_config_sha256:0:12})"
