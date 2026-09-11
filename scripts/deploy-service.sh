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
readonly OBSERVATION_SECONDS=900
readonly OBSERVATION_INTERVAL_SECONDS=10
readonly OBSERVATION_FAILURE_THRESHOLD=3

usage() {
  echo "Usage: $0 <service> <image@sha256:digest> <source_repository> <source_sha>" >&2
  echo "       $0 rollback <weasel-api|analyize-server>" >&2
  exit 2
}

action="deploy"
image=""
source_repository=""
source_sha=""

if [[ $# -eq 2 && "$1" == "rollback" ]]; then
  action="rollback"
  service="$2"
elif [[ $# -eq 4 ]]; then
  service="$1"
  image="$2"
  source_repository="$3"
  source_sha="$4"
else
  usage
fi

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

if [[ "${action}" == "deploy" ]]; then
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
elif [[ "${service}" != "weasel-api" && "${service}" != "analyize-server" ]]; then
  echo "Rollback is supported only for weasel-api and analyize-server." >&2
  exit 2
fi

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

refresh_monitoring_targets() {
  [[ -e "${STATE_ROOT}/monitoring-enabled" ]] || return 0
  local updater="${RUNTIME_ROOT}/scripts/update-monitoring-targets.sh"
  if [[ ! -x "${updater}" ]]; then
    echo "Monitoring target updater is unavailable: ${updater}" >&2
    return 0
  fi
  if ! "${updater}"; then
    echo "Warning: monitoring targets could not be refreshed." >&2
  fi
}

apply_deployed_monitoring_assets() {
  [[ "${service}" == "weasel-api" ]] || return 0
  [[ -e "${STATE_ROOT}/monitoring-enabled" ]] || {
    echo "Monitoring is not enabled; skipped monitoring asset synchronization."
    return 0
  }

  local apply_script="${RUNTIME_ROOT}/scripts/apply-monitoring-assets.sh"
  [[ -x "${apply_script}" ]] || {
    echo "Monitoring asset apply script is unavailable: ${apply_script}" >&2
    return 1
  }
  "${apply_script}" "${source_sha}"
}

if [[ ! -e "${STATE_ROOT}/deployment-enabled" && "${action}" == "rollback" ]]; then
  echo "Runtime is not enabled; rollback is unavailable." >&2
  exit 1
elif [[ ! -e "${STATE_ROOT}/deployment-enabled" ]]; then
  record_state "${STATE_ROOT}/pending/${service}.env"
  echo "Runtime is not enabled yet; recorded the latest deployment request for ${service}."
  exit 0
fi

# shellcheck source=scripts/backend-release-guard.sh
source "$(dirname "${BASH_SOURCE[0]}")/backend-release-guard.sh"
backend_release_gate

if [[ "${action}" == "deploy" ]]; then
  docker pull "${image}"
fi

# 점검 전환 이후에는 DB 이력에 없는 구버전 이미지를 다시 실행하지 않습니다.
if [[ -s "${STATE_ROOT}/backend-schema-minimum.json" \
  && ( "${service}" == "weasel-api" || "${service}" == "weasel-batch" ) ]]; then
  schema_image="${image}"
  if [[ "${action}" == rollback ]]; then
    schema_image="$(sed -n 's/^image=//p' "${STATE_ROOT}/${service}.previous.env" | head -n 1)"
  fi
  python3 "$(dirname "${BASH_SOURCE[0]}")/backend_image.py" \
    "${schema_image}" "${STATE_ROOT}/backend-schema-minimum.json"
fi

if [[ "${action}" == "deploy" && "${service}" == "weasel-api" ]]; then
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

state_value() {
  local state_file="$1"
  local key="$2"
  sed -n "s/^${key}=//p" "${state_file}" | head -n 1
}

port_for() {
  local target_service="$1"
  local color="$2"

  case "${target_service}:${color}" in
    weasel-api:blue) echo 18180 ;;
    weasel-api:green) echo 18181 ;;
    analyize-server:blue) echo 18000 ;;
    analyize-server:green) echo 18001 ;;
    *) return 1 ;;
  esac
}

validate_blue_green_state() {
  local state_file="$1"
  local state_service state_color state_port state_image expected_port

  [[ -s "${state_file}" ]] || {
    echo "Deployment state is missing: ${state_file}" >&2
    return 1
  }
  state_service="$(state_value "${state_file}" service)"
  state_color="$(state_value "${state_file}" color)"
  state_port="$(state_value "${state_file}" port)"
  state_image="$(state_value "${state_file}" image)"
  expected_port="$(port_for "${service}" "${state_color}")" || {
    echo "Invalid color in deployment state: ${state_file}" >&2
    return 1
  }

  [[ "${state_service}" == "${service}" \
    && "${state_port}" == "${expected_port}" \
    && "${state_image}" =~ ^${expected_image}@sha256:[0-9a-f]{64}$ ]] || {
    echo "Invalid deployment state: ${state_file}" >&2
    return 1
  }
}

write_blue_green_state() {
  local target="$1"
  local color="$2"
  local port="$3"

  {
    printf 'service=%s\n' "${service}"
    printf 'color=%s\n' "${color}"
    printf 'port=%s\n' "${port}"
    printf 'image=%s\n' "${image}"
    printf 'source_repository=%s\n' "${source_repository}"
    printf 'source_sha=%s\n' "${source_sha}"
    printf 'deployed_at=%s\n' "$(date --iso-8601=seconds)"
  } > "${target}.next"
  mv -Tf -- "${target}.next" "${target}"
}

activate_api_upstream() {
  local port="$1"
  local upstream_file="${STATE_ROOT}/nginx/api-upstream.conf"
  local backup=""
  local had_previous="false"

  if [[ -f "${upstream_file}" ]]; then
    backup="$(mktemp "${upstream_file}.rollback.XXXXXX")"
    cp -- "${upstream_file}" "${backup}"
    had_previous="true"
  fi

  printf 'server 127.0.0.1:%s;\n' "${port}" > "${upstream_file}.next"
  mv -Tf -- "${upstream_file}.next" "${upstream_file}"
  if ! reload_nginx; then
    if [[ "${had_previous}" == "true" ]]; then
      mv -Tf -- "${backup}" "${upstream_file}"
    else
      rm -f -- "${upstream_file}"
    fi
    reload_nginx >/dev/null 2>&1 || true
    [[ -n "${backup}" && -e "${backup}" ]] && rm -f -- "${backup}"
    return 1
  fi

  [[ -n "${backup}" ]] && rm -f -- "${backup}"
}

wait_for_readiness() {
  local port="$1"
  local health_path="$2"
  local attempts="${3:-60}"
  local attempt

  for attempt in $(seq 1 "${attempts}"); do
    if curl --fail --silent --show-error --max-time 3 \
      "http://127.0.0.1:${port}${health_path}" >/dev/null; then
      return 0
    fi
    sleep 2
  done
  return 1
}

stop_retained_color() {
  local color="$1"
  local timeout=30
  [[ "${service}" == "weasel-api" ]] && timeout=45

  docker stop --timeout "${timeout}" "${service}-${color}" >/dev/null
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
    : "${attempt}"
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

route_to_color() {
  local color="$1"
  local port="$2"

  if [[ "${service}" == "analyize-server" ]]; then
    activate_search_gateway "${color}"
  else
    verify_search_from_api "${color}" && activate_api_upstream "${port}"
  fi
}

probe_observed_deployment() {
  local port="$1"
  local health_path="$2"

  curl --fail --silent --show-error --max-time 3 \
    "http://127.0.0.1:${port}${health_path}" >/dev/null || return 1

  if [[ "${service}" == "analyize-server" ]]; then
    docker exec "${SEARCH_GATEWAY_CONTAINER}" \
      wget -q -T 3 -t 1 -O /dev/null \
      http://127.0.0.1:8000/api/v1/health/readiness || return 1
  fi
}

observe_deployment() {
  local color="$1"
  local port="$2"
  local health_path="$3"
  local elapsed=0
  local consecutive_failures=0

  echo "Observing ${service} ${color} for ${OBSERVATION_SECONDS} seconds."
  while (( elapsed < OBSERVATION_SECONDS )); do
    sleep "${OBSERVATION_INTERVAL_SECONDS}"
    elapsed=$((elapsed + OBSERVATION_INTERVAL_SECONDS))

    if probe_observed_deployment "${port}" "${health_path}"; then
      consecutive_failures=0
    else
      consecutive_failures=$((consecutive_failures + 1))
      echo "Observation probe failed for ${service} ${color} " \
        "(${consecutive_failures}/${OBSERVATION_FAILURE_THRESHOLD})." >&2
      if (( consecutive_failures >= OBSERVATION_FAILURE_THRESHOLD )); then
        return 1
      fi
    fi

    if (( elapsed % 60 == 0 )); then
      echo "Observation healthy for ${service} ${color}: ${elapsed}/${OBSERVATION_SECONDS}s"
    fi
  done

  echo "Observation completed for ${service} ${color}."
}

start_retained_color() {
  local compose_file="$1"
  local compose_service="$2"
  local color="$3"
  local port="$4"
  local retained_image="$5"
  local container="${service}-${color}"
  local container_image

  if docker container inspect "${container}" >/dev/null 2>&1; then
    container_image="$(docker inspect "${container}" --format '{{.Config.Image}}')"
    [[ "${container_image}" == "${retained_image}" ]] || {
      echo "Retained container image does not match rollback state: ${container}" >&2
      return 1
    }
    docker start "${container}" >/dev/null
    refresh_monitoring_targets
    return 0
  fi

  echo "Retained container is missing; recreating ${container} from the local image."
  docker image inspect "${retained_image}" >/dev/null
  IMAGE="${retained_image}" COLOR="${color}" HOST_PORT="${port}" \
    docker compose \
      --project-name "catchnext-${service}-${color}" \
      --file "${compose_file}" \
      up --detach "${compose_service}"
  refresh_monitoring_targets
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
  refresh_monitoring_targets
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
  local previous_state_file="${STATE_ROOT}/${service}.previous.env"
  local active_color="" active_port="" target_color target_port search_color=""

  if [[ -s "${state_file}" ]]; then
    validate_blue_green_state "${state_file}"
    active_color="$(state_value "${state_file}" color)"
    active_port="$(state_value "${state_file}" port)"
  fi

  if [[ "${active_color}" == "blue" ]]; then
    target_color="green"
  else
    target_color="blue"
  fi
  target_port="$(port_for "${service}" "${target_color}")"

  IMAGE="${image}" COLOR="${target_color}" HOST_PORT="${target_port}" \
    docker compose \
      --project-name "catchnext-${service}-${target_color}" \
      --file "${compose_file}" \
      up --detach --force-recreate "${compose_service}"
  refresh_monitoring_targets

  if ! wait_for_readiness "${target_port}" "${health_path}"; then
    echo "Health check failed for ${service} ${target_color}" >&2
    stop_target_deployment "${compose_file}" "${compose_service}" "${target_color}" "${target_port}"
    exit 1
  fi

  if [[ "${service}" == "analyize-server" ]]; then
    if ! route_to_color "${target_color}" "${target_port}"; then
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
      || ! route_to_color "${target_color}" "${target_port}"; then
      stop_target_deployment "${compose_file}" "${compose_service}" "${target_color}" "${target_port}"
      exit 1
    fi
  fi

  echo "Traffic switched: ${service} ${target_color} at $(date +%s)."

  if [[ -n "${active_color}" ]]; then
    cp -- "${state_file}" "${previous_state_file}.next"
    mv -Tf -- "${previous_state_file}.next" "${previous_state_file}"
  else
    rm -f -- "${previous_state_file}"
  fi
  write_blue_green_state "${state_file}" "${target_color}" "${target_port}"

  [[ -n "${active_color}" ]] || return 0

  if ! observe_deployment "${target_color}" "${target_port}" "${health_path}"; then
    echo "Observation failed; rolling ${service} back to ${active_color}." >&2
    if route_to_color "${active_color}" "${active_port}"; then
      mv -Tf -- "${previous_state_file}" "${state_file}"
      stop_target_deployment "${compose_file}" "${compose_service}" "${target_color}" "${target_port}"
      echo "Automatic rollback completed: ${service} ${active_color}" >&2
    else
      echo "Automatic rollback routing failed; both colors remain running for recovery." >&2
    fi
    exit 1
  fi

  if ! stop_retained_color "${active_color}"; then
    echo "Deployment is active, but the previous ${active_color} container could not be stopped." >&2
    return 1
  fi
  refresh_monitoring_targets
  echo "Stopped previous ${service} ${active_color}; its container and image remain available for rollback."
}

rollback_blue_green() {
  local compose_file="$1"
  local compose_service="$2"
  local health_path="$3"
  local state_file="${STATE_ROOT}/${service}.env"
  local previous_state_file="${STATE_ROOT}/${service}.previous.env"
  local current_color previous_color previous_port previous_image

  validate_blue_green_state "${state_file}"
  validate_blue_green_state "${previous_state_file}"

  current_color="$(state_value "${state_file}" color)"
  previous_color="$(state_value "${previous_state_file}" color)"
  previous_port="$(state_value "${previous_state_file}" port)"
  previous_image="$(state_value "${previous_state_file}" image)"
  [[ "${current_color}" != "${previous_color}" ]] || {
    echo "Current and previous deployment colors are identical; refusing rollback." >&2
    return 1
  }

  echo "Starting retained ${service} ${previous_color} for rollback."
  if ! start_retained_color \
    "${compose_file}" "${compose_service}" "${previous_color}" "${previous_port}" "${previous_image}"; then
    echo "Could not start retained rollback color: ${service} ${previous_color}" >&2
    return 1
  fi
  if ! wait_for_readiness "${previous_port}" "${health_path}"; then
    echo "Rollback color failed readiness: ${service} ${previous_color}" >&2
    stop_retained_color "${previous_color}" || true
    return 1
  fi
  if ! route_to_color "${previous_color}" "${previous_port}"; then
    echo "Could not route traffic to rollback color: ${service} ${previous_color}" >&2
    stop_retained_color "${previous_color}" || true
    return 1
  fi

  cp -- "${state_file}" "${previous_state_file}.next"
  cp -- "${previous_state_file}" "${state_file}.next"
  mv -Tf -- "${state_file}.next" "${state_file}"
  mv -Tf -- "${previous_state_file}.next" "${previous_state_file}"

  if ! stop_retained_color "${current_color}"; then
    echo "Rollback is active, but the replaced ${current_color} container could not be stopped." >&2
    return 1
  fi
  refresh_monitoring_targets
  echo "Rollback completed: ${service} ${previous_color}"
}

if [[ "${action}" == "rollback" ]]; then
  case "${service}" in
    weasel-api)
      rollback_blue_green "${RUNTIME_ROOT}/compose/weasel-api.yml" weasel-api /actuator/health/readiness
      ;;
    analyize-server)
      rollback_blue_green "${RUNTIME_ROOT}/compose/analyize-server.yml" analyize-server /api/v1/health/readiness
      ;;
  esac
  exit 0
fi

case "${service}" in
  web-front)
    deploy_frontend
    ;;
  weasel-api)
    deploy_blue_green "${RUNTIME_ROOT}/compose/weasel-api.yml" weasel-api /actuator/health/readiness
    apply_deployed_monitoring_assets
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
