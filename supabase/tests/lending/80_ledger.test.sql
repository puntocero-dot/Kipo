-- Kipo Créditos F2 — libro contable: plan de cuentas sembrado (organizaciones
-- nuevas y existentes), asientos balanceados (trigger diferido), solo anexado,
-- reversas espejo, período cerrado, advisory lock de caja, permisos y RLS.
-- Usuarios sintéticos: no hace falta ninguna persona real.
begin;
create extension if not exists pgtap with schema extensions;
set search_path = public, extensions;

create schema tests;
grant usage on schema tests to anon, authenticated;
create function tests.login(p_uid uuid, p_aal text default 'aal2') returns void language plpgsql as $$
begin
  reset role;
  perform set_config('request.jwt.claims',
    json_build_object('sub', p_uid, 'role', 'authenticated', 'aal', p_aal)::text, true);
  set local role authenticated;
end $$;
create function tests.anon() returns void language plpgsql as $$
begin
  reset role;
  perform set_config('request.jwt.claims', json_build_object('role', 'anon')::text, true);
  set local role anon;
end $$;
create function tests.logout() returns void language plpgsql as $$
begin
  reset role;
  perform set_config('request.jwt.claims', '', true);
end $$;
-- Cuenta filas visibles de una consulta; 0 si el rol ni siquiera tiene permiso
-- (en Supabase real `anon` y en el stub local difieren en grants por defecto;
-- lo que importa es que anon no ve ninguna fila).
create function tests.count_rows(p_sql text) returns int language plpgsql as $$
declare n int;
begin
  execute format('select count(*)::int from (%s) q', p_sql) into n;
  return n;
exception when insufficient_privilege then
  return 0;
end $$;
grant execute on all functions in schema tests to anon, authenticated;

insert into auth.users (id, email) values
  ('e0000000-0000-0000-0000-00000000000a', 'owner@a.test'),
  ('e0000000-0000-0000-0000-00000000000b', 'admin@a.test'),
  ('e0000000-0000-0000-0000-00000000000c', 'officer@a.test'),
  ('e0000000-0000-0000-0000-00000000000d', 'cashier@a.test'),
  ('e0000000-0000-0000-0000-00000000000e', 'auditor@a.test'),
  ('e0000000-0000-0000-0000-00000000000f', 'owner@b.test'),
  ('e0000000-0000-0000-0000-000000000010', 'nocreator@x.test');
insert into lending.org_creators (auth_user_id) values
  ('e0000000-0000-0000-0000-00000000000a'),
  ('e0000000-0000-0000-0000-00000000000f');

select plan(77);

select tests.login('e0000000-0000-0000-0000-00000000000a');
create temp table _a as select (lending_api.create_organization('Org A', gen_random_uuid()) ->> 'org_id')::uuid as id;
select tests.login('e0000000-0000-0000-0000-00000000000f');
create temp table _b as select (lending_api.create_organization('Org B', gen_random_uuid()) ->> 'org_id')::uuid as id;
select tests.logout();
grant select on _a, _b to anon, authenticated;
insert into lending.members (org_id, auth_user_id, role, display_name) values
  ((select id from _a), 'e0000000-0000-0000-0000-00000000000b', 'admin', 'Admin A'),
  ((select id from _a), 'e0000000-0000-0000-0000-00000000000c', 'officer', 'Asesor A'),
  ((select id from _a), 'e0000000-0000-0000-0000-00000000000d', 'cashier', 'Cajero A'),
  ((select id from _a), 'e0000000-0000-0000-0000-00000000000e', 'auditor', 'Auditor A');

-- ---------------------------------------------------------------- plan de cuentas sembrado
select is((select count(*)::int from lending.accounts where org_id = (select id from _a)), 12, 'una organización nueva recibe las 12 cuentas del plan');
select is(
  (select string_agg(code, ',' order by code) from lending.accounts where org_id = (select id from _a)),
  '1100,1200,1290,2100,3100,3200,3300,4100,4200,4300,5100,5200', 'con los códigos de la sección 5.1');
select is((select count(*)::int from lending.accounts where org_id = (select id from _a) and system), 12, 'todas son del sistema');
select is(
  (select string_agg(code || ':' || type, ',' order by code) from lending.accounts
    where org_id = (select id from _a) and code in ('1100', '1290', '2100', '3100', '4300', '5100')),
  '1100:asset,1290:asset,2100:liability,3100:equity,4300:income,5100:expense', 'tipos correctos (activo, pasivo, patrimonio, ingreso, gasto)');
select is((select count(*)::int from lending.accounts where org_id = (select id from _b)), 12, 'la organización B tiene su propio plan');
select is((select count(*)::int from lending.accounts), 24, 'cada organización con sus cuentas (sin mezclarse)');

-- Backfill: una organización "existente" sin cuentas (como las creadas en F0/F1)
-- recibe el plan con la misma función que usa la migración, y es idempotente.
alter table lending.accounts disable trigger trg_guard_account;
delete from lending.accounts where org_id = (select id from _b);
alter table lending.accounts enable trigger trg_guard_account;
select is((select count(*)::int from lending.accounts where org_id = (select id from _b)), 0, 'simulación: organización existente sin plan de cuentas');
select lending.seed_chart_of_accounts(o.id) from lending.organizations o;
select is((select count(*)::int from lending.accounts where org_id = (select id from _b)), 12, 'el backfill siembra las 12 cuentas de la organización existente');
select lending.seed_chart_of_accounts(o.id) from lending.organizations o;
select is((select count(*)::int from lending.accounts), 24, 'volver a correr el backfill no duplica nada');

select tests.login('e0000000-0000-0000-0000-000000000010');
select throws_like($$select lending_api.create_organization('Sin permiso', gen_random_uuid())$$, 'LND014%',
  'create_organization conserva la verificación de org_creators');
select tests.logout();

-- ---------------------------------------------------------------- asientos
create temp table _e1 as
  select lending.post_entry((select id from _a), current_date, 'Prueba 1', 'adjustment', null,
    '[{"account":"1100","debit":100.00},{"account":"3100","credit":100.00}]'::jsonb) as r;
select is((select r ->> 'number' from _e1), '1', 'primer asiento: número 1');
create temp table _e2 as
  select lending.post_entry((select id from _a), current_date, 'Prueba 2', 'adjustment', null,
    '[{"account":"5100","debit":30.00},{"account":"1100","credit":30.00}]'::jsonb) as r;
select is((select r ->> 'number' from _e2), '2', 'segundo asiento: número 2 (correlativo sin huecos)');
select is((select next::int from lending.counters where org_id = (select id from _a) and kind = 'entry'), 3, 'el contador de asientos avanzó dos veces');
select is((select count(*)::int from lending.journal_lines where entry_id = (select (r ->> 'id')::uuid from _e1)), 2, 'el asiento guardó sus dos líneas');

select throws_like(
  format($$select lending.post_entry(%L, current_date, 'Desbalanceado', 'adjustment', null,
    '[{"account":"1100","debit":100.00},{"account":"3100","credit":90.00}]'::jsonb)$$, (select id from _a)),
  'LND015%', 'post_entry rechaza un asiento desbalanceado (LND015)');
select throws_like(
  format($$select lending.post_entry(%L, current_date, 'Una línea', 'adjustment', null,
    '[{"account":"1100","debit":100.00}]'::jsonb)$$, (select id from _a)),
  'LND015%', 'post_entry rechaza un asiento de una sola línea (LND015)');
select throws_like(
  format($$select lending.post_entry(%L, current_date, 'Cuenta rara', 'adjustment', null,
    '[{"account":"9999","debit":10.00},{"account":"3100","credit":10.00}]'::jsonb)$$, (select id from _a)),
  'LND006%', 'post_entry rechaza una cuenta que no existe');
select is((select next::int from lending.counters where org_id = (select id from _a) and kind = 'entry'), 3, 'los intentos fallidos no consumen números de asiento');

-- Trigger diferido: aun escribiendo directo en las tablas, al cierre de la
-- transacción un asiento desbalanceado o sin líneas suficientes no pasa.
select throws_like(
  format($f$do $d$ declare v_e uuid := gen_random_uuid(); begin
      insert into lending.journal_entries (id, org_id, number, entry_date, description, source_type) values (v_e, %L, 9001, current_date, 'x', 'adjustment');
      insert into lending.journal_lines (org_id, entry_id, line_no, account_id, debit) values (%L, v_e, 1, %L, 10);
      insert into lending.journal_lines (org_id, entry_id, line_no, account_id, credit) values (%L, v_e, 2, %L, 5);
      set constraints all immediate;
    end $d$$f$,
    (select id from _a), (select id from _a), (select id from lending.accounts where org_id = (select id from _a) and code = '1100'),
    (select id from _a), (select id from lending.accounts where org_id = (select id from _a) and code = '3100')),
  'LND015%', 'el trigger diferido rechaza debe ≠ haber escrito directo en las tablas');
select throws_like(
  format($f$do $d$ declare v_e uuid := gen_random_uuid(); begin
      insert into lending.journal_entries (id, org_id, number, entry_date, description, source_type) values (v_e, %L, 9002, current_date, 'x', 'adjustment');
      insert into lending.journal_lines (org_id, entry_id, line_no, account_id, debit) values (%L, v_e, 1, %L, 10);
      set constraints all immediate;
    end $d$$f$,
    (select id from _a), (select id from _a), (select id from lending.accounts where org_id = (select id from _a) and code = '1100')),
  'LND015%', 'el trigger diferido rechaza un asiento con una sola línea');
select throws_like(
  format($f$do $d$ begin
      insert into lending.journal_entries (org_id, number, entry_date, description, source_type) values (%L, 9003, current_date, 'x', 'adjustment');
      set constraints all immediate;
    end $d$$f$, (select id from _a)),
  'LND015%', 'el trigger diferido rechaza un asiento sin líneas');
set constraints all deferred;
select lives_ok(
  format($f$do $d$ declare v_e uuid := gen_random_uuid(); begin
      insert into lending.journal_entries (id, org_id, number, entry_date, description, source_type) values (v_e, %L, 9004, current_date, 'x', 'adjustment');
      insert into lending.journal_lines (org_id, entry_id, line_no, account_id, debit) values (%L, v_e, 1, %L, 10);
      insert into lending.journal_lines (org_id, entry_id, line_no, account_id, credit) values (%L, v_e, 2, %L, 10);
      set constraints all immediate;
    end $d$$f$,
    (select id from _a), (select id from _a), (select id from lending.accounts where org_id = (select id from _a) and code = '1100'),
    (select id from _a), (select id from lending.accounts where org_id = (select id from _a) and code = '3100')),
  'un asiento balanceado escrito directo sí pasa');
set constraints all deferred;

-- Restricciones de línea
select throws_ok(
  format($$insert into lending.journal_lines (org_id, entry_id, line_no, account_id, debit, credit) values (%L, %L, 50, %L, 5, 5)$$,
    (select id from _a), (select (r ->> 'id')::uuid from _e1), (select id from lending.accounts where org_id = (select id from _a) and code = '1100')),
  '23514', null, 'una línea no puede tener debe y haber a la vez');
select throws_ok(
  format($$insert into lending.journal_lines (org_id, entry_id, line_no, account_id, debit, credit) values (%L, %L, 51, %L, 0, 0)$$,
    (select id from _a), (select (r ->> 'id')::uuid from _e1), (select id from lending.accounts where org_id = (select id from _a) and code = '1100')),
  '23514', null, 'una línea no puede tener debe y haber en cero');
select throws_ok(
  format($$insert into lending.journal_lines (org_id, entry_id, line_no, account_id, debit) values (%L, %L, 52, %L, -5)$$,
    (select id from _a), (select (r ->> 'id')::uuid from _e1), (select id from lending.accounts where org_id = (select id from _a) and code = '1100')),
  '23514', null, 'no hay montos negativos');
select throws_ok(
  format($$insert into lending.journal_lines (org_id, entry_id, line_no, account_id, debit) values (%L, %L, 53, %L, 5)$$,
    (select id from _b), (select (r ->> 'id')::uuid from _e1), (select id from lending.accounts where org_id = (select id from _a) and code = '1100')),
  '23503', null, 'una línea no puede mezclar organizaciones (llave foránea compuesta)');

-- ---------------------------------------------------------------- solo anexado
select throws_like($$update lending.journal_entries set description = 'x'$$, 'LND012%', 'UPDATE en journal_entries se rechaza');
select throws_like($$delete from lending.journal_entries$$, 'LND012%', 'DELETE en journal_entries se rechaza');
select throws_like($$truncate lending.journal_entries cascade$$, 'LND012%', 'TRUNCATE en journal_entries se rechaza');
select throws_like($$update lending.journal_lines set debit = debit + 1$$, 'LND012%', 'UPDATE en journal_lines se rechaza');
select throws_like($$delete from lending.journal_lines$$, 'LND012%', 'DELETE en journal_lines se rechaza');
select throws_like($$truncate lending.journal_lines$$, 'LND012%', 'TRUNCATE en journal_lines se rechaza');
select is(
  (select count(*)::int from pg_trigger g join pg_class c on c.oid = g.tgrelid join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'lending' and g.tgname like 'trg_immutable%' and not g.tgisinternal
      and c.relname in ('journal_entries', 'journal_lines', 'capital_movements', 'expenses')),
  8, 'las 4 tablas de solo anexado de F2 tienen triggers de fila y de truncate');
select is(
  (select count(*)::int from pg_trigger g join pg_class c on c.oid = g.tgrelid join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'lending' and g.tgname = 'trg_audit' and not g.tgisinternal
      and c.relname in ('accounts', 'shareholders', 'journal_entries', 'journal_lines', 'capital_movements', 'expenses')),
  6, 'las 6 tablas nuevas tienen la bitácora genérica');

-- Cuentas: guarda de columnas y de las cuentas del sistema
select throws_like($$update lending.accounts set code = '9999' where code = '5100'$$, 'LND012%', 'el código de una cuenta no cambia');
select throws_like($$update lending.accounts set name = 'Otro nombre' where code = '1100'$$, 'LND012%', 'las cuentas del sistema no se renombran');
select throws_like($$update lending.accounts set active = false where code = '1100'$$, 'LND012%', 'las cuentas del sistema no se desactivan');
select throws_like($$delete from lending.accounts where code = '1100'$$, 'LND012%', 'las cuentas no se borran');

-- ---------------------------------------------------------------- reversa espejo
create temp table _rev as
  select lending.reverse_entry((select id from _a), (select (r ->> 'id')::uuid from _e2), 'Reversa de prueba', 'adjustment', null) as r;
select is((select r ->> 'number' from _rev), '3', 'la reversa es un asiento nuevo con el siguiente número');
select is(
  (select reverses_entry_id from lending.journal_entries where id = (select (r ->> 'id')::uuid from _rev)),
  (select (r ->> 'id')::uuid from _e2), 'la reversa referencia al asiento original');
select is(
  (select count(*)::int from lending.journal_lines o
     join lending.journal_lines m on m.entry_id = (select (r ->> 'id')::uuid from _rev) and m.line_no = o.line_no
    where o.entry_id = (select (r ->> 'id')::uuid from _e2)
      and m.account_id = o.account_id and m.debit = o.credit and m.credit = o.debit),
  2, 'cada línea de la reversa es el espejo exacto (debe y haber intercambiados)');
select throws_like(
  format($$select lending.reverse_entry(%L, %L, 'Otra vez', 'adjustment', null)$$, (select id from _a), (select (r ->> 'id')::uuid from _e2)),
  'LND006%', 'un asiento no se revierte dos veces');
select is(
  (select sum(l.debit - l.credit)::numeric(14,2) from lending.journal_lines l join lending.accounts a on a.id = l.account_id
    where a.code = '5100' and l.org_id = (select id from _a)),
  0.00, 'después de la reversa el gasto queda en cero');

-- ---------------------------------------------------------------- fechas y período cerrado
select lives_ok(format($$select lending.assert_value_date(%L, current_date)$$, (select id from _a)), 'hoy es una fecha valor válida');
select throws_like(format($$select lending.assert_value_date(%L, current_date + 400)$$, (select id from _a)), 'LND006%', 'más de un año en el futuro se rechaza');
select throws_like(format($$select lending.assert_value_date(%L, current_date - 400)$$, (select id from _a)), 'LND006%', 'más de un año en el pasado se rechaza');
select throws_like(format($$select lending.assert_value_date(%L, null)$$, (select id from _a)), 'LND006%', 'la fecha valor es obligatoria');
update lending.organizations set closed_through = current_date - 10 where id = (select id from _a);
select throws_like(format($$select lending.assert_value_date(%L, current_date - 10)$$, (select id from _a)), 'LND011%', 'fecha igual a closed_through se rechaza (LND011)');
select throws_like(format($$select lending.assert_value_date(%L, current_date - 20)$$, (select id from _a)), 'LND011%', 'fecha anterior a closed_through se rechaza (LND011)');
select lives_ok(format($$select lending.assert_value_date(%L, current_date - 9)$$, (select id from _a)), 'el día siguiente al cierre sí se acepta');
select throws_like(
  format($$select lending.post_entry(%L, current_date - 15, 'En período cerrado', 'adjustment', null,
    '[{"account":"1100","debit":1.00},{"account":"3100","credit":1.00}]'::jsonb)$$, (select id from _a)),
  'LND011%', 'post_entry también rechaza el período cerrado (defensa en profundidad)');
update lending.organizations set closed_through = null where id = (select id from _a);

-- ---------------------------------------------------------------- advisory lock de caja
select ok(
  exists (
    select 1 from pg_locks
    where locktype = 'advisory' and pid = pg_backend_pid() and objsubid = 1 and granted
      and ((classid::bigint << 32) | objid::bigint) = hashtextextended('lending.cash:' || (select id from _a)::text, 0)),
  'post_entry tomó el advisory lock de caja de la organización (serializa escrituras concurrentes)');

-- ---------------------------------------------------------------- permisos de ejecución
select tests.login('e0000000-0000-0000-0000-00000000000a');
select throws_ok(
  format($$select lending.post_entry(%L, current_date, 'x', 'adjustment', null, '[]'::jsonb)$$, (select id from _a)),
  '42501', null, 'ni el owner puede ejecutar post_entry desde la API (función interna)');
select throws_ok($$select lending.seed_chart_of_accounts(gen_random_uuid())$$, '42501', null, 'seed_chart_of_accounts no es ejecutable por authenticated');
select throws_ok(
  format($$insert into lending.accounts (org_id, code, name, type) values (%L, '5190', 'Hack', 'expense')$$, (select id from _a)),
  '42501', null, 'INSERT directo en accounts se rechaza');
select throws_ok($$update lending.accounts set name = 'Hack'$$, '42501', null, 'UPDATE directo en accounts se rechaza');
select throws_ok($$delete from lending.journal_entries$$, '42501', null, 'DELETE directo en journal_entries se rechaza (sin permiso)');
select tests.anon();
select throws_ok(
  format($$select lending.post_entry(%L, current_date, 'x', 'adjustment', null, '[]'::jsonb)$$, (select id from _a)),
  '42501', null, 'anon no ejecuta post_entry');

-- ---------------------------------------------------------------- RLS del libro
select tests.login('e0000000-0000-0000-0000-00000000000a');
select is((select count(*)::int from lending.accounts), 12, 'owner ve las cuentas de su organización (y no las de B)');
select is((select count(*)::int from lending.journal_entries), 4, 'owner ve los asientos (3 por la API interna + 1 escrito directo)');
select is((select count(*)::int from lending_api.v_journal), 4, 'v_journal: 4 asientos');
select is((select jsonb_array_length(lines) from lending_api.v_journal where number = 1), 2, 'v_journal trae las líneas del asiento');
select is((select balance from lending_api.v_accounts where code = '1100'), 110.00, 'v_accounts: saldo de caja (100 − 30 + 30 por la reversa + 10 del asiento directo)');
select tests.login('e0000000-0000-0000-0000-00000000000b');
select is((select count(*)::int from lending.journal_lines), 8, 'admin ve las líneas');
select tests.login('e0000000-0000-0000-0000-00000000000e');
select is((select count(*)::int from lending_api.v_accounts), 12, 'el auditor ve el plan de cuentas (solo lectura)');
select throws_like(
  format($$select lending_api.record_expense(%L, gen_random_uuid(), gen_random_uuid(), 1, current_date, 'x')$$, (select id from _a)),
  'LND003%', 'el auditor no escribe gastos');
select tests.login('e0000000-0000-0000-0000-00000000000c');
select is((select count(*)::int from lending_api.v_accounts), 0, 'el asesor no ve el plan de cuentas');
select is((select count(*)::int from lending_api.v_journal), 0, 'el asesor no ve el libro');
select tests.login('e0000000-0000-0000-0000-00000000000d');
select is((select count(*)::int from lending.journal_lines), 0, 'el cajero no ve líneas del libro');
select tests.login('e0000000-0000-0000-0000-00000000000f');
select is((select count(*)::int from lending.journal_entries), 0, 'el dueño de B no ve asientos de A');
select is((select count(*)::int from lending_api.v_accounts), 12, 'el dueño de B solo ve su propio plan (12 cuentas)');
select is((select count(*)::int from lending_api.v_accounts where org_id = (select id from _a)), 0, 'y ninguna cuenta de A');
select tests.anon();
select is(tests.count_rows('select * from lending.accounts'), 0, 'anon no ve cuentas');
select is(tests.count_rows('select * from lending.journal_entries'), 0, 'anon no ve asientos');
select is(tests.count_rows('select * from lending.journal_lines'), 0, 'anon no ve líneas');
select is(tests.count_rows('select * from lending_api.v_journal'), 0, 'anon no ve v_journal');
select is(tests.count_rows('select * from lending_api.v_accounts'), 0, 'anon no ve v_accounts');

select * from finish();
rollback;
