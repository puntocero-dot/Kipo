#!/usr/bin/env bash
# Prueba local de Kipo Créditos sin Supabase: levanta un clúster PostgreSQL 16
# desechable, aplica supabase/tests/local/stub.sql y las migraciones lending
# (0028 en adelante, en orden) y corre cada supabase/tests/lending/*.test.sql.
# Imprime "ok" / "not ok" por archivo y sale con código distinto de cero si algo
# falla. Siempre detiene y borra el clúster.
#
# Requisitos: PostgreSQL 16 (/usr/lib/postgresql/16/bin), pgTAP instalado
# (apt-get install postgresql-16-pgtap), y ejecutarse como root (usa `su postgres`).
# Variables opcionales: PGBIN, PGPORT, KEEP=1 (no borra el clúster al final), VERBOSE=1
# (imprime la salida completa de cada prueba), LENDING_ROOT (raíz alterna con supabase/).
set -u

ROOT="${LENDING_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
PGBIN="${PGBIN:-/usr/lib/postgresql/16/bin}"
PORT="${PGPORT:-54329}"
BASE="$(mktemp -d /var/lib/postgresql/lending-test.XXXXXX)"
DATA="$BASE/data"
SOCK="$BASE/sock"
LOG="$BASE/server.log"
DB=lendingtest

pg() { su postgres -c "$*"; }

cleanup() {
  if [ -d "$DATA" ]; then
    pg "$PGBIN/pg_ctl -D '$DATA' -m immediate stop" >/dev/null 2>&1 || true
  fi
  [ "${KEEP:-0}" = "1" ] || rm -rf "$BASE"
}
trap cleanup EXIT INT TERM

chown postgres:postgres "$BASE"
mkdir -p "$DATA" "$SOCK" && chown postgres:postgres "$DATA" "$SOCK" && chmod 700 "$DATA"

pg "$PGBIN/initdb -D '$DATA' -A trust -U postgres --no-sync" >/dev/null || { echo "initdb falló"; exit 2; }
pg "$PGBIN/pg_ctl -D '$DATA' -o \"-p $PORT -k '$SOCK' -c listen_addresses='' -c fsync=off -c synchronous_commit=off -c full_page_writes=off\" -l '$LOG' -w start" >/dev/null \
  || { echo "pg_ctl start falló"; cat "$LOG"; exit 2; }

PSQL_BASE="$PGBIN/psql -X -h '$SOCK' -p $PORT -U postgres"
pg "$PSQL_BASE -d postgres -v ON_ERROR_STOP=1 -q -c 'create database $DB'" || { echo "no se pudo crear la base"; exit 2; }

run_sql_file() { # archivo
  # Se lee como root y se pasa por stdin: el usuario postgres puede no tener acceso a la ruta.
  pg "$PSQL_BASE -d $DB -v ON_ERROR_STOP=1 -q -f -" < "$1" 2>&1
}

echo "== stub de Supabase"
out=$(run_sql_file "$ROOT/supabase/tests/local/stub.sql") || { echo "$out"; echo "stub falló"; exit 2; }

echo "== migraciones lending"
for f in $(ls "$ROOT"/supabase/migrations/00{28..99}_*.sql 2>/dev/null | sort); do
  case "$(basename "$f")" in *_lending_*) ;; *) continue ;; esac
  if ! out=$(run_sql_file "$f"); then
    echo "$out"
    echo "FALLÓ la migración $(basename "$f")"
    exit 2
  fi
  echo "aplicada $(basename "$f")"
done

echo "== pruebas pgTAP"
fail=0
for t in "$ROOT"/supabase/tests/lending/*.test.sql; do
  name=$(basename "$t")
  out=$(pg "$PSQL_BASE -d $DB -t -A -f -" < "$t" 2>&1)
  rc=$?
  nfail=$(printf '%s\n' "$out" | grep -c '^not ok')
  nok=$(printf '%s\n' "$out" | grep -c '^ok')
  if [ $rc -ne 0 ] || [ "$nfail" -ne 0 ] || printf '%s\n' "$out" | grep -qE '^(# Looks like|ERROR:|psql:.*ERROR)'; then
    echo "not ok  $name  ($nok ok, $nfail not ok, rc=$rc)"
    printf '%s\n' "$out" | grep -E -A6 '^(not ok|ERROR|psql:|# )' | head -60
    fail=1
  else
    echo "ok      $name  ($nok pruebas)"
  fi
  [ "${VERBOSE:-0}" = "1" ] && printf '%s\n' "$out"
done

[ $fail -eq 0 ] && echo "TODO EN VERDE" || echo "HAY FALLAS"
exit $fail
