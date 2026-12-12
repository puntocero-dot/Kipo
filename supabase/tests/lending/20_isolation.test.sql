-- Kipo Créditos F0 — aislamiento entre organizaciones, visibilidad por rol y anon.
-- Dos organizaciones sintéticas (A y B) con usuarios sintéticos.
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
  ('b0000000-0000-0000-0000-00000000000a', 'owner@a.test'),
  ('b0000000-0000-0000-0000-00000000000b', 'owner@b.test'),
  ('b0000000-0000-0000-0000-00000000000c', 'cashier@a.test'),
  ('b0000000-0000-0000-0000-00000000000d', 'auditor@a.test'),
  ('b0000000-0000-0000-0000-00000000000e', 'nobody@x.test');

insert into lending.org_creators (auth_user_id) values
  ('b0000000-0000-0000-0000-00000000000a'),
  ('b0000000-0000-0000-0000-00000000000b');

select plan(28);

-- Contexto compartido: ids de las dos organizaciones.
create table tests.ctx (name text primary key, id uuid not null);
grant select on tests.ctx to anon, authenticated;

select tests.login('b0000000-0000-0000-0000-00000000000a');
create temp table _a_tmp as
  select (lending_api.create_organization('Org A', gen_random_uuid()) ->> 'org_id')::uuid as id;
select tests.login('b0000000-0000-0000-0000-00000000000b');
create temp table _b_tmp as
  select (lending_api.create_organization('Org B', gen_random_uuid()) ->> 'org_id')::uuid as id;
select tests.logout();
insert into tests.ctx select 'a', id from _a_tmp;
insert into tests.ctx select 'b', id from _b_tmp;
create view tests._a as select id from tests.ctx where name = 'a';
create view tests._b as select id from tests.ctx where name = 'b';
grant select on tests._a, tests._b to anon, authenticated;

insert into lending.members (org_id, auth_user_id, role, display_name) values
  ((select id from tests._a), 'b0000000-0000-0000-0000-00000000000c', 'cashier', 'Cajero A'),
  ((select id from tests._a), 'b0000000-0000-0000-0000-00000000000d', 'auditor', 'Auditor A');
insert into lending.invitations (org_id, code, role, expires_at)
values ((select id from tests._a), 'SECRETCODE01', 'officer', now() + interval '1 day'),
       ((select id from tests._b), 'SECRETCODE02', 'officer', now() + interval '1 day');

-- ---------------------------------------------------------------- aislamiento A vs B
select tests.login('b0000000-0000-0000-0000-00000000000a');
select is((select count(*)::int from lending.organizations), 1, 'A ve solo su organización en la tabla');
select is((select id from lending.organizations), (select id from tests._a), 'y es la suya');
select is((select count(*)::int from lending_api.v_my_organizations), 1, 'A ve 1 organización en la vista');
select is((select count(*)::int from lending.members where org_id = (select id from tests._b)), 0, 'A no ve miembros de B');
select is((select count(*)::int from lending.members), 3, 'A ve los 3 miembros de su organización');
select is((select count(*)::int from lending_api.v_members where org_id = (select id from tests._b)), 0, 'A no ve miembros de B en la vista');
select is((select count(*)::int from lending.audit_log where org_id = (select id from tests._b)), 0, 'A no ve la bitácora de B');
select cmp_ok((select count(*)::int from lending.audit_log), '>', 0, 'A sí ve la bitácora de la suya');
select is((select count(*)::int from lending.counters where org_id = (select id from tests._b)), 0, 'A no ve contadores de B');
select is((select count(*)::int from lending.idempotency), 0, 'nadie lee la tabla de idempotencia por la API');
select is((select count(*)::int from lending_api.v_invitations), 1, 'A solo ve sus invitaciones');
select throws_like(
  format($$select lending_api.update_organization_settings(%L, gen_random_uuid(), '{"grace_days": 1}')$$, (select id from tests._b)),
  'LND003%', 'A no puede configurar la organización B');
select throws_like(
  format($$select lending_api.create_invitation(%L, gen_random_uuid(), 'cashier')$$, (select id from tests._b)),
  'LND003%', 'A no puede invitar a la organización B');
select throws_like(
  format($$select lending_api.set_member_role(%L, gen_random_uuid(), %L, 'admin')$$, (select id from tests._b),
    (select id from lending.members where org_id = (select id from tests._a) limit 1)),
  'LND003%', 'A no puede cambiar roles en B');

select tests.login('b0000000-0000-0000-0000-00000000000b');
select is((select count(*)::int from lending.organizations), 1, 'B ve solo la suya');
select is((select id from lending.organizations), (select id from tests._b), 'y es la suya (B)');
select is((select count(*)::int from lending.members), 1, 'B ve solo sus miembros');

-- ---------------------------------------------------------------- por rol dentro de A
select tests.login('b0000000-0000-0000-0000-00000000000c');  -- cashier
select is((select count(*)::int from lending.organizations), 1, 'el cajero ve la organización');
select is((select count(*)::int from lending.audit_log), 0, 'el cajero NO ve la bitácora');
select is((select count(*)::int from lending_api.v_invitations), 0, 'el cajero NO ve invitaciones');

select tests.login('b0000000-0000-0000-0000-00000000000d');  -- auditor
select cmp_ok((select count(*)::int from lending_api.v_audit_log), '>', 0, 'el auditor SÍ ve la bitácora');
select is((select count(*)::int from lending_api.v_invitations), 0, 'el auditor NO ve invitaciones');

-- ---------------------------------------------------------------- sin acceso directo de escritura
select tests.login('b0000000-0000-0000-0000-00000000000a');
select throws_ok($$update lending.organizations set name = 'hack'$$, '42501', null, 'UPDATE directo se rechaza');
select throws_ok($$delete from lending.members$$, '42501', null, 'DELETE directo se rechaza');
select throws_ok(
  format($$insert into lending.members (org_id, auth_user_id, role, display_name) values (%L, 'b0000000-0000-0000-0000-00000000000e', 'owner', 'x')$$, (select id from tests._a)),
  '42501', null, 'INSERT directo se rechaza');

-- ---------------------------------------------------------------- anon y ajenos
select tests.anon();
select throws_ok($$select * from lending.organizations$$, '42501', null, 'anon no lee tablas de lending');
select throws_ok($$select * from lending_api.v_my_organizations$$, '42501', null, 'anon no lee vistas de lending_api');

select tests.login('b0000000-0000-0000-0000-00000000000e');  -- sin membresías
select is((select count(*)::int from lending_api.v_my_organizations), 0, 'una persona sin membresías no ve nada');

select * from finish();
rollback;
