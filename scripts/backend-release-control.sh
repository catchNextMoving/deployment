#!/usr/bin/env bash
set -Eeuo pipefail

readonly STATE_ROOT="${BACKEND_RELEASE_STATE_ROOT:-/opt/catchnexttrading/state}"
readonly HOLD_ROOT="${STATE_ROOT}/backend-release-hold"
SCRIPT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_ROOT
# shellcheck source=scripts/backend-release-guard.sh
source "${SCRIPT_ROOT}/backend-release-guard.sh"

[[ $# -eq 1 ]] || { echo "사용법: $0 hold|status|pause-batches|cancel" >&2; exit 2; }
case "$1" in hold|status|pause-batches|cancel) ;; *) exit 2 ;; esac

exec 9>"${STATE_ROOT}/deployment.lock"
flock 9

write_phase() {
  printf '%s\n' "$1" > "${HOLD_ROOT}/phase.next"
  mv -Tf -- "${HOLD_ROOT}/phase.next" "${HOLD_ROOT}/phase"
}

case "$1" in
  hold)
    if [[ "$(backend_release_phase)" == none ]]; then
      install -d -m 0750 "${HOLD_ROOT}"
      write_phase prepared
    fi
    [[ "$(backend_release_phase)" == prepared ]] || {
      echo "이미 점검이 시작됐거나 보류 상태가 손상됐습니다. 상태를 덮어쓰지 않습니다." >&2
      exit 1
    }
    echo "백엔드 신규 배포를 보류했습니다. 기존 API와 배치는 계속 실행됩니다."
    ;;
  status)
    printf 'phase=%s\n' "$(backend_release_phase)"
    for service in weasel-api weasel-batch; do
      if [[ -s "${HOLD_ROOT}/${service}.env" ]]; then
        cat "${HOLD_ROOT}/${service}.env"
      else
        printf '%s: 준비된 이미지 없음\n' "${service}"
      fi
    done
    ;;
  pause-batches)
    case "$(backend_release_phase)" in
      prepared|paused) ;;
      *) echo "먼저 hold를 실행해야 합니다." >&2; exit 1 ;;
    esac
    # 신규 요청을 먼저 막고, 이미 허용된 배치의 공유 lock 해제를 기다립니다.
    write_phase paused
    exec 8>"${STATE_ROOT}/backend-batch.lock"
    if ! flock --exclusive --wait 300 8; then
      echo "실행 중인 배치가 남아 있습니다. 신규 실행 차단을 유지합니다." >&2
      exit 1
    fi
    running_batches="$(docker ps --filter label=io.catchnexttrading.role=one-shot-batch --format '{{.Names}}')"
    if [[ -n "${running_batches}" ]]; then
      echo "기존 경로로 실행된 배치가 남아 있습니다. 종료를 확인한 뒤 다시 실행하세요." >&2
      printf '%s\n' "${running_batches}" >&2
      exit 1
    fi
    echo "신규 배치 실행이 차단됐고 실행 중인 배치가 없습니다. API와 DB는 아직 변경하지 않았습니다."
    ;;
  cancel)
    [[ "$(backend_release_phase)" == prepared ]] || {
      echo "점검 시작 후에는 자동 해제할 수 없습니다. DB와 실행 버전을 먼저 확인해야 합니다." >&2
      exit 1
    }
    if [[ -e "${HOLD_ROOT}/weasel-api.env" || -e "${HOLD_ROOT}/weasel-batch.env" ]]; then
      echo "이미 배포 이미지를 수신했습니다. 보류를 취소하지 말고 점검 전환을 완료해야 합니다." >&2
      exit 1
    fi
    archive="${STATE_ROOT}/backend-release-cancelled-$(date -u +%Y%m%dT%H%M%S)-$$"
    mv -T -- "${HOLD_ROOT}" "${archive}"
    echo "배포 보류를 취소했습니다. 보관한 요청은 자동 실행되지 않습니다."
    ;;
esac
