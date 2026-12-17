#!/usr/bin/env bash
# Genera supabase/paquetes/creditos_<primera>_a_<última>.sql: todas las
# migraciones *_lending_* en orden, dentro de una transacción, para pegar de
# una sola vez en el SQL Editor de Supabase.
#
# Antes de la cadena borra las VISTAS de lending_api (no guardan datos; la
# cadena las vuelve a crear con sus permisos). Sin ese paso, volver a correr una
# migración vieja sobre una vista que una posterior amplió falla con
# "cannot drop columns from view".
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
files=$(ls supabase/migrations/*_lending_*.sql | sort)
first=$(basename "$(echo "$files" | head -1)" | cut -c1-4)
last=$(basename "$(echo "$files" | tail -1)" | cut -c1-4)
mkdir -p supabase/paquetes
out="supabase/paquetes/creditos_${first}_a_${last}.sql"
{
  cat <<EOF
-- =============================================================================
-- Kipo Créditos — paquete único de migraciones ${first} a ${last}
-- =============================================================================
-- Pégalo completo en el SQL Editor de Supabase y ejecútalo una vez.
--
-- * Contiene, en orden, todas las migraciones *_lending_* de
--   supabase/migrations. No incluye las de Kipo (esquema public).
-- * Se puede ejecutar aunque ya hayas aplicado una parte, o volver a
--   ejecutarlo: cada migración es idempotente y la cadena completa en orden
--   deja todo en su versión final. No ejecutes migraciones sueltas viejas
--   después de este paquete.
-- * Va dentro de una transacción: si algo falla, no se aplica nada.
-- * Requisito previo (una vez): \`lending_api\` en Project Settings → Data API →
--   Exposed schemas.
-- * Generado con scripts/build-lending-bundle.sh; no lo edites a mano.
-- =============================================================================

begin;

-- Las vistas de lending_api se recrean más abajo (no contienen datos).
do \$\$
declare v record;
begin
  if to_regnamespace('lending_api') is not null then
    for v in select c.relname from pg_class c join pg_namespace n on n.oid = c.relnamespace
             where n.nspname = 'lending_api' and c.relkind = 'v'
    loop
      execute format('drop view if exists lending_api.%I cascade', v.relname);
    end loop;
  end if;
end
\$\$;
EOF
  for f in $files; do
    echo
    echo "-- ============================================================================="
    echo "-- $(basename "$f")"
    echo "-- ============================================================================="
    cat "$f"
    echo
  done
  echo
  echo "commit;"
} > "$out"
echo "$out"
