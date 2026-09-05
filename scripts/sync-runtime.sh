#!/usr/bin/env bash
set -Eeuo pipefail

SOURCE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly SOURCE_ROOT
readonly RUNTIME_ROOT="/opt/catchnexttrading/runtime"
readonly RUNTIME_USER="cnt-auto-deploy"

if [[ ! -d /opt/catchnexttrading ]]; then
  echo "Runtime is not bootstrapped. Run scripts/bootstrap-runtime.sh with sudo first." >&2
  exit 1
fi

for directory in compose infra monitoring nginx scripts systemd; do
  install -d -m 0750 "${RUNTIME_ROOT}/${directory}"
  cp -a "${SOURCE_ROOT}/${directory}/." "${RUNTIME_ROOT}/${directory}/"
done

if [[ -e /opt/catchnexttrading/state/manual-batch-socket-cutover-complete ]]; then
  rm -f -- \
    "${RUNTIME_ROOT}/systemd/catchnext-batch-queue.service" \
    "${RUNTIME_ROOT}/systemd/catchnext-batch-queue.timer" \
    "${RUNTIME_ROOT}/scripts/dispatch-queued-batches.sh"
fi

if [[ ${EUID} -eq 0 ]]; then
  chown -R "${RUNTIME_USER}:${RUNTIME_USER}" "${RUNTIME_ROOT}"
fi
