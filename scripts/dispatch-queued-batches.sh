#!/usr/bin/env bash
set -Eeuo pipefail

[[ -e /opt/catchnexttrading/state/deployment-enabled ]] || exit 0
[[ -s /opt/catchnexttrading/state/weasel-batch.env ]] || exit 0

readonly QUERY="select id from daily_market_data_manual_request where status = 'QUEUED' order by created_at, id limit 20"

mapfile -t request_ids < <(
  docker exec --env QUERY="${QUERY}" catchnext-postgres sh -ec     'psql --no-psqlrc --tuples-only --no-align --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" --command "$QUERY"'
)

for request_id in "${request_ids[@]}"; do
  [[ "${request_id}" =~ ^[0-9]+$ ]] || continue
  systemctl start "catchnext-batch-manual@${request_id}.service"
done
