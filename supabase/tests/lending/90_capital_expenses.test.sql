-- Kipo Créditos F2 — socios, aportes y retiros de capital, gastos y caja:
-- RPC, roles, aislamiento, retiros que no pueden exceder caja ni capital del
-- socio (LND001), idempotencia, período cerrado (LND011), reversas con motivo,
-- vistas previas sin efectos, advisory lock de caja, solo anexado, bitácora e
-- invariante contable (activo = pasivo + patrimonio + ingresos − gastos).
--
-- Concurrencia: pgTAP corre en UNA sesión, así que dos escrituras realmente
-- simultáneas no se pueden provocar aquí. Lo que se prueba es el mecanismo que
-- las serializa: cada RPC que toca caja toma pg_advisory_xact_lock por
-- organización (se verifica en pg_locks) y la guarda de saldo mínimo se evalúa
-- DESPUÉS de tomar el lock y escribir el asiento. La prueba de dos sesiones
-- reales se hizo a mano (ver informe de F2).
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
  ('f0000000-0000-0000-0000-00000000000a', 'owner@a.test'),
  ('f0000000-0000-0000-0000-00000000000b', 'admin@a.test'),
  ('f0000000-0000-0000-0000-00000000000c', 'officer@a.test'),
  ('f0000000-0000-0000-0000-00000000000d', 'cashier@a.test'),
  ('f0000000-0000-0000-0000-00000000000e', 'auditor@a.test'),
  ('f0000000-0000-0000-0000-00000000000f', 'owner@b.test');
insert into lending.org_creators (auth_user_id) values
  ('f0000000-0000-0000-0000-00000000000a'),
  ('f0000000-0000-0000-0000-00000000000f');

select plan(188);

select tests.login('f0000000-0000-0000-0000-00000000000a');
create temp table _a as select (lending_api.create_organization('Org A', gen_random_uuid()) ->> 'org_id')::uuid as id;
select tests.login('f0000000-0000-0000-0000-00000000000f');
create temp table _b as select (lending_api.create_organization('Org B', gen_random_uuid()) ->> 'org_id')::uuid as id;
select tests.logout();
create temp table _t as select lending.org_today((select id from _a)) as d;   -- "hoy" según la zona de la organización
grant select on _a, _b, _t to anon, authenticated;
insert into lending.members (org_id, auth_user_id, role, display_name) values
  ((select id from _a), 'f0000000-0000-0000-0000-00000000000b', 'admin', 'Admin A'),
  ((select id from _a), 'f0000000-0000-0000-0000-00000000000c', 'officer', 'Asesor A'),
  ((select id from _a), 'f0000000-0000-0000-0000-00000000000d', 'cashier', 'Cajero A'),
  ((select id from _a), 'f0000000-0000-0000-0000-00000000000e', 'auditor', 'Auditor A');

-- Atajos (se ejecutan con el rol que esté activo; no saltan ningún permiso).
create function tests.sh(p_org uuid, p_json text, p_key uuid default gen_random_uuid()) returns jsonb language sql as $$
  select lending_api.upsert_shareholder(p_org, p_key, p_json::jsonb) $$;
create function tests.cm(p_org uuid, p_sh uuid, p_kind text, p_amount numeric, p_date date,
                         p_reason text default null, p_key uuid default gen_random_uuid()) returns jsonb language sql as $$
  select lending_api.record_capital_movement(p_org, p_key, p_sh, p_kind, p_amount, p_date, 'cash', null, p_reason) $$;
create function tests.ex(p_org uuid, p_acc uuid, p_amount numeric, p_date date,
                         p_key uuid default gen_random_uuid()) returns jsonb language sql as $$
  select lending_api.record_expense(p_org, p_key, p_acc, p_amount, p_date, 'Gasto de prueba', 'Proveedor') $$;
grant execute on all functions in schema tests to anon, authenticated;

create temp table _acc as
  select code, id from lending.accounts where org_id = (select id from _a);
grant select on _acc to anon, authenticated;

-- ---------------------------------------------------------------- permisos de ejecución
select tests.anon();
select throws_ok(format($$select tests.sh(%L, '{"full_name":"X Y"}')$$, (select id from _a)), '42501', null, 'anon no da de alta socios');
select throws_ok(format($$select lending_api.cash_position(%L)$$, (select id from _a)), '42501', null, 'anon no consulta la caja');

select tests.login('f0000000-0000-0000-0000-00000000000c');   -- asesor
select throws_like(format($$select tests.sh(%L, '{"full_name":"Socio Asesor"}')$$, (select id from _a)), 'LND003%', 'el asesor no da de alta socios');
select throws_like(format($$select tests.cm(%L, gen_random_uuid(), 'contribution', 10, current_date)$$, (select id from _a)), 'LND003%', 'el asesor no registra aportes');
select throws_like(format($$select tests.ex(%L, gen_random_uuid(), 10, current_date)$$, (select id from _a)), 'LND003%', 'el asesor no registra gastos');
select throws_like(format($$select lending_api.preview_expense(%L, gen_random_uuid(), 10, current_date)$$, (select id from _a)), 'LND003%', 'el asesor no usa la vista previa de gastos');
select lives_ok(format($$select lending_api.cash_position(%L)$$, (select id from _a)), 'el asesor sí consulta la caja disponible');
select tests.login('f0000000-0000-0000-0000-00000000000d');   -- cajero
select throws_like(format($$select tests.cm(%L, gen_random_uuid(), 'withdrawal', 10, current_date, 'motivo')$$, (select id from _a)), 'LND003%', 'el cajero no registra retiros');
select throws_like(format($$select lending_api.reverse_expense(%L, gen_random_uuid(), gen_random_uuid(), 'motivo')$$, (select id from _a)), 'LND003%', 'el cajero no revierte gastos');
select lives_ok(format($$select lending_api.cash_position(%L)$$, (select id from _a)), 'el cajero sí consulta la caja');
select tests.login('f0000000-0000-0000-0000-00000000000e');   -- auditor
select throws_like(format($$select tests.sh(%L, '{"full_name":"Socio Auditor"}')$$, (select id from _a)), 'LND003%', 'el auditor no da de alta socios (solo lectura)');
select throws_like(format($$select tests.cm(%L, gen_random_uuid(), 'contribution', 10, current_date)$$, (select id from _a)), 'LND003%', 'el auditor no registra aportes');
select throws_like(format($$select lending_api.upsert_expense_account(%L, gen_random_uuid(), '{"name":"Cuenta auditor"}')$$, (select id from _a)), 'LND003%', 'el auditor no crea cuentas de gasto');
select lives_ok(format($$select lending_api.cash_position(%L)$$, (select id from _a)), 'el auditor consulta la caja');
select tests.login('f0000000-0000-0000-0000-00000000000f');   -- dueño de B
select throws_like(format($$select tests.sh(%L, '{"full_name":"Socio Ajeno"}')$$, (select id from _a)), 'LND003%', 'el dueño de B no escribe en A');
select throws_like(format($$select lending_api.cash_position(%L)$$, (select id from _a)), 'LND003%', 'el dueño de B no consulta la caja de A');
select tests.login('f0000000-0000-0000-0000-00000000000a', 'aal1');   -- owner sin MFA
select throws_like(format($$select tests.sh(%L, '{"full_name":"Sin MFA"}')$$, (select id from _a)), 'LND004%', 'sin aal2 no se da de alta un socio (LND004)');
select throws_like(format($$select tests.ex(%L, gen_random_uuid(), 10, current_date)$$, (select id from _a)), 'LND004%', 'sin aal2 no se registran gastos (LND004)');

-- ---------------------------------------------------------------- socios
select tests.login('f0000000-0000-0000-0000-00000000000a');
create temp table _s1 as
  select tests.sh((select id from _a), '{"full_name":"Ana Socia","doc_type":"DUI","doc_number":"01234567-8","phone":"7000-1111","email":"ana@x.test"}', 'a1111111-1111-1111-1111-111111111111') as r;
create temp table _s2 as select tests.sh((select id from _a), '{"full_name":"Beto Socio"}') as r;
grant select on _s1, _s2 to anon, authenticated;
select is((select r ->> 'code' from _s1), 'SO-000001', 'primer socio: SO-000001');
select is((select r ->> 'code' from _s2), 'SO-000002', 'segundo socio: SO-000002 (correlativo)');
select is((select (r ->> 'replayed')::boolean from _s1), false, 'alta nueva: replayed = false');
select is((tests.sh((select id from _a), '{"full_name":"Otro Nombre"}', 'a1111111-1111-1111-1111-111111111111') ->> 'replayed')::boolean, true, 'misma llave: se devuelve lo guardado');
select is((select count(*)::int from lending.shareholders where org_id = (select id from _a)), 2, 'idempotencia: misma llave = un solo socio');
select throws_like(format($$select tests.sh(%L, '{"full_name":"Duplicada","doc_type":"DUI","doc_number":"012345678"}')$$, (select id from _a)),
  'LND006%SO-000001%', 'el mismo documento (otro formato) en la organización se rechaza');
select throws_like(format($$select tests.sh(%L, '{"full_name":"DUI Malo","doc_type":"DUI","doc_number":"1234"}')$$, (select id from _a)), 'LND006%', 'DUI inválido se rechaza');
select throws_like(format($$select tests.sh(%L, '{"full_name":"A"}')$$, (select id from _a)), 'LND006%', 'nombre demasiado corto se rechaza');
select throws_like(format($$select tests.sh(%L, '{"full_name":"Campo Raro","inventado":1}')$$, (select id from _a)), 'LND006%', 'campo desconocido se rechaza');
select throws_like(format($$select tests.sh(%L, '{"full_name":"Futuro Socio","joined_on":"2999-01-01"}')$$, (select id from _a)), 'LND006%', 'fecha de ingreso futura se rechaza');
select is(
  (select doc_masked from lending_api.v_shareholders where id = (select (r ->> 'shareholder_id')::uuid from _s1)),
  '*****5678', 'el documento del socio se muestra enmascarado');
select is(
  (select count(*)::int from information_schema.columns where table_schema = 'lending_api' and table_name = 'v_shareholders' and column_name like 'doc_number%'),
  0, 'la vista de socios no expone el número ni el hash del documento');
select is((select count(*)::int from lending.audit_log where entity = 'shareholders' and (after ? 'doc_number_hash' or before ? 'doc_number_hash')), 0, 'la bitácora no guarda el hash del documento');
select is((tests.sh((select id from _a), format('{"id":"%s","full_name":"Ana Socia López"}', (select r ->> 'shareholder_id' from _s1))) ->> 'created')::boolean, false, 'editar con id actualiza (no crea)');
select is((select full_name from lending_api.v_shareholders where code = 'SO-000001'), 'Ana Socia López', 'el nombre quedó actualizado');
select tests.login('f0000000-0000-0000-0000-00000000000f');
create temp table _sb as select tests.sh((select id from _b), '{"full_name":"Socia de B","doc_type":"DUI","doc_number":"01234567-8"}') as r;
select tests.logout();
select is((select r ->> 'code' from _sb), 'SO-000001', 'mismo documento en otra organización: permitido, con su propio correlativo');
select tests.login('f0000000-0000-0000-0000-00000000000a');

-- ---------------------------------------------------------------- aportes: validaciones
select throws_like(format($$select tests.cm(%L, %L, 'contribution', 0, %L)$$, (select id from _a), (select (r ->> 'shareholder_id')::uuid from _s1), (select d from _t)), 'LND006%', 'monto cero se rechaza');
select throws_like(format($$select tests.cm(%L, %L, 'contribution', -5, %L)$$, (select id from _a), (select (r ->> 'shareholder_id')::uuid from _s1), (select d from _t)), 'LND006%', 'monto negativo se rechaza');
select throws_like(format($$select tests.cm(%L, %L, 'contribution', 10.005, %L)$$, (select id from _a), (select (r ->> 'shareholder_id')::uuid from _s1), (select d from _t)), 'LND006%', 'monto con 3 decimales se rechaza');
select throws_like(format($$select tests.cm(%L, %L, 'dividend_reinvested', 10, %L)$$, (select id from _a), (select (r ->> 'shareholder_id')::uuid from _s1), (select d from _t)), 'LND006%', 'la reinversión no se registra a mano');
select throws_like(format($$select tests.cm(%L, %L, 'contribution', 10, %L)$$, (select id from _a), (select (r ->> 'shareholder_id')::uuid from _sb), (select d from _t)), 'LND006%', 'un socio de otra organización no existe aquí');
select throws_like(format($$select tests.cm(%L, %L, 'contribution', 10, %L)$$, (select id from _a), (select (r ->> 'shareholder_id')::uuid from _s1), (select d from _t) + 400), 'LND006%', 'fecha valor a más de un año se rechaza');
select throws_like(format($$select tests.cm(%L, %L, 'contribution', 10, null)$$, (select id from _a), (select (r ->> 'shareholder_id')::uuid from _s1)), 'LND006%', 'fecha valor obligatoria');
select throws_like(format($$select lending_api.record_capital_movement(%L, gen_random_uuid(), %L, 'contribution', 10, %L, 'bitcoin')$$, (select id from _a), (select (r ->> 'shareholder_id')::uuid from _s1), (select d from _t)), 'LND006%', 'método inválido se rechaza');

-- ---------------------------------------------------------------- escenario principal
-- (caja, capital S1, capital S2): C1 +1000 S1 -> (1000, 1000, 0)
select is(
  (lending_api.preview_capital_movement((select id from _a), (select (r ->> 'shareholder_id')::uuid from _s1), 'contribution', 1000, (select d from _t)) ->> 'ok')::boolean,
  true, 'vista previa del aporte: ok');
select is(
  (lending_api.preview_capital_movement((select id from _a), (select (r ->> 'shareholder_id')::uuid from _s1), 'contribution', 1000, (select d from _t)) ->> 'cash_after'),
  '1000.00', 'vista previa: la caja pasaría de 0 a 1000.00');
select is((select count(*)::int from lending.capital_movements), 0, 'la vista previa no escribió nada');
create temp table _c1 as select tests.cm((select id from _a), (select (r ->> 'shareholder_id')::uuid from _s1), 'contribution', 1000, (select d from _t), null, 'c1111111-1111-1111-1111-111111111111') as r from _s1;
grant select on _c1 to anon, authenticated;
select is((select r ->> 'cash_balance' from _c1), '1000.00', 'aporte de 1000: la caja queda en 1000.00');
select is((select r ->> 'capital_balance' from _c1), '1000.00', 'y el capital del socio en 1000.00');
select is((select r ->> 'entry_number' from _c1), '1', 'con el asiento número 1');
select is(
  (select string_agg(a.code || ':' || l.debit || '/' || l.credit || ':' || coalesce(sh.code, '-'), ' | ' order by l.line_no)
     from lending.journal_lines l join lending.accounts a on a.id = l.account_id left join lending.shareholders sh on sh.id = l.shareholder_id
    where l.entry_id = (select (r ->> 'entry_id')::uuid from _c1)),
  '1100:1000.00/0.00:- | 3100:0.00/1000.00:SO-000001', 'asiento del aporte: debe 1100 caja, haber 3100 capital etiquetado con el socio');
select is((tests.cm((select id from _a), (select (r ->> 'shareholder_id')::uuid from _s1), 'contribution', 1000, (select d from _t), null, 'c1111111-1111-1111-1111-111111111111') ->> 'replayed')::boolean,
  true, 'idempotencia: la misma llave devuelve el aporte guardado');
select is((select count(*)::int from lending.capital_movements), 1, 'idempotencia: sigue habiendo un solo movimiento');
select is((select count(*)::int from lending.journal_entries), 1, 'idempotencia: y un solo asiento');
select throws_like(format($$select lending_api.record_expense(%L, 'c1111111-1111-1111-1111-111111111111', %L, 5, %L, 'Gasto con llave ajena')$$,
  (select id from _a), (select id from _acc where code = '5100'), (select d from _t)), 'LND005%', 'la misma llave en otra operación se rechaza (LND005)');
select ok(
  exists (select 1 from pg_locks where locktype = 'advisory' and pid = pg_backend_pid() and objsubid = 1 and granted
    and ((classid::bigint << 32) | objid::bigint) = hashtextextended('lending.cash:' || (select id from _a)::text, 0)),
  'record_capital_movement tomó el advisory lock de caja de la organización');

-- C2 +500 S2 -> (1500, 1000, 500)
create temp table _c2 as select tests.cm((select id from _a), (select (r ->> 'shareholder_id')::uuid from _s2), 'contribution', 500, (select d from _t)) as r from _s2;
grant select on _c2 to anon, authenticated;
select is((select r ->> 'cash_balance' from _c2), '1500.00', 'segundo aporte: caja 1500.00');

-- E1 gasto 100 en 5100 -> (1400, 1000, 500)
select is((select ex.r ->> 'cash_balance' from (select tests.ex((select id from _a), (select id from _acc where code = '5100'), 100, (select d from _t)) as r) ex), '1400.00', 'gasto de 100: caja 1400.00');
create temp table _e1 as select id as expense_id, journal_entry_id as entry_id from lending.expenses where org_id = (select id from _a) limit 1;
grant select on _e1 to anon, authenticated;
select is(
  (select string_agg(a.code || ':' || l.debit || '/' || l.credit, ' | ' order by l.line_no)
     from lending.journal_lines l join lending.accounts a on a.id = l.account_id where l.entry_id = (select entry_id from _e1)),
  '5100:100.00/0.00 | 1100:0.00/100.00', 'asiento del gasto: debe 5100, haber 1100');

-- W1 retiro 200 S1 -> (1200, 800, 500)
select throws_like(format($$select tests.cm(%L, %L, 'withdrawal', 200, %L)$$, (select id from _a), (select (r ->> 'shareholder_id')::uuid from _s1), (select d from _t)),
  'LND006%motivo%', 'un retiro exige motivo');
select throws_like(format($$select tests.cm(%L, %L, 'withdrawal', 200, %L, 'ab')$$, (select id from _a), (select (r ->> 'shareholder_id')::uuid from _s1), (select d from _t)),
  'LND006%motivo%', 'un motivo de menos de 3 caracteres se rechaza');
create temp table _w1 as select tests.cm((select id from _a), (select (r ->> 'shareholder_id')::uuid from _s1), 'withdrawal', 200, (select d from _t), 'Retiro personal del socio') as r from _s1;
grant select on _w1 to anon, authenticated;
select is((select r ->> 'cash_balance' from _w1), '1200.00', 'retiro de 200: caja 1200.00');
select is((select r ->> 'capital_balance' from _w1), '800.00', 'capital del socio 800.00');
select is(
  (select string_agg(a.code || ':' || l.debit || '/' || l.credit, ' | ' order by l.line_no)
     from lending.journal_lines l join lending.accounts a on a.id = l.account_id where l.entry_id = (select (r ->> 'entry_id')::uuid from _w1)),
  '3100:200.00/0.00 | 1100:0.00/200.00', 'asiento del retiro: debe 3100 capital, haber 1100 caja');
select is(
  (select count(*)::int from lending.audit_log where action = 'record_capital_withdrawal' and (after ->> 'self_approved')::boolean and after ->> 'reason' = 'Retiro personal del socio'),
  1, 'el retiro quedó en la bitácora con motivo y self_approved = true');

-- Retiro mayor que el capital del socio (hay caja de sobra)
select is((lending_api.preview_capital_movement((select id from _a), (select (r ->> 'shareholder_id')::uuid from _s2), 'withdrawal', 600, (select d from _t)) ->> 'ok')::boolean,
  false, 'vista previa: retirar 600 con 500 de capital no es viable');
select is((lending_api.preview_capital_movement((select id from _a), (select (r ->> 'shareholder_id')::uuid from _s2), 'withdrawal', 600, (select d from _t)) ->> 'problem_code'),
  'LND001', 'con código LND001');
select throws_like(format($$select tests.cm(%L, %L, 'withdrawal', 600, %L, 'Retiro mayor al capital')$$, (select id from _a), (select (r ->> 'shareholder_id')::uuid from _s2), (select d from _t)),
  'LND001%capital%', 'retiro mayor que el capital del socio se rechaza (LND001)');
-- Revertir un aporte cuyo capital ya se retiró en parte
select throws_like(format($$select lending_api.reverse_capital_movement(%L, gen_random_uuid(), %L, 'Error de captura')$$, (select id from _a), (select (r ->> 'movement_id')::uuid from _c1)),
  'LND001%capital%', 'no se revierte un aporte si el capital del socio quedaría negativo (LND001)');

-- Gasto mayor que la caja (1200)
select throws_like(format($$select tests.ex(%L, %L, 1300, %L)$$, (select id from _a), (select id from _acc where code = '5100'), (select d from _t)),
  'LND001%caja%', 'un gasto mayor que la caja se rechaza (LND001)');
select is((select (lending_api.preview_expense((select id from _a), (select id from _acc where code = '5100'), 1300, (select d from _t)) ->> 'ok')::boolean), false, 'vista previa del gasto: no viable');
select is((select lending_api.preview_expense((select id from _a), (select id from _acc where code = '5100'), 1000, (select d from _t)) ->> 'cash_after'), '200.00', 'vista previa del gasto viable: caja pasaría a 200.00');

-- E2 gasto 1150 -> (50, 800, 500)
create temp table _e2 as select tests.ex((select id from _a), (select id from _acc where code = '5100'), 1150, (select d from _t)) as r;
grant select on _e2 to anon, authenticated;
select is((select r ->> 'cash_balance' from _e2), '50.00', 'gasto de 1150: caja 50.00');

-- Retiro mayor que la caja (el socio sí tiene capital)
select is((lending_api.preview_capital_movement((select id from _a), (select (r ->> 'shareholder_id')::uuid from _s1), 'withdrawal', 100, (select d from _t)) ->> 'problem_code'),
  'LND001', 'vista previa: retirar 100 con 50 en caja no es viable');
select throws_like(format($$select tests.cm(%L, %L, 'withdrawal', 100, %L, 'Retiro mayor a la caja')$$, (select id from _a), (select (r ->> 'shareholder_id')::uuid from _s1), (select d from _t)),
  'LND001%caja%', 'retiro mayor que la caja se rechaza (LND001)');
select throws_like(format($$select lending_api.reverse_capital_movement(%L, gen_random_uuid(), %L, 'Aporte capturado dos veces')$$, (select id from _a), (select (r ->> 'movement_id')::uuid from _c2)),
  'LND001%caja%', 'no se revierte un aporte si la caja quedaría negativa (LND001)');
select is((select count(*)::int from lending.capital_movements), 3, 'los rechazados no dejaron movimientos (C1, C2 y W1)');
select is((select next::int from lending.counters where org_id = (select id from _a) and kind = 'entry'), 6, 'ni consumieron números de asiento (5 asientos escritos)');

-- Reversas con motivo
select throws_like(format($$select lending_api.reverse_expense(%L, gen_random_uuid(), %L, '')$$, (select id from _a), (select (r ->> 'expense_id')::uuid from _e2)),
  'LND006%motivo%', 'la reversa de un gasto exige motivo');
create temp table _r2 as select lending_api.reverse_expense((select id from _a), gen_random_uuid(), (select (r ->> 'expense_id')::uuid from _e2), 'Factura duplicada') as r;
grant select on _r2 to anon, authenticated;
select is((select r ->> 'cash_balance' from _r2), '1200.00', 'reversa del gasto de 1150: la caja vuelve a 1200.00');
select is((select is_reversed from lending_api.v_expenses where id = (select (r ->> 'expense_id')::uuid from _e2)), true, 'el gasto original aparece como revertido');
select is((select is_reversal from lending_api.v_expenses where id = (select (r ->> 'expense_id')::uuid from _r2)), true, 'y la reversa como reversa');
select is((select reverses_id from lending.expenses where id = (select (r ->> 'expense_id')::uuid from _r2)), (select (r ->> 'expense_id')::uuid from _e2), 'la reversa apunta al gasto original');
select is(
  (select reverses_entry_id from lending.journal_entries where id = (select (r ->> 'entry_id')::uuid from _r2)),
  (select journal_entry_id from lending.expenses where id = (select (r ->> 'expense_id')::uuid from _e2)),
  'su asiento apunta al asiento original (espejo)');
select throws_like(format($$select lending_api.reverse_expense(%L, gen_random_uuid(), %L, 'Otra vez')$$, (select id from _a), (select (r ->> 'expense_id')::uuid from _e2)),
  'LND006%', 'un gasto no se revierte dos veces');
select throws_like(format($$select lending_api.reverse_expense(%L, gen_random_uuid(), %L, 'Revertir la reversa')$$, (select id from _a), (select (r ->> 'expense_id')::uuid from _r2)),
  'LND006%', 'una reversa no se revierte');
select is((select count(*)::int from lending.audit_log where action = 'reverse_expense' and after ->> 'reason' = 'Factura duplicada' and (after ->> 'self_approved')::boolean), 1, 'la reversa queda en la bitácora con motivo y self_approved');

-- Reversa del aporte de S2 (500): caja 1200 -> 700, capital S2 -> 0
create temp table _r1 as select lending_api.reverse_capital_movement((select id from _a), gen_random_uuid(), (select (r ->> 'movement_id')::uuid from _c2), 'Aporte capturado dos veces') as r;
grant select on _r1 to anon, authenticated;
select is((select r ->> 'cash_balance' from _r1), '700.00', 'reversa del aporte: caja 700.00');
select is((select r ->> 'capital_balance' from _r1), '0.00', 'capital del socio 0.00');
select is((select is_reversed from lending_api.v_capital_movements where id = (select (r ->> 'movement_id')::uuid from _c2)), true, 'el aporte original aparece revertido');
select throws_like(format($$select lending_api.reverse_capital_movement(%L, gen_random_uuid(), %L, 'Otra vez')$$, (select id from _a), (select (r ->> 'movement_id')::uuid from _c2)),
  'LND006%', 'un aporte no se revierte dos veces');
select throws_like(format($$select lending_api.reverse_capital_movement(%L, gen_random_uuid(), %L, 'Revertir la reversa')$$, (select id from _a), (select (r ->> 'movement_id')::uuid from _r1)),
  'LND006%', 'una reversa de capital no se revierte');
select throws_like(format($$select lending_api.reverse_capital_movement(%L, gen_random_uuid(), %L, 'Movimiento ajeno')$$, (select id from _b), (select (r ->> 'movement_id')::uuid from _c1)),
  'LND003%', 'el owner de A no revierte en B');
-- Reversa del gasto de 100: caja 700 -> 800
select is((lending_api.reverse_expense((select id from _a), gen_random_uuid(), (select expense_id from _e1), 'Gasto mal clasificado') ->> 'cash_balance'), '800.00', 'reversa del gasto de 100: caja 800.00');

-- ---------------------------------------------------------------- estado final del escenario: caja 800, S1 800, S2 0
select is((lending_api.cash_position((select id from _a)) ->> 'balance'), '800.00', 'cash_position = 800.00');
select is((select count(*)::int from lending.journal_entries where org_id = (select id from _a)), 8, 'ocho asientos: 3 aportes/retiros, 2 gastos y 3 reversas');
select is(
  (select count(*)::int from (
    select e.id from lending.journal_entries e join lending.journal_lines l on l.entry_id = e.id
     where e.org_id = (select id from _a) group by e.id having sum(l.debit) <> sum(l.credit) or count(*) < 2) q),
  0, 'TODOS los asientos balancean (debe = haber, mínimo dos líneas)');
select is(
  (select sum(debit) - sum(credit) from lending.journal_lines where org_id = (select id from _a)), 0.00, 'suma total del libro: debe − haber = 0');
select is(
  (select sum(case when type = 'asset' then balance end) from lending_api.v_accounts),
  (select coalesce(sum(case when type in ('liability', 'equity', 'income') then balance end), 0)
        - coalesce(sum(case when type = 'expense' then balance end), 0) from lending_api.v_accounts),
  'invariante: activo = pasivo + patrimonio + ingresos − gastos');
select is((select balance from lending_api.v_accounts where code = '1100'), 800.00, 'cuenta 1100 = 800.00');
select is((select balance from lending_api.v_accounts where code = '3100'), 800.00, 'cuenta 3100 = 800.00 (1000 − 200)');
select is((select balance from lending_api.v_accounts where code = '5100'), 0.00, 'gastos netos = 0 (todos revertidos)');
select is(
  (select (lending_api.cash_position((select id from _a)) ->> 'balance')::numeric),
  (select balance from lending_api.v_accounts where code = '1100'), 'la caja que muestra cash_position = saldo de la cuenta 1100');
select is(
  (select (lending_api.cash_position((select id from _a), (select d from _t) + 300) ->> 'balance')::numeric),
  (select sum(debit - credit) from lending.journal_lines l join lending.accounts a on a.id = l.account_id where a.code = '1100' and l.org_id = (select id from _a)),
  'cash_position se deriva solo de 1100 (suma de debe − haber)');
select is(
  (select ((c ->> 'opening')::numeric + (c ->> 'inflows')::numeric - (c ->> 'outflows')::numeric) from (select lending_api.cash_position((select id from _a), (select d from _t), (select d from _t) - 30) as c) z),
  800.00, 'apertura + entradas − salidas = saldo del período');
select is(
  (select jsonb_array_length(c -> 'by_source') from (select lending_api.cash_position((select id from _a)) as c) z),
  2, 'cash_position desglosa por origen (capital y gasto)');
select is((select capital_balance from lending_api.v_shareholders where code = 'SO-000001'), 800.00, 'v_shareholders: capital de S1 = 800.00');
select is((select capital_balance from lending_api.v_shareholders where code = 'SO-000002'), 0.00, 'v_shareholders: capital de S2 = 0.00');
select is((select share_pct from lending_api.v_shareholders where code = 'SO-000001'), 100.0000, 'participación de S1 = 100 % (S2 quedó en cero)');
select is((select contributed_total from lending_api.v_shareholders where code = 'SO-000001'), 1000.00, 'aportes de S1 = 1000.00');
select is((select withdrawn_total from lending_api.v_shareholders where code = 'SO-000001'), 200.00, 'retiros de S1 = 200.00');
select is((select contributed_total from lending_api.v_shareholders where code = 'SO-000002'), 0.00, 'aportes netos de S2 = 0.00 (se revirtió)');
select is(
  (select sum(signed_amount) from lending_api.v_capital_movements where shareholder_code = 'SO-000001'),
  (select capital_balance from lending_api.v_shareholders where code = 'SO-000001'),
  'la suma de movimientos del socio = su saldo de capital del libro');
select is(
  (select sum(signed_amount) from lending_api.v_capital_movements where shareholder_code = 'SO-000002'),
  (select capital_balance from lending_api.v_shareholders where code = 'SO-000002'),
  'ídem para S2 (aporte y reversa se cancelan)');

-- ---------------------------------------------------------------- reparto de participación entre dos socios
select lives_ok(format($$select tests.cm(%L, %L, 'contribution', 200, %L)$$, (select id from _a), (select (r ->> 'shareholder_id')::uuid from _s2), (select d from _t)), 'S2 vuelve a aportar 200');
select is((select share_pct from lending_api.v_shareholders where code = 'SO-000001'), 80.0000, 'participación S1 = 800 / 1000 = 80 %');
select is((select share_pct from lending_api.v_shareholders where code = 'SO-000002'), 20.0000, 'participación S2 = 20 %');
select is((lending_api.preview_capital_movement((select id from _a), (select (r ->> 'shareholder_id')::uuid from _s2), 'contribution', 600, (select d from _t)) ->> 'share_pct_after'), '50.00', 'vista previa: si S2 aporta 600 más, pasaría a 50.00 %');
select is((select capital_balance from lending_api.v_shareholders where code = 'SO-000002'), 200.00, 'capital de S2 = 200.00');
-- caja = 1000 en este punto

-- ---------------------------------------------------------------- período cerrado
select tests.logout();
update lending.organizations set closed_through = (select d from _t) - 5 where id = (select id from _a);
select tests.login('f0000000-0000-0000-0000-00000000000a');
select throws_like(format($$select tests.cm(%L, %L, 'contribution', 10, %L)$$, (select id from _a), (select (r ->> 'shareholder_id')::uuid from _s1), (select d from _t) - 5),
  'LND011%', 'un aporte con fecha igual al cierre se rechaza (LND011)');
select throws_like(format($$select tests.cm(%L, %L, 'contribution', 10, %L)$$, (select id from _a), (select (r ->> 'shareholder_id')::uuid from _s1), (select d from _t) - 30),
  'LND011%', 'un aporte en período cerrado se rechaza (LND011)');
select throws_like(format($$select tests.ex(%L, %L, 10, %L)$$, (select id from _a), (select id from _acc where code = '5100'), (select d from _t) - 6),
  'LND011%', 'un gasto en período cerrado se rechaza (LND011)');
select throws_like(format($$select lending_api.preview_expense(%L, %L, 10, %L)$$, (select id from _a), (select id from _acc where code = '5100'), (select d from _t) - 6),
  'LND011%', 'la vista previa también avisa del período cerrado');
select throws_like(format($$select tests.ex(%L, %L, 10, %L)$$, (select id from _a), (select id from _acc where code = '5100'), (select d from _t) - 4),
  'LND001%caja%', 'la caja nunca queda negativa en ninguna fecha: un gasto fechado antes de que hubiera caja se rechaza');
select lives_ok(format($$select tests.cm(%L, %L, 'contribution', 50, %L)$$, (select id from _a), (select (r ->> 'shareholder_id')::uuid from _s1), (select d from _t) - 4),
  'el día siguiente al cierre sí se acepta (aporte de 50 fechado d−4; caja 1050)');
select lives_ok(format($$select tests.ex(%L, %L, 10, %L)$$, (select id from _a), (select id from _acc where code = '5100'), (select d from _t) - 4),
  'y con caja en esa fecha, el gasto de 10 fechado d−4 también (caja 1040)');
select tests.logout();
update lending.organizations set closed_through = null where id = (select id from _a);

-- Fecha de la reversa: la del original si sigue abierta; si no, hoy
select tests.login('f0000000-0000-0000-0000-00000000000a');
create temp table _c3 as select tests.cm((select id from _a), (select (r ->> 'shareholder_id')::uuid from _s2), 'contribution', 100, (select d from _t) - 2) as r from _s2;
create temp table _rv3 as select lending_api.reverse_capital_movement((select id from _a), gen_random_uuid(), (select (r ->> 'movement_id')::uuid from _c3), 'Aporte mal fechado') as r from _c3;
grant select on _c3, _rv3 to anon, authenticated;
select is(
  (select value_date from lending.capital_movements where id = (select (r ->> 'movement_id')::uuid from _rv3)),
  (select d from _t) - 2, 'la reversa de un aporte con período abierto se fecha igual que el original');
select is((select entry_date from lending.journal_entries where id = (select (r ->> 'entry_id')::uuid from _rv3)), (select d from _t) - 2, 'y su asiento también');
create temp table _c4 as select tests.cm((select id from _a), (select (r ->> 'shareholder_id')::uuid from _s2), 'contribution', 100, (select d from _t) - 4) as r from _s2;
grant select on _c4 to anon, authenticated;
select tests.logout();
update lending.organizations set closed_through = (select d from _t) - 3 where id = (select id from _a);
select tests.login('f0000000-0000-0000-0000-00000000000a');
create temp table _rv4 as select lending_api.reverse_capital_movement((select id from _a), gen_random_uuid(), (select (r ->> 'movement_id')::uuid from _c4), 'Aporte mal registrado') as r from _c4;
grant select on _rv4 to anon, authenticated;
select is(
  (select value_date from lending.capital_movements where id = (select (r ->> 'movement_id')::uuid from _rv4)),
  (select d from _t), 'si la fecha del original ya está cerrada, la reversa se fecha hoy');
select tests.logout();
update lending.organizations set closed_through = null where id = (select id from _a);
select tests.login('f0000000-0000-0000-0000-00000000000a');

-- ---------------------------------------------------------------- doble control (apagado hoy)
create temp table _c5 as select tests.cm((select id from _a), (select (r ->> 'shareholder_id')::uuid from _s2), 'contribution', 20, (select d from _t)) as r from _s2;
grant select on _c5 to anon, authenticated;
select tests.logout();
update lending.organizations set settings = settings || '{"dual_control": true}' where id = (select id from _a);
select tests.login('f0000000-0000-0000-0000-00000000000a');
select throws_like(format($$select tests.cm(%L, %L, 'withdrawal', 10, %L, 'Retiro con doble control')$$, (select id from _a), (select (r ->> 'shareholder_id')::uuid from _s1), (select d from _t)),
  'LND006%doble control%', 'con doble control activo el retiro no se ejecuta a escondidas');
select throws_like(format($$select lending_api.reverse_capital_movement(%L, gen_random_uuid(), %L, 'Reversa con doble control')$$, (select id from _a), (select (r ->> 'movement_id')::uuid from _c5)),
  'LND006%doble control%', 'ni la reversa');
select tests.logout();
update lending.organizations set settings = settings || '{"dual_control": false}' where id = (select id from _a);
select tests.login('f0000000-0000-0000-0000-00000000000a');
select lives_ok(format($$select lending_api.reverse_capital_movement(%L, gen_random_uuid(), %L, 'Aporte de prueba')$$, (select id from _a), (select (r ->> 'movement_id')::uuid from _c5)),
  'apagado el doble control, la reversa con motivo se ejecuta');

-- ---------------------------------------------------------------- cuentas de gasto personalizadas
create temp table _k1 as select lending_api.upsert_expense_account((select id from _a), gen_random_uuid(), '{"name":"Papelería"}') as r;
create temp table _k2 as select lending_api.upsert_expense_account((select id from _a), gen_random_uuid(), '{"name":"Transporte"}') as r;
grant select on _k1, _k2 to anon, authenticated;
select is((select r ->> 'code' from _k1), '5110', 'primera subcuenta de gasto: 5110');
select is((select r ->> 'code' from _k2), '5120', 'segunda: 5120');
select is((select system from lending.accounts where code = '5110' and org_id = (select id from _a)), false, 'las subcuentas no son del sistema');
select throws_like(format($$select lending_api.upsert_expense_account(%L, gen_random_uuid(), '{"name":"papelería"}')$$, (select id from _a)), 'LND006%', 'el nombre no se repite');
select throws_like(format($$select lending_api.upsert_expense_account(%L, gen_random_uuid(), '{"name":"Rara","code":"6100"}')$$, (select id from _a)), 'LND006%', 'el código debe estar entre 5110 y 5199');
select throws_like(format($$select lending_api.upsert_expense_account(%L, gen_random_uuid(), jsonb_build_object('id', %L, 'name', 'Intento'))$$, (select id from _a), (select id from _acc where code = '5100')),
  'LND006%', 'las cuentas del plan base no se modifican desde la API');
select is((select count(*)::int from lending.accounts where org_id = (select id from _a)), 14, 'la organización A tiene 12 + 2 cuentas');
select is((select count(*)::int from lending_api.v_accounts where org_id = (select id from _a)), 14, 'v_accounts: 14 cuentas para el owner de A');
select is((tests.ex((select id from _a), (select (r ->> 'account_id')::uuid from _k1), 30, (select d from _t)) ->> 'account_code'), '5110', 'un gasto se registra contra la subcuenta 5110');
select is((select balance from lending_api.v_accounts where code = '5110'), 30.00, 'y la subcuenta acumula su saldo');
select throws_like(format($$select tests.ex(%L, %L, 10, %L)$$, (select id from _a), (select id from _acc where code = '5200'), (select d from _t)), 'LND006%', 'no se puede gastar contra incobrables (5200)');
select throws_like(format($$select tests.ex(%L, %L, 10, %L)$$, (select id from _a), (select id from _acc where code = '1100'), (select d from _t)), 'LND006%', 'ni contra una cuenta que no es de gasto');
select lives_ok(format($$select lending_api.upsert_expense_account(%L, gen_random_uuid(), jsonb_build_object('id', %L, 'active', false))$$, (select id from _a), (select (r ->> 'account_id')::uuid from _k2)),
  'una subcuenta se puede desactivar');
select throws_like(format($$select tests.ex(%L, %L, 10, %L)$$, (select id from _a), (select (r ->> 'account_id')::uuid from _k2), (select d from _t)), 'LND006%inactiva%', 'y deja de aceptar gastos');
select throws_like(format($$select tests.ex(%L, %L, 10, %L)$$, (select id from _a), (select id from lending.accounts where org_id = (select id from _b) and code = '5100'), (select d from _t)),
  'LND006%', 'una cuenta de otra organización no sirve');
select throws_like(format($$select tests.ex(%L, %L, 0, %L)$$, (select id from _a), (select id from _acc where code = '5100'), (select d from _t)), 'LND006%', 'gasto de monto cero se rechaza');
select throws_like(format($$select lending_api.record_expense(%L, gen_random_uuid(), %L, 10, %L, 'x')$$, (select id from _a), (select id from _acc where code = '5100'), (select d from _t)), 'LND006%', 'descripción de un solo carácter se rechaza');

-- ---------------------------------------------------------------- idempotencia de gastos
select tests.ex((select id from _a), (select id from _acc where code = '5100'), 7, (select d from _t), 'e2222222-2222-2222-2222-222222222222');
select is((tests.ex((select id from _a), (select id from _acc where code = '5100'), 7, (select d from _t), 'e2222222-2222-2222-2222-222222222222') ->> 'replayed')::boolean, true, 'gasto con la misma llave: replayed');
select is((select count(*)::int from lending.expenses where amount = 7.00), 1, 'un solo gasto de 7.00');
select is((select balance from lending_api.v_accounts where code = '1100'), 1003.00, 'caja final: 800 + 200 (S2) + 50 − 10 − 30 − 7 = 1003.00');
-- (aporte de 20, aporte de 100 revertidos y mal fechados quedaron en cero)

-- ---------------------------------------------------------------- solo anexado
select tests.logout();
select throws_like($$update lending.capital_movements set amount = 1$$, 'LND012%', 'UPDATE en capital_movements se rechaza');
select throws_like($$delete from lending.capital_movements$$, 'LND012%', 'DELETE en capital_movements se rechaza');
select throws_like($$update lending.expenses set amount = 1$$, 'LND012%', 'UPDATE en expenses se rechaza');
select throws_like($$delete from lending.expenses$$, 'LND012%', 'DELETE en expenses se rechaza');
select throws_like($$update lending.journal_lines set credit = credit + 1$$, 'LND012%', 'UPDATE en el libro se rechaza');
select throws_like($$delete from lending.journal_entries$$, 'LND012%', 'DELETE en el libro se rechaza');
set constraints all immediate;
set constraints all deferred;
select throws_like($$truncate lending.capital_movements$$, 'LND012%', 'TRUNCATE en capital_movements se rechaza');
select throws_like($$truncate lending.expenses$$, 'LND012%', 'TRUNCATE en expenses se rechaza');

-- ---------------------------------------------------------------- invariante final
select tests.login('f0000000-0000-0000-0000-00000000000a');
select is(
  (select sum(case when type = 'asset' then balance end) from lending_api.v_accounts),
  (select coalesce(sum(case when type in ('liability', 'equity', 'income') then balance end), 0)
        - coalesce(sum(case when type = 'expense' then balance end), 0) from lending_api.v_accounts),
  'invariante final: activo = pasivo + patrimonio + ingresos − gastos');
select is((select (lending_api.cash_position((select id from _a)) ->> 'balance')::numeric), (select balance from lending_api.v_accounts where code = '1100'), 'caja en pantalla = cuenta 1100 (final)');
select cmp_ok((select min(capital_balance) from lending_api.v_shareholders), '>=', 0.00, 'ningún socio con capital negativo');

-- ---------------------------------------------------------------- RLS y aislamiento
select is((select count(*)::int from lending.shareholders), 2, 'owner A ve sus 2 socios (y no el de B)');
select is((select count(*)::int from lending_api.v_shareholders), 2, 'v_shareholders: 2');
select cmp_ok((select count(*)::int from lending.capital_movements), '>=', 5, 'owner ve los movimientos');
select cmp_ok((select count(*)::int from lending_api.v_expenses), '>=', 5, 'owner ve los gastos');
select tests.login('f0000000-0000-0000-0000-00000000000b');
select is((select count(*)::int from lending_api.v_shareholders), 2, 'admin ve los socios');
select cmp_ok((select count(*)::int from lending_api.v_capital_movements), '>=', 5, 'admin ve los movimientos');
select tests.login('f0000000-0000-0000-0000-00000000000e');
select is((select count(*)::int from lending_api.v_shareholders), 2, 'el auditor ve los socios (solo lectura)');
select cmp_ok((select count(*)::int from lending_api.v_expenses), '>=', 5, 'el auditor ve los gastos');
select tests.login('f0000000-0000-0000-0000-00000000000c');
select is((select count(*)::int from lending_api.v_shareholders), 0, 'el asesor no ve el capital de los socios');
select is((select count(*)::int from lending_api.v_capital_movements), 0, 'ni los movimientos');
select is((select count(*)::int from lending_api.v_expenses), 0, 'ni los gastos');
select tests.login('f0000000-0000-0000-0000-00000000000d');
select is((select count(*)::int from lending.capital_movements), 0, 'el cajero no ve movimientos de capital');
select is((select count(*)::int from lending.expenses), 0, 'ni gastos');
select tests.login('f0000000-0000-0000-0000-00000000000f');
select is((select count(*)::int from lending_api.v_shareholders), 1, 'el dueño de B ve solo su socio');
select is((select count(*)::int from lending_api.v_shareholders where org_id = (select id from _a)), 0, 'y ninguno de A');
select is((select count(*)::int from lending.capital_movements), 0, 'B no ve movimientos de A');
select is((select count(*)::int from lending.expenses), 0, 'B no ve gastos de A');
select tests.anon();
select is(tests.count_rows('select * from lending.shareholders'), 0, 'anon no ve socios');
select is(tests.count_rows('select * from lending.capital_movements'), 0, 'anon no ve movimientos');
select is(tests.count_rows('select * from lending.expenses'), 0, 'anon no ve gastos');
select is(tests.count_rows('select * from lending_api.v_shareholders'), 0, 'anon no ve v_shareholders');
select is(tests.count_rows('select * from lending_api.v_capital_movements'), 0, 'anon no ve v_capital_movements');
select is(tests.count_rows('select * from lending_api.v_expenses'), 0, 'anon no ve v_expenses');
select tests.login('f0000000-0000-0000-0000-00000000000a');
select throws_ok(format($$insert into lending.capital_movements (org_id, shareholder_id, kind, amount, value_date, journal_entry_id) values (%L, gen_random_uuid(), 'contribution', 1, current_date, gen_random_uuid())$$, (select id from _a)),
  '42501', null, 'INSERT directo en capital_movements se rechaza');
select throws_ok(format($$insert into lending.expenses (org_id, account_id, amount, value_date, description, journal_entry_id) values (%L, gen_random_uuid(), 1, current_date, 'xx', gen_random_uuid())$$, (select id from _a)),
  '42501', null, 'INSERT directo en expenses se rechaza');
select throws_ok(format($$insert into lending.shareholders (org_id, code, full_name, joined_on) values (%L, 'SO-9', 'Hack', current_date)$$, (select id from _a)),
  '42501', null, 'INSERT directo en shareholders se rechaza');
select throws_ok($$update lending.shareholders set full_name = 'Hack'$$, '42501', null, 'UPDATE directo en shareholders se rechaza');

select * from finish();
rollback;
