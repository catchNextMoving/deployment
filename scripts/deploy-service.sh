#!/usr/bin/env bash
set -Eeuo pipefail

readonly RUNTIME_ROOT="/opt/catchnexttrading/runtime"
readonly STATE_ROOT="/opt/catchnexttrading/state"
readonly CONFIG_ROOT="/etc/catchnexttrading"
readonly FRONTEND_ROOT="/opt/catchnexttrading/frontend"
readonly LOCK_FILE="${STATE_ROOT}/deployment.lock"
readonly SEARCH_GATEWAY_CONTAINER="catchnext-search-gateway"
readonly SEARCH_GATEWAY_CONFIG_DIR="${STATE_ROOT}/search-gateway"
readonly SEARCH_GATEWAY_CONFIG="${SEARCH_GATEWAY_CONFIG_DIR}/default.conf"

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

install -d -m 0750 \
  "${STATE_ROOT}" \
  "${STATE_ROOT}/pending" \
  "${STATE_ROOT}/nginx" \
  "${SEARCH_GATEWAY_CONFIG_DIR}"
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

if [[ "${service}" == "weasel-api" ]]; then
  [[ -S /run/catchnexttrading/manual-batch.sock ]] || {
    echo "Manual batch launcher socket is not ready." >&2
    exit 1
  }
  grep -Fxq 'ADMIN_BATCH_MANUAL_LAUNCHER_MODE=unix-socket' "${CONFIG_ROOT}/weasel.env"
  grep -Fxq 'ADMIN_BATCH_MANUAL_LAUNCHER_SOCKET_PATH=/run/catchnexttrading/manual-batch.sock' \
    "${CONFIG_ROOT}/weasel.env"
  grep -Fxq 'ADMIN_BATCH_MANUAL_LAUNCHER_SOCKET_TIMEOUT_MILLIS=5000' \
    "${CONFIG_ROOT}/weasel.env"
fi

reload_nginx() {
  sudo /usr/sbin/nginx -t
  sudo /usr/bin/systemctl reload nginx
}

search_gateway_compose() {
  docker compose \
    --project-name catchnext-infra \
    --env-file "${CONFIG_ROOT}/infra.env" \
    --file "${RUNTIME_ROOT}/compose/infra.yml" \
    "$@"
}

render_search_gateway_config() {
  local color="$1"
  local target="$2"

  [[ "${color}" == "blue" || "${color}" == "green" ]] || {
    echo "Invalid search gateway color: ${color}" >&2
    return 1
  }
  sed "s|__SEARCH_UPSTREAM__|analyize-server-${color}:8000|" \
    "${RUNTIME_ROOT}/nginx/search-gateway.conf.template" \
    > "${target}"
  chmod 0640 "${target}"
}

restore_search_gateway() {
  local backup="$1"
  local had_previous_config="$2"

  if [[ "${had_previous_config}" == "true" ]]; then
    mv -Tf -- "${backup}" "${SEARCH_GATEWAY_CONFIG}"
  else
    rm -f -- "${SEARCH_GATEWAY_CONFIG}"
  fi
  search_gateway_compose up --detach --wait search-gateway >/dev/null 2>&1 || true
  docker exec "${SEARCH_GATEWAY_CONTAINER}" nginx -t >/dev/null 2>&1 || true
  docker exec "${SEARCH_GATEWAY_CONTAINER}" nginx -s reload >/dev/null 2>&1 || true
}

probe_search_gateway() {
  local attempt
  for attempt in $(seq 1 10); do
    if docker exec "${SEARCH_GATEWAY_CONTAINER}" \
      wget -q -T 3 -t 1 -O /dev/null \
      http://127.0.0.1:8000/api/v1/health/readiness; then
      return 0
    fi
    sleep 1
  done
  return 1
}

activate_search_gateway() {
  local color="$1"
  local backup=""
  local had_previous_config="false"

  if [[ -f "${SEARCH_GATEWAY_CONFIG}" ]]; then
    backup="$(mktemp "${SEARCH_GATEWAY_CONFIG}.rollback.XXXXXX")"
    cp -- "${SEARCH_GATEWAY_CONFIG}" "${backup}"
    had_previous_config="true"
  fi

  if ! render_search_gateway_config "${color}" "${SEARCH_GATEWAY_CONFIG}.next"; then
    [[ -n "${backup}" ]] && rm -f -- "${backup}"
    return 1
  fi
  mv -Tf -- "${SEARCH_GATEWAY_CONFIG}.next" "${SEARCH_GATEWAY_CONFIG}"

  if ! search_gateway_compose up --detach --wait search-gateway \
    || ! docker exec "${SEARCH_GATEWAY_CONTAINER}" nginx -t \
    || ! docker exec "${SEARCH_GATEWAY_CONTAINER}" nginx -s reload \
    || ! probe_search_gateway; then
    echo "Search gateway activation failed for analyize-server ${color}" >&2
    restore_search_gateway "${backup}" "${had_previous_config}"
    [[ -n "${backup}" && -e "${backup}" ]] && rm -f -- "${backup}"
    return 1
  fi

  [[ -n "${backup}" ]] && rm -f -- "${backup}"
  return 0
}

verify_search_from_api() {
  local color="$1"
  local container="weasel-api-${color}"
  local probe_image
  local attempt

  probe_image="$(docker inspect "${SEARCH_GATEWAY_CONTAINER}" --format "{{.Config.Image}}")"
  [[ -n "${probe_image}" ]] || {
    echo "Search gateway probe image was not found." >&2
    return 1
  }

  for attempt in $(seq 1 10); do
    if docker run --rm --pull never \
      --network "container:${container}" \
      --entrypoint wget "${probe_image}" \
      -q -T 3 -t 1 -O /dev/null \
      http://search-gateway:8000/api/v1/health/readiness; then
      return 0
    fi
    sleep 1
  done

  echo "Search gateway is not reachable from ${container}" >&2
  return 1
}

stop_target_deployment() {
  local compose_file="$1"
  local compose_service="$2"
  local color="$3"
  local port="$4"

  IMAGE="${image}" COLOR="${color}" HOST_PORT="${port}" \
    docker compose \
      --project-name "catchnext-${service}-${color}" \
      --file "${compose_file}" \
      down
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
  local active_color="" target_color target_port upstream_file old_upstream="" search_color="" attempt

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

  IMAGE="${image}" COLOR="${target_color}" HOST_PORT="${target_port}" \
    docker compose \
      --project-name "catchnext-${service}-${target_color}" \
      --file "${compose_file}" \
      up --detach --force-recreate "${compose_service}"

  for attempt in $(seq 1 60); do
    if curl --fail --silent --show-error --max-time 3 \
      "http://127.0.0.1:${target_port}${health_path}" >/dev/null; then
      break
    fi
    if [[ "${attempt}" -eq 60 ]]; then
      echo "Health check failed for ${service} ${target_color}" >&2
      stop_target_deployment "${compose_file}" "${compose_service}" "${target_color}" "${target_port}"
      exit 1
    fi
    sleep 2
  done

  if [[ "${service}" == "analyize-server" ]]; then
    if ! activate_search_gateway "${target_color}"; then
      stop_target_deployment "${compose_file}" "${compose_service}" "${target_color}" "${target_port}"
      exit 1
    fi
  else
    if [[ ! -s "${STATE_ROOT}/analyize-server.env" ]]; then
      echo "Active analyize-server deployment state is missing." >&2
      stop_target_deployment "${compose_file}" "${compose_service}" "${target_color}" "${target_port}"
      exit 1
    fi
    search_color="$(sed -n "s/^color=//p" "${STATE_ROOT}/analyize-server.env" | head -n 1)"
    if [[ "${search_color}" != "blue" && "${search_color}" != "green" ]]; then
      echo "Invalid active analyize-server color: ${search_color}" >&2
      stop_target_deployment "${compose_file}" "${compose_service}" "${target_color}" "${target_port}"
      exit 1
    fi
    if ! activate_search_gateway "${search_color}" \
      || ! verify_search_from_api "${target_color}"; then
      stop_target_deployment "${compose_file}" "${compose_service}" "${target_color}" "${target_port}"
      exit 1
    fi

    upstream_file="${STATE_ROOT}/nginx/api-upstream.conf"
    [[ -f "${upstream_file}" ]] && old_upstream="$(<"${upstream_file}")"
    printf 'server 127.0.0.1:%s;\n' "${target_port}" > "${upstream_file}.next"
    mv -Tf -- "${upstream_file}.next" "${upstream_file}"

    if ! reload_nginx; then
      printf '%s\n' "${old_upstream}" > "${upstream_file}"
      reload_nginx
      stop_target_deployment "${compose_file}" "${compose_service}" "${target_color}" "${target_port}"
      exit 1
    fi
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
