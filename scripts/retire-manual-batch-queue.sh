#!/usr/bin/env bash
# shellcheck disable=SC2016
set -Eeuo pipefail

readonly STATE_ROOT="/opt/catchnexttrading/state"
readonly RUNTIME_ROOT="/opt/catchnexttrading/runtime"
readonly SOCKET_PATH="/run/catchnexttrading/manual-batch.sock"
readonly CUTOVER_MARKER="${STATE_ROOT}/manual-batch-socket-cutover-complete"

if [[ ${EUID} -ne 0 ]]; then
  echo "Run with sudo: sudo bash $0" >&2
  exit 1
fi

/usr/bin/systemctl is-active --quiet catchnext-batch-manual-launcher.socket
[[ -S "${SOCKET_PATH}" ]] || {
  echo "Manual batch launcher socket is missing: ${SOCKET_PATH}" >&2
  exit 1
}

api_state_file="${STATE_ROOT}/weasel-api.env"
[[ -s "${api_state_file}" ]] || {
  echo "Active API deployment state is missing." >&2
  exit 1
}
expected_image="$(sed -n 's/^image=//p' "${api_state_file}" | head -n 1)"
expected_revision="$(sed -n 's/^source_sha=//p' "${api_state_file}" | head -n 1)"
[[ -n "${expected_image}" && "${expected_revision}" =~ ^[0-9a-f]{40}$ ]] || {
  echo "Active API deployment state is invalid." >&2
  exit 1
}

for color in blue green; do
  container="weasel-api-${color}"
  [[ "$(/usr/bin/docker inspect --format '{{.State.Running}}' "${container}" 2>/dev/null)" == "true" ]] || {
    echo "API container is not running: ${container}" >&2
    exit 1
  }
  /usr/bin/docker inspect "${container}" | /usr/bin/jq --arg image "${expected_image}" --arg revision "${expected_revision}" --exit-status '
    .[0] as $container
    | ($container.Config.Image == $image)
    and ($container.Config.Labels["org.opencontainers.image.revision"] == $revision)
    and any($container.Mounts[];
        .Source == "/run/catchnexttrading"
        and .Destination == "/run/catchnexttrading"
        and .RW == false)
    and ($container.Config.Env | index("ADMIN_BATCH_MANUAL_LAUNCHER_MODE=unix-socket") != null)
    and ($container.Config.Env | index("ADMIN_BATCH_MANUAL_LAUNCHER_SOCKET_PATH=/run/catchnexttrading/manual-batch.sock") != null)
    and ($container.Config.Env | index("ADMIN_BATCH_MANUAL_LAUNCHER_SOCKET_TIMEOUT_MILLIS=5000") != null)
  ' >/dev/null || {
    echo "API container does not have the required socket mount and launcher settings: ${container}" >&2
    exit 1
  }
done

readonly QUERY="select count(*) from daily_market_data_manual_request where status = 'QUEUED'"
if ! queued_count="$({
  /usr/bin/timeout --foreground 5s \
    /usr/bin/docker exec --env QUERY="${QUERY}" catchnext-postgres sh -ec \
    'exec psql --no-psqlrc --set=ON_ERROR_STOP=1 --tuples-only --no-align --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" --command "$QUERY"'
} 2>&1)"; then
  echo "Could not verify the legacy manual batch queue: ${queued_count}" >&2
  exit 1
fi
[[ "${queued_count}" =~ ^[0-9]+$ ]] || {
  echo "Unexpected queued request count: ${queued_count}" >&2
  exit 1
}
(( queued_count == 0 )) || {
  echo "Legacy QUEUED requests remain: ${queued_count}" >&2
  exit 1
}

/usr/bin/systemctl disable --now catchnext-batch-queue.timer 2>/dev/null || true
/usr/bin/systemctl stop catchnext-batch-queue.service 2>/dev/null || true
rm -f -- \
  /etc/systemd/system/catchnext-batch-queue.timer \
  /etc/systemd/system/catchnext-batch-queue.service \
  "${RUNTIME_ROOT}/systemd/catchnext-batch-queue.timer" \
  "${RUNTIME_ROOT}/systemd/catchnext-batch-queue.service" \
  "${RUNTIME_ROOT}/scripts/dispatch-queued-batches.sh"

install -o cnt-auto-deploy -g cnt-auto-deploy -m 0640 /dev/null "${CUTOVER_MARKER}"
/usr/bin/systemctl daemon-reload
/usr/bin/systemctl reset-failed catchnext-batch-queue.service 2>/dev/null || true

echo "Legacy manual batch polling has been retired."
