#!/usr/bin/env bash
set -Eeuo pipefail

readonly RUNTIME_ROOT="/opt/catchnexttrading/runtime"
readonly CONFIG_FILE="/etc/catchnexttrading/infra.env"

[[ -s "${CONFIG_FILE}" ]] || {
  echo "Missing configuration: ${CONFIG_FILE}" >&2
  exit 1
}
if grep -Eq '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=.*change-me' "${CONFIG_FILE}"; then
  echo "Unresolved change-me value: ${CONFIG_FILE}" >&2
  exit 1
fi

docker compose   --env-file "${CONFIG_FILE}"   --file "${RUNTIME_ROOT}/compose/infra.yml"   up --detach --wait
