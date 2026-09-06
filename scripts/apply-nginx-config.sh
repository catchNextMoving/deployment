#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_ROOT
REPOSITORY_ROOT="$(cd -- "${SCRIPT_ROOT}/.." && pwd)"
readonly REPOSITORY_ROOT
readonly TARGET_CONFIG="/etc/nginx/conf.d/catchnexttrading.conf"
readonly TLS_CERTIFICATE="/etc/letsencrypt/live/catchnexttrading.com/fullchain.pem"
readonly TLS_PRIVATE_KEY="/etc/letsencrypt/live/catchnexttrading.com/privkey.pem"

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run this script as root." >&2
  exit 1
fi

source_config="${REPOSITORY_ROOT}/nginx/catchnexttrading.conf"
if [[ -s "${TLS_CERTIFICATE}" && -s "${TLS_PRIVATE_KEY}" ]]; then
  source_config="${REPOSITORY_ROOT}/nginx/catchnexttrading-tls.conf"
fi
[[ -s "${source_config}" ]] || {
  echo "Nginx source configuration is missing: ${source_config}" >&2
  exit 1
}

if [[ -e "${TARGET_CONFIG}" ]] && cmp -s -- "${source_config}" "${TARGET_CONFIG}"; then
  /usr/sbin/nginx -t
  echo "Nginx configuration is already current."
  exit 0
fi

backup=""
had_previous="false"
if [[ -e "${TARGET_CONFIG}" ]]; then
  backup="$(mktemp /etc/nginx/conf.d/catchnexttrading.conf.rollback.XXXXXX)"
  cp --preserve=mode,ownership,timestamps -- "${TARGET_CONFIG}" "${backup}"
  had_previous="true"
fi

rollback() {
  local exit_code="$?"
  trap - ERR

  if [[ "${had_previous}" == "true" ]]; then
    mv -Tf -- "${backup}" "${TARGET_CONFIG}"
  else
    rm -f -- "${TARGET_CONFIG}"
  fi

  /usr/sbin/nginx -t >/dev/null 2>&1 || true
  /usr/bin/systemctl reload nginx >/dev/null 2>&1 || true
  echo "Nginx configuration apply failed; the previous configuration was restored." >&2
  exit "${exit_code}"
}
trap rollback ERR

install -o root -g root -m 0644 "${source_config}" "${TARGET_CONFIG}"
/usr/sbin/nginx -t
/usr/bin/systemctl reload nginx

trap - ERR
if [[ -n "${backup}" ]]; then
  rm -f -- "${backup}"
fi

echo "Nginx configuration applied with a graceful reload."
