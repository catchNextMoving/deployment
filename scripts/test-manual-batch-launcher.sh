#!/usr/bin/env bash
# shellcheck disable=SC1091
set -Eeuo pipefail

SCRIPT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_ROOT

temporary_root="$(mktemp -d)"
trap 'rm -rf -- "${temporary_root}"' EXIT
export DEPLOYMENT_MARKER="${temporary_root}/deployment-enabled"
export BATCH_STATE_FILE="${temporary_root}/weasel-batch.env"

# shellcheck source=handle-manual-batch-connection.sh
source "${SCRIPT_ROOT}/handle-manual-batch-connection.sh"

query_request_state() {
  [[ "$1" == "41" || "$1" == "9223372036854775807" ]]
}

start_manual_service() {
  [[ "$1" == "41" || "$1" == "9223372036854775807" ]]
}

assert_response() {
  local input="$1"
  local expected="$2"
  local actual
  actual="$(printf '%b' "${input}" | main 2>/dev/null)"
  [[ "${actual}" == "${expected}" ]] || {
    echo "Expected ${expected}, got ${actual} for input ${input@Q}" >&2
    exit 1
  }
}

touch "${DEPLOYMENT_MARKER}"
printf 'image=test\n' > "${BATCH_STATE_FILE}"

assert_response '41\n' STARTED
assert_response '9223372036854775807\n' STARTED
assert_response '42\n' ERROR
assert_response '41' ERROR
assert_response '\n' ERROR
assert_response '0\n' ERROR
assert_response '01\n' ERROR
assert_response '+1\n' ERROR
assert_response '1 \n' ERROR
assert_response '9223372036854775808\n' ERROR
assert_response '41\n42\n' ERROR
assert_response '123456789012345678901\n' ERROR

echo "Manual batch launcher protocol tests passed."
