-- Kipo Créditos F0 — estructura, permisos y RLS (sin datos).
-- Se ejecuta con `supabase test db` (ver .github/workflows/lending-db.yml).
begin;
create extension if not exists pgtap with schema extensions;
set search_path = public, extensions;

select plan(25);

-- Esquemas
select has_schema('lending', 'existe el esquema lending');
select has_schema('lending_api', 'existe el esquema lending_api');

-- RLS en TODAS las tablas de lending
select is(
  (select count(*)::int from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'lending' and c.relkind = 'r' and not c.relrowsecurity),
  0, 'todas las tablas de lending tienen RLS habilitado');
select cmp_ok(
  (select count(*)::int from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'lending' and c.relkind = 'r'),
  '>=', 7, 'existen las 7 tablas de F0');

-- Sin llaves foráneas hacia tablas de Kipo (solo auth.users u otras de lending)
select is(
  (select count(*)::int from pg_constraint k
     join pg_class c on c.oid = k.conrelid join pg_namespace n on n.oid = c.relnamespace
     join pg_class r on r.oid = k.confrelid join pg_namespace rn on rn.oid = r.relnamespace
    where k.contype = 'f' and n.nspname = 'lending' and rn.nspname not in ('lending', 'auth')),
  0, 'ninguna FK de lending apunta fuera de lending/auth');

-- Permisos de tablas
select is(
  (select count(*)::int from information_schema.role_table_grants
    where table_schema in ('lending', 'lending_api') and grantee in ('anon', 'public', 'PUBLIC')),
  0, 'anon/public no tienen ningún permiso sobre tablas ni vistas del módulo');
select is(
  (select count(*)::int from information_schema.role_table_grants
    where table_schema = 'lending' and grantee = 'authenticated' and privilege_type <> 'SELECT'),
  0, 'authenticated solo tiene SELECT en las tablas de lending (sin insert/update/delete)');
select is(
  (select count(*)::int from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'lending' and c.relkind = 'r'
      and not has_table_privilege('authenticated', c.oid, 'select')),
  0, 'authenticated tiene SELECT en cada tabla de lending');

-- Permisos de esquemas
select is(has_schema_privilege('anon', 'lending', 'usage'), false, 'anon sin usage en lending');
select is(has_schema_privilege('anon', 'lending_api', 'usage'), false, 'anon sin usage en lending_api');
select is(has_schema_privilege('authenticated', 'lending', 'usage'), true, 'authenticated con usage en lending');
select is(has_schema_privilege('authenticated', 'lending_api', 'usage'), true, 'authenticated con usage en lending_api');

-- Permisos de funciones
select is(
  (select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname in ('lending', 'lending_api')
      and (has_function_privilege('anon', p.oid, 'execute') or has_function_privilege('public', p.oid, 'execute'))),
  0, 'anon/public no pueden ejecutar ninguna función del módulo');
select is(
  (select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'lending_api' and not has_function_privilege('authenticated', p.oid, 'execute')),
  0, 'authenticated puede ejecutar todas las RPC de lending_api');
select is(
  (select array_agg(p.proname::text order by p.proname) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'lending' and has_function_privilege('authenticated', p.oid, 'execute')),
  array['has_role', 'my_org_ids'],
  'en lending, authenticated solo ejecuta los dos auxiliares de solo lectura que usan las políticas RLS');

-- Las RPC son security definer con search_path vacío
select is(
  (select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname in ('lending', 'lending_api') and p.prokind = 'f'
      and p.proname not in ('fail', 'forbid_mutation', 'request_ip')
      and not (p.prosecdef and p.proconfig @> array['search_path=""'])),
  0, 'toda función (salvo fail/forbid_mutation/request_ip) es security definer con search_path vacío');
select is(
  (select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname in ('lending', 'lending_api') and p.prokind = 'f' and not p.proconfig @> array['search_path=""']),
  0, 'toda función del módulo fija search_path vacío');

-- Las vistas son security_invoker
select is(
  (select count(*)::int from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'lending_api' and c.relkind = 'v'
      and not coalesce(c.reloptions @> array['security_invoker=true'], false)),
  0, 'toda vista de lending_api es security_invoker');

-- Triggers genéricos adjuntos
select is(
  (select count(*)::int from pg_trigger g join pg_class c on c.oid = g.tgrelid join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'lending' and g.tgname = 'trg_audit' and not g.tgisinternal
      and c.relname in ('organizations', 'members', 'invitations', 'counters', 'idempotency', 'approvals')),
  6, 'el trigger de bitácora está en las 6 tablas de F0');
select is(
  (select count(*)::int from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'lending' and c.relkind = 'r' and c.relname not in ('audit_log', 'org_creators')
      and not exists (select 1 from pg_trigger g where g.tgrelid = c.oid and g.tgname = 'trg_audit' and not g.tgisinternal)),
  0, 'el trigger de bitácora está en toda tabla de lending salvo audit_log y org_creators (lista manual del SQL Editor)');
select is(
  (select count(*)::int from pg_trigger g join pg_class c on c.oid = g.tgrelid
    where c.relname = 'audit_log' and g.tgname like 'trg_immutable%'),
  2, 'audit_log tiene triggers de inmutabilidad (fila y truncate)');

-- Entradas de la tabla de idempotencia no son legibles por API (sin política)
select is(
  (select count(*)::int from pg_policies where schemaname = 'lending' and tablename = 'idempotency'),
  0, 'idempotency no tiene políticas de lectura');
select cmp_ok(
  (select count(*)::int from pg_policies where schemaname = 'lending' and cmd <> 'SELECT'),
  '=', 0, 'ninguna política permite escritura directa');

-- Valores por defecto de la organización
select is(
  (select column_default from information_schema.columns
    where table_schema = 'lending' and table_name = 'organizations' and column_name = 'country'),
  '''SV''::bpchar', 'país por defecto SV');
select is(
  (select column_default from information_schema.columns
    where table_schema = 'lending' and table_name = 'organizations' and column_name = 'timezone'),
  '''America/El_Salvador''::text', 'zona horaria por defecto America/El_Salvador');

select * from finish();
rollback;
