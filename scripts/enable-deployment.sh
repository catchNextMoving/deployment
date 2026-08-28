#!/usr/bin/env bash
set -Eeuo pipefail

readonly RUNTIME_ROOT="/opt/catchnexttrading/runtime"
readonly STATE_ROOT="/opt/catchnexttrading/state"
readonly CONFIG_ROOT="/etc/catchnexttrading"

if [[ ${EUID} -ne 0 ]]; then
  echo "Run with sudo: sudo bash $0" >&2
  exit 1
fi

for file in infra.env weasel.env analyize.env; do
  path="${CONFIG_ROOT}/${file}"
  if [[ ! -s "${path}" ]]; then
    echo "Missing configuration: ${path}" >&2
    exit 1
  fi
  if grep -Eq '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=.*change-me' "${path}"; then
    echo "Unresolved change-me value: ${path}" >&2
    exit 1
  fi
done

docker compose   --env-file "${CONFIG_ROOT}/infra.env"   --file "${RUNTIME_ROOT}/compose/infra.yml"   up --detach --wait

touch "${STATE_ROOT}/deployment-enabled"
chown cnt-auto-deploy:cnt-auto-deploy "${STATE_ROOT}/deployment-enabled"
chmod 0640 "${STATE_ROOT}/deployment-enabled"

systemctl enable --now catchnext-batch-manual-launcher.socket

echo "Central deployment is enabled."
echo "The automatic daily batch timer is intentionally still disabled."
