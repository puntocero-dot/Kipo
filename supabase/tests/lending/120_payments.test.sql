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
select plan(122);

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
select tests.wk('part', -10);
select tests.wk('exact', -10);
select tests.wk('exc', -10);
select tests.wk('multi', -30);
select tests.wk('pf', -10);
select tests.wk('last', -7, 2);
select tests.wk('gen', -10);
select tests.wk('fresh', 7);           -- al día: la cuota 1 vence en 7 días
insert into _ld select 'draft', (lending_api.create_loan((select id from _a), gen_random_uuid(), (select id from _cl where k = 'c1'), (select id from _pl where k = 'wk'),
  jsonb_build_object('principal', '500', 'term_count', 4, 'first_due_date', ((select d from _t) + 7)::text)) ->> 'loan_id')::uuid;
select tests.logout();
create temp table _cash0 as select lending.balance_as_of((select id from _a), '1100', null, null, 1) as v;
grant select on _cash0 to anon, authenticated;

-- ---------------------------------------------------------------- cascada: pago parcial
select tests.login('e0000000-0000-0000-0000-00000000000d');   -- cajero
create temp table _pp as select tests.prev((select id from _a), (select id from _ld where k = 'part'), 150, (select d from _t)) as r;
grant select on _pp to anon, authenticated;
select is((select r ->> 'ok' from _pp), 'true', 'vista previa de un pago parcial: ok');
select is(tests.alloc_text((select r from _pp)), '1:interest:6.92;1:principal:96.93;2:interest:6.25;2:principal:39.90',
  'cascada parcial: de la cuota más antigua a la nueva; en cada cuota interés antes que capital');
select is((select r #>> '{totals,interest}' from _pp) || '|' || (select r #>> '{totals,principal}' from _pp), '13.17|136.83', 'totales por componente');
select is((select r ->> 'principal_after' from _pp), '863.17', 'saldo de capital resultante en la vista previa');
select is((select r ->> 'to_due' from _pp), '150.00', 'todo el pago cubre lo exigible');
select is((select count(*)::int from lending.payments), 0, 'la vista previa no escribe nada');
create temp table _p1 as select tests.pay((select id from _a), (select id from _ld where k = 'part'), 150, (select d from _t)) as r;
grant select on _p1 to anon, authenticated;
select tests.logout();
select is((select r ->> 'code' from _p1), 'RC-000001', 'el cajero registra el pago: recibo RC-000001');
select is(tests.saved_alloc_text((select (r ->> 'payment_id')::uuid from _p1)), tests.alloc_text((select r from _pp)),
  'lo escrito = la vista previa, al centavo (asignaciones por cuota y componente)');
select is((select sum(amount) from lending.payment_allocations where payment_id = (select (r ->> 'payment_id')::uuid from _p1)), 150.00, 'las asignaciones suman el pago');
select is((select r ->> 'principal_after' from _p1), '863.17', 'principal_after del pago = vista previa');
select is((select r -> 'next_installment' ->> 'number' from _p1), '2', 'la próxima cuota es la 2 (parcial)');
select is((select r -> 'next_installment' ->> 'amount' from _p1), '57.70', 'y le faltan 57.70');
select is((select count(*)::int from lending.journal_lines l where l.entry_id = (select (r ->> 'entry_id')::uuid from _p1)), 3, 'asiento de 3 líneas (caja, cartera, intereses)');
select is((select string_agg(a.code || ':' || l.debit || '/' || l.credit, ' ' order by a.code) from lending.journal_lines l join lending.accounts a on a.id = l.account_id
            where l.entry_id = (select (r ->> 'entry_id')::uuid from _p1)),
  '1100:150.00/0.00 1200:0.00/136.83 4100:0.00/13.17', 'asiento: Dr 1100 / Cr 1200 capital / Cr 4100 intereses');
select is((select source_type from lending.journal_entries where id = (select (r ->> 'entry_id')::uuid from _p1)), 'payment', 'asiento de origen "payment"');
select is(lending.balance_as_of((select id from _a), '1100', null, null, 1) - (select v from _cash0), 150.00, 'la caja sube 150.00');
select is(tests.ledger_loan_balance((select id from _ld where k = 'part')), 863.17, 'saldo del préstamo en el libro = capital - cobrado (invariante 5.3)');
select is((select kind || '|' || method || '|' || value_date from lending.payments where id = (select (r ->> 'payment_id')::uuid from _p1)), 'installment|cash|' || (select d from _t), 'datos del pago');
select is((select snapshot ->> 'principal_outstanding' from lending.payments where id = (select (r ->> 'payment_id')::uuid from _p1)), '863.17', 'el recibo guarda el saldo nuevo (snapshot)');

-- ---------------------------------------------------------------- cascada: pago exacto y excedente
select tests.login('e0000000-0000-0000-0000-00000000000b');
create temp table _pe as select tests.prev((select id from _a), (select id from _ld where k = 'exact'), 207.70, (select d from _t)) as r;
create temp table _pex as select tests.pay((select id from _a), (select id from _ld where k = 'exact'), 207.70, (select d from _t)) as r;
select tests.logout();
select is(tests.alloc_text((select r from _pex)), '1:interest:6.92;1:principal:96.93;2:interest:6.25;2:principal:97.60', 'pago exacto: cubre las dos cuotas vencidas');
select is(tests.saved_alloc_text((select (r ->> 'payment_id')::uuid from _pex)), tests.alloc_text((select r from _pe)), 'pago exacto: escrito = vista previa');
select is((select status from lending_api.v_installments where loan_id = (select id from _ld where k = 'exact') and number = 2), 'paid', 'la cuota 2 queda pagada');
select is((select r -> 'next_installment' ->> 'number' from _pex), '3', 'la próxima cuota es la 3');
select is((select days_past_due from lending_api.v_loans where id = (select id from _ld where k = 'exact')), 0, 'sin atraso después de pagar lo vencido');

select tests.login('e0000000-0000-0000-0000-00000000000c');   -- asesor
create temp table _pxe as select tests.prev((select id from _a), (select id from _ld where k = 'exc'), 400, (select d from _t)) as r;
create temp table _pxw as select tests.pay((select id from _a), (select id from _ld where k = 'exc'), 400, (select d from _t)) as r;
select tests.logout();
select is(tests.alloc_text((select r from _pxw)),
  '1:interest:6.92;1:principal:96.93;2:interest:6.25;2:principal:97.60;3:interest:5.58;3:principal:98.27;4:interest:4.90;4:principal:83.55',
  'excedente: lo que sobra de lo vencido se aplica a las cuotas siguientes en el mismo orden');
select is(tests.saved_alloc_text((select (r ->> 'payment_id')::uuid from _pxw)), tests.alloc_text((select r from _pxe)), 'excedente: escrito = vista previa');
select is((select r ->> 'to_due' from _pxe) || '|' || (select r ->> 'to_advance' from _pxe), '207.70|192.30', 'vista previa separa lo vencido ($207.70) del adelanto ($192.30)');
select is((select status from lending_api.v_installments where loan_id = (select id from _ld where k = 'exc') and number = 3), 'paid', 'la cuota 3 (aún no vence) queda pagada por adelantado');
select is((select status from lending_api.v_installments where loan_id = (select id from _ld where k = 'exc') and number = 4), 'pending', 'la cuota 4 queda parcial y pendiente');
select is((select balance_due from lending_api.v_installments where loan_id = (select id from _ld where k = 'exc') and number = 4), 15.40, 'a la cuota 4 le faltan 15.40');

-- ---------------------------------------------------------------- cascada: varias cuotas vencidas
select tests.login('e0000000-0000-0000-0000-00000000000b');
create temp table _pm as select tests.pay((select id from _a), (select id from _ld where k = 'multi'), 250, (select d from _t)) as r;
select tests.logout();
select is(tests.alloc_text((select r from _pm)),
  '1:interest:6.92;1:principal:96.93;2:interest:6.25;2:principal:97.60;3:interest:5.58;3:principal:36.72',
  'varias vencidas: paga las más antiguas completas y la tercera parcial');
select is((select installments_overdue from lending_api.v_loans where id = (select id from _ld where k = 'multi')), 3, 'quedan 3 cuotas atrasadas (la 3 parcial, la 4 y la 5)');
select is((select days_past_due from lending_api.v_loans where id = (select id from _ld where k = 'multi')), 16, 'el atraso se cuenta desde la cuota impaga más antigua (la 3, 16 días)');

-- ---------------------------------------------------------------- v_loans = loan_position
select tests.login('e0000000-0000-0000-0000-00000000000e');   -- auditor (solo lectura)
select is((select principal_outstanding::text || '|' || installments_overdue || '|' || days_past_due || '|' || next_due_date || '|' || next_amount
           from lending_api.v_loans where id = (select id from _ld where k = 'multi')),
  (select (p ->> 'principal_outstanding') || '|' || (p ->> 'installments_overdue') || '|' || (p ->> 'days_past_due') || '|' || (p -> 'next_installment' ->> 'due_date') || '|' || (p -> 'next_installment' ->> 'amount')
   from (select tests.pos((select id from _a), (select id from _ld where k = 'multi')) p) q),
  'v_loans coincide con loan_position (capital, atrasadas, días, próxima cuota, monto)');
select is((select count(*)::int from lending_api.v_loans v
           where v.status = 'active'
             and v.principal_outstanding <> (tests.pos(v.org_id, v.id) ->> 'principal_outstanding')::numeric), 0, 'v_loans: el saldo de TODOS los préstamos activos = loan_position');
select is((select count(*)::int from lending_api.v_loans v
           where v.status = 'active'
             and (v.installments_overdue <> (tests.pos(v.org_id, v.id) ->> 'installments_overdue')::int
               or v.days_past_due <> (tests.pos(v.org_id, v.id) ->> 'days_past_due')::int)), 0, 'v_loans: atraso de TODOS los préstamos activos = loan_position');
select is((select principal_outstanding from lending_api.v_loan_detail where id = (select id from _ld where k = 'part')), 863.17, 'v_loan_detail: saldo de capital');
select is((select interest_paid_total::text || '|' || principal_paid_total::text || '|' || payments_count from lending_api.v_loan_detail where id = (select id from _ld where k = 'part')), '13.17|136.83|1', 'v_loan_detail: totales cobrados');
select is((select count(*)::int from lending_api.v_payments), 4, 'v_payments lista los 4 pagos');
select is((select count(*)::int from lending_api.v_payment_allocations where payment_id = (select (r ->> 'payment_id')::uuid from _p1)), 4, 'v_payment_allocations: 4 asignaciones del primer pago');
select is((select is_reversed from lending_api.v_payments where id = (select (r ->> 'payment_id')::uuid from _p1)), false, 'v_payments.is_reversed = false');
select tests.logout();

-- ---------------------------------------------------------------- liquidación (6.8)
select tests.login('e0000000-0000-0000-0000-00000000000b');
select is((tests.pos((select id from _a), (select id from _ld where k = 'pf')) ->> 'payoff_amount'), '1015.56', 'liquidación hoy: capital 1 000 + interés vencido 13.17 + devengado 2.39');
select is(tests.prev((select id from _a), (select id from _ld where k = 'pf'), 1015.55, (select d from _t), 'payoff') ->> 'ok', 'false', 'liquidación con un centavo de menos: la vista previa la rechaza');
select throws_like(format($$select tests.pay(%L, %L, 1015.55, %L, 'payoff')$$, (select id from _a), (select id from _ld where k = 'pf'), (select d from _t)), 'LND006%1015.56%', 'record_payment rechaza la liquidación con $1015.55 e indica $1015.56');
select throws_like(format($$select tests.pay(%L, %L, 1015.57, %L, 'payoff')$$, (select id from _a), (select id from _ld where k = 'pf'), (select d from _t)), 'LND006%', 'y con un centavo de más');
select throws_like(format($$select tests.pay(%L, %L, 1015.56, %L, 'installment')$$, (select id from _a), (select id from _ld where k = 'pf'), (select d from _t)), 'LND006%Liquidar%', 'una cuota por el total de la liquidación se rechaza: usa Liquidar (no se cobra interés futuro)');
select throws_like(format($$select tests.pay(%L, %L, 1100, %L, 'installment')$$, (select id from _a), (select id from _ld where k = 'pf'), (select d from _t)), 'LND006%supera%1015.56%', 'un pago por encima de la liquidación se rechaza con un mensaje claro');
create temp table _pfp as select tests.prev((select id from _a), (select id from _ld where k = 'pf'), 1015.56, (select d from _t), 'payoff') as r;
create temp table _pfw as select tests.pay((select id from _a), (select id from _ld where k = 'pf'), 1015.56, (select d from _t), 'payoff') as r;
select tests.logout();
select is(tests.alloc_text((select r from _pfp)),
  '1:interest:6.92;1:principal:96.93;2:interest:6.25;2:principal:97.60;3:interest:2.39;3:principal:98.27;4:principal:98.95;5:principal:99.64;6:principal:100.33;7:principal:101.02;8:principal:101.72;9:principal:102.43;10:principal:103.11',
  'liquidación: lo vencido completo, el interés devengado de la cuota en curso y todo el capital futuro (sin interés futuro)');
select is(tests.saved_alloc_text((select (r ->> 'payment_id')::uuid from _pfw)), tests.alloc_text((select r from _pfp)), 'liquidación: escrito = vista previa');
select is((select status from lending.loans where id = (select id from _ld where k = 'pf')), 'paid_off', 'el préstamo queda liquidado (paid_off)');
select is((select closed_on from lending.loans where id = (select id from _ld where k = 'pf')), (select d from _t), 'closed_on = fecha valor de la liquidación');
select is((select kind from lending.payments where id = (select (r ->> 'payment_id')::uuid from _pfw)), 'payoff', 'pago de tipo liquidación');
select is(tests.ledger_loan_balance((select id from _ld where k = 'pf')), 0.00, 'el saldo del préstamo en el libro es 0');
select is((select string_agg(a.code || ':' || l.debit || '/' || l.credit, ' ' order by a.code) from lending.journal_lines l join lending.accounts a on a.id = l.account_id
            where l.entry_id = (select (r ->> 'entry_id')::uuid from _pfw)),
  '1100:1015.56/0.00 1200:0.00/1000.00 4100:0.00/15.56', 'asiento de liquidación: capital 1 000.00 e intereses 15.56');
select is((select count(*)::int from lending_api.v_installments where loan_id = (select id from _ld where k = 'pf') and status = 'paid'), 10, 'las 10 cuotas se ven pagadas');
select tests.login('e0000000-0000-0000-0000-00000000000e');
select is((tests.pos((select id from _a), (select id from _ld where k = 'pf')) ->> 'payoff_amount') || '|' || (tests.pos((select id from _a), (select id from _ld where k = 'pf')) ->> 'principal_outstanding'), '0.00|0.00', 'loan_position de un préstamo liquidado: no debe nada');
select is((select principal_outstanding::text || '|' || status from lending_api.v_loans where id = (select id from _ld where k = 'pf')), '0.00|paid_off', 'v_loans: liquidado, saldo 0');
select tests.logout();
select tests.login('e0000000-0000-0000-0000-00000000000b');
select throws_like(format($$select tests.pay(%L, %L, 10, %L)$$, (select id from _a), (select id from _ld where k = 'pf'), (select d from _t)), 'LND006%activos%', 'no se registran pagos en un préstamo liquidado');
select tests.logout();

-- el último pago de un préstamo sin cuotas futuras cierra el préstamo como una cuota normal
select tests.login('e0000000-0000-0000-0000-00000000000b');
create temp table _lastp as select (tests.pos((select id from _a), (select id from _ld where k = 'last')) ->> 'payoff_amount')::numeric as v;
grant select on _lastp to anon, authenticated;
select is((select v from _lastp), (select sum(principal_due + interest_due) from lending.loan_installments where loan_id = (select id from _ld where k = 'last')),
  'préstamo de 2 cuotas, ambas exigibles hoy: la liquidación = suma de las cuotas');
select throws_like(format($$select tests.pay(%L, %L, %s, %L, 'payoff')$$, (select id from _a), (select id from _ld where k = 'last'), (select v - 0.01 from _lastp), (select d from _t)),
  'LND006%', 'liquidar con un centavo menos se rechaza');
create temp table _pl2 as select tests.pay((select id from _a), (select id from _ld where k = 'last'), (select v from _lastp), (select d from _t)) as r;
select tests.logout();
select is((select status from lending.loans where id = (select id from _ld where k = 'last')), 'paid_off', 'pagar la última cuota (sin cuotas futuras) con una "cuota" cierra el préstamo');
select is((select (r ->> 'closes_loan')::boolean from _pl2), true, 'el resultado indica que cerró el préstamo');
select is(tests.ledger_loan_balance((select id from _ld where k = 'last')), 0.00, 'y el saldo del préstamo en el libro es 0');

-- ---------------------------------------------------------------- validaciones
select tests.login('e0000000-0000-0000-0000-00000000000b');
select throws_like(format($$select tests.pay(%L, %L, 0, %L)$$, (select id from _a), (select id from _ld where k = 'gen'), (select d from _t)), 'LND006%mayor que cero%', 'monto 0 rechazado');
select throws_like(format($$select tests.pay(%L, %L, -5, %L)$$, (select id from _a), (select id from _ld where k = 'gen'), (select d from _t)), 'LND006%', 'monto negativo rechazado');
select throws_like(format($$select tests.pay(%L, %L, 10.005, %L)$$, (select id from _a), (select id from _ld where k = 'gen'), (select d from _t)), 'LND006%2 decimales%', 'monto con 3 decimales rechazado');
select throws_like(format($$select tests.pay(%L, %L, 10, %L)$$, (select id from _a), (select id from _ld where k = 'gen'), (select d from _t) + 1), 'LND006%futura%', 'fecha futura rechazada');
select throws_like(format($$select tests.pay(%L, %L, 10, %L)$$, (select id from _a), (select id from _ld where k = 'gen'), (select d from _t) - 18), 'LND006%anterior al desembolso%', 'fecha anterior al desembolso rechazada');
select throws_like(format($$select tests.pay(%L, %L, 10, %L)$$, (select id from _a), (select id from _ld where k = 'gen'), (select d from _t) - 400), 'LND006%', 'fecha de hace más de un año rechazada');
select throws_like(format($$select tests.pay(%L, %L, 10, %L, 'otro')$$, (select id from _a), (select id from _ld where k = 'gen'), (select d from _t)), 'LND006%', 'tipo de pago desconocido rechazado');
select throws_like(format($$select tests.pay(%L, %L, 10, %L, 'installment', 'reduce_term')$$, (select id from _a), (select id from _ld where k = 'gen'), (select d from _t)), 'LND006%', 'una cuota no lleva modo de abono');
select throws_like(format($$select lending_api.record_payment(%L, gen_random_uuid(), %L, 10, %L, 'tarjeta')$$, (select id from _a), (select id from _ld where k = 'gen'), (select d from _t)), 'LND006%método%', 'método de pago inválido rechazado');
select throws_like(format($$select tests.pay(%L, %L, 10, %L)$$, (select id from _a), (select id from _ld where k = 'draft'), (select d from _t)), 'LND006%activos%', 'un borrador no recibe pagos');
select throws_like(format($$select tests.pay(%L, gen_random_uuid(), 10, %L)$$, (select id from _a), (select d from _t)), 'LND006%no existe%', 'préstamo inexistente');
select throws_like(format($$select tests.pay(%L, %L, 1500, %L)$$, (select id from _a), (select id from _ld where k = 'gen'), (select d from _t)), 'LND006%supera%', 'un pago mayor que lo necesario para liquidar se rechaza');
select is((select count(*)::int from lending.payments where loan_id = (select id from _ld where k = 'gen')), 0, 'ningún intento inválido dejó pagos');
-- período cerrado
select tests.logout();
update lending.organizations set closed_through = (select d from _t) - 3 where id = (select id from _a);
select tests.login('e0000000-0000-0000-0000-00000000000b');
select throws_like(format($$select tests.pay(%L, %L, 10, %L)$$, (select id from _a), (select id from _ld where k = 'gen'), (select d from _t) - 3), 'LND011%', 'fecha en período cerrado rechazada');
select is(tests.prev((select id from _a), (select id from _ld where k = 'gen'), 10, (select d from _t) - 3) ->> 'problem_code', 'LND011', 'la vista previa también avisa LND011');
select lives_ok(format($$select tests.pay(%L, %L, 10, %L)$$, (select id from _a), (select id from _ld where k = 'gen'), (select d from _t) - 2), 'el primer día abierto sí se acepta');
select tests.logout();
update lending.organizations set closed_through = null where id = (select id from _a);

-- ---------------------------------------------------------------- idempotencia
select tests.login('e0000000-0000-0000-0000-00000000000b');
create temp table _ik as select gen_random_uuid() as k;
grant select on _ik to anon, authenticated;
create temp table _i1 as select tests.pay((select id from _a), (select id from _ld where k = 'fresh'), 50, (select d from _t), 'installment', null, (select k from _ik)) as r;
create temp table _i2 as select tests.pay((select id from _a), (select id from _ld where k = 'fresh'), 50, (select d from _t), 'installment', null, (select k from _ik)) as r;
select tests.logout();
select is((select (r ->> 'replayed')::boolean from _i1), false, 'primer envío: replayed = false');
select is((select (r ->> 'replayed')::boolean from _i2), true, 'segundo envío con la misma llave: replayed = true');
select is((select r ->> 'payment_id' from _i1), (select r ->> 'payment_id' from _i2), 'devuelve el mismo pago');
select is((select count(*)::int from lending.payments where loan_id = (select id from _ld where k = 'fresh')), 1, 'un solo pago aunque se envíe dos veces');
select is((select count(*)::int from lending.journal_entries where source_id = (select (r ->> 'payment_id')::uuid from _i1)), 1, 'y un solo asiento');
select tests.login('e0000000-0000-0000-0000-00000000000b');
select throws_like(format($$select lending_api.preview_payment(%L, %L, 10)$$, (select id from _b), (select id from _ld where k = 'fresh')), 'LND003%', 'la vista previa también exige pertenecer a la organización');
select throws_like(format($$select lending_api.disburse_loan(%L, %L, %L, %L)$$, (select id from _a), (select k from _ik), (select id from _ld where k = 'fresh'), (select d from _t)), 'LND005%', 'la llave de un pago no sirve para otra operación');
select tests.logout();

-- ---------------------------------------------------------------- roles y aislamiento
select tests.login('e0000000-0000-0000-0000-00000000000a');   -- owner
select lives_ok(format($$select tests.pay(%L, %L, 20, %L)$$, (select id from _a), (select id from _ld where k = 'gen'), (select d from _t)), 'owner registra pagos');
select tests.login('e0000000-0000-0000-0000-00000000000c');   -- asesor
select lives_ok(format($$select tests.pay(%L, %L, 20, %L)$$, (select id from _a), (select id from _ld where k = 'gen'), (select d from _t)), 'el asesor registra pagos');
select tests.login('e0000000-0000-0000-0000-00000000000d');   -- cajero
select lives_ok(format($$select tests.pay(%L, %L, 20, %L)$$, (select id from _a), (select id from _ld where k = 'gen'), (select d from _t)), 'el cajero registra pagos');
select tests.login('e0000000-0000-0000-0000-00000000000e');   -- auditor
select throws_like(format($$select tests.pay(%L, %L, 20, %L)$$, (select id from _a), (select id from _ld where k = 'gen'), (select d from _t)), 'LND003%', 'el auditor no registra pagos');
select throws_like(format($$select tests.prev(%L, %L, 20, %L)$$, (select id from _a), (select id from _ld where k = 'gen'), (select d from _t)), 'LND003%', 'ni pide vistas previas de pago');
select is((select count(*)::int from lending_api.v_payments), (select count(*)::int from lending.payments), 'pero sí ve todos los pagos');
select tests.login('e0000000-0000-0000-0000-00000000000b', 'aal1');
select throws_like(format($$select tests.pay(%L, %L, 20, %L)$$, (select id from _a), (select id from _ld where k = 'gen'), (select d from _t)), 'LND004%', 'sin MFA (aal1) no se registra un pago');
select tests.login('e0000000-0000-0000-0000-00000000000f');   -- owner de B
select throws_like(format($$select tests.pay(%L, %L, 20, %L)$$, (select id from _b), (select id from _ld where k = 'gen'), (select d from _t)), 'LND006%no existe%', 'el dueño de B no paga un préstamo de A');
select throws_like(format($$select tests.pay(%L, %L, 20, %L)$$, (select id from _a), (select id from _ld where k = 'gen'), (select d from _t)), 'LND003%', 'ni usando el id de la organización A');
select is((select count(*)::int from lending_api.v_payments), 0, 'B no ve pagos de A');
select is((select count(*)::int from lending_api.v_payment_allocations), 0, 'B no ve asignaciones de A');
select is((select count(*)::int from lending_api.v_collections_due), 0, 'B no ve cobros de A');
select tests.anon();
select throws_ok(format($$select tests.pay(%L, %L, 20, %L)$$, (select id from _a), (select id from _ld where k = 'gen'), (select d from _t)), '42501', null, 'anon no ejecuta record_payment');
select throws_ok(format($$select tests.prev(%L, %L, 20, %L)$$, (select id from _a), (select id from _ld where k = 'gen'), (select d from _t)), '42501', null, 'anon no ejecuta preview_payment');
select throws_ok(format($$select lending_api.request_payment_reversal(%L, gen_random_uuid(), gen_random_uuid(), 'x')$$, (select id from _a)), '42501', null, 'anon no ejecuta request_payment_reversal');
select throws_ok(format($$select lending_api.set_late_interest(%L, gen_random_uuid(), true, 'x')$$, (select id from _a)), '42501', null, 'anon no ejecuta set_late_interest');
select throws_ok(format($$select lending_api.waive_penalty(%L, gen_random_uuid(), gen_random_uuid(), 1, 'x')$$, (select id from _a)), '42501', null, 'anon no ejecuta waive_penalty');
select is(tests.count_rows('select 1 from lending_api.v_payments'), 0, 'anon no ve v_payments');
select is(tests.count_rows('select 1 from lending_api.v_payment_allocations'), 0, 'anon no ve v_payment_allocations');
select is(tests.count_rows('select 1 from lending_api.v_collections_due'), 0, 'anon no ve v_collections_due');
select is(tests.count_rows('select 1 from lending.payments'), 0, 'anon no lee lending.payments');
select tests.login('e0000000-0000-0000-0000-00000000000b');
select throws_ok(format($$insert into lending.payments (org_id, code, loan_id, client_id, amount, value_date, method, kind, journal_entry_id) values (%L, 'X', gen_random_uuid(), gen_random_uuid(), 1, current_date, 'cash', 'installment', gen_random_uuid())$$, (select id from _a)),
  '42501', null, 'ni siquiera un administrador inserta en payments por la API (solo RPC)');
select throws_ok($$delete from lending.payment_allocations$$, '42501', null, 'ni borra asignaciones');
select tests.logout();

-- ---------------------------------------------------------------- cobros e inmutabilidad
select tests.login('e0000000-0000-0000-0000-00000000000d');
select is((select count(*)::int from lending_api.v_collections_due where loan_code = (select code from lending.loans where id = (select id from _ld where k = 'multi')) and bucket = 'overdue'), 3, 'Cobros: 3 cuotas vencidas del préstamo atrasado');
select is((select bucket from lending_api.v_collections_due where loan_id = (select id from _ld where k = 'fresh') and number = 1), 'due_soon', 'Cobros: una cuota que vence en 7 días aparece como "por vencer"');
select is((select balance_due from lending_api.v_collections_due where loan_id = (select id from _ld where k = 'fresh') and number = 1), 53.85, 'Cobros: el importe descuenta lo ya pagado (103.85 - 50)');
select is((select count(*)::int from lending_api.v_collections_due where loan_id = (select id from _ld where k = 'pf')), 0, 'Cobros: un préstamo liquidado no aparece');
select is((select count(*)::int from lending_api.v_collections_due where loan_id = (select id from _ld where k = 'draft')), 0, 'Cobros: un borrador no aparece');
select tests.logout();
set constraints all immediate;
select throws_like($$update lending.payments set amount = 1$$, 'LND012%', 'payments es de solo anexado: no se edita');
select throws_like($$delete from lending.payments$$, 'LND012%', 'ni se borra');
select throws_like($$update lending.payment_allocations set amount = amount + 1$$, 'LND012%', 'payment_allocations no se edita');
select throws_like($$truncate lending.payments cascade$$, 'LND012%', 'ni se trunca');
select ok((select count(*) from lending.audit_log where entity = 'payments' and action = 'insert') >= 5, 'la bitácora registra cada pago');
select ok(exists (select 1 from lending.audit_log where action = 'record_payment'), 'y la acción semántica "record_payment"');
select is((select count(*)::int from pg_trigger where tgrelid in ('lending.payments'::regclass, 'lending.payment_allocations'::regclass, 'lending.penalty_waivers'::regclass) and tgname = 'trg_audit'), 3, 'bitácora genérica en las 3 tablas nuevas');

-- el constraint diferido: las asignaciones deben sumar el pago
select tests.logout();
set constraints all deferred;
create temp table _bad_entry as select (lending.post_entry((select id from _a), (select d from _t), 'asiento de prueba', 'payment', gen_random_uuid(),
  jsonb_build_array(jsonb_build_object('account', '1100', 'debit', 5), jsonb_build_object('account', '1200', 'credit', 5)))) ->> 'id' as id;
set constraints all immediate;
select throws_like(format($$insert into lending.payments (org_id, code, loan_id, client_id, amount, value_date, method, kind, journal_entry_id)
  values (%L, 'RC-BAD', %L, (select client_id from lending.loans where id = %L), 5, %L, 'cash', 'installment', %L)$$,
  (select id from _a), (select id from _ld where k = 'gen'), (select id from _ld where k = 'gen'), (select d from _t), (select id from _bad_entry)),
  'LND015%no suman%', 'un pago sin asignaciones no pasa el constraint (asignaciones = monto)');
select * from finish();
rollback;
