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
select plan(19);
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
select tests.wk('l1', -30, 10, 'wkm');                       -- el atrasado, con cláusula de mora
select tests.wk('l2', -10, 10, 'gm', 'c2', '800');            -- alemán: recibe abonos
select tests.wk('l3', 7, 3, 'mo', 'c2', '1500');             -- mensual, al día
select tests.logout();
create temp table _x (k text primary key, r jsonb);
grant all on _x to anon, authenticated;
create temp table _cash_start as select lending.balance_as_of((select id from _a), '1100', null, null, 1) as v;

-- aportes, retiro, gasto
select tests.login('e0000000-0000-0000-0000-00000000000b');
select lending_api.record_capital_movement((select id from _a), gen_random_uuid(), (select (r ->> 'shareholder_id')::uuid from _sh), 'contribution', 5000, (select d from _t) - 100, 'cash', null, null);
select lending_api.record_capital_movement((select id from _a), gen_random_uuid(), (select (r ->> 'shareholder_id')::uuid from _sh), 'withdrawal', 1000, (select d from _t) - 50, 'cash', null, 'Retiro de prueba');
create temp table _ea as select (lending_api.upsert_expense_account((select id from _a), gen_random_uuid(), '{"name":"Papelería"}') ->> 'account_id')::uuid as id;
select lending_api.record_expense((select id from _a), gen_random_uuid(), (select id from _ea), 100, (select d from _t) - 5, 'Gasto de prueba', 'Proveedor');
select tests.logout();
-- la mora se activó hace 10 días (simulado)
update lending.organizations set settings = settings || jsonb_build_object('late_interest_enabled', true, 'late_interest_enabled_on', ((select d from _t) - 10)::text) where id = (select id from _a);

select tests.login('e0000000-0000-0000-0000-00000000000b');
-- l1 (atrasado, con mora): pago parcial
insert into _x select 'l1a', tests.pay((select id from _a), (select id from _ld where k = 'l1'), 250, (select d from _t));
select ok((select (r #>> '{totals,penalty}')::numeric from _x where k = 'l1a') > 0, 'el préstamo atrasado paga mora (4300) en su primer pago');
-- l2: abono, reversa del abono, abono otra vez y una cuota
insert into _x select 'l2a', tests.pay((select id from _a), (select id from _ld where k = 'l2'), 300, (select d from _t), 'prepayment', 'reduce_term');
insert into _x select 'l2r', lending_api.request_payment_reversal((select id from _a), gen_random_uuid(), (select (r ->> 'payment_id')::uuid from _x where k = 'l2a'), 'Abono equivocado');
insert into _x select 'l2b', tests.pay((select id from _a), (select id from _ld where k = 'l2'), 250, (select d from _t), 'prepayment', 'reduce_installment');
insert into _x select 'l2d', tests.pay((select id from _a), (select id from _ld where k = 'l2'), 120, (select d from _t) , 'prepayment', 'reduce_term');
insert into _x select 'l2c', tests.pay((select id from _a), (select id from _ld where k = 'l2'), 50, (select d from _t));
-- l3: un pago adelantado y su reversa, y otro pago que sí queda
insert into _x select 'l3a', tests.pay((select id from _a), (select id from _ld where k = 'l3'), 100, (select d from _t));
insert into _x select 'l3r', lending_api.request_payment_reversal((select id from _a), gen_random_uuid(), (select (r ->> 'payment_id')::uuid from _x where k = 'l3a'), 'Duplicado');
insert into _x select 'l3b', tests.pay((select id from _a), (select id from _ld where k = 'l3'), 60, (select d from _t));
select tests.logout();

-- ---------------------------------------------------------------- invariantes (5.3)
select is((select count(*)::int from (select e.id from lending.journal_entries e join lending.journal_lines l on l.entry_id = e.id where e.org_id = (select id from _a)
            group by e.id having sum(l.debit) <> sum(l.credit)) z), 0, 'todos los asientos balancean');
select ok(lending.balance_as_of((select id from _a), '1100', null, null, 1) >= 0, 'la caja no es negativa');
select is((select count(*)::int from lending.loans where org_id = (select id from _a) and status in ('active', 'paid_off')
            and tests.ledger_loan_balance(id) <> principal - coalesce((select sum(a.amount) from lending.payment_allocations a join lending.payments p on p.id = a.payment_id
                                                                           where p.loan_id = loans.id and a.component = 'principal'), 0)), 0,
  'cartera (1200) por préstamo = capital desembolsado - capital cobrado neto');
select tests.login('e0000000-0000-0000-0000-00000000000b');
select is((select count(*)::int from lending_api.v_loans v where v.org_id = (select id from _a) and v.status = 'active'
            and v.principal_outstanding <> (tests.pos((select id from _a), v.id) ->> 'principal_outstanding')::numeric), 0, 'v_loans = loan_position en todos los préstamos activos');
select is((select count(*)::int from lending_api.v_loans v where v.org_id = (select id from _a) and v.status = 'active'
            and v.principal_outstanding <> tests.ledger_loan_balance(v.id)), 0, 'y = libro mayor de cada préstamo');
select tests.logout();
select is((select count(*)::int from (select 1 from lending.journal_lines l where l.org_id = (select id from _a) and l.shareholder_id is not null
            and l.account_id = (select id from lending.accounts where org_id = (select id from _a) and code = '3100')
            group by l.shareholder_id having sum(l.credit - l.debit) < 0) z), 0, 'ningún socio queda con capital negativo');
select is((select (sum(l.debit - l.credit) filter (where a.type = 'asset'))
            - (sum(l.credit - l.debit) filter (where a.type in ('liability', 'equity', 'income')) - sum(l.debit - l.credit) filter (where a.type = 'expense'))
           from lending.journal_lines l join lending.accounts a on a.id = l.account_id where l.org_id = (select id from _a)), 0.00, 'activos = pasivos + patrimonio + ingresos - gastos');
select is(lending.balance_as_of((select id from _a), '1100', null, null, 1),
  (select v from _cash_start) + 5000 - 1000 - 100
  + (select sum(case when reverses_payment_id is null then amount else -amount end) from lending.payments where org_id = (select id from _a) and loan_id in (select id from _ld where k in ('l1', 'l2', 'l3'))),
  'caja = caja inicial (tras desembolsos) + aportes - retiros - gastos + cobros netos');
select is((select coalesce(sum(l.credit - l.debit), 0) from lending.journal_lines l join lending.accounts a on a.id = l.account_id where l.org_id = (select id from _a) and a.code = '4100'),
  (select coalesce(sum(a.amount), 0) from lending.payment_allocations a join lending.payments p on p.id = a.payment_id where p.org_id = (select id from _a) and a.component = 'interest'),
  'ingresos por intereses (4100) = intereses asignados netos');
select is((select coalesce(sum(l.credit - l.debit), 0) from lending.journal_lines l join lending.accounts a on a.id = l.account_id where l.org_id = (select id from _a) and a.code = '4300'),
  (select coalesce(sum(a.amount), 0) from lending.payment_allocations a join lending.payments p on p.id = a.payment_id where p.org_id = (select id from _a) and a.component = 'penalty'),
  'ingresos por mora (4300) = mora asignada neta');
select ok((select sum(l.credit) from lending.journal_lines l join lending.accounts a on a.id = l.account_id where l.org_id = (select id from _a) and a.code = '4300') > 0, 'y sí hubo mora cobrada');
select is((select count(*)::int from lending.payments p where p.org_id = (select id from _a)
            and (select coalesce(sum(a.amount), 0) from lending.payment_allocations a where a.payment_id = p.id) <> case when p.reverses_payment_id is null then p.amount else -p.amount end), 0,
  'cada pago (y reversa) tiene asignaciones que suman su monto');
select is((select count(*)::int from lending.payments p where p.org_id = (select id from _a)
            and not exists (select 1 from lending.journal_entries e where e.id = p.journal_entry_id and e.org_id = p.org_id
                            and (e.source_type = 'payment' or (p.reverses_payment_id is not null and e.reverses_entry_id is not null)))), 0, 'cada pago tiene su asiento (de origen "payment"; la reversa, el espejo)');
select is((select count(*)::int from lending.payments where org_id = (select id from _a)), 9, 'se registraron 7 pagos y 2 reversas');
select is((select count(*)::int from lending.payments where org_id = (select id from _a) and reverses_payment_id is not null), 2, 'dos reversas');
select is((select count(distinct code)::int from lending.payments where org_id = (select id from _a) and reverses_payment_id is null), 7, 'los recibos de los pagos no se repiten');
select tests.login('e0000000-0000-0000-0000-00000000000b');
select is((select count(*)::int from lending_api.v_installments i where i.loan_id in (select id from _ld where k in ('l1', 'l2', 'l3')) and not i.superseded and i.balance_due < 0), 0, 'ninguna cuota queda con saldo negativo');
select is((select count(*)::int from (select number from lending_api.v_installments where loan_id = (select id from _ld where k = 'l2') and not superseded group by number having count(*) > 1) z), 0, 'una sola cuota vigente por número después de reprogramar');
select tests.logout();
select * from finish();
rollback;
