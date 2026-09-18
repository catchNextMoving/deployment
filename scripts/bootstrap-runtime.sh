#!/usr/bin/env bash
set -Eeuo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPOSITORY_ROOT
readonly RUNNER_USER="cnt-auto-deploy"
readonly RUNTIME_ROOT="/opt/catchnexttrading"
readonly CONFIG_ROOT="/etc/catchnexttrading"
readonly TLS_CERTIFICATE="/etc/letsencrypt/live/catchnexttrading.com/fullchain.pem"
readonly TLS_PRIVATE_KEY="/etc/letsencrypt/live/catchnexttrading.com/privkey.pem"

if [[ ${EUID} -ne 0 ]]; then
  echo "Run with sudo: sudo bash $0" >&2
  exit 1
fi

if ! id "${RUNNER_USER}" >/dev/null 2>&1; then
  echo "Runner account does not exist: ${RUNNER_USER}" >&2
  exit 1
fi

bash "${REPOSITORY_ROOT}/scripts/ensure-manual-batch-socket-group.sh"

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install --yes nginx curl jq openssl

usermod --append --groups www-data "${RUNNER_USER}"

install -d -o "${RUNNER_USER}" -g "${RUNNER_USER}" -m 0750 "${RUNTIME_ROOT}/runtime"
install -d -o "${RUNNER_USER}" -g "${RUNNER_USER}" -m 0750 "${RUNTIME_ROOT}/state"
install -d -o "${RUNNER_USER}" -g "${RUNNER_USER}" -m 0750 "${RUNTIME_ROOT}/state/nginx"
install -d -o "${RUNNER_USER}" -g "${RUNNER_USER}" -m 0750 "${RUNTIME_ROOT}/state/search-gateway"
install -d -o "${RUNNER_USER}" -g "${RUNNER_USER}" -m 0750 "${RUNTIME_ROOT}/state/pending"
deployment_lock="${RUNTIME_ROOT}/state/deployment.lock"
[[ ! -L "${deployment_lock}" ]] || {
  echo "Deployment lock must not be a symbolic link: ${deployment_lock}" >&2
  exit 1
}
if [[ ! -e "${deployment_lock}" ]]; then
  install -o "${RUNNER_USER}" -g "${RUNNER_USER}" -m 0640 /dev/null "${deployment_lock}"
else
  chown "${RUNNER_USER}:${RUNNER_USER}" "${deployment_lock}"
  chmod 0640 "${deployment_lock}"
fi
install -d -o "${RUNNER_USER}" -g www-data -m 2750 "${RUNTIME_ROOT}/frontend"
install -d -o "${RUNNER_USER}" -g www-data -m 2750 "${RUNTIME_ROOT}/frontend/releases"
container_data_directories=(
  "${RUNTIME_ROOT}/data/attachments/chat"
  "${RUNTIME_ROOT}/data/attachments/community"
  "${RUNTIME_ROOT}/data/binance"
)
install -d -o root -g root -m 0750 "${container_data_directories[@]}"
chown 10001:10001 "${container_data_directories[@]}"
install -d -o root -g "${RUNNER_USER}" -m 0750 "${CONFIG_ROOT}"

env_value() {
  local key="$1"
  local file="$2"
  awk -v key="${key}" '
    index($0, key "=") == 1 {
      print substr($0, length(key) + 2)
      exit
    }
  ' "${file}"
}

if [[ ! -e "${CONFIG_ROOT}/infra.env" ]]; then
  postgres_password="$(openssl rand -hex 32)"
  search_db_password="$(openssl rand -hex 32)"
  session_redis_password="$(openssl rand -hex 32)"
  search_redis_password="$(openssl rand -hex 32)"
  temporary="$(mktemp)"

  sed     -e "s|^POSTGRES_PASSWORD=.*|POSTGRES_PASSWORD=${postgres_password}|"     -e "s|^SEARCH_DB_PASSWORD=.*|SEARCH_DB_PASSWORD=${search_db_password}|"     -e "s|^SESSION_REDIS_PASSWORD=.*|SESSION_REDIS_PASSWORD=${session_redis_password}|"     -e "s|^SEARCH_REDIS_PASSWORD=.*|SEARCH_REDIS_PASSWORD=${search_redis_password}|"     "${REPOSITORY_ROOT}/config/infra.env.example" > "${temporary}"
  install -o root -g "${RUNNER_USER}" -m 0640 "${temporary}" "${CONFIG_ROOT}/infra.env"
  rm -f -- "${temporary}"
fi

postgres_password="$(env_value POSTGRES_PASSWORD "${CONFIG_ROOT}/infra.env")"
search_db_password="$(env_value SEARCH_DB_PASSWORD "${CONFIG_ROOT}/infra.env")"
session_redis_password="$(env_value SESSION_REDIS_PASSWORD "${CONFIG_ROOT}/infra.env")"
search_redis_password="$(env_value SEARCH_REDIS_PASSWORD "${CONFIG_ROOT}/infra.env")"

if [[ ! -e "${CONFIG_ROOT}/weasel.env" ]]; then
  temporary="$(mktemp)"
  sed     -e "s|^DB_PROD_PASSWORD=.*|DB_PROD_PASSWORD=${postgres_password}|"     -e "s|^REDIS_PASSWORD=.*|REDIS_PASSWORD=${session_redis_password}|"     "${REPOSITORY_ROOT}/config/weasel.env.example" > "${temporary}"
  install -o root -g "${RUNNER_USER}" -m 0640 "${temporary}" "${CONFIG_ROOT}/weasel.env"
  rm -f -- "${temporary}"
fi
bash "${REPOSITORY_ROOT}/scripts/configure-manual-batch-launcher-env.sh"

if [[ ! -e "${CONFIG_ROOT}/analyize.env" ]]; then
  temporary="$(mktemp)"
  sed     -e "s|^DB_PROD_PASSWORD=.*|DB_PROD_PASSWORD=${search_db_password}|"     -e "s|^SEARCH_IDEMPOTENCY_REDIS_PASSWORD=.*|SEARCH_IDEMPOTENCY_REDIS_PASSWORD=${search_redis_password}|"     "${REPOSITORY_ROOT}/config/analyize.env.example" > "${temporary}"
  install -o root -g "${RUNNER_USER}" -m 0640 "${temporary}" "${CONFIG_ROOT}/analyize.env"
  rm -f -- "${temporary}"
fi

bash "${REPOSITORY_ROOT}/scripts/sync-runtime.sh"

if [[ ! -e "${RUNTIME_ROOT}/state/nginx/api-upstream.conf" ]]; then
  printf 'server 127.0.0.1:18180;\n' > "${RUNTIME_ROOT}/state/nginx/api-upstream.conf"
fi
chown "${RUNNER_USER}:${RUNNER_USER}" "${RUNTIME_ROOT}/state/nginx/"*.conf
chmod 0640 "${RUNTIME_ROOT}/state/nginx/"*.conf
if [[ ! -e "${RUNTIME_ROOT}/state/search-gateway/default.conf" ]]; then
  sed 's|__SEARCH_UPSTREAM__|analyize-server-blue:8000|' \
    "${REPOSITORY_ROOT}/nginx/search-gateway.conf.template" \
    > "${RUNTIME_ROOT}/state/search-gateway/default.conf"
fi
chown "${RUNNER_USER}:${RUNNER_USER}" "${RUNTIME_ROOT}/state/search-gateway/default.conf"
chmod 0640 "${RUNTIME_ROOT}/state/search-gateway/default.conf"

install -d -o root -g root -m 0755 /var/lib/letsencrypt/.well-known/acme-challenge
install -d -o root -g root -m 0755 /etc/letsencrypt/renewal-hooks/deploy
install -o root -g root -m 0755 "${REPOSITORY_ROOT}/scripts/certbot-deploy-hook.sh" \
  /etc/letsencrypt/renewal-hooks/deploy/catchnexttrading-reload-nginx
nginx_config="${REPOSITORY_ROOT}/nginx/catchnexttrading.conf"
if [[ -s "${TLS_CERTIFICATE}" && -s "${TLS_PRIVATE_KEY}" ]]; then
  nginx_config="${REPOSITORY_ROOT}/nginx/catchnexttrading-tls.conf"
fi
install -o root -g root -m 0644 "${nginx_config}" /etc/nginx/conf.d/catchnexttrading.conf
install -d -o root -g root -m 0755 /etc/systemd/system/nginx.service.d
install -o root -g root -m 0644 "${REPOSITORY_ROOT}/systemd/nginx-docker-ordering.conf" \
  /etc/systemd/system/nginx.service.d/catchnext-docker-ordering.conf

if [[ -L /etc/nginx/sites-enabled/default ]]; then
  unlink /etc/nginx/sites-enabled/default
fi

units=(
  catchnext-batch-manual@.service
  catchnext-batch-manual-launcher@.service
  catchnext-batch-manual-launcher.socket
  catchnext-batch-daily.service
  catchnext-batch-daily.timer
)
for unit in "${units[@]}"; do
  install -o root -g root -m 0644 "${REPOSITORY_ROOT}/systemd/${unit}" "/etc/systemd/system/${unit}"
done

printf '%s\n'   "${RUNNER_USER} ALL=(root) NOPASSWD: /usr/sbin/nginx -t"   "${RUNNER_USER} ALL=(root) NOPASSWD: /usr/bin/systemctl reload nginx"   > /etc/sudoers.d/catchnext-deployment-nginx
chmod 0440 /etc/sudoers.d/catchnext-deployment-nginx
visudo -cf /etc/sudoers.d/catchnext-deployment-nginx

systemctl daemon-reload
nginx -t
systemctl enable --now nginx
systemctl reload nginx

echo
echo "Runtime bootstrap completed."
echo "Runtime configuration is stored under ${CONFIG_ROOT}."
if [[ "${nginx_config}" == *-tls.conf ]]; then
  echo "Public HTTPS configuration is active."
else
  echo "HTTP certificate bootstrap configuration is active."
fi
if [[ -e "${RUNTIME_ROOT}/state/deployment-enabled" ]]; then
  echo "Central deployment is enabled."
else
  echo "Central deployment is disabled until enable-deployment.sh succeeds."
fi
