-- Kipo Créditos F1 — clientes: RPC, roles, enmascarado del documento,
-- aislamiento entre organizaciones, idempotencia, documentos KYC y búsqueda.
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
grant execute on all functions in schema tests to anon, authenticated;

insert into auth.users (id, email) values
  ('c0000000-0000-0000-0000-00000000000a', 'owner@a.test'),
  ('c0000000-0000-0000-0000-00000000000b', 'admin@a.test'),
  ('c0000000-0000-0000-0000-00000000000c', 'officer@a.test'),
  ('c0000000-0000-0000-0000-00000000000d', 'cashier@a.test'),
  ('c0000000-0000-0000-0000-00000000000e', 'auditor@a.test'),
  ('c0000000-0000-0000-0000-00000000000f', 'owner@b.test');
insert into lending.org_creators (auth_user_id) values
  ('c0000000-0000-0000-0000-00000000000a'),
  ('c0000000-0000-0000-0000-00000000000f');

select plan(84);

-- Organizaciones A y B con sus roles
select tests.login('c0000000-0000-0000-0000-00000000000a');
create temp table _a as select (lending_api.create_organization('Org A', gen_random_uuid()) ->> 'org_id')::uuid as id;
select tests.login('c0000000-0000-0000-0000-00000000000f');
create temp table _b as select (lending_api.create_organization('Org B', gen_random_uuid()) ->> 'org_id')::uuid as id;
select tests.logout();
grant select on _a, _b to anon, authenticated;
insert into lending.members (org_id, auth_user_id, role, display_name) values
  ((select id from _a), 'c0000000-0000-0000-0000-00000000000b', 'admin', 'Admin A'),
  ((select id from _a), 'c0000000-0000-0000-0000-00000000000c', 'officer', 'Asesor A'),
  ((select id from _a), 'c0000000-0000-0000-0000-00000000000d', 'cashier', 'Cajero A'),
  ((select id from _a), 'c0000000-0000-0000-0000-00000000000e', 'auditor', 'Auditor A');

-- ---------------------------------------------------------------- permisos de ejecución
select tests.anon();
select throws_ok(
  format($$select lending_api.upsert_client(%L, gen_random_uuid(), '{"full_name":"X Y"}')$$, (select id from _a)),
  '42501', null, 'anon no puede ejecutar upsert_client');

select tests.login('c0000000-0000-0000-0000-00000000000d');   -- cajero
select throws_like(
  format($$select lending_api.upsert_client(%L, gen_random_uuid(), '{"full_name":"Ana Prueba"}', '{"doc_type":"DUI","doc_number":"01234567-8"}')$$, (select id from _a)),
  'LND003%', 'el cajero no crea clientes (LND003)');
select tests.login('c0000000-0000-0000-0000-00000000000e');   -- auditor
select throws_like(
  format($$select lending_api.upsert_client(%L, gen_random_uuid(), '{"full_name":"Ana Prueba"}', '{"doc_type":"DUI","doc_number":"01234567-8"}')$$, (select id from _a)),
  'LND003%', 'el auditor no crea clientes (LND003)');
select tests.login('c0000000-0000-0000-0000-00000000000c', 'aal1');
select throws_like(
  format($$select lending_api.upsert_client(%L, gen_random_uuid(), '{"full_name":"Ana Prueba"}', '{"doc_type":"DUI","doc_number":"01234567-8"}')$$, (select id from _a)),
  'LND004%', 'sin aal2 no se crean clientes (LND004)');
select tests.login('c0000000-0000-0000-0000-00000000000f');   -- dueño de B
select throws_like(
  format($$select lending_api.upsert_client(%L, gen_random_uuid(), '{"full_name":"Ana Prueba"}', '{"doc_type":"DUI","doc_number":"01234567-8"}')$$, (select id from _a)),
  'LND003%', 'el dueño de B no crea clientes en A (LND003)');

-- ---------------------------------------------------------------- crear (officer)
select tests.login('c0000000-0000-0000-0000-00000000000c');
select throws_like(
  format($$select lending_api.upsert_client(%L, gen_random_uuid(), '{"full_name":"Sin Documento"}')$$, (select id from _a)),
  'LND006%', 'crear sin identidad se rechaza (LND006)');
select throws_like(
  format($$select lending_api.upsert_client(%L, gen_random_uuid(), '{"full_name":"DUI Malo"}', '{"doc_type":"DUI","doc_number":"1234"}')$$, (select id from _a)),
  'LND006%', 'DUI de menos de 9 dígitos se rechaza');
select throws_like(
  format($$select lending_api.upsert_client(%L, gen_random_uuid(), '{"full_name":"A"}', '{"doc_type":"DUI","doc_number":"01234567-8"}')$$, (select id from _a)),
  'LND006%', 'nombre demasiado corto se rechaza');
select throws_like(
  format($$select lending_api.upsert_client(%L, gen_random_uuid(), '{"full_name":"Ana Prueba","inventado":1}', '{"doc_type":"DUI","doc_number":"01234567-8"}')$$, (select id from _a)),
  'LND006%', 'campo desconocido se rechaza');
select throws_like(
  format($$select lending_api.upsert_client(%L, gen_random_uuid(), '{"full_name":"Ana Prueba","email":"no-es-correo"}', '{"doc_type":"DUI","doc_number":"01234567-8"}')$$, (select id from _a)),
  'LND006%', 'correo inválido se rechaza');
select throws_like(
  format($$select lending_api.upsert_client(%L, gen_random_uuid(), '{"full_name":"Ana Prueba","monthly_income":"12.345"}', '{"doc_type":"DUI","doc_number":"01234567-8"}')$$, (select id from _a)),
  'LND006%', 'ingreso con 3 decimales se rechaza');
select throws_like(
  format($$select lending_api.upsert_client(%L, gen_random_uuid(), '{"full_name":"Ana Prueba","birth_date":"2999-01-01"}', '{"doc_type":"DUI","doc_number":"01234567-8"}')$$, (select id from _a)),
  'LND006%', 'fecha de nacimiento futura se rechaza');

create temp table _c1 as
  select lending_api.upsert_client(
    (select id from _a), 'd1111111-1111-1111-1111-111111111111',
    '{"full_name":"María Elena Hernández","phone":"+503 7000-1111","email":"maria@correo.test","city":"San Salvador","monthly_income":"850.50","risk_level":"low","birth_date":"1990-05-20"}',
    '{"doc_type":"DUI","doc_number":"01234567-8"}',
    '[{"name":"Carlos Hernández","phone":"7000-2222","relationship":"Hermano"},{"name":"Rosa López","relationship":"Vecina"}]'
  ) as r;
grant select on _c1 to anon, authenticated;
select is((select r ->> 'code' from _c1), 'CL-000001', 'primer cliente: CL-000001');
select is((select (r ->> 'created')::boolean from _c1), true, 'created = true');

create temp table _c2 as
  select lending_api.upsert_client((select id from _a), gen_random_uuid(),
    '{"full_name":"Juan Pérez"}', '{"doc_type":"NIT","doc_number":"0614-010190-101-3"}') as r;
grant select on _c2 to anon, authenticated;
select is((select r ->> 'code' from _c2), 'CL-000002', 'segundo cliente: CL-000002 (correlativo sin huecos)');

select throws_like(
  format($$select lending_api.upsert_client(%L, gen_random_uuid(), '{"full_name":"Duplicado"}', '{"doc_type":"DUI","doc_number":"012345678"}')$$, (select id from _a)),
  'LND006%CL-000001%', 'mismo DUI (otro formato) en la misma organización se rechaza e indica el código');

-- Idempotencia
select is(
  (lending_api.upsert_client((select id from _a), 'd1111111-1111-1111-1111-111111111111', '{"full_name":"Otro Nombre"}', '{"doc_type":"DUI","doc_number":"99999999-9"}') ->> 'replayed')::boolean,
  true, 'misma llave: se devuelve el resultado guardado (replayed)');
select tests.logout();
select is((select count(*)::int from lending.clients where org_id = (select id from _a)), 2, 'misma llave dos veces = un solo cliente');
select is((select next::int from lending.counters where org_id = (select id from _a) and kind = 'client'), 3, 'el contador solo avanzó dos veces');

-- Hash del documento (sha256 nativo del número normalizado)
select is(
  (select doc_number_hash from lending.client_identities where client_id = (select (r ->> 'client_id')::uuid from _c1)),
  encode(sha256(convert_to('012345678', 'UTF8')), 'hex'), 'doc_number_hash = sha256 del número normalizado');
select is(
  (select doc_masked from lending.clients where id = (select (r ->> 'client_id')::uuid from _c1)),
  '*****5678', 'documento enmascarado: solo los últimos 4');

-- Mismo documento en otra organización: permitido
select tests.login('c0000000-0000-0000-0000-00000000000f');
select lives_ok(
  format($$select lending_api.upsert_client(%L, gen_random_uuid(), '{"full_name":"María en B"}', '{"doc_type":"DUI","doc_number":"01234567-8"}')$$, (select id from _b)),
  'el mismo DUI puede existir en otra organización');

-- ---------------------------------------------------------------- lectura por rol
select tests.login('c0000000-0000-0000-0000-00000000000c');   -- officer
select is((select doc_number from lending_api.v_client_detail where code = 'CL-000001'), '01234567-8', 'officer ve el documento completo');
select is((select can_view_identity from lending_api.v_client_detail where code = 'CL-000001'), true, 'officer: can_view_identity');
select is((select jsonb_array_length(client_references) from lending_api.v_client_detail where code = 'CL-000001'), 2, 'officer ve las 2 referencias');
select tests.login('c0000000-0000-0000-0000-00000000000b');   -- admin
select is((select doc_number from lending_api.v_client_detail where code = 'CL-000001'), '01234567-8', 'admin ve el documento completo');
select tests.login('c0000000-0000-0000-0000-00000000000a');   -- owner
select is((select doc_number from lending_api.v_client_detail where code = 'CL-000001'), '01234567-8', 'owner ve el documento completo');

select tests.login('c0000000-0000-0000-0000-00000000000d');   -- cajero
select is((select count(*)::int from lending_api.v_clients), 2, 'el cajero ve la lista de clientes');
select is((select doc_number from lending_api.v_client_detail where code = 'CL-000001'), null, 'el cajero NO recibe el número de documento');
select is((select doc_masked from lending_api.v_client_detail where code = 'CL-000001'), '*****5678', 'el cajero ve el documento enmascarado');
select is((select can_view_identity from lending_api.v_client_detail where code = 'CL-000001'), false, 'cajero: can_view_identity = false');
select is((select count(*)::int from lending.client_identities), 0, 'el cajero no recibe filas de client_identities');
select is((select count(*)::int from lending.client_documents), 0, 'el cajero no recibe documentos KYC');
select is((select full_name from lending_api.v_client_detail where code = 'CL-000001'), 'María Elena Hernández', 'el cajero ve el resto de la ficha');

select tests.login('c0000000-0000-0000-0000-00000000000e');   -- auditor
select is((select doc_number from lending_api.v_client_detail where code = 'CL-000001'), null, 'el auditor NO recibe el número de documento');
select is((select doc_masked from lending_api.v_client_detail where code = 'CL-000001'), '*****5678', 'el auditor ve el documento enmascarado');

-- La bitácora (que lee el auditor) no contiene el número de documento
select tests.logout();
select is(
  (select count(*)::int from lending.audit_log
    where org_id = (select id from _a)
      and (coalesce(after::text, '') like '%01234567%' or coalesce(after::text, '') like '%012345678%'
           or coalesce(after::text, '') like '%doc_number%' or coalesce(before::text, '') like '%doc_number%')),
  0, 'la bitácora no guarda doc_number ni su hash');
select cmp_ok((select count(*)::int from lending.audit_log where org_id = (select id from _a) and action = 'create_client'), '=', 2, 'la bitácora registra create_client');

-- ---------------------------------------------------------------- aislamiento
select tests.login('c0000000-0000-0000-0000-00000000000f');   -- dueño de B
select is((select count(*)::int from lending_api.v_clients), 1, 'B solo ve su propio cliente');
select is((select count(*)::int from lending_api.v_clients where org_id = (select id from _a)), 0, 'B no ve clientes de A');
select is((select count(*)::int from lending_api.v_client_detail where org_id = (select id from _a)), 0, 'B no ve el detalle de clientes de A');
select is((select count(*)::int from lending.client_identities where org_id = (select id from _a)), 0, 'B no ve identidades de A');
select throws_like(
  format($$select * from lending_api.search_clients(%L, 'Mar')$$, (select id from _a)),
  'LND003%', 'B no puede buscar clientes de A');
select tests.login('c0000000-0000-0000-0000-00000000000c');   -- officer de A
select is((select count(*)::int from lending_api.v_clients where org_id = (select id from _b)), 0, 'A no ve clientes de B');

-- ---------------------------------------------------------------- sin escritura directa
select tests.login('c0000000-0000-0000-0000-00000000000a');
select throws_ok($$update lending.clients set full_name = 'hack'$$, '42501', null, 'UPDATE directo a clients se rechaza');
select throws_ok($$delete from lending.client_identities$$, '42501', null, 'DELETE directo a client_identities se rechaza');
select throws_ok(
  format($$insert into lending.clients (org_id, code, full_name) values (%L, 'CL-X', 'Hack')$$, (select id from _a)),
  '42501', null, 'INSERT directo a clients se rechaza');
select throws_ok($$select lending.doc_hash('1')$$, '42501', null, 'authenticated no ejecuta las funciones internas de documentos');
select tests.anon();
select throws_ok($$select * from lending_api.v_clients$$, '42501', null, 'anon no lee v_clients');

-- ---------------------------------------------------------------- editar
select tests.login('c0000000-0000-0000-0000-00000000000c');
select lives_ok(
  format($$select lending_api.upsert_client(%L, gen_random_uuid(), jsonb_build_object('id', %L::text, 'phone', '+503 7999-0000'))$$,
    (select id from _a), (select r ->> 'client_id' from _c1)),
  'officer edita solo el teléfono (edición parcial)');
select is((select phone from lending_api.v_client_detail where code = 'CL-000001'), '+503 7999-0000', 'el teléfono cambió');
select is((select full_name || '|' || doc_masked from lending_api.v_client_detail where code = 'CL-000001'), 'María Elena Hernández|*****5678', 'nombre y documento no cambiaron');
select lives_ok(
  format($$select lending_api.upsert_client(%L, gen_random_uuid(), jsonb_build_object('id', %L::text), null,
            '[{"name":"Solo Una","phone":"7000-3333"}]')$$, (select id from _a), (select r ->> 'client_id' from _c1)),
  'reemplazar referencias');
select is((select jsonb_array_length(client_references) from lending_api.v_client_detail where code = 'CL-000001'), 1, 'ahora hay 1 referencia');
select throws_like(
  format($$select lending_api.upsert_client(%L, gen_random_uuid(), jsonb_build_object('id', %L::text), null, '[{"name":"a1 a1"},{"name":"a2 a2"},{"name":"a3 a3"},{"name":"a4 a4"},{"name":"a5 a5"},{"name":"a6 a6"}]')$$,
    (select id from _a), (select r ->> 'client_id' from _c1)),
  'LND006%', 'más de 5 referencias se rechaza');
select lives_ok(
  format($$select lending_api.upsert_client(%L, gen_random_uuid(), jsonb_build_object('id', %L::text), '{"doc_type":"DUI","doc_number":"09876543-2"}')$$,
    (select id from _a), (select r ->> 'client_id' from _c1)),
  'cambiar el documento');
select is((select doc_number from lending_api.v_client_detail where code = 'CL-000001'), '09876543-2', 'el documento nuevo quedó guardado');
select is((select doc_masked from lending_api.v_client_detail where code = 'CL-000001'), '*****5432', 'y el enmascarado se actualizó');
select throws_like(
  format($$select lending_api.upsert_client(%L, gen_random_uuid(), jsonb_build_object('id', %L::text), '{"doc_type":"NIT","doc_number":"06140101901013"}')$$,
    (select id from _a), (select r ->> 'client_id' from _c1)),
  'LND006%CL-000002%', 'no se puede tomar el documento de otro cliente');

-- ---------------------------------------------------------------- estado
select throws_like(
  format($$select lending_api.set_client_status(%L, gen_random_uuid(), %L, 'blocked', '')$$, (select id from _a), (select r ->> 'client_id' from _c1)),
  'LND006%', 'bloquear exige motivo');
select lives_ok(
  format($$select lending_api.set_client_status(%L, gen_random_uuid(), %L, 'blocked', 'Mora en otra financiera')$$, (select id from _a), (select r ->> 'client_id' from _c1)),
  'officer bloquea a un cliente con motivo');
select is((select status from lending_api.v_clients where code = 'CL-000001'), 'blocked', 'estado = blocked');
select tests.login('c0000000-0000-0000-0000-00000000000d');
select throws_like(
  format($$select lending_api.set_client_status(%L, gen_random_uuid(), %L, 'active')$$, (select id from _a), (select r ->> 'client_id' from _c1)),
  'LND003%', 'el cajero no cambia el estado de un cliente');
select tests.login('c0000000-0000-0000-0000-00000000000c');
select lives_ok(
  format($$select lending_api.set_client_status(%L, gen_random_uuid(), %L, 'active')$$, (select id from _a), (select r ->> 'client_id' from _c1)),
  'reactivar no exige motivo');
select throws_like(
  format($$select lending_api.set_client_status(%L, gen_random_uuid(), %L, 'inventado', 'x')$$, (select id from _a), (select r ->> 'client_id' from _c1)),
  'LND006%', 'estado inválido se rechaza');

-- ---------------------------------------------------------------- documentos KYC
select tests.logout();
insert into storage.objects (bucket_id, name) values
  ('lending-kyc', (select id from _a) || '/' || (select r ->> 'client_id' from _c1) || '/dui-frente.jpg');
select tests.login('c0000000-0000-0000-0000-00000000000c');
select throws_like(
  format($$select lending_api.register_client_document(%L, gen_random_uuid(), %L, 'id_front', %L, 'image/jpeg', 1000)$$,
    (select id from _a), (select r ->> 'client_id' from _c1), (select id from _a) || '/' || (select r ->> 'client_id' from _c1) || '/no-existe.jpg'),
  'LND006%', 'un archivo que no está en el bucket se rechaza');
select throws_like(
  format($$select lending_api.register_client_document(%L, gen_random_uuid(), %L, 'id_front', %L, 'image/jpeg', 1000)$$,
    (select id from _a), (select r ->> 'client_id' from _c1), (select id from _b) || '/' || (select r ->> 'client_id' from _c1) || '/dui-frente.jpg'),
  'LND006%', 'una ruta de otra organización se rechaza');
select throws_like(
  format($$select lending_api.register_client_document(%L, gen_random_uuid(), %L, 'id_front', %L, 'image/jpeg', 1000)$$,
    (select id from _a), (select r ->> 'client_id' from _c1), (select id from _a) || '/' || (select r ->> 'client_id' from _c1) || '/../x.jpg'),
  'LND006%', 'ruta con .. se rechaza');
select throws_like(
  format($$select lending_api.register_client_document(%L, gen_random_uuid(), %L, 'id_front', %L, 'text/html', 1000)$$,
    (select id from _a), (select r ->> 'client_id' from _c1), (select id from _a) || '/' || (select r ->> 'client_id' from _c1) || '/dui-frente.jpg'),
  'LND006%', 'un tipo MIME no permitido se rechaza');
select throws_like(
  format($$select lending_api.register_client_document(%L, gen_random_uuid(), %L, 'id_front', %L, 'image/jpeg', 99999999)$$,
    (select id from _a), (select r ->> 'client_id' from _c1), (select id from _a) || '/' || (select r ->> 'client_id' from _c1) || '/dui-frente.jpg'),
  'LND006%', 'un archivo de más de 10 MB se rechaza');
select lives_ok(
  format($$select lending_api.register_client_document(%L, gen_random_uuid(), %L, 'id_front', %L, 'image/jpeg', 123456)$$,
    (select id from _a), (select r ->> 'client_id' from _c1), (select id from _a) || '/' || (select r ->> 'client_id' from _c1) || '/dui-frente.jpg'),
  'officer registra un documento ya subido');
select throws_like(
  format($$select lending_api.register_client_document(%L, gen_random_uuid(), %L, 'id_front', %L, 'image/jpeg', 123456)$$,
    (select id from _a), (select r ->> 'client_id' from _c1), (select id from _a) || '/' || (select r ->> 'client_id' from _c1) || '/dui-frente.jpg'),
  'LND006%', 'registrar dos veces la misma ruta se rechaza');
select is((select jsonb_array_length(documents) from lending_api.v_client_detail where code = 'CL-000001'), 1, 'officer ve 1 documento en la ficha');
select tests.login('c0000000-0000-0000-0000-00000000000d');
select is((select jsonb_array_length(documents) from lending_api.v_client_detail where code = 'CL-000001'), 0, 'el cajero no ve los documentos KYC');
select throws_like(
  format($$select lending_api.register_client_document(%L, gen_random_uuid(), %L, 'id_back', %L, 'image/jpeg', 1000)$$,
    (select id from _a), (select r ->> 'client_id' from _c1), (select id from _a) || '/' || (select r ->> 'client_id' from _c1) || '/dui-frente.jpg'),
  'LND003%', 'el cajero no registra documentos');

-- ---------------------------------------------------------------- búsqueda
select tests.login('c0000000-0000-0000-0000-00000000000c');
select is((select count(*)::int from lending_api.search_clients((select id from _a), null)), 2, 'sin texto: todos los clientes');
select is((select code from lending_api.search_clients((select id from _a), 'MARÍA')), 'CL-000001', 'búsqueda por nombre (sin distinguir mayúsculas)');
select is((select code from lending_api.search_clients((select id from _a), 'cl-000002')), 'CL-000002', 'búsqueda por código');
select is((select code from lending_api.search_clients((select id from _a), '09876543-2')), 'CL-000001', 'búsqueda por documento completo');
select is((select code from lending_api.search_clients((select id from _a), '5432')), 'CL-000001', 'officer: búsqueda parcial por documento');
select is((select count(*)::int from lending_api.search_clients((select id from _a), null, 'blocked')), 0, 'filtro de estado');
select tests.login('c0000000-0000-0000-0000-00000000000d');   -- cajero
select is((select code from lending_api.search_clients((select id from _a), '09876543-2')), 'CL-000001', 'cajero: documento completo exacto encuentra al cliente');
select is((select count(*)::int from lending_api.search_clients((select id from _a), '5432')), 0, 'cajero: la búsqueda parcial por documento no devuelve nada');
select is((select count(*)::int from lending_api.search_clients((select id from _a), 'Juan')), 1, 'cajero: busca por nombre');

select * from finish();
rollback;
