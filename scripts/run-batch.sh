#!/usr/bin/env bash
set -Eeuo pipefail

readonly RUNTIME_ROOT="/opt/catchnexttrading/runtime"
readonly STATE_FILE="/opt/catchnexttrading/state/weasel-batch.env"

[[ -s "${STATE_FILE}" ]] || {
  echo "No deployed weasel-batch image is recorded." >&2
  exit 1
}

image="$(sed -n 's/^image=//p' "${STATE_FILE}" | head -n 1)"
[[ "${image}" =~ ^ghcr\.io/catchnextmoving/weasel-batch@sha256:[0-9a-f]{64}$ ]] || {
  echo "Invalid recorded batch image." >&2
  exit 1
}

case "${1:-}" in
  automatic)
    shift
    job_args=(--job=run-daily-pipeline)
    ;;
  manual)
    [[ "${2:-}" =~ ^[0-9]+$ ]] || {
      echo "Manual mode requires a numeric request id." >&2
      exit 2
    }
    request_id="$2"
    shift 2
    job_args=(--job=run-manual-daily-pipeline "--manual-request-id=${request_id}")
    ;;
  *)
    echo "Usage: $0 automatic | manual <request-id>" >&2
    exit 2
    ;;
esac

exec env IMAGE="${image}" docker compose   --project-name catchnext-batch   --file "${RUNTIME_ROOT}/compose/weasel-batch.yml"   run --rm --no-deps weasel-batch "${job_args[@]}" "$@"
