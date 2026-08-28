#!/usr/bin/env bash
set -Eeuo pipefail

readonly MANUAL_BATCH_SOCKET_GROUP="catchnext-api"
readonly MANUAL_BATCH_SOCKET_GID="10001"

if [[ ${EUID} -ne 0 ]]; then
  echo "Run with sudo: sudo bash $0" >&2
  exit 1
fi

group_entry="$(getent group "${MANUAL_BATCH_SOCKET_GROUP}" || true)"
if [[ -n "${group_entry}" ]]; then
  actual_gid="$(cut -d: -f3 <<<"${group_entry}")"
  [[ "${actual_gid}" == "${MANUAL_BATCH_SOCKET_GID}" ]] || {
    echo "Group ${MANUAL_BATCH_SOCKET_GROUP} has unexpected GID ${actual_gid}." >&2
    exit 1
  }
  exit 0
fi

gid_entry="$(getent group "${MANUAL_BATCH_SOCKET_GID}" || true)"
[[ -z "${gid_entry}" ]] || {
  echo "GID ${MANUAL_BATCH_SOCKET_GID} is already assigned to ${gid_entry%%:*}." >&2
  exit 1
}

groupadd --system --gid "${MANUAL_BATCH_SOCKET_GID}" "${MANUAL_BATCH_SOCKET_GROUP}"

getent group "${MANUAL_BATCH_SOCKET_GROUP}" >/dev/null
[[ "$(getent group "${MANUAL_BATCH_SOCKET_GROUP}" | cut -d: -f3)" == "${MANUAL_BATCH_SOCKET_GID}" ]]
