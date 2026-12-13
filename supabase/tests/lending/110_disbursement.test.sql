-- Kipo Créditos F3 — desembolso: asiento 1200 / 1100 / 4200 (comisión descontada),
-- caja insuficiente (LND001) bajo el candado por organización, vista previa sin efectos,
-- idempotencia, período cerrado, fechas, comisiones no soportadas, loan_position de un
-- préstamo atrasado, doble control (LND016 + approvals), motivo con un solo operador,
-- invariante contable 5.3, roles, aislamiento y bitácora.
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
-- Cuenta filas de una consulta; sin permiso (anon) devuelve 0: en Supabase local
-- anon puede tener grants por defecto y la RLS lo deja sin filas; en PostgreSQL
-- pelado no tiene el permiso. Lo que importa en ambos casos: no ve nada.
create function tests.count_rows(p_sql text) returns int language plpgsql as $$
declare n int;
begin
  execute format('select count(*)::int from (%s) q', p_sql) into n;
  return n;
exception when insufficient_privilege then
  return 0;
end $$;
-- Texto comparable de un calendario guardado y de uno simulado.
create function tests.saved_sched(p_loan uuid) returns text language sql as $$
  select string_agg(i.number || '|' || i.due_date || '|' || (i.principal_due + i.interest_due) || '|' || i.principal_due || '|' || i.interest_due,
                    ';' order by i.number)
  from lending_api.v_installments i where i.loan_id = p_loan and not i.superseded $$;
create function tests.prev_sched(p_prev jsonb) returns text language sql as $$
  select string_agg((e ->> 'number') || '|' || (e ->> 'due_date') || '|' || (e ->> 'payment') || '|' || (e ->> 'principal') || '|' || (e ->> 'interest'),
                    ';' order by (e ->> 'number')::int)
  from jsonb_array_elements(p_prev -> 'installments') e $$;
create function tests.cl(p_org uuid, p_client uuid, p_plan uuid, p_terms text, p_key uuid default gen_random_uuid())
  returns jsonb language sql as $$
  select lending_api.create_loan(p_org, p_key, p_client, p_plan, p_terms::jsonb) $$;
create function tests.up(p_org uuid, p_plan text, p_key uuid default gen_random_uuid())
  returns jsonb language sql as $$
  select lending_api.upsert_loan_plan(p_org, p_key, p_plan::jsonb) $$;
grant execute on all functions in schema tests to anon, authenticated;

insert into auth.users (id, email) values
  ('b0000000-0000-0000-0000-00000000000a', 'owner@a.test'),
  ('b0000000-0000-0000-0000-00000000000b', 'admin@a.test'),
  ('b0000000-0000-0000-0000-00000000000c', 'officer@a.test'),
  ('b0000000-0000-0000-0000-00000000000d', 'cashier@a.test'),
  ('b0000000-0000-0000-0000-00000000000e', 'auditor@a.test'),
  ('b0000000-0000-0000-0000-00000000000f', 'owner@b.test'),
  ('b0000000-0000-0000-0000-000000000010', 'officer2@a.test');
insert into lending.org_creators (auth_user_id) values
  ('b0000000-0000-0000-0000-00000000000a'),
  ('b0000000-0000-0000-0000-00000000000f');

select plan(113);

create function tests.dl(p_org uuid, p_loan uuid, p_date date, p_key uuid default gen_random_uuid(), p_reason text default null, p_method text default 'cash')
  returns jsonb language sql as $$
  select lending_api.disburse_loan(p_org, p_key, p_loan, p_date, p_method, null, p_reason) $$;
-- Crea un préstamo y lo aprueba (quien llama debe ser owner / admin).
create function tests.mk(p_org uuid, p_client uuid, p_plan uuid, p_principal text, p_term int, p_first date, p_approve boolean default true)
  returns uuid language plpgsql as $$
declare v_id uuid;
begin
  v_id := (lending_api.create_loan(p_org, gen_random_uuid(), p_client, p_plan,
    jsonb_build_object('principal', p_principal, 'term_count', p_term, 'first_due_date', p_first::text)) ->> 'loan_id')::uuid;
  if p_approve then
    perform lending_api.approve_loan(p_org, gen_random_uuid(), v_id);
  end if;
  return v_id;
end $$;
grant execute on all functions in schema tests to anon, authenticated;

select tests.login('b0000000-0000-0000-0000-00000000000a');
create temp table _a as select (lending_api.create_organization('Org A', gen_random_uuid()) ->> 'org_id')::uuid as id;
select tests.login('b0000000-0000-0000-0000-00000000000f');
create temp table _b as select (lending_api.create_organization('Org B', gen_random_uuid()) ->> 'org_id')::uuid as id;
select tests.logout();
create temp table _t as select lending.org_today((select id from _a)) as d;
grant select on _a, _b, _t to anon, authenticated;
insert into lending.members (org_id, auth_user_id, role, display_name) values
  ((select id from _a), 'b0000000-0000-0000-0000-00000000000b', 'admin', 'Admin A'),
  ((select id from _a), 'b0000000-0000-0000-0000-00000000000c', 'officer', 'Asesor A'),
  ((select id from _a), 'b0000000-0000-0000-0000-00000000000d', 'cashier', 'Cajero A'),
  ((select id from _a), 'b0000000-0000-0000-0000-00000000000e', 'auditor', 'Auditor A'),
  ((select id from _a), 'b0000000-0000-0000-0000-000000000010', 'officer', 'Asesor 2 A');

-- ---------------------------------------------------------------- preparación
select tests.login('b0000000-0000-0000-0000-00000000000b');
select lending_api.add_legal_rate_cap((select id from _a), gen_random_uuid(), 'consumo', 0.95, (select d from _t) - 100, null, 'BCR prueba consumo');
create temp table _pl (k text primary key, id uuid);
grant select on _pl to anon, authenticated;
insert into _pl select 'fr', (tests.up((select id from _a),
  '{"name":"Francés mensual","segment":"consumo","method":"french","frequency":"monthly","annual_rate":0.36,"min_amount":100,"max_amount":5000,"min_term":1,"max_term":36}') ->> 'plan_id')::uuid;
insert into _pl select 'fee', (tests.up((select id from _a),
  '{"name":"Francés con comisión","segment":"consumo","method":"french","frequency":"monthly","annual_rate":0.30,"min_amount":100,"max_amount":5000,"min_term":3,"max_term":12,"origination_fee_pct":2.5,"origination_fee_mode":"deducted","late_interest_annual":0.05,"grace_days":5}') ->> 'plan_id')::uuid;
insert into _pl select 'fin0', (tests.up((select id from _a),
  '{"name":"Francés financiada sin comisión","segment":"consumo","method":"french","frequency":"monthly","annual_rate":0.30,"min_amount":100,"max_amount":5000,"min_term":3,"max_term":12,"origination_fee_pct":0,"origination_fee_mode":"financed"}') ->> 'plan_id')::uuid;
insert into _pl select 'wkf', (tests.up((select id from _a),
  '{"name":"Francés semanal","segment":"consumo","method":"french","frequency":"weekly","annual_rate":0.36,"min_amount":100,"max_amount":5000,"min_term":2,"max_term":12}') ->> 'plan_id')::uuid;
create temp table _cl (k text primary key, id uuid);
grant select on _cl to anon, authenticated;
insert into _cl select 'c1', (lending_api.upsert_client((select id from _a), gen_random_uuid(), '{"full_name":"Cliente Uno"}', '{"doc_type":"DUI","doc_number":"01234567-8"}') ->> 'client_id')::uuid;
insert into _cl select 'c2', (lending_api.upsert_client((select id from _a), gen_random_uuid(), '{"full_name":"Cliente Bloqueado"}', '{"doc_type":"DUI","doc_number":"11111111-1"}') ->> 'client_id')::uuid;
-- Capital: 5 200 aportados 40 días atrás.
create temp table _sh as select lending_api.upsert_shareholder((select id from _a), gen_random_uuid(), '{"full_name":"Ana Socia"}') as r;
grant select on _sh to anon, authenticated;
select lending_api.record_capital_movement((select id from _a), gen_random_uuid(), (select (r ->> 'shareholder_id')::uuid from _sh), 'contribution', 5200, (select d from _t) - 40, 'cash', null, null);

create temp table _ld (k text primary key, id uuid);
grant select on _ld to anon, authenticated;
insert into _ld select 'la',  tests.mk((select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fee'),  '800',  6, (select d from _t) + 30);
insert into _ld select 'l0',  tests.mk((select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fin0'), '300',  4, (select d from _t) + 30);
insert into _ld select 'big', tests.mk((select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr'),   '1500', 12, (select d from _t) + 30);
insert into _ld select 'draft', tests.mk((select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr'),  '500', 6, (select d from _t) + 30, false);
insert into _ld select 'todayfirst', tests.mk((select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr'), '200', 3, (select d from _t));
insert into _ld select 'wk',  tests.mk((select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'wkf'), '1200', 6, (select d from _t) - 21);
insert into _ld select 'z1',  tests.mk((select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr'),   '700', 6, (select d from _t) + 30);
insert into _ld select 'z2',  tests.mk((select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr'),   '800', 6, (select d from _t) + 30);
insert into _ld select 'x',   tests.mk((select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr'),   '5000', 12, (select d from _t) + 30);
insert into _ld select 'fn',  tests.mk((select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fee'),  '300',  3, (select d from _t) + 30);
select tests.logout();
-- Una comisión financiada con monto > 0 no se puede crear por la API: se fuerza (sin guarda) para probar el desembolso.
alter table lending.loans disable trigger trg_guard;
update lending.loans set origination_fee_mode = 'financed' where id = (select id from _ld where k = 'fn');
alter table lending.loans enable trigger trg_guard;
create temp table _n as select count(*)::int as entries from lending.journal_entries where org_id = (select id from _a);
grant select on _n to anon, authenticated;

-- ---------------------------------------------------------------- roles y permisos
select tests.anon();
select throws_ok(format($$select tests.dl(%L, %L, %L)$$, (select id from _a), (select id from _ld where k = 'la'), (select d from _t)), '42501', null, 'anon no ejecuta disburse_loan');
select throws_ok(format($$select lending_api.preview_disbursement(%L, %L)$$, (select id from _a), (select id from _ld where k = 'la')), '42501', null, 'anon no ejecuta preview_disbursement');
select throws_ok(format($$select lending_api.decide_approval(%L, gen_random_uuid(), gen_random_uuid(), true)$$, (select id from _a)), '42501', null, 'anon no ejecuta decide_approval');
select is(tests.count_rows('select 1 from lending_api.v_approvals'), 0, 'anon no ve v_approvals');
select tests.login('b0000000-0000-0000-0000-00000000000c');   -- asesor
select throws_like(format($$select tests.dl(%L, %L, %L)$$, (select id from _a), (select id from _ld where k = 'la'), (select d from _t)), 'LND003%', 'el asesor no desembolsa');
select throws_like(format($$select lending_api.preview_disbursement(%L, %L)$$, (select id from _a), (select id from _ld where k = 'la')), 'LND003%', 'el asesor no ve la vista previa del desembolso');
select throws_like(format($$select lending_api.decide_approval(%L, gen_random_uuid(), gen_random_uuid(), true)$$, (select id from _a)), 'LND003%', 'el asesor no decide aprobaciones');
select tests.login('b0000000-0000-0000-0000-00000000000d');   -- cajero
select throws_like(format($$select tests.dl(%L, %L, %L)$$, (select id from _a), (select id from _ld where k = 'la'), (select d from _t)), 'LND003%', 'el cajero no desembolsa');
select tests.login('b0000000-0000-0000-0000-00000000000e');   -- auditor
select throws_like(format($$select tests.dl(%L, %L, %L)$$, (select id from _a), (select id from _ld where k = 'la'), (select d from _t)), 'LND003%', 'el auditor no desembolsa');
select tests.login('b0000000-0000-0000-0000-00000000000f');   -- dueño de B
select throws_like(format($$select tests.dl(%L, %L, %L)$$, (select id from _a), (select id from _ld where k = 'la'), (select d from _t)), 'LND003%', 'un dueño de otra organización no desembolsa aquí');
select throws_like(format($$select tests.dl(%L, %L, %L)$$, (select id from _b), (select id from _ld where k = 'la'), (select d from _t)), 'LND006%', 'ni con SU organización: el préstamo no existe allí');
select tests.login('b0000000-0000-0000-0000-00000000000b', 'aal1');
select throws_like(format($$select tests.dl(%L, %L, %L)$$, (select id from _a), (select id from _ld where k = 'la'), (select d from _t)), 'LND004%', 'sin aal2 no se desembolsa');

-- ---------------------------------------------------------------- vista previa (solo lectura)
select tests.login('b0000000-0000-0000-0000-00000000000b');
select is((lending_api.preview_disbursement((select id from _a), (select id from _ld where k = 'la'), (select d from _t)) ->> 'ok')::boolean, true, 'vista previa: el desembolso es viable');
select is((lending_api.preview_disbursement((select id from _a), (select id from _ld where k = 'la'), (select d from _t)) ->> 'cash_out'), '780.00', 'vista previa: se entregan 780.00 (800 − comisión 20)');
select is((lending_api.preview_disbursement((select id from _a), (select id from _ld where k = 'la'), (select d from _t)) ->> 'fee'), '20.00', 'vista previa: comisión 20.00');
select is((lending_api.preview_disbursement((select id from _a), (select id from _ld where k = 'la'), (select d from _t)) ->> 'cash_before'), '5200.00', 'vista previa: caja actual 5 200.00');
select is((lending_api.preview_disbursement((select id from _a), (select id from _ld where k = 'la'), (select d from _t)) ->> 'cash_after'), '4420.00', 'vista previa: caja resultante 4 420.00');
select is(jsonb_array_length(lending_api.preview_disbursement((select id from _a), (select id from _ld where k = 'la'), (select d from _t)) -> 'lines'), 3, 'vista previa: tres líneas (1200, 1100, 4200)');
select is((lending_api.preview_disbursement((select id from _a), (select id from _ld where k = 'big'), (select d from _t)) ->> 'requires_reason')::boolean, true, 'vista previa: desde el umbral y sin doble control exige motivo');
select is((select count(*)::int from lending.journal_entries where org_id = (select id from _a)), (select entries from _n), 'la vista previa no escribe asientos');
select is((select status from lending.loans where id = (select id from _ld where k = 'la')), 'approved', 'ni cambia el préstamo');

-- ---------------------------------------------------------------- validaciones
select throws_like(format($$select tests.dl(%L, %L, %L)$$, (select id from _a), (select id from _ld where k = 'draft'), (select d from _t)), 'LND006%', 'un borrador no se desembolsa');
select throws_like(format($$select tests.dl(%L, %L, %L)$$, (select id from _a), (select id from _ld where k = 'la'), (select d from _t) + 1), 'LND006%', 'fecha de desembolso futura');
select throws_like(format($$select tests.dl(%L, %L, %L)$$, (select id from _a), (select id from _ld where k = 'la'), (select d from _t) - 400), 'LND006%', 'fecha de desembolso de hace más de un año');
select throws_like(format($$select tests.dl(%L, %L, null)$$, (select id from _a), (select id from _ld where k = 'la')), 'LND006%', 'la fecha del desembolso es obligatoria');
select throws_like(format($$select tests.dl(%L, %L, %L, gen_random_uuid(), null, 'bitcoin')$$, (select id from _a), (select id from _ld where k = 'la'), (select d from _t)), 'LND006%', 'método inválido');
select throws_like(format($$select tests.dl(%L, %L, %L)$$, (select id from _a), (select id from _ld where k = 'todayfirst'), (select d from _t)), 'LND006%', 'la primera cuota debe ser posterior al desembolso');
select throws_like(format($$select tests.dl(%L, gen_random_uuid(), %L)$$, (select id from _a), (select d from _t)), 'LND006%', 'préstamo inexistente');
select throws_like(format($$select tests.dl(%L, %L, %L)$$, (select id from _a), (select id from _ld where k = 'fn'), (select d from _t)), 'LND006%', 'comisión financiada / al inicio: no se desembolsa (LND006)');
select is((lending_api.preview_disbursement((select id from _a), (select id from _ld where k = 'fn'), (select d from _t)) ->> 'ok')::boolean, false, 'y la vista previa lo dice');
select tests.logout();
update lending.organizations set closed_through = (select d from _t) - 10 where id = (select id from _a);
select tests.login('b0000000-0000-0000-0000-00000000000b');
select throws_like(format($$select tests.dl(%L, %L, %L)$$, (select id from _a), (select id from _ld where k = 'la'), (select d from _t) - 15), 'LND011%', 'período cerrado: fecha anterior al cierre');
select throws_like(format($$select tests.dl(%L, %L, %L)$$, (select id from _a), (select id from _ld where k = 'la'), (select d from _t) - 10), 'LND011%', 'período cerrado: fecha igual al cierre');
select tests.logout();
update lending.organizations set closed_through = null where id = (select id from _a);
select tests.login('b0000000-0000-0000-0000-00000000000b');
select is((select count(*)::int from lending.journal_entries where org_id = (select id from _a)), (select entries from _n), 'ninguna validación escribió asientos');

-- ---------------------------------------------------------------- desembolso con comisión descontada
create temp table _d1 as select tests.dl((select id from _a), (select id from _ld where k = 'la'), (select d from _t), 'd1111111-1111-1111-1111-111111111111') as r;
grant select on _d1 to anon, authenticated;
select is((select r ->> 'status' from _d1), 'active', 'desembolso: el préstamo queda activo');
select is((select r ->> 'cash_out' from _d1), '780.00', 'desembolso: salen 780.00 de caja');
select is((select r ->> 'cash_balance' from _d1), '4420.00', 'desembolso: caja 4 420.00');
select is((select (r ->> 'self_approved')::boolean from _d1), false, 'por debajo del umbral no hay auto-aprobación');
select is((select status || '|' || disbursed_on from lending.loans where id = (select id from _ld where k = 'la')), 'active|' || (select d from _t), 'el préstamo guarda su fecha de desembolso');
select is((select count(*)::int from lending.journal_lines where entry_id = (select (r ->> 'entry_id')::uuid from _d1)), 3, 'el asiento tiene tres líneas');
select is((select string_agg(a.code || ':' || l.debit || ':' || l.credit, ' ' order by l.line_no)
           from lending.journal_lines l join lending.accounts a on a.id = l.account_id where l.entry_id = (select (r ->> 'entry_id')::uuid from _d1)),
  '1200:800.00:0.00 1100:0.00:780.00 4200:0.00:20.00', 'asiento: 1200 debe 800.00; 1100 haber 780.00; 4200 haber 20.00');
select is((select count(*)::int from lending.journal_lines where entry_id = (select (r ->> 'entry_id')::uuid from _d1) and loan_id = (select id from _ld where k = 'la')), 2, 'las líneas 1200 y 4200 llevan la etiqueta del préstamo');
select is((select source_type from lending.journal_entries where id = (select (r ->> 'entry_id')::uuid from _d1)), 'disbursement', 'el asiento es de tipo desembolso');
select is((select source_id from lending.journal_entries where id = (select (r ->> 'entry_id')::uuid from _d1)), (select id from _ld where k = 'la'), 'y apunta al préstamo');
select is((select disbursement_entry_id from lending.loans where id = (select id from _ld where k = 'la')), (select (r ->> 'entry_id')::uuid from _d1), 'el préstamo apunta a su asiento');
select ok(
  exists (select 1 from pg_locks where locktype = 'advisory' and pid = pg_backend_pid() and objsubid = 1 and granted
    and ((classid::bigint << 32) | objid::bigint) = hashtextextended('lending.cash:' || (select id from _a)::text, 0)),
  'disburse_loan tomó el advisory lock de caja de la organización');

-- Idempotencia
select is((select (r ->> 'replayed')::boolean from (select tests.dl((select id from _a), (select id from _ld where k = 'la'), (select d from _t), 'd1111111-1111-1111-1111-111111111111') as r) q), true, 'misma llave: repetición');
select is((select count(*)::int from lending.journal_entries where source_id = (select id from _ld where k = 'la')), 1, 'y sigue habiendo un solo asiento');
select throws_like(format($$select lending_api.approve_loan(%L, 'd1111111-1111-1111-1111-111111111111', %L)$$, (select id from _a), (select id from _ld where k = 'draft')), 'LND005%', 'la misma llave en otra operación (LND005)');
select throws_like(format($$select tests.dl(%L, %L, %L)$$, (select id from _a), (select id from _ld where k = 'la'), (select d from _t)), 'LND006%', 'un préstamo ya desembolsado no se desembolsa otra vez');

-- Sin comisión: dos líneas
create temp table _d0 as select tests.dl((select id from _a), (select id from _ld where k = 'l0'), (select d from _t)) as r;
select is((select count(*)::int from lending.journal_lines where entry_id = (select (r ->> 'entry_id')::uuid from _d0)), 2, 'sin comisión: asiento de dos líneas');
select is((select r ->> 'cash_out' from _d0), '300.00', 'sin comisión: salen los 300.00 completos');

-- Monto desde el umbral, doble control apagado: motivo obligatorio y auto-aprobación registrada
select throws_like(format($$select tests.dl(%L, %L, %L)$$, (select id from _a), (select id from _ld where k = 'big'), (select d from _t)), 'LND006%', 'desde el umbral sin doble control: falta el motivo');
select is((select count(*)::int from lending.journal_entries where source_id = (select id from _ld where k = 'big')), 0, 'y no se escribió el asiento');
create temp table _db as select tests.dl((select id from _a), (select id from _ld where k = 'big'), (select d from _t), gen_random_uuid(), 'Cliente de confianza, monto mayor') as r;
select is((select (r ->> 'self_approved')::boolean from _db), true, 'con motivo se desembolsa y queda auto-aprobado');
select is((select count(*)::int from lending.audit_log where action = 'disburse_loan' and entity_id = (select id from _ld where k = 'big') and (after ->> 'self_approved')::boolean and after ->> 'reason' = 'Cliente de confianza, monto mayor'), 1, 'la bitácora guarda el motivo y la auto-aprobación');

-- Préstamo atrasado (semanal, desembolsado hace 28 días)
create temp table _dw as select tests.dl((select id from _a), (select id from _ld where k = 'wk'), (select d from _t) - 28, gen_random_uuid(), 'Préstamo semanal atrasado de prueba') as r;
select is((select r ->> 'status' from _dw), 'active', 'desembolso con fecha valor pasada');
select is((select entry_date from lending.journal_entries where id = (select (r ->> 'entry_id')::uuid from _dw)), (select d from _t) - 28, 'el asiento lleva esa fecha');
select is((lending_api.loan_position((select id from _a), (select id from _ld where k = 'wk')) ->> 'installments_overdue')::int, 3, 'posición: 3 cuotas atrasadas');
select is((lending_api.loan_position((select id from _a), (select id from _ld where k = 'wk')) ->> 'days_past_due')::int, 21, 'posición: 21 días de atraso');
select is((lending_api.loan_position((select id from _a), (select id from _ld where k = 'wk')) ->> 'principal_outstanding'), '1200.00', 'posición: capital pendiente 1 200.00');
select is((lending_api.loan_position((select id from _a), (select id from _ld where k = 'wk')) -> 'next_installment' ->> 'number')::int, 1, 'posición: la próxima cuota es la 1 (atrasada)');
select is((lending_api.loan_position((select id from _a), (select id from _ld where k = 'wk')) -> 'next_installment' ->> 'overdue')::boolean, true, 'y está marcada como atrasada');
select is((lending_api.loan_position((select id from _a), (select id from _ld where k = 'wk')) ->> 'interest_due_unpaid')::numeric,
  (select sum(interest_due) from lending.loan_installments where loan_id = (select id from _ld where k = 'wk') and due_date <= (select d from _t)), 'posición: interés exigible = cuotas 1 a 4');
select is((lending_api.loan_position((select id from _a), (select id from _ld where k = 'wk'), (select d from _t) - 4) ->> 'installments_overdue')::int, 3, 'a 4 días atrás: 3 cuotas atrasadas');
select is((lending_api.loan_position((select id from _a), (select id from _ld where k = 'wk'), (select d from _t) - 4) ->> 'days_past_due')::int, 17, 'a 4 días atrás: 17 días de atraso');
select is((lending_api.loan_position((select id from _a), (select id from _ld where k = 'wk'), (select d from _t) - 4) ->> 'accrued_interest_current_period')::numeric,
  (select round(interest_due * 3 / 7, 2) from lending.loan_installments where loan_id = (select id from _ld where k = 'wk') and number = 4), 'interés devengado: 3 de 7 días de la cuota 4');
select is((lending_api.loan_position((select id from _a), (select id from _ld where k = 'wk'), (select d from _t) - 4) ->> 'payoff_amount')::numeric,
  (select sum(principal_due) + sum(interest_due) filter (where due_date <= (select d from _t) - 4) from lending.loan_installments where loan_id = (select id from _ld where k = 'wk'))
  + (select round(interest_due * 3 / 7, 2) from lending.loan_installments where loan_id = (select id from _ld where k = 'wk') and number = 4),
  'saldo para cancelar = capital + interés vencido + interés devengado');
select is((lending_api.loan_position((select id from _a), (select id from _ld where k = 'wk')) ->> 'penalty_due'), '0.00', 'la mora vale 0 en F3');
select is((select principal_outstanding::text || '|' || installments_overdue || '|' || days_past_due from lending_api.v_loans where id = (select id from _ld where k = 'wk')),
  '1200.00|3|21', 'v_loans coincide con loan_position (capital, atrasadas, días)');
select is((select next_due_date from lending_api.v_loans where id = (select id from _ld where k = 'wk')), (select d from _t) - 21, 'v_loans: próxima fecha de pago');
select is((lending_api.portfolio_summary((select id from _a)) ->> 'active_loans')::int, 4, 'portfolio_summary: 4 préstamos activos');
select is((lending_api.portfolio_summary((select id from _a)) ->> 'loans_in_arrears')::int, 1, 'portfolio_summary: 1 en mora');
select is((lending_api.portfolio_summary((select id from _a)) ->> 'principal_outstanding'), '3800.00', 'portfolio_summary: capital 800 + 300 + 1 500 + 1 200');

-- Caja insuficiente (caja actual: 5 200 − 780 − 300 − 1 500 − 1 200 = 1 420)
select is((select (r ->> 'cash_balance')::numeric from (select tests.dl((select id from _a), (select id from _ld where k = 'z1'), (select d from _t)) as r) q), 720.00, 'primer desembolso de 700: caja 720.00');
select throws_like(format($$select tests.dl(%L, %L, %L)$$, (select id from _a), (select id from _ld where k = 'z2'), (select d from _t)), 'LND001%', 'el segundo (800) no cabe en la caja restante (LND001)');
select is((select count(*)::int from lending.journal_entries where source_id = (select id from _ld where k = 'z2')), 0, 'y no se escribió ningún asiento');
select is((select status from lending.loans where id = (select id from _ld where k = 'z2')), 'approved', 'el préstamo sigue aprobado');
select is((lending_api.preview_disbursement((select id from _a), (select id from _ld where k = 'x'), (select d from _t)) ->> 'problem_code'), 'LND001', 'la vista previa de 5 000 con caja 720 avisa LND001');
select throws_like(format($$select tests.dl(%L, %L, %L, gen_random_uuid(), 'motivo')$$, (select id from _a), (select id from _ld where k = 'x'), (select d from _t)), 'LND001%', 'desembolso de 5 000 sin caja (LND001)');

-- ---------------------------------------------------------------- doble control
select tests.login('b0000000-0000-0000-0000-00000000000a');   -- dueño
select lending_api.update_organization_settings((select id from _a), gen_random_uuid(), '{"dual_control": true, "dual_control_threshold": "500.00"}'::jsonb);
select tests.login('b0000000-0000-0000-0000-00000000000b');   -- admin (creó los préstamos)
select throws_like(format($$select lending_api.approve_loan(%L, gen_random_uuid(), %L)$$, (select id from _a), (select id from _ld where k = 'draft')), 'LND016%', 'doble control: quien creó el préstamo no lo aprueba (LND016)');
select tests.login('b0000000-0000-0000-0000-00000000000a');
select is((lending_api.approve_loan((select id from _a), gen_random_uuid(), (select id from _ld where k = 'draft')) ->> 'self_approved')::boolean, false, 'doble control: otra persona sí lo aprueba');
select tests.login('b0000000-0000-0000-0000-00000000000b');
create temp table _dr as select lending_api.disburse_loan((select id from _a), gen_random_uuid(), (select id from _ld where k = 'draft'), (select d from _t), 'cash', null, 'Solicito desembolso') as r;
grant select on _dr to anon, authenticated;
select is((select r ->> 'status' from _dr), 'approval_requested', 'desde el umbral con doble control: se solicita la aprobación');
select is((select (r ->> 'disbursed')::boolean from _dr), false, 'y todavía no se desembolsa');
select is((select status from lending.loans where id = (select id from _ld where k = 'draft')), 'approved', 'el préstamo sigue aprobado');
select is((select count(*)::int from lending.journal_entries where source_id = (select id from _ld where k = 'draft')), 0, 'sin asiento');
select is((lending_api.disburse_loan((select id from _a), gen_random_uuid(), (select id from _ld where k = 'draft'), (select d from _t)) ->> 'status'), 'approval_pending', 'pedirlo de nuevo no duplica: queda pendiente');
select is((select count(*)::int from lending.approvals where target_id = (select id from _ld where k = 'draft')), 1, 'una sola solicitud de aprobación');
select is((select count(*)::int from lending_api.v_approvals where status = 'pending' and loan_code = (select code from lending.loans where id = (select id from _ld where k = 'draft'))), 1, 'v_approvals muestra la solicitud pendiente al admin');
select throws_like(format($$select lending_api.decide_approval(%L, gen_random_uuid(), %L, true)$$, (select id from _a), (select (r ->> 'approval_id')::uuid from _dr)), 'LND016%', 'quien solicitó no decide su propia solicitud (LND016)');
select tests.login('b0000000-0000-0000-0000-00000000000c');
select is(tests.count_rows('select 1 from lending_api.v_approvals'), 0, 'el asesor no ve aprobaciones');
select tests.login('b0000000-0000-0000-0000-00000000000d');
select is(tests.count_rows('select 1 from lending_api.v_approvals'), 0, 'el cajero no ve aprobaciones');
select tests.login('b0000000-0000-0000-0000-00000000000e');
select is((select count(*)::int from lending_api.v_approvals), 1, 'el auditor sí ve aprobaciones');
select tests.login('b0000000-0000-0000-0000-00000000000f');
select is((select count(*)::int from lending_api.v_approvals), 0, 'otra organización no ve aprobaciones ajenas');
select tests.login('b0000000-0000-0000-0000-00000000000a');
select throws_like(format($$select lending_api.decide_approval(%L, gen_random_uuid(), %L, false)$$, (select id from _a), (select (r ->> 'approval_id')::uuid from _dr)), 'LND006%', 'rechazar exige motivo');
select is((lending_api.decide_approval((select id from _a), gen_random_uuid(), (select (r ->> 'approval_id')::uuid from _dr), true, 'Revisado') ->> 'status'), 'approved', 'otra persona aprueba el desembolso');
select throws_like(format($$select lending_api.decide_approval(%L, gen_random_uuid(), %L, true)$$, (select id from _a), (select (r ->> 'approval_id')::uuid from _dr)), 'LND006%', 'una aprobación decidida no se decide otra vez');
select tests.login('b0000000-0000-0000-0000-00000000000b');
create temp table _dd as select tests.dl((select id from _a), (select id from _ld where k = 'draft'), (select d from _t)) as r;
select is((select r ->> 'status' from _dd), 'active', 'con la aprobación, el desembolso procede');
select is((select (after ->> 'approval_id')::uuid from lending.audit_log where action = 'disburse_loan' and entity_id = (select id from _ld where k = 'draft')), (select (r ->> 'approval_id')::uuid from _dr), 'la bitácora cita la aprobación');
select is((select (r ->> 'cash_balance')::numeric from _dd), 220.00, 'caja 220.00 tras el desembolso de 500');

-- Por debajo del umbral, con doble control: directo
create temp table _ls as select tests.mk((select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr'), '100', 3, (select d from _t) + 30, false) as id;
select tests.login('b0000000-0000-0000-0000-00000000000a');
select lending_api.approve_loan((select id from _a), gen_random_uuid(), (select id from _ls));
select tests.login('b0000000-0000-0000-0000-00000000000b');
select is((tests.dl((select id from _a), (select id from _ls), (select d from _t)) ->> 'status'), 'active', 'por debajo del umbral no hace falta segunda persona');

-- Cancelar un préstamo con solicitud pendiente
create temp table _lc as select tests.mk((select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr'), '600', 6, (select d from _t) + 30, false) as id;
select tests.login('b0000000-0000-0000-0000-00000000000a');
select lending_api.approve_loan((select id from _a), gen_random_uuid(), (select id from _lc));
select tests.login('b0000000-0000-0000-0000-00000000000b');
select is((tests.dl((select id from _a), (select id from _lc), (select d from _t), gen_random_uuid(), 'x') ->> 'status'), 'approval_requested', 'segunda solicitud de aprobación');
select lending_api.cancel_loan((select id from _a), gen_random_uuid(), (select id from _lc), 'El cliente desistió');
select is((select status from lending.approvals where target_id = (select id from _lc)), 'rejected', 'cancelar el préstamo rechaza la solicitud pendiente');
select tests.login('b0000000-0000-0000-0000-00000000000a');
select throws_like(format($$select lending_api.decide_approval(%L, gen_random_uuid(), (select id from lending.approvals where target_id = %L), true)$$, (select id from _a), (select id from _lc)), 'LND006%', 'una solicitud rechazada ya no se aprueba');

-- ---------------------------------------------------------------- invariantes contables (5.3)
select tests.login('b0000000-0000-0000-0000-00000000000b');
select is(
  (select sum(case when type = 'asset' then balance end) from lending_api.v_accounts),
  (select coalesce(sum(case when type in ('liability', 'equity', 'income') then balance end), 0)
        - coalesce(sum(case when type = 'expense' then balance end), 0) from lending_api.v_accounts),
  'invariante: activo = pasivo + patrimonio + ingresos − gastos');
select is((select balance from lending_api.v_accounts where code = '1100'), 120.00, 'caja = 5 200 − 780 − 300 − 1 500 − 1 200 − 700 − 500 − 100');
select is((select balance from lending_api.v_accounts where code = '1200'), 5100.00, '1200 = suma de capital de los préstamos activos');
select is((select balance from lending_api.v_accounts where code = '4200'), 20.00, 'ingreso por comisión: 20.00');
select is((select sum(l.debit - l.credit) from lending.journal_lines l join lending.accounts a on a.id = l.account_id
            where a.code = '1200' and l.org_id = (select id from _a)),
  (select sum(principal) from lending.loans where org_id = (select id from _a) and status = 'active'), 'subauxiliar: 1200 = capital de los préstamos activos');
select is((select count(*)::int from (
    select l.loan_id from lending.journal_lines l join lending.accounts a on a.id = l.account_id
     where a.code = '1200' and l.org_id = (select id from _a) group by l.loan_id
     having sum(l.debit - l.credit) <> (select principal from lending.loans x where x.id = l.loan_id)) q), 0, 'cada préstamo: 1200 etiquetado = su capital');
select is((select count(*)::int from (
    select e.id from lending.journal_entries e join lending.journal_lines l on l.entry_id = e.id
     where e.org_id = (select id from _a) group by e.id having sum(l.debit) <> sum(l.credit) or count(*) < 2) q), 0, 'todos los asientos balancean');

-- ---------------------------------------------------------------- bitácora
select is((select count(*)::int from lending.audit_log where org_id = (select id from _a) and action = 'disburse_loan'), 7, 'siete desembolsos en la bitácora');
select is((select count(*)::int from lending.audit_log where org_id = (select id from _a) and action = 'request_disbursement_approval'), 2, 'dos solicitudes de aprobación');
select is((select count(*)::int from lending.audit_log where org_id = (select id from _a) and action = 'decide_approval'), 1, 'una decisión de aprobación');
select tests.logout();

select * from finish();
rollback;
