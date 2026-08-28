#!/usr/bin/env bash
set -Eeuo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPOSITORY_ROOT

if [[ ${EUID} -ne 0 ]]; then
  echo "Run with sudo: sudo bash $0" >&2
  exit 1
fi

bash "${REPOSITORY_ROOT}/scripts/ensure-manual-batch-socket-group.sh"
bash "${REPOSITORY_ROOT}/scripts/sync-runtime.sh"
bash "${REPOSITORY_ROOT}/scripts/configure-manual-batch-launcher-env.sh"

units=(
  catchnext-batch-manual@.service
  catchnext-batch-manual-launcher@.service
  catchnext-batch-manual-launcher.socket
)
for unit in "${units[@]}"; do
  install -o root -g root -m 0644 \
    "${REPOSITORY_ROOT}/systemd/${unit}" "/etc/systemd/system/${unit}"
done

/usr/bin/systemd-analyze verify \
  /etc/systemd/system/catchnext-batch-manual@.service \
  /etc/systemd/system/catchnext-batch-manual-launcher@.service \
  /etc/systemd/system/catchnext-batch-manual-launcher.socket
/usr/bin/systemctl daemon-reload
/usr/bin/systemctl enable --now catchnext-batch-manual-launcher.socket

socket_path="/run/catchnexttrading/manual-batch.sock"
[[ -S "${socket_path}" ]] || {
  echo "Manual batch launcher socket was not created: ${socket_path}" >&2
  exit 1
}
[[ "$(stat -c '%u:%g:%a' "${socket_path}")" == "0:10001:660" ]] || {
  echo "Unexpected manual batch launcher socket ownership or mode." >&2
  exit 1
}

echo "Manual batch socket is ready. The legacy queue timer has not been changed."
