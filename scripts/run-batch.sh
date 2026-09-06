#!/usr/bin/env bash
set -Eeuo pipefail

readonly RUNTIME_ROOT="/opt/catchnexttrading/runtime"
readonly STATE_FILE="/opt/catchnexttrading/state/weasel-batch.env"
readonly STATE_ROOT="/opt/catchnexttrading/state"
# shellcheck source=scripts/backend-release-guard.sh
source "$(dirname "${BASH_SOURCE[0]}")/backend-release-guard.sh"

# 실행 종료까지 공유 lock을 유지해 점검 진입과 배치 시작의 경쟁을 막습니다.
exec 8>"${STATE_ROOT}/backend-batch.lock"
flock --shared 8
backend_release_assert_batch_allowed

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
