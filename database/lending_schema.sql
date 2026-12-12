-- Kipo Créditos — foto acumulada del esquema (esquemas `lending` y `lending_api`).
--
-- Es el equivalente de database/schema.sql pero SOLO para el módulo de
-- créditos; no se mezcla con el de Kipo. Es la suma, en orden, de las
-- migraciones `supabase/migrations/NNNN_lending_*.sql`. Cada migración
-- `*_lending_*` debe reflejarse aquí (ver .claude/skills/migrate/SKILL.md).
-- Es lo que se aplica en un proyecto Supabase nuevo al separar el módulo
-- (docs/creditos/PLAN.md, sección 3.5).
--
-- Fases incluidas: F0 (0028, 0029, 0030).

-- ===== 0028_lending_foundation.sql =====
-- Kipo Créditos — F0: cimientos (docs/creditos/PLAN.md, secciones 3, 4.1 y 7).
--
-- Crea los dos esquemas del módulo y todo lo que no es una RPC:
--   * `lending`      tablas, helpers, triggers. NUNCA se expone por la API.
--   * `lending_api`  vistas (security_invoker) y RPC; se crea aquí vacío y lo
--                    llena 0029_lending_api_organizations.sql.
--
-- Reglas que se cumplen aquí:
--   * Cero llaves foráneas hacia tablas de Kipo; el único punto de contacto
--     es auth.users (la identidad). Ninguna referencia a `public.*`.
--   * Todas las tablas con RLS habilitado. `authenticated` solo recibe SELECT
--     (lo necesitan las vistas security_invoker; RLS filtra por organización).
--     Ningún INSERT/UPDATE/DELETE directo; `anon` no recibe nada.
--   * Las funciones auxiliares son SECURITY DEFINER con search_path vacío y
--     nombres calificados. `authenticated` solo puede ejecutar dos auxiliares
--     de solo lectura que las políticas RLS necesitan (my_org_ids, has_role);
--     el esquema `lending` no está expuesto, así que no son llamables por REST.
--   * Códigos de error LND### (ver mobile/src/lending/api/errors.ts): el
--     mensaje de la excepción empieza con el código, p. ej. 'LND003: ...'.
--
-- Se aplica a mano en el SQL Editor de Supabase. Es idempotente.
-- Los pasos manuales (exponer `lending_api`, activar MFA TOTP) están en
-- docs/creditos/PLAN.md, sección F0.

create schema if not exists lending;
create schema if not exists lending_api;

comment on schema lending is 'Kipo Créditos: tablas y lógica interna. No exponer por la API.';
comment on schema lending_api is 'Kipo Créditos: vistas y RPC. Único esquema expuesto del módulo.';

-- Nadie hereda nada: se concede explícitamente más abajo.
revoke all on schema lending from public, anon, authenticated;
revoke all on schema lending_api from public, anon, authenticated;
grant usage on schema lending to authenticated;
grant usage on schema lending_api to authenticated;

-- Lo que se cree después en estos esquemas nace sin permisos para nadie más.
alter default privileges in schema lending revoke all on tables from public, anon, authenticated;
alter default privileges in schema lending revoke all on sequences from public, anon, authenticated;
alter default privileges in schema lending revoke execute on functions from public, anon, authenticated;
alter default privileges in schema lending_api revoke all on tables from public, anon, authenticated;
alter default privileges in schema lending_api revoke execute on functions from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Errores con código propio
-- ---------------------------------------------------------------------------
-- SQLSTATE no admite 6 caracteres, así que el código LND### va al inicio del
-- mensaje (PostgREST lo devuelve en `message`); la app lo traduce.
create or replace function lending.fail(p_code text, p_message text)
returns void
language plpgsql
set search_path = ''
as $$
begin
  raise exception '%: %', p_code, p_message using errcode = 'P0001', hint = p_code;
end;
$$;

-- ---------------------------------------------------------------------------
-- Tablas
-- ---------------------------------------------------------------------------

create table if not exists lending.organizations (
  id            uuid primary key default gen_random_uuid(),
  name          text not null check (char_length(btrim(name)) between 2 and 120),
  legal_name    text check (legal_name is null or char_length(legal_name) <= 200),
  tax_id        text check (tax_id is null or char_length(tax_id) <= 40),
  country       char(2) not null default 'SV' check (country ~ '^[A-Z]{2}$'),
  currency      char(3) not null default 'USD' check (currency ~ '^[A-Z]{3}$'),
  timezone      text not null default 'America/El_Salvador',
  status        text not null default 'active' check (status in ('active', 'suspended')),
  settings      jsonb not null default jsonb_build_object(
                  'require_mfa', true,
                  'dual_control', false,
                  'dual_control_threshold', '1000.00',
                  'late_interest_enabled', false,
                  'late_interest_enabled_on', null,
                  'grace_days', 3,
                  'legal_reserve_pct', 0,
                  'receipt_footer', ''
                ),
  closed_through date,
  -- Llave de idempotencia de create_organization (la organización aún no
  -- existe, así que no cabe en lending.idempotency, que se indexa por org).
  creation_key  uuid,
  created_at    timestamptz not null default now(),
  created_by    uuid references auth.users(id) on delete set null
);

create unique index if not exists uq_lending_org_creation_key
  on lending.organizations (created_by, creation_key) where creation_key is not null;

create table if not exists lending.members (
  id            uuid primary key default gen_random_uuid(),
  org_id        uuid not null references lending.organizations(id) on delete restrict,
  auth_user_id  uuid not null references auth.users(id) on delete restrict,
  role          text not null check (role in ('owner', 'admin', 'officer', 'cashier', 'auditor')),
  status        text not null default 'active' check (status in ('active', 'suspended')),
  display_name  text not null check (char_length(btrim(display_name)) between 1 and 120),
  created_at    timestamptz not null default now(),
  created_by    uuid,
  unique (org_id, auth_user_id)
);
create index if not exists idx_lending_members_user on lending.members (auth_user_id, org_id) where status = 'active';
create index if not exists idx_lending_members_org on lending.members (org_id);

create table if not exists lending.invitations (
  id            uuid primary key default gen_random_uuid(),
  org_id        uuid not null references lending.organizations(id) on delete restrict,
  code          text not null unique,
  role          text not null check (role in ('admin', 'officer', 'cashier', 'auditor')),
  email         text,
  expires_at    timestamptz not null,
  used_by       uuid references auth.users(id) on delete set null,
  used_at       timestamptz,
  created_at    timestamptz not null default now(),
  created_by    uuid
);
create index if not exists idx_lending_invitations_org on lending.invitations (org_id);

create table if not exists lending.counters (
  org_id        uuid not null references lending.organizations(id) on delete restrict,
  kind          text not null check (kind in ('client', 'loan', 'receipt', 'entry')),
  next          bigint not null default 1 check (next >= 1),
  primary key (org_id, kind)
);

create table if not exists lending.idempotency (
  org_id        uuid not null references lending.organizations(id) on delete restrict,
  key           uuid not null,
  rpc           text not null,
  result        jsonb not null,
  created_at    timestamptz not null default now(),
  created_by    uuid,
  primary key (org_id, key)
);

create table if not exists lending.approvals (
  id            uuid primary key default gen_random_uuid(),
  org_id        uuid not null references lending.organizations(id) on delete restrict,
  action        text not null check (action in ('disburse', 'reverse_payment', 'capital_withdrawal', 'write_off', 'post_distribution')),
  target_id     uuid,
  payload       jsonb not null default '{}'::jsonb,
  status        text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  requested_by  uuid not null,
  decided_by    uuid,
  decided_at    timestamptz,
  reason        text,
  created_at    timestamptz not null default now(),
  created_by    uuid
);
create index if not exists idx_lending_approvals_org on lending.approvals (org_id, status);

create table if not exists lending.audit_log (
  id            bigserial primary key,
  org_id        uuid not null,       -- sin FK a propósito: la bitácora sobrevive a todo
  actor         uuid,
  action        text not null,
  entity        text,
  entity_id     uuid,
  before        jsonb,
  after         jsonb,
  at            timestamptz not null default now(),
  ip            inet
);
create index if not exists idx_lending_audit_org_at on lending.audit_log (org_id, at desc);

-- ---------------------------------------------------------------------------
-- Auxiliares de identidad y roles
-- ---------------------------------------------------------------------------

-- Organizaciones donde la persona autenticada es miembro activo. SECURITY
-- DEFINER para que la política de `members` no se llame a sí misma.
create or replace function lending.my_org_ids()
returns setof uuid
language sql
stable
security definer
set search_path = ''
as $$
  select m.org_id
  from lending.members m
  where m.auth_user_id = auth.uid()
    and m.status = 'active';
$$;

create or replace function lending.has_role(p_org uuid, p_roles text[])
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from lending.members m
    where m.org_id = p_org
      and m.auth_user_id = auth.uid()
      and m.status = 'active'
      and m.role = any (p_roles)
  );
$$;

-- Exige sesión y uno de los roles; si no, LND002 / LND003.
create or replace function lending.assert_role(p_org uuid, p_roles text[])
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null then
    perform lending.fail('LND002', 'Debes iniciar sesión.');
  end if;
  if not lending.has_role(p_org, p_roles) then
    perform lending.fail('LND003', 'No tienes permiso para esta operación en esta organización.');
  end if;
end;
$$;

-- Si la organización exige MFA (settings.require_mfa, por defecto sí), la
-- sesión debe ser aal2 (TOTP verificado en esta sesión).
create or replace function lending.assert_aal2(p_org uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_require boolean;
begin
  select coalesce((o.settings ->> 'require_mfa')::boolean, true)
    into v_require
  from lending.organizations o
  where o.id = p_org;

  if coalesce(v_require, true) and coalesce(auth.jwt() ->> 'aal', '') <> 'aal2' then
    perform lending.fail('LND004', 'Esta operación requiere verificación en dos pasos (código de tu app autenticadora).');
  end if;
end;
$$;

create or replace function lending.assert_org_active(p_org uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not exists (select 1 from lending.organizations o where o.id = p_org and o.status = 'active') then
    perform lending.fail('LND007', 'La organización no existe o está suspendida.');
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Idempotencia
-- ---------------------------------------------------------------------------

-- Devuelve el resultado guardado si (org, llave) ya se ejecutó con la misma
-- RPC y la misma persona; null si es la primera vez. Serializa llamadas
-- simultáneas con la misma llave con un advisory lock de transacción.
create or replace function lending.idem_begin(p_org uuid, p_key uuid, p_rpc text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_rec lending.idempotency%rowtype;
begin
  if p_key is null then
    perform lending.fail('LND005', 'Falta la llave de idempotencia de la operación.');
  end if;

  perform pg_advisory_xact_lock(hashtextextended('lending.idem:' || p_org::text || ':' || p_key::text, 0));

  select * into v_rec from lending.idempotency i where i.org_id = p_org and i.key = p_key;
  if found then
    if v_rec.rpc <> p_rpc or v_rec.created_by is distinct from auth.uid() then
      perform lending.fail('LND005', 'La llave de idempotencia ya se usó en otra operación.');
    end if;
    return v_rec.result;
  end if;
  return null;
end;
$$;

create or replace function lending.idem_end(p_org uuid, p_key uuid, p_rpc text, p_result jsonb)
returns void
language sql
security definer
set search_path = ''
as $$
  insert into lending.idempotency (org_id, key, rpc, result, created_by)
  values (p_org, p_key, p_rpc, p_result, auth.uid());
$$;

-- ---------------------------------------------------------------------------
-- Bitácora
-- ---------------------------------------------------------------------------

-- IP del cliente según los encabezados que PostgREST pasa a la sesión.
create or replace function lending.request_ip()
returns inet
language plpgsql
stable
set search_path = ''
as $$
declare
  v_headers jsonb;
  v_raw text;
begin
  v_headers := nullif(current_setting('request.headers', true), '')::jsonb;
  v_raw := split_part(coalesce(v_headers ->> 'x-forwarded-for', ''), ',', 1);
  return nullif(btrim(v_raw), '')::inet;
exception when others then
  return null;
end;
$$;

-- Entrada semántica de las RPC ("registró pago RC-000987").
create or replace function lending.audit(
  p_org uuid, p_action text, p_entity text, p_entity_id uuid, p_before jsonb, p_after jsonb
)
returns void
language sql
security definer
set search_path = ''
as $$
  insert into lending.audit_log (org_id, actor, action, entity, entity_id, before, after, ip)
  values (p_org, auth.uid(), p_action, p_entity, p_entity_id, p_before, p_after, lending.request_ip());
$$;

-- Trigger genérico: registra cada INSERT/UPDATE/DELETE de la tabla a la que se
-- adjunte. Se adjunta a toda tabla de `lending` salvo audit_log. No guarda
-- secretos: quita `code` (invitaciones) y `result` (idempotencia).
create or replace function lending.audit_trigger()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_row jsonb;
  v_before jsonb;
  v_after jsonb;
  v_org uuid;
  v_id uuid;
begin
  if tg_op = 'DELETE' then
    v_row := to_jsonb(old);
  else
    v_row := to_jsonb(new);
  end if;

  v_org := coalesce(
    nullif(v_row ->> 'org_id', ''),
    case when tg_table_name = 'organizations' then v_row ->> 'id' end
  )::uuid;
  v_id := coalesce(nullif(v_row ->> 'id', ''), nullif(v_row ->> 'key', ''))::uuid;

  if tg_op <> 'INSERT' then v_before := to_jsonb(old) - 'code' - 'result'; end if;
  if tg_op <> 'DELETE' then v_after := to_jsonb(new) - 'code' - 'result'; end if;

  insert into lending.audit_log (org_id, actor, action, entity, entity_id, before, after, ip)
  values (v_org, auth.uid(), lower(tg_op), tg_table_name, v_id, v_before, v_after, lending.request_ip());

  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;

-- Trigger genérico de inmutabilidad: rechaza UPDATE, DELETE y TRUNCATE. Se
-- adjunta a las tablas de solo anexado (hoy audit_log; F2 suma libro y pagos).
create or replace function lending.forbid_mutation()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  perform lending.fail('LND012', format('La tabla %s es de solo anexado: no se edita ni se borra (corrige con una reversa).', tg_table_name));
  return null;
end;
$$;

do $$
declare
  t text;
begin
  -- Bitácora genérica en toda tabla de lending (excepto la propia audit_log).
  foreach t in array array['organizations', 'members', 'invitations', 'counters', 'idempotency', 'approvals']
  loop
    execute format('drop trigger if exists trg_audit on lending.%I', t);
    execute format(
      'create trigger trg_audit after insert or update or delete on lending.%I for each row execute function lending.audit_trigger()',
      t
    );
  end loop;

  -- Inmutabilidad genérica en las tablas de solo anexado.
  foreach t in array array['audit_log']
  loop
    execute format('drop trigger if exists trg_immutable on lending.%I', t);
    execute format(
      'create trigger trg_immutable before update or delete on lending.%I for each row execute function lending.forbid_mutation()',
      t
    );
    execute format('drop trigger if exists trg_immutable_truncate on lending.%I', t);
    execute format(
      'create trigger trg_immutable_truncate before truncate on lending.%I for each statement execute function lending.forbid_mutation()',
      t
    );
  end loop;
end;
$$;

-- ---------------------------------------------------------------------------
-- RLS (defensa en profundidad para las vistas security_invoker)
-- ---------------------------------------------------------------------------

alter table lending.organizations enable row level security;
alter table lending.members       enable row level security;
alter table lending.invitations   enable row level security;
alter table lending.counters      enable row level security;
alter table lending.idempotency   enable row level security;
alter table lending.approvals     enable row level security;
alter table lending.audit_log     enable row level security;

drop policy if exists organizations_select on lending.organizations;
create policy organizations_select on lending.organizations
  for select to authenticated using (id in (select lending.my_org_ids()));

drop policy if exists members_select on lending.members;
create policy members_select on lending.members
  for select to authenticated using (org_id in (select lending.my_org_ids()));

drop policy if exists invitations_select on lending.invitations;
create policy invitations_select on lending.invitations
  for select to authenticated using (lending.has_role(org_id, array['owner', 'admin']));

drop policy if exists counters_select on lending.counters;
create policy counters_select on lending.counters
  for select to authenticated using (org_id in (select lending.my_org_ids()));

drop policy if exists approvals_select on lending.approvals;
create policy approvals_select on lending.approvals
  for select to authenticated using (org_id in (select lending.my_org_ids()));

drop policy if exists audit_log_select on lending.audit_log;
create policy audit_log_select on lending.audit_log
  for select to authenticated using (lending.has_role(org_id, array['owner', 'admin', 'auditor']));

-- lending.idempotency: sin política = nadie la lee por la API (solo las RPC).

-- ---------------------------------------------------------------------------
-- Permisos
-- ---------------------------------------------------------------------------

revoke all on all tables in schema lending from public, anon, authenticated;
revoke all on all sequences in schema lending from public, anon, authenticated;
revoke all on all functions in schema lending from public, anon, authenticated;

grant select on all tables in schema lending to authenticated;

-- Las políticas RLS se evalúan con los permisos de quien consulta, así que
-- estas dos funciones (solo lectura, ver arriba) necesitan EXECUTE.
grant execute on function lending.my_org_ids() to authenticated;
grant execute on function lending.has_role(uuid, text[]) to authenticated;

-- ===== 0029_lending_api_organizations.sql =====
-- Kipo Créditos — F0: API de organización (docs/creditos/PLAN.md, sección 8).
--
-- Vistas de lectura (security_invoker: aplican RLS de quien consulta) y RPC de
-- escritura en `lending_api`, el único esquema que se expone por la API.
--
-- Toda RPC de escritura:
--   * es SECURITY DEFINER con search_path vacío y nombres calificados;
--   * recibe una llave de idempotencia (misma llave + misma RPC + misma
--     persona = mismo resultado, sin repetir la operación);
--   * valida rol (assert_role) y, si la organización lo exige, aal2
--     (assert_aal2) ANTES de tocar nada;
--   * escribe una entrada semántica en la bitácora además del trigger genérico.
--
-- Códigos de error: LND002 sesión, LND003 permiso, LND004 MFA, LND005
-- idempotencia, LND006 datos inválidos, LND007 organización no disponible,
-- LND008 invitación, LND009 regla de miembros, LND013 límite de organizaciones.
--
-- Requiere 0028_lending_foundation.sql. Idempotente.

-- ---------------------------------------------------------------------------
-- Vistas
-- ---------------------------------------------------------------------------

create or replace view lending_api.v_my_organizations
with (security_invoker = true) as
select
  o.id,
  o.name,
  o.legal_name,
  o.tax_id,
  o.country,
  o.currency,
  o.timezone,
  o.status,
  o.settings,
  o.closed_through,
  o.created_at,
  m.id as member_id,
  m.role,
  m.display_name
from lending.organizations o
join lending.members m on m.org_id = o.id
where m.auth_user_id = auth.uid()
  and m.status = 'active';

create or replace view lending_api.v_members
with (security_invoker = true) as
select
  m.id,
  m.org_id,
  m.role,
  m.status,
  m.display_name,
  m.created_at,
  (m.auth_user_id = auth.uid()) as is_me
from lending.members m;

-- RLS: solo owner y admin ven las invitaciones (incluyen el código).
create or replace view lending_api.v_invitations
with (security_invoker = true) as
select i.id, i.org_id, i.code, i.role, i.email, i.expires_at, i.used_at, i.created_at
from lending.invitations i;

-- RLS: solo owner, admin y auditor ven la bitácora.
create or replace view lending_api.v_audit_log
with (security_invoker = true) as
select a.id, a.org_id, a.actor, a.action, a.entity, a.entity_id, a.before, a.after, a.at
from lending.audit_log a;

revoke all on lending_api.v_my_organizations, lending_api.v_members,
              lending_api.v_invitations, lending_api.v_audit_log
  from public, anon, authenticated;
grant select on lending_api.v_my_organizations, lending_api.v_members,
                lending_api.v_invitations, lending_api.v_audit_log
  to authenticated;

-- ---------------------------------------------------------------------------
-- create_organization
-- ---------------------------------------------------------------------------
-- La organización todavía no existe, así que no hay settings.require_mfa que
-- consultar: crear una organización SIEMPRE exige aal2 (primero se enrola MFA).
-- Límite de 3 organizaciones creadas por persona (freno de abuso mientras la
-- creación no sea solo por invitación; ver PLAN.md, registro de discrepancias).
create or replace function lending_api.create_organization(
  p_name              text,
  p_idempotency_key   uuid,
  p_legal_name        text default null,
  p_country           text default 'SV',
  p_currency          text default 'USD',
  p_timezone          text default 'America/El_Salvador',
  p_display_name      text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_org lending.organizations%rowtype;
  v_name text := btrim(coalesce(p_name, ''));
  v_display text;
  v_result jsonb;
  k text;
begin
  if v_uid is null then
    perform lending.fail('LND002', 'Debes iniciar sesión.');
  end if;
  if p_idempotency_key is null then
    perform lending.fail('LND005', 'Falta la llave de idempotencia de la operación.');
  end if;

  -- Serializa reintentos simultáneos de la misma persona.
  perform pg_advisory_xact_lock(hashtextextended('lending.create_org:' || v_uid::text, 0));

  select * into v_org
  from lending.organizations o
  where o.created_by = v_uid and o.creation_key = p_idempotency_key;
  if found then
    return jsonb_build_object('org_id', v_org.id, 'name', v_org.name, 'role', 'owner', 'replayed', true);
  end if;

  if coalesce(auth.jwt() ->> 'aal', '') <> 'aal2' then
    perform lending.fail('LND004', 'Para crear una organización primero activa la verificación en dos pasos.');
  end if;

  if char_length(v_name) < 2 or char_length(v_name) > 120 then
    perform lending.fail('LND006', 'El nombre de la organización debe tener entre 2 y 120 caracteres.');
  end if;
  if p_country !~ '^[A-Z]{2}$' or p_currency !~ '^[A-Z]{3}$' then
    perform lending.fail('LND006', 'País (2 letras) o moneda (3 letras) inválidos.');
  end if;
  if not exists (select 1 from pg_catalog.pg_timezone_names z where z.name = p_timezone) then
    perform lending.fail('LND006', 'Zona horaria inválida.');
  end if;
  if (select count(*) from lending.organizations o where o.created_by = v_uid) >= 3 then
    perform lending.fail('LND013', 'Alcanzaste el máximo de organizaciones que puedes crear.');
  end if;

  v_display := nullif(btrim(coalesce(p_display_name, '')), '');
  if v_display is null then
    select coalesce(nullif(u.raw_user_meta_data ->> 'full_name', ''), u.email, 'Propietario')
      into v_display
    from auth.users u where u.id = v_uid;
  end if;
  v_display := left(coalesce(v_display, 'Propietario'), 120);

  insert into lending.organizations (name, legal_name, country, currency, timezone, creation_key, created_by)
  values (v_name, nullif(btrim(coalesce(p_legal_name, '')), ''), p_country, p_currency, p_timezone, p_idempotency_key, v_uid)
  returning * into v_org;

  insert into lending.members (org_id, auth_user_id, role, status, display_name, created_by)
  values (v_org.id, v_uid, 'owner', 'active', v_display, v_uid);

  -- Correlativos sin huecos (CL-000123, PR-000045, RC-000987, asientos).
  foreach k in array array['client', 'loan', 'receipt', 'entry']
  loop
    insert into lending.counters (org_id, kind, next) values (v_org.id, k, 1);
  end loop;

  -- TODO F2: sembrar aquí el plan de cuentas (docs/creditos/PLAN.md, 5.1)
  -- cuando exista lending.accounts. F0 no siembra cuentas.

  v_result := jsonb_build_object('org_id', v_org.id, 'name', v_org.name, 'role', 'owner', 'replayed', false);

  perform lending.audit(v_org.id, 'create_organization', 'organizations', v_org.id, null,
    jsonb_build_object('name', v_org.name, 'country', v_org.country, 'currency', v_org.currency, 'timezone', v_org.timezone));
  perform lending.idem_end(v_org.id, p_idempotency_key, 'create_organization', v_result);

  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- update_organization_settings
-- ---------------------------------------------------------------------------
-- Claves de seguridad (require_mfa, dual_control, dual_control_threshold):
-- solo owner. La mora (late_interest_*) NO se cambia aquí: la maneja
-- set_late_interest (F4, solo owner, con motivo).
create or replace function lending_api.update_organization_settings(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_settings          jsonb,
  p_reason            text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_org lending.organizations%rowtype;
  v_before jsonb;
  v_new jsonb;
  v_key text;
  v_val jsonb;
  v_is_owner boolean;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'update_organization_settings');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  if p_settings is null or jsonb_typeof(p_settings) <> 'object' or p_settings = '{}'::jsonb then
    perform lending.fail('LND006', 'Indica al menos una configuración a cambiar.');
  end if;

  v_is_owner := lending.has_role(p_org_id, array['owner']);

  select * into v_org from lending.organizations o where o.id = p_org_id for update;
  v_before := v_org.settings;
  v_new := v_org.settings;

  for v_key, v_val in select * from jsonb_each(p_settings)
  loop
    if v_key in ('late_interest_enabled', 'late_interest_enabled_on') then
      perform lending.fail('LND006', 'El interés moratorio se activa con su propia operación (solo el propietario, con motivo).');
    end if;
    if v_key in ('require_mfa', 'dual_control', 'dual_control_threshold') and not v_is_owner then
      perform lending.fail('LND003', 'Solo el propietario puede cambiar la configuración de seguridad.');
    end if;

    case v_key
      when 'require_mfa', 'dual_control' then
        if jsonb_typeof(v_val) <> 'boolean' then
          perform lending.fail('LND006', format('"%s" debe ser verdadero o falso.', v_key));
        end if;
      when 'dual_control_threshold' then
        if jsonb_typeof(v_val) <> 'string' or (v_val #>> '{}') !~ '^[0-9]{1,12}(\.[0-9]{1,2})?$' then
          perform lending.fail('LND006', 'El umbral de doble control debe ser un monto (texto) con hasta 2 decimales.');
        end if;
      when 'grace_days' then
        if jsonb_typeof(v_val) <> 'number' or (v_val #>> '{}') !~ '^[0-9]{1,2}$' or (v_val #>> '{}')::int > 30 then
          perform lending.fail('LND006', 'Los días de gracia deben ser un entero entre 0 y 30.');
        end if;
      when 'legal_reserve_pct' then
        if jsonb_typeof(v_val) <> 'number' or (v_val #>> '{}')::numeric < 0 or (v_val #>> '{}')::numeric > 100 then
          perform lending.fail('LND006', 'La reserva legal debe estar entre 0 y 100.');
        end if;
      when 'receipt_footer' then
        if jsonb_typeof(v_val) <> 'string' or char_length(v_val #>> '{}') > 1000 then
          perform lending.fail('LND006', 'El texto del recibo admite hasta 1000 caracteres.');
        end if;
      else
        perform lending.fail('LND006', format('Configuración desconocida: %s.', v_key));
    end case;

    v_new := v_new || jsonb_build_object(v_key, v_val);
  end loop;

  if coalesce((v_new ->> 'dual_control')::boolean, false)
     and (select count(*) from lending.members m
          where m.org_id = p_org_id and m.status = 'active' and m.role in ('owner', 'admin')) < 2 then
    perform lending.fail('LND009', 'El doble control requiere al menos 2 administradores activos.');
  end if;

  update lending.organizations set settings = v_new where id = p_org_id;

  v_result := jsonb_build_object('org_id', p_org_id, 'settings', v_new, 'replayed', false);
  perform lending.audit(p_org_id, 'update_organization_settings', 'organizations', p_org_id,
    jsonb_build_object('settings', v_before),
    jsonb_build_object('settings', v_new, 'reason', nullif(btrim(coalesce(p_reason, '')), '')));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'update_organization_settings', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- Invitaciones
-- ---------------------------------------------------------------------------

create or replace function lending_api.create_invitation(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_role              text,
  p_email             text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_inv lending.invitations%rowtype;
  v_email text := nullif(lower(btrim(coalesce(p_email, ''))), '');
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'create_invitation');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  if p_role is null or p_role not in ('admin', 'officer', 'cashier', 'auditor') then
    perform lending.fail('LND006', 'Rol inválido para una invitación (admin, officer, cashier o auditor).');
  end if;
  if v_email is not null and (char_length(v_email) > 254 or v_email !~ '^[^@\s]+@[^@\s]+$') then
    perform lending.fail('LND006', 'Correo electrónico inválido.');
  end if;

  insert into lending.invitations (org_id, code, role, email, expires_at, created_by)
  values (
    p_org_id,
    upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12)),
    p_role,
    v_email,
    now() + interval '7 days',
    auth.uid()
  )
  returning * into v_inv;

  v_result := jsonb_build_object(
    'invitation_id', v_inv.id, 'code', v_inv.code, 'role', v_inv.role,
    'expires_at', v_inv.expires_at, 'replayed', false);
  perform lending.audit(p_org_id, 'create_invitation', 'invitations', v_inv.id, null,
    jsonb_build_object('role', v_inv.role, 'email', v_inv.email, 'expires_at', v_inv.expires_at));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'create_invitation', v_result);
  return v_result;
end;
$$;

create or replace function lending_api.accept_invitation(
  p_code              text,
  p_idempotency_key   uuid,
  p_display_name      text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_inv lending.invitations%rowtype;
  v_email text;
  v_display text;
  v_member_id uuid;
  v_prev jsonb;
  v_result jsonb;
begin
  if v_uid is null then
    perform lending.fail('LND002', 'Debes iniciar sesión.');
  end if;

  select * into v_inv
  from lending.invitations i
  where i.code = upper(btrim(coalesce(p_code, '')))
  for update;
  if not found then
    perform lending.fail('LND008', 'La invitación no existe, ya se usó o venció.');
  end if;

  perform lending.assert_aal2(v_inv.org_id);
  v_prev := lending.idem_begin(v_inv.org_id, p_idempotency_key, 'accept_invitation');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  if v_inv.used_at is not null or v_inv.expires_at <= now() then
    perform lending.fail('LND008', 'La invitación no existe, ya se usó o venció.');
  end if;
  perform lending.assert_org_active(v_inv.org_id);

  select lower(u.email) into v_email from auth.users u where u.id = v_uid;
  if v_inv.email is not null and v_inv.email is distinct from v_email then
    perform lending.fail('LND008', 'Esta invitación es para otro correo electrónico.');
  end if;
  if exists (select 1 from lending.members m where m.org_id = v_inv.org_id and m.auth_user_id = v_uid) then
    perform lending.fail('LND008', 'Ya eres miembro de esta organización.');
  end if;

  v_display := nullif(btrim(coalesce(p_display_name, '')), '');
  if v_display is null then
    select coalesce(nullif(u.raw_user_meta_data ->> 'full_name', ''), u.email, 'Miembro')
      into v_display from auth.users u where u.id = v_uid;
  end if;
  v_display := left(coalesce(v_display, 'Miembro'), 120);

  insert into lending.members (org_id, auth_user_id, role, status, display_name, created_by)
  values (v_inv.org_id, v_uid, v_inv.role, 'active', v_display, v_inv.created_by)
  returning id into v_member_id;

  update lending.invitations set used_by = v_uid, used_at = now() where id = v_inv.id;

  v_result := jsonb_build_object('org_id', v_inv.org_id, 'member_id', v_member_id, 'role', v_inv.role, 'replayed', false);
  perform lending.audit(v_inv.org_id, 'accept_invitation', 'members', v_member_id, null,
    jsonb_build_object('role', v_inv.role, 'invitation_id', v_inv.id));
  perform lending.idem_end(v_inv.org_id, p_idempotency_key, 'accept_invitation', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- Miembros: rol y estado
-- ---------------------------------------------------------------------------
-- Reglas: owner y admin gestionan miembros; solo un owner toca a otro owner o
-- asigna el rol owner; siempre debe quedar al menos un owner activo.

create or replace function lending.guard_member_change(
  p_org uuid, p_member lending.members, p_new_role text, p_new_status text
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_is_owner boolean := lending.has_role(p_org, array['owner']);
begin
  if (p_member.role = 'owner' or p_new_role = 'owner') and not v_is_owner then
    perform lending.fail('LND003', 'Solo un propietario puede cambiar a otro propietario o asignar ese rol.');
  end if;

  if p_member.role = 'owner'
     and (p_new_role <> 'owner' or p_new_status <> 'active')
     and not exists (
       select 1 from lending.members m
       where m.org_id = p_org and m.role = 'owner' and m.status = 'active' and m.id <> p_member.id
     ) then
    perform lending.fail('LND009', 'Debe quedar al menos un propietario activo en la organización.');
  end if;
end;
$$;

create or replace function lending_api.set_member_role(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_member_id         uuid,
  p_role              text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_member lending.members%rowtype;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'set_member_role');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  if p_role is null or p_role not in ('owner', 'admin', 'officer', 'cashier', 'auditor') then
    perform lending.fail('LND006', 'Rol inválido.');
  end if;

  select * into v_member from lending.members m where m.id = p_member_id and m.org_id = p_org_id for update;
  if not found then
    perform lending.fail('LND006', 'El miembro no existe en esta organización.');
  end if;

  perform lending.guard_member_change(p_org_id, v_member, p_role, v_member.status);

  update lending.members set role = p_role where id = v_member.id;

  v_result := jsonb_build_object('member_id', v_member.id, 'role', p_role, 'replayed', false);
  perform lending.audit(p_org_id, 'set_member_role', 'members', v_member.id,
    jsonb_build_object('role', v_member.role), jsonb_build_object('role', p_role));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'set_member_role', v_result);
  return v_result;
end;
$$;

create or replace function lending_api.set_member_status(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_member_id         uuid,
  p_status            text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_member lending.members%rowtype;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'set_member_status');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  if p_status is null or p_status not in ('active', 'suspended') then
    perform lending.fail('LND006', 'Estado inválido (active o suspended).');
  end if;

  select * into v_member from lending.members m where m.id = p_member_id and m.org_id = p_org_id for update;
  if not found then
    perform lending.fail('LND006', 'El miembro no existe en esta organización.');
  end if;

  perform lending.guard_member_change(p_org_id, v_member, v_member.role, p_status);

  update lending.members set status = p_status where id = v_member.id;

  v_result := jsonb_build_object('member_id', v_member.id, 'status', p_status, 'replayed', false);
  perform lending.audit(p_org_id, 'set_member_status', 'members', v_member.id,
    jsonb_build_object('status', v_member.status), jsonb_build_object('status', p_status));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'set_member_status', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- Permisos de las RPC: solo `authenticated`; nada para anon ni public.
-- ---------------------------------------------------------------------------

revoke all on function lending_api.create_organization(text, uuid, text, text, text, text, text) from public, anon, authenticated;
revoke all on function lending_api.update_organization_settings(uuid, uuid, jsonb, text) from public, anon, authenticated;
revoke all on function lending_api.create_invitation(uuid, uuid, text, text) from public, anon, authenticated;
revoke all on function lending_api.accept_invitation(text, uuid, text) from public, anon, authenticated;
revoke all on function lending_api.set_member_role(uuid, uuid, uuid, text) from public, anon, authenticated;
revoke all on function lending_api.set_member_status(uuid, uuid, uuid, text) from public, anon, authenticated;
revoke all on function lending.guard_member_change(uuid, lending.members, text, text) from public, anon, authenticated;

grant execute on function lending_api.create_organization(text, uuid, text, text, text, text, text) to authenticated;
grant execute on function lending_api.update_organization_settings(uuid, uuid, jsonb, text) to authenticated;
grant execute on function lending_api.create_invitation(uuid, uuid, text, text) to authenticated;
grant execute on function lending_api.accept_invitation(text, uuid, text) to authenticated;
grant execute on function lending_api.set_member_role(uuid, uuid, uuid, text) to authenticated;
grant execute on function lending_api.set_member_status(uuid, uuid, uuid, text) to authenticated;

-- ===== 0030_lending_org_creators.sql =====
-- Kipo Créditos — F0: solo personas autorizadas pueden crear organizaciones.
--
-- Decisión 15.2 #13 del plan (docs/creditos/PLAN.md): crear una organización de
-- crédito no es autoservicio para cualquier usuario de Kipo. Solo quien esté en
-- `lending.org_creators` puede llamar a `create_organization`. El tope de 3
-- organizaciones por persona de 0029 se mantiene como segundo freno.
--
-- PASO MANUAL después de aplicar esta migración (una sola vez, en el SQL
-- Editor, cambiando el correo por el de tu cuenta de Kipo):
--
--   insert into lending.org_creators (auth_user_id, note)
--   select id, 'Dueño de Kipo Créditos' from auth.users where email = 'TU-CORREO'
--   on conflict do nothing;
--
-- Requiere 0028 y 0029. Idempotente.

create table if not exists lending.org_creators (
  auth_user_id  uuid primary key references auth.users(id) on delete cascade,
  note          text check (note is null or char_length(note) <= 200),
  created_at    timestamptz not null default now()
);

comment on table lending.org_creators is
  'Personas autorizadas a crear organizaciones de Kipo Créditos. Se administra solo desde el SQL Editor.';

alter table lending.org_creators enable row level security;

-- Cada persona solo puede ver si ella misma está autorizada.
drop policy if exists org_creators_select_own on lending.org_creators;
create policy org_creators_select_own on lending.org_creators
  for select to authenticated using (auth_user_id = auth.uid());

revoke all on lending.org_creators from public, anon, authenticated;
grant select on lending.org_creators to authenticated;

-- Misma función que en 0029 más la verificación de autorización (LND014).
create or replace function lending_api.create_organization(
  p_name              text,
  p_idempotency_key   uuid,
  p_legal_name        text default null,
  p_country           text default 'SV',
  p_currency          text default 'USD',
  p_timezone          text default 'America/El_Salvador',
  p_display_name      text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_org lending.organizations%rowtype;
  v_name text := btrim(coalesce(p_name, ''));
  v_display text;
  v_result jsonb;
  k text;
begin
  if v_uid is null then
    perform lending.fail('LND002', 'Debes iniciar sesión.');
  end if;
  if p_idempotency_key is null then
    perform lending.fail('LND005', 'Falta la llave de idempotencia de la operación.');
  end if;

  -- Serializa reintentos simultáneos de la misma persona.
  perform pg_advisory_xact_lock(hashtextextended('lending.create_org:' || v_uid::text, 0));

  select * into v_org
  from lending.organizations o
  where o.created_by = v_uid and o.creation_key = p_idempotency_key;
  if found then
    return jsonb_build_object('org_id', v_org.id, 'name', v_org.name, 'role', 'owner', 'replayed', true);
  end if;

  if coalesce(auth.jwt() ->> 'aal', '') <> 'aal2' then
    perform lending.fail('LND004', 'Para crear una organización primero activa la verificación en dos pasos.');
  end if;

  if not exists (select 1 from lending.org_creators c where c.auth_user_id = v_uid) then
    perform lending.fail('LND014', 'Tu cuenta no está autorizada para crear organizaciones de crédito.');
  end if;

  if char_length(v_name) < 2 or char_length(v_name) > 120 then
    perform lending.fail('LND006', 'El nombre de la organización debe tener entre 2 y 120 caracteres.');
  end if;
  if coalesce(p_country, '') !~ '^[A-Z]{2}$' or coalesce(p_currency, '') !~ '^[A-Z]{3}$' then
    perform lending.fail('LND006', 'País (2 letras) o moneda (3 letras) inválidos.');
  end if;
  if not exists (select 1 from pg_catalog.pg_timezone_names z where z.name = p_timezone) then
    perform lending.fail('LND006', 'Zona horaria inválida.');
  end if;
  if (select count(*) from lending.organizations o where o.created_by = v_uid) >= 3 then
    perform lending.fail('LND013', 'Alcanzaste el máximo de organizaciones que puedes crear.');
  end if;

  v_display := nullif(btrim(coalesce(p_display_name, '')), '');
  if v_display is null then
    select coalesce(nullif(u.raw_user_meta_data ->> 'full_name', ''), u.email, 'Propietario')
      into v_display
    from auth.users u where u.id = v_uid;
  end if;
  v_display := left(coalesce(v_display, 'Propietario'), 120);

  insert into lending.organizations (name, legal_name, country, currency, timezone, creation_key, created_by)
  values (v_name, nullif(btrim(coalesce(p_legal_name, '')), ''), p_country, p_currency, p_timezone, p_idempotency_key, v_uid)
  returning * into v_org;

  insert into lending.members (org_id, auth_user_id, role, status, display_name, created_by)
  values (v_org.id, v_uid, 'owner', 'active', v_display, v_uid);

  foreach k in array array['client', 'loan', 'receipt', 'entry']
  loop
    insert into lending.counters (org_id, kind, next) values (v_org.id, k, 1);
  end loop;

  -- TODO F2: sembrar aquí el plan de cuentas (docs/creditos/PLAN.md, 5.1).

  v_result := jsonb_build_object('org_id', v_org.id, 'name', v_org.name, 'role', 'owner', 'replayed', false);

  perform lending.audit(v_org.id, 'create_organization', 'organizations', v_org.id, null,
    jsonb_build_object('name', v_org.name, 'country', v_org.country, 'currency', v_org.currency, 'timezone', v_org.timezone));
  perform lending.idem_end(v_org.id, p_idempotency_key, 'create_organization', v_result);

  return v_result;
end;
$$;

revoke all on function lending_api.create_organization(text, uuid, text, text, text, text, text) from public, anon, authenticated;
grant execute on function lending_api.create_organization(text, uuid, text, text, text, text, text) to authenticated;
