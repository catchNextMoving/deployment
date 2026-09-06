#!/usr/bin/env bash
# shellcheck disable=SC2154 # 배포 입력은 호출 스크립트에서 검증한 뒤 전달합니다.

# 호출 스크립트의 STATE_ROOT와 배포 입력을 사용합니다.
backend_release_phase() {
  local phase_file="${STATE_ROOT}/backend-release-hold/phase"
  if [[ -d "${STATE_ROOT}/backend-release-hold" ]]; then
    if [[ -s "${phase_file}" ]]; then
      cat "${phase_file}"
    else
      echo invalid
    fi
  else
    echo none
  fi
}

backend_release_assert_batch_allowed() {
  local phase
  phase="$(backend_release_phase)"
  case "${phase}" in
    none|prepared) return 0 ;;
    *) echo "백엔드 점검 준비로 신규 배치 실행이 차단되었습니다." >&2; return 75 ;;
  esac
}

# deploy-service.sh의 전체 배포 lock 안에서만 호출합니다.
backend_release_gate() {
  local phase
  phase="$(backend_release_phase)"
  [[ "${phase}" != none ]] || return 0

  if [[ "${phase}" != prepared ]]; then
    echo "백엔드 점검 중에는 일반 배포와 이미지 롤백을 실행할 수 없습니다." >&2
    exit 1
  fi
  case "${service}" in
    weasel-api|weasel-batch)
      if [[ "${action}" != deploy ]]; then
        echo "백엔드 릴리스 보류 중에는 이전 이미지로 롤백할 수 없습니다." >&2
        exit 1
      fi
      docker pull "${image}"
      record_state "${STATE_ROOT}/backend-release-hold/${service}.env"
      echo "배포 보류: ${service} 이미지만 준비했습니다. 실행 중인 서비스와 DB는 변경하지 않았습니다."
      if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
        printf '### 백엔드 배포 보류\n\n%s의 이미지를 확보했습니다. **운영 반영은 아직 수행하지 않았습니다.**\n' \
          "${service}" >> "${GITHUB_STEP_SUMMARY}"
      fi
      exit 0
      ;;
  esac
}
