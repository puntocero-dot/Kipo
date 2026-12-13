-- Kipo Créditos F1 — bucket privado `lending-kyc` y sus políticas de Storage.
-- Requiere el esquema `storage` (en Supabase local/CI ya existe; en la
-- validación con PostgreSQL pelado se usa un stub mínimo de buckets/objects).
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
  ('d0000000-0000-0000-0000-00000000000a', 'owner@a.test'),
  ('d0000000-0000-0000-0000-00000000000c', 'officer@a.test'),
  ('d0000000-0000-0000-0000-00000000000d', 'cashier@a.test'),
  ('d0000000-0000-0000-0000-00000000000e', 'auditor@a.test'),
  ('d0000000-0000-0000-0000-00000000000f', 'owner@b.test');
insert into lending.org_creators (auth_user_id) values
  ('d0000000-0000-0000-0000-00000000000a'),
  ('d0000000-0000-0000-0000-00000000000f');

select plan(23);

select tests.login('d0000000-0000-0000-0000-00000000000a');
create temp table _a as select (lending_api.create_organization('Org A', gen_random_uuid()) ->> 'org_id')::uuid as id;
select tests.login('d0000000-0000-0000-0000-00000000000f');
create temp table _b as select (lending_api.create_organization('Org B', gen_random_uuid()) ->> 'org_id')::uuid as id;
select tests.logout();
grant select on _a, _b to anon, authenticated;
insert into lending.members (org_id, auth_user_id, role, display_name) values
  ((select id from _a), 'd0000000-0000-0000-0000-00000000000c', 'officer', 'Asesor A'),
  ((select id from _a), 'd0000000-0000-0000-0000-00000000000d', 'cashier', 'Cajero A'),
  ((select id from _a), 'd0000000-0000-0000-0000-00000000000e', 'auditor', 'Auditor A');
select tests.login('d0000000-0000-0000-0000-00000000000c');
create temp table _c as
  select (lending_api.upsert_client((select id from _a), gen_random_uuid(), '{"full_name":"Cliente KYC"}',
    '{"doc_type":"DUI","doc_number":"01234567-8"}') ->> 'client_id')::uuid as id;
select tests.logout();
grant select on _c to anon, authenticated;

-- ---------------------------------------------------------------- configuración del bucket
select is((select public from storage.buckets where id = 'lending-kyc'), false, 'el bucket lending-kyc es privado');
select is((select file_size_limit from storage.buckets where id = 'lending-kyc'), 10485760::bigint, 'límite de 10 MB por archivo');
select is((select allowed_mime_types from storage.buckets where id = 'lending-kyc'),
  array['image/jpeg', 'image/png', 'image/webp', 'application/pdf'], 'solo JPG, PNG, WEBP y PDF');

-- ---------------------------------------------------------------- subir
select tests.login('d0000000-0000-0000-0000-00000000000c');   -- officer, aal2
select lives_ok(
  format($$insert into storage.objects (bucket_id, name) values ('lending-kyc', %L)$$, (select id from _a) || '/' || (select id from _c) || '/dui-frente.jpg'),
  'officer sube un archivo a {org}/{cliente}/archivo');
select throws_ok(
  format($$insert into storage.objects (bucket_id, name) values ('lending-kyc', %L)$$, (select id from _a) || '/' || gen_random_uuid() || '/x.jpg'),
  '42501', null, 'no se sube bajo un cliente que no existe');
select throws_ok(
  format($$insert into storage.objects (bucket_id, name) values ('lending-kyc', %L)$$, (select id from _a) || '/' || (select id from _c) || '/sub/x.jpg'),
  '42501', null, 'no se admiten subcarpetas extra');
select throws_ok(
  format($$insert into storage.objects (bucket_id, name) values ('lending-kyc', %L)$$, (select id from _b) || '/' || (select id from _c) || '/x.jpg'),
  '42501', null, 'no se sube a la carpeta de otra organización');
select throws_ok(
  $$insert into storage.objects (bucket_id, name) values ('lending-kyc', 'suelto.jpg')$$,
  '42501', null, 'no se sube a la raíz del bucket');

select tests.login('d0000000-0000-0000-0000-00000000000c', 'aal1');
select throws_ok(
  format($$insert into storage.objects (bucket_id, name) values ('lending-kyc', %L)$$, (select id from _a) || '/' || (select id from _c) || '/aal1.jpg'),
  '42501', null, 'sin aal2 no se sube (la organización exige MFA)');

select tests.login('d0000000-0000-0000-0000-00000000000d');   -- cajero
select throws_ok(
  format($$insert into storage.objects (bucket_id, name) values ('lending-kyc', %L)$$, (select id from _a) || '/' || (select id from _c) || '/cajero.jpg'),
  '42501', null, 'el cajero no sube documentos de identidad');
select tests.login('d0000000-0000-0000-0000-00000000000e');   -- auditor
select throws_ok(
  format($$insert into storage.objects (bucket_id, name) values ('lending-kyc', %L)$$, (select id from _a) || '/' || (select id from _c) || '/auditor.jpg'),
  '42501', null, 'el auditor no sube documentos de identidad');
select tests.login('d0000000-0000-0000-0000-00000000000f');   -- dueño de B
select throws_ok(
  format($$insert into storage.objects (bucket_id, name) values ('lending-kyc', %L)$$, (select id from _a) || '/' || (select id from _c) || '/b.jpg'),
  '42501', null, 'el dueño de B no sube a la carpeta de A');
select tests.anon();
select throws_ok(
  format($$insert into storage.objects (bucket_id, name) values ('lending-kyc', %L)$$, (select id from _a) || '/' || (select id from _c) || '/anon.jpg'),
  '42501', null, 'anon no sube');

-- ---------------------------------------------------------------- leer (firmar URLs)
select tests.login('d0000000-0000-0000-0000-00000000000c');
select is((select count(*)::int from storage.objects where bucket_id = 'lending-kyc'), 1, 'officer ve el archivo de su organización');
select tests.login('d0000000-0000-0000-0000-00000000000a');
select is((select count(*)::int from storage.objects where bucket_id = 'lending-kyc'), 1, 'owner ve el archivo');
select tests.login('d0000000-0000-0000-0000-00000000000d');
select is((select count(*)::int from storage.objects where bucket_id = 'lending-kyc'), 0, 'el cajero no ve los archivos KYC (ni puede firmar URLs de lectura)');
select tests.login('d0000000-0000-0000-0000-00000000000e');
select is((select count(*)::int from storage.objects where bucket_id = 'lending-kyc'), 0, 'el auditor no ve los archivos KYC');
select tests.login('d0000000-0000-0000-0000-00000000000f');
select is((select count(*)::int from storage.objects where bucket_id = 'lending-kyc'), 0, 'el dueño de B no ve archivos de A');
-- En Supabase real `anon` tiene SELECT sobre storage.objects y RLS filtra las
-- filas; en el stub local no tiene el permiso. Lo que importa en ambos casos:
-- anon no ve ningún archivo de lending-kyc.
select tests.logout();
create function tests.anon_kyc_count() returns int language plpgsql as $$
begin
  return (select count(*)::int from storage.objects where bucket_id = 'lending-kyc');
exception when insufficient_privilege then
  return 0;
end $$;
grant execute on function tests.anon_kyc_count() to anon;
select tests.anon();
select is(tests.anon_kyc_count(), 0, 'anon no ve ningún archivo de lending-kyc');

-- ---------------------------------------------------------------- sin sobrescribir ni borrar desde la API
select tests.login('d0000000-0000-0000-0000-00000000000c');
do $$
begin
  begin
    update storage.objects set name = name || 'x' where bucket_id = 'lending-kyc';
  exception when insufficient_privilege then null;
  end;
  begin
    delete from storage.objects where bucket_id = 'lending-kyc';
  exception when insufficient_privilege then null;
  end;
end $$;
select tests.logout();
select is((select count(*)::int from storage.objects where bucket_id = 'lending-kyc'), 1, 'ni update ni delete desde la API alteran los archivos');
select is((select name from storage.objects where bucket_id = 'lending-kyc'), (select id from _a) || '/' || (select id from _c) || '/dui-frente.jpg', 'y el nombre sigue intacto');
select is((select count(*)::int from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname like 'lending_kyc%' and cmd in ('UPDATE', 'DELETE', 'ALL')), 0,
  'no hay políticas de UPDATE/DELETE para lending-kyc');
select is((select count(*)::int from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname like 'lending_kyc%'), 2, 'solo hay dos políticas: select e insert');

select * from finish();
rollback;
