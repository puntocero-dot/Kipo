-- Kipo Créditos F1 — tasas máximas legales (sin traslapes, solo anexado),
-- planes de pago con validación de tope (prueba 16 de 12.1) y preview_schedule.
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
grant execute on all functions in schema tests to anon, authenticated;

insert into auth.users (id, email) values
  ('e0000000-0000-0000-0000-00000000000a', 'owner@a.test'),
  ('e0000000-0000-0000-0000-00000000000b', 'admin@a.test'),
  ('e0000000-0000-0000-0000-00000000000c', 'officer@a.test'),
  ('e0000000-0000-0000-0000-00000000000d', 'cashier@a.test'),
  ('e0000000-0000-0000-0000-00000000000e', 'auditor@a.test'),
  ('e0000000-0000-0000-0000-00000000000f', 'owner@b.test');
insert into lending.org_creators (auth_user_id) values
  ('e0000000-0000-0000-0000-00000000000a'),
  ('e0000000-0000-0000-0000-00000000000f');

select plan(100);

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

-- ================================================================ TOPES LEGALES
select tests.anon();
select throws_ok(
  format($$select lending_api.add_legal_rate_cap(%L, gen_random_uuid(), 'consumo', 0.4475, current_date - 100, null, 'BCR')$$, (select id from _a)),
  '42501', null, 'anon no ejecuta add_legal_rate_cap');
select tests.login('e0000000-0000-0000-0000-00000000000c');   -- officer
select throws_like(
  format($$select lending_api.add_legal_rate_cap(%L, gen_random_uuid(), 'consumo', 0.4475, current_date - 100, null, 'BCR publicación')$$, (select id from _a)),
  'LND003%', 'officer no carga topes (LND003)');
select tests.login('e0000000-0000-0000-0000-00000000000d');   -- cashier
select throws_like(
  format($$select lending_api.add_legal_rate_cap(%L, gen_random_uuid(), 'consumo', 0.4475, current_date - 100, null, 'BCR publicación')$$, (select id from _a)),
  'LND003%', 'cashier no carga topes (LND003)');
select tests.login('e0000000-0000-0000-0000-00000000000e');   -- auditor
select throws_like(
  format($$select lending_api.add_legal_rate_cap(%L, gen_random_uuid(), 'consumo', 0.4475, current_date - 100, null, 'BCR publicación')$$, (select id from _a)),
  'LND003%', 'auditor no carga topes (LND003)');
select tests.login('e0000000-0000-0000-0000-00000000000b', 'aal1');   -- admin sin MFA
select throws_like(
  format($$select lending_api.add_legal_rate_cap(%L, gen_random_uuid(), 'consumo', 0.4475, current_date - 100, null, 'BCR publicación')$$, (select id from _a)),
  'LND004%', 'sin aal2 no se cargan topes (LND004)');
select tests.login('e0000000-0000-0000-0000-00000000000f');   -- dueño de B
select throws_like(
  format($$select lending_api.add_legal_rate_cap(%L, gen_random_uuid(), 'consumo', 0.4475, current_date - 100, null, 'BCR publicación')$$, (select id from _a)),
  'LND003%', 'el dueño de B no carga topes en A (LND003)');

select tests.login('e0000000-0000-0000-0000-00000000000b');   -- admin
select throws_like(
  format($$select lending_api.add_legal_rate_cap(%L, gen_random_uuid(), 'consumo', 0, current_date - 100, null, 'BCR publicación')$$, (select id from _a)),
  'LND006%', 'tasa 0 se rechaza');
select throws_like(
  format($$select lending_api.add_legal_rate_cap(%L, gen_random_uuid(), 'consumo', 11, current_date - 100, null, 'BCR publicación')$$, (select id from _a)),
  'LND006%', 'tasa mayor a 1000 % se rechaza');
select throws_like(
  format($$select lending_api.add_legal_rate_cap(%L, gen_random_uuid(), 'inventado', 0.4475, current_date - 100, null, 'BCR publicación')$$, (select id from _a)),
  'LND006%', 'segmento inválido se rechaza');
select throws_like(
  format($$select lending_api.add_legal_rate_cap(%L, gen_random_uuid(), 'consumo', 0.4475, current_date - 100, null, '')$$, (select id from _a)),
  'LND006%', 'sin fuente se rechaza');
select throws_like(
  format($$select lending_api.add_legal_rate_cap(%L, gen_random_uuid(), 'consumo', 0.4475, current_date - 100, current_date - 200, 'BCR publicación')$$, (select id from _a)),
  'LND006%', 'fin antes del inicio se rechaza');

create temp table _cap1 as
  select lending_api.add_legal_rate_cap((select id from _a), 'f1111111-1111-1111-1111-111111111111',
    'consumo', 0.4475, current_date - 100, null, 'BCR, tasas máximas vigentes, publicación de prueba') as r;
grant select on _cap1 to anon, authenticated;
select is((select jsonb_array_length(r -> 'closed_cap_ids') from _cap1), 0, 'primer tope: no cierra nada');
select is(
  (lending_api.add_legal_rate_cap((select id from _a), 'f1111111-1111-1111-1111-111111111111', 'consumo', 0.9, current_date - 100, null, 'BCR') ->> 'replayed')::boolean,
  true, 'misma llave: replay sin cargar otro tope');
select is((select count(*)::int from lending_api.v_legal_rate_caps where segment = 'consumo'), 1, 'el replay no duplicó el tope');
select is((select is_current from lending_api.v_legal_rate_caps where segment = 'consumo'), true, 'v_legal_rate_caps.is_current');

-- Traslapes
select throws_like(
  format($$select lending_api.add_legal_rate_cap(%L, gen_random_uuid(), 'consumo', 0.40, current_date - 200, null, 'BCR corrección')$$, (select id from _a)),
  'LND006%', 'un tramo que empieza antes del vigente y lo traslapa se rechaza');
select throws_like(
  format($$select lending_api.add_legal_rate_cap(%L, gen_random_uuid(), 'consumo', 0.40, current_date - 100, null, 'BCR corrección')$$, (select id from _a)),
  'LND006%', 'un tramo que empieza el mismo día que el vigente se rechaza');
select throws_like(
  format($$select lending_api.add_legal_rate_cap(%L, gen_random_uuid(), 'consumo', 0.40, current_date - 10, current_date + 5, 'BCR corrección')$$, (select id from _a)),
  'LND006%', 'un tramo que termina dentro de uno abierto dejaría un hueco: se rechaza');

-- Corrección: cierra el tramo anterior un día antes y agrega el nuevo
create temp table _cap2 as
  select lending_api.add_legal_rate_cap((select id from _a), gen_random_uuid(),
    'consumo', 0.4400, current_date - 10, null, 'BCR corrección') as r;
grant select on _cap2 to anon, authenticated;
select is((select jsonb_array_length(r -> 'closed_cap_ids') from _cap2), 1, 'la corrección cierra el tramo anterior');
select is((select valid_to from lending_api.v_legal_rate_caps where id = (select (r ->> 'cap_id')::uuid from _cap1)),
  current_date - 11, 'el tramo anterior quedó cerrado un día antes del nuevo');
select is((select max_effective_annual_rate::text from lending_api.v_legal_rate_caps where is_current and segment = 'consumo'), '0.44000000', 'el vigente es el nuevo (44 %)');
select is((select count(*)::int from lending_api.v_legal_rate_caps where segment = 'consumo'), 2, 'ambos tramos se conservan (solo anexado)');

-- Otro segmento es independiente
select lives_ok(
  format($$select lending_api.add_legal_rate_cap(%L, gen_random_uuid(), 'microcredito', 0.5, current_date - 100, null, 'BCR microcrédito')$$, (select id from _a)),
  'otro segmento no se traslapa con consumo');
-- Aviso de vencimiento próximo (días restantes)
select lives_ok(
  format($$select lending_api.add_legal_rate_cap(%L, gen_random_uuid(), 'otro', 0.5, current_date - 50, current_date + 10, 'BCR otro')$$, (select id from _a)),
  'tramo con fecha de fin');
select ok((select days_to_expiry between 9 and 11 from lending_api.v_legal_rate_caps where segment = 'otro'), 'v_legal_rate_caps: días para vencer (≈ 10)');
select tests.logout();

-- Restricción de exclusión (GiST): ni siquiera con acceso directo
select throws_ok(
  format($$insert into lending.legal_rate_caps (org_id, segment, max_effective_annual_rate, valid_from, valid_to, source)
           values (%L, 'consumo', 0.30, current_date - 5, current_date + 5, 'directo')$$, (select id from _a)),
  '23P01', null, 'la restricción de exclusión impide traslapes por (org, segmento)');
select lives_ok(
  format($$insert into lending.legal_rate_caps (org_id, segment, max_effective_annual_rate, valid_from, valid_to, source)
           values (%L, 'consumo', 0.30, current_date - 5, current_date + 5, 'directo en B')$$, (select id from _b)),
  'otra organización puede tener su propio tramo en las mismas fechas');
-- Solo anexado
select throws_like($$update lending.legal_rate_caps set max_effective_annual_rate = 0.99$$, 'LND012%', 'un tope no se edita (LND012)');
select lives_ok(format($$update lending.legal_rate_caps set valid_to = current_date + 100 where id = %L$$, (select (r ->> 'cap_id')::uuid from _cap2)),
  'sí se puede acortar valid_to (cerrar un tramo)');
select throws_like(format($$update lending.legal_rate_caps set valid_to = current_date + 400 where id = %L$$, (select (r ->> 'cap_id')::uuid from _cap2)),
  'LND012%', 'un tramo no se extiende (LND012)');
select throws_like(format($$update lending.legal_rate_caps set valid_to = null where id = %L$$, (select (r ->> 'cap_id')::uuid from _cap2)),
  'LND012%', 'un tramo no se vuelve abierto (LND012)');
select throws_like($$delete from lending.legal_rate_caps$$, 'LND012%', 'un tope no se borra (LND012)');
select throws_like($$truncate lending.legal_rate_caps$$, 'LND012%', 'un tope no se trunca (LND012)');
select tests.login('e0000000-0000-0000-0000-00000000000a');
select throws_ok($$update lending.legal_rate_caps set max_effective_annual_rate = 0.99$$, '42501', null, 'authenticated no escribe topes directo');
select throws_ok($$delete from lending.legal_rate_caps$$, '42501', null, 'authenticated no borra topes directo');
select is((select count(*)::int from lending_api.v_legal_rate_caps where org_id = (select id from _b)), 0, 'A no ve topes de B');
select tests.login('e0000000-0000-0000-0000-00000000000d');
select cmp_ok((select count(*)::int from lending_api.v_legal_rate_caps), '>=', 3, 'el cajero puede ver los topes (solo lectura)');
select tests.logout();
select cmp_ok((select count(*)::int from lending.audit_log where action = 'add_legal_rate_cap'), '=', 4, 'la bitácora registra cada carga de tope');

-- ================================================================ PLANES DE PAGO
-- Tope vigente: consumo 44 % (hasta hoy+100), microcrédito 50 % (abierto).
select tests.login('e0000000-0000-0000-0000-00000000000c');
select throws_like(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), '{"name":"X","segment":"consumo","method":"french","frequency":"monthly","annual_rate":0.30,"min_amount":100,"max_amount":1000,"min_term":3,"max_term":12}')$$, (select id from _a)),
  'LND003%', 'officer no crea planes (LND003)');
select tests.login('e0000000-0000-0000-0000-00000000000d');
select throws_like(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), '{"name":"X","segment":"consumo","method":"french","frequency":"monthly","annual_rate":0.30,"min_amount":100,"max_amount":1000,"min_term":3,"max_term":12}')$$, (select id from _a)),
  'LND003%', 'cashier no crea planes (LND003)');

select tests.login('e0000000-0000-0000-0000-00000000000b');   -- admin
-- Prueba 16: sin tope vigente
select throws_like(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), '{"name":"Plan vivienda","segment":"vivienda","method":"french","frequency":"monthly","annual_rate":0.10,"min_amount":1000,"max_amount":50000,"min_term":12,"max_term":120}')$$, (select id from _a)),
  'LND010%', 'plan en un segmento SIN tope vigente se rechaza (LND010)');
-- Prueba 16: TEA por encima del tope
select throws_like(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), '{"name":"Plan flat caro","segment":"consumo","method":"flat","frequency":"monthly","annual_rate":0.36,"min_amount":100,"max_amount":1000,"min_term":3,"max_term":12}')$$, (select id from _a)),
  'LND010%', 'plan flat 36 % (TEA 78 %) por encima del tope se rechaza (LND010)');
select throws_like(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), '{"name":"Plan francés 60","segment":"consumo","method":"french","frequency":"monthly","annual_rate":0.60,"min_amount":100,"max_amount":1000,"min_term":3,"max_term":12}')$$, (select id from _a)),
  'LND010%', 'plan francés 60 % se rechaza (LND010)');
-- Peor caso con comisión: la tasa sola cabe, pero con 5 % de comisión a 3 cuotas no
select throws_like(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), '{"name":"Plan con comisión","segment":"consumo","method":"french","frequency":"monthly","annual_rate":0.36,"min_amount":500,"max_amount":1000,"min_term":3,"max_term":12,"origination_fee_pct":5}')$$, (select id from _a)),
  'LND010%', 'la TEA del peor caso (plazo mínimo con comisión) por encima del tope se rechaza (LND010)');
-- TEA + sobretasa moratoria por encima
select throws_like(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), '{"name":"Plan con mora alta","segment":"consumo","method":"french","frequency":"monthly","annual_rate":0.36,"min_amount":500,"max_amount":1000,"min_term":3,"max_term":12,"late_interest_annual":0.05}')$$, (select id from _a)),
  'LND010%', 'TEA + sobretasa moratoria por encima del tope se rechaza (LND010)');

create temp table _p1 as
  select lending_api.upsert_loan_plan((select id from _a), 'a1111111-1111-1111-1111-111111111111',
    '{"name":"Plan Mensual 6 meses","description":"Francés mensual","segment":"consumo","method":"french","frequency":"monthly","annual_rate":0.36,"min_amount":100,"max_amount":2000,"min_term":3,"max_term":12,"late_interest_annual":0.01}') as r;
grant select on _p1 to anon, authenticated;
select is((select (r ->> 'created')::boolean from _p1), true, 'plan dentro del tope se crea');
select ok((select (r -> 'validation' ->> 'worst_case_tea')::numeric between 0.42 and 0.44 from _p1), 'la validación informa la TEA del peor caso (~42.6 %)');
select is((select r -> 'validation' ->> 'cap_rate' from _p1), '0.44000000', 'y el tope vigente usado (44 %)');
select tests.logout();
select is((select active::text || '|' || late_interest_annual::text || '|' || coalesce(grace_days::text, 'null') || '|' || origination_fee_mode
             from lending.loan_plans where id = (select (r ->> 'plan_id')::uuid from _p1)),
  'true|0.01000000|null|deducted', 'defaults: activo, mora del plan, grace_days null, comisión descontada');
select tests.login('e0000000-0000-0000-0000-00000000000b');

select throws_like(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), '{"name":"plan mensual 6 MESES","segment":"consumo","method":"german","frequency":"weekly","annual_rate":0.20,"min_amount":100,"max_amount":1000,"min_term":4,"max_term":8}')$$, (select id from _a)),
  'LND006%', 'nombre repetido (sin distinguir mayúsculas) se rechaza');
select lives_ok(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), '{"name":"Plan Semanal 8 semanas","segment":"consumo","method":"german","frequency":"weekly","annual_rate":0.30,"min_amount":50,"max_amount":500,"min_term":4,"max_term":8,"grace_days":0}')$$, (select id from _a)),
  'plan semanal alemán');
select lives_ok(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), '{"name":"Plan Flat 15","segment":"consumo","method":"flat","frequency":"biweekly","annual_rate":0.15,"min_amount":100,"max_amount":1000,"min_term":3,"max_term":12}')$$, (select id from _a)),
  'plan flat quincenal con tasa baja (cabe en el tope)');
select lives_ok(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), '{"name":"Plan Bimensual","segment":"microcredito","method":"french","frequency":"semimonthly","annual_rate":0.36,"min_amount":100,"max_amount":1000,"min_term":6,"max_term":24}')$$, (select id from _a)),
  'plan bimensual en segmento microcrédito (tope 50 %)');
select is((select count(*)::int from lending_api.v_loan_plans), 4, 'v_loan_plans lista los 4 planes');
select is((select cap_rate::text from lending_api.v_loan_plans where name = 'Plan Bimensual'), '0.50000000', 'v_loan_plans trae el tope vigente del segmento');

-- Validaciones de forma
select throws_like(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), '{"name":"Rango malo","segment":"consumo","method":"french","frequency":"monthly","annual_rate":0.30,"min_amount":500,"max_amount":100,"min_term":3,"max_term":12}')$$, (select id from _a)),
  'LND006%', 'monto máximo menor que el mínimo se rechaza');
select throws_like(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), '{"name":"Metodo malo","segment":"consumo","method":"aleman","frequency":"monthly","annual_rate":0.30,"min_amount":100,"max_amount":500,"min_term":3,"max_term":12}')$$, (select id from _a)),
  'LND006%', 'método inválido se rechaza');
select throws_like(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), '{"name":"Clave rara","segment":"consumo","method":"french","frequency":"monthly","annual_rate":0.30,"min_amount":100,"max_amount":500,"min_term":3,"max_term":12,"x":1}')$$, (select id from _a)),
  'LND006%', 'clave desconocida se rechaza');
select throws_like(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), '{"name":"Faltan datos","segment":"consumo"}')$$, (select id from _a)),
  'LND006%', 'plan incompleto se rechaza');
select throws_like(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), '{"name":"Decimales","segment":"consumo","method":"french","frequency":"monthly","annual_rate":0.30,"min_amount":100.555,"max_amount":500,"min_term":3,"max_term":12}')$$, (select id from _a)),
  'LND006%', 'monto con 3 decimales se rechaza');

-- Editar: cambios financieros se vuelven a validar
select throws_like(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), jsonb_build_object('id', %L::text, 'annual_rate', 0.60))$$, (select id from _a), (select r ->> 'plan_id' from _p1)),
  'LND010%', 'subir la tasa de un plan por encima del tope se rechaza al editar');
select lives_ok(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), jsonb_build_object('id', %L::text, 'annual_rate', 0.30, 'description', 'Más barato'))$$, (select id from _a), (select r ->> 'plan_id' from _p1)),
  'bajar la tasa se permite');
select is((select annual_rate::text from lending_api.v_loan_plans where id = (select (r ->> 'plan_id')::uuid from _p1)), '0.30000000', 'la tasa quedó en 30 %');

-- Plan con préstamos (guarda de F3): ahora con un préstamo REAL creado con create_loan
select tests.login('e0000000-0000-0000-0000-00000000000c');   -- officer
create temp table _cl as
  select (lending_api.upsert_client((select id from _a), gen_random_uuid(), '{"full_name":"Cliente Guarda"}',
    '{"doc_type":"DUI","doc_number":"09999999-9"}') ->> 'client_id')::uuid as id;
select lending_api.create_loan((select id from _a), gen_random_uuid(), (select id from _cl), (select (r ->> 'plan_id')::uuid from _p1),
  jsonb_build_object('principal', '500', 'term_count', 6, 'first_due_date', current_date + 30));
select tests.login('e0000000-0000-0000-0000-00000000000b');
select throws_like(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), jsonb_build_object('id', %L::text, 'annual_rate', 0.20))$$, (select id from _a), (select r ->> 'plan_id' from _p1)),
  'LND006%', 'un plan con préstamos no cambia sus términos financieros');
select lives_ok(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), jsonb_build_object('id', %L::text, 'name', 'Plan Mensual (renombrado)'))$$, (select id from _a), (select r ->> 'plan_id' from _p1)),
  'pero sí se puede renombrar');

-- Desactivar y reactivar
select lives_ok(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), jsonb_build_object('id', %L::text, 'active', false))$$, (select id from _a), (select r ->> 'plan_id' from _p1)),
  'desactivar un plan con préstamos');
select is((select active from lending_api.v_loan_plans where id = (select (r ->> 'plan_id')::uuid from _p1)), false, 'el plan quedó inactivo');
select tests.logout();
-- Se vence el tope de consumo: cerrar el tramo vigente (acortar valid_to) a ayer
update lending.legal_rate_caps set valid_to = current_date - 3
 where org_id = (select id from _a) and segment = 'consumo' and (valid_to is null or valid_to > current_date - 3);
select tests.login('e0000000-0000-0000-0000-00000000000b');
select throws_like(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), jsonb_build_object('id', %L::text, 'active', true))$$, (select id from _a), (select r ->> 'plan_id' from _p1)),
  'LND010%', 'reactivar un plan sin tope vigente se rechaza (LND010)');
select lives_ok(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), jsonb_build_object('id', %L::text, 'description', 'Sin tope pero inactivo'))$$, (select id from _a), (select r ->> 'plan_id' from _p1)),
  'editar la descripción de un plan inactivo no exige tope');
select throws_like(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), '{"name":"Nuevo sin tope","segment":"consumo","method":"french","frequency":"monthly","annual_rate":0.10,"min_amount":100,"max_amount":500,"min_term":3,"max_term":12}')$$, (select id from _a)),
  'LND010%', 'tope vencido: un plan nuevo del segmento se rechaza (LND010)');
select is((select cap_rate from lending_api.v_loan_plans where name = 'Plan Semanal 8 semanas'), null, 'v_loan_plans: cap_rate null cuando no hay tope vigente');

-- Lectura por rol e isolation
select tests.login('e0000000-0000-0000-0000-00000000000d');
select is((select count(*)::int from lending_api.v_loan_plans), 4, 'el cajero ve los planes (solo lectura)');
select throws_ok($$update lending.loan_plans set annual_rate = 0$$, '42501', null, 'el cajero no escribe planes directo');
select tests.login('e0000000-0000-0000-0000-00000000000f');
select is((select count(*)::int from lending_api.v_loan_plans), 0, 'B no ve los planes de A');
select throws_like(
  format($$select lending_api.upsert_loan_plan(%L, gen_random_uuid(), jsonb_build_object('id', %L::text, 'active', false))$$, (select id from _a), (select r ->> 'plan_id' from _p1)),
  'LND003%', 'B no edita planes de A');
select tests.anon();
select throws_ok($$select * from lending_api.v_loan_plans$$, '42501', null, 'anon no lee planes');

-- ================================================================ preview_schedule
-- Se restaura un tope vigente de consumo para las previsualizaciones.
select tests.login('e0000000-0000-0000-0000-00000000000b');
select lives_ok(
  format($$select lending_api.add_legal_rate_cap(%L, gen_random_uuid(), 'consumo', 0.4475, current_date - 2, null, 'BCR nuevo tramo')$$, (select id from _a)),
  'se carga un tope nuevo de consumo (44.75 %) tras el vencimiento');
select tests.login('e0000000-0000-0000-0000-00000000000c');   -- officer
create temp table _pv as
  select lending_api.preview_schedule((select id from _a), 'french', 'monthly', 1000, 0.36, 6, current_date + 30, 0, 'deducted', 'consumo', 0.01) as r;
grant select on _pv to anon, authenticated;
select is(
  (select string_agg(i ->> 'payment', ',' order by (i ->> 'number')::int) from _pv, jsonb_array_elements(r -> 'installments') i),
  '184.60,184.60,184.60,184.60,184.60,184.58', 'preview_schedule: el calendario francés dorado');
select is((select r ->> 'total_interest' from _pv), '107.58', 'preview: interés total 107.58');
select is((select r ->> 'total_payments' from _pv), '1107.58', 'preview: total a pagar 1107.58');
select ok((select abs((r ->> 'effective_annual_rate')::numeric - 0.4258) < 0.0001 from _pv), 'preview: TEA ≈ 42.58 %');
select is((select r -> 'legal_cap' ->> 'max_effective_annual_rate' from _pv), '0.44750000', 'preview: trae el tope vigente');
select is((select (r -> 'legal_cap' ->> 'within_cap')::boolean from _pv), true, 'preview: TEA dentro del tope');
select is((select (r -> 'legal_cap' ->> 'within_cap_with_late')::boolean from _pv), true, 'preview: TEA + mora (1 %) dentro del tope');
select is((select (lending_api.preview_schedule((select id from _a), 'flat', 'monthly', 1000, 0.36, 6, current_date + 30, 0, 'deducted', 'consumo') -> 'legal_cap' ->> 'within_cap')::boolean),
  false, 'preview: flat 36 % (TEA 78 %) queda por encima del tope');
select is((select (lending_api.preview_schedule((select id from _a), 'french', 'monthly', 1000, 0.36, 6, current_date + 30, 0, 'deducted', 'consumo', 0.05) -> 'legal_cap' ->> 'within_cap_with_late')::boolean),
  false, 'preview: TEA + 5 % de mora por encima del tope');
select is((select lending_api.preview_schedule((select id from _a), 'french', 'monthly', 1000, 0.36, 6, current_date + 30, 0, 'deducted', 'vivienda') -> 'legal_cap' ->> 'available'),
  'false', 'preview: segmento sin tope vigente (available = false)');
select is((select lending_api.preview_schedule((select id from _a), 'french', 'monthly', 1000, 0.36, 6, current_date + 30) ->> 'legal_cap'), null, 'preview sin segmento: legal_cap null');
select is((select lending_api.preview_schedule((select id from _a), 'german', 'semimonthly', 600, 0.24, 4,
    (date_trunc('month', current_date) + interval '1 month' + interval '14 days')::date) -> 'installments' -> 0 ->> 'number'),
  '1', 'preview bimensual con primera cuota el día 15');
select throws_like(
  format($$select lending_api.preview_schedule(%L, 'german', 'semimonthly', 600, 0.24, 4, (date_trunc('month', current_date) + interval '1 month' + interval '9 days')::date)$$, (select id from _a)),
  'LND006%', 'preview bimensual con fecha que no es 15 ni fin de mes se rechaza');
select throws_like(format($$select lending_api.preview_schedule(%L, 'french', 'monthly', 0, 0.36, 6, current_date + 30)$$, (select id from _a)), 'LND006%', 'preview: monto 0 se rechaza');
select throws_like(format($$select lending_api.preview_schedule(%L, 'french', 'monthly', 100.005, 0.36, 6, current_date + 30)$$, (select id from _a)), 'LND006%', 'preview: monto con 3 decimales se rechaza');
select throws_like(format($$select lending_api.preview_schedule(%L, 'french', 'monthly', 1000, 11, 6, current_date + 30)$$, (select id from _a)), 'LND006%', 'preview: tasa fuera de rango se rechaza');
select throws_like(format($$select lending_api.preview_schedule(%L, 'french', 'monthly', 1000, 0.36, 0, current_date + 30)$$, (select id from _a)), 'LND006%', 'preview: 0 cuotas se rechaza');
select throws_like(format($$select lending_api.preview_schedule(%L, 'french', 'monthly', 1000, 0.36, 6, current_date + 800)$$, (select id from _a)), 'LND006%', 'preview: primera fecha a más de un año se rechaza');
select throws_like(format($$select lending_api.preview_schedule(%L, 'french', 'monthly', 1000, 0.36, 6, current_date + 30, 100)$$, (select id from _a)), 'LND006%', 'preview: comisión del 100 % se rechaza');
select lives_ok(format($$select lending_api.preview_schedule(%L, 'french', 'monthly', 1000, 0.36, 6, current_date + 30)$$, (select id from _a)),
  'preview no exige aal2 (es solo lectura)');
select tests.login('e0000000-0000-0000-0000-00000000000d');   -- cajero
select throws_like(format($$select lending_api.preview_schedule(%L, 'french', 'monthly', 1000, 0.36, 6, current_date + 30)$$, (select id from _a)),
  'LND003%', 'el cajero no simula préstamos (LND003)');
select tests.login('e0000000-0000-0000-0000-00000000000f');
select throws_like(format($$select lending_api.preview_schedule(%L, 'french', 'monthly', 1000, 0.36, 6, current_date + 30)$$, (select id from _a)),
  'LND003%', 'B no simula en A');
select tests.anon();
select throws_ok(format($$select lending_api.preview_schedule(%L, 'french', 'monthly', 1000, 0.36, 6, current_date + 30)$$, (select id from _a)),
  '42501', null, 'anon no ejecuta preview_schedule');

select * from finish();
rollback;
