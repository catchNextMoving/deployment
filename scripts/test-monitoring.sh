#!/usr/bin/env bash
set -Eeuo pipefail

readonly PROMETHEUS_URL="http://127.0.0.1:19090"
readonly RUNTIME_ROOT="/opt/catchnexttrading/runtime"
readonly CONFIG_ROOT="/etc/catchnexttrading"

if [[ ${EUID} -ne 0 ]]; then
  echo "Run with sudo: sudo bash $0" >&2
  exit 1
fi

bash "${RUNTIME_ROOT}/scripts/update-monitoring-storage-metrics.sh"

grafana_bind_address="$(grep -m1 "^GRAFANA_BIND_ADDRESS=" "${CONFIG_ROOT}/monitoring.env" | cut -d= -f2- || true)"
pmm_bind_address="$(grep -m1 "^PMM_BIND_ADDRESS=" "${CONFIG_ROOT}/monitoring.env" | cut -d= -f2- || true)"
readonly GRAFANA_URL="http://${grafana_bind_address:-127.0.0.1}:13000"
readonly PMM_URL="http://${pmm_bind_address:-127.0.0.1}:18081"

curl --fail --silent --show-error "${PROMETHEUS_URL}/-/ready" >/dev/null
curl --fail --silent --show-error "${GRAFANA_URL}/api/health" | jq --exit-status '.database == "ok"' >/dev/null
curl --fail --silent --show-error "${PMM_URL}/v1/server/readyz" >/dev/null
pmm_admin_password="$(grep -m1 '^PMM_ADMIN_PASSWORD=' "${CONFIG_ROOT}/monitoring.env" | cut -d= -f2-)"
[[ -n "${pmm_admin_password}" ]] || {
  echo "PMM administrator password is missing." >&2
  exit 1
}
for endpoint in \
  graph/api/datasources/uid/catchnext-prometheus \
  graph/api/datasources/uid/catchnext-pmm-metrics \
  graph/api/datasources/uid/catchnext-pmm-clickhouse \
  graph/api/dashboards/uid/catchnext-pmm-postgres; do
  curl --fail --silent --show-error \
    --user "admin:${pmm_admin_password}" \
    "${PMM_URL}/${endpoint}" >/dev/null
done
docker exec catchnext-pmm-client /usr/local/percona/pmm/bin/pmm-admin status --wait=10s >/dev/null
docker exec catchnext-pmm-client /usr/local/percona/pmm/bin/pmm-admin inventory list services --service-type=postgresql --json \
  | jq --exit-status '.. | objects | select((.service_name? // .serviceName? // .name? // "") == "catchnext-postgres-prod")' >/dev/null
docker exec \
  --env QUERY="select (position('pg_stat_statements' in current_setting('shared_preload_libraries')) > 0 and exists (select 1 from pg_extension where extname = 'pg_stat_statements'))::int" \
  catchnext-postgres sh -ec \
  'exec psql --no-psqlrc --tuples-only --no-align --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" --command "$QUERY"' \
  | grep -qx 1
curl --fail --silent --show-error http://127.0.0.1:13100/ready >/dev/null
curl --fail --silent --show-error http://127.0.0.1:12345/-/healthy >/dev/null
curl --fail --silent --show-error http://127.0.0.1:19093/-/ready >/dev/null

curl --fail --silent --show-error "${PROMETHEUS_URL}/api/v1/status/config" \
  | jq --exit-status '.status == "success"' >/dev/null
curl --fail --silent --show-error "${PROMETHEUS_URL}/api/v1/rules" \
  | jq --exit-status '.status == "success" and ([.data.groups[].rules[]] | length > 0)' >/dev/null

core_down="$(curl --fail --silent --show-error \
  --get --data-urlencode 'query=up{job=~"prometheus|postgres|redis|loki|alloy|node"} != 1' \
  "${PROMETHEUS_URL}/api/v1/query" | jq '.data.result | length')"
[[ "${core_down}" == "0" ]] || {
  echo "One or more core monitoring targets are down." >&2
  exit 1
}

storage_metrics="0"
for _ in {1..30}; do
  storage_metrics="$(curl --fail --silent --show-error \
    --get --data-urlencode 'query=catchnext_monitoring_storage_bytes{component=~"loki|pmm"}' \
    "${PROMETHEUS_URL}/api/v1/query" | jq '.data.result | length')"
  [[ "${storage_metrics}" == "2" ]] && break
  sleep 2
done
[[ "${storage_metrics}" == "2" ]] || {
  echo "Monitoring storage usage metrics are unavailable." >&2
  exit 1
}

storage_metrics_fresh="0"
for _ in {1..30}; do
  storage_metrics_fresh="$(curl --fail --silent --show-error \
    --get --data-urlencode 'query=time() - catchnext_monitoring_storage_metrics_timestamp_seconds{component=~"loki|pmm"} <= 120' \
    "${PROMETHEUS_URL}/api/v1/query" | jq '.data.result | length')"
  [[ "${storage_metrics_fresh}" == "2" ]] && break
  sleep 2
done
[[ "${storage_metrics_fresh}" == "2" ]] || {
  echo "Monitoring storage usage metrics are stale." >&2
  exit 1
}

storage_over_budget="$(curl --fail --silent --show-error \
  --get --data-urlencode 'query=catchnext_monitoring_storage_bytes{component=~"loki|pmm"} >= catchnext_monitoring_storage_budget_bytes{component=~"loki|pmm"}' \
  "${PROMETHEUS_URL}/api/v1/query" | jq '.data.result | length')"
[[ "${storage_over_budget}" == "0" ]] || {
  echo "Monitoring storage usage reached an operational budget." >&2
  exit 1
}

echo "Core monitoring checks passed."
curl --fail --silent --show-error "${PROMETHEUS_URL}/api/v1/targets" \
  | jq -r '.data.activeTargets[] | [.labels.job,.labels.instance,.health] | @tsv'
