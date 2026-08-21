#!/usr/bin/env bash
set -Eeuo pipefail

readonly REPOSITORY="catchNextMoving/deployment"
readonly RUNNER_USER="cnt-auto-deploy"
readonly RUNNER_NAME="wcwdfu-server-deploy-01"
readonly RUNNER_LABELS="canect-onprem,deployment"
readonly RUNNER_ROOT="/opt/catchnexttrading/actions-runner"
readonly RUNNER_HOME="/home/${RUNNER_USER}"

if [[ ${EUID} -ne 0 ]]; then
  echo "Run this script with sudo: sudo bash $0" >&2
  exit 1
fi

calling_user="${SUDO_USER:-}"
if [[ -z "${calling_user}" || "${calling_user}" == "root" ]]; then
  echo "Run this script from the GitHub-authenticated account using sudo." >&2
  exit 1
fi

calling_home="$(getent passwd "${calling_user}" | cut -d: -f6)"
if [[ -z "${calling_home}" ]]; then
  echo "Could not determine the home directory for ${calling_user}." >&2
  exit 1
fi

for command_name in curl gh sha256sum tar; do
  if ! command -v "${command_name}" >/dev/null 2>&1; then
    echo "Required command is missing: ${command_name}" >&2
    exit 1
  fi
done

gh_as_calling_user() {
  runuser -u "${calling_user}" -- env \
    HOME="${calling_home}" \
    GH_CONFIG_DIR="${calling_home}/.config/gh" \
    gh "$@"
}

gh_as_calling_user auth status >/dev/null

if ! getent group docker >/dev/null; then
  echo "Docker group does not exist. Install Docker before the runner." >&2
  exit 1
fi

if ! id "${RUNNER_USER}" >/dev/null 2>&1; then
  useradd \
    --system \
    --create-home \
    --home-dir "${RUNNER_HOME}" \
    --shell /usr/sbin/nologin \
    --user-group \
    "${RUNNER_USER}"
fi

usermod --append --groups docker "${RUNNER_USER}"
install -d -o root -g root -m 0755 /opt/catchnexttrading
install -d -o "${RUNNER_USER}" -g "${RUNNER_USER}" -m 0750 "${RUNNER_ROOT}"

if [[ ! -f "${RUNNER_ROOT}/.runner" ]]; then
  runner_tag="$(gh_as_calling_user api repos/actions/runner/releases/latest --jq '.tag_name')"
  runner_version="${runner_tag#v}"
  asset_name="actions-runner-linux-x64-${runner_version}.tar.gz"
  asset_query=".assets[] | select(.name == \"${asset_name}\")"
  asset_url="$(gh_as_calling_user api repos/actions/runner/releases/latest --jq "${asset_query} | .browser_download_url")"
  asset_digest="$(gh_as_calling_user api repos/actions/runner/releases/latest --jq "${asset_query} | .digest")"

  if [[ -z "${asset_url}" || -z "${asset_digest}" || "${asset_digest}" == "null" ]]; then
    echo "Could not resolve the runner release asset or its checksum." >&2
    exit 1
  fi

  temporary_directory="$(mktemp -d)"
  archive_path="${temporary_directory}/${asset_name}"

  cleanup() {
    rm -rf -- "${temporary_directory}"
  }
  trap cleanup EXIT

  curl --fail --location --proto '=https' --tlsv1.2 \
    --output "${archive_path}" \
    "${asset_url}"

  expected_sha256="${asset_digest#sha256:}"
  printf '%s  %s\n' "${expected_sha256}" "${archive_path}" | sha256sum --check --strict

  tar --extract --gzip --file "${archive_path}" --directory "${RUNNER_ROOT}"
  chown -R "${RUNNER_USER}:${RUNNER_USER}" "${RUNNER_ROOT}"

  registration_token="$(gh_as_calling_user api \
    --method POST \
    "repos/${REPOSITORY}/actions/runners/registration-token" \
    --jq '.token')"

  cd "${RUNNER_ROOT}"
  runuser -u "${RUNNER_USER}" -- env HOME="${RUNNER_HOME}" \
    ./config.sh \
    --url "https://github.com/${REPOSITORY}" \
    --token "${registration_token}" \
    --name "${RUNNER_NAME}" \
    --labels "${RUNNER_LABELS}" \
    --work _work \
    --unattended \
    --replace
  unset registration_token
fi

cd "${RUNNER_ROOT}"
service_name="actions.runner.${REPOSITORY//\//-}.${RUNNER_NAME}.service"
if ! systemctl list-unit-files --type=service | grep -qF "${service_name}"; then
  ./svc.sh install "${RUNNER_USER}"
fi
./svc.sh start

echo
echo "Runner installation completed."
echo "Repository: https://github.com/${REPOSITORY}"
echo "Runner name: ${RUNNER_NAME}"
echo "Runner labels: ${RUNNER_LABELS}"
