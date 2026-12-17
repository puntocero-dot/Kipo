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
select plan(59);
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
select tests.wk('rt', -10);
select tests.wk('ri', -10);
select tests.wk('gm', -10, 10, 'gm');
select tests.wk('fl', -10, 10, 'fl');
select tests.wk('cap', -10);
select tests.wk('seq', -10);
select tests.wk('adv', -10);
select tests.wk('idem', -10);
select tests.logout();
create temp table _cash0 as select lending.balance_as_of((select id from _a), '1100', null, null, 1) as v;
grant select on _cash0 to anon, authenticated;

-- ---------------------------------------------------------------- reducir plazo
select tests.login('e0000000-0000-0000-0000-00000000000b');
create temp table _x (k text primary key, r jsonb);
grant select on _x to anon, authenticated;
insert into _x select 'rt_prev', tests.prev((select id from _a), (select id from _ld where k = 'rt'), 400, (select d from _t), 'prepayment', 'reduce_term');
select is((select r ->> 'ok' from _x where k = 'rt_prev'), 'true', 'abono 400 (reducir plazo): vista previa ok');
select is((select r ->> 'to_due' from _x where k = 'rt_prev') || '|' || (select r ->> 'to_capital' from _x where k = 'rt_prev'), '207.70|192.30',
  '5a: primero lo vencido (207.70) y el resto (192.30) va a capital');
select is(tests.alloc_text((select r from _x where k = 'rt_prev')), '1:interest:6.92;1:principal:96.93;2:interest:6.25;2:principal:97.60;K:principal:192.30',
  'asignaciones: cuotas vencidas completas y el resto a capital sin cuota');
select is((select r #>> '{totals,interest}' from _x where k = 'rt_prev') || '|' || (select r #>> '{totals,penalty}' from _x where k = 'rt_prev') || '|' || (select r #>> '{totals,fee}' from _x where k = 'rt_prev'),
  '13.17|0.00|0.00', '5b: en el abono no se cobra interés del período corriente, ni mora, ni penalidad');
select is((select r ->> 'principal_after' from _x where k = 'rt_prev'), '613.17', 'capital después: 1000 - 386.83');
select is((select (r #>> '{new_schedule,interest_split,accrued_old_balance}')::numeric + (r #>> '{new_schedule,interest_split,on_new_balance}')::numeric
           from _x where k = 'rt_prev'), (select (r #>> '{new_schedule,installments,0,interest}')::numeric from _x where k = 'rt_prev'),
  'interés de la primera cuota nueva = devengado con saldo viejo + días restantes con saldo nuevo');
select is((select (r #>> '{new_schedule,interest_split,on_new_balance}')::numeric from _x where k = 'rt_prev'), round(613.17 * 0.36 / 52 * 4 / 7, 2),
  'el reparto por días usa 4 de 7 días con el saldo nuevo');
select is((select (r #>> '{new_schedule,interest_split,accrued_old_balance}')::numeric from _x where k = 'rt_prev'), round(805.47 * 0.36 / 52 * 3 / 7, 2),
  'y 3 de 7 días con el saldo anterior');
select is((select sum((e ->> 'principal')::numeric) from _x, jsonb_array_elements(r -> 'new_schedule' -> 'installments') e where k = 'rt_prev'), 613.17,
  'el capital del plan nuevo suma exactamente el saldo');
select ok((select (r #>> '{new_schedule,installments_after}')::int < (r #>> '{new_schedule,installments_before}')::int from _x where k = 'rt_prev'), 'reducir plazo: quedan menos cuotas');
select is((select r #>> '{new_schedule,first_payment_after}' from _x where k = 'rt_prev'), '103.85', 'la cuota se mantiene');
select is(tests.pos((select id from _a), (select id from _ld where k = 'rt')) ->> 'principal_outstanding', '1000.00', 'la vista previa no cambió nada');
insert into _x select 'rt_pay', tests.pay((select id from _a), (select id from _ld where k = 'rt'), 400, (select d from _t), 'prepayment', 'reduce_term');
select is((select r ->> 'kind' from _x where k = 'rt_pay'), 'prepayment', 'se registra como abono a capital');
select is(tests.saved_alloc_text((select (r ->> 'payment_id')::uuid from _x where k = 'rt_pay')), tests.alloc_text((select r from _x where k = 'rt_prev')),
  'lo escrito = la vista previa, al centavo');
select is((select r #> '{new_schedule,installments}' from _x where k = 'rt_pay'), (select r #> '{new_schedule,installments}' from _x where k = 'rt_prev'), 'plan nuevo escrito = vista previa');
select tests.logout();
select is((select string_agg(a.code || ':' || l.debit || '/' || l.credit, ' ' order by a.code) from lending.journal_lines l join lending.accounts a on a.id = l.account_id
            where l.entry_id = (select (r ->> 'entry_id')::uuid from _x where k = 'rt_pay')),
  '1100:400.00/0.00 1200:0.00/386.83 4100:0.00/13.17', 'asiento: Dr 1100 400 / Cr 1200 386.83 / Cr 4100 13.17');
select is((select version::text || '|' || reason || '|' || starts_after_installment from lending.loan_schedules where loan_id = (select id from _ld where k = 'rt') order by version desc limit 1),
  '2|prepayment_reduce_term|2', 'nueva versión del plan desde la cuota siguiente');
select is((select count(*)::int from lending.loan_installments where loan_id = (select id from _ld where k = 'rt') and superseded), 8, 'las 8 cuotas futuras viejas quedan "superseded"');
select is((select count(*)::int from lending.loan_installments where loan_id = (select id from _ld where k = 'rt') and not superseded), 9, 'y quedan vigentes 2 pagadas + 7 nuevas');
select is((select sum(principal_due) from lending.loan_installments where loan_id = (select id from _ld where k = 'rt') and not superseded and number >= 3), 613.17,
  'capital de las cuotas nuevas = saldo');
select is((select max(number) from lending.loan_installments where loan_id = (select id from _ld where k = 'rt') and not superseded), 9, 'termina en la cuota 9');
select is(tests.ledger_loan_balance((select id from _ld where k = 'rt')), 613.17, 'libro: saldo del préstamo = 613.17');
select tests.login('e0000000-0000-0000-0000-00000000000b');
select is(tests.pos((select id from _a), (select id from _ld where k = 'rt')) ->> 'payoff_amount', '615.56', 'liquidación inmediata después del abono: 613.17 + 2.39 devengado');
select is((select principal_outstanding::text from lending_api.v_loans where id = (select id from _ld where k = 'rt')), tests.pos((select id from _a), (select id from _ld where k = 'rt')) ->> 'principal_outstanding',
  'v_loans = loan_position después del abono');
select is((select count(*) filter (where status <> 'superseded')::int || '|' || count(*) filter (where status = 'superseded')::int from lending_api.v_installments where loan_id = (select id from _ld where k = 'rt')), '9|8',
  'v_installments: 9 cuotas vigentes y las 8 anteriores marcadas "superseded" (historia)');

-- segundo abono el mismo día: la continuidad del devengado
insert into _x select 'rt_prev2', tests.prev((select id from _a), (select id from _ld where k = 'rt'), 100, (select d from _t), 'prepayment', 'reduce_term');
select is((select r ->> 'to_due' from _x where k = 'rt_prev2'), '0.00', 'segundo abono: ya no hay nada vencido, todo va a capital');
insert into _x select 'rt_pay2', tests.pay((select id from _a), (select id from _ld where k = 'rt'), 100, (select d from _t), 'prepayment', 'reduce_term');
select is(tests.pos((select id from _a), (select id from _ld where k = 'rt')) ->> 'payoff_amount', '515.56', 'segundo abono: la liquidación baja exactamente 100 (el devengado no se reinicia)');
select is(tests.pos((select id from _a), (select id from _ld where k = 'rt')) ->> 'principal_outstanding', '513.17', 'capital 513.17');
select is((select sum(principal_due) from lending.loan_installments where loan_id = (select id from _ld where k = 'rt') and not superseded and number >= 3), 513.17,
  'el plan de la versión 3 suma el saldo nuevo');
select is((select max(version) from lending.loan_schedules where loan_id = (select id from _ld where k = 'rt')), 3, 'versión 3 del plan');

-- ---------------------------------------------------------------- reducir cuota
insert into _x select 'ri_prev', tests.prev((select id from _a), (select id from _ld where k = 'ri'), 400, (select d from _t), 'prepayment', 'reduce_installment');
select is((select r #>> '{new_schedule,first_payment_after}' from _x where k = 'ri_prev'), '79.13', 'reducir cuota: cuota nueva 79.13 (antes 103.85)');
select is((select r #>> '{new_schedule,last_due_after}' from _x where k = 'ri_prev'), (select r #>> '{new_schedule,last_due_before}' from _x where k = 'ri_prev'), 'el plazo (fecha final) no cambia');
select is((select r #>> '{new_schedule,installments_after}' from _x where k = 'ri_prev'), '8', 'mismo número de cuotas');
select is((select sum((e ->> 'principal')::numeric) from _x, jsonb_array_elements(r -> 'new_schedule' -> 'installments') e where k = 'ri_prev'), 613.17, 'el capital del plan nuevo suma el saldo');
select is((select r #>> '{new_schedule,interest_split,interest_first_installment}' from _x where k = 'ri_prev'), '4.82', 'misma división por días del interés de la primera cuota');
insert into _x select 'ri_pay', tests.pay((select id from _a), (select id from _ld where k = 'ri'), 400, (select d from _t), 'prepayment', 'reduce_installment');
select is((select r #>> '{next_installment,amount}' from _x where k = 'ri_pay'), '79.13', 'la próxima cuota queda en 79.13');
select is((select version::text || '|' || reason from lending.loan_schedules where loan_id = (select id from _ld where k = 'ri') order by version desc limit 1), '2|prepayment_reduce_installment', 'razón: reduce_installment');

-- ---------------------------------------------------------------- alemán y flat
insert into _x select 'gm_pay', tests.pay((select id from _a), (select id from _ld where k = 'gm'), 400, (select d from _t), 'prepayment', 'reduce_term');
select is((select sum(principal_due) from lending.loan_installments where loan_id = (select id from _ld where k = 'gm') and not superseded and number >= 3),
  (select (r ->> 'principal_after')::numeric from _x where k = 'gm_pay'), 'alemán: el capital del plan nuevo suma el saldo');
select is((select count(distinct principal_due)::int from lending.loan_installments where loan_id = (select id from _ld where k = 'gm') and not superseded and number >= 3
            and number < (select max(number) from lending.loan_installments where loan_id = (select id from _ld where k = 'gm') and not superseded)), 1,
  'alemán: el capital por cuota se mantiene constante (la última absorbe el residuo)');
insert into _x select 'fl_pay', tests.pay((select id from _a), (select id from _ld where k = 'fl'), 400, (select d from _t), 'prepayment', 'reduce_term');
select is((select sum(principal_due) from lending.loan_installments where loan_id = (select id from _ld where k = 'fl') and not superseded and number >= 3),
  (select (r ->> 'principal_after')::numeric from _x where k = 'fl_pay'), 'flat: el capital del plan nuevo suma el saldo');
select is((select interest_due from lending.loan_installments where loan_id = (select id from _ld where k = 'fl') and not superseded and number = 4),
  round((select (r ->> 'principal_after')::numeric from _x where k = 'fl_pay') * 0.24 / 52, 2), 'flat: el interés se recalcula sobre el saldo nuevo (saldo x tasa del período)');
select is(tests.ledger_loan_balance((select id from _ld where k = 'fl')), (select (r ->> 'principal_after')::numeric from _x where k = 'fl_pay'), 'flat: libro = saldo');

-- ---------------------------------------------------------------- un abono >= todo el capital es liquidación
insert into _x select 'cap_prev', tests.prev((select id from _a), (select id from _ld where k = 'cap'), 1015.56, (select d from _t), 'prepayment', 'reduce_term');
select is((select r ->> 'ok' || '|' || (r ->> 'converted_to_payoff') || '|' || (r ->> 'kind') || '|' || (r ->> 'closes_loan') from _x where k = 'cap_prev'), 'true|true|payoff|true',
  'abono por el monto exacto de liquidación: se trata como liquidación');
select is((select r ->> 'ok' from (select tests.prev((select id from _a), (select id from _ld where k = 'cap'), 1015.57, (select d from _t), 'prepayment', 'reduce_term') r) z), 'false', 'abono que pasa de la liquidación se rechaza');
select is((select r ->> 'ok' from (select tests.prev((select id from _a), (select id from _ld where k = 'cap'), 1015.55, (select d from _t), 'prepayment', 'reduce_term') r) z), 'false', 'y uno que cubre el capital pero no la liquidación también');
select throws_like(format($$select tests.pay(%L, %L, 1015.57, %L, 'prepayment', 'reduce_term')$$, (select id from _a), (select id from _ld where k = 'cap'), (select d from _t)), 'LND006%', 'registrarlo falla con LND006');
select is((select r ->> 'ok' from (select tests.prev((select id from _a), (select id from _ld where k = 'cap'), 150, (select d from _t), 'prepayment', 'reduce_term') r) z), 'false', 'un abono que no pasa de lo vencido se rechaza (usar Registrar pago)');
select is((select r ->> 'ok' from (select tests.prev((select id from _a), (select id from _ld where k = 'cap'), 207.99, (select d from _t), 'prepayment', 'reduce_term') r) z), 'false', 'el abono mínimo a capital es $1.00');
select is((select r ->> 'ok' from (select tests.prev((select id from _a), (select id from _ld where k = 'cap'), 300, (select d from _t), 'prepayment', null) r) z), 'false', 'sin modo (plazo / cuota) se rechaza');
insert into _x select 'cap_pay', tests.pay((select id from _a), (select id from _ld where k = 'cap'), 1015.56, (select d from _t), 'prepayment', 'reduce_term');
select is((select status || '|' || closed_on from lending.loans where id = (select id from _ld where k = 'cap')), 'paid_off|' || (select d from _t), 'el préstamo queda liquidado con fecha de cierre');
select is(tests.ledger_loan_balance((select id from _ld where k = 'cap')), 0.00, 'libro: saldo 0');

-- ---------------------------------------------------------------- abono sobre un préstamo con adelanto previo
insert into _x select 'adv_pay0', tests.pay((select id from _a), (select id from _ld where k = 'adv'), 250, (select d from _t));
select is((select r -> 'next_installment' ->> 'number' from _x where k = 'adv_pay0'), '3', 'pago de 250 cubre lo vencido (207.70) y adelanta a la cuota 3');
select is((select r ->> 'ok' from (select tests.prev((select id from _a), (select id from _ld where k = 'adv'), 300, (select d from _t), 'prepayment', 'reduce_term') r) z), 'false',
  'abono con una cuota futura ya pagada en parte: se rechaza (liquidar la cuota o liquidar el préstamo)');

-- ---------------------------------------------------------------- idempotencia
insert into _x select 'idem1', tests.pay((select id from _a), (select id from _ld where k = 'idem'), 400, (select d from _t), 'prepayment', 'reduce_term', '99999999-0000-0000-0000-000000000001');
insert into _x select 'idem2', tests.pay((select id from _a), (select id from _ld where k = 'idem'), 400, (select d from _t), 'prepayment', 'reduce_term', '99999999-0000-0000-0000-000000000001');
select is((select r ->> 'replayed' from _x where k = 'idem2'), 'true', 'misma llave: se devuelve el resultado anterior');
select is((select count(*)::int from lending.payments where loan_id = (select id from _ld where k = 'idem')), 1, 'y solo hay un pago');
select tests.logout();
select is((select count(*)::int from lending.loan_schedules where loan_id = (select id from _ld where k = 'idem')), 2, 'y una sola versión nueva del plan');

-- ---------------------------------------------------------------- permisos
select tests.login('e0000000-0000-0000-0000-00000000000e');
select throws_like(format($$select tests.pay(%L, %L, 10, %L, 'prepayment', 'reduce_term')$$, (select id from _a), (select id from _ld where k = 'seq'), (select d from _t)), 'LND003%', 'el auditor no registra abonos');
select tests.login('e0000000-0000-0000-0000-00000000000f');
select throws_like(format($$select tests.prev(%L, %L, 300, %L, 'prepayment', 'reduce_term')$$, (select id from _a), (select id from _ld where k = 'seq'), (select d from _t)), 'LND%', 'otra organización no ve el préstamo');
select tests.anon();
select throws_ok(format($$select lending_api.record_payment(%L, gen_random_uuid(), %L, 10, %L, 'cash', null, 'prepayment', 'reduce_term')$$, (select id from _a), (select id from _ld where k = 'seq'), (select d from _t)), '42501', null, 'anon no puede abonar');
select tests.logout();

select * from finish();
rollback;
