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
select plan(53);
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
select tests.wk('m1', -40, 10, 'wkm');
select tests.wk('m2', -4, 10, 'wkm');
select tests.wk('m3', -3, 10, 'wkm');
select tests.wk('n1', -40, 10, 'wk');
select tests.wk('m4', -40, 10, 'wkm', 'c2');
select tests.wk('m5', -40, 10, 'wkm', 'c2');
select tests.logout();
create temp table _x (k text primary key, r jsonb);
grant all on _x to anon, authenticated;
create function tests.pen(p_loan text, p_as_of date default null) returns jsonb language sql as $$
  select tests.pos((select id from _a), (select id from _ld where k = p_loan), p_as_of) $$;
grant execute on function tests.pen(text, date) to anon, authenticated;

-- ---------------------------------------------------------------- apagada por defecto
select tests.login('e0000000-0000-0000-0000-00000000000b');
select is(tests.pen('m1') ->> 'penalty_due', '0.00', 'con el interruptor apagado no hay mora aunque el contrato la tenga');
select is((tests.pen('m1') #>> '{late_clause,in_contract}') || '|' || (tests.pen('m1') #>> '{late_clause,org_switch_on}') || '|' || (tests.pen('m1') #>> '{late_clause,charged}'), 'true|false|false', 'la posición explica: cláusula en contrato, interruptor apagado, no se cobra');
select is((select (r ->> 'overdue_penalty') from (select tests.pen('m1') r) z), '0.00', 'mora vencida 0.00');

-- ---------------------------------------------------------------- set_late_interest: permisos
select throws_like(format($$select lending_api.set_late_interest(%L, gen_random_uuid(), true, 'x')$$, (select id from _a)), 'LND003%', 'un admin no activa la mora (solo el dueño)');
select tests.login('e0000000-0000-0000-0000-00000000000c');
select throws_like(format($$select lending_api.set_late_interest(%L, gen_random_uuid(), true, 'x')$$, (select id from _a)), 'LND003%', 'un asesor tampoco');
select tests.login('e0000000-0000-0000-0000-00000000000a', 'aal1');
select throws_like(format($$select lending_api.set_late_interest(%L, gen_random_uuid(), true, 'Aprobado por la junta')$$, (select id from _a)), 'LND004%', 'exige verificación en dos pasos');
select tests.login('e0000000-0000-0000-0000-00000000000a');
select throws_like(format($$select lending_api.set_late_interest(%L, gen_random_uuid(), true, null)$$, (select id from _a)), 'LND%', 'exige motivo');
select throws_like(format($$select lending_api.set_late_interest(%L, gen_random_uuid(), null, 'x')$$, (select id from _a)), 'LND006%', 'exige indicar activar o desactivar');
select throws_like(format($$select lending_api.set_late_interest(%L, gen_random_uuid(), false, 'ya está apagado')$$, (select id from _a)), 'LND006%', 'apagar lo ya apagado se rechaza');
select tests.anon();
select throws_ok(format($$select lending_api.set_late_interest(%L, gen_random_uuid(), true, 'anon')$$, (select id from _a)), '42501', null, 'anon no puede');

-- ---------------------------------------------------------------- activar
select tests.login('e0000000-0000-0000-0000-00000000000a');
insert into _x select 'on1', lending_api.set_late_interest((select id from _a), '99999999-0000-0000-0000-0000000000b1', true, 'Aprobado en acta 12');
select is((select r ->> 'late_interest_enabled' || '|' || (r ->> 'late_interest_enabled_on') from _x where k = 'on1'), 'true|' || (select d from _t), 'activada hoy: guarda la fecha de activación');
insert into _x select 'on1b', lending_api.set_late_interest((select id from _a), '99999999-0000-0000-0000-0000000000b1', true, 'Aprobado en acta 12');
select is((select r ->> 'replayed' from _x where k = 'on1b'), 'true', 'idempotente con la misma llave');
select throws_like(format($$select lending_api.set_late_interest(%L, gen_random_uuid(), true, 'otra vez')$$, (select id from _a)), 'LND006%ya está activado%', 'activar lo ya activo se rechaza');
select ok(exists (select 1 from lending.audit_log where action = 'set_late_interest'), 'queda en la bitácora');
select tests.login('e0000000-0000-0000-0000-00000000000b');
select is(tests.pen('m1') ->> 'penalty_due', '0.00', 'el día de la activación no hay mora: no se cobran días anteriores');
select is((tests.pen('m1') #>> '{late_clause,charged}'), 'true', 'pero la cláusula ya se está cobrando');
select is(tests.pen('m1', (select d from _t) - 3) ->> 'penalty_due', '0.00', 'una fecha anterior a la activación no genera mora');

-- ---------------------------------------------------------------- simulamos que se activó hace 20 días
select tests.logout();
update lending.organizations set settings = settings || jsonb_build_object('late_interest_enabled_on', ((select d from _t) - 20)::text) where id = (select id from _a);
select tests.login('e0000000-0000-0000-0000-00000000000b');
select is((select string_agg(e ->> 'number' || ':' || (e ->> 'accrued'), ';' order by (e ->> 'number')::int) from jsonb_array_elements(tests.pen('m1') -> 'penalty_detail') e),
  (select string_agg(number || ':' || to_char(round(principal_due * 0.10 / 365 * (case when due_date < (select d from _t) - 20 then 20 else (select d from _t) - due_date end), 2), 'FM9990.00'), ';' order by number)
     from lending.loan_installments where loan_id = (select id from _ld where k = 'm1') and not superseded and due_date < (select d from _t) - 3),
  'mora por cuota = capital vencido x 10% / 365 x días desde el mayor entre vencimiento y activación');
select is(tests.pen('m1') ->> 'penalty_due', (select to_char(sum(round(principal_due * 0.10 / 365 * (case when due_date < (select d from _t) - 20 then 20 else (select d from _t) - due_date end), 2)), 'FM9990.00')
     from lending.loan_installments where loan_id = (select id from _ld where k = 'm1') and not superseded and due_date < (select d from _t) - 3), 'total de mora');
select is(tests.pen('m2') ->> 'penalty_due', to_char(round((select principal_due from lending.loan_installments where loan_id = (select id from _ld where k = 'm2') and number = 1) * 0.10 / 365 * 4, 2), 'FM9990.00'),
  'cuota 4 días vencida (gracia 3): mora desde el vencimiento (4 días)');
select is(tests.pen('m3') ->> 'penalty_due', '0.00', 'cuota con 3 días de atraso (= gracia): sin mora');
select is(tests.pen('m3', (select d from _t) + 1) ->> 'penalty_due', to_char(round((select principal_due from lending.loan_installments where loan_id = (select id from _ld where k = 'm3') and number = 1) * 0.10 / 365 * 4, 2), 'FM9990.00'),
  'un día después supera la gracia y se cobran los 4 días');
select is(tests.pen('n1') ->> 'penalty_due', '0.00', 'préstamo cuyo contrato no tiene cláusula: nunca cobra mora');
select is((tests.pen('n1') #>> '{late_clause,in_contract}') || '|' || (tests.pen('n1') #>> '{late_clause,charged}'), 'false|false', 'y la posición lo dice');
select is((select (tests.pen('m1') ->> 'overdue_penalty')) , tests.pen('m1') ->> 'penalty_due', 'mora vencida = mora pendiente');
select ok((tests.pen('m1') ->> 'overdue_total')::numeric >= (tests.pen('m1') ->> 'penalty_due')::numeric + (tests.pen('m1') ->> 'overdue_principal')::numeric, 'lo exigible incluye la mora');
select is((select v.principal_outstanding::text from lending_api.v_loans v where v.id = (select id from _ld where k = 'm1')), tests.pen('m1') ->> 'principal_outstanding', 'v_loans = loan_position (saldo de capital)');
select is((select balance_due from lending_api.v_installments where loan_id = (select id from _ld where k = 'm1') and number = 1), 103.85, 'v_installments: la cuota (la mora se informa aparte en loan_position)');

-- ---------------------------------------------------------------- el pago cubre primero la mora
insert into _x select 'pv', tests.prev((select id from _a), (select id from _ld where k = 'm1'), 20, (select d from _t));
select is((select (e ->> 'component') || ':' || (e ->> 'number') from jsonb_array_elements((select r -> 'allocations' from _x where k = 'pv')) e limit 1), 'penalty:1', 'la mora de la cuota más vieja es lo primero que se cubre');
select is((select r #>> '{totals,penalty}' from _x where k = 'pv'), (select (e ->> 'accrued') from jsonb_array_elements(tests.pen('m1') -> 'penalty_detail') e where e ->> 'number' = '1'), 'y se cubre completa');
insert into _x select 'pp', tests.pay((select id from _a), (select id from _ld where k = 'm1'), 20, (select d from _t));
select tests.logout();
select is((select l.credit from lending.journal_lines l join lending.accounts a on a.id = l.account_id where l.entry_id = (select (r ->> 'entry_id')::uuid from _x where k = 'pp') and a.code = '4300'),
  (select (r #>> '{totals,penalty}')::numeric from _x where k = 'pv'), 'asiento: Cr 4300 por la mora cobrada');
select tests.login('e0000000-0000-0000-0000-00000000000b');
select is((tests.pen('m1') ->> 'penalty_due')::numeric, (select sum(round(principal_due * 0.10 / 365 * (case when due_date < (select d from _t) - 20 then 20 else (select d from _t) - due_date end), 2))
     from lending.loan_installments where loan_id = (select id from _ld where k = 'm1') and not superseded and due_date < (select d from _t) - 3) - (select (r #>> '{totals,penalty}')::numeric from _x where k = 'pv'),
  'la mora pendiente baja en lo cobrado');

-- ---------------------------------------------------------------- la base es el capital día a día
select tests.logout();
-- m4: un pago de capital con fecha pasada reduce la base desde ese día
select tests.login('e0000000-0000-0000-0000-00000000000b');
insert into _x select 'm4pay', tests.pay((select id from _a), (select id from _ld where k = 'm4'), 103.85, (select d from _t) - 10);
select tests.logout();
select ok((select sum(a.amount) from lending.payment_allocations a where a.payment_id = (select (r ->> 'payment_id')::uuid from _x where k = 'm4pay') and a.component = 'penalty') > 0, 'pago con fecha pasada: cubre primero la mora devengada a esa fecha');
select tests.login('e0000000-0000-0000-0000-00000000000b');
select is((select (e ->> 'accrued')::numeric from jsonb_array_elements(tests.pen('m4') -> 'penalty_detail') e where e ->> 'number' = '2'),
  (select round(principal_due * 0.10 / 365 * 20, 2) from lending.loan_installments where loan_id = (select id from _ld where k = 'm4') and number = 2 and not superseded), 'la cuota 2 (sin pagos) acumula completa: 20 días desde la activación');
select ok((select (e ->> 'accrued')::numeric from jsonb_array_elements(tests.pen('m4') -> 'penalty_detail') e where e ->> 'number' = '1')
          < (select round(principal_due * 0.10 / 365 * 20, 2) from lending.loan_installments where loan_id = (select id from _ld where k = 'm4') and number = 1 and not superseded),
  'la cuota 1 acumula menos: su base de capital bajó desde la fecha del pago');

-- ---------------------------------------------------------------- condonar
select is((select r from (select tests.pen('m5') -> 'penalty_detail' r) z) is not null, true, 'm5 con mora pendiente');
select throws_like(format($$select lending_api.waive_penalty(%L, gen_random_uuid(), %L, 0.10, 'x')$$, (select id from _a), (select id from _ld where k = 'm5')), 'LND003%', 'un admin no condona (solo el dueño)');
select tests.login('e0000000-0000-0000-0000-00000000000a');
select throws_like(format($$select lending_api.waive_penalty(%L, gen_random_uuid(), %L, 0.10, null)$$, (select id from _a), (select id from _ld where k = 'm5')), 'LND%', 'condonar exige motivo');
select throws_like(format($$select lending_api.waive_penalty(%L, gen_random_uuid(), %L, 9999, 'mucho')$$, (select id from _a), (select id from _ld where k = 'm5')), 'LND006%no se puede condonar más%', 'no se condona más de lo pendiente');
select throws_like(format($$select lending_api.waive_penalty(%L, gen_random_uuid(), %L, 0, 'cero')$$, (select id from _a), (select id from _ld where k = 'm5')), 'LND006%', 'el monto debe ser mayor que cero');
select throws_like(format($$select lending_api.waive_penalty(%L, gen_random_uuid(), %L, 1, 'sin mora')$$, (select id from _a), (select id from _ld where k = 'n1')), 'LND006%', 'préstamo sin mora pendiente: se rechaza');
create temp table _w as select tests.pen('m5') ->> 'penalty_due' as before_due;
grant select on _w to anon, authenticated;
create temp table _je as select (select count(*) from lending.journal_entries where org_id = (select id from _a)) as n;
grant select on _je to anon, authenticated;
insert into _x select 'w1', lending_api.waive_penalty((select id from _a), '99999999-0000-0000-0000-0000000000c1', (select id from _ld where k = 'm5'), 0.10, 'Cliente en dificultad');
select is((select r ->> 'waived' from _x where k = 'w1'), '0.10', 'condona 0.10');
select is((tests.pen('m5') ->> 'penalty_due')::numeric, (select before_due::numeric from _w) - 0.10, 'la mora pendiente baja 0.10');
select tests.logout();
select is((select count(*) from lending.journal_entries where org_id = (select id from _a)), (select n from _je), 'condonar no genera asiento contable');
select ok((select count(*) from lending.penalty_waivers where loan_id = (select id from _ld where k = 'm5')) >= 1, 'queda registrada por cuota en penalty_waivers');
select is((select reason from lending.penalty_waivers where loan_id = (select id from _ld where k = 'm5') limit 1), 'Cliente en dificultad', 'con su motivo');
select throws_like($$update lending.penalty_waivers set amount = 1$$, 'LND012%', 'las condonaciones son de solo anexado');
select tests.login('e0000000-0000-0000-0000-00000000000a');
insert into _x select 'w2', lending_api.waive_penalty((select id from _a), gen_random_uuid(), (select id from _ld where k = 'm5'), (tests.pen('m5') ->> 'penalty_due')::numeric, 'Condonación total');
select is(tests.pen('m5') ->> 'penalty_due', '0.00', 'condonada toda la mora: queda en 0.00');
select is(tests.pen('m5') ->> 'payoff_amount', (select to_char(((tests.pen('m5') ->> 'principal_outstanding')::numeric + (tests.pen('m5') ->> 'overdue_interest')::numeric + (tests.pen('m5') ->> 'accrued_interest_current_period')::numeric), 'FM9990.00')), 'la liquidación = capital + intereses, sin mora');

-- ---------------------------------------------------------------- la liquidación incluye la mora; apagar la quita
select tests.login('e0000000-0000-0000-0000-00000000000b');
create temp table _pay_on as select tests.pen('m1') ->> 'payoff_amount' as v, tests.pen('m1') ->> 'penalty_due' as pen;
grant select on _pay_on to anon, authenticated;
select ok((select pen::numeric > 0 from _pay_on), 'm1 tiene mora pendiente');
select tests.login('e0000000-0000-0000-0000-00000000000a');
insert into _x select 'off1', lending_api.set_late_interest((select id from _a), gen_random_uuid(), false, 'Revertido por la junta');
select is((select r ->> 'late_interest_enabled_on' from _x where k = 'off1'), null, 'apagada: sin fecha de activación');
select is(tests.pen('m1') ->> 'penalty_due', '0.00', 'apagada: la mora vuelve a 0');
select is((tests.pen('m1') ->> 'payoff_amount')::numeric, (select v::numeric - pen::numeric from _pay_on), 'y la liquidación baja exactamente la mora');
select * from finish();
rollback;
