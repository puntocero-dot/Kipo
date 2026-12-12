-- Kipo Créditos F0 — bitácora, inmutabilidad (triggers genéricos) e idempotencia.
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
  ('c0000000-0000-0000-0000-00000000000a', 'owner@c.test');

insert into lending.org_creators (auth_user_id) values
  ('c0000000-0000-0000-0000-00000000000a');

select plan(14);

select tests.login('c0000000-0000-0000-0000-00000000000a');
create temp table _o as
  select (lending_api.create_organization('Org C', gen_random_uuid()) ->> 'org_id')::uuid as id;
select tests.login('c0000000-0000-0000-0000-00000000000a');
create temp table _i as
  select lending_api.create_invitation((select id from _o), gen_random_uuid(), 'officer') ->> 'code' as code;
select tests.logout();

-- ---------------------------------------------------------------- bitácora
select cmp_ok((select count(*)::int from lending.audit_log where org_id = (select id from _o)), '>=', 5,
  'la creación de la organización dejó rastro en la bitácora');
select is(
  (select count(*)::int from lending.audit_log
    where org_id = (select id from _o) and action = 'create_organization' and actor = 'c0000000-0000-0000-0000-00000000000a'),
  1, 'entrada semántica create_organization con el actor correcto');
select ok(
  exists (select 1 from lending.audit_log where org_id = (select id from _o) and entity = 'members' and action = 'insert'),
  'el trigger genérico registró el alta del miembro');
select is(
  (select count(*)::int from lending.audit_log
    where org_id = (select id from _o) and (after ? 'code' or before ? 'code' or after ? 'result')),
  0, 'la bitácora no guarda códigos de invitación ni resultados de idempotencia');
select ok(
  exists (select 1 from lending.audit_log where org_id = (select id from _o) and action = 'create_invitation'),
  'la invitación quedó en la bitácora');
select ok(
  exists (select 1 from lending.audit_log where org_id = (select id from _o) and entity = 'invitations' and action = 'insert'),
  'el trigger genérico registró la invitación (sin el código)');

-- ---------------------------------------------------------------- inmutabilidad
select throws_like($$update lending.audit_log set action = 'x'$$, 'LND012%', 'UPDATE en audit_log se rechaza (aun siendo superusuario)');
select throws_like($$delete from lending.audit_log$$, 'LND012%', 'DELETE en audit_log se rechaza');
select throws_like($$truncate lending.audit_log$$, 'LND012%', 'TRUNCATE en audit_log se rechaza');

-- El trigger genérico sirve para cualquier tabla futura de solo anexado
create table tests.ledger (id serial primary key, amount numeric(14,2) not null);
create trigger trg_immutable before update or delete on tests.ledger
  for each row execute function lending.forbid_mutation();
insert into tests.ledger (amount) values (10.00);
select lives_ok($$insert into tests.ledger (amount) values (5.00)$$, 'INSERT sí se permite en tabla de solo anexado');
select throws_like($$update tests.ledger set amount = 99$$, 'LND012%', 'UPDATE en tabla con trigger genérico se rechaza');
select throws_like($$delete from tests.ledger$$, 'LND012%', 'DELETE en tabla con trigger genérico se rechaza');

-- ---------------------------------------------------------------- bitácora genérica en una tabla nueva
create table lending.t_demo (id uuid primary key default gen_random_uuid(), org_id uuid not null, note text);
create trigger trg_audit after insert or update or delete on lending.t_demo
  for each row execute function lending.audit_trigger();
insert into lending.t_demo (org_id, note) values ((select id from _o), 'a');
update lending.t_demo set note = 'b';
select is(
  (select string_agg(action, ',' order by id) from lending.audit_log where entity = 't_demo'),
  'insert,update', 'el trigger de bitácora genérico registra insert y update de cualquier tabla');
select is(
  (select (before ->> 'note') || '>' || (after ->> 'note') from lending.audit_log where entity = 't_demo' and action = 'update'),
  'a>b', 'guarda antes y después');

select * from finish();
rollback;
