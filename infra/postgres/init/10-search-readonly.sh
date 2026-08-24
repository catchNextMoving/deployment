#!/usr/bin/env bash
set -Eeuo pipefail

: "${POSTGRES_DB:?}"
: "${POSTGRES_USER:?}"
: "${SEARCH_DB_USERNAME:?}"
: "${SEARCH_DB_PASSWORD:?}"

psql \
  --username "${POSTGRES_USER}" \
  --dbname "${POSTGRES_DB}" \
  --set=ON_ERROR_STOP=1 \
  --set=app_user="${POSTGRES_USER}" \
  --set=readonly_user="${SEARCH_DB_USERNAME}" \
  --set=readonly_password="${SEARCH_DB_PASSWORD}" <<'SQL'
create extension if not exists vector;

select format(
  'create role %I login password %L',
  :'readonly_user',
  :'readonly_password'
)
where not exists (
  select 1 from pg_roles where rolname = :'readonly_user'
) \gexec

select format('grant connect on database %I to %I', current_database(), :'readonly_user') \gexec
select format('grant usage on schema public to %I', :'readonly_user') \gexec
select format('grant select on all tables in schema public to %I', :'readonly_user') \gexec
select format('grant select on all sequences in schema public to %I', :'readonly_user') \gexec
select format(
  'alter default privileges for role %I in schema public grant select on tables to %I',
  :'app_user',
  :'readonly_user'
) \gexec
SQL
