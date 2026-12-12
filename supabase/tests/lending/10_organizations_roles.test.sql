-- Kipo Créditos F0 — create_organization, MFA, idempotencia, roles y miembros.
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
  ('a0000000-0000-0000-0000-00000000000a', 'owner@a.test'),
  ('a0000000-0000-0000-0000-00000000000b', 'admin@a.test'),
  ('a0000000-0000-0000-0000-00000000000c', 'officer@a.test'),
  ('a0000000-0000-0000-0000-00000000000d', 'cashier@a.test'),
  ('a0000000-0000-0000-0000-00000000000e', 'auditor@a.test'),
  ('a0000000-0000-0000-0000-00000000000f', 'invitee@a.test'),
  ('a0000000-0000-0000-0000-000000000010', 'greedy@a.test');

insert into lending.org_creators (auth_user_id) values
  ('a0000000-0000-0000-0000-00000000000a'),
  ('a0000000-0000-0000-0000-000000000010');

select plan(53);

-- ---------------------------------------------------------------- create_organization
select tests.anon();
select throws_ok(
  $$select lending_api.create_organization('X Org', gen_random_uuid())$$,
  '42501', null, 'anon no puede ejecutar create_organization');

select tests.logout();
select set_config('request.jwt.claims', '', true);
set local role authenticated;
select throws_like(
  $$select lending_api.create_organization('Sin sesión', gen_random_uuid())$$,
  'LND002%', 'sin sesión: LND002');

select tests.login('a0000000-0000-0000-0000-00000000000a', 'aal1');
select throws_like(
  $$select lending_api.create_organization('Sin MFA', gen_random_uuid())$$,
  'LND004%', 'crear organización con sesión aal1 se rechaza (LND004)');

select tests.login('a0000000-0000-0000-0000-00000000000f');
select throws_like(
  $$select lending_api.create_organization('No autorizado', gen_random_uuid())$$,
  'LND014%', 'usuario fuera de org_creators no puede crear organizaciones (LND014)');
select is((select count(*)::int from lending.org_creators), 0,
  'un usuario no autorizado no ve filas de org_creators');

select tests.login('a0000000-0000-0000-0000-00000000000a');
select throws_like(
  $$select lending_api.create_organization('A', gen_random_uuid())$$,
  'LND006%', 'nombre demasiado corto: LND006');
select throws_like(
  $$select lending_api.create_organization('Org mala', gen_random_uuid(), null, 'SVX')$$,
  'LND006%', 'país inválido: LND006');
select throws_like(
  $$select lending_api.create_organization('Org mala', gen_random_uuid(), null, 'SV', 'USD', 'Mars/Phobos')$$,
  'LND006%', 'zona horaria inválida: LND006');

create temp table _org as
  select (lending_api.create_organization(
            'Prestamos Alfa', 'a1111111-1111-1111-1111-111111111111', 'Alfa S.A. de C.V.'
          ) ->> 'org_id')::uuid as id;
grant select on _org to anon, authenticated;

select tests.logout();
select is((select count(*)::int from lending.organizations), 1, 'se creó una organización');
select is(
  (select country || '/' || currency || '/' || timezone from lending.organizations),
  'SV/USD/America/El_Salvador', 'defaults: país SV, moneda USD, zona America/El_Salvador');
select is(
  (select m.role || ':' || m.status from lending.members m where m.auth_user_id = 'a0000000-0000-0000-0000-00000000000a'),
  'owner:active', 'el creador queda como owner activo');
select is((select count(*)::int from lending.counters), 4, 'se sembraron los 4 contadores');
select is((select count(*)::int from lending.counters where next = 1), 4, 'contadores arrancan en 1');
select is(
  (select (settings ->> 'require_mfa')::boolean::text || (settings ->> 'dual_control') || (settings ->> 'late_interest_enabled')
     from lending.organizations),
  'truefalsefalse', 'defaults de settings: MFA obligatorio, doble control y mora apagados');

-- Idempotencia
select tests.login('a0000000-0000-0000-0000-00000000000a');
select is(
  (lending_api.create_organization('Prestamos Alfa', 'a1111111-1111-1111-1111-111111111111') ->> 'replayed')::boolean,
  true, 'misma llave: se devuelve la organización existente (replayed)');
select tests.logout();
select is((select count(*)::int from lending.organizations), 1, 'misma llave dos veces = una sola organización');

-- Tope de 3 organizaciones por persona
select tests.login('a0000000-0000-0000-0000-000000000010');
select lives_ok($$select lending_api.create_organization('G1', gen_random_uuid())$$, 'organización 1 de 3');
select lives_ok($$select lending_api.create_organization('G2', gen_random_uuid())$$, 'organización 2 de 3');
select lives_ok($$select lending_api.create_organization('G3', gen_random_uuid())$$, 'organización 3 de 3');
select throws_like($$select lending_api.create_organization('G4', gen_random_uuid())$$, 'LND013%', 'la cuarta se rechaza (LND013)');

-- ---------------------------------------------------------------- miembros de prueba
-- Altas directas como superusuario (el flujo normal es accept_invitation).
select tests.logout();
insert into lending.members (org_id, auth_user_id, role, display_name)
select id, 'a0000000-0000-0000-0000-00000000000b', 'admin', 'Admin A' from _org;
insert into lending.members (org_id, auth_user_id, role, display_name)
select id, 'a0000000-0000-0000-0000-00000000000c', 'officer', 'Asesor A' from _org;
insert into lending.members (org_id, auth_user_id, role, display_name)
select id, 'a0000000-0000-0000-0000-00000000000d', 'cashier', 'Cajero A' from _org;
insert into lending.members (org_id, auth_user_id, role, display_name)
select id, 'a0000000-0000-0000-0000-00000000000e', 'auditor', 'Auditor A' from _org;

-- ---------------------------------------------------------------- update_organization_settings
select tests.login('a0000000-0000-0000-0000-00000000000a', 'aal1');
select throws_like(
  format($$select lending_api.update_organization_settings(%L, gen_random_uuid(), '{"grace_days": 5}')$$, (select id from _org)),
  'LND004%', 'escribir con aal1 se rechaza cuando require_mfa (LND004)');

select tests.login('a0000000-0000-0000-0000-00000000000a');
select lives_ok(
  format($$select lending_api.update_organization_settings(%L, gen_random_uuid(), '{"grace_days": 5, "receipt_footer": "Gracias"}', 'prueba')$$, (select id from _org)),
  'owner actualiza settings');
select tests.logout();
select is((select (settings ->> 'grace_days') from lending.organizations where id = (select id from _org)), '5', 'el cambio quedó guardado');

select tests.login('a0000000-0000-0000-0000-00000000000a');
select throws_like(
  format($$select lending_api.update_organization_settings(%L, gen_random_uuid(), '{"late_interest_enabled": true}')$$, (select id from _org)),
  'LND006%', 'la mora no se activa por update_organization_settings');
select throws_like(
  format($$select lending_api.update_organization_settings(%L, gen_random_uuid(), '{"inventada": 1}')$$, (select id from _org)),
  'LND006%', 'clave de settings desconocida: LND006');
select throws_like(
  format($$select lending_api.update_organization_settings(%L, gen_random_uuid(), '{"grace_days": 99}')$$, (select id from _org)),
  'LND006%', 'días de gracia fuera de rango: LND006');
select tests.login('a0000000-0000-0000-0000-000000000010');
select throws_like(
  format($$select lending_api.update_organization_settings(%L, gen_random_uuid(), '{"dual_control": true}')$$,
    (select id from lending.organizations where name = 'G1')),
  'LND009%', 'doble control con 1 solo admin/owner se rechaza (LND009)');
select tests.login('a0000000-0000-0000-0000-00000000000a');
select lives_ok(
  format($$select lending_api.update_organization_settings(%L, gen_random_uuid(), '{"dual_control": true}')$$, (select id from _org)),
  'doble control con 2 admins activos se permite');
select lives_ok(
  format($$select lending_api.update_organization_settings(%L, gen_random_uuid(), '{"dual_control": false}')$$, (select id from _org)),
  'y se puede volver a apagar');

-- Roles: admin puede configuración operativa pero no la de seguridad
select tests.login('a0000000-0000-0000-0000-00000000000b');
select lives_ok(
  format($$select lending_api.update_organization_settings(%L, gen_random_uuid(), '{"receipt_footer": "Admin"}')$$, (select id from _org)),
  'admin cambia el pie del recibo');
select throws_like(
  format($$select lending_api.update_organization_settings(%L, gen_random_uuid(), '{"require_mfa": false}')$$, (select id from _org)),
  'LND003%', 'admin NO puede apagar MFA (solo owner)');

-- officer, cashier y auditor no configuran
select tests.login('a0000000-0000-0000-0000-00000000000c');
select throws_like(
  format($$select lending_api.update_organization_settings(%L, gen_random_uuid(), '{"grace_days": 1}')$$, (select id from _org)),
  'LND003%', 'officer no configura');
select tests.login('a0000000-0000-0000-0000-00000000000d');
select throws_like(
  format($$select lending_api.update_organization_settings(%L, gen_random_uuid(), '{"grace_days": 1}')$$, (select id from _org)),
  'LND003%', 'cashier no configura');
select tests.login('a0000000-0000-0000-0000-00000000000e');
select throws_like(
  format($$select lending_api.update_organization_settings(%L, gen_random_uuid(), '{"grace_days": 1}')$$, (select id from _org)),
  'LND003%', 'auditor no configura');

-- Idempotencia: llave repetida con la misma RPC = mismo resultado; con otra RPC = LND005
select tests.login('a0000000-0000-0000-0000-00000000000a');
select lives_ok(
  format($$select lending_api.update_organization_settings(%L, 'b2222222-2222-2222-2222-222222222222', '{"grace_days": 7}')$$, (select id from _org)),
  'primera ejecución con llave fija');
select is(
  (select (lending_api.update_organization_settings((select id from _org), 'b2222222-2222-2222-2222-222222222222', '{"grace_days": 9}') ->> 'replayed')::boolean),
  true, 'repetir la llave devuelve el resultado guardado sin volver a aplicar');
select tests.logout();
select is((select (settings ->> 'grace_days') from lending.organizations where id = (select id from _org)), '7', 'el segundo envío no cambió nada');
select tests.login('a0000000-0000-0000-0000-00000000000a');
select throws_like(
  format($$select lending_api.create_invitation(%L, 'b2222222-2222-2222-2222-222222222222', 'officer')$$, (select id from _org)),
  'LND005%', 'la misma llave en otra RPC se rechaza (LND005)');

-- ---------------------------------------------------------------- invitaciones
select throws_like(
  format($$select lending_api.create_invitation(%L, gen_random_uuid(), 'owner')$$, (select id from _org)),
  'LND006%', 'no se invita con rol owner');
create temp table _inv as
  select lending_api.create_invitation((select id from _org), gen_random_uuid(), 'officer', 'invitee@a.test') ->> 'code' as code;
grant select on _inv to authenticated;
select tests.login('a0000000-0000-0000-0000-00000000000c');
select throws_like(
  format($$select lending_api.create_invitation(%L, gen_random_uuid(), 'cashier')$$, (select id from _org)),
  'LND003%', 'officer no crea invitaciones');

-- otra persona (correo distinto) no puede usar una invitación con correo
select tests.login('a0000000-0000-0000-0000-000000000010');
select throws_like(
  format($$select lending_api.accept_invitation(%L, gen_random_uuid())$$, (select code from _inv)),
  'LND008%', 'invitación atada a otro correo se rechaza');
select throws_like(
  $$select lending_api.accept_invitation('NOEXISTE0000', gen_random_uuid())$$,
  'LND008%', 'código inexistente: LND008');

select tests.login('a0000000-0000-0000-0000-00000000000f');
select is(
  (lending_api.accept_invitation((select code from _inv), gen_random_uuid()) ->> 'role'),
  'officer', 'el invitado entra con el rol de la invitación');
select throws_like(
  format($$select lending_api.accept_invitation(%L, gen_random_uuid())$$, (select code from _inv)),
  'LND008%', 'una invitación usada no sirve otra vez');

-- ---------------------------------------------------------------- miembros: rol y estado
select tests.login('a0000000-0000-0000-0000-00000000000b');  -- admin
select throws_like(
  format($$select lending_api.set_member_role(%L, gen_random_uuid(), %L, 'cashier')$$,
    (select id from _org), (select id from lending.members where auth_user_id = 'a0000000-0000-0000-0000-00000000000a')),
  'LND003%', 'admin no puede cambiar a un owner');
select throws_like(
  format($$select lending_api.set_member_role(%L, gen_random_uuid(), %L, 'owner')$$,
    (select id from _org), (select id from lending.members where auth_user_id = 'a0000000-0000-0000-0000-00000000000c')),
  'LND003%', 'admin no puede asignar el rol owner');
select is(
  (lending_api.set_member_role((select id from _org), gen_random_uuid(),
    (select id from lending.members where auth_user_id = 'a0000000-0000-0000-0000-00000000000c'), 'cashier') ->> 'role'),
  'cashier', 'admin sí puede cambiar el rol de un officer');

select tests.login('a0000000-0000-0000-0000-00000000000c');  -- ahora cashier
select throws_like(
  format($$select lending_api.set_member_role(%L, gen_random_uuid(), %L, 'admin')$$,
    (select id from _org), (select id from lending.members where auth_user_id = 'a0000000-0000-0000-0000-00000000000c')),
  'LND003%', 'un cashier no puede subirse el rol');

select tests.login('a0000000-0000-0000-0000-00000000000a');  -- owner
select throws_like(
  format($$select lending_api.set_member_role(%L, gen_random_uuid(), %L, 'admin')$$,
    (select id from _org), (select id from lending.members where auth_user_id = 'a0000000-0000-0000-0000-00000000000a')),
  'LND009%', 'no se puede degradar al último owner');
select throws_like(
  format($$select lending_api.set_member_status(%L, gen_random_uuid(), %L, 'suspended')$$,
    (select id from _org), (select id from lending.members where auth_user_id = 'a0000000-0000-0000-0000-00000000000a')),
  'LND009%', 'no se puede suspender al último owner');
select lives_ok(
  format($$select lending_api.set_member_status(%L, gen_random_uuid(), %L, 'suspended')$$,
    (select id from _org), (select id from lending.members where auth_user_id = 'a0000000-0000-0000-0000-00000000000d')),
  'owner suspende al cajero');

select tests.login('a0000000-0000-0000-0000-00000000000d');  -- cajero suspendido
select is((select count(*)::int from lending.organizations), 0, 'un miembro suspendido deja de ver la organización');
select throws_like(
  format($$select lending_api.update_organization_settings(%L, gen_random_uuid(), '{"grace_days": 2}')$$, (select id from _org)),
  'LND003%', 'un miembro suspendido no puede operar');

select * from finish();
rollback;
