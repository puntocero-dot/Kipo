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
-- Cuenta filas de una consulta; sin permiso (anon) devuelve 0: en Supabase local anon puede
-- tener grants por defecto y la RLS lo deja sin filas; en PostgreSQL pelado no tiene el
-- permiso. Lo que importa en ambos casos: no ve nada.
create function tests.count_rows(p_sql text) returns int language plpgsql as $$
declare n int;
begin
  execute format('select count(*)::int from (%s) q', p_sql) into n;
  return n;
exception when insufficient_privilege then
  return 0;
end $$;
create function tests.up(p_org uuid, p_plan text, p_key uuid default gen_random_uuid())
  returns jsonb language sql as $$
  select lending_api.upsert_loan_plan(p_org, p_key, p_plan::jsonb) $$;
-- Crea un préstamo, lo aprueba y lo desembolsa (quien llama debe ser owner / admin).
-- p_first: vencimiento de la primera cuota; p_disb: fecha del desembolso.
create function tests.mkloan(p_org uuid, p_client uuid, p_plan uuid, p_principal text, p_term int, p_first date, p_disb date)
  returns uuid language plpgsql as $$
declare v_id uuid;
begin
  v_id := (lending_api.create_loan(p_org, gen_random_uuid(), p_client, p_plan,
    jsonb_build_object('principal', p_principal, 'term_count', p_term, 'first_due_date', p_first::text)) ->> 'loan_id')::uuid;
  perform lending_api.approve_loan(p_org, gen_random_uuid(), v_id);
  perform lending_api.disburse_loan(p_org, gen_random_uuid(), v_id, p_disb, 'cash', null, 'Préstamo de prueba');
  return v_id;
end $$;
-- Registra un pago y devuelve el resultado.
create function tests.pay(p_org uuid, p_loan uuid, p_amount numeric, p_date date, p_kind text default 'installment',
                          p_mode text default null, p_key uuid default gen_random_uuid())
  returns jsonb language sql as $$
  select lending_api.record_payment(p_org, p_key, p_loan, p_amount, p_date, 'cash', null, p_kind, p_mode) $$;
create function tests.prev(p_org uuid, p_loan uuid, p_amount numeric, p_date date, p_kind text default 'installment',
                           p_mode text default null)
  returns jsonb language sql as $$
  select lending_api.preview_payment(p_org, p_loan, p_amount, p_date, p_kind, p_mode) $$;
-- Reparto compacto "n:componente:monto;..." de una vista previa o de un pago ya escrito.
create function tests.alloc_text(p_plan jsonb) returns text language sql as $$
  select string_agg(coalesce(e ->> 'number', 'K') || ':' || (e ->> 'component') || ':' || (e ->> 'amount'), ';'
                    order by (e ->> 'number')::int nulls last, e ->> 'component')
  from jsonb_array_elements(p_plan -> 'allocations') e $$;
create function tests.saved_alloc_text(p_payment uuid) returns text language sql as $$
  select string_agg(coalesce(i.number::text, 'K') || ':' || a.component || ':' || a.amount::text, ';' order by i.number nulls last, a.component)
  from lending.payment_allocations a left join lending.loan_installments i on i.id = a.installment_id
  where a.payment_id = p_payment $$;
-- Saldo del préstamo en el libro: principal - capital cobrado (5.3).
create function tests.ledger_loan_balance(p_loan uuid) returns numeric language sql as $$
  select coalesce(sum(l.debit - l.credit), 0)::numeric
  from lending.journal_lines l join lending.accounts a on a.id = l.account_id
  where a.code = '1200' and l.loan_id = p_loan $$;
create function tests.pos(p_org uuid, p_loan uuid, p_as_of date default null) returns jsonb language sql as $$
  select lending_api.loan_position(p_org, p_loan, p_as_of) $$;
grant execute on all functions in schema tests to anon, authenticated;

insert into auth.users (id, email) values
  ('e0000000-0000-0000-0000-00000000000a', 'owner@a.test'),
  ('e0000000-0000-0000-0000-00000000000b', 'admin@a.test'),
  ('e0000000-0000-0000-0000-00000000000c', 'officer@a.test'),
  ('e0000000-0000-0000-0000-00000000000d', 'cashier@a.test'),
  ('e0000000-0000-0000-0000-00000000000e', 'auditor@a.test'),
  ('e0000000-0000-0000-0000-00000000000f', 'owner@b.test'),
  ('e0000000-0000-0000-0000-000000000010', 'admin2@a.test');
insert into lending.org_creators (auth_user_id) values
  ('e0000000-0000-0000-0000-00000000000a'),
  ('e0000000-0000-0000-0000-00000000000f');
-- Organización A (con todos los roles) y B, tope legal, planes, clientes, capital.
select tests.login('e0000000-0000-0000-0000-00000000000a');
create temp table _a as select (lending_api.create_organization('Org A', gen_random_uuid()) ->> 'org_id')::uuid as id;
select tests.login('e0000000-0000-0000-0000-00000000000f');
create temp table _b as select (lending_api.create_organization('Org B', gen_random_uuid()) ->> 'org_id')::uuid as id;
select tests.logout();
create temp table _t as select lending.org_today((select id from _a)) as d;
grant select on _a, _b, _t to anon, authenticated;
insert into lending.members (org_id, auth_user_id, role, display_name) values
  ((select id from _a), 'e0000000-0000-0000-0000-00000000000b', 'admin', 'Admin A'),
  ((select id from _a), 'e0000000-0000-0000-0000-00000000000c', 'officer', 'Asesor A'),
  ((select id from _a), 'e0000000-0000-0000-0000-00000000000d', 'cashier', 'Cajero A'),
  ((select id from _a), 'e0000000-0000-0000-0000-00000000000e', 'auditor', 'Auditor A'),
  ((select id from _a), 'e0000000-0000-0000-0000-000000000010', 'admin', 'Admin 2 A');

select tests.login('e0000000-0000-0000-0000-00000000000b');
select lending_api.add_legal_rate_cap((select id from _a), gen_random_uuid(), 'consumo', 0.95, (select d from _t) - 400, null, 'BCR prueba consumo');
create temp table _pl (k text primary key, id uuid);
grant select on _pl to anon, authenticated;
insert into _pl select 'wk', (tests.up((select id from _a),
  '{"name":"Francés semanal","segment":"consumo","method":"french","frequency":"weekly","annual_rate":0.36,"min_amount":100,"max_amount":5000,"min_term":2,"max_term":52}') ->> 'plan_id')::uuid;
insert into _pl select 'wkm', (tests.up((select id from _a),
  '{"name":"Francés semanal con mora","segment":"consumo","method":"french","frequency":"weekly","annual_rate":0.36,"min_amount":100,"max_amount":5000,"min_term":2,"max_term":52,"late_interest_annual":0.10,"grace_days":3}') ->> 'plan_id')::uuid;
insert into _pl select 'gm', (tests.up((select id from _a),
  '{"name":"Alemán semanal","segment":"consumo","method":"german","frequency":"weekly","annual_rate":0.36,"min_amount":100,"max_amount":5000,"min_term":2,"max_term":52}') ->> 'plan_id')::uuid;
insert into _pl select 'fl', (tests.up((select id from _a),
  '{"name":"Flat semanal","segment":"consumo","method":"flat","frequency":"weekly","annual_rate":0.24,"min_amount":100,"max_amount":5000,"min_term":2,"max_term":52}') ->> 'plan_id')::uuid;
insert into _pl select 'mo', (tests.up((select id from _a),
  '{"name":"Francés mensual","segment":"consumo","method":"french","frequency":"monthly","annual_rate":0.36,"min_amount":100,"max_amount":5000,"min_term":2,"max_term":36}') ->> 'plan_id')::uuid;
create temp table _cl (k text primary key, id uuid);
grant select on _cl to anon, authenticated;
insert into _cl select 'c1', (lending_api.upsert_client((select id from _a), gen_random_uuid(), '{"full_name":"Cliente Uno"}', '{"doc_type":"DUI","doc_number":"01234567-8"}') ->> 'client_id')::uuid;
insert into _cl select 'c2', (lending_api.upsert_client((select id from _a), gen_random_uuid(), '{"full_name":"Cliente Dos"}', '{"doc_type":"DUI","doc_number":"11111111-1"}') ->> 'client_id')::uuid;
create temp table _sh as select lending_api.upsert_shareholder((select id from _a), gen_random_uuid(), '{"full_name":"Ana Socia"}') as r;
grant select on _sh to anon, authenticated;
select lending_api.record_capital_movement((select id from _a), gen_random_uuid(), (select (r ->> 'shareholder_id')::uuid from _sh), 'contribution', 20000, (select d from _t) - 200, 'cash', null, null);
select tests.logout();
select plan(49);
-- ---------------------------------------------------------------- préstamos de prueba
create function tests.wk(p_k text, p_first_off int, p_term int default 10, p_plan text default 'wk', p_client text default 'c1', p_principal text default '1000')
  returns void language plpgsql as $$
begin
  insert into _ld values (p_k, tests.mkloan((select id from _a), (select id from _cl where k = p_client), (select id from _pl where k = p_plan),
    p_principal, p_term, (select d from _t) + p_first_off, (select d from _t) + p_first_off - 7));
end $$;
grant execute on function tests.wk(text, int, int, text, text, text) to anon, authenticated;
select tests.login('e0000000-0000-0000-0000-00000000000b');
create temp table _ld (k text primary key, id uuid);
grant select on _ld to anon, authenticated;
-- semanal francés 1 000 x 10: cuotas de 103.85 (6.92 + 96.93, 6.25 + 97.60, 5.58 + 98.27, 4.90 + 98.95, ...)
-- first = vencimiento de la cuota 1; el desembolso es 7 días antes.
select tests.wk('r1', -10);
select tests.wk('r2', -10);
select tests.wk('r3', -10);
select tests.wk('r4', -10);
select tests.wk('r5', -10);
select tests.wk('r6', -10);
select tests.wk('r7', -10);
create temp table _x (k text primary key, r jsonb);
grant select on _x to anon, authenticated;
create temp table _pos (k text primary key, r jsonb);
grant select on _pos to anon, authenticated;
insert into _pos select k, tests.pos((select id from _a), (select id from _ld where _ld.k = v.k)) from (values ('r1'), ('r2'), ('r3'), ('r4'), ('r5'), ('r6'), ('r7')) v(k);
select tests.logout();
create temp table _cash0 as select lending.balance_as_of((select id from _a), '1100', null, null, 1) as v;
grant select on _cash0 to anon, authenticated;

-- ---------------------------------------------------------------- reversa de una cuota (admin, un solo operador)
select tests.login('e0000000-0000-0000-0000-00000000000b');
insert into _x select 'p1', tests.pay((select id from _a), (select id from _ld where k = 'r1'), 150, (select d from _t));
select throws_like(format($$select lending_api.request_payment_reversal(%L, gen_random_uuid(), %L, null)$$, (select id from _a), (select (r ->> 'payment_id')::uuid from _x where k = 'p1')), 'LND%', 'revertir exige motivo');
select throws_like(format($$select lending_api.request_payment_reversal(%L, gen_random_uuid(), %L, '   ')$$, (select id from _a), (select (r ->> 'payment_id')::uuid from _x where k = 'p1')), 'LND%', 'y un motivo en blanco no vale');
insert into _x select 'rev1', lending_api.request_payment_reversal((select id from _a), '99999999-0000-0000-0000-0000000000a1', (select (r ->> 'payment_id')::uuid from _x where k = 'p1'), 'Monto mal digitado');
select is((select r ->> 'status' from _x where k = 'rev1'), 'reversed', 'con control dual apagado, owner/admin revierte directo');
select is((select r ->> 'code' from _x where k = 'rev1'), 'RC-000001-R', 'la reversa lleva el recibo original con sufijo -R');
select is(tests.pos((select id from _a), (select id from _ld where k = 'r1')), (select r from _pos where k = 'r1'), 'la posición del préstamo vuelve exactamente a la de antes del pago');
select is((select principal_outstanding::text from lending_api.v_loans where id = (select id from _ld where k = 'r1')), '1000.00', 'v_loans: saldo restaurado');
select is((select balance_due from lending_api.v_installments where loan_id = (select id from _ld where k = 'r1') and number = 1), 103.85, 'v_installments: la cuota 1 debe otra vez 103.85');
select is((select is_reversed::text || '|' || kind from lending_api.v_payments where id = (select (r ->> 'payment_id')::uuid from _x where k = 'p1')), 'true|installment', 'v_payments marca el pago como revertido');
select is((select count(*)::int from lending_api.v_payments where loan_id = (select id from _ld where k = 'r1')), 2, 'v_payments lista el pago y su reversa');
insert into _x select 'rev1b', lending_api.request_payment_reversal((select id from _a), '99999999-0000-0000-0000-0000000000a1', (select (r ->> 'payment_id')::uuid from _x where k = 'p1'), 'Monto mal digitado');
select is((select r ->> 'replayed' from _x where k = 'rev1b'), 'true', 'idempotencia: misma llave devuelve lo anterior');
select throws_like(format($$select lending_api.request_payment_reversal(%L, gen_random_uuid(), %L, 'otra vez')$$, (select id from _a), (select (r ->> 'payment_id')::uuid from _x where k = 'p1')), 'LND006%ya fue revertido%', 'un pago no se revierte dos veces');
select throws_like(format($$select lending_api.request_payment_reversal(%L, gen_random_uuid(), %L, 'revertir la reversa')$$, (select id from _a), (select (r ->> 'payment_id')::uuid from _x where k = 'rev1')), 'LND006%no se puede revertir%', 'una reversa no se revierte');
select tests.logout();
select is(lending.balance_as_of((select id from _a), '1100', null, null, 1), (select v from _cash0), 'la caja vuelve al valor de antes');
select is(tests.ledger_loan_balance((select id from _ld where k = 'r1')), 1000.00, 'libro: saldo del préstamo restaurado');
select is((select sum(amount) from lending.payment_allocations where payment_id in (select id from lending.payments where loan_id = (select id from _ld where k = 'r1'))), 0.00, 'las asignaciones de pago y reversa suman cero');
select is((select string_agg(a.code || ':' || l.debit || '/' || l.credit, ' ' order by a.code) from lending.journal_lines l join lending.accounts a on a.id = l.account_id
            where l.entry_id = (select (r ->> 'entry_id')::uuid from _x where k = 'rev1')), '1100:0.00/150.00 1200:136.83/0.00 4100:13.17/0.00', 'asiento espejo de la reversa');
select is((select reverses_payment_id::text from lending.payments where id = (select (r ->> 'payment_id')::uuid from _x where k = 'rev1')), (select r ->> 'payment_id' from _x where k = 'p1'), 'la reversa apunta al pago original');
select is((select amount from lending.payments where id = (select (r ->> 'payment_id')::uuid from _x where k = 'p1')), 150.00, 'el pago original no se modificó (solo anexado)');
select ok(exists (select 1 from lending.audit_log where action = 'reverse_payment'), 'la bitácora registra la reversa');
select is((select after ->> 'reason' from lending.audit_log where action = 'reverse_payment' order by id limit 1), 'Monto mal digitado', 'con el motivo');

-- ---------------------------------------------------------------- reversa de un abono: el plan vuelve
select tests.login('e0000000-0000-0000-0000-00000000000b');
insert into _x select 'p2', tests.pay((select id from _a), (select id from _ld where k = 'r2'), 400, (select d from _t), 'prepayment', 'reduce_term');
insert into _x select 'rev2', lending_api.request_payment_reversal((select id from _a), gen_random_uuid(), (select (r ->> 'payment_id')::uuid from _x where k = 'p2'), 'Abono equivocado');
select is((select r ->> 'schedule_restored' from _x where k = 'rev2'), 'true', 'la reversa del abono restaura el plan');
select is(tests.pos((select id from _a), (select id from _ld where k = 'r2')), (select r from _pos where k = 'r2'), 'posición idéntica a la original (incluye liquidación 1015.56)');
select tests.logout();
select is((select reason from lending.loan_schedules where loan_id = (select id from _ld where k = 'r2') order by version desc limit 1), 'prepayment_reversal', 'nueva versión con razón prepayment_reversal');
select is((select sum(principal_due) || '|' || count(*) from lending.loan_installments where loan_id = (select id from _ld where k = 'r2') and not superseded and number >= 3), '805.47|8', 'cuotas 3..10 originales vigentes otra vez');
select is((select count(*)::int from lending.loan_installments where loan_id = (select id from _ld where k = 'r2') and not superseded), 10, 'diez cuotas vigentes');
select is(tests.ledger_loan_balance((select id from _ld where k = 'r2')), 1000.00, 'libro restaurado');

-- ---------------------------------------------------------------- reversa de una liquidación: el préstamo se reabre
select tests.login('e0000000-0000-0000-0000-00000000000b');
insert into _x select 'p3', tests.pay((select id from _a), (select id from _ld where k = 'r3'), 1015.56, (select d from _t), 'payoff');
select is((select status from lending.loans where id = (select id from _ld where k = 'r3')), 'paid_off', 'liquidado');
insert into _x select 'rev3', lending_api.request_payment_reversal((select id from _a), gen_random_uuid(), (select (r ->> 'payment_id')::uuid from _x where k = 'p3'), 'Liquidación equivocada');
select is((select status || '|' || coalesce(closed_on::text, 'null') from lending.loans where id = (select id from _ld where k = 'r3')), 'active|null', 'revertir la liquidación reabre el préstamo');
select is(tests.pos((select id from _a), (select id from _ld where k = 'r3')), (select r from _pos where k = 'r3'), 'posición restaurada');

-- ---------------------------------------------------------------- orden de las reversas
insert into _x select 'p4a', tests.pay((select id from _a), (select id from _ld where k = 'r4'), 207.70, (select d from _t));
insert into _x select 'p4b', tests.pay((select id from _a), (select id from _ld where k = 'r4'), 300, (select d from _t), 'prepayment', 'reduce_term');
select throws_like(format($$select lending_api.request_payment_reversal(%L, gen_random_uuid(), %L, 'orden')$$, (select id from _a), (select (r ->> 'payment_id')::uuid from _x where k = 'p4a')), 'LND006%', 'no se revierte una cuota si hay un abono posterior vigente');
insert into _x select 'rev4b', lending_api.request_payment_reversal((select id from _a), gen_random_uuid(), (select (r ->> 'payment_id')::uuid from _x where k = 'p4b'), 'orden');
insert into _x select 'rev4a', lending_api.request_payment_reversal((select id from _a), gen_random_uuid(), (select (r ->> 'payment_id')::uuid from _x where k = 'p4a'), 'orden');
select is(tests.pos((select id from _a), (select id from _ld where k = 'r4')), (select r from _pos where k = 'r4'), 'revertidos en orden inverso: todo vuelve al inicio');
insert into _x select 'p4c', tests.pay((select id from _a), (select id from _ld where k = 'r4'), 100, (select d from _t));
insert into _x select 'p4d', tests.pay((select id from _a), (select id from _ld where k = 'r4'), 100, (select d from _t));
insert into _x select 'rev4c', lending_api.request_payment_reversal((select id from _a), gen_random_uuid(), (select (r ->> 'payment_id')::uuid from _x where k = 'p4c'), 'se puede: ambos son cuotas');
select is((select r ->> 'status' from _x where k = 'rev4c'), 'reversed', 'dos cuotas: se puede revertir la primera aunque haya otra después');
select is(tests.pos((select id from _a), (select id from _ld where k = 'r4')) ->> 'overdue_total', '107.70', 'saldo exigible coherente (207.70 - 100)');

-- ---------------------------------------------------------------- aprobaciones (cajero pide, admin decide)
select tests.login('e0000000-0000-0000-0000-00000000000d');
insert into _x select 'p5', tests.pay((select id from _a), (select id from _ld where k = 'r5'), 150, (select d from _t));
insert into _x select 'req5', lending_api.request_payment_reversal((select id from _a), gen_random_uuid(), (select (r ->> 'payment_id')::uuid from _x where k = 'p5'), 'Me equivoqué');
select is((select r ->> 'status' from _x where k = 'req5'), 'approval_requested', 'el cajero solo puede pedir la reversa');
select is((select count(*)::int from lending.payments where reverses_payment_id is not null and loan_id = (select id from _ld where k = 'r5')), 0, 'y no se revierte hasta que se aprueba');
select throws_like(format($$select lending_api.decide_approval(%L, gen_random_uuid(), %L, true)$$, (select id from _a), (select (r ->> 'approval_id')::uuid from _x where k = 'req5')), 'LND003%', 'el cajero no decide');
select tests.login('e0000000-0000-0000-0000-00000000000b');
select is((select action || '|' || payment_code || '|' || payment_amount from lending_api.v_approvals where id = (select (r ->> 'approval_id')::uuid from _x where k = 'req5')), 'reverse_payment|' || (select r ->> 'code' from _x where k = 'p5') || '|150.00', 'v_approvals muestra el recibo y el monto');
insert into _x select 'dec5', lending_api.decide_approval((select id from _a), gen_random_uuid(), (select (r ->> 'approval_id')::uuid from _x where k = 'req5'), true);
select is(tests.pos((select id from _a), (select id from _ld where k = 'r5')), (select r from _pos where k = 'r5'), 'al aprobar se aplica la reversa y todo se restaura');
select tests.logout();
select is((select self_approved::text from lending.payments where reverses_payment_id = (select (r ->> 'payment_id')::uuid from _x where k = 'p5')), 'false', 'la reversa aprobada por otra persona no es auto-aprobada');

-- ---------------------------------------------------------------- control dual encendido
select tests.login('e0000000-0000-0000-0000-00000000000a');
select lending_api.update_organization_settings((select id from _a), gen_random_uuid(), '{"dual_control": true}'::jsonb);
select tests.login('e0000000-0000-0000-0000-00000000000b');
insert into _x select 'p6', tests.pay((select id from _a), (select id from _ld where k = 'r6'), 150, (select d from _t));
insert into _x select 'req6', lending_api.request_payment_reversal((select id from _a), gen_random_uuid(), (select (r ->> 'payment_id')::uuid from _x where k = 'p6'), 'Con control dual');
select is((select r ->> 'status' from _x where k = 'req6'), 'approval_requested', 'con control dual, ni el admin revierte directo: pide aprobación');
select throws_like(format($$select lending_api.decide_approval(%L, gen_random_uuid(), %L, true)$$, (select id from _a), (select (r ->> 'approval_id')::uuid from _x where k = 'req6')), 'LND016%', 'quien pidió no puede aprobar su propia reversa');
select tests.login('e0000000-0000-0000-0000-000000000010');
select throws_like(format($$select lending_api.decide_approval(%L, gen_random_uuid(), %L, false)$$, (select id from _a), (select (r ->> 'approval_id')::uuid from _x where k = 'req6')), 'LND%', 'rechazar exige motivo');
select lives_ok(format($$select lending_api.decide_approval(%L, gen_random_uuid(), %L, false, 'No procede')$$, (select id from _a), (select (r ->> 'approval_id')::uuid from _x where k = 'req6')), 'otro admin puede rechazar con motivo');
select is((select count(*)::int from lending_api.v_payments where loan_id = (select id from _ld where k = 'r6') and is_reversed), 0, 'rechazada: el pago sigue vigente');
select tests.login('e0000000-0000-0000-0000-00000000000b');
insert into _x select 'req6b', lending_api.request_payment_reversal((select id from _a), gen_random_uuid(), (select (r ->> 'payment_id')::uuid from _x where k = 'p6'), 'Segunda solicitud');
select tests.login('e0000000-0000-0000-0000-000000000010');
select lending_api.decide_approval((select id from _a), gen_random_uuid(), (select (r ->> 'approval_id')::uuid from _x where k = 'req6b'), true);
select is((select count(*)::int from lending_api.v_payments where loan_id = (select id from _ld where k = 'r6') and is_reversed), 1, 'aprobada por otro: el pago queda revertido');
select tests.login('e0000000-0000-0000-0000-00000000000a');
select lending_api.update_organization_settings((select id from _a), gen_random_uuid(), '{"dual_control": false}'::jsonb);

-- ---------------------------------------------------------------- roles y aislamiento
select tests.login('e0000000-0000-0000-0000-00000000000b');
insert into _x select 'p7', tests.pay((select id from _a), (select id from _ld where k = 'r7'), 150, (select d from _t));
select tests.login('e0000000-0000-0000-0000-00000000000e');
select throws_like(format($$select lending_api.request_payment_reversal(%L, gen_random_uuid(), %L, 'auditor')$$, (select id from _a), (select (r ->> 'payment_id')::uuid from _x where k = 'p7')), 'LND003%', 'el auditor no revierte');
select tests.login('e0000000-0000-0000-0000-00000000000f');
select throws_like(format($$select lending_api.request_payment_reversal(%L, gen_random_uuid(), %L, 'otra org')$$, (select id from _b), (select (r ->> 'payment_id')::uuid from _x where k = 'p7')), 'LND006%', 'otra organización no ve el pago');
select is((select count(*)::int from lending_api.v_payments), 0, 'ni lo lista');
select tests.anon();
select throws_ok(format($$select lending_api.request_payment_reversal(%L, gen_random_uuid(), %L, 'anon')$$, (select id from _a), (select (r ->> 'payment_id')::uuid from _x where k = 'p7')), '42501', null, 'anon no puede');
select tests.logout();
select * from finish();
rollback;
