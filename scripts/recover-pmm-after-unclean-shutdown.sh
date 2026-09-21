#!/usr/bin/env bash
set -Eeuo pipefail

readonly PMM_CONTAINER="${PMM_RECOVERY_CONTAINER:-catchnext-pmm-server}"
readonly CONTAINER_ATTEMPTS="${PMM_RECOVERY_CONTAINER_ATTEMPTS:-30}"
readonly READINESS_ATTEMPTS="${PMM_RECOVERY_READINESS_ATTEMPTS:-90}"
readonly RETRY_INTERVAL_SECONDS="${PMM_RECOVERY_RETRY_INTERVAL_SECONDS:-2}"

if [[ ${EUID} -ne 0 && "${PMM_RECOVERY_ALLOW_NON_ROOT:-false}" != "true" ]]; then
  echo "Run with sudo: sudo bash $0" >&2
  exit 1
fi

container_running() {
  [[ "$(docker inspect --format '{{.State.Running}}' "${PMM_CONTAINER}" 2>/dev/null || true)" == "true" ]]
}

health_status() {
  docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' \
    "${PMM_CONTAINER}" 2>/dev/null || true
}

wait_for_container() {
  local attempt=0
  while (( attempt < CONTAINER_ATTEMPTS )); do
    attempt=$((attempt + 1))
    if container_running; then
      return 0
    fi
    sleep "${RETRY_INTERVAL_SECONDS}"
  done
  echo "PMM recovery skipped because ${PMM_CONTAINER} is not running." >&2
  return 1
}

wait_for_readiness() {
  local attempt=0
  while (( attempt < READINESS_ATTEMPTS )); do
    attempt=$((attempt + 1))
    if [[ "$(health_status)" == "healthy" ]]; then
      return 0
    fi
    sleep "${RETRY_INTERVAL_SECONDS}"
  done
  echo "PMM did not become healthy after recovery checks." >&2
  return 1
}

find_stale_postmaster_pid() {
  docker exec "${PMM_CONTAINER}" sh -ec '
    for path in /srv/postgres*/postmaster.pid /run/postgresql/.s.PGSQL.*.lock /tmp/.s.PGSQL.*.lock; do
      [ -f "$path" ] || continue
      pid="$(sed -n "1p" "$path")"
      case "$pid" in
        ""|*[!0-9]*) continue ;;
      esac
      if [ -e "/proc/$pid/exe" ]; then
        executable="$(readlink "/proc/$pid/exe" 2>/dev/null || true)"
        [ -n "$executable" ] || continue
        case "$executable" in
          */postgres) continue ;;
        esac
      fi
      printf "%s\n" "$pid"
      exit 0
    done
    exit 1
  ' 2>/dev/null
}

remove_stale_postmaster_artifacts() {
  local pid="$1"
  docker exec "${PMM_CONTAINER}" sh -ec '
    pid="$1"
    case "$pid" in
      ""|*[!0-9]*)
        echo "Refusing to remove PMM runtime files for malformed PID: $pid" >&2
        exit 1
        ;;
    esac
    if [ -e "/proc/$pid/exe" ]; then
      executable="$(readlink "/proc/$pid/exe" 2>/dev/null || true)"
      if [ -z "$executable" ]; then
        echo "Cannot verify the process using PMM PostgreSQL PID $pid; runtime files were not removed." >&2
        exit 1
      fi
      case "$executable" in
        */postgres)
          echo "PMM PostgreSQL is already running with PID $pid; runtime files were not removed." >&2
          exit 1
          ;;
      esac
    fi
    for path in /srv/postgres*/postmaster.pid /run/postgresql/.s.PGSQL.*.lock /tmp/.s.PGSQL.*.lock; do
      [ -f "$path" ] || continue
      artifact_pid="$(sed -n "1p" "$path")"
      [ "$artifact_pid" = "$pid" ] || continue
      case "$path" in
        *.lock)
          socket_path="${path%.lock}"
          rm -f -- "$path" "$socket_path"
          ;;
        *)
          rm -f -- "$path"
          ;;
      esac
    done
  ' sh "${pid}"
}

wait_for_container

if [[ "$(health_status)" == "healthy" ]]; then
  echo "PMM is already healthy."
  exit 0
fi

stale_postmaster_pid="$(find_stale_postmaster_pid || true)"
if [[ -n "${stale_postmaster_pid}" ]]; then
  echo "Removing stale PMM PostgreSQL runtime files after an unclean shutdown for PID ${stale_postmaster_pid}."
  remove_stale_postmaster_artifacts "${stale_postmaster_pid}"
  docker restart --time 30 "${PMM_CONTAINER}" >/dev/null
fi

wait_for_readiness
echo "PMM recovery check completed successfully."
