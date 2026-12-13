-- Kipo Créditos F3 — préstamos: create_loan con calendario idéntico al simulado
-- (vectores dorados francés / alemán / flat), copia de términos del plan, tope legal
-- revisado POR PRÉSTAMO (la TEA flat no es monótona), máquina de estados
-- (transiciones inválidas rechazadas), roles, aislamiento, inmutabilidad de
-- términos / calendarios / cuotas, guarda real de planes con préstamos y FK de
-- journal_lines.loan_id. El desembolso y la caja se prueban en 110_disbursement.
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
  ('c0000000-0000-0000-0000-00000000000a', 'owner@a.test'),
  ('c0000000-0000-0000-0000-00000000000b', 'admin@a.test'),
  ('c0000000-0000-0000-0000-00000000000c', 'officer@a.test'),
  ('c0000000-0000-0000-0000-00000000000d', 'cashier@a.test'),
  ('c0000000-0000-0000-0000-00000000000e', 'auditor@a.test'),
  ('c0000000-0000-0000-0000-00000000000f', 'owner@b.test'),
  ('c0000000-0000-0000-0000-000000000010', 'officer2@a.test');
insert into lending.org_creators (auth_user_id) values
  ('c0000000-0000-0000-0000-00000000000a'),
  ('c0000000-0000-0000-0000-00000000000f');

select plan(157);

select tests.login('c0000000-0000-0000-0000-00000000000a');
create temp table _a as select (lending_api.create_organization('Org A', gen_random_uuid()) ->> 'org_id')::uuid as id;
select tests.login('c0000000-0000-0000-0000-00000000000f');
create temp table _b as select (lending_api.create_organization('Org B', gen_random_uuid()) ->> 'org_id')::uuid as id;
select tests.logout();
create temp table _t as select lending.org_today((select id from _a)) as d;   -- "hoy" según la zona de la organización
grant select on _a, _b, _t to anon, authenticated;
insert into lending.members (org_id, auth_user_id, role, display_name) values
  ((select id from _a), 'c0000000-0000-0000-0000-00000000000b', 'admin', 'Admin A'),
  ((select id from _a), 'c0000000-0000-0000-0000-00000000000c', 'officer', 'Asesor A'),
  ((select id from _a), 'c0000000-0000-0000-0000-00000000000d', 'cashier', 'Cajero A'),
  ((select id from _a), 'c0000000-0000-0000-0000-00000000000e', 'auditor', 'Auditor A'),
  ((select id from _a), 'c0000000-0000-0000-0000-000000000010', 'officer', 'Asesor 2 A');

-- ---------------------------------------------------------------- topes, planes y clientes
select tests.login('c0000000-0000-0000-0000-00000000000b');   -- admin
select lending_api.add_legal_rate_cap((select id from _a), gen_random_uuid(), 'consumo', 0.95, (select d from _t) - 100, null, 'BCR prueba consumo');
select lending_api.add_legal_rate_cap((select id from _a), gen_random_uuid(), 'otro', 0.91, (select d from _t) - 100, null, 'BCR prueba otro');
select lending_api.add_legal_rate_cap((select id from _a), gen_random_uuid(), 'empresa', 0.45, (select d from _t) - 100, null, 'BCR prueba empresa');
select lending_api.add_legal_rate_cap((select id from _a), gen_random_uuid(), 'vivienda', 0.50, (select d from _t) - 100, null, 'BCR prueba vivienda');
create temp table _pl (k text primary key, id uuid);
grant select on _pl to anon, authenticated;
insert into _pl select 'fr', (tests.up((select id from _a),
  '{"name":"Francés mensual","segment":"consumo","method":"french","frequency":"monthly","annual_rate":0.36,"min_amount":100,"max_amount":5000,"min_term":1,"max_term":36}') ->> 'plan_id')::uuid;
insert into _pl select 'ge', (tests.up((select id from _a),
  '{"name":"Alemán mensual","segment":"consumo","method":"german","frequency":"monthly","annual_rate":0.36,"min_amount":100,"max_amount":5000,"min_term":1,"max_term":36}') ->> 'plan_id')::uuid;
insert into _pl select 'fl', (tests.up((select id from _a),
  '{"name":"Flat mensual","segment":"consumo","method":"flat","frequency":"monthly","annual_rate":0.36,"min_amount":100,"max_amount":5000,"min_term":1,"max_term":12}') ->> 'plan_id')::uuid;
insert into _pl select 'fee', (tests.up((select id from _a),
  '{"name":"Francés con comisión","segment":"consumo","method":"french","frequency":"monthly","annual_rate":0.30,"min_amount":100,"max_amount":5000,"min_term":3,"max_term":12,"origination_fee_pct":2.5,"origination_fee_mode":"deducted","late_interest_annual":0.05,"grace_days":5}') ->> 'plan_id')::uuid;
insert into _pl select 'fin', (tests.up((select id from _a),
  '{"name":"Francés comisión financiada","segment":"consumo","method":"french","frequency":"monthly","annual_rate":0.30,"min_amount":100,"max_amount":5000,"min_term":3,"max_term":12,"origination_fee_pct":2,"origination_fee_mode":"financed"}') ->> 'plan_id')::uuid;
insert into _pl select 'up', (tests.up((select id from _a),
  '{"name":"Francés comisión al inicio","segment":"consumo","method":"french","frequency":"monthly","annual_rate":0.30,"min_amount":100,"max_amount":5000,"min_term":3,"max_term":12,"origination_fee_pct":2,"origination_fee_mode":"upfront"}') ->> 'plan_id')::uuid;
insert into _pl select 'fin0', (tests.up((select id from _a),
  '{"name":"Francés financiada sin comisión","segment":"consumo","method":"french","frequency":"monthly","annual_rate":0.30,"min_amount":100,"max_amount":5000,"min_term":3,"max_term":12,"origination_fee_pct":0,"origination_fee_mode":"financed"}') ->> 'plan_id')::uuid;
create temp table _wk as select tests.up((select id from _a),
  '{"name":"Flat semanal chico","segment":"otro","method":"flat","frequency":"weekly","annual_rate":0.36,"min_amount":10,"max_amount":300,"min_term":2,"max_term":12}') as r;
grant select on _wk to anon, authenticated;
insert into _pl select 'wk', (select (r ->> 'plan_id')::uuid from _wk);
insert into _pl select 'late', (tests.up((select id from _a),
  '{"name":"Francés empresa con mora","segment":"empresa","method":"french","frequency":"monthly","annual_rate":0.30,"min_amount":100,"max_amount":5000,"min_term":3,"max_term":12,"late_interest_annual":0.05}') ->> 'plan_id')::uuid;
insert into _pl select 'viv', (tests.up((select id from _a),
  '{"name":"Francés vivienda","segment":"vivienda","method":"french","frequency":"monthly","annual_rate":0.30,"min_amount":100,"max_amount":5000,"min_term":3,"max_term":12}') ->> 'plan_id')::uuid;
insert into _pl select 'old', (tests.up((select id from _a),
  '{"name":"Plan viejo","segment":"consumo","method":"french","frequency":"monthly","annual_rate":0.30,"min_amount":100,"max_amount":5000,"min_term":3,"max_term":12}') ->> 'plan_id')::uuid;
select lending_api.upsert_loan_plan((select id from _a), gen_random_uuid(), jsonb_build_object('id', (select id from _pl where k = 'old')::text, 'active', false));

select tests.login('c0000000-0000-0000-0000-00000000000c');   -- officer
create temp table _cl (k text primary key, id uuid);
grant select on _cl to anon, authenticated;
insert into _cl select 'c1', (lending_api.upsert_client((select id from _a), gen_random_uuid(), '{"full_name":"Cliente Uno"}', '{"doc_type":"DUI","doc_number":"01234567-8"}') ->> 'client_id')::uuid;
insert into _cl select 'c2', (lending_api.upsert_client((select id from _a), gen_random_uuid(), '{"full_name":"Cliente Bloqueado"}', '{"doc_type":"DUI","doc_number":"11111111-1"}') ->> 'client_id')::uuid;
select lending_api.set_client_status((select id from _a), gen_random_uuid(), (select id from _cl where k = 'c2'), 'blocked', 'Prueba de bloqueo');
select tests.login('c0000000-0000-0000-0000-00000000000f');   -- owner B
create temp table _clb as
  select (lending_api.upsert_client((select id from _b), gen_random_uuid(), '{"full_name":"Cliente de B"}', '{"doc_type":"DUI","doc_number":"01234567-8"}') ->> 'client_id')::uuid as id;
grant select on _clb to anon, authenticated;
select tests.logout();

-- ---------------------------------------------------------------- permisos de ejecución y roles
select tests.anon();
select throws_ok(format($$select tests.cl(%L, %L, %L, '{"principal":"1000","term_count":6,"first_due_date":"2030-01-01"}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr')), '42501', null, 'anon no ejecuta create_loan');
select throws_ok(format($$select lending_api.loan_position(%L, gen_random_uuid())$$, (select id from _a)), '42501', null, 'anon no ejecuta loan_position');
select throws_ok(format($$select lending_api.portfolio_summary(%L)$$, (select id from _a)), '42501', null, 'anon no ejecuta portfolio_summary');
select is(tests.count_rows('select 1 from lending_api.v_loans'), 0, 'anon no ve v_loans');
select is(tests.count_rows('select 1 from lending_api.v_installments'), 0, 'anon no ve v_installments');

select tests.login('c0000000-0000-0000-0000-00000000000d');   -- cajero
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"1000","term_count":6,"first_due_date":"%s"}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr'), ((select d from _t) + 30)::text),
  'LND003%', 'el cajero no crea préstamos');
select throws_like(format($$select lending_api.approve_loan(%L, gen_random_uuid(), gen_random_uuid())$$, (select id from _a)), 'LND003%', 'el cajero no aprueba');
select throws_like(format($$select lending_api.disburse_loan(%L, gen_random_uuid(), gen_random_uuid(), current_date)$$, (select id from _a)), 'LND003%', 'el cajero no desembolsa');
select throws_like(format($$select lending_api.submit_loan(%L, gen_random_uuid(), gen_random_uuid())$$, (select id from _a)), 'LND003%', 'el cajero no envía a aprobación');
select tests.login('c0000000-0000-0000-0000-00000000000e');   -- auditor
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"1000","term_count":6,"first_due_date":"%s"}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr'), ((select d from _t) + 30)::text),
  'LND003%', 'el auditor no crea préstamos');
select throws_like(format($$select lending_api.cancel_loan(%L, gen_random_uuid(), gen_random_uuid(), 'motivo')$$, (select id from _a)), 'LND003%', 'el auditor no cancela');
select throws_like(format($$select lending_api.preview_disbursement(%L, gen_random_uuid())$$, (select id from _a)), 'LND003%', 'el auditor no usa la vista previa de desembolso');
select tests.login('c0000000-0000-0000-0000-00000000000f');   -- dueño de B
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"1000","term_count":6,"first_due_date":"%s"}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr'), ((select d from _t) + 30)::text),
  'LND003%', 'el dueño de B no crea préstamos en A');
select tests.login('c0000000-0000-0000-0000-00000000000c', 'aal1');   -- asesor sin MFA
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"1000","term_count":6,"first_due_date":"%s"}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr'), ((select d from _t) + 30)::text),
  'LND004%', 'sin aal2 no se crean préstamos (LND004)');

-- ---------------------------------------------------------------- validaciones de create_loan
select tests.login('c0000000-0000-0000-0000-00000000000c');   -- asesor
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"1000","term_count":6,"first_due_date":"%s","annual_rate":0.01}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr'), ((select d from _t) + 30)::text),
  'LND006%', 'no se pueden sobrescribir los términos del plan (campo desconocido)');
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"50","term_count":6,"first_due_date":"%s"}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr'), ((select d from _t) + 30)::text),
  'LND006%', 'monto menor que el mínimo del plan');
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"5000.01","term_count":6,"first_due_date":"%s"}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr'), ((select d from _t) + 30)::text),
  'LND006%', 'monto mayor que el máximo del plan');
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"1000","term_count":37,"first_due_date":"%s"}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr'), ((select d from _t) + 30)::text),
  'LND006%', 'plazo mayor que el máximo del plan');
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"1000.555","term_count":6,"first_due_date":"%s"}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr'), ((select d from _t) + 30)::text),
  'LND006%', 'monto con 3 decimales');
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"1000","term_count":6,"first_due_date":"%s"}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr'), ((select d from _t) + 400)::text),
  'LND006%', 'primera cuota a más de un año');
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"1000","term_count":6}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr')),
  'LND006%', 'falta la fecha de la primera cuota');
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"1000","term_count":6,"first_due_date":"%s"}')$$,
  (select id from _a), (select id from _cl where k = 'c2'), (select id from _pl where k = 'fr'), ((select d from _t) + 30)::text),
  'LND006%', 'cliente bloqueado: no se le crea préstamo');
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"1000","term_count":6,"first_due_date":"%s"}')$$,
  (select id from _a), (select id from _clb), (select id from _pl where k = 'fr'), ((select d from _t) + 30)::text),
  'LND006%', 'un cliente de otra organización no existe aquí');
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"1000","term_count":6,"first_due_date":"%s"}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'old'), ((select d from _t) + 30)::text),
  'LND006%', 'plan inactivo');
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"1000","term_count":6,"first_due_date":"%s"}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), gen_random_uuid(), ((select d from _t) + 30)::text),
  'LND006%', 'plan inexistente');
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"1000","term_count":6,"first_due_date":"%s","co_signer":{"doc":"x"}}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr'), ((select d from _t) + 30)::text),
  'LND006%', 'el codeudor no admite campos desconocidos (ni documentos)');
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"1000","term_count":6,"first_due_date":"%s"}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fin'), ((select d from _t) + 30)::text),
  'LND006%', 'comisión financiada con comisión > 0: se rechaza (sin asiento definido)');
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"1000","term_count":6,"first_due_date":"%s"}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'up'), ((select d from _t) + 30)::text),
  'LND006%', 'comisión pagada al inicio con comisión > 0: se rechaza');
select is((select count(*)::int from lending.loans), 0, 'ninguna validación fallida dejó un préstamo');
select is((select next from lending.counters where org_id = (select id from _a) and kind = 'loan'), 1::bigint, 'ni consumió el correlativo');

-- ---------------------------------------------------------------- calendarios dorados: guardado = simulado
create temp table _lf as select tests.cl((select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr'),
  format('{"principal":"1000","term_count":6,"first_due_date":"%s","purpose":"Capital de trabajo","collateral":"Prenda","co_signer":{"name":"Fiador Uno","phone":"7000-0000","relationship":"Hermano"}}', ((select d from _t) + 30)::text),
  'aaaaaaaa-0000-0000-0000-000000000001') as r;
create temp table _lg as select tests.cl((select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'ge'),
  format('{"principal":"1000","term_count":6,"first_due_date":"%s"}', ((select d from _t) + 30)::text)) as r;
create temp table _lt as select tests.cl((select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fl'),
  format('{"principal":"1000","term_count":6,"first_due_date":"%s"}', ((select d from _t) + 30)::text)) as r;
grant select on _lf, _lg, _lt to anon, authenticated;
select is((select r ->> 'code' from _lf), 'PR-000001', 'primer préstamo: PR-000001');
select is((select r ->> 'code' from _lg), 'PR-000002', 'segundo préstamo: PR-000002 (correlativo)');
select is((select r ->> 'status' from _lf), 'draft', 'nace en borrador');
select is(tests.saved_sched((select (r ->> 'loan_id')::uuid from _lf)),
  tests.prev_sched(lending_api.preview_schedule((select id from _a), 'french', 'monthly', 1000, 0.36, 6, (select d from _t) + 30, 0, 'deducted', 'consumo', 0)),
  'francés: el calendario guardado es idéntico al simulado (al centavo y a la fecha)');
select is(tests.saved_sched((select (r ->> 'loan_id')::uuid from _lg)),
  tests.prev_sched(lending_api.preview_schedule((select id from _a), 'german', 'monthly', 1000, 0.36, 6, (select d from _t) + 30, 0, 'deducted', 'consumo', 0)),
  'alemán: el calendario guardado es idéntico al simulado');
select is(tests.saved_sched((select (r ->> 'loan_id')::uuid from _lt)),
  tests.prev_sched(lending_api.preview_schedule((select id from _a), 'flat', 'monthly', 1000, 0.36, 6, (select d from _t) + 30, 0, 'deducted', 'consumo', 0)),
  'flat: el calendario guardado es idéntico al simulado');
select is((select string_agg((i.principal_due + i.interest_due)::text, ',' order by i.number) from lending_api.v_installments i where i.loan_id = (select (r ->> 'loan_id')::uuid from _lf)),
  '184.60,184.60,184.60,184.60,184.60,184.58', 'vector dorado francés: 184.60 ×5 y 184.58');
select is((select string_agg((i.principal_due + i.interest_due)::text, ',' order by i.number) from lending_api.v_installments i where i.loan_id = (select (r ->> 'loan_id')::uuid from _lg)),
  '196.67,191.67,186.67,181.67,176.67,171.65', 'vector dorado alemán: 196.67 … 171.65');
select is((select string_agg((i.principal_due + i.interest_due)::text, ',' order by i.number) from lending_api.v_installments i where i.loan_id = (select (r ->> 'loan_id')::uuid from _lt)),
  '196.67,196.67,196.67,196.67,196.67,196.65', 'vector dorado flat: 196.67 ×5 y 196.65');
select is((select sum(principal_due)::text from lending_api.v_installments where loan_id = (select (r ->> 'loan_id')::uuid from _lf)), '1000.00', 'la suma de capital de las cuotas = el monto');
select is((select sum(interest_due)::text from lending_api.v_installments where loan_id = (select (r ->> 'loan_id')::uuid from _lt)), '180.00', 'flat: interés total 180.00');
select ok((select abs(effective_annual_rate - 0.425745) < 0.0001 from lending.loans where id = (select (r ->> 'loan_id')::uuid from _lf)), 'TEA francés ≈ 42.57 %');
select ok((select abs(effective_annual_rate - 0.784470) < 0.0002 from lending.loans where id = (select (r ->> 'loan_id')::uuid from _lt)), 'TEA flat ≈ 78.45 %');
select is((select effective_annual_rate from lending.loans where id = (select (r ->> 'loan_id')::uuid from _lf)),
  ((lending_api.preview_schedule((select id from _a), 'french', 'monthly', 1000, 0.36, 6, (select d from _t) + 30, 0, 'deducted', 'consumo', 0)) ->> 'effective_annual_rate')::numeric,
  'la TEA guardada = la TEA simulada (misma función)');
select is((select version::text || '/' || reason || '/' || starts_after_installment::text from lending.loan_schedules where loan_id = (select (r ->> 'loan_id')::uuid from _lf)),
  '1/original/0', 'calendario versión 1, motivo original');
select is((select count(*)::int from lending.loan_installments where loan_id = (select (r ->> 'loan_id')::uuid from _lf) and not superseded), 6, 'seis cuotas vigentes');
select is((select sum(fee_due)::text from lending.loan_installments where loan_id = (select (r ->> 'loan_id')::uuid from _lf)), '0.00', 'cuotas sin comisión por cuota (la comisión va en el desembolso)');

-- copia de términos del plan y snapshot del tope
select is((select method || '|' || frequency || '|' || annual_rate::text || '|' || segment || '|' || legal_cap_rate::text || '|' || late_interest_annual::text || '|' || grace_days::text
             from lending.loans where id = (select (r ->> 'loan_id')::uuid from _lf)),
  'french|monthly|0.36000000|consumo|0.95000000|0.00000000|3', 'términos copiados del plan, tope vigente copiado, gracia de la organización por defecto');
select is((select legal_cap_on from lending.loans where id = (select (r ->> 'loan_id')::uuid from _lf)), (select d from _t), 'el tope se buscó con la fecha de creación');
select is((select purpose || '|' || collateral || '|' || (co_signer ->> 'name') from lending.loans where id = (select (r ->> 'loan_id')::uuid from _lf)),
  'Capital de trabajo|Prenda|Fiador Uno', 'destino, garantía y codeudor guardados');
select is((select status || '|' || (submitted_by is null)::text || '|' || (approved_by is null)::text from lending.loans where id = (select (r ->> 'loan_id')::uuid from _lf)),
  'draft|true|true', 'borrador: sin envío ni aprobación');
select is((select created_by from lending.loans where id = (select (r ->> 'loan_id')::uuid from _lf)), 'c0000000-0000-0000-0000-00000000000c'::uuid, 'created_by = quien lo creó');

-- idempotencia
select is((tests.cl((select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr'), '{"principal":"1","term_count":1,"first_due_date":"2030-01-01"}',
  'aaaaaaaa-0000-0000-0000-000000000001') ->> 'replayed')::boolean, true, 'misma llave: se devuelve el borrador guardado');
select is((select count(*)::int from lending.loans), 3, 'idempotencia: sigue habiendo 3 préstamos');
select throws_like(format($$select lending_api.submit_loan(%L, 'aaaaaaaa-0000-0000-0000-000000000001', %L)$$, (select id from _a), (select (r ->> 'loan_id')::uuid from _lf)),
  'LND005%', 'la misma llave en otra operación se rechaza (LND005)');

-- plan con comisión y mora: copia de gracia y mora del plan
create temp table _lfe as select tests.cl((select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fee'),
  format('{"principal":"1000","term_count":6,"first_due_date":"%s"}', ((select d from _t) + 30)::text)) as r;
grant select on _lfe to anon, authenticated;
select is((select origination_fee::text || '|' || origination_fee_mode || '|' || late_interest_annual::text || '|' || grace_days::text from lending.loans where id = (select (r ->> 'loan_id')::uuid from _lfe)),
  '25.00|deducted|0.05000000|5', 'comisión 2.5 % = 25.00, modo descontada, mora 5 % y gracia 5 copiadas del plan');
select is(tests.saved_sched((select (r ->> 'loan_id')::uuid from _lfe)),
  tests.prev_sched(lending_api.preview_schedule((select id from _a), 'french', 'monthly', 1000, 0.30, 6, (select d from _t) + 30, 2.5, 'deducted', 'consumo', 0.05)),
  'con comisión: el calendario guardado = el simulado');
create temp table _l0 as select tests.cl((select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fin0'),
  format('{"principal":"500","term_count":4,"first_due_date":"%s"}', ((select d from _t) + 30)::text)) as r;
grant select on _l0 to anon, authenticated;
select is((select r ->> 'status' from _l0), 'draft', 'comisión financiada con comisión 0: sí se crea (no hay asiento de comisión)');

-- ---------------------------------------------------------------- tope legal revisado por préstamo
-- Plan semanal flat (segmento "otro", tope 91 %): la guarda del plan evalúa {10, 300} × {2, 7, 12}
-- (peor caso ≈ 90.7 %), pero con $18 a 12 semanas el redondeo sube la TEA a ≈ 91.4 %.
select ok((select (r -> 'validation' ->> 'worst_case_tea')::numeric between 0.90 and 0.91 from _wk),
  'el plan semanal flat pasó la guarda del plan (peor caso muestreado ≈ 90.7 % < tope 91 %)');
select tests.login('c0000000-0000-0000-0000-00000000000c');
select lives_ok(format($$select tests.cl(%L, %L, %L, '{"principal":"300","term_count":12,"first_due_date":"%s"}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'wk'), ((select d from _t) + 7)::text),
  'préstamo de $300 a 12 semanas: dentro del tope');
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"18","term_count":12,"first_due_date":"%s"}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'wk'), ((select d from _t) + 7)::text),
  'LND010%supera el tope%', 'préstamo de $18 a 12 semanas: el plan pasó pero ESTE préstamo supera el tope (LND010)');
select is((select count(*)::int from lending.loans where plan_id = (select id from _pl where k = 'wk')), 1, 'el préstamo rechazado no dejó rastro');

-- TEA + sobretasa moratoria: plan "empresa" (TEA ≈ 34.8 %, mora 5 %, tope 45 %)
select lives_ok(format($$select tests.cl(%L, %L, %L, '{"principal":"1000","term_count":6,"first_due_date":"%s"}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'late'), ((select d from _t) + 30)::text),
  'empresa: TEA + mora dentro del tope vigente (45 %)');
select tests.login('c0000000-0000-0000-0000-00000000000b');
select lending_api.add_legal_rate_cap((select id from _a), gen_random_uuid(), 'empresa', 0.36, (select d from _t), null, 'BCR prueba empresa (baja)');
select tests.login('c0000000-0000-0000-0000-00000000000c');
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"1000","term_count":6,"first_due_date":"%s"}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'late'), ((select d from _t) + 30)::text),
  'LND010%sobretasa moratoria%', 'tope baja a 36 %: la TEA entra pero TEA + mora no (LND010)');
select tests.login('c0000000-0000-0000-0000-00000000000b');
select lending_api.add_legal_rate_cap((select id from _a), gen_random_uuid(), 'empresa', 0.30, (select d from _t) + 1, null, 'BCR prueba empresa (más baja)');
select tests.login('c0000000-0000-0000-0000-00000000000c');
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"1000","term_count":6,"first_due_date":"%s"}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'late'), ((select d from _t) + 30)::text),
  'LND010%sobretasa moratoria%', 'el tope de mañana (30 %) aún no rige: sigue valiendo el de hoy (36 %)');
select tests.logout();
-- Sin tope vigente: se vence el de vivienda (acortar valid_to).
update lending.legal_rate_caps set valid_to = (select d from _t) - 3
 where org_id = (select id from _a) and segment = 'vivienda';
select tests.login('c0000000-0000-0000-0000-00000000000c');
select throws_like(format($$select tests.cl(%L, %L, %L, '{"principal":"1000","term_count":6,"first_due_date":"%s"}')$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'viv'), ((select d from _t) + 30)::text),
  'LND010%tope legal vigente%', 'sin tope vigente para el segmento: no se crean préstamos (LND010)');

-- ---------------------------------------------------------------- máquina de estados
select tests.login('c0000000-0000-0000-0000-00000000000c');
select throws_like(format($$select lending_api.approve_loan(%L, gen_random_uuid(), %L)$$, (select id from _a), (select (r ->> 'loan_id')::uuid from _lf)),
  'LND003%', 'el asesor no aprueba');
select throws_like(format($$select lending_api.reject_loan(%L, gen_random_uuid(), %L, 'no')$$, (select id from _a), (select (r ->> 'loan_id')::uuid from _lf)),
  'LND003%', 'el asesor no rechaza');
select throws_like(format($$select lending_api.disburse_loan(%L, gen_random_uuid(), %L, current_date)$$, (select id from _a), (select (r ->> 'loan_id')::uuid from _lf)),
  'LND003%', 'el asesor no desembolsa');
select is((lending_api.submit_loan((select id from _a), gen_random_uuid(), (select (r ->> 'loan_id')::uuid from _lf)) ->> 'status'), 'pending_approval', 'el asesor envía el borrador a aprobación');
select throws_like(format($$select lending_api.submit_loan(%L, gen_random_uuid(), %L)$$, (select id from _a), (select (r ->> 'loan_id')::uuid from _lf)),
  'LND006%', 'no se envía dos veces a aprobación');
select is((select status || '|' || (submitted_by = 'c0000000-0000-0000-0000-00000000000c'::uuid)::text from lending.loans where id = (select (r ->> 'loan_id')::uuid from _lf)),
  'pending_approval|true', 'quedó en revisión con quien lo envió');
select tests.login('c0000000-0000-0000-0000-00000000000b');   -- admin
select throws_like(format($$select lending_api.disburse_loan(%L, gen_random_uuid(), %L, %L)$$, (select id from _a), (select (r ->> 'loan_id')::uuid from _lf), (select d from _t)),
  'LND006%', 'un préstamo en revisión no se desembolsa');
select throws_like(format($$select lending_api.reject_loan(%L, gen_random_uuid(), %L, '  ')$$, (select id from _a), (select (r ->> 'loan_id')::uuid from _lf)),
  'LND006%', 'rechazar exige motivo');
select is((lending_api.reject_loan((select id from _a), gen_random_uuid(), (select (r ->> 'loan_id')::uuid from _lf), 'Ingresos insuficientes') ->> 'cancel_kind'), 'rejected', 'el admin rechaza con motivo');
select is((select status || '|' || cancel_kind || '|' || closed_reason from lending.loans where id = (select (r ->> 'loan_id')::uuid from _lf)),
  'cancelled|rejected|Ingresos insuficientes', 'rechazado = cancelado con tipo "rejected" y motivo');
select throws_like(format($$select lending_api.approve_loan(%L, gen_random_uuid(), %L)$$, (select id from _a), (select (r ->> 'loan_id')::uuid from _lf)),
  'LND006%', 'un préstamo rechazado no se aprueba');
select throws_like(format($$select lending_api.cancel_loan(%L, gen_random_uuid(), %L, 'otra vez')$$, (select id from _a), (select (r ->> 'loan_id')::uuid from _lf)),
  'LND006%', 'un préstamo cancelado no se cancela de nuevo');
-- Crear y aprobar: draft → approved con dos RPC y dos eventos de bitácora
select is((lending_api.approve_loan((select id from _a), gen_random_uuid(), (select (r ->> 'loan_id')::uuid from _lg), 'Cliente conocido') ->> 'status'), 'approved', 'aprobar un borrador lo envía y lo aprueba en un paso');
select is((select status || '|' || approved_by::text || '|' || self_approved::text || '|' || approval_reason from lending.loans where id = (select (r ->> 'loan_id')::uuid from _lg)),
  'approved|c0000000-0000-0000-0000-00000000000b|false|Cliente conocido', 'aprobado por el admin (el asesor lo creó: no es auto-aprobación)');
select is((select count(*)::int from lending.audit_log where entity = 'loans' and entity_id = (select (r ->> 'loan_id')::uuid from _lg) and action in ('create_loan', 'approve_loan')), 2,
  'bitácora semántica: create_loan y approve_loan (dos eventos)');
select is((select after ->> 'implicit_submit' from lending.audit_log where action = 'approve_loan' and entity_id = (select (r ->> 'loan_id')::uuid from _lg)), 'true', 'la aprobación registra el envío implícito');
select throws_like(format($$select lending_api.approve_loan(%L, gen_random_uuid(), %L)$$, (select id from _a), (select (r ->> 'loan_id')::uuid from _lg)),
  'LND006%', 'un préstamo aprobado no se aprueba otra vez');
select throws_like(format($$select lending_api.submit_loan(%L, gen_random_uuid(), %L)$$, (select id from _a), (select (r ->> 'loan_id')::uuid from _lg)),
  'LND006%', 'un préstamo aprobado no vuelve a revisión');
select throws_like(format($$select lending_api.reject_loan(%L, gen_random_uuid(), %L, 'tarde')$$, (select id from _a), (select (r ->> 'loan_id')::uuid from _lg)),
  'LND006%', 'un préstamo aprobado no se rechaza (se cancela)');
select is((lending_api.cancel_loan((select id from _a), gen_random_uuid(), (select (r ->> 'loan_id')::uuid from _lg), 'El cliente desistió') ->> 'cancel_kind'), 'cancelled', 'un préstamo aprobado (sin desembolsar) se puede cancelar');
-- Asesor: solo sus borradores / revisiones
select tests.login('c0000000-0000-0000-0000-00000000000c');
select tests.login('c0000000-0000-0000-0000-000000000010');   -- otro asesor
select throws_like(format($$select lending_api.cancel_loan(%L, gen_random_uuid(), %L, 'no es mío')$$, (select id from _a), (select (r ->> 'loan_id')::uuid from _lt)),
  'LND003%', 'un asesor no cancela el borrador de otro asesor');
select tests.login('c0000000-0000-0000-0000-00000000000c');
select throws_like(format($$select lending_api.cancel_loan(%L, gen_random_uuid(), %L, '')$$, (select id from _a), (select (r ->> 'loan_id')::uuid from _lt)),
  'LND006%', 'cancelar exige motivo');
select is((lending_api.cancel_loan((select id from _a), gen_random_uuid(), (select (r ->> 'loan_id')::uuid from _lt), 'Duplicado') ->> 'status'), 'cancelled', 'el asesor cancela su propio borrador');


-- ---------------------------------------------------------------- posición de un borrador y cláusula de mora
select tests.login('c0000000-0000-0000-0000-00000000000d');   -- cajero: lee
select is((lending_api.loan_position((select id from _a), (select (r ->> 'loan_id')::uuid from _lfe)) ->> 'principal_outstanding'), '0.00', 'borrador: aún no hay capital pendiente');
select is((lending_api.loan_position((select id from _a), (select (r ->> 'loan_id')::uuid from _lfe)) -> 'next_installment')::text, 'null', 'borrador: sin próxima cuota');
select is((lending_api.loan_position((select id from _a), (select (r ->> 'loan_id')::uuid from _lfe)) ->> 'penalty_due'), '0.00', 'la mora vale 0 en F3 (TODO F4)');
select is((lending_api.loan_position((select id from _a), (select (r ->> 'loan_id')::uuid from _lfe)) -> 'late_clause' ->> 'in_contract')::boolean, true, 'la cláusula de mora del contrato se informa (5 %)');
select is((lending_api.loan_position((select id from _a), (select (r ->> 'loan_id')::uuid from _lfe)) -> 'late_clause' ->> 'charged')::boolean, false, 'pero no se cobra');
select is((lending_api.loan_position((select id from _a), (select (r ->> 'loan_id')::uuid from _l0)) -> 'late_clause' ->> 'in_contract')::boolean, false, 'plan sin mora: el contrato no la incluye');
select throws_like(format($$select lending_api.loan_position(%L, %L)$$, (select id from _a), (select id from _clb)), 'LND006%', 'loan_position de un préstamo inexistente');
select throws_like(format($$select lending_api.loan_position(%L, %L, %L)$$, (select id from _a), (select (r ->> 'loan_id')::uuid from _lfe), ((select d from _t) + 5000)::text), 'LND006%', 'fecha de consulta irrazonable');
select is((lending_api.portfolio_summary((select id from _a)) ->> 'drafts')::int, 4, 'portfolio_summary: borradores');
select is((lending_api.portfolio_summary((select id from _a)) ->> 'principal_outstanding'), '0.00', 'portfolio_summary: sin cartera activa todavía');

-- ---------------------------------------------------------------- RLS y aislamiento
select is((select count(*)::int from lending_api.v_loans), 7, 'el cajero ve los 7 préstamos de la organización (solo lectura)');
select is((select count(*)::int from lending_api.v_installments where status = 'scheduled'), (select count(*)::int from lending.loan_installments where not superseded), 'v_installments: cuotas de préstamos sin desembolsar = "scheduled"');
select is(tests.count_rows('select 1 from lending_api.v_approvals'), 0, 'el cajero no ve aprobaciones');
select throws_ok(format($$insert into lending.loans (org_id, code, client_id, plan_id, principal, method, frequency, annual_rate, term_count, first_due_date, effective_annual_rate, segment, legal_cap_rate, legal_cap_on)
  values (%L, 'PR-X', %L, %L, 10, 'french', 'monthly', 0.1, 1, current_date, 0.1, 'consumo', 0.5, current_date)$$,
  (select id from _a), (select id from _cl where k = 'c1'), (select id from _pl where k = 'fr')), '42501', null, 'el cajero no inserta préstamos directo');
select throws_ok($$update lending.loans set principal = 1$$, '42501', null, 'el cajero no actualiza préstamos directo');
select throws_ok($$delete from lending.loan_installments$$, '42501', null, 'el cajero no borra cuotas directo');
select tests.login('c0000000-0000-0000-0000-00000000000e');   -- auditor
select is((select count(*)::int from lending_api.v_loans), 7, 'el auditor ve los préstamos');
select lives_ok(format($$select lending_api.loan_position(%L, %L)$$, (select id from _a), (select (r ->> 'loan_id')::uuid from _lfe)), 'el auditor consulta la posición');
select tests.login('c0000000-0000-0000-0000-00000000000f');   -- dueño de B
select is((select count(*)::int from lending_api.v_loans), 0, 'B no ve préstamos de A');
select is((select count(*)::int from lending_api.v_installments), 0, 'B no ve cuotas de A');
select is((select count(*)::int from lending_api.v_loan_detail), 0, 'B no ve fichas de A');
select is((select count(*)::int from lending.loan_schedules), 0, 'B no lee calendarios de A (RLS de la tabla)');
select throws_like(format($$select lending_api.loan_position(%L, %L)$$, (select id from _a), (select (r ->> 'loan_id')::uuid from _lfe)), 'LND003%', 'B no consulta posiciones de A');
select throws_like(format($$select lending_api.portfolio_summary(%L)$$, (select id from _a)), 'LND003%', 'B no consulta la cartera de A');
select throws_like(format($$select lending_api.loan_position(%L, %L)$$, (select id from _b), (select (r ->> 'loan_id')::uuid from _lfe)), 'LND006%', 'un préstamo de A no existe dentro de B');
select throws_like(format($$select lending_api.cancel_loan(%L, gen_random_uuid(), %L, 'intruso')$$, (select id from _b), (select (r ->> 'loan_id')::uuid from _lfe)), 'LND006%', 'B no cancela préstamos de A (ni con su propia organización)');
select tests.login('c0000000-0000-0000-0000-00000000000a');   -- dueño de A
select is((select count(*)::int from lending_api.v_loan_detail where id = (select (r ->> 'loan_id')::uuid from _lf)), 1, 'v_loan_detail: el dueño ve la ficha');
select is((select client_name || '|' || plan_name || '|' || created_by_name from lending_api.v_loan_detail where id = (select (r ->> 'loan_id')::uuid from _lf)),
  'Cliente Uno|Francés mensual|Asesor A', 'v_loan_detail trae cliente, plan y quién lo creó');

-- ---------------------------------------------------------------- plan con préstamos (guarda REAL de F1, ahora con tabla real)
select tests.login('c0000000-0000-0000-0000-00000000000b');   -- admin
select throws_like(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), jsonb_build_object('id', %L::text, 'annual_rate', 0.20))$$, (select id from _a), (select id from _pl where k = 'fr')),
  'LND006%ya tiene préstamos%', 'un plan con préstamos no cambia su tasa (guarda real)');
select throws_like(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), jsonb_build_object('id', %L::text, 'max_amount', 9000))$$, (select id from _a), (select id from _pl where k = 'fr')),
  'LND006%ya tiene préstamos%', 'ni sus montos');
select throws_like(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), jsonb_build_object('id', %L::text, 'late_interest_annual', 0.02))$$, (select id from _a), (select id from _pl where k = 'fr')),
  'LND006%ya tiene préstamos%', 'ni su cláusula de mora');
select lives_ok(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), jsonb_build_object('id', %L::text, 'name', 'Francés mensual (renombrado)', 'description', 'Nueva descripción'))$$, (select id from _a), (select id from _pl where k = 'fr')),
  'pero sí se renombra y se describe');
select lives_ok(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), jsonb_build_object('id', %L::text, 'active', false))$$, (select id from _a), (select id from _pl where k = 'fr')),
  'y se desactiva');
select lives_ok(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), jsonb_build_object('id', %L::text, 'annual_rate', 0.20))$$, (select id from _a), (select id from _pl where k = 'old')),
  'un plan SIN préstamos sí cambia sus términos');
select is((select method || '|' || annual_rate::text from lending.loans where id = (select (r ->> 'loan_id')::uuid from _lf)), 'french|0.36000000', 'el préstamo conserva los términos copiados aunque el plan cambie');

-- ---------------------------------------------------------------- llave foránea de journal_lines.loan_id
select tests.logout();
select is((select count(*)::int from pg_constraint where conname = 'fk_lending_lines_loan' and contype = 'f'), 1, 'existe la FK journal_lines.loan_id → loans');
select throws_ok(format($$select lending.post_entry(%L, %L, 'Etiqueta falsa', 'adjustment', null,
  jsonb_build_array(jsonb_build_object('account', '1100', 'debit', 1, 'loan_id', gen_random_uuid()), jsonb_build_object('account', '3100', 'credit', 1)))$$,
  (select id from _a), (select d from _t)), '23503', null, 'un asiento no se etiqueta con un préstamo inexistente');
select throws_ok(format($$select lending.post_entry(%L, %L, 'Etiqueta ajena', 'adjustment', null,
  jsonb_build_array(jsonb_build_object('account', '1100', 'debit', 1, 'loan_id', %L::uuid), jsonb_build_object('account', '3100', 'credit', 1)))$$,
  (select id from _b), (select d from _t), (select (r ->> 'loan_id')::uuid from _lfe)), '23503', null, 'ni con un préstamo de otra organización');
select lives_ok(format($$select lending.post_entry(%L, %L, 'Sin etiqueta', 'adjustment', null,
  jsonb_build_array(jsonb_build_object('account', '1100', 'debit', 1), jsonb_build_object('account', '3100', 'credit', 1)))$$,
  (select id from _a), (select d from _t)), 'sin etiqueta de préstamo (null) sí se permite');

-- ---------------------------------------------------------------- guardas a nivel de tabla (aunque se salte la API)
select throws_like(format($$update lending.loans set principal = 1 where id = %L$$, (select (r ->> 'loan_id')::uuid from _lfe)), 'LND012%', 'el monto de un préstamo no se edita');
select throws_like(format($$update lending.loans set annual_rate = 0.01 where id = %L$$, (select (r ->> 'loan_id')::uuid from _lfe)), 'LND012%', 'ni la tasa');
select throws_like(format($$update lending.loans set plan_id = %L where id = %L$$, (select id from _pl where k = 'ge'), (select (r ->> 'loan_id')::uuid from _lfe)), 'LND012%', 'ni el plan');
select throws_like(format($$update lending.loans set legal_cap_rate = 9 where id = %L$$, (select (r ->> 'loan_id')::uuid from _lfe)), 'LND012%', 'ni el tope copiado');
select throws_like(format($$update lending.loans set status = 'active' where id = %L$$, (select (r ->> 'loan_id')::uuid from _lfe)), 'LND006%', 'draft → active directo: transición inválida');
select throws_like(format($$update lending.loans set status = 'draft' where id = %L$$, (select (r ->> 'loan_id')::uuid from _lf)), 'LND006%', 'cancelled → draft: transición inválida');
select throws_like(format($$update lending.loans set status = 'approved' where id = %L$$, (select (r ->> 'loan_id')::uuid from _lfe)), 'LND006%', 'draft → approved directo: transición inválida (pasa por pending_approval)');
select throws_like(format($$delete from lending.loans where id = %L$$, (select (r ->> 'loan_id')::uuid from _lfe)), 'LND012%', 'un préstamo no se borra');
set constraints all immediate;
select throws_like($$truncate lending.loans cascade$$, 'LND012%', 'ni se trunca (ni en cascada)');
select throws_ok($$truncate lending.loans$$, '0A000', null, 'TRUNCATE sin cascada también falla (hay llaves foráneas)');
select throws_like(format($$update lending.loan_schedules set reason = 'restructure' where loan_id = %L$$, (select (r ->> 'loan_id')::uuid from _lfe)), 'LND012%', 'los calendarios son de solo anexado (update)');
select throws_like(format($$delete from lending.loan_schedules where loan_id = %L$$, (select (r ->> 'loan_id')::uuid from _lfe)), 'LND012%', 'los calendarios son de solo anexado (delete)');
select throws_like(format($$update lending.loan_installments set principal_due = 1 where loan_id = %L$$, (select (r ->> 'loan_id')::uuid from _lfe)), 'LND012%', 'las cuotas no se editan');
select throws_like(format($$update lending.loan_installments set due_date = due_date + 1 where loan_id = %L$$, (select (r ->> 'loan_id')::uuid from _lfe)), 'LND012%', 'ni su fecha');
select throws_like(format($$update lending.loan_installments set superseded = true where loan_id = %L$$, (select (r ->> 'loan_id')::uuid from _lfe)), 'LND012%', 'superseded solo lo cambia la reprogramación (sin la marca, LND012)');
select throws_like(format($$delete from lending.loan_installments where loan_id = %L$$, (select (r ->> 'loan_id')::uuid from _lfe)), 'LND012%', 'las cuotas no se borran');
select throws_like($$truncate lending.loan_installments$$, 'LND012%', 'ni se truncan');
select throws_ok(format($$insert into lending.loan_installments (org_id, schedule_id, loan_id, number, due_date, principal_due, interest_due)
  select org_id, schedule_id, loan_id, 1, due_date, 1, 1 from lending.loan_installments where loan_id = %L and number = 1$$, (select (r ->> 'loan_id')::uuid from _lfe)),
  '23505', null, 'no puede haber dos cuotas con el mismo número en un calendario');
select set_config('lending.reschedule', 'on', true);
select lives_ok(format($$update lending.loan_installments set superseded = true where loan_id = %L and number = 4$$, (select (r ->> 'loan_id')::uuid from _l0)),
  'con la marca de reprogramación sí se reemplaza una cuota');
select throws_like(format($$update lending.loan_installments set superseded = false where loan_id = %L and number = 4$$, (select (r ->> 'loan_id')::uuid from _l0)),
  'LND012%', 'pero nunca se "des-reemplaza" (aun con la marca)');
select throws_like(format($$update lending.loan_installments set principal_due = 5 where loan_id = %L and number = 3$$, (select (r ->> 'loan_id')::uuid from _l0)),
  'LND012%', 'y la marca no habilita editar importes');
select set_config('lending.reschedule', '', true);
select is((select count(*)::int from lending.loan_installments where loan_id = (select (r ->> 'loan_id')::uuid from _l0) and superseded), 1, 'una cuota quedó reemplazada');
select tests.login('c0000000-0000-0000-0000-00000000000a');
select is((select status from lending_api.v_installments where loan_id = (select (r ->> 'loan_id')::uuid from _l0) and number = 4), 'superseded', 'v_installments: estado "superseded"');
select tests.logout();

-- ---------------------------------------------------------------- bitácora
select cmp_ok((select count(*)::int from lending.audit_log where entity = 'loans' and action = 'insert'), '>=', 7, 'la bitácora genérica registra los préstamos creados');
select cmp_ok((select count(*)::int from lending.audit_log where entity = 'loan_installments'), '>=', 40, 'y las cuotas');
select cmp_ok((select count(*)::int from lending.audit_log where entity = 'loan_schedules'), '>=', 7, 'y los calendarios');
select is((select count(*)::int from lending.audit_log where action = 'create_loan' and org_id = (select id from _a)), 7, 'siete eventos semánticos create_loan');
select is((select count(*)::int from lending.audit_log where action in ('reject_loan', 'cancel_loan', 'submit_loan', 'approve_loan') and org_id = (select id from _a)), 5, 'eventos de submit / approve / reject / cancel (2 + 1 + 1 + 1... ver detalle)');
select is((select count(*)::int from pg_trigger t join pg_class c on c.oid = t.tgrelid join pg_namespace n on n.oid = c.relnamespace
            where n.nspname = 'lending' and c.relname in ('loans', 'loan_schedules', 'loan_installments') and t.tgname = 'trg_audit'), 3, 'trg_audit en las tres tablas nuevas');

select * from finish();
rollback;
