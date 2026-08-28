#!/usr/bin/env bash
set -Eeuo pipefail

readonly CONFIG_FILE="/etc/catchnexttrading/weasel.env"
readonly CONFIG_GROUP="cnt-auto-deploy"

if [[ ${EUID} -ne 0 ]]; then
  echo "Run with sudo: sudo bash $0" >&2
  exit 1
fi
[[ -s "${CONFIG_FILE}" ]] || {
  echo "Missing configuration: ${CONFIG_FILE}" >&2
  exit 1
}

temporary="$(mktemp)"
trap 'rm -f -- "${temporary}"' EXIT

awk '
  !/^ADMIN_BATCH_MANUAL_SYSTEMD_/ &&
  !/^ADMIN_BATCH_MANUAL_LAUNCHER_MODE=/ &&
  !/^ADMIN_BATCH_MANUAL_LAUNCHER_SOCKET_PATH=/ &&
  !/^ADMIN_BATCH_MANUAL_LAUNCHER_SOCKET_TIMEOUT_MILLIS=/
' "${CONFIG_FILE}" > "${temporary}"

printf '%s\n' \
  'ADMIN_BATCH_MANUAL_LAUNCHER_MODE=unix-socket' \
  'ADMIN_BATCH_MANUAL_LAUNCHER_SOCKET_PATH=/run/catchnexttrading/manual-batch.sock' \
  'ADMIN_BATCH_MANUAL_LAUNCHER_SOCKET_TIMEOUT_MILLIS=5000' \
  >> "${temporary}"

install -o root -g "${CONFIG_GROUP}" -m 0640 "${temporary}" "${CONFIG_FILE}"
echo "Manual batch launcher API configuration is ready."
