#!/usr/bin/env bash
set -Eeuo pipefail

readonly RUNTIME_ROOT="/opt/catchnexttrading/runtime"
readonly STATE_ROOT="/opt/catchnexttrading/state"
readonly FRONTEND_ROOT="/opt/catchnexttrading/frontend"
readonly LOCK_FILE="${STATE_ROOT}/deployment.lock"

usage() {
  echo "Usage: $0 <service> <image@sha256:digest> <source_repository> <source_sha>" >&2
  exit 2
}

[[ $# -eq 4 ]] || usage
service="$1"
image="$2"
source_repository="$3"
source_sha="$4"

case "${service}" in
  web-front)
    expected_image="ghcr.io/catchnextmoving/web-front"
    expected_repository="catchNextMoving/web-front"
    ;;
  weasel-api)
    expected_image="ghcr.io/catchnextmoving/weasel-api"
    expected_repository="catchNextMoving/main-server"
    ;;
  weasel-batch)
    expected_image="ghcr.io/catchnextmoving/weasel-batch"
    expected_repository="catchNextMoving/main-server"
    ;;
  analyize-server)
    expected_image="ghcr.io/catchnextmoving/analyize-server"
    expected_repository="catchNextMoving/analyize-server"
    ;;
  *)
    echo "Unsupported service: ${service}" >&2
    exit 2
    ;;
esac

[[ "${source_repository}" == "${expected_repository}" ]] || {
  echo "Unexpected source repository for ${service}: ${source_repository}" >&2
  exit 2
}
[[ "${source_sha}" =~ ^[0-9a-f]{40}$ ]] || {
  echo "Invalid source SHA: ${source_sha}" >&2
  exit 2
}
[[ "${image}" =~ ^${expected_image}@sha256:[0-9a-f]{64}$ ]] || {
  echo "Image must be the approved repository pinned by digest: ${image}" >&2
  exit 2
}

install -d -m 0750 "${STATE_ROOT}" "${STATE_ROOT}/pending" "${STATE_ROOT}/nginx"
exec 9>"${LOCK_FILE}"
flock 9

record_state() {
  local target="$1"
  local temporary
  temporary="$(mktemp "${target}.XXXXXX")"
  printf 'service=%s\nimage=%s\nsource_repository=%s\nsource_sha=%s\ndeployed_at=%s\n'     "${service}" "${image}" "${source_repository}" "${source_sha}" "$(date --iso-8601=seconds)"     > "${temporary}"
  mv -- "${temporary}" "${target}"
}

if [[ ! -e "${STATE_ROOT}/deployment-enabled" ]]; then
  record_state "${STATE_ROOT}/pending/${service}.env"
  echo "Runtime is not enabled yet; recorded the latest deployment request for ${service}."
  exit 0
fi

docker pull "${image}"

reload_nginx() {
  sudo /usr/sbin/nginx -t
  sudo /usr/bin/systemctl reload nginx
}

deploy_frontend() {
  local image_digest="${image##*@sha256:}"
  local release_id="${source_sha}-${image_digest}"
  local release="${FRONTEND_ROOT}/releases/${release_id}"
  local staging=""
  local container_id="" old_target=""

  cleanup_frontend_staging() {
    if [[ -n "${container_id}" ]]; then
      docker rm --force "${container_id}" >/dev/null 2>&1 || true
    fi
    if [[ -n "${staging}" && -d "${staging}" ]]; then
      rm -rf -- "${staging}"
    fi
  }
  trap cleanup_frontend_staging RETURN

  if [[ -L "${FRONTEND_ROOT}/current" ]]; then
    old_target="$(readlink "${FRONTEND_ROOT}/current")"
  fi

  if [[ -e "${release}" ]]; then
    [[ -d "${release}" && ! -L "${release}" && -s "${release}/index.html" ]] || {
      echo "Existing frontend release is invalid; refusing to replace it: ${release}" >&2
      return 1
    }
    echo "Reusing verified frontend release: ${release_id}"
  else
    staging="$(mktemp -d "${FRONTEND_ROOT}/releases/.${release_id}.staging.XXXXXX")"
    chmod 0750 "${staging}"
    container_id="$(docker create "${image}")"
    docker cp "${container_id}:/dist/." "${staging}/"
    docker rm --force "${container_id}" >/dev/null
    container_id=""

    [[ -s "${staging}/index.html" ]] || {
      echo "Frontend artifact does not contain /dist/index.html" >&2
      return 1
    }

    mv -T -- "${staging}" "${release}"
    staging=""
  fi

  rm -f -- "${FRONTEND_ROOT}/current.next"
  ln -s "releases/${release_id}" "${FRONTEND_ROOT}/current.next"
  mv -Tf -- "${FRONTEND_ROOT}/current.next" "${FRONTEND_ROOT}/current"

  if ! reload_nginx; then
    if [[ -n "${old_target}" ]]; then
      ln -s "${old_target}" "${FRONTEND_ROOT}/current.rollback"
      mv -Tf -- "${FRONTEND_ROOT}/current.rollback" "${FRONTEND_ROOT}/current"
      reload_nginx
    fi
    exit 1
  fi

  record_state "${STATE_ROOT}/web-front.env"
  trap - RETURN
}

deploy_blue_green() {
  local compose_file="$1"
  local compose_service="$2"
  local health_path="$3"
  local state_file="${STATE_ROOT}/${service}.env"
  local active_color="" target_color target_port upstream_file old_upstream="" attempt

  if [[ -s "${state_file}" ]]; then
    active_color="$(sed -n 's/^color=//p' "${state_file}" | head -n 1)"
  fi

  if [[ "${active_color}" == "blue" ]]; then
    target_color="green"
  else
    target_color="blue"
  fi

  case "${service}:${target_color}" in
    weasel-api:blue) target_port=18180 ;;
    weasel-api:green) target_port=18181 ;;
    analyize-server:blue) target_port=18000 ;;
    analyize-server:green) target_port=18001 ;;
    *) echo "No port mapping for ${service}:${target_color}" >&2; exit 1 ;;
  esac

  IMAGE="${image}" COLOR="${target_color}" HOST_PORT="${target_port}"     docker compose       --project-name "catchnext-${service}-${target_color}"       --file "${compose_file}"       up --detach --force-recreate "${compose_service}"

  for attempt in $(seq 1 60); do
    if curl --fail --silent --show-error --max-time 3       "http://127.0.0.1:${target_port}${health_path}" >/dev/null; then
      break
    fi
    if [[ "${attempt}" -eq 60 ]]; then
      echo "Health check failed for ${service} ${target_color}" >&2
      IMAGE="${image}" COLOR="${target_color}" HOST_PORT="${target_port}"         docker compose           --project-name "catchnext-${service}-${target_color}"           --file "${compose_file}"           down
      exit 1
    fi
    sleep 2
  done

  if [[ "${service}" == "weasel-api" ]]; then
    upstream_file="${STATE_ROOT}/nginx/api-upstream.conf"
  else
    upstream_file="${STATE_ROOT}/nginx/search-upstream.conf"
  fi
  [[ -f "${upstream_file}" ]] && old_upstream="$(<"${upstream_file}")"
  printf 'server 127.0.0.1:%s;\n' "${target_port}" > "${upstream_file}.next"
  mv -Tf -- "${upstream_file}.next" "${upstream_file}"

  if ! reload_nginx; then
    printf '%s\n' "${old_upstream}" > "${upstream_file}"
    reload_nginx
    exit 1
  fi

  {
    printf 'service=%s\n' "${service}"
    printf 'color=%s\n' "${target_color}"
    printf 'port=%s\n' "${target_port}"
    printf 'image=%s\n' "${image}"
    printf 'source_repository=%s\n' "${source_repository}"
    printf 'source_sha=%s\n' "${source_sha}"
    printf 'deployed_at=%s\n' "$(date --iso-8601=seconds)"
  } > "${state_file}.next"
  mv -Tf -- "${state_file}.next" "${state_file}"
}

case "${service}" in
  web-front)
    deploy_frontend
    ;;
  weasel-api)
    deploy_blue_green "${RUNTIME_ROOT}/compose/weasel-api.yml" weasel-api /actuator/health/readiness
    ;;
  analyize-server)
    deploy_blue_green "${RUNTIME_ROOT}/compose/analyize-server.yml" analyize-server /api/v1/health/readiness
    ;;
  weasel-batch)
    record_state "${STATE_ROOT}/weasel-batch.env"
    ;;
esac

rm -f -- "${STATE_ROOT}/pending/${service}.env"
echo "Deployment completed: ${service} ${source_sha}"
