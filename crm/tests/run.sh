#!/usr/bin/env bash
# Spielt Stub + Migration + Demo-Daten + Tests in eine frische lokale DB.
# Nutzung: PGHOST=/pfad PGPORT=5432 PGUSER=postgres ./tests/run.sh
set -euo pipefail
cd "$(dirname "$0")/.."

DB="${CRM_TEST_DB:-crm_test}"
PSQL=(psql -v ON_ERROR_STOP=1 -q)

"${PSQL[@]}" -d postgres -c "drop database if exists ${DB}" -c "create database ${DB}"
"${PSQL[@]}" -d "$DB" -f tests/supabase_stub.sql
for f in supabase/migrations/*.sql; do
  "${PSQL[@]}" -d "$DB" -f "$f"
done
"${PSQL[@]}" -d "$DB" -f supabase/demo_seed.sql
"${PSQL[@]}" -d "$DB" -f tests/crm_tests.sql
