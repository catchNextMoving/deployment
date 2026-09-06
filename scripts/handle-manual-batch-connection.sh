#!/usr/bin/env bash
# shellcheck disable=SC2016
set -Eeuo pipefail

export LC_ALL=C

DEPLOYMENT_MARKER="${DEPLOYMENT_MARKER:-/opt/catchnexttrading/state/deployment-enabled}"
BATCH_STATE_FILE="${BATCH_STATE_FILE:-/opt/catchnexttrading/state/weasel-batch.env}"
readonly DEPLOYMENT_MARKER BATCH_STATE_FILE
readonly STATE_ROOT="${BACKEND_RELEASE_STATE_ROOT:-/opt/catchnexttrading/state}"
# shellcheck source=scripts/backend-release-guard.sh
source "$(dirname "${BASH_SOURCE[0]}")/backend-release-guard.sh"
readonly POSTGRES_CONTAINER="catchnext-postgres"
readonly MAX_REQUEST_BYTES=20
readonly MAX_REQUEST_ID="9223372036854775807"

respond() {
  printf '%s\n' "$1"
}

valid_request_file() {
  local input_file="$1"
  local size last_byte newline_count request_id request_prefix max_prefix

  size="$(/usr/bin/wc -c < "${input_file}")"
  (( size >= 2 && size <= MAX_REQUEST_BYTES )) || return 1

  last_byte="$(/usr/bin/tail -c 1 "${input_file}" | /usr/bin/od -An -t u1 | /usr/bin/tr -d ' ')"
  [[ "${last_byte}" == "10" ]] || return 1

  newline_count="$(/usr/bin/tr -cd '\n' < "${input_file}" | /usr/bin/wc -c)"
  (( newline_count == 1 )) || return 1
  /usr/bin/grep --text --quiet --extended-regexp '^[1-9][0-9]{0,18}$' "${input_file}" || return 1

  IFS= read -r request_id < "${input_file}"
  if (( ${#request_id} != ${#MAX_REQUEST_ID} )); then
    return 0
  fi
  request_prefix="${request_id:0:18}"
  max_prefix="${MAX_REQUEST_ID:0:18}"
  if (( 10#${request_prefix} > 10#${max_prefix} )) \
    || (( 10#${request_prefix} == 10#${max_prefix} && 10#${request_id:18:1} > 10#${MAX_REQUEST_ID:18:1} )); then
    return 1
  fi
}

query_request_state() {
  local request_id="$1"
  local query result
  query="select case when exists (select 1 from daily_market_data_manual_request where id = ${request_id} and status = 'LAUNCH_REQUESTED') then 'READY' else 'REJECT' end"

  if ! result="$({
    /usr/bin/timeout --foreground 3s \
      /usr/bin/docker exec --env QUERY="${query}" "${POSTGRES_CONTAINER}" sh -ec \
      'exec psql --no-psqlrc --set=ON_ERROR_STOP=1 --tuples-only --no-align --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" --command "$QUERY"'
  } 2>&1)"; then
    echo "Manual batch request state lookup failed: ${result}" >&2
    return 1
  fi

  [[ "${result}" == "READY" ]]
}

start_manual_service() {
  local request_id="$1"
  /usr/bin/timeout --foreground 1s \
    /usr/bin/systemctl --no-block start "catchnext-batch-manual@${request_id}.service"
}

main() {
  local input_file request_id
  input_file="$(/usr/bin/mktemp)"
  trap '/usr/bin/rm -f -- "${input_file}"' RETURN

  if ! /usr/bin/timeout --foreground 4s \
    /usr/bin/dd iflag=fullblock bs=21 count=1 status=none of="${input_file}"; then
    echo "Manual batch launcher rejected incomplete or timed-out input." >&2
    respond ERROR
    return 0
  fi

  if ! valid_request_file "${input_file}"; then
    echo "Manual batch launcher rejected invalid input." >&2
    respond ERROR
    return 0
  fi
  IFS= read -r request_id < "${input_file}"

  if ! backend_release_assert_batch_allowed; then
    respond ERROR
    return 0
  fi

  if [[ ! -e "${DEPLOYMENT_MARKER}" || ! -s "${BATCH_STATE_FILE}" ]]; then
    echo "Manual batch launcher runtime is not ready for request ${request_id}." >&2
    respond ERROR
    return 0
  fi
  if ! query_request_state "${request_id}"; then
    echo "Manual batch launcher rejected request ${request_id}: status is not LAUNCH_REQUESTED." >&2
    respond ERROR
    return 0
  fi
  if ! start_manual_service "${request_id}"; then
    echo "Manual batch launcher could not queue systemd service for request ${request_id}." >&2
    respond ERROR
    return 0
  fi

  echo "Manual batch launcher queued systemd service for request ${request_id}." >&2
  respond STARTED
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
