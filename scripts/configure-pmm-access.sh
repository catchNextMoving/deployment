#!/usr/bin/env bash
set -Eeuo pipefail
umask 0077

readonly CONFIG_FILE="/etc/catchnexttrading/monitoring.env"
readonly ASSET_ROOT="/opt/catchnexttrading/monitoring"
readonly RUNTIME_USER="cnt-auto-deploy"
readonly SYNC_SCRIPT="/opt/catchnexttrading/runtime/scripts/sync-monitoring-assets.sh"
readonly START_SCRIPT="/opt/catchnexttrading/runtime/scripts/start-monitoring.sh"

if [[ ${EUID} -ne 0 ]]; then
  echo "Run with sudo: sudo bash $0 <bind-address>" >&2
  exit 1
fi
if [[ $# -ne 1 ]]; then
  echo "Usage: sudo bash $0 <127.0.0.1|private-host-ipv4>" >&2
  exit 1
fi
[[ -s "${CONFIG_FILE}" ]] || {
  echo "Missing monitoring configuration: ${CONFIG_FILE}" >&2
  exit 1
}
[[ -L "${ASSET_ROOT}/current" ]] || {
  echo "No monitoring asset release is selected." >&2
  exit 1
}

readonly bind_address="$1"
case "${bind_address}" in
  127.0.0.1|10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) ;;
  *)
    echo "Bind address must be loopback or an RFC1918 IPv4 address." >&2
    exit 1
    ;;
esac
if [[ "${bind_address}" != "127.0.0.1" ]] \
  && ! ip -4 -o address show | grep -Fq " ${bind_address}/"; then
  echo "Private IPv4 address is not assigned to this host: ${bind_address}" >&2
  exit 1
fi

temporary="$(mktemp "${CONFIG_FILE}.tmp.XXXXXX")"
cleanup() {
  rm -f -- "${temporary}"
}
trap cleanup EXIT

awk -v value="${bind_address}" '
  BEGIN { found = 0 }
  index($0, "PMM_BIND_ADDRESS=") == 1 {
    print "PMM_BIND_ADDRESS=" value
    found = 1
    next
  }
  { print }
  END {
    if (!found) print "PMM_BIND_ADDRESS=" value
  }
' "${CONFIG_FILE}" > "${temporary}"
chown root:"${RUNTIME_USER}" "${temporary}"
chmod 0640 "${temporary}"
mv -f -- "${temporary}" "${CONFIG_FILE}"
trap - EXIT

source_sha="$(jq -r '.source_sha // empty' "${ASSET_ROOT}/current/manifest.json")"
[[ "${source_sha}" =~ ^[0-9a-f]{40}$ ]] || {
  echo "Current monitoring source SHA is invalid." >&2
  exit 1
}

bash "${SYNC_SCRIPT}" "${source_sha}"
bash "${START_SCRIPT}"
echo "PMM bind address configured: http://${bind_address}:18081"
