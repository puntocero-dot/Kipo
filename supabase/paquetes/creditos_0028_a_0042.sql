-- =============================================================================
-- Kipo Créditos — paquete único de migraciones 0028 a 0042
-- =============================================================================
-- Pégalo completo en el SQL Editor de Supabase y ejecútalo una vez.
--
-- * Contiene, en orden, todas las migraciones *_lending_* de
--   supabase/migrations. No incluye las de Kipo (esquema public).
-- * Se puede ejecutar aunque ya hayas aplicado una parte, o volver a
--   ejecutarlo: cada migración es idempotente y la cadena completa en orden
--   deja todo en su versión final. No ejecutes migraciones sueltas viejas
--   después de este paquete.
-- * Va dentro de una transacción: si algo falla, no se aplica nada.
-- * Requisito previo (una vez): `lending_api` en Project Settings → Data API →
--   Exposed schemas.
-- * Generado con scripts/build-lending-bundle.sh; no lo edites a mano.
-- =============================================================================

begin;

-- Las vistas de lending_api se recrean más abajo (no contienen datos).
do $$
declare v record;
begin
  if to_regnamespace('lending_api') is not null then
    for v in select c.relname from pg_class c join pg_namespace n on n.oid = c.relnamespace
             where n.nspname = 'lending_api' and c.relkind = 'v'
    loop
      execute format('drop view if exists lending_api.%I cascade', v.relname);
    end loop;
  end if;
end
$$;

-- =============================================================================
-- 0028_lending_foundation.sql
-- =============================================================================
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


-- =============================================================================
-- 0029_lending_api_organizations.sql
-- =============================================================================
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


-- =============================================================================
-- 0030_lending_org_creators.sql
-- =============================================================================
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


-- =============================================================================
-- 0031_lending_clients.sql
-- =============================================================================
-- Kipo Créditos — F1: clientes (docs/creditos/PLAN.md, secciones 4.2 y 7).
--
-- Tablas de `lending`: clients, client_identities, client_references,
-- client_documents. Todas con org_id, RLS (solo SELECT), bitácora genérica y
-- sin permisos de escritura directa para `authenticated`.
--
-- Datos personales (PLAN 7.2 punto 10):
--   * El número de documento vive SOLO en `client_identities`, que solo leen
--     owner/admin/officer (política RLS). El hash (sha256 del número
--     normalizado) sirve para búsqueda y unicidad y tampoco sale por vistas.
--   * `clients.doc_type` y `clients.doc_masked` guardan el documento
--     ENMASCARADO (últimos 4 caracteres) para que cajero y auditor puedan ver
--     "qué tipo y cómo termina" sin recibir nunca el número completo.
--   * `client_documents` (metadatos de archivos KYC) también solo para
--     owner/admin/officer; los archivos van al bucket privado `lending-kyc`
--     (0035).
--   * La bitácora genérica NO guarda doc_number ni doc_number_hash (se
--     redefine lending.audit_trigger para quitarlos), de modo que el auditor
--     que lee la bitácora tampoco los recibe.
--
-- Requiere 0028–0030. Idempotente.

-- ---------------------------------------------------------------------------
-- Bitácora genérica: no registrar el número de documento ni su hash.
-- ---------------------------------------------------------------------------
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
  v_id := coalesce(nullif(v_row ->> 'id', ''), nullif(v_row ->> 'key', ''), nullif(v_row ->> 'client_id', ''))::uuid;

  -- Secretos y datos personales que nunca deben quedar en la bitácora.
  if tg_op <> 'INSERT' then
    v_before := to_jsonb(old) - 'code' - 'result' - 'doc_number' - 'doc_number_hash';
  end if;
  if tg_op <> 'DELETE' then
    v_after := to_jsonb(new) - 'code' - 'result' - 'doc_number' - 'doc_number_hash';
  end if;

  insert into lending.audit_log (org_id, actor, action, entity, entity_id, before, after, ip)
  values (v_org, auth.uid(), lower(tg_op), tg_table_name, v_id, v_before, v_after, lending.request_ip());

  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;

-- ---------------------------------------------------------------------------
-- Normalización y enmascarado de documentos
-- ---------------------------------------------------------------------------

-- "01234567-8" -> "012345678"; solo letras y dígitos, en mayúsculas.
create or replace function lending.normalize_doc(p_doc text)
returns text
language sql
immutable
security definer
set search_path = ''
as $$
  select upper(regexp_replace(coalesce(p_doc, ''), '[^A-Za-z0-9]', '', 'g'));
$$;

-- sha256 hexadecimal del número normalizado (función nativa sha256(), sin pgcrypto).
create or replace function lending.doc_hash(p_doc text)
returns text
language sql
immutable
security definer
set search_path = ''
as $$
  select encode(sha256(convert_to(lending.normalize_doc(p_doc), 'UTF8')), 'hex');
$$;

-- Deja visibles solo los últimos 4 caracteres: "012345678" -> "*****5678".
create or replace function lending.mask_doc(p_doc text)
returns text
language sql
immutable
security definer
set search_path = ''
as $$
  select case
    when lending.normalize_doc(p_doc) = '' then null
    when char_length(lending.normalize_doc(p_doc)) <= 4 then repeat('*', char_length(lending.normalize_doc(p_doc)))
    else repeat('*', char_length(lending.normalize_doc(p_doc)) - 4) || right(lending.normalize_doc(p_doc), 4)
  end;
$$;

-- ---------------------------------------------------------------------------
-- Tablas
-- ---------------------------------------------------------------------------

create table if not exists lending.clients (
  id             uuid primary key default gen_random_uuid(),
  org_id         uuid not null references lending.organizations(id) on delete restrict,
  code           text not null,
  full_name      text not null check (char_length(btrim(full_name)) between 2 and 160),
  phone          text check (phone is null or char_length(phone) <= 30),
  email          text check (email is null or char_length(email) <= 160),
  address        text check (address is null or char_length(address) <= 300),
  city           text check (city is null or char_length(city) <= 80),
  birth_date     date,
  occupation     text check (occupation is null or char_length(occupation) <= 120),
  employer       text check (employer is null or char_length(employer) <= 120),
  monthly_income numeric(14,2) check (monthly_income is null or monthly_income >= 0),
  status         text not null default 'active' check (status in ('active', 'blocked', 'archived')),
  notes          text check (notes is null or char_length(notes) <= 2000),
  risk_level     text check (risk_level is null or risk_level in ('low', 'medium', 'high')),
  -- Documento ENMASCARADO (visible para todos los roles). El número completo
  -- está en client_identities.
  doc_type       text check (doc_type is null or doc_type in ('DUI', 'NIT', 'PASAPORTE', 'OTRO')),
  doc_masked     text,
  created_at     timestamptz not null default now(),
  created_by     uuid,
  updated_at     timestamptz not null default now(),
  updated_by     uuid,
  unique (org_id, code)
);
create index if not exists idx_lending_clients_org_name on lending.clients (org_id, lower(full_name));
create index if not exists idx_lending_clients_org_status on lending.clients (org_id, status);

create table if not exists lending.client_identities (
  client_id       uuid primary key references lending.clients(id) on delete restrict,
  org_id          uuid not null references lending.organizations(id) on delete restrict,
  doc_type        text not null check (doc_type in ('DUI', 'NIT', 'PASAPORTE', 'OTRO')),
  doc_number      text not null check (char_length(doc_number) between 4 and 40),
  doc_number_hash text not null check (doc_number_hash ~ '^[0-9a-f]{64}$'),
  created_at      timestamptz not null default now(),
  created_by      uuid,
  updated_at      timestamptz not null default now(),
  updated_by      uuid,
  unique (org_id, doc_type, doc_number_hash)
);
create index if not exists idx_lending_identities_org on lending.client_identities (org_id);

create table if not exists lending.client_references (
  id           uuid primary key default gen_random_uuid(),
  org_id       uuid not null references lending.organizations(id) on delete restrict,
  client_id    uuid not null references lending.clients(id) on delete restrict,
  name         text not null check (char_length(btrim(name)) between 2 and 120),
  phone        text check (phone is null or char_length(phone) <= 30),
  relationship text check (relationship is null or char_length(relationship) <= 60),
  created_at   timestamptz not null default now(),
  created_by   uuid
);
create index if not exists idx_lending_references_client on lending.client_references (org_id, client_id);

create table if not exists lending.client_documents (
  id           uuid primary key default gen_random_uuid(),
  org_id       uuid not null references lending.organizations(id) on delete restrict,
  client_id    uuid not null references lending.clients(id) on delete restrict,
  kind         text not null check (kind in ('id_front', 'id_back', 'proof_income', 'contract', 'other')),
  storage_path text not null check (char_length(storage_path) between 10 and 300),
  mime         text not null check (mime in ('image/jpeg', 'image/png', 'image/webp', 'application/pdf')),
  size_bytes   bigint not null check (size_bytes > 0 and size_bytes <= 10485760),
  created_at   timestamptz not null default now(),
  created_by   uuid,
  unique (org_id, storage_path)
);
create index if not exists idx_lending_documents_client on lending.client_documents (org_id, client_id);

-- Bitácora genérica
do $$
declare
  t text;
begin
  foreach t in array array['clients', 'client_identities', 'client_references', 'client_documents']
  loop
    execute format('drop trigger if exists trg_audit on lending.%I', t);
    execute format(
      'create trigger trg_audit after insert or update or delete on lending.%I for each row execute function lending.audit_trigger()',
      t
    );
  end loop;
end;
$$;

-- ---------------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------------
alter table lending.clients            enable row level security;
alter table lending.client_identities  enable row level security;
alter table lending.client_references  enable row level security;
alter table lending.client_documents   enable row level security;

-- Clientes y referencias: todos los miembros de la organización.
drop policy if exists clients_select on lending.clients;
create policy clients_select on lending.clients
  for select to authenticated using (org_id in (select lending.my_org_ids()));

drop policy if exists client_references_select on lending.client_references;
create policy client_references_select on lending.client_references
  for select to authenticated using (org_id in (select lending.my_org_ids()));

-- Identidad (número completo) y documentos KYC: solo roles con permiso de
-- identidad (matriz 7.1). Cajero y auditor no reciben filas.
drop policy if exists client_identities_select on lending.client_identities;
create policy client_identities_select on lending.client_identities
  for select to authenticated using (lending.has_role(org_id, array['owner', 'admin', 'officer']));

drop policy if exists client_documents_select on lending.client_documents;
create policy client_documents_select on lending.client_documents
  for select to authenticated using (lending.has_role(org_id, array['owner', 'admin', 'officer']));

-- ---------------------------------------------------------------------------
-- Permisos (mismo patrón que 0028: solo SELECT para authenticated)
-- ---------------------------------------------------------------------------
revoke all on lending.clients, lending.client_identities, lending.client_references, lending.client_documents
  from public, anon, authenticated;
grant select on lending.clients, lending.client_identities, lending.client_references, lending.client_documents
  to authenticated;

revoke all on function lending.normalize_doc(text), lending.doc_hash(text), lending.mask_doc(text),
  lending.audit_trigger()
  from public, anon, authenticated;


-- =============================================================================
-- 0032_lending_calculations.sql
-- =============================================================================
-- Kipo Créditos — F1: funciones de cálculo financiero (docs/creditos/PLAN.md, sección 6).
--
-- Una sola implementación, todo en `numeric` (nunca float). La app no
-- recalcula nada: pide `lending_api.preview_schedule` (0034).
--
--   periods_per_year(frecuencia)        períodos por año (6.1)
--   due_dates(primera, frecuencia, n)   fechas de vencimiento (6.2)
--   compute_schedule(...)               tabla de pagos francés/alemán/flat (6.3)
--   irr_per_period(flujos)              TIR por período: Newton + bisección (6.4)
--   effective_annual_rate(flujos, ppy)  TEA = (1 + tir)^ppy - 1
--   loan_terms_calc(...)                comisión + calendario + totales + TEA
--
-- Redondeo (PLAN 2.6): round(x, 2) mitad hacia arriba, por componente y por
-- cuota; la última cuota absorbe el residuo.
--
-- Convenciones: tasas como fracción decimal (0.36 = 36 %); comisión de
-- apertura como porcentaje (2.5 = 2.5 %). Los montos salen como texto con
-- 2 decimales ("184.60").
-- Estas funciones son internas: `authenticated` NO puede ejecutarlas; solo
-- las RPC (security definer) de lending_api.
--
-- Requiere 0028. Idempotente.

-- ---------------------------------------------------------------------------
-- 6.1 Períodos por año
-- ---------------------------------------------------------------------------
create or replace function lending.periods_per_year(p_frequency text)
returns int
language sql
immutable
security definer
set search_path = ''
as $$
  select case p_frequency
    when 'weekly' then 52
    when 'biweekly' then 26
    when 'semimonthly' then 24
    when 'monthly' then 12
  end;
$$;

-- ---------------------------------------------------------------------------
-- 6.2 Fechas de vencimiento
-- ---------------------------------------------------------------------------
-- monthly: mismo día del mes (si no existe, el último día del mes; el día se
--   toma siempre de la primera fecha, no de la anterior).
-- weekly / biweekly: +7 / +14 días.
-- semimonthly: días 15 y último de cada mes; la primera fecha debe ser una de
--   las dos. No se mueven vencimientos por fin de semana o feriado.
create or replace function lending.due_dates(p_first date, p_frequency text, p_n int)
returns date[]
language plpgsql
immutable
security definer
set search_path = ''
as $$
declare
  v_out date[] := array[]::date[];
  v_first_day int;
  v_month_start date;
  v_eom date;
  v_cur date;
  k int;
begin
  if p_first is null or p_n is null or p_n < 1 then
    perform lending.fail('LND006', 'Fecha de primera cuota o número de cuotas inválidos.');
  end if;

  if p_frequency = 'weekly' then
    for k in 0 .. p_n - 1 loop
      v_out := v_out || (p_first + 7 * k);
    end loop;
  elsif p_frequency = 'biweekly' then
    for k in 0 .. p_n - 1 loop
      v_out := v_out || (p_first + 14 * k);
    end loop;
  elsif p_frequency = 'monthly' then
    v_first_day := extract(day from p_first)::int;
    for k in 0 .. p_n - 1 loop
      v_month_start := (date_trunc('month', p_first)::date + (k * interval '1 month'))::date;
      v_eom := (v_month_start + interval '1 month' - interval '1 day')::date;
      v_out := v_out || least(v_month_start + (v_first_day - 1), v_eom);
    end loop;
  elsif p_frequency = 'semimonthly' then
    v_eom := (date_trunc('month', p_first)::date + interval '1 month' - interval '1 day')::date;
    if extract(day from p_first)::int <> 15 and p_first <> v_eom then
      perform lending.fail('LND006', 'En frecuencia bimensual la primera cuota debe vencer el día 15 o el último día del mes.');
    end if;
    v_cur := p_first;
    v_out := array[v_cur];
    for k in 1 .. p_n - 1 loop
      if extract(day from v_cur)::int = 15 then
        v_cur := (date_trunc('month', v_cur)::date + interval '1 month' - interval '1 day')::date;
      else
        v_cur := (date_trunc('month', v_cur)::date + interval '1 month' + interval '14 days')::date;
      end if;
      v_out := v_out || v_cur;
    end loop;
  else
    perform lending.fail('LND006', 'Frecuencia desconocida.');
  end if;
  return v_out;
end;
$$;

-- ---------------------------------------------------------------------------
-- 6.3 Tabla de amortización
-- ---------------------------------------------------------------------------
-- p_principal es el capital sobre el que se calculan las cuotas (en
-- comisión "financiada" ya incluye la comisión).
create or replace function lending.compute_schedule(
  p_method      text,
  p_frequency   text,
  p_principal   numeric,
  p_annual_rate numeric,
  p_n           int,
  p_first       date
)
returns table (
  number    int,
  due_date  date,
  payment   numeric,
  principal numeric,
  interest  numeric,
  balance   numeric
)
language plpgsql
immutable
security definer
set search_path = ''
as $$
declare
  v_ppy int := lending.periods_per_year(p_frequency);
  v_i numeric;
  v_dates date[];
  v_payment numeric;
  v_balance numeric := round(p_principal, 2);
  v_interest numeric;
  v_principal numeric;
  v_total_interest numeric;
  v_interest_left numeric;
  k int;
begin
  if v_ppy is null then
    perform lending.fail('LND006', 'Frecuencia desconocida.');
  end if;
  if p_method not in ('french', 'german', 'flat') then
    perform lending.fail('LND006', 'Método de amortización desconocido.');
  end if;
  if p_principal is null or p_principal <= 0 or p_annual_rate is null or p_annual_rate < 0 or p_n is null or p_n < 1 then
    perform lending.fail('LND006', 'Monto, tasa o plazo inválidos.');
  end if;

  v_i := p_annual_rate / v_ppy;
  v_dates := lending.due_dates(p_first, p_frequency, p_n);

  if p_method = 'french' then
    if v_i = 0 then
      v_payment := round(v_balance / p_n, 2);
    else
      v_payment := round(v_balance * v_i / (1 - 1 / power(1 + v_i, p_n)), 2);
    end if;
    for k in 1 .. p_n loop
      v_interest := round(v_balance * v_i, 2);
      if k = p_n then
        v_principal := v_balance;                 -- la última liquida el saldo exacto
      else
        v_principal := v_payment - v_interest;
        if v_principal > v_balance then v_principal := v_balance; end if;
      end if;
      number := k; due_date := v_dates[k];
      principal := v_principal; interest := v_interest;
      payment := v_principal + v_interest;
      v_balance := v_balance - v_principal;
      balance := v_balance;
      return next;
    end loop;

  elsif p_method = 'german' then
    v_principal := round(v_balance / p_n, 2);
    for k in 1 .. p_n loop
      v_interest := round(v_balance * v_i, 2);
      number := k;
      if k = p_n then
        principal := v_balance;
      else
        principal := v_principal;
      end if;
      due_date := v_dates[k];
      interest := v_interest;
      payment := principal + v_interest;
      v_balance := v_balance - principal;
      balance := v_balance;
      return next;
    end loop;

  else -- flat: interés total = P × i × n, repartido en partes iguales
    v_total_interest := round(v_balance * v_i * p_n, 2);
    v_payment := round((v_balance + v_total_interest) / p_n, 2);
    v_interest_left := v_total_interest;
    for k in 1 .. p_n loop
      if k = p_n then
        v_interest := v_interest_left;
        v_principal := v_balance;
      else
        v_interest := round(v_total_interest / p_n, 2);
        v_principal := v_payment - v_interest;
      end if;
      v_interest_left := v_interest_left - v_interest;
      number := k; due_date := v_dates[k];
      principal := v_principal; interest := v_interest;
      payment := v_principal + v_interest;
      v_balance := v_balance - v_principal;
      balance := v_balance;
      return next;
    end loop;
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 6.4 TIR / TEA
-- ---------------------------------------------------------------------------
-- Valor presente del flujo (índice 1 = período 0) a la tasa por período r.
create or replace function lending.npv_at(p_flows numeric[], p_rate numeric)
returns numeric
language plpgsql
immutable
security definer
set search_path = ''
as $$
declare
  v_sum numeric := 0;
  k int;
begin
  for k in 1 .. coalesce(array_length(p_flows, 1), 0) loop
    v_sum := v_sum + p_flows[k] / power(1 + p_rate, k - 1);
  end loop;
  return v_sum;
end;
$$;

-- Tasa interna de retorno por período. Newton-Raphson desde 1 % y, si no
-- converge o se sale de rango, bisección en [-0.99, 5]. Devuelve null si el
-- flujo no cambia de signo (no hay TIR) o si no hay raíz en ese rango.
create or replace function lending.irr_per_period(p_flows numeric[])
returns numeric
language plpgsql
immutable
security definer
set search_path = ''
as $$
declare
  v_n int := coalesce(array_length(p_flows, 1), 0);
  v_r numeric := 0.01;
  v_f numeric;
  v_df numeric;
  v_step numeric;
  v_scale numeric := 0;
  v_lo numeric := -0.99;
  v_hi numeric := 5;
  v_flo numeric;
  v_fhi numeric;
  v_mid numeric;
  v_fmid numeric;
  k int;
  it int;
  v_has_pos boolean := false;
  v_has_neg boolean := false;
begin
  if v_n < 2 then return null; end if;
  for k in 1 .. v_n loop
    if p_flows[k] > 0 then v_has_pos := true; end if;
    if p_flows[k] < 0 then v_has_neg := true; end if;
    v_scale := v_scale + abs(p_flows[k]);
  end loop;
  if not (v_has_pos and v_has_neg) then return null; end if;

  -- Newton-Raphson
  for it in 1 .. 60 loop
    v_f := 0; v_df := 0;
    for k in 1 .. v_n loop
      v_f := v_f + p_flows[k] / power(1 + v_r, k - 1);
      v_df := v_df - (k - 1) * p_flows[k] / power(1 + v_r, k);
    end loop;
    exit when v_df = 0;
    v_step := v_f / v_df;
    v_r := v_r - v_step;
    exit when v_r <= -0.99 or v_r >= 5;
    if abs(v_step) < 0.000000000000001 then
      if abs(lending.npv_at(p_flows, v_r)) < v_scale * 0.000000001 then
        return v_r;
      end if;
      exit;
    end if;
  end loop;

  -- Bisección de respaldo
  v_flo := lending.npv_at(p_flows, v_lo);
  v_fhi := lending.npv_at(p_flows, v_hi);
  if v_flo = 0 then return v_lo; end if;
  if v_fhi = 0 then return v_hi; end if;
  if sign(v_flo) = sign(v_fhi) then return null; end if;
  for it in 1 .. 300 loop
    v_mid := (v_lo + v_hi) / 2;
    v_fmid := lending.npv_at(p_flows, v_mid);
    exit when v_fmid = 0 or (v_hi - v_lo) < 0.0000000000000001;
    if sign(v_fmid) = sign(v_flo) then
      v_lo := v_mid; v_flo := v_fmid;
    else
      v_hi := v_mid; v_fhi := v_fmid;
    end if;
  end loop;
  return (v_lo + v_hi) / 2;
end;
$$;

-- TEA = (1 + tir)^períodos_por_año - 1, redondeada a 8 decimales (numeric(12,8)).
create or replace function lending.effective_annual_rate(p_flows numeric[], p_periods_per_year int)
returns numeric
language plpgsql
immutable
security definer
set search_path = ''
as $$
declare
  v_irr numeric;
begin
  if p_periods_per_year is null or p_periods_per_year < 1 then
    perform lending.fail('LND006', 'Períodos por año inválidos.');
  end if;
  v_irr := lending.irr_per_period(p_flows);
  if v_irr is null then return null; end if;
  return round(power(1 + v_irr, p_periods_per_year) - 1, 8);
end;
$$;

-- ---------------------------------------------------------------------------
-- Condiciones completas de un préstamo (comisión + calendario + totales + TEA)
-- ---------------------------------------------------------------------------
-- Comisión de apertura = round(P × pct / 100, 2), según p_fee_mode:
--   deducted  se descuenta del desembolso; las cuotas son sobre P.
--   upfront   el cliente la paga aparte al inicio; las cuotas son sobre P.
--   financed  se suma al capital; las cuotas son sobre P + comisión.
-- Flujo del cliente para la TEA: t0 = lo que realmente recibe (P - comisión
-- en deducted/upfront; P en financed); t1..tn = -cuotas. La TIR es por
-- período (no usa fechas reales).
create or replace function lending.loan_terms_calc(
  p_method      text,
  p_frequency   text,
  p_principal   numeric,
  p_annual_rate numeric,
  p_n           int,
  p_first       date,
  p_fee_pct     numeric default 0,
  p_fee_mode    text default 'deducted'
)
returns jsonb
language plpgsql
immutable
security definer
set search_path = ''
as $$
declare
  v_fee numeric;
  v_financed numeric;
  v_net numeric;
  v_cash numeric;
  v_flows numeric[];
  v_rows jsonb := '[]'::jsonb;
  v_total_pay numeric := 0;
  v_total_int numeric := 0;
  v_ppy int := lending.periods_per_year(p_frequency);
  v_tea numeric;
  r record;
begin
  if p_fee_mode not in ('deducted', 'financed', 'upfront') then
    perform lending.fail('LND006', 'Modo de comisión desconocido.');
  end if;
  if p_fee_pct is null or p_fee_pct < 0 or p_fee_pct > 100 then
    perform lending.fail('LND006', 'La comisión debe estar entre 0 y 100 %.');
  end if;

  v_fee := round(p_principal * p_fee_pct / 100, 2);
  v_financed := case when p_fee_mode = 'financed' then p_principal + v_fee else p_principal end;
  -- Lo que el cliente recibe neto (base de la TEA) y lo que sale de caja.
  v_net := case when p_fee_mode = 'financed' then p_principal else p_principal - v_fee end;
  v_cash := case when p_fee_mode = 'deducted' then p_principal - v_fee else p_principal end;
  if v_net <= 0 then
    perform lending.fail('LND006', 'La comisión no puede ser igual o mayor que el monto.');
  end if;

  v_flows := array[v_net];
  for r in select * from lending.compute_schedule(p_method, p_frequency, v_financed, p_annual_rate, p_n, p_first) loop
    v_flows := v_flows || (-r.payment);
    v_total_pay := v_total_pay + r.payment;
    v_total_int := v_total_int + r.interest;
    v_rows := v_rows || jsonb_build_object(
      'number', r.number,
      'due_date', r.due_date,
      'payment', r.payment::text,
      'principal', r.principal::text,
      'interest', r.interest::text,
      'balance', r.balance::text
    );
  end loop;

  v_tea := lending.effective_annual_rate(v_flows, v_ppy);

  return jsonb_build_object(
    'method', p_method,
    'frequency', p_frequency,
    'principal', round(p_principal, 2)::text,
    'annual_rate', p_annual_rate::text,
    'term_count', p_n,
    'fee_pct', p_fee_pct::text,
    'fee_mode', p_fee_mode,
    'fee', v_fee::text,
    'financed_principal', round(v_financed, 2)::text,
    'cash_disbursed', round(v_cash, 2)::text,
    'net_to_client', round(v_net, 2)::text,
    'installments', v_rows,
    'total_payments', round(v_total_pay, 2)::text,
    'total_interest', round(v_total_int, 2)::text,
    'total_cost', round(v_total_int + v_fee, 2)::text,
    'effective_annual_rate', v_tea::text,
    'periods_per_year', v_ppy
  );
end;
$$;

-- Solo la TEA de unas condiciones (no necesita fechas: la TIR es por período).
create or replace function lending.terms_tea(
  p_method      text,
  p_frequency   text,
  p_principal   numeric,
  p_annual_rate numeric,
  p_n           int,
  p_fee_pct     numeric default 0,
  p_fee_mode    text default 'deducted'
)
returns numeric
language sql
immutable
security definer
set search_path = ''
as $$
  select (lending.loan_terms_calc(p_method, p_frequency, p_principal, p_annual_rate, p_n,
                                  date '2000-01-15', p_fee_pct, p_fee_mode) ->> 'effective_annual_rate')::numeric;
$$;

-- Nadie del lado de la API ejecuta estas funciones directamente.
revoke all on function
  lending.periods_per_year(text),
  lending.due_dates(date, text, int),
  lending.compute_schedule(text, text, numeric, numeric, int, date),
  lending.npv_at(numeric[], numeric),
  lending.irr_per_period(numeric[]),
  lending.effective_annual_rate(numeric[], int),
  lending.loan_terms_calc(text, text, numeric, numeric, int, date, numeric, text),
  lending.terms_tea(text, text, numeric, numeric, int, numeric, text)
  from public, anon, authenticated;


-- =============================================================================
-- 0033_lending_rate_caps_plans.sql
-- =============================================================================
-- Kipo Créditos — F1: tasas máximas legales y planes de pago
-- (docs/creditos/PLAN.md, secciones 4.1, 4.3, 6.11 y 7).
--
--   lending.legal_rate_caps  tope de TEA por segmento (BCR), con vigencia.
--     * Sin traslapes por (org, segmento): restricción de exclusión (GiST)
--       sobre el rango de fechas. Requiere la extensión `btree_gist`, que
--       Supabase incluye ("create extension btree_gist" en el esquema
--       `extensions`).
--     * Solo anexado en la práctica: no se borra nunca y lo único que puede
--       cambiar una fila es ACORTAR su `valid_to` (cerrar el tramo). Corregir
--       un tope = cerrar el tramo y cargar otro (lo hace add_legal_rate_cap).
--   lending.loan_plans       plantillas de préstamo (método, frecuencia, tasa,
--                            comisión, límites y cláusula de mora).
--   lending.current_cap / lending.validate_plan_cap  usadas por las RPC.
--
-- Tasas como fracción decimal (0.36 = 36 %); origination_fee_pct en
-- porcentaje (2.5 = 2.5 %).
--
-- Requiere 0028 y 0032. Idempotente.

create extension if not exists btree_gist with schema extensions;

-- ---------------------------------------------------------------------------
-- legal_rate_caps
-- ---------------------------------------------------------------------------
create table if not exists lending.legal_rate_caps (
  id                         uuid primary key default gen_random_uuid(),
  org_id                     uuid not null references lending.organizations(id) on delete restrict,
  segment                    text not null check (segment in ('consumo', 'microcredito', 'empresa', 'vivienda', 'otro')),
  max_effective_annual_rate  numeric(12,8) not null check (max_effective_annual_rate > 0 and max_effective_annual_rate <= 10),
  valid_from                 date not null,
  valid_to                   date,                -- null = sin fecha de fin (tramo abierto)
  source                     text not null check (char_length(btrim(source)) between 3 and 300),
  loaded_by                  uuid,
  created_at                 timestamptz not null default now(),
  check (valid_to is null or valid_to >= valid_from),
  constraint legal_rate_caps_no_overlap exclude using gist (
    org_id with =,
    segment with =,
    daterange(valid_from, valid_to, '[]') with &&
  )
);
create index if not exists idx_lending_caps_org_segment on lending.legal_rate_caps (org_id, segment, valid_from desc);

-- Protección: nunca DELETE/TRUNCATE; UPDATE solo para ACORTAR valid_to.
create or replace function lending.guard_rate_cap()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    if (to_jsonb(new) - 'valid_to') is distinct from (to_jsonb(old) - 'valid_to') then
      perform lending.fail('LND012', 'Un tope legal no se edita: cierra el tramo y carga uno nuevo.');
    end if;
    if new.valid_to is null or (old.valid_to is not null and new.valid_to > old.valid_to) then
      perform lending.fail('LND012', 'Un tramo de tope legal solo puede cerrarse antes, nunca extenderse.');
    end if;
    return new;
  end if;
  perform lending.fail('LND012', 'Los topes legales son de solo anexado: no se borran (cierra el tramo y carga uno nuevo).');
  return null;
end;
$$;

drop trigger if exists trg_guard on lending.legal_rate_caps;
create trigger trg_guard before update or delete on lending.legal_rate_caps
  for each row execute function lending.guard_rate_cap();
drop trigger if exists trg_guard_truncate on lending.legal_rate_caps;
create trigger trg_guard_truncate before truncate on lending.legal_rate_caps
  for each statement execute function lending.guard_rate_cap();

-- ---------------------------------------------------------------------------
-- loan_plans
-- ---------------------------------------------------------------------------
create table if not exists lending.loan_plans (
  id                      uuid primary key default gen_random_uuid(),
  org_id                  uuid not null references lending.organizations(id) on delete restrict,
  name                    text not null check (char_length(btrim(name)) between 2 and 120),
  description             text check (description is null or char_length(description) <= 500),
  segment                 text not null check (segment in ('consumo', 'microcredito', 'empresa', 'vivienda', 'otro')),
  method                  text not null check (method in ('french', 'german', 'flat')),
  frequency               text not null check (frequency in ('weekly', 'biweekly', 'semimonthly', 'monthly')),
  annual_rate             numeric(12,8) not null check (annual_rate >= 0 and annual_rate <= 10),
  min_amount              numeric(14,2) not null check (min_amount > 0),
  max_amount              numeric(14,2) not null,
  min_term                int not null check (min_term >= 1),
  max_term                int not null check (max_term <= 520),
  origination_fee_pct     numeric(7,4) not null default 0 check (origination_fee_pct >= 0 and origination_fee_pct <= 100),
  origination_fee_mode    text not null default 'deducted' check (origination_fee_mode in ('deducted', 'financed', 'upfront')),
  late_interest_annual    numeric(12,8) not null default 0 check (late_interest_annual >= 0 and late_interest_annual <= 10),
  grace_days              int check (grace_days is null or (grace_days between 0 and 30)),
  active                  boolean not null default true,
  created_at              timestamptz not null default now(),
  created_by              uuid,
  updated_at              timestamptz not null default now(),
  updated_by              uuid,
  check (max_amount >= min_amount),
  check (max_term >= min_term)
);
create unique index if not exists uq_lending_plans_org_name on lending.loan_plans (org_id, lower(btrim(name)));
create index if not exists idx_lending_plans_org_active on lending.loan_plans (org_id, active);

-- Bitácora genérica
do $$
declare
  t text;
begin
  foreach t in array array['legal_rate_caps', 'loan_plans']
  loop
    execute format('drop trigger if exists trg_audit on lending.%I', t);
    execute format(
      'create trigger trg_audit after insert or update or delete on lending.%I for each row execute function lending.audit_trigger()',
      t
    );
  end loop;
end;
$$;

-- ---------------------------------------------------------------------------
-- RLS y permisos
-- ---------------------------------------------------------------------------
alter table lending.legal_rate_caps enable row level security;
alter table lending.loan_plans      enable row level security;

drop policy if exists legal_rate_caps_select on lending.legal_rate_caps;
create policy legal_rate_caps_select on lending.legal_rate_caps
  for select to authenticated using (org_id in (select lending.my_org_ids()));

drop policy if exists loan_plans_select on lending.loan_plans;
create policy loan_plans_select on lending.loan_plans
  for select to authenticated using (org_id in (select lending.my_org_ids()));

revoke all on lending.legal_rate_caps, lending.loan_plans from public, anon, authenticated;
grant select on lending.legal_rate_caps, lending.loan_plans to authenticated;

-- ---------------------------------------------------------------------------
-- Auxiliares de tope legal
-- ---------------------------------------------------------------------------

-- Hoy en la zona horaria de la organización.
create or replace function lending.org_today(p_org uuid)
returns date
language sql
stable
security definer
set search_path = ''
as $$
  select (now() at time zone coalesce((select o.timezone from lending.organizations o where o.id = p_org), 'UTC'))::date;
$$;

-- Tope vigente para (organización, segmento) en una fecha (hoy por defecto).
-- Devuelve cero o una fila gracias a la exclusión de traslapes.
create or replace function lending.current_cap(p_org uuid, p_segment text, p_as_of date default null)
returns lending.legal_rate_caps
language sql
stable
security definer
set search_path = ''
as $$
  select c.*
  from lending.legal_rate_caps c
  where c.org_id = p_org
    and c.segment = p_segment
    and daterange(c.valid_from, c.valid_to, '[]') @> coalesce(p_as_of, lending.org_today(p_org))
  limit 1;
$$;

-- Valida unas condiciones contra el tope vigente de su segmento (PLAN 4.3,
-- 6.4 y 6.11): la TEA del PEOR CASO y (TEA + sobretasa moratoria) no pueden
-- superarlo; sin tope vigente se rechaza. Peor caso = máximo de la TEA con
-- comisión sobre {monto mínimo, monto máximo} x {plazo mínimo, intermedio,
-- máximo} (el plazo mínimo encarece la comisión; en flat un plazo largo sube
-- la TEA; el redondeo a centavos añade ruido en montos chicos). Es una guarda
-- del plan: la validación legal definitiva se repite con el monto y plazo
-- reales al crear cada préstamo (F3). Lanza LND010; si pasa devuelve el
-- detalle.
create or replace function lending.validate_plan_cap(
  p_org          uuid,
  p_segment      text,
  p_method       text,
  p_frequency    text,
  p_annual_rate  numeric,
  p_min_amount   numeric,
  p_max_amount   numeric,
  p_min_term     int,
  p_max_term     int,
  p_fee_pct      numeric,
  p_fee_mode     text,
  p_late_annual  numeric
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_cap lending.legal_rate_caps;
  v_worst numeric := null;
  v_tea numeric;
  v_amt numeric;
  v_term int;
begin
  v_cap := lending.current_cap(p_org, p_segment);
  if v_cap.id is null then
    perform lending.fail('LND010', format('No hay un tope legal vigente cargado para el segmento "%s". Carga la tasa máxima del BCR primero.', p_segment));
  end if;

  foreach v_amt in array array[p_min_amount, p_max_amount] loop
    foreach v_term in array array[p_min_term, (p_min_term + p_max_term) / 2, p_max_term] loop
      v_tea := lending.terms_tea(p_method, p_frequency, v_amt, p_annual_rate, v_term, p_fee_pct, p_fee_mode);
      if v_tea is not null and (v_worst is null or v_tea > v_worst) then v_worst := v_tea; end if;
    end loop;
  end loop;

  if v_worst is null then
    perform lending.fail('LND006', 'No se pudo calcular la TEA de este plan.');
  end if;
  if v_worst > v_cap.max_effective_annual_rate then
    perform lending.fail('LND010', format('La TEA del plan en el peor caso (%s %%) supera el tope legal vigente (%s %%).',
      round(v_worst * 100, 2), round(v_cap.max_effective_annual_rate * 100, 2)));
  end if;
  if v_worst + coalesce(p_late_annual, 0) > v_cap.max_effective_annual_rate then
    perform lending.fail('LND010', format('La TEA del plan (%s %%) más la sobretasa moratoria (%s %%) supera el tope legal vigente (%s %%).',
      round(v_worst * 100, 2), round(coalesce(p_late_annual, 0) * 100, 2), round(v_cap.max_effective_annual_rate * 100, 2)));
  end if;

  return jsonb_build_object(
    'cap_id', v_cap.id,
    'cap_rate', v_cap.max_effective_annual_rate::text,
    'cap_valid_to', v_cap.valid_to,
    'worst_case_tea', v_worst::text,
    'tea_plus_late', (v_worst + coalesce(p_late_annual, 0))::text
  );
end;
$$;

revoke all on function
  lending.guard_rate_cap(),
  lending.org_today(uuid),
  lending.current_cap(uuid, text, date),
  lending.validate_plan_cap(uuid, text, text, text, numeric, numeric, numeric, int, int, numeric, text, numeric)
  from public, anon, authenticated;


-- =============================================================================
-- 0034_lending_api_clients_plans.sql
-- =============================================================================
-- Kipo Créditos — F1: API de clientes, tasas máximas, planes de pago y
-- simulador (docs/creditos/PLAN.md, secciones 7 y 8).
--
-- Vistas de lectura (security_invoker; RLS de quien consulta):
--   v_clients, v_client_detail, v_loan_plans, v_legal_rate_caps
--   * v_client_detail: `doc_number` solo lo recibe owner/admin/officer (la RLS
--     de client_identities no entrega filas al cajero ni al auditor); todos
--     ven `doc_masked`. `documents` (archivos KYC) también solo esos tres roles.
--
-- RPC de escritura (security definer, search_path vacío, llave de
-- idempotencia, rol + aal2 + organización activa ANTES de tocar nada):
--   upsert_client, set_client_status, register_client_document   owner/admin/officer
--   add_legal_rate_cap, upsert_loan_plan                         owner/admin
-- RPC de lectura (sin efectos): search_clients (cualquier miembro),
--   preview_schedule (owner/admin/officer).
--
-- Códigos de error nuevos o reutilizados: LND006 datos inválidos, LND010
-- tope legal (tasa por encima, o sin tope vigente), LND012 solo anexado.
--
-- Requiere 0028–0033. Idempotente.

-- ---------------------------------------------------------------------------
-- Auxiliares de validación de JSON (internos; authenticated no los ejecuta)
-- ---------------------------------------------------------------------------

-- Texto recortado de p_obj->p_key; null si falta o está vacío.
create or replace function lending.json_text(
  p_obj jsonb, p_key text, p_label text, p_min int, p_max int, p_required boolean default false
)
returns text
language plpgsql
immutable
security definer
set search_path = ''
as $$
declare
  v text;
begin
  if p_obj ? p_key and jsonb_typeof(p_obj -> p_key) not in ('string', 'null') then
    perform lending.fail('LND006', format('%s debe ser texto.', p_label));
  end if;
  v := nullif(btrim(coalesce(p_obj ->> p_key, '')), '');
  if v is null then
    if p_required then
      perform lending.fail('LND006', format('%s es obligatorio.', p_label));
    end if;
    return null;
  end if;
  if char_length(v) < p_min or char_length(v) > p_max then
    perform lending.fail('LND006', format('%s debe tener entre %s y %s caracteres.', p_label, p_min, p_max));
  end if;
  return v;
end;
$$;

-- Número de p_obj->p_key (acepta número JSON o texto numérico); null si falta
-- o está vacío. Valida rango y máximo de decimales.
create or replace function lending.json_num(
  p_obj jsonb, p_key text, p_label text, p_min numeric, p_max numeric, p_decimals int
)
returns numeric
language plpgsql
immutable
security definer
set search_path = ''
as $$
declare
  v text;
  n numeric;
begin
  if p_obj ? p_key and jsonb_typeof(p_obj -> p_key) not in ('string', 'number', 'null') then
    perform lending.fail('LND006', format('%s debe ser un número.', p_label));
  end if;
  v := nullif(btrim(coalesce(p_obj ->> p_key, '')), '');
  if v is null then return null; end if;
  if v !~ '^-?[0-9]{1,15}(\.[0-9]{1,12})?$' then
    perform lending.fail('LND006', format('%s debe ser un número válido.', p_label));
  end if;
  n := v::numeric;
  if n <> round(n, p_decimals) then
    perform lending.fail('LND006', format('%s admite hasta %s decimales.', p_label, p_decimals));
  end if;
  if n < p_min or n > p_max then
    perform lending.fail('LND006', format('%s debe estar entre %s y %s.', p_label, p_min, p_max));
  end if;
  return n;
end;
$$;

-- Fecha ISO de p_obj->p_key; null si falta o está vacía.
create or replace function lending.json_date(p_obj jsonb, p_key text, p_label text)
returns date
language plpgsql
immutable
security definer
set search_path = ''
as $$
declare
  v text := nullif(btrim(coalesce(p_obj ->> p_key, '')), '');
begin
  if v is null then return null; end if;
  if v !~ '^\d{4}-\d{2}-\d{2}$' then
    perform lending.fail('LND006', format('%s debe ser una fecha (AAAA-MM-DD).', p_label));
  end if;
  begin
    return v::date;
  exception when others then
    perform lending.fail('LND006', format('%s no es una fecha válida.', p_label));
  end;
  return null;
end;
$$;

-- ---------------------------------------------------------------------------
-- Vistas
-- ---------------------------------------------------------------------------

create or replace view lending_api.v_clients
with (security_invoker = true) as
select
  c.id,
  c.org_id,
  c.code,
  c.full_name,
  c.phone,
  c.email,
  c.city,
  c.status,
  c.risk_level,
  c.doc_type,
  c.doc_masked,
  c.created_at,
  c.updated_at
from lending.clients c;

create or replace view lending_api.v_client_detail
with (security_invoker = true) as
select
  c.id,
  c.org_id,
  c.code,
  c.full_name,
  c.phone,
  c.email,
  c.address,
  c.city,
  c.birth_date,
  c.occupation,
  c.employer,
  c.monthly_income,
  c.status,
  c.notes,
  c.risk_level,
  c.created_at,
  c.updated_at,
  c.doc_type,
  c.doc_masked,
  -- Número completo: la RLS de client_identities solo devuelve fila a
  -- owner/admin/officer; para cajero y auditor queda null.
  i.doc_number,
  lending.has_role(c.org_id, array['owner', 'admin', 'officer']) as can_view_identity,
  (select coalesce(jsonb_agg(jsonb_build_object(
            'id', r.id, 'name', r.name, 'phone', r.phone, 'relationship', r.relationship
          ) order by r.created_at, r.id), '[]'::jsonb)
     from lending.client_references r
    where r.client_id = c.id) as client_references,
  (select coalesce(jsonb_agg(jsonb_build_object(
            'id', d.id, 'kind', d.kind, 'storage_path', d.storage_path,
            'mime', d.mime, 'size_bytes', d.size_bytes, 'created_at', d.created_at
          ) order by d.created_at, d.id), '[]'::jsonb)
     from lending.client_documents d
    where d.client_id = c.id) as documents
from lending.clients c
left join lending.client_identities i on i.client_id = c.id;

create or replace view lending_api.v_loan_plans
with (security_invoker = true) as
select
  p.id,
  p.org_id,
  p.name,
  p.description,
  p.segment,
  p.method,
  p.frequency,
  p.annual_rate,
  p.min_amount,
  p.max_amount,
  p.min_term,
  p.max_term,
  p.origination_fee_pct,
  p.origination_fee_mode,
  p.late_interest_annual,
  p.grace_days,
  p.active,
  p.created_at,
  p.updated_at,
  cap.max_effective_annual_rate as cap_rate,
  cap.valid_to as cap_valid_to
from lending.loan_plans p
left join lending.organizations o on o.id = p.org_id
left join lateral (
  select c.max_effective_annual_rate, c.valid_to
  from lending.legal_rate_caps c
  where c.org_id = p.org_id
    and c.segment = p.segment
    and daterange(c.valid_from, c.valid_to, '[]') @> (now() at time zone coalesce(o.timezone, 'UTC'))::date
  limit 1
) cap on true;

create or replace view lending_api.v_legal_rate_caps
with (security_invoker = true) as
select
  c.id,
  c.org_id,
  c.segment,
  c.max_effective_annual_rate,
  c.valid_from,
  c.valid_to,
  c.source,
  c.loaded_by,
  c.created_at,
  (daterange(c.valid_from, c.valid_to, '[]') @> (now() at time zone coalesce(o.timezone, 'UTC'))::date) as is_current,
  case
    when c.valid_to is not null
         and daterange(c.valid_from, c.valid_to, '[]') @> (now() at time zone coalesce(o.timezone, 'UTC'))::date
      then c.valid_to - (now() at time zone coalesce(o.timezone, 'UTC'))::date
  end as days_to_expiry
from lending.legal_rate_caps c
left join lending.organizations o on o.id = c.org_id;

revoke all on lending_api.v_clients, lending_api.v_client_detail, lending_api.v_loan_plans, lending_api.v_legal_rate_caps
  from public, anon, authenticated;
grant select on lending_api.v_clients, lending_api.v_client_detail, lending_api.v_loan_plans, lending_api.v_legal_rate_caps
  to authenticated;

-- ---------------------------------------------------------------------------
-- upsert_client
-- ---------------------------------------------------------------------------
-- p_client: campos de la ficha (con "id" para editar; sin "id" crea y asigna
--   el código correlativo CL-000123). En edición solo cambian las claves
--   presentes.
-- p_identity: {"doc_type": "DUI|NIT|PASAPORTE|OTRO", "doc_number": "..."}.
--   Obligatorio al crear; opcional al editar.
-- p_references: arreglo [{name, phone, relationship}] (máx. 5); null = sin cambios.
create or replace function lending_api.upsert_client(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_client            jsonb,
  p_identity          jsonb default null,
  p_references        jsonb default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_key text;
  v_id uuid;
  v_is_new boolean;
  v_old lending.clients;
  v_new lending.clients;
  v_n bigint;
  v_today date;
  v_doc_type text;
  v_doc_raw text;
  v_doc_norm text;
  v_hash text;
  v_dup_code text;
  v_ref jsonb;
  v_result jsonb;
  v_val text;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin', 'officer']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'upsert_client');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  if p_client is null or jsonb_typeof(p_client) <> 'object' then
    perform lending.fail('LND006', 'Faltan los datos del cliente.');
  end if;
  for v_key in select jsonb_object_keys(p_client) loop
    if v_key <> all (array['id', 'full_name', 'phone', 'email', 'address', 'city', 'birth_date',
                           'occupation', 'employer', 'monthly_income', 'notes', 'risk_level']) then
      perform lending.fail('LND006', format('Campo desconocido en la ficha del cliente: %s.', v_key));
    end if;
  end loop;

  if p_client ? 'id' and jsonb_typeof(p_client -> 'id') <> 'null' and nullif(p_client ->> 'id', '') is not null then
    begin
      v_id := (p_client ->> 'id')::uuid;
    exception when others then
      perform lending.fail('LND006', 'El identificador del cliente no es válido.');
    end;
  end if;
  v_is_new := v_id is null;
  v_today := lending.org_today(p_org_id);

  if v_is_new then
    v_new.org_id := p_org_id;
    v_new.status := 'active';
  else
    select * into v_old from lending.clients c where c.id = v_id and c.org_id = p_org_id for update;
    if not found then
      perform lending.fail('LND006', 'El cliente no existe en esta organización.');
    end if;
    v_new := v_old;
  end if;

  if p_client ? 'full_name' then v_new.full_name := lending.json_text(p_client, 'full_name', 'El nombre', 2, 160, true); end if;
  if p_client ? 'phone' then
    v_new.phone := lending.json_text(p_client, 'phone', 'El teléfono', 6, 30);
    if v_new.phone is not null and v_new.phone !~ '^[0-9+()\-\s.]{6,30}$' then
      perform lending.fail('LND006', 'El teléfono solo admite números, espacios y + ( ) - .');
    end if;
  end if;
  if p_client ? 'email' then
    v_new.email := lending.json_text(p_client, 'email', 'El correo', 5, 160);
    if v_new.email is not null and v_new.email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
      perform lending.fail('LND006', 'El correo no tiene un formato válido.');
    end if;
  end if;
  if p_client ? 'address' then v_new.address := lending.json_text(p_client, 'address', 'La dirección', 2, 300); end if;
  if p_client ? 'city' then v_new.city := lending.json_text(p_client, 'city', 'La ciudad', 2, 80); end if;
  if p_client ? 'occupation' then v_new.occupation := lending.json_text(p_client, 'occupation', 'La ocupación', 2, 120); end if;
  if p_client ? 'employer' then v_new.employer := lending.json_text(p_client, 'employer', 'El empleador', 2, 120); end if;
  if p_client ? 'notes' then v_new.notes := lending.json_text(p_client, 'notes', 'Las notas', 1, 2000); end if;
  if p_client ? 'birth_date' then
    v_new.birth_date := lending.json_date(p_client, 'birth_date', 'La fecha de nacimiento');
    if v_new.birth_date is not null and (v_new.birth_date < date '1900-01-01' or v_new.birth_date > v_today) then
      perform lending.fail('LND006', 'La fecha de nacimiento no es razonable.');
    end if;
  end if;
  if p_client ? 'monthly_income' then
    v_new.monthly_income := lending.json_num(p_client, 'monthly_income', 'El ingreso mensual', 0, 99999999999.99, 2);
  end if;
  if p_client ? 'risk_level' then
    v_val := lending.json_text(p_client, 'risk_level', 'El nivel de riesgo', 3, 6);
    if v_val is not null and v_val not in ('low', 'medium', 'high') then
      perform lending.fail('LND006', 'El nivel de riesgo debe ser bajo, medio o alto.');
    end if;
    v_new.risk_level := v_val;
  end if;
  if v_new.full_name is null then
    perform lending.fail('LND006', 'El nombre del cliente es obligatorio.');
  end if;

  -- Identidad
  if p_identity is not null then
    if jsonb_typeof(p_identity) <> 'object' then
      perform lending.fail('LND006', 'La identidad del cliente no es válida.');
    end if;
    v_doc_type := upper(coalesce(lending.json_text(p_identity, 'doc_type', 'El tipo de documento', 3, 9, true), ''));
    if v_doc_type not in ('DUI', 'NIT', 'PASAPORTE', 'OTRO') then
      perform lending.fail('LND006', 'El tipo de documento debe ser DUI, NIT, PASAPORTE u OTRO.');
    end if;
    v_doc_raw := lending.json_text(p_identity, 'doc_number', 'El número de documento', 4, 40, true);
    v_doc_norm := lending.normalize_doc(v_doc_raw);
    if v_doc_type = 'DUI' and v_doc_norm !~ '^[0-9]{9}$' then
      perform lending.fail('LND006', 'El DUI debe tener 9 dígitos.');
    elsif v_doc_type = 'NIT' and v_doc_norm !~ '^[0-9]{14}$' then
      perform lending.fail('LND006', 'El NIT debe tener 14 dígitos.');
    elsif v_doc_type in ('PASAPORTE', 'OTRO') and v_doc_norm !~ '^[A-Z0-9]{4,20}$' then
      perform lending.fail('LND006', 'El número de documento debe tener entre 4 y 20 letras o dígitos.');
    end if;
    v_hash := lending.doc_hash(v_doc_norm);

    -- Serializa altas simultáneas del mismo documento.
    perform pg_advisory_xact_lock(hashtextextended('lending.doc:' || p_org_id::text || ':' || v_doc_type || ':' || v_hash, 0));
    select c.code into v_dup_code
    from lending.client_identities i
    join lending.clients c on c.id = i.client_id
    where i.org_id = p_org_id and i.doc_type = v_doc_type and i.doc_number_hash = v_hash
      and (v_id is null or i.client_id <> v_id)
    limit 1;
    if v_dup_code is not null then
      perform lending.fail('LND006', format('Ya existe un cliente con ese documento (%s).', v_dup_code));
    end if;
    v_new.doc_type := v_doc_type;
    v_new.doc_masked := lending.mask_doc(v_doc_norm);
  elsif v_is_new then
    perform lending.fail('LND006', 'El documento de identidad es obligatorio para crear un cliente.');
  end if;

  -- Referencias
  if p_references is not null then
    if jsonb_typeof(p_references) <> 'array' or jsonb_array_length(p_references) > 5 then
      perform lending.fail('LND006', 'Las referencias deben ser una lista de hasta 5 personas.');
    end if;
    for v_ref in select * from jsonb_array_elements(p_references) loop
      if jsonb_typeof(v_ref) <> 'object' then
        perform lending.fail('LND006', 'Referencia inválida.');
      end if;
      perform lending.json_text(v_ref, 'name', 'El nombre de la referencia', 2, 120, true);
      perform lending.json_text(v_ref, 'phone', 'El teléfono de la referencia', 6, 30);
      perform lending.json_text(v_ref, 'relationship', 'El parentesco de la referencia', 2, 60);
    end loop;
  end if;

  -- Escritura
  if v_is_new then
    update lending.counters set next = next + 1
     where org_id = p_org_id and kind = 'client'
    returning next - 1 into v_n;
    if v_n is null then
      perform lending.fail('LND007', 'La organización no tiene contador de clientes.');
    end if;
    v_new.code := 'CL-' || lpad(v_n::text, 6, '0');
    insert into lending.clients (
      org_id, code, full_name, phone, email, address, city, birth_date, occupation, employer,
      monthly_income, status, notes, risk_level, doc_type, doc_masked, created_by, updated_by
    ) values (
      p_org_id, v_new.code, v_new.full_name, v_new.phone, v_new.email, v_new.address, v_new.city,
      v_new.birth_date, v_new.occupation, v_new.employer, v_new.monthly_income, 'active', v_new.notes,
      v_new.risk_level, v_new.doc_type, v_new.doc_masked, auth.uid(), auth.uid()
    ) returning * into v_new;
    v_id := v_new.id;
  else
    update lending.clients set
      full_name = v_new.full_name, phone = v_new.phone, email = v_new.email, address = v_new.address,
      city = v_new.city, birth_date = v_new.birth_date, occupation = v_new.occupation,
      employer = v_new.employer, monthly_income = v_new.monthly_income, notes = v_new.notes,
      risk_level = v_new.risk_level, doc_type = v_new.doc_type, doc_masked = v_new.doc_masked,
      updated_at = now(), updated_by = auth.uid()
    where id = v_id
    returning * into v_new;
  end if;

  if p_identity is not null then
    insert into lending.client_identities (client_id, org_id, doc_type, doc_number, doc_number_hash, created_by, updated_by)
    values (v_id, p_org_id, v_doc_type, v_doc_raw, v_hash, auth.uid(), auth.uid())
    on conflict (client_id) do update
      set doc_type = excluded.doc_type,
          doc_number = excluded.doc_number,
          doc_number_hash = excluded.doc_number_hash,
          updated_at = now(),
          updated_by = auth.uid();
  end if;

  if p_references is not null then
    delete from lending.client_references where client_id = v_id and org_id = p_org_id;
    insert into lending.client_references (org_id, client_id, name, phone, relationship, created_by)
    select p_org_id, v_id,
           btrim(r ->> 'name'),
           nullif(btrim(coalesce(r ->> 'phone', '')), ''),
           nullif(btrim(coalesce(r ->> 'relationship', '')), ''),
           auth.uid()
    from jsonb_array_elements(p_references) with ordinality as t(r, ord)
    order by ord;
  end if;

  v_result := jsonb_build_object('client_id', v_id, 'code', v_new.code, 'created', v_is_new, 'replayed', false);

  perform lending.audit(
    p_org_id,
    case when v_is_new then 'create_client' else 'update_client' end,
    'clients', v_id,
    case when v_is_new then null else to_jsonb(v_old) end,
    to_jsonb(v_new) || jsonb_build_object('identity_changed', p_identity is not null, 'references_replaced', p_references is not null)
  );
  perform lending.idem_end(p_org_id, p_idempotency_key, 'upsert_client', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- set_client_status
-- ---------------------------------------------------------------------------
create or replace function lending_api.set_client_status(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_client_id         uuid,
  p_status            text,
  p_reason            text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_old lending.clients;
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin', 'officer']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'set_client_status');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  if p_status is null or p_status not in ('active', 'blocked', 'archived') then
    perform lending.fail('LND006', 'Estado de cliente inválido.');
  end if;
  if p_status <> 'active' and (v_reason is null or char_length(v_reason) < 3) then
    perform lending.fail('LND006', 'Indica el motivo (mínimo 3 caracteres) para bloquear o archivar a un cliente.');
  end if;
  if v_reason is not null and char_length(v_reason) > 500 then
    perform lending.fail('LND006', 'El motivo admite hasta 500 caracteres.');
  end if;

  select * into v_old from lending.clients c where c.id = p_client_id and c.org_id = p_org_id for update;
  if not found then
    perform lending.fail('LND006', 'El cliente no existe en esta organización.');
  end if;

  update lending.clients set status = p_status, updated_at = now(), updated_by = auth.uid() where id = p_client_id;

  v_result := jsonb_build_object('client_id', p_client_id, 'status', p_status, 'replayed', false);
  perform lending.audit(p_org_id, 'set_client_status', 'clients', p_client_id,
    jsonb_build_object('status', v_old.status),
    jsonb_build_object('status', p_status, 'reason', v_reason));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'set_client_status', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- register_client_document
-- ---------------------------------------------------------------------------
-- El archivo ya se subió a `lending-kyc/{org_id}/{client_id}/...` con una URL
-- firmada de subida; esta RPC valida la ruta y registra los metadatos.
create or replace function lending_api.register_client_document(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_client_id         uuid,
  p_kind              text,
  p_storage_path      text,
  p_mime              text,
  p_size_bytes        bigint
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_id uuid;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin', 'officer']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'register_client_document');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  if not exists (select 1 from lending.clients c where c.id = p_client_id and c.org_id = p_org_id) then
    perform lending.fail('LND006', 'El cliente no existe en esta organización.');
  end if;
  if p_kind is null or p_kind not in ('id_front', 'id_back', 'proof_income', 'contract', 'other') then
    perform lending.fail('LND006', 'Tipo de documento inválido.');
  end if;
  if p_mime is null or p_mime not in ('image/jpeg', 'image/png', 'image/webp', 'application/pdf') then
    perform lending.fail('LND006', 'Solo se aceptan imágenes (JPG, PNG, WEBP) o PDF.');
  end if;
  if p_size_bytes is null or p_size_bytes <= 0 or p_size_bytes > 10485760 then
    perform lending.fail('LND006', 'El archivo debe pesar entre 1 byte y 10 MB.');
  end if;
  -- Ruta obligatoria: {org_id}/{client_id}/{archivo}, sin ".." ni subcarpetas extra.
  if p_storage_path is null
     or left(p_storage_path, 74) <> p_org_id::text || '/' || p_client_id::text || '/'
     or substr(p_storage_path, 75) !~ '^[A-Za-z0-9._-]{1,120}$'
     or p_storage_path like '%..%' then
    perform lending.fail('LND006', 'La ruta del archivo no corresponde a este cliente.');
  end if;
  if (select count(*) from lending.client_documents d where d.client_id = p_client_id) >= 30 then
    perform lending.fail('LND006', 'Este cliente ya tiene el máximo de 30 documentos.');
  end if;
  -- El archivo debe existir de verdad en el bucket privado.
  if not exists (select 1 from storage.objects o where o.bucket_id = 'lending-kyc' and o.name = p_storage_path) then
    perform lending.fail('LND006', 'No se encontró el archivo subido. Súbelo de nuevo.');
  end if;
  if exists (select 1 from lending.client_documents d where d.org_id = p_org_id and d.storage_path = p_storage_path) then
    perform lending.fail('LND006', 'Ese archivo ya está registrado.');
  end if;

  insert into lending.client_documents (org_id, client_id, kind, storage_path, mime, size_bytes, created_by)
  values (p_org_id, p_client_id, p_kind, p_storage_path, p_mime, p_size_bytes, auth.uid())
  returning id into v_id;

  v_result := jsonb_build_object('document_id', v_id, 'replayed', false);
  perform lending.audit(p_org_id, 'register_client_document', 'client_documents', v_id, null,
    jsonb_build_object('client_id', p_client_id, 'kind', p_kind, 'mime', p_mime, 'size_bytes', p_size_bytes));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'register_client_document', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- search_clients (lectura): nombre, código o documento
-- ---------------------------------------------------------------------------
-- Cualquier miembro puede buscar. Nombre y código: coincidencia parcial. Por
-- documento: owner/admin/officer buscan parcialmente en el número; los demás
-- roles solo por coincidencia EXACTA del número completo (vía hash), y nunca
-- reciben el número en la respuesta.
create or replace function lending_api.search_clients(
  p_org_id   uuid,
  p_query    text default null,
  p_status   text default null,
  p_limit    int default 50
)
returns setof lending_api.v_clients
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_q text := nullif(btrim(coalesce(p_query, '')), '');
  v_norm text;
  v_priv boolean;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin', 'officer', 'cashier', 'auditor']);
  perform lending.assert_org_active(p_org_id);
  if p_status is not null and p_status not in ('active', 'blocked', 'archived') then
    perform lending.fail('LND006', 'Estado de cliente inválido.');
  end if;
  if v_q is not null and char_length(v_q) > 80 then
    perform lending.fail('LND006', 'La búsqueda admite hasta 80 caracteres.');
  end if;
  v_norm := lending.normalize_doc(v_q);
  v_priv := lending.has_role(p_org_id, array['owner', 'admin', 'officer']);

  return query
  select v.*
  from lending_api.v_clients v
  where v.org_id = p_org_id
    and (p_status is null or v.status = p_status)
    and (
      v_q is null
      or position(lower(v_q) in lower(v.full_name)) > 0
      or position(lower(v_q) in lower(v.code)) > 0
      or (char_length(v_norm) >= 4 and exists (
            select 1 from lending.client_identities i
             where i.client_id = v.id
               and (i.doc_number_hash = lending.doc_hash(v_norm)
                    or (v_priv and position(v_norm in lending.normalize_doc(i.doc_number)) > 0))
          ))
    )
  order by v.full_name, v.code
  limit greatest(1, least(coalesce(p_limit, 50), 200));
end;
$$;

-- ---------------------------------------------------------------------------
-- add_legal_rate_cap
-- ---------------------------------------------------------------------------
-- Carga un tramo de tope legal (TEA máxima, como fracción: 0.3475 = 34.75 %).
-- Sin traslapes: si el tramo nuevo empieza dentro de uno vigente, se CIERRA el
-- anterior un día antes (corrección) y se agrega el nuevo. No se puede
-- empezar en o antes del inicio de un tramo ya cargado ni dejar un hueco al
-- final de uno más largo.
create or replace function lending_api.add_legal_rate_cap(
  p_org_id                     uuid,
  p_idempotency_key            uuid,
  p_segment                    text,
  p_max_effective_annual_rate  numeric,
  p_valid_from                 date,
  p_valid_to                   date default null,
  p_source                     text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_source text := nullif(btrim(coalesce(p_source, '')), '');
  v_today date;
  r record;
  v_closed jsonb := '[]'::jsonb;
  v_id uuid;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'add_legal_rate_cap');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  v_today := lending.org_today(p_org_id);
  if p_segment is null or p_segment not in ('consumo', 'microcredito', 'empresa', 'vivienda', 'otro') then
    perform lending.fail('LND006', 'Segmento inválido.');
  end if;
  if p_max_effective_annual_rate is null or p_max_effective_annual_rate <= 0 or p_max_effective_annual_rate > 10
     or p_max_effective_annual_rate <> round(p_max_effective_annual_rate, 8) then
    perform lending.fail('LND006', 'La tasa máxima debe ser una fracción entre 0 y 10 (por ejemplo 0.3475 = 34.75 %), con hasta 8 decimales.');
  end if;
  if p_valid_from is null or p_valid_from < date '2000-01-01' or p_valid_from > v_today + 365 then
    perform lending.fail('LND006', 'La fecha de inicio de vigencia no es válida.');
  end if;
  if p_valid_to is not null and (p_valid_to < p_valid_from or p_valid_to > p_valid_from + 3660) then
    perform lending.fail('LND006', 'La fecha de fin debe ser igual o posterior al inicio (y dentro de 10 años).');
  end if;
  if v_source is null or char_length(v_source) < 3 or char_length(v_source) > 300 then
    perform lending.fail('LND006', 'Indica la fuente (por ejemplo, "BCR, tasas máximas vigentes, publicación del ...").');
  end if;

  perform pg_advisory_xact_lock(hashtextextended('lending.caps:' || p_org_id::text || ':' || p_segment, 0));

  for r in
    select c.id, c.valid_from, c.valid_to
    from lending.legal_rate_caps c
    where c.org_id = p_org_id and c.segment = p_segment
      and daterange(c.valid_from, c.valid_to, '[]') && daterange(p_valid_from, p_valid_to, '[]')
    order by c.valid_from
    for update
  loop
    if r.valid_from >= p_valid_from then
      perform lending.fail('LND006', format(
        'El nuevo tramo se traslapa con uno que empieza el %s. Para corregir, el nuevo tramo debe empezar después del inicio del tramo vigente.', r.valid_from));
    end if;
    if p_valid_to is not null and (r.valid_to is null or r.valid_to > p_valid_to) then
      perform lending.fail('LND006', 'El nuevo tramo terminaría en medio de un tramo vigente y dejaría un hueco: deja la fecha de fin vacía o hazla coincidir.');
    end if;
    update lending.legal_rate_caps set valid_to = p_valid_from - 1 where id = r.id;
    v_closed := v_closed || to_jsonb(r.id);
  end loop;

  insert into lending.legal_rate_caps (org_id, segment, max_effective_annual_rate, valid_from, valid_to, source, loaded_by)
  values (p_org_id, p_segment, p_max_effective_annual_rate, p_valid_from, p_valid_to, v_source, auth.uid())
  returning id into v_id;

  v_result := jsonb_build_object('cap_id', v_id, 'closed_cap_ids', v_closed, 'replayed', false);
  perform lending.audit(p_org_id, 'add_legal_rate_cap', 'legal_rate_caps', v_id, null,
    jsonb_build_object('segment', p_segment, 'max_effective_annual_rate', p_max_effective_annual_rate,
                       'valid_from', p_valid_from, 'valid_to', p_valid_to, 'source', v_source, 'closed_cap_ids', v_closed));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'add_legal_rate_cap', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- upsert_loan_plan
-- ---------------------------------------------------------------------------
-- p_plan: campos del plan (con "id" para editar; en edición solo cambian las
-- claves presentes, así "desactivar" es {"id": ..., "active": false}).
-- Tasas como fracción (0.36), comisión en porcentaje (2.5).
-- Valida contra el tope legal vigente del segmento (LND010) cuando el plan
-- queda activo y es nuevo, se reactiva o cambia sus términos financieros.
-- Un plan ya usado por préstamos no cambia sus términos financieros (se
-- desactiva y se crea otro); la guarda consulta lending.loans si existe (F3).
create or replace function lending_api.upsert_loan_plan(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_plan              jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_key text;
  v_id uuid;
  v_is_new boolean;
  v_old lending.loan_plans;
  v_new lending.loan_plans;
  v_val text;
  v_validation jsonb := null;
  v_financial_changed boolean := false;
  v_used boolean := false;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'upsert_loan_plan');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  if p_plan is null or jsonb_typeof(p_plan) <> 'object' then
    perform lending.fail('LND006', 'Faltan los datos del plan.');
  end if;
  for v_key in select jsonb_object_keys(p_plan) loop
    if v_key <> all (array['id', 'name', 'description', 'segment', 'method', 'frequency', 'annual_rate',
                           'min_amount', 'max_amount', 'min_term', 'max_term', 'origination_fee_pct',
                           'origination_fee_mode', 'late_interest_annual', 'grace_days', 'active']) then
      perform lending.fail('LND006', format('Campo desconocido en el plan: %s.', v_key));
    end if;
  end loop;

  if p_plan ? 'id' and jsonb_typeof(p_plan -> 'id') <> 'null' and nullif(p_plan ->> 'id', '') is not null then
    begin
      v_id := (p_plan ->> 'id')::uuid;
    exception when others then
      perform lending.fail('LND006', 'El identificador del plan no es válido.');
    end;
  end if;
  v_is_new := v_id is null;

  if v_is_new then
    v_new.org_id := p_org_id;
    v_new.active := true;
    v_new.origination_fee_pct := 0;
    v_new.origination_fee_mode := 'deducted';
    v_new.late_interest_annual := 0;
  else
    select * into v_old from lending.loan_plans p where p.id = v_id and p.org_id = p_org_id for update;
    if not found then
      perform lending.fail('LND006', 'El plan no existe en esta organización.');
    end if;
    v_new := v_old;
  end if;

  if p_plan ? 'name' then v_new.name := lending.json_text(p_plan, 'name', 'El nombre del plan', 2, 120, true); end if;
  if p_plan ? 'description' then v_new.description := lending.json_text(p_plan, 'description', 'La descripción', 1, 500); end if;
  if p_plan ? 'segment' then v_new.segment := lending.json_text(p_plan, 'segment', 'El segmento', 3, 20, true); end if;
  if p_plan ? 'method' then v_new.method := lending.json_text(p_plan, 'method', 'El método', 3, 10, true); end if;
  if p_plan ? 'frequency' then v_new.frequency := lending.json_text(p_plan, 'frequency', 'La frecuencia', 3, 12, true); end if;
  if p_plan ? 'annual_rate' then v_new.annual_rate := lending.json_num(p_plan, 'annual_rate', 'La tasa anual', 0, 10, 8); end if;
  if p_plan ? 'min_amount' then v_new.min_amount := lending.json_num(p_plan, 'min_amount', 'El monto mínimo', 0.01, 10000000, 2); end if;
  if p_plan ? 'max_amount' then v_new.max_amount := lending.json_num(p_plan, 'max_amount', 'El monto máximo', 0.01, 10000000, 2); end if;
  if p_plan ? 'min_term' then v_new.min_term := lending.json_num(p_plan, 'min_term', 'El plazo mínimo', 1, 520, 0)::int; end if;
  if p_plan ? 'max_term' then v_new.max_term := lending.json_num(p_plan, 'max_term', 'El plazo máximo', 1, 520, 0)::int; end if;
  if p_plan ? 'origination_fee_pct' then
    v_new.origination_fee_pct := coalesce(lending.json_num(p_plan, 'origination_fee_pct', 'La comisión', 0, 100, 4), 0);
  end if;
  if p_plan ? 'origination_fee_mode' then
    v_new.origination_fee_mode := lending.json_text(p_plan, 'origination_fee_mode', 'El modo de comisión', 6, 10, true);
  end if;
  if p_plan ? 'late_interest_annual' then
    v_new.late_interest_annual := coalesce(lending.json_num(p_plan, 'late_interest_annual', 'La sobretasa moratoria', 0, 10, 8), 0);
  end if;
  if p_plan ? 'grace_days' then
    v_new.grace_days := lending.json_num(p_plan, 'grace_days', 'Los días de gracia', 0, 30, 0)::int;
  end if;
  if p_plan ? 'active' then
    if jsonb_typeof(p_plan -> 'active') <> 'boolean' then
      perform lending.fail('LND006', '"active" debe ser verdadero o falso.');
    end if;
    v_new.active := (p_plan ->> 'active')::boolean;
  end if;

  -- Campos obligatorios y coherencia
  if v_new.name is null or v_new.segment is null or v_new.method is null or v_new.frequency is null
     or v_new.annual_rate is null or v_new.min_amount is null or v_new.max_amount is null
     or v_new.min_term is null or v_new.max_term is null then
    perform lending.fail('LND006', 'Faltan datos del plan (nombre, segmento, método, frecuencia, tasa, montos y plazos).');
  end if;
  if v_new.segment not in ('consumo', 'microcredito', 'empresa', 'vivienda', 'otro') then
    perform lending.fail('LND006', 'Segmento inválido.');
  end if;
  if v_new.method not in ('french', 'german', 'flat') then
    perform lending.fail('LND006', 'Método inválido: usa french, german o flat.');
  end if;
  if v_new.frequency not in ('weekly', 'biweekly', 'semimonthly', 'monthly') then
    perform lending.fail('LND006', 'Frecuencia inválida: usa weekly, biweekly, semimonthly o monthly.');
  end if;
  if v_new.origination_fee_mode not in ('deducted', 'financed', 'upfront') then
    perform lending.fail('LND006', 'Modo de comisión inválido: usa deducted, financed o upfront.');
  end if;
  if v_new.max_amount < v_new.min_amount then
    perform lending.fail('LND006', 'El monto máximo no puede ser menor que el mínimo.');
  end if;
  if v_new.max_term < v_new.min_term then
    perform lending.fail('LND006', 'El plazo máximo no puede ser menor que el mínimo.');
  end if;

  if not v_is_new then
    v_financial_changed :=
      (v_new.segment, v_new.method, v_new.frequency, v_new.annual_rate, v_new.min_amount, v_new.max_amount,
       v_new.min_term, v_new.max_term, v_new.origination_fee_pct, v_new.origination_fee_mode,
       v_new.late_interest_annual, v_new.grace_days)
      is distinct from
      (v_old.segment, v_old.method, v_old.frequency, v_old.annual_rate, v_old.min_amount, v_old.max_amount,
       v_old.min_term, v_old.max_term, v_old.origination_fee_pct, v_old.origination_fee_mode,
       v_old.late_interest_annual, v_old.grace_days);

    -- Guarda F3: un plan con préstamos no cambia sus términos financieros.
    if v_financial_changed and to_regclass('lending.loans') is not null then
      execute 'select exists (select 1 from lending.loans l where l.plan_id = $1)' into v_used using v_id;
      if v_used then
        perform lending.fail('LND006', 'Este plan ya tiene préstamos: no se editan sus términos financieros. Desactívalo y crea uno nuevo.');
      end if;
    end if;
  end if;

  if exists (
    select 1 from lending.loan_plans p
    where p.org_id = p_org_id and lower(btrim(p.name)) = lower(btrim(v_new.name))
      and (v_id is null or p.id <> v_id)
  ) then
    perform lending.fail('LND006', 'Ya existe un plan con ese nombre.');
  end if;

  -- Tope legal (LND010)
  if v_new.active and (v_is_new or v_financial_changed or not v_old.active) then
    v_validation := lending.validate_plan_cap(
      p_org_id, v_new.segment, v_new.method, v_new.frequency, v_new.annual_rate,
      v_new.min_amount, v_new.max_amount, v_new.min_term, v_new.max_term,
      v_new.origination_fee_pct, v_new.origination_fee_mode, v_new.late_interest_annual);
  end if;

  if v_is_new then
    insert into lending.loan_plans (
      org_id, name, description, segment, method, frequency, annual_rate, min_amount, max_amount,
      min_term, max_term, origination_fee_pct, origination_fee_mode, late_interest_annual,
      grace_days, active, created_by, updated_by
    ) values (
      p_org_id, v_new.name, v_new.description, v_new.segment, v_new.method, v_new.frequency, v_new.annual_rate,
      v_new.min_amount, v_new.max_amount, v_new.min_term, v_new.max_term, v_new.origination_fee_pct,
      v_new.origination_fee_mode, v_new.late_interest_annual, v_new.grace_days, v_new.active, auth.uid(), auth.uid()
    ) returning * into v_new;
    v_id := v_new.id;
  else
    update lending.loan_plans set
      name = v_new.name, description = v_new.description, segment = v_new.segment, method = v_new.method,
      frequency = v_new.frequency, annual_rate = v_new.annual_rate, min_amount = v_new.min_amount,
      max_amount = v_new.max_amount, min_term = v_new.min_term, max_term = v_new.max_term,
      origination_fee_pct = v_new.origination_fee_pct, origination_fee_mode = v_new.origination_fee_mode,
      late_interest_annual = v_new.late_interest_annual, grace_days = v_new.grace_days,
      active = v_new.active, updated_at = now(), updated_by = auth.uid()
    where id = v_id
    returning * into v_new;
  end if;

  v_result := jsonb_build_object('plan_id', v_id, 'created', v_is_new, 'validation', v_validation, 'replayed', false);
  perform lending.audit(
    p_org_id,
    case
      when v_is_new then 'create_loan_plan'
      when v_old.active and not v_new.active then 'deactivate_loan_plan'
      else 'update_loan_plan'
    end,
    'loan_plans', v_id,
    case when v_is_new then null else to_jsonb(v_old) end,
    to_jsonb(v_new));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'upsert_loan_plan', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- preview_schedule (lectura, sin efectos)
-- ---------------------------------------------------------------------------
-- Calendario, totales y TEA para unas condiciones. Con p_segment devuelve
-- también el tope legal vigente y si la TEA (y TEA + sobretasa moratoria)
-- cumple; con p_late_interest_annual > 0 informa la TEA + mora.
create or replace function lending_api.preview_schedule(
  p_org_id                uuid,
  p_method                text,
  p_frequency             text,
  p_principal             numeric,
  p_annual_rate           numeric,
  p_term_count            int,
  p_first_due_date        date,
  p_origination_fee_pct   numeric default 0,
  p_fee_mode              text default 'deducted',
  p_segment               text default null,
  p_late_interest_annual  numeric default 0
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_today date;
  v_calc jsonb;
  v_cap lending.legal_rate_caps;
  v_tea numeric;
  v_cap_json jsonb := null;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin', 'officer']);
  perform lending.assert_org_active(p_org_id);
  v_today := lending.org_today(p_org_id);

  if p_method is null or p_method not in ('french', 'german', 'flat') then
    perform lending.fail('LND006', 'Método inválido.');
  end if;
  if p_frequency is null or lending.periods_per_year(p_frequency) is null then
    perform lending.fail('LND006', 'Frecuencia inválida.');
  end if;
  if p_principal is null or p_principal <= 0 or p_principal > 10000000 or p_principal <> round(p_principal, 2) then
    perform lending.fail('LND006', 'El monto debe ser mayor que 0, con hasta 2 decimales y hasta $10,000,000.');
  end if;
  if p_annual_rate is null or p_annual_rate < 0 or p_annual_rate > 10 or p_annual_rate <> round(p_annual_rate, 8) then
    perform lending.fail('LND006', 'La tasa anual debe ser una fracción entre 0 y 10 (por ejemplo 0.36 = 36 %).');
  end if;
  if p_term_count is null or p_term_count < 1 or p_term_count > 520 then
    perform lending.fail('LND006', 'El plazo debe estar entre 1 y 520 cuotas.');
  end if;
  if p_first_due_date is null or p_first_due_date < v_today - 366 or p_first_due_date > v_today + 366 then
    perform lending.fail('LND006', 'La fecha de la primera cuota debe estar dentro de un año de hoy.');
  end if;
  if p_origination_fee_pct is null or p_origination_fee_pct < 0 or p_origination_fee_pct > 100 then
    perform lending.fail('LND006', 'La comisión debe estar entre 0 y 100 %.');
  end if;
  if p_late_interest_annual is null or p_late_interest_annual < 0 or p_late_interest_annual > 10 then
    perform lending.fail('LND006', 'La sobretasa moratoria debe estar entre 0 y 10 (fracción).');
  end if;
  if p_segment is not null and p_segment not in ('consumo', 'microcredito', 'empresa', 'vivienda', 'otro') then
    perform lending.fail('LND006', 'Segmento inválido.');
  end if;

  v_calc := lending.loan_terms_calc(p_method, p_frequency, p_principal, p_annual_rate, p_term_count,
                                    p_first_due_date, p_origination_fee_pct, p_fee_mode);
  v_tea := (v_calc ->> 'effective_annual_rate')::numeric;

  if p_segment is not null then
    v_cap := lending.current_cap(p_org_id, p_segment);
    if v_cap.id is null then
      v_cap_json := jsonb_build_object('segment', p_segment, 'available', false);
    else
      v_cap_json := jsonb_build_object(
        'segment', p_segment,
        'available', true,
        'max_effective_annual_rate', v_cap.max_effective_annual_rate::text,
        'valid_from', v_cap.valid_from,
        'valid_to', v_cap.valid_to,
        'within_cap', v_tea <= v_cap.max_effective_annual_rate,
        'tea_plus_late', (v_tea + p_late_interest_annual)::text,
        'within_cap_with_late', (v_tea + p_late_interest_annual) <= v_cap.max_effective_annual_rate
      );
    end if;
  end if;

  return v_calc || jsonb_build_object(
    'first_due_date', p_first_due_date,
    'late_interest_annual', p_late_interest_annual::text,
    'legal_cap', v_cap_json
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- Permisos
-- ---------------------------------------------------------------------------
revoke all on function
  lending.json_text(jsonb, text, text, int, int, boolean),
  lending.json_num(jsonb, text, text, numeric, numeric, int),
  lending.json_date(jsonb, text, text)
  from public, anon, authenticated;

revoke all on function lending_api.upsert_client(uuid, uuid, jsonb, jsonb, jsonb) from public, anon, authenticated;
revoke all on function lending_api.set_client_status(uuid, uuid, uuid, text, text) from public, anon, authenticated;
revoke all on function lending_api.register_client_document(uuid, uuid, uuid, text, text, text, bigint) from public, anon, authenticated;
revoke all on function lending_api.search_clients(uuid, text, text, int) from public, anon, authenticated;
revoke all on function lending_api.add_legal_rate_cap(uuid, uuid, text, numeric, date, date, text) from public, anon, authenticated;
revoke all on function lending_api.upsert_loan_plan(uuid, uuid, jsonb) from public, anon, authenticated;
revoke all on function lending_api.preview_schedule(uuid, text, text, numeric, numeric, int, date, numeric, text, text, numeric) from public, anon, authenticated;

grant execute on function lending_api.upsert_client(uuid, uuid, jsonb, jsonb, jsonb) to authenticated;
grant execute on function lending_api.set_client_status(uuid, uuid, uuid, text, text) to authenticated;
grant execute on function lending_api.register_client_document(uuid, uuid, uuid, text, text, text, bigint) to authenticated;
grant execute on function lending_api.search_clients(uuid, text, text, int) to authenticated;
grant execute on function lending_api.add_legal_rate_cap(uuid, uuid, text, numeric, date, date, text) to authenticated;
grant execute on function lending_api.upsert_loan_plan(uuid, uuid, jsonb) to authenticated;
grant execute on function lending_api.preview_schedule(uuid, text, text, numeric, numeric, int, date, numeric, text, text, numeric) to authenticated;


-- =============================================================================
-- 0035_lending_kyc_storage.sql
-- =============================================================================
-- Kipo Créditos — F1: bucket privado `lending-kyc` para los documentos de
-- identidad de los clientes (docs/creditos/PLAN.md, secciones 4.2 y 7.2 #10).
--
--   * Bucket PRIVADO (public = false): nada se sirve por URL pública; la app
--     lee con URLs firmadas de corta vida (createSignedUrl) y sube con URLs
--     firmadas de subida (createSignedUploadUrl).
--   * Límite de 10 MB por archivo y solo JPG / PNG / WEBP / PDF.
--   * Ruta obligatoria: {org_id}/{client_id}/{archivo}. Las políticas de
--     storage.objects miran el PRIMER segmento (org_id) y el rol del miembro:
--       - leer (y por tanto firmar URLs de lectura): owner/admin/officer de
--         esa organización (cajero y auditor no ven los documentos de identidad).
--       - subir: owner/admin/officer de esa organización, con sesión aal2 si la
--         organización exige MFA, y solo bajo un cliente que exista en ella.
--       - sin UPDATE ni DELETE para nadie desde la API (los archivos no se
--         sobrescriben ni se borran desde la app).
--   * Las políticas consultan lending.members / lending.organizations /
--     lending.clients directamente (authenticated ya tiene SELECT filtrado por
--     RLS) para no abrir funciones de `lending` a la API.
--
-- Se aplica a mano en el SQL Editor de Supabase. Idempotente.

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'lending-kyc', 'lending-kyc', false, 10485760,
  array['image/jpeg', 'image/png', 'image/webp', 'application/pdf']
)
on conflict (id) do update
  set public = false,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists lending_kyc_select on storage.objects;
create policy lending_kyc_select on storage.objects
  for select to authenticated
  using (
    bucket_id = 'lending-kyc'
    and exists (
      select 1 from lending.members m
      where m.org_id::text = (storage.foldername(name))[1]
        and m.auth_user_id = auth.uid()
        and m.status = 'active'
        and m.role in ('owner', 'admin', 'officer')
    )
  );

drop policy if exists lending_kyc_insert on storage.objects;
create policy lending_kyc_insert on storage.objects
  for insert to authenticated
  with check (
    bucket_id = 'lending-kyc'
    and array_length(storage.foldername(name), 1) = 2
    and exists (
      select 1 from lending.members m
      where m.org_id::text = (storage.foldername(name))[1]
        and m.auth_user_id = auth.uid()
        and m.status = 'active'
        and m.role in ('owner', 'admin', 'officer')
    )
    and exists (
      select 1 from lending.clients c
      where c.org_id::text = (storage.foldername(name))[1]
        and c.id::text = (storage.foldername(name))[2]
    )
    and (
      coalesce((
        select (o.settings ->> 'require_mfa')::boolean
        from lending.organizations o
        where o.id::text = (storage.foldername(name))[1]
      ), true) = false
      or coalesce(auth.jwt() ->> 'aal', '') = 'aal2'
    )
  );


-- =============================================================================
-- 0036_lending_ledger.sql
-- =============================================================================
-- Kipo Créditos — F2: libro contable, socios, capital y gastos
-- (docs/creditos/PLAN.md, secciones 4.5, 4.6, 5 y 7).
--
-- Tablas de `lending`:
--   accounts          plan de cuentas por organización (5.1). Las 12 cuentas del
--                     plan son `system = true`; se pueden agregar subcuentas de
--                     gasto (51xx) con `system = false`.
--   journal_entries   asientos (numerados con lending.counters, kind 'entry').
--   journal_lines     líneas de cada asiento; etiquetables por socio / préstamo /
--                     cliente (auxiliares).
--   shareholders      socios.
--   capital_movements aportes y retiros de capital, cada uno con su asiento.
--   expenses          gastos operativos, cada uno con su asiento.
--
-- Reglas que se hacen cumplir aquí (no en la app):
--   * journal_entries, journal_lines, capital_movements y expenses son de SOLO
--     ANEXADO: el trigger genérico lending.forbid_mutation rechaza UPDATE,
--     DELETE y TRUNCATE (LND012). Corregir = asiento de reversa (espejo exacto,
--     referenciando al original).
--   * Un trigger de restricción DIFERIDO (al COMMIT) exige que cada asiento
--     tenga al menos dos líneas y debe = haber (LND015).
--   * lending.post_entry es la ÚNICA vía para escribir asientos; nadie la
--     ejecuta desde la API. Verifica cuentas, balance, período cerrado (LND011)
--     y que la caja y el capital de cada socio nunca queden en negativo en
--     ninguna fecha desde la del asiento en adelante (LND001).
--   * Toda escritura que toca caja toma un advisory lock por organización
--     (lending.lock_cash) para que dos operaciones simultáneas no sobregiren.
--
-- Además: siembra el plan de cuentas en create_organization (reemplaza el
-- `TODO F2` de 0030, conservando la verificación de org_creators) y lo
-- RESIEMBRA para las organizaciones que ya existen (backfill, al final).
--
-- Códigos de error: LND001 saldo insuficiente (caja o capital del socio),
-- LND011 período cerrado, LND012 solo anexado, LND015 asiento descuadrado.
--
-- Requiere 0028–0035. Se aplica a mano en el SQL Editor. Idempotente.

-- ---------------------------------------------------------------------------
-- Contadores: se agrega el correlativo de socios (SO-000001). El contador se
-- crea con la primera alta de socio (los 4 contadores de F0 no cambian).
-- ---------------------------------------------------------------------------
alter table lending.counters drop constraint if exists counters_kind_check;
alter table lending.counters
  add constraint counters_kind_check check (kind in ('client', 'loan', 'receipt', 'entry', 'shareholder'));

-- ---------------------------------------------------------------------------
-- Tablas
-- ---------------------------------------------------------------------------

create table if not exists lending.accounts (
  id          uuid primary key default gen_random_uuid(),
  org_id      uuid not null references lending.organizations(id) on delete restrict,
  code        text not null check (code ~ '^[0-9]{4}$'),
  name        text not null check (char_length(btrim(name)) between 2 and 80),
  type        text not null check (type in ('asset', 'liability', 'equity', 'income', 'expense')),
  system      boolean not null default false,
  active      boolean not null default true,
  created_at  timestamptz not null default now(),
  created_by  uuid,
  unique (org_id, code),
  unique (org_id, id)
);
create unique index if not exists uq_lending_accounts_org_name on lending.accounts (org_id, lower(btrim(name)));

create table if not exists lending.shareholders (
  id              uuid primary key default gen_random_uuid(),
  org_id          uuid not null references lending.organizations(id) on delete restrict,
  code            text not null,
  full_name       text not null check (char_length(btrim(full_name)) between 2 and 160),
  doc_type        text check (doc_type is null or doc_type in ('DUI', 'NIT', 'PASAPORTE', 'OTRO')),
  doc_masked      text,
  doc_number_hash text check (doc_number_hash is null or doc_number_hash ~ '^[0-9a-f]{64}$'),
  phone           text check (phone is null or char_length(phone) <= 30),
  email           text check (email is null or char_length(email) <= 160),
  joined_on       date not null,
  status          text not null default 'active' check (status in ('active', 'inactive')),
  notes           text check (notes is null or char_length(notes) <= 500),
  auth_user_id    uuid references auth.users(id) on delete set null,   -- portal del socio (F6)
  created_at      timestamptz not null default now(),
  created_by      uuid,
  updated_at      timestamptz not null default now(),
  updated_by      uuid,
  unique (org_id, code),
  unique (org_id, id)
);
create unique index if not exists uq_lending_shareholders_doc
  on lending.shareholders (org_id, doc_type, doc_number_hash) where doc_number_hash is not null;
create index if not exists idx_lending_shareholders_org on lending.shareholders (org_id, status);

create table if not exists lending.journal_entries (
  id                uuid primary key default gen_random_uuid(),
  org_id            uuid not null references lending.organizations(id) on delete restrict,
  number            bigint not null check (number >= 1),
  entry_date        date not null,
  description       text not null check (char_length(btrim(description)) between 1 and 300),
  source_type       text not null check (source_type in (
                      'disbursement', 'payment', 'payment_reversal', 'capital', 'expense',
                      'distribution', 'write_off', 'year_close', 'adjustment')),
  source_id         uuid,
  reverses_entry_id uuid references lending.journal_entries(id) on delete restrict,
  created_at        timestamptz not null default now(),
  created_by        uuid,
  unique (org_id, number),
  unique (org_id, id)
);
create index if not exists idx_lending_entries_org_date on lending.journal_entries (org_id, entry_date, number);
create index if not exists idx_lending_entries_source on lending.journal_entries (org_id, source_type, source_id);
-- Un asiento solo se revierte una vez.
create unique index if not exists uq_lending_entries_reverses on lending.journal_entries (reverses_entry_id)
  where reverses_entry_id is not null;

create table if not exists lending.journal_lines (
  id             uuid primary key default gen_random_uuid(),
  org_id         uuid not null,
  entry_id       uuid not null,
  line_no        int not null check (line_no >= 1),
  account_id     uuid not null,
  debit          numeric(14,2) not null default 0,
  credit         numeric(14,2) not null default 0,
  -- Auxiliares (subledgers). loan_id aún no tiene llave foránea: la tabla de
  -- préstamos llega en F3, que la agrega.
  loan_id        uuid,
  shareholder_id uuid,
  client_id      uuid references lending.clients(id) on delete restrict,
  created_at     timestamptz not null default now(),
  check (debit >= 0 and credit >= 0 and ((debit = 0) <> (credit = 0))),
  unique (entry_id, line_no),
  foreign key (org_id, entry_id) references lending.journal_entries (org_id, id) on delete restrict,
  foreign key (org_id, account_id) references lending.accounts (org_id, id) on delete restrict,
  foreign key (org_id, shareholder_id) references lending.shareholders (org_id, id) on delete restrict
);
create index if not exists idx_lending_lines_entry on lending.journal_lines (entry_id);
create index if not exists idx_lending_lines_account on lending.journal_lines (org_id, account_id);
create index if not exists idx_lending_lines_shareholder on lending.journal_lines (org_id, shareholder_id)
  where shareholder_id is not null;
create index if not exists idx_lending_lines_loan on lending.journal_lines (org_id, loan_id) where loan_id is not null;

create table if not exists lending.capital_movements (
  id               uuid primary key default gen_random_uuid(),
  org_id           uuid not null,
  shareholder_id   uuid not null,
  kind             text not null check (kind in ('contribution', 'withdrawal', 'dividend_reinvested')),
  amount           numeric(14,2) not null check (amount > 0),
  value_date       date not null,
  method           text not null default 'cash' check (method in ('cash', 'transfer', 'deposit', 'other')),
  reference        text check (reference is null or char_length(reference) <= 120),
  reason           text check (reason is null or char_length(reason) <= 500),
  journal_entry_id uuid not null,
  reverses_id      uuid references lending.capital_movements(id) on delete restrict,
  created_at       timestamptz not null default now(),
  created_by       uuid,
  unique (org_id, id),
  foreign key (org_id, shareholder_id) references lending.shareholders (org_id, id) on delete restrict,
  foreign key (org_id, journal_entry_id) references lending.journal_entries (org_id, id) on delete restrict
);
create index if not exists idx_lending_capital_sh on lending.capital_movements (org_id, shareholder_id, value_date);
create unique index if not exists uq_lending_capital_reverses on lending.capital_movements (reverses_id)
  where reverses_id is not null;

create table if not exists lending.expenses (
  id               uuid primary key default gen_random_uuid(),
  org_id           uuid not null,
  account_id       uuid not null,
  amount           numeric(14,2) not null check (amount > 0),
  value_date       date not null,
  description      text not null check (char_length(btrim(description)) between 2 and 300),
  supplier         text check (supplier is null or char_length(supplier) <= 120),
  reason           text check (reason is null or char_length(reason) <= 500),
  journal_entry_id uuid not null,
  reverses_id      uuid references lending.expenses(id) on delete restrict,
  created_at       timestamptz not null default now(),
  created_by       uuid,
  unique (org_id, id),
  foreign key (org_id, account_id) references lending.accounts (org_id, id) on delete restrict,
  foreign key (org_id, journal_entry_id) references lending.journal_entries (org_id, id) on delete restrict
);
create index if not exists idx_lending_expenses_org_date on lending.expenses (org_id, value_date);
create unique index if not exists uq_lending_expenses_reverses on lending.expenses (reverses_id)
  where reverses_id is not null;

-- ---------------------------------------------------------------------------
-- Triggers: bitácora, solo anexado, balance diferido, guarda de cuentas
-- ---------------------------------------------------------------------------

do $$
declare
  t text;
begin
  foreach t in array array['accounts', 'shareholders', 'journal_entries', 'journal_lines', 'capital_movements', 'expenses']
  loop
    execute format('drop trigger if exists trg_audit on lending.%I', t);
    execute format(
      'create trigger trg_audit after insert or update or delete on lending.%I for each row execute function lending.audit_trigger()',
      t
    );
  end loop;

  -- Solo anexado: UPDATE, DELETE y TRUNCATE rechazados (LND012).
  foreach t in array array['journal_entries', 'journal_lines', 'capital_movements', 'expenses']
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

-- Cada asiento: al menos dos líneas y debe = haber. Se evalúa al final de la
-- transacción (constraint trigger diferido), así se pueden insertar el asiento
-- y sus líneas en cualquier orden dentro de la misma transacción.
create or replace function lending.check_entry_balance()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_entry uuid;
  v_debit numeric;
  v_credit numeric;
  v_lines int;
begin
  if tg_table_name = 'journal_entries' then
    v_entry := new.id;
  else
    v_entry := new.entry_id;
  end if;
  select coalesce(sum(l.debit), 0), coalesce(sum(l.credit), 0), count(*)::int
    into v_debit, v_credit, v_lines
  from lending.journal_lines l
  where l.entry_id = v_entry;
  if v_lines < 2 then
    perform lending.fail('LND015', 'Un asiento contable necesita al menos dos líneas.');
  end if;
  if v_debit <> v_credit then
    perform lending.fail('LND015', format('El asiento no balancea: debe %s y haber %s.', v_debit, v_credit));
  end if;
  return null;
end;
$$;

drop trigger if exists trg_entry_balance_lines on lending.journal_lines;
create constraint trigger trg_entry_balance_lines
  after insert on lending.journal_lines
  deferrable initially deferred
  for each row execute function lending.check_entry_balance();

drop trigger if exists trg_entry_balance_entries on lending.journal_entries;
create constraint trigger trg_entry_balance_entries
  after insert on lending.journal_entries
  deferrable initially deferred
  for each row execute function lending.check_entry_balance();

-- Una cuenta no cambia de código, tipo ni organización; las cuentas del
-- sistema no se renombran ni se desactivan.
create or replace function lending.guard_account()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'DELETE' then
    perform lending.fail('LND012', 'Las cuentas contables no se borran.');
  end if;
  if new.org_id <> old.org_id or new.code <> old.code or new.type <> old.type or new.system <> old.system then
    perform lending.fail('LND012', 'El código, el tipo y la organización de una cuenta no se pueden cambiar.');
  end if;
  if old.system and (new.name <> old.name or new.active <> old.active) then
    perform lending.fail('LND012', 'Las cuentas del plan base no se renombran ni se desactivan.');
  end if;
  return new;
end;
$$;

drop trigger if exists trg_guard_account on lending.accounts;
create trigger trg_guard_account
  before update or delete on lending.accounts
  for each row execute function lending.guard_account();

-- ---------------------------------------------------------------------------
-- RLS: lectura solo para owner, admin y auditor (el capital de los socios y el
-- libro no son para asesores ni cajeros; ver registro de discrepancias).
-- ---------------------------------------------------------------------------
alter table lending.accounts          enable row level security;
alter table lending.shareholders      enable row level security;
alter table lending.journal_entries   enable row level security;
alter table lending.journal_lines     enable row level security;
alter table lending.capital_movements enable row level security;
alter table lending.expenses          enable row level security;

do $$
declare
  t text;
begin
  foreach t in array array['accounts', 'shareholders', 'journal_entries', 'journal_lines', 'capital_movements', 'expenses']
  loop
    execute format('drop policy if exists %I on lending.%I', t || '_select', t);
    execute format(
      'create policy %I on lending.%I for select to authenticated using (lending.has_role(org_id, array[''owner'', ''admin'', ''auditor'']))',
      t || '_select', t
    );
  end loop;
end;
$$;

revoke all on lending.accounts, lending.shareholders, lending.journal_entries, lending.journal_lines,
              lending.capital_movements, lending.expenses
  from public, anon, authenticated;
grant select on lending.accounts, lending.shareholders, lending.journal_entries, lending.journal_lines,
                lending.capital_movements, lending.expenses
  to authenticated;

-- ---------------------------------------------------------------------------
-- Plan de cuentas (5.1)
-- ---------------------------------------------------------------------------
create or replace function lending.seed_chart_of_accounts(p_org uuid)
returns void
language sql
security definer
set search_path = ''
as $$
  insert into lending.accounts (org_id, code, name, type, system)
  select p_org, v.code, v.name, v.type, true
  from (values
    ('1100', 'Caja y bancos', 'asset'),
    ('1200', 'Cartera de préstamos (capital)', 'asset'),
    ('1290', 'Estimación para incobrables', 'asset'),
    ('2100', 'Utilidades por pagar a socios', 'liability'),
    ('3100', 'Capital social (aportes de socios)', 'equity'),
    ('3200', 'Reserva legal', 'equity'),
    ('3300', 'Utilidades acumuladas', 'equity'),
    ('4100', 'Ingreso por intereses', 'income'),
    ('4200', 'Ingreso por comisiones', 'income'),
    ('4300', 'Ingreso por mora', 'income'),
    ('5100', 'Gastos operativos', 'expense'),
    ('5200', 'Gasto por incobrables', 'expense')
  ) as v(code, name, type)
  on conflict (org_id, code) do nothing;
$$;

-- ---------------------------------------------------------------------------
-- Auxiliares de fechas, caja y saldos (internos)
-- ---------------------------------------------------------------------------

-- Fecha valor: dentro de ±1 año de hoy (hora de la organización) y posterior
-- al último día cerrado. La interfaz para cerrar períodos llega en F5, pero el
-- servidor ya lo exige.
create or replace function lending.assert_value_date(p_org uuid, p_date date)
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_today date := lending.org_today(p_org);
  v_closed date;
begin
  if p_date is null then
    perform lending.fail('LND006', 'La fecha valor es obligatoria.');
  end if;
  select o.closed_through into v_closed from lending.organizations o where o.id = p_org;
  if v_closed is not null and p_date <= v_closed then
    perform lending.fail('LND011', format('La fecha %s cae en un período cerrado (hasta el %s).', p_date, v_closed));
  end if;
  if p_date < (v_today - interval '1 year')::date or p_date > (v_today + interval '1 year')::date then
    perform lending.fail('LND006', 'La fecha valor debe estar dentro de un año a partir de hoy.');
  end if;
end;
$$;

-- Monto positivo, con 2 decimales como máximo y que quepa en numeric(14,2).
create or replace function lending.assert_amount(p_amount numeric, p_label text default 'El monto')
returns void
language plpgsql
immutable
security definer
set search_path = ''
as $$
begin
  if p_amount is null or p_amount <= 0 then
    perform lending.fail('LND006', format('%s debe ser mayor que cero.', p_label));
  end if;
  if p_amount <> round(p_amount, 2) then
    perform lending.fail('LND006', format('%s admite hasta 2 decimales.', p_label));
  end if;
  if p_amount > 999999999999.99 then
    perform lending.fail('LND006', format('%s es demasiado grande.', p_label));
  end if;
end;
$$;

-- Serializa toda escritura que toque la caja de la organización: dos retiros o
-- gastos simultáneos hacen cola y el segundo ve el saldo ya descontado.
create or replace function lending.lock_cash(p_org uuid)
returns void
language sql
security definer
set search_path = ''
as $$
  select pg_advisory_xact_lock(hashtextextended('lending.cash:' || p_org::text, 0));
$$;

-- Saldo de una cuenta (por código) a una fecha, opcionalmente de un socio.
-- p_sign = +1 para saldo deudor (debe - haber), -1 para acreedor (haber - debe).
-- p_as_of null = sin límite de fecha.
create or replace function lending.balance_as_of(
  p_org uuid, p_code text, p_shareholder uuid, p_as_of date, p_sign int
)
returns numeric
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(sum((l.debit - l.credit) * p_sign), 0)::numeric(14,2)
  from lending.journal_lines l
  join lending.journal_entries e on e.id = l.entry_id
  join lending.accounts a on a.id = l.account_id
  where l.org_id = p_org
    and a.code = p_code
    and (p_shareholder is null or l.shareholder_id = p_shareholder)
    and (p_as_of is null or e.entry_date <= p_as_of);
$$;

-- Saldo mínimo que alcanza la cuenta desde `p_from` en adelante (el saldo a
-- esa fecha y el de cada fecha posterior con movimientos), sumando un
-- movimiento hipotético opcional (p_extra en p_extra_date). Sirve para la
-- guarda de caja/capital (con p_extra = 0 sobre el libro ya escrito) y para las
-- vistas previas (con el movimiento hipotético): la misma lógica en ambos.
create or replace function lending.min_balance(
  p_org uuid, p_code text, p_shareholder uuid, p_from date, p_sign int,
  p_extra_date date default null, p_extra numeric default 0
)
returns numeric
language sql
stable
security definer
set search_path = ''
as $$
  with ev as (
    select e.entry_date as d, sum((l.debit - l.credit) * p_sign) as delta
    from lending.journal_lines l
    join lending.journal_entries e on e.id = l.entry_id
    join lending.accounts a on a.id = l.account_id
    where l.org_id = p_org
      and a.code = p_code
      and (p_shareholder is null or l.shareholder_id = p_shareholder)
    group by e.entry_date
    union all
    select p_extra_date, p_extra where p_extra_date is not null and p_extra <> 0
  ),
  g as (select d, sum(delta) as delta from ev group by d),
  run as (select d, sum(delta) over (order by d) as bal from g)
  select coalesce(min(bal), 0)::numeric(14,2)
  from run
  where d >= coalesce((select max(r.d) from run r where r.d <= p_from), '-infinity'::date);
$$;

-- ---------------------------------------------------------------------------
-- Publicación de asientos (única vía de escritura del libro)
-- ---------------------------------------------------------------------------
-- p_lines: arreglo JSON [{account:'1100', debit:10.00, credit:null,
-- shareholder_id, loan_id, client_id}, ...]. Devuelve {id, number}.
create or replace function lending.post_entry(
  p_org          uuid,
  p_date         date,
  p_description  text,
  p_source_type  text,
  p_source_id    uuid,
  p_lines        jsonb,
  p_reverses     uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_closed date;
  v_num bigint;
  v_id uuid;
  v_ln jsonb;
  v_i int := 0;
  v_debit numeric := 0;
  v_credit numeric := 0;
  v_account uuid;
  v_d numeric;
  v_c numeric;
  v_sh uuid;
  v_min numeric;
  v_name text;
begin
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) < 2 then
    perform lending.fail('LND015', 'Un asiento contable necesita al menos dos líneas.');
  end if;
  if p_date is null then
    perform lending.fail('LND006', 'La fecha del asiento es obligatoria.');
  end if;

  -- Toda escritura de libro serializa por organización (caja y capital).
  perform lending.lock_cash(p_org);

  select o.closed_through into v_closed from lending.organizations o where o.id = p_org;
  if v_closed is not null and p_date <= v_closed then
    perform lending.fail('LND011', format('La fecha %s cae en un período cerrado (hasta el %s).', p_date, v_closed));
  end if;

  -- Balance inmediato (el trigger diferido lo vuelve a verificar al COMMIT).
  for v_ln in select * from jsonb_array_elements(p_lines) loop
    v_debit := v_debit + coalesce((v_ln ->> 'debit')::numeric, 0);
    v_credit := v_credit + coalesce((v_ln ->> 'credit')::numeric, 0);
  end loop;
  if v_debit <> v_credit then
    perform lending.fail('LND015', format('El asiento no balancea: debe %s y haber %s.', v_debit, v_credit));
  end if;

  update lending.counters set next = next + 1
   where org_id = p_org and kind = 'entry'
  returning next - 1 into v_num;
  if v_num is null then
    perform lending.fail('LND007', 'La organización no tiene contador de asientos.');
  end if;

  insert into lending.journal_entries (org_id, number, entry_date, description, source_type, source_id, reverses_entry_id, created_by)
  values (p_org, v_num, p_date, left(p_description, 300), p_source_type, p_source_id, p_reverses, auth.uid())
  returning id into v_id;

  for v_ln in select * from jsonb_array_elements(p_lines) loop
    v_i := v_i + 1;
    select a.id into v_account
    from lending.accounts a
    where a.org_id = p_org and a.code = (v_ln ->> 'account') and a.active;
    if v_account is null then
      perform lending.fail('LND006', format('La cuenta contable %s no existe o está inactiva.', coalesce(v_ln ->> 'account', '?')));
    end if;
    v_d := coalesce((v_ln ->> 'debit')::numeric, 0);
    v_c := coalesce((v_ln ->> 'credit')::numeric, 0);
    insert into lending.journal_lines (org_id, entry_id, line_no, account_id, debit, credit, loan_id, shareholder_id, client_id)
    values (
      p_org, v_id, v_i, v_account, v_d, v_c,
      nullif(v_ln ->> 'loan_id', '')::uuid,
      nullif(v_ln ->> 'shareholder_id', '')::uuid,
      nullif(v_ln ->> 'client_id', '')::uuid
    );
  end loop;

  -- Guarda de caja: si el asiento saca dinero de 1100, el saldo no puede quedar
  -- negativo en la fecha del asiento ni en ninguna posterior.
  if exists (
    select 1 from lending.journal_lines l join lending.accounts a on a.id = l.account_id
    where l.entry_id = v_id and a.code = '1100' and l.credit > 0
  ) then
    v_min := lending.min_balance(p_org, '1100', null, p_date, 1);
    if v_min < 0 then
      perform lending.fail('LND001', format(
        'Saldo de caja insuficiente: faltan $%s para completar la operación.',
        to_char(abs(v_min), 'FM999999999990.00')));
    end if;
  end if;

  -- Guarda de capital: el capital de un socio (3100) nunca queda negativo.
  for v_sh in
    select distinct l.shareholder_id
    from lending.journal_lines l join lending.accounts a on a.id = l.account_id
    where l.entry_id = v_id and a.code = '3100' and l.debit > 0 and l.shareholder_id is not null
  loop
    v_min := lending.min_balance(p_org, '3100', v_sh, p_date, -1);
    if v_min < 0 then
      select s.full_name into v_name from lending.shareholders s where s.id = v_sh;
      perform lending.fail('LND001', format(
        'El capital de %s es insuficiente: faltan $%s para completar la operación.',
        coalesce(v_name, 'el socio'), to_char(abs(v_min), 'FM999999999990.00')));
    end if;
  end loop;

  return jsonb_build_object('id', v_id, 'number', v_num);
end;
$$;

-- Asiento espejo (debe y haber intercambiados, mismas etiquetas) del asiento
-- original, que queda referenciado. Se fecha igual que el original si esa
-- fecha sigue abierta; si no, hoy (o el día siguiente al cierre).
create or replace function lending.reverse_entry(
  p_org uuid, p_entry uuid, p_description text, p_source_type text, p_source_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_orig lending.journal_entries;
  v_closed date;
  v_date date;
  v_lines jsonb;
begin
  select * into v_orig from lending.journal_entries e where e.id = p_entry and e.org_id = p_org;
  if not found then
    perform lending.fail('LND006', 'El asiento a revertir no existe.');
  end if;
  if exists (select 1 from lending.journal_entries e where e.reverses_entry_id = p_entry) then
    perform lending.fail('LND006', 'Ese asiento ya fue revertido.');
  end if;

  select o.closed_through into v_closed from lending.organizations o where o.id = p_org;
  v_date := v_orig.entry_date;
  if v_closed is not null and v_date <= v_closed then
    v_date := greatest(lending.org_today(p_org), v_closed + 1);
  end if;

  select jsonb_agg(jsonb_build_object(
           'account', a.code,
           'debit', l.credit,
           'credit', l.debit,
           'loan_id', l.loan_id,
           'shareholder_id', l.shareholder_id,
           'client_id', l.client_id
         ) order by l.line_no)
    into v_lines
  from lending.journal_lines l
  join lending.accounts a on a.id = l.account_id
  where l.entry_id = p_entry;

  return lending.post_entry(p_org, v_date, p_description, p_source_type, p_source_id, v_lines, p_entry)
         || jsonb_build_object('entry_date', v_date);
end;
$$;

-- ---------------------------------------------------------------------------
-- create_organization: ahora siembra el plan de cuentas
-- (misma función que 0030, con la verificación de org_creators).
-- ---------------------------------------------------------------------------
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

  perform lending.seed_chart_of_accounts(v_org.id);

  v_result := jsonb_build_object('org_id', v_org.id, 'name', v_org.name, 'role', 'owner', 'replayed', false);

  perform lending.audit(v_org.id, 'create_organization', 'organizations', v_org.id, null,
    jsonb_build_object('name', v_org.name, 'country', v_org.country, 'currency', v_org.currency, 'timezone', v_org.timezone));
  perform lending.idem_end(v_org.id, p_idempotency_key, 'create_organization', v_result);

  return v_result;
end;
$$;

revoke all on function lending_api.create_organization(text, uuid, text, text, text, text, text) from public, anon, authenticated;
grant execute on function lending_api.create_organization(text, uuid, text, text, text, text, text) to authenticated;

-- ---------------------------------------------------------------------------
-- Permisos de las funciones internas: nadie de la API las ejecuta
-- ---------------------------------------------------------------------------
revoke all on function
  lending.check_entry_balance(),
  lending.guard_account(),
  lending.seed_chart_of_accounts(uuid),
  lending.assert_value_date(uuid, date),
  lending.assert_amount(numeric, text),
  lending.lock_cash(uuid),
  lending.balance_as_of(uuid, text, uuid, date, int),
  lending.min_balance(uuid, text, uuid, date, int, date, numeric),
  lending.post_entry(uuid, date, text, text, uuid, jsonb, uuid),
  lending.reverse_entry(uuid, uuid, text, text, uuid)
  from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Backfill: organizaciones que ya existen (creadas en F0/F1) reciben su plan
-- de cuentas. (El contador de socios 'shareholder' se crea la primera vez que
-- se da de alta un socio.) Idempotente.
-- ---------------------------------------------------------------------------
select lending.seed_chart_of_accounts(o.id) from lending.organizations o;


-- =============================================================================
-- 0037_lending_api_ledger.sql
-- =============================================================================
-- Kipo Créditos — F2: API de libro contable, socios, capital, caja y gastos
-- (docs/creditos/PLAN.md, secciones 4.5, 5, 7 y 8).
--
-- Vistas de lectura (security_invoker; la RLS de 0036 deja leer solo a
-- owner, admin y auditor):
--   v_accounts            plan de cuentas con saldos (debe, haber y saldo natural)
--   v_journal             asientos con sus líneas (jsonb) y si fueron revertidos
--   v_shareholders        socios con saldo de capital y participación actual
--   v_capital_movements   aportes y retiros (con reversas)
--   v_expenses            gastos (con reversas)
--
-- RPC de escritura (security definer, search_path vacío, llave de
-- idempotencia, rol + aal2 + organización activa ANTES de tocar nada; toda
-- escritura que toca caja toma el advisory lock de la organización):
--   upsert_shareholder, record_capital_movement, reverse_capital_movement,
--   record_expense, reverse_expense, upsert_expense_account     owner/admin
-- RPC de lectura sin efectos:
--   preview_capital_movement, preview_expense                   owner/admin
--   cash_position                                               cualquier miembro
--
-- Retiros de capital y reversas piden MOTIVO obligatorio (una sola persona
-- opera; ver 7.2 punto 5). Si la organización activa `dual_control`, estas
-- operaciones se rechazan hasta que exista el flujo de aprobaciones (F4).
--
-- Códigos de error: LND001 saldo insuficiente (caja o capital del socio),
-- LND006 datos inválidos, LND011 período cerrado, LND015 asiento descuadrado.
--
-- Requiere 0028–0036. Idempotente.

-- ---------------------------------------------------------------------------
-- Auxiliares internos
-- ---------------------------------------------------------------------------

-- Motivo obligatorio (3 a 500 caracteres) para operaciones sensibles.
create or replace function lending.require_reason(p_reason text, p_what text)
returns text
language plpgsql
immutable
security definer
set search_path = ''
as $$
declare
  v text := nullif(btrim(coalesce(p_reason, '')), '');
begin
  if v is null or char_length(v) < 3 then
    perform lending.fail('LND006', format('Indica el motivo (mínimo 3 caracteres) para %s.', p_what));
  end if;
  if char_length(v) > 500 then
    perform lending.fail('LND006', 'El motivo admite hasta 500 caracteres.');
  end if;
  return v;
end;
$$;

-- Con doble control activo, las operaciones sensibles pasarían por
-- lending.approvals; ese flujo llega en F4. Hasta entonces no se ejecutan
-- "a escondidas": se rechazan.
create or replace function lending.assert_single_operator(p_org uuid, p_what text)
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if exists (
    select 1 from lending.organizations o
    where o.id = p_org and coalesce((o.settings ->> 'dual_control')::boolean, false)
  ) then
    perform lending.fail('LND006', format(
      'El doble control está activo y la aprobación de %s todavía no está disponible. Desactívalo en la configuración mientras tanto.', p_what));
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Vistas
-- ---------------------------------------------------------------------------

create or replace view lending_api.v_accounts
with (security_invoker = true) as
select
  a.id,
  a.org_id,
  a.code,
  a.name,
  a.type,
  a.system,
  a.active,
  coalesce(t.debit, 0)::numeric(14,2)  as debit_total,
  coalesce(t.credit, 0)::numeric(14,2) as credit_total,
  -- Saldo natural: deudor para activo y gasto; acreedor para el resto.
  (case when a.type in ('asset', 'expense')
        then coalesce(t.debit, 0) - coalesce(t.credit, 0)
        else coalesce(t.credit, 0) - coalesce(t.debit, 0) end)::numeric(14,2) as balance
from lending.accounts a
left join (
  select l.account_id, sum(l.debit) as debit, sum(l.credit) as credit
  from lending.journal_lines l
  group by l.account_id
) t on t.account_id = a.id;

create or replace view lending_api.v_journal
with (security_invoker = true) as
select
  e.id,
  e.org_id,
  e.number,
  e.entry_date,
  e.description,
  e.source_type,
  e.source_id,
  e.reverses_entry_id,
  r.number as reverses_entry_number,
  exists (select 1 from lending.journal_entries x where x.reverses_entry_id = e.id) as is_reversed,
  (select coalesce(sum(l.debit), 0) from lending.journal_lines l where l.entry_id = e.id)::numeric(14,2) as total,
  (select coalesce(jsonb_agg(jsonb_build_object(
            'line_no', l.line_no,
            'account_code', a.code,
            'account_name', a.name,
            'debit', l.debit::text,
            'credit', l.credit::text,
            'shareholder_id', l.shareholder_id,
            'loan_id', l.loan_id,
            'client_id', l.client_id
          ) order by l.line_no), '[]'::jsonb)
     from lending.journal_lines l
     join lending.accounts a on a.id = l.account_id
    where l.entry_id = e.id) as lines,
  e.created_at,
  e.created_by
from lending.journal_entries e
left join lending.journal_entries r on r.id = e.reverses_entry_id;

create or replace view lending_api.v_shareholders
with (security_invoker = true) as
with bal as (
  select l.org_id, l.shareholder_id, sum(l.credit - l.debit) as capital_balance
  from lending.journal_lines l
  join lending.accounts a on a.id = l.account_id and a.code = '3100'
  where l.shareholder_id is not null
  group by l.org_id, l.shareholder_id
),
tot as (
  select b.org_id, sum(b.capital_balance) as total
  from bal b
  group by b.org_id
),
mv as (
  select m.shareholder_id,
         sum(case when m.kind = 'contribution'
                  then case when m.reverses_id is null then m.amount else -m.amount end else 0 end) as contributed_total,
         sum(case when m.kind = 'withdrawal'
                  then case when m.reverses_id is null then m.amount else -m.amount end else 0 end) as withdrawn_total,
         count(*) as movements_count,
         max(m.value_date) as last_movement_on
  from lending.capital_movements m
  group by m.shareholder_id
)
select
  s.id,
  s.org_id,
  s.code,
  s.full_name,
  s.doc_type,
  s.doc_masked,
  s.phone,
  s.email,
  s.joined_on,
  s.status,
  s.notes,
  s.created_at,
  s.updated_at,
  coalesce(b.capital_balance, 0)::numeric(14,2) as capital_balance,
  coalesce(mv.contributed_total, 0)::numeric(14,2) as contributed_total,
  coalesce(mv.withdrawn_total, 0)::numeric(14,2) as withdrawn_total,
  coalesce(mv.movements_count, 0)::int as movements_count,
  mv.last_movement_on,
  (case when coalesce(t.total, 0) > 0
        then round(coalesce(b.capital_balance, 0) * 100 / t.total, 4)
        else 0 end)::numeric(9,4) as share_pct
from lending.shareholders s
left join bal b on b.shareholder_id = s.id
left join tot t on t.org_id = s.org_id
left join mv on mv.shareholder_id = s.id;

create or replace view lending_api.v_capital_movements
with (security_invoker = true) as
select
  m.id,
  m.org_id,
  m.shareholder_id,
  s.code as shareholder_code,
  s.full_name as shareholder_name,
  m.kind,
  m.amount,
  -- Efecto sobre el capital del socio (aporte +, retiro −; una reversa invierte el signo).
  (case when m.kind in ('contribution', 'dividend_reinvested') then m.amount else -m.amount end
     * case when m.reverses_id is null then 1 else -1 end)::numeric(14,2) as signed_amount,
  m.value_date,
  m.method,
  m.reference,
  m.reason,
  m.journal_entry_id,
  e.number as entry_number,
  m.reverses_id,
  (m.reverses_id is not null) as is_reversal,
  exists (select 1 from lending.capital_movements x where x.reverses_id = m.id) as is_reversed,
  m.created_at,
  m.created_by,
  (select mb.display_name from lending.members mb where mb.org_id = m.org_id and mb.auth_user_id = m.created_by) as created_by_name
from lending.capital_movements m
join lending.shareholders s on s.id = m.shareholder_id
join lending.journal_entries e on e.id = m.journal_entry_id;

create or replace view lending_api.v_expenses
with (security_invoker = true) as
select
  x.id,
  x.org_id,
  x.account_id,
  a.code as account_code,
  a.name as account_name,
  x.amount,
  -- Efecto en el gasto (una reversa resta).
  (case when x.reverses_id is null then x.amount else -x.amount end)::numeric(14,2) as signed_amount,
  x.value_date,
  x.description,
  x.supplier,
  x.reason,
  x.journal_entry_id,
  e.number as entry_number,
  x.reverses_id,
  (x.reverses_id is not null) as is_reversal,
  exists (select 1 from lending.expenses y where y.reverses_id = x.id) as is_reversed,
  x.created_at,
  x.created_by,
  (select mb.display_name from lending.members mb where mb.org_id = x.org_id and mb.auth_user_id = x.created_by) as created_by_name
from lending.expenses x
join lending.accounts a on a.id = x.account_id
join lending.journal_entries e on e.id = x.journal_entry_id;

revoke all on lending_api.v_accounts, lending_api.v_journal, lending_api.v_shareholders,
              lending_api.v_capital_movements, lending_api.v_expenses
  from public, anon, authenticated;
grant select on lending_api.v_accounts, lending_api.v_journal, lending_api.v_shareholders,
                lending_api.v_capital_movements, lending_api.v_expenses
  to authenticated;

-- ---------------------------------------------------------------------------
-- cash_position(org, as_of, from)
-- ---------------------------------------------------------------------------
-- Caja derivada ÚNICAMENTE de la cuenta 1100. `balance` = saldo a `as_of`;
-- `inflows`/`outflows` = movimientos del período [from, as_of] (por defecto, el
-- mes de `as_of`); opening + inflows − outflows = balance. Cualquier miembro
-- puede consultarla (los asesores necesitan saber cuánto hay para prestar).
create or replace function lending_api.cash_position(
  p_org_id  uuid,
  p_as_of   date default null,
  p_from    date default null
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_as_of date;
  v_from date;
  v_opening numeric;
  v_in numeric;
  v_out numeric;
  v_by jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin', 'officer', 'cashier', 'auditor']);
  perform lending.assert_org_active(p_org_id);

  v_as_of := coalesce(p_as_of, lending.org_today(p_org_id));
  v_from := coalesce(p_from, date_trunc('month', v_as_of)::date);
  if v_from > v_as_of then
    perform lending.fail('LND006', 'La fecha inicial del período no puede ser posterior a la final.');
  end if;

  v_opening := lending.balance_as_of(p_org_id, '1100', null, v_from - 1, 1);

  select coalesce(sum(l.debit), 0), coalesce(sum(l.credit), 0)
    into v_in, v_out
  from lending.journal_lines l
  join lending.journal_entries e on e.id = l.entry_id
  join lending.accounts a on a.id = l.account_id
  where l.org_id = p_org_id and a.code = '1100'
    and e.entry_date between v_from and v_as_of;

  select coalesce(jsonb_agg(jsonb_build_object(
           'source_type', s.source_type,
           'inflows', round(s.i, 2)::text,
           'outflows', round(s.o, 2)::text
         ) order by s.source_type), '[]'::jsonb)
    into v_by
  from (
    select e.source_type, sum(l.debit) as i, sum(l.credit) as o
    from lending.journal_lines l
    join lending.journal_entries e on e.id = l.entry_id
    join lending.accounts a on a.id = l.account_id
    where l.org_id = p_org_id and a.code = '1100'
      and e.entry_date between v_from and v_as_of
    group by e.source_type
  ) s;

  return jsonb_build_object(
    'org_id', p_org_id,
    'as_of', v_as_of,
    'from', v_from,
    'balance', round(lending.balance_as_of(p_org_id, '1100', null, v_as_of, 1), 2)::text,
    'opening', round(v_opening, 2)::text,
    'inflows', round(v_in, 2)::text,
    'outflows', round(v_out, 2)::text,
    'by_source', v_by
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- upsert_shareholder
-- ---------------------------------------------------------------------------
create or replace function lending_api.upsert_shareholder(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_shareholder       jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_key text;
  v_id uuid;
  v_is_new boolean;
  v_old lending.shareholders;
  v_new lending.shareholders;
  v_n bigint;
  v_today date;
  v_doc_type text;
  v_doc_raw text;
  v_doc_norm text;
  v_hash text;
  v_dup text;
  v_val text;
  v_cap numeric;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'upsert_shareholder');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  if p_shareholder is null or jsonb_typeof(p_shareholder) <> 'object' then
    perform lending.fail('LND006', 'Faltan los datos del socio.');
  end if;
  for v_key in select jsonb_object_keys(p_shareholder) loop
    if v_key <> all (array['id', 'full_name', 'phone', 'email', 'joined_on', 'status', 'notes', 'doc_type', 'doc_number']) then
      perform lending.fail('LND006', format('Campo desconocido en la ficha del socio: %s.', v_key));
    end if;
  end loop;

  if p_shareholder ? 'id' and jsonb_typeof(p_shareholder -> 'id') <> 'null' and nullif(p_shareholder ->> 'id', '') is not null then
    begin
      v_id := (p_shareholder ->> 'id')::uuid;
    exception when others then
      perform lending.fail('LND006', 'El identificador del socio no es válido.');
    end;
  end if;
  v_is_new := v_id is null;
  v_today := lending.org_today(p_org_id);

  if v_is_new then
    v_new.org_id := p_org_id;
    v_new.status := 'active';
    v_new.joined_on := v_today;
  else
    select * into v_old from lending.shareholders s where s.id = v_id and s.org_id = p_org_id for update;
    if not found then
      perform lending.fail('LND006', 'El socio no existe en esta organización.');
    end if;
    v_new := v_old;
  end if;

  if p_shareholder ? 'full_name' then v_new.full_name := lending.json_text(p_shareholder, 'full_name', 'El nombre', 2, 160, true); end if;
  if p_shareholder ? 'phone' then
    v_new.phone := lending.json_text(p_shareholder, 'phone', 'El teléfono', 6, 30);
    if v_new.phone is not null and v_new.phone !~ '^[0-9+()\-\s.]{6,30}$' then
      perform lending.fail('LND006', 'El teléfono solo admite números, espacios y + ( ) - .');
    end if;
  end if;
  if p_shareholder ? 'email' then
    v_new.email := lending.json_text(p_shareholder, 'email', 'El correo', 5, 160);
    if v_new.email is not null and v_new.email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
      perform lending.fail('LND006', 'El correo no tiene un formato válido.');
    end if;
  end if;
  if p_shareholder ? 'notes' then v_new.notes := lending.json_text(p_shareholder, 'notes', 'Las notas', 1, 500); end if;
  if p_shareholder ? 'joined_on' then
    v_new.joined_on := coalesce(lending.json_date(p_shareholder, 'joined_on', 'La fecha de ingreso'), v_new.joined_on);
    if v_new.joined_on < date '1990-01-01' or v_new.joined_on > v_today then
      perform lending.fail('LND006', 'La fecha de ingreso no es razonable (no puede ser futura).');
    end if;
  end if;
  if p_shareholder ? 'status' then
    v_val := lending.json_text(p_shareholder, 'status', 'El estado', 6, 8, true);
    if v_val not in ('active', 'inactive') then
      perform lending.fail('LND006', 'El estado del socio debe ser activo o inactivo.');
    end if;
    v_new.status := v_val;
  end if;
  if v_new.full_name is null then
    perform lending.fail('LND006', 'El nombre del socio es obligatorio.');
  end if;

  -- Documento (opcional): se guarda enmascarado y su hash; no el número.
  if (p_shareholder ? 'doc_number' and nullif(btrim(coalesce(p_shareholder ->> 'doc_number', '')), '') is not null)
     or (p_shareholder ? 'doc_type' and nullif(btrim(coalesce(p_shareholder ->> 'doc_type', '')), '') is not null) then
    v_doc_type := upper(coalesce(lending.json_text(p_shareholder, 'doc_type', 'El tipo de documento', 3, 9, true), ''));
    if v_doc_type not in ('DUI', 'NIT', 'PASAPORTE', 'OTRO') then
      perform lending.fail('LND006', 'El tipo de documento debe ser DUI, NIT, PASAPORTE u OTRO.');
    end if;
    v_doc_raw := lending.json_text(p_shareholder, 'doc_number', 'El número de documento', 4, 40, true);
    v_doc_norm := lending.normalize_doc(v_doc_raw);
    if v_doc_type = 'DUI' and v_doc_norm !~ '^[0-9]{9}$' then
      perform lending.fail('LND006', 'El DUI debe tener 9 dígitos.');
    elsif v_doc_type = 'NIT' and v_doc_norm !~ '^[0-9]{14}$' then
      perform lending.fail('LND006', 'El NIT debe tener 14 dígitos.');
    elsif v_doc_type in ('PASAPORTE', 'OTRO') and v_doc_norm !~ '^[A-Z0-9]{4,20}$' then
      perform lending.fail('LND006', 'El número de documento debe tener entre 4 y 20 letras o dígitos.');
    end if;
    v_hash := lending.doc_hash(v_doc_norm);

    perform pg_advisory_xact_lock(hashtextextended('lending.sharedoc:' || p_org_id::text || ':' || v_doc_type || ':' || v_hash, 0));
    select s.code into v_dup
    from lending.shareholders s
    where s.org_id = p_org_id and s.doc_type = v_doc_type and s.doc_number_hash = v_hash
      and (v_id is null or s.id <> v_id)
    limit 1;
    if v_dup is not null then
      perform lending.fail('LND006', format('Ya existe un socio con ese documento (%s).', v_dup));
    end if;
    v_new.doc_type := v_doc_type;
    v_new.doc_masked := lending.mask_doc(v_doc_norm);
    v_new.doc_number_hash := v_hash;
  end if;

  -- Un socio con capital no se desactiva: primero se retira o se revierte.
  if not v_is_new and v_new.status = 'inactive' and v_old.status = 'active' then
    perform lending.lock_cash(p_org_id);
    v_cap := lending.balance_as_of(p_org_id, '3100', v_id, null, -1);
    if v_cap <> 0 then
      perform lending.fail('LND006', 'No se puede desactivar a un socio con capital. Registra primero el retiro.');
    end if;
  end if;

  if v_is_new then
    -- El contador de socios se crea con la primera alta (los de F0 no cambian).
    insert into lending.counters (org_id, kind, next) values (p_org_id, 'shareholder', 1)
    on conflict (org_id, kind) do nothing;
    update lending.counters set next = next + 1
     where org_id = p_org_id and kind = 'shareholder'
    returning next - 1 into v_n;
    if v_n is null then
      perform lending.fail('LND007', 'La organización no tiene contador de socios.');
    end if;
    v_new.code := 'SO-' || lpad(v_n::text, 6, '0');
    insert into lending.shareholders (
      org_id, code, full_name, doc_type, doc_masked, doc_number_hash, phone, email, joined_on, status, notes, created_by, updated_by
    ) values (
      p_org_id, v_new.code, v_new.full_name, v_new.doc_type, v_new.doc_masked, v_new.doc_number_hash,
      v_new.phone, v_new.email, v_new.joined_on, v_new.status, v_new.notes, auth.uid(), auth.uid()
    ) returning * into v_new;
    v_id := v_new.id;
  else
    update lending.shareholders set
      full_name = v_new.full_name, doc_type = v_new.doc_type, doc_masked = v_new.doc_masked,
      doc_number_hash = v_new.doc_number_hash, phone = v_new.phone, email = v_new.email,
      joined_on = v_new.joined_on, status = v_new.status, notes = v_new.notes,
      updated_at = now(), updated_by = auth.uid()
    where id = v_id
    returning * into v_new;
  end if;

  v_result := jsonb_build_object('shareholder_id', v_id, 'code', v_new.code, 'created', v_is_new, 'replayed', false);

  perform lending.audit(
    p_org_id,
    case when v_is_new then 'create_shareholder' else 'update_shareholder' end,
    'shareholders', v_id,
    case when v_is_new then null else to_jsonb(v_old) - 'doc_number_hash' end,
    to_jsonb(v_new) - 'doc_number_hash'
  );
  perform lending.idem_end(p_org_id, p_idempotency_key, 'upsert_shareholder', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- Aportes y retiros de capital
-- ---------------------------------------------------------------------------

-- Vista previa sin efectos: qué pasará con la caja y el capital del socio.
create or replace function lending_api.preview_capital_movement(
  p_org_id          uuid,
  p_shareholder_id  uuid,
  p_kind            text,
  p_amount          numeric,
  p_value_date      date
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_sh lending.shareholders;
  v_sign int;
  v_cash_before numeric;
  v_cap_before numeric;
  v_total numeric;
  v_min_cash numeric;
  v_min_cap numeric;
  v_code text;
  v_problem text;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_org_active(p_org_id);

  if p_kind is null or p_kind not in ('contribution', 'withdrawal') then
    perform lending.fail('LND006', 'El tipo de movimiento debe ser aporte o retiro.');
  end if;
  perform lending.assert_amount(p_amount, 'El monto');
  perform lending.assert_value_date(p_org_id, p_value_date);

  select * into v_sh from lending.shareholders s where s.id = p_shareholder_id and s.org_id = p_org_id;
  if not found then
    perform lending.fail('LND006', 'El socio no existe en esta organización.');
  end if;

  v_sign := case when p_kind = 'contribution' then 1 else -1 end;
  v_cash_before := lending.balance_as_of(p_org_id, '1100', null, p_value_date, 1);
  v_cap_before := lending.balance_as_of(p_org_id, '3100', p_shareholder_id, null, -1);
  v_total := lending.balance_as_of(p_org_id, '3100', null, null, -1);

  if p_kind = 'contribution' and v_sh.status <> 'active' then
    v_code := 'LND006';
    v_problem := 'El socio está inactivo: no puede aportar.';
  elsif p_kind = 'withdrawal' then
    v_min_cash := lending.min_balance(p_org_id, '1100', null, p_value_date, 1, p_value_date, -p_amount);
    v_min_cap := lending.min_balance(p_org_id, '3100', p_shareholder_id, p_value_date, -1, p_value_date, -p_amount);
    if v_min_cap < 0 then
      v_code := 'LND001';
      v_problem := format('El capital de %s es insuficiente: faltan $%s.', v_sh.full_name, to_char(abs(v_min_cap), 'FM999999999990.00'));
    elsif v_min_cash < 0 then
      v_code := 'LND001';
      v_problem := format('Saldo de caja insuficiente: faltan $%s.', to_char(abs(v_min_cash), 'FM999999999990.00'));
    end if;
  end if;

  return jsonb_build_object(
    'ok', v_problem is null,
    'problem_code', v_code,
    'problem', v_problem,
    'kind', p_kind,
    'amount', round(p_amount, 2)::text,
    'value_date', p_value_date,
    'shareholder', jsonb_build_object('id', v_sh.id, 'code', v_sh.code, 'full_name', v_sh.full_name, 'status', v_sh.status),
    'cash_before', round(v_cash_before, 2)::text,
    'cash_after', round(v_cash_before + v_sign * p_amount, 2)::text,
    'capital_before', round(v_cap_before, 2)::text,
    'capital_after', round(v_cap_before + v_sign * p_amount, 2)::text,
    'share_pct_before', (case when v_total > 0 then round(v_cap_before * 100 / v_total, 2) else 0 end)::text,
    'share_pct_after', (case when v_total + v_sign * p_amount > 0
                             then round((v_cap_before + v_sign * p_amount) * 100 / (v_total + v_sign * p_amount), 2)
                             else 0 end)::text
  );
end;
$$;

create or replace function lending_api.record_capital_movement(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_shareholder_id    uuid,
  p_kind              text,
  p_amount            numeric,
  p_value_date        date,
  p_method            text default 'cash',
  p_reference         text default null,
  p_reason            text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_sh lending.shareholders;
  v_ref text := nullif(btrim(coalesce(p_reference, '')), '');
  v_reason text;
  v_mov uuid := gen_random_uuid();
  v_entry jsonb;
  v_lines jsonb;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'record_capital_movement');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  if p_kind is null or p_kind not in ('contribution', 'withdrawal') then
    perform lending.fail('LND006', 'El tipo de movimiento debe ser aporte o retiro.');
  end if;
  perform lending.assert_amount(p_amount, 'El monto');
  perform lending.assert_value_date(p_org_id, p_value_date);
  if p_method is null or p_method not in ('cash', 'transfer', 'deposit', 'other') then
    perform lending.fail('LND006', 'El método debe ser efectivo, transferencia, depósito u otro.');
  end if;
  if v_ref is not null and char_length(v_ref) > 120 then
    perform lending.fail('LND006', 'La referencia admite hasta 120 caracteres.');
  end if;
  if p_kind = 'withdrawal' then
    v_reason := lending.require_reason(p_reason, 'retirar capital');
    perform lending.assert_single_operator(p_org_id, 'retiros de capital');
  else
    v_reason := nullif(btrim(coalesce(p_reason, '')), '');
    if v_reason is not null and char_length(v_reason) > 500 then
      perform lending.fail('LND006', 'El motivo admite hasta 500 caracteres.');
    end if;
  end if;

  -- Toda escritura que toca la caja serializa por organización.
  perform lending.lock_cash(p_org_id);

  select * into v_sh from lending.shareholders s where s.id = p_shareholder_id and s.org_id = p_org_id for update;
  if not found then
    perform lending.fail('LND006', 'El socio no existe en esta organización.');
  end if;
  if p_kind = 'contribution' and v_sh.status <> 'active' then
    perform lending.fail('LND006', 'El socio está inactivo: no puede aportar.');
  end if;

  if p_kind = 'contribution' then
    v_lines := jsonb_build_array(
      jsonb_build_object('account', '1100', 'debit', round(p_amount, 2)),
      jsonb_build_object('account', '3100', 'credit', round(p_amount, 2), 'shareholder_id', v_sh.id)
    );
  else
    v_lines := jsonb_build_array(
      jsonb_build_object('account', '3100', 'debit', round(p_amount, 2), 'shareholder_id', v_sh.id),
      jsonb_build_object('account', '1100', 'credit', round(p_amount, 2))
    );
  end if;

  -- post_entry valida período cerrado, balance, caja >= 0 y capital >= 0 (LND001/LND011/LND015).
  v_entry := lending.post_entry(
    p_org_id, p_value_date,
    case when p_kind = 'contribution' then 'Aporte de capital — ' else 'Retiro de capital — ' end || v_sh.code || ' ' || v_sh.full_name,
    'capital', v_mov, v_lines
  );

  insert into lending.capital_movements (
    id, org_id, shareholder_id, kind, amount, value_date, method, reference, reason, journal_entry_id, created_by
  ) values (
    v_mov, p_org_id, v_sh.id, p_kind, round(p_amount, 2), p_value_date, p_method, v_ref, v_reason,
    (v_entry ->> 'id')::uuid, auth.uid()
  );

  v_result := jsonb_build_object(
    'movement_id', v_mov,
    'shareholder_id', v_sh.id,
    'kind', p_kind,
    'amount', round(p_amount, 2)::text,
    'value_date', p_value_date,
    'entry_id', v_entry -> 'id',
    'entry_number', (v_entry ->> 'number')::bigint,
    'capital_balance', round(lending.balance_as_of(p_org_id, '3100', v_sh.id, null, -1), 2)::text,
    'cash_balance', round(lending.balance_as_of(p_org_id, '1100', null, null, 1), 2)::text,
    'replayed', false
  );

  perform lending.audit(p_org_id,
    case when p_kind = 'contribution' then 'record_capital_contribution' else 'record_capital_withdrawal' end,
    'capital_movements', v_mov, null,
    jsonb_build_object('shareholder', v_sh.code, 'kind', p_kind, 'amount', round(p_amount, 2)::text,
                       'value_date', p_value_date, 'entry_number', (v_entry ->> 'number')::bigint,
                       'reason', v_reason, 'self_approved', p_kind = 'withdrawal'));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'record_capital_movement', v_result);
  return v_result;
end;
$$;

create or replace function lending_api.reverse_capital_movement(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_movement_id       uuid,
  p_reason            text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_orig lending.capital_movements;
  v_sh lending.shareholders;
  v_reason text;
  v_rev uuid := gen_random_uuid();
  v_entry jsonb;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'reverse_capital_movement');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  v_reason := lending.require_reason(p_reason, 'revertir el movimiento');
  perform lending.assert_single_operator(p_org_id, 'reversas');
  perform lending.lock_cash(p_org_id);

  select * into v_orig from lending.capital_movements m where m.id = p_movement_id and m.org_id = p_org_id;
  if not found then
    perform lending.fail('LND006', 'El movimiento no existe en esta organización.');
  end if;
  if v_orig.reverses_id is not null then
    perform lending.fail('LND006', 'Una reversa no se puede revertir: registra el movimiento de nuevo.');
  end if;
  if exists (select 1 from lending.capital_movements m where m.reverses_id = v_orig.id) then
    perform lending.fail('LND006', 'Ese movimiento ya fue revertido.');
  end if;
  select * into v_sh from lending.shareholders s where s.id = v_orig.shareholder_id;

  v_entry := lending.reverse_entry(
    p_org_id, v_orig.journal_entry_id,
    'Reversa de ' || case when v_orig.kind = 'withdrawal' then 'retiro' else 'aporte' end || ' de capital — ' || v_sh.code || ' ' || v_sh.full_name,
    'capital', v_rev
  );

  insert into lending.capital_movements (
    id, org_id, shareholder_id, kind, amount, value_date, method, reference, reason, journal_entry_id, reverses_id, created_by
  ) values (
    v_rev, p_org_id, v_orig.shareholder_id, v_orig.kind, v_orig.amount, (v_entry ->> 'entry_date')::date,
    v_orig.method, v_orig.reference, v_reason, (v_entry ->> 'id')::uuid, v_orig.id, auth.uid()
  );

  v_result := jsonb_build_object(
    'movement_id', v_rev,
    'reverses_id', v_orig.id,
    'amount', v_orig.amount::text,
    'entry_id', v_entry -> 'id',
    'entry_number', (v_entry ->> 'number')::bigint,
    'capital_balance', round(lending.balance_as_of(p_org_id, '3100', v_orig.shareholder_id, null, -1), 2)::text,
    'cash_balance', round(lending.balance_as_of(p_org_id, '1100', null, null, 1), 2)::text,
    'replayed', false
  );

  perform lending.audit(p_org_id, 'reverse_capital_movement', 'capital_movements', v_rev,
    jsonb_build_object('reverses', v_orig.id, 'kind', v_orig.kind, 'amount', v_orig.amount::text),
    jsonb_build_object('shareholder', v_sh.code, 'reason', v_reason, 'self_approved', true,
                       'entry_number', (v_entry ->> 'number')::bigint));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'reverse_capital_movement', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- Gastos
-- ---------------------------------------------------------------------------

-- Cuentas de gasto que se pueden elegir: tipo gasto, activas, y no la de
-- incobrables (5200), que solo la mueve el castigo de cartera.
create or replace function lending.expense_account(p_org uuid, p_account uuid)
returns lending.accounts
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_acc lending.accounts;
begin
  select * into v_acc from lending.accounts a where a.id = p_account and a.org_id = p_org;
  if not found or v_acc.type <> 'expense' or v_acc.code = '5200' then
    perform lending.fail('LND006', 'Elige una cuenta de gasto operativo válida.');
  end if;
  if not v_acc.active then
    perform lending.fail('LND006', 'La cuenta de gasto elegida está inactiva.');
  end if;
  return v_acc;
end;
$$;

create or replace function lending_api.preview_expense(
  p_org_id      uuid,
  p_account_id  uuid,
  p_amount      numeric,
  p_value_date  date
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_acc lending.accounts;
  v_cash_before numeric;
  v_min numeric;
  v_problem text;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_org_active(p_org_id);
  perform lending.assert_amount(p_amount, 'El monto');
  perform lending.assert_value_date(p_org_id, p_value_date);
  v_acc := lending.expense_account(p_org_id, p_account_id);

  v_cash_before := lending.balance_as_of(p_org_id, '1100', null, p_value_date, 1);
  v_min := lending.min_balance(p_org_id, '1100', null, p_value_date, 1, p_value_date, -p_amount);
  if v_min < 0 then
    v_problem := format('Saldo de caja insuficiente: faltan $%s.', to_char(abs(v_min), 'FM999999999990.00'));
  end if;

  return jsonb_build_object(
    'ok', v_problem is null,
    'problem_code', case when v_problem is null then null else 'LND001' end,
    'problem', v_problem,
    'amount', round(p_amount, 2)::text,
    'value_date', p_value_date,
    'account', jsonb_build_object('id', v_acc.id, 'code', v_acc.code, 'name', v_acc.name),
    'cash_before', round(v_cash_before, 2)::text,
    'cash_after', round(v_cash_before - p_amount, 2)::text
  );
end;
$$;

create or replace function lending_api.record_expense(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_account_id        uuid,
  p_amount            numeric,
  p_value_date        date,
  p_description       text,
  p_supplier          text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_acc lending.accounts;
  v_desc text := nullif(btrim(coalesce(p_description, '')), '');
  v_sup text := nullif(btrim(coalesce(p_supplier, '')), '');
  v_exp uuid := gen_random_uuid();
  v_entry jsonb;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'record_expense');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  perform lending.assert_amount(p_amount, 'El monto');
  perform lending.assert_value_date(p_org_id, p_value_date);
  if v_desc is null or char_length(v_desc) < 2 or char_length(v_desc) > 300 then
    perform lending.fail('LND006', 'La descripción del gasto debe tener entre 2 y 300 caracteres.');
  end if;
  if v_sup is not null and char_length(v_sup) > 120 then
    perform lending.fail('LND006', 'El proveedor admite hasta 120 caracteres.');
  end if;

  perform lending.lock_cash(p_org_id);
  v_acc := lending.expense_account(p_org_id, p_account_id);

  v_entry := lending.post_entry(
    p_org_id, p_value_date, 'Gasto — ' || v_desc, 'expense', v_exp,
    jsonb_build_array(
      jsonb_build_object('account', v_acc.code, 'debit', round(p_amount, 2)),
      jsonb_build_object('account', '1100', 'credit', round(p_amount, 2))
    )
  );

  insert into lending.expenses (id, org_id, account_id, amount, value_date, description, supplier, journal_entry_id, created_by)
  values (v_exp, p_org_id, v_acc.id, round(p_amount, 2), p_value_date, v_desc, v_sup, (v_entry ->> 'id')::uuid, auth.uid());

  v_result := jsonb_build_object(
    'expense_id', v_exp,
    'account_code', v_acc.code,
    'amount', round(p_amount, 2)::text,
    'value_date', p_value_date,
    'entry_id', v_entry -> 'id',
    'entry_number', (v_entry ->> 'number')::bigint,
    'cash_balance', round(lending.balance_as_of(p_org_id, '1100', null, null, 1), 2)::text,
    'replayed', false
  );

  perform lending.audit(p_org_id, 'record_expense', 'expenses', v_exp, null,
    jsonb_build_object('account', v_acc.code, 'amount', round(p_amount, 2)::text, 'value_date', p_value_date,
                       'description', v_desc, 'supplier', v_sup, 'entry_number', (v_entry ->> 'number')::bigint));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'record_expense', v_result);
  return v_result;
end;
$$;

create or replace function lending_api.reverse_expense(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_expense_id        uuid,
  p_reason            text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_orig lending.expenses;
  v_reason text;
  v_rev uuid := gen_random_uuid();
  v_entry jsonb;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'reverse_expense');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  v_reason := lending.require_reason(p_reason, 'revertir el gasto');
  perform lending.assert_single_operator(p_org_id, 'reversas');
  perform lending.lock_cash(p_org_id);

  select * into v_orig from lending.expenses x where x.id = p_expense_id and x.org_id = p_org_id;
  if not found then
    perform lending.fail('LND006', 'El gasto no existe en esta organización.');
  end if;
  if v_orig.reverses_id is not null then
    perform lending.fail('LND006', 'Una reversa no se puede revertir: registra el gasto de nuevo.');
  end if;
  if exists (select 1 from lending.expenses x where x.reverses_id = v_orig.id) then
    perform lending.fail('LND006', 'Ese gasto ya fue revertido.');
  end if;

  v_entry := lending.reverse_entry(
    p_org_id, v_orig.journal_entry_id, 'Reversa de gasto — ' || left(v_orig.description, 240), 'expense', v_rev
  );

  insert into lending.expenses (
    id, org_id, account_id, amount, value_date, description, supplier, reason, journal_entry_id, reverses_id, created_by
  ) values (
    v_rev, p_org_id, v_orig.account_id, v_orig.amount, (v_entry ->> 'entry_date')::date,
    left('Reversa: ' || v_orig.description, 300), v_orig.supplier, v_reason,
    (v_entry ->> 'id')::uuid, v_orig.id, auth.uid()
  );

  v_result := jsonb_build_object(
    'expense_id', v_rev,
    'reverses_id', v_orig.id,
    'amount', v_orig.amount::text,
    'entry_id', v_entry -> 'id',
    'entry_number', (v_entry ->> 'number')::bigint,
    'cash_balance', round(lending.balance_as_of(p_org_id, '1100', null, null, 1), 2)::text,
    'replayed', false
  );

  perform lending.audit(p_org_id, 'reverse_expense', 'expenses', v_rev,
    jsonb_build_object('reverses', v_orig.id, 'amount', v_orig.amount::text),
    jsonb_build_object('reason', v_reason, 'self_approved', true, 'entry_number', (v_entry ->> 'number')::bigint));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'reverse_expense', v_result);
  return v_result;
end;
$$;

-- Subcuentas de gasto personalizadas (5110–5199, system = false). Se pueden
-- renombrar y desactivar; nunca borrar ni cambiar de código.
create or replace function lending_api.upsert_expense_account(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_account           jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_key text;
  v_id uuid;
  v_old lending.accounts;
  v_name text;
  v_code text;
  v_active boolean;
  v_is_new boolean;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'upsert_expense_account');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  if p_account is null or jsonb_typeof(p_account) <> 'object' then
    perform lending.fail('LND006', 'Faltan los datos de la cuenta.');
  end if;
  for v_key in select jsonb_object_keys(p_account) loop
    if v_key <> all (array['id', 'name', 'code', 'active']) then
      perform lending.fail('LND006', format('Campo desconocido en la cuenta: %s.', v_key));
    end if;
  end loop;

  if nullif(p_account ->> 'id', '') is not null then
    begin
      v_id := (p_account ->> 'id')::uuid;
    exception when others then
      perform lending.fail('LND006', 'El identificador de la cuenta no es válido.');
    end;
  end if;
  v_is_new := v_id is null;
  v_name := lending.json_text(p_account, 'name', 'El nombre de la cuenta', 2, 80, v_is_new);

  perform lending.lock_cash(p_org_id);   -- serializa la asignación de códigos

  if v_is_new then
    v_code := lending.json_text(p_account, 'code', 'El código', 4, 4);
    if v_code is null then
      select min(c)::text into v_code
      from generate_series(5110, 5190, 10) c
      where not exists (select 1 from lending.accounts a where a.org_id = p_org_id and a.code = c::text);
      if v_code is null then
        select min(c)::text into v_code
        from generate_series(5111, 5199) c
        where not exists (select 1 from lending.accounts a where a.org_id = p_org_id and a.code = c::text);
      end if;
      if v_code is null then
        perform lending.fail('LND006', 'No quedan códigos de gasto libres (5110 a 5199).');
      end if;
    elsif v_code !~ '^51(1[0-9]|[2-9][0-9])$' then
      perform lending.fail('LND006', 'El código de una subcuenta de gasto va de 5110 a 5199.');
    end if;
    if exists (select 1 from lending.accounts a where a.org_id = p_org_id and a.code = v_code) then
      perform lending.fail('LND006', format('Ya existe la cuenta %s.', v_code));
    end if;
    if exists (select 1 from lending.accounts a where a.org_id = p_org_id and lower(btrim(a.name)) = lower(v_name)) then
      perform lending.fail('LND006', 'Ya existe una cuenta con ese nombre.');
    end if;
    insert into lending.accounts (org_id, code, name, type, system, created_by)
    values (p_org_id, v_code, v_name, 'expense', false, auth.uid())
    returning id into v_id;
  else
    select * into v_old from lending.accounts a where a.id = v_id and a.org_id = p_org_id for update;
    if not found then
      perform lending.fail('LND006', 'La cuenta no existe en esta organización.');
    end if;
    if v_old.system or v_old.type <> 'expense' then
      perform lending.fail('LND006', 'Las cuentas del plan base no se modifican.');
    end if;
    if p_account ? 'code' and nullif(p_account ->> 'code', '') is not null and p_account ->> 'code' <> v_old.code then
      perform lending.fail('LND006', 'El código de una cuenta no se puede cambiar.');
    end if;
    if p_account ? 'active' then
      if jsonb_typeof(p_account -> 'active') <> 'boolean' then
        perform lending.fail('LND006', 'El estado de la cuenta debe ser verdadero o falso.');
      end if;
      v_active := (p_account ->> 'active')::boolean;
    end if;
    if v_name is not null and exists (
      select 1 from lending.accounts a where a.org_id = p_org_id and a.id <> v_id and lower(btrim(a.name)) = lower(v_name)
    ) then
      perform lending.fail('LND006', 'Ya existe una cuenta con ese nombre.');
    end if;
    update lending.accounts set name = coalesce(v_name, name), active = coalesce(v_active, active) where id = v_id
    returning code into v_code;
  end if;

  v_result := jsonb_build_object('account_id', v_id, 'code', v_code, 'created', v_is_new, 'replayed', false);
  perform lending.audit(p_org_id, case when v_is_new then 'create_expense_account' else 'update_expense_account' end,
    'accounts', v_id, case when v_is_new then null else to_jsonb(v_old) end,
    jsonb_build_object('code', v_code, 'name', coalesce(v_name, v_old.name), 'active', coalesce(v_active, v_old.active, true)));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'upsert_expense_account', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- Permisos
-- ---------------------------------------------------------------------------
revoke all on function
  lending.require_reason(text, text),
  lending.assert_single_operator(uuid, text),
  lending.expense_account(uuid, uuid)
  from public, anon, authenticated;

revoke all on function lending_api.cash_position(uuid, date, date) from public, anon, authenticated;
revoke all on function lending_api.upsert_shareholder(uuid, uuid, jsonb) from public, anon, authenticated;
revoke all on function lending_api.preview_capital_movement(uuid, uuid, text, numeric, date) from public, anon, authenticated;
revoke all on function lending_api.record_capital_movement(uuid, uuid, uuid, text, numeric, date, text, text, text) from public, anon, authenticated;
revoke all on function lending_api.reverse_capital_movement(uuid, uuid, uuid, text) from public, anon, authenticated;
revoke all on function lending_api.preview_expense(uuid, uuid, numeric, date) from public, anon, authenticated;
revoke all on function lending_api.record_expense(uuid, uuid, uuid, numeric, date, text, text) from public, anon, authenticated;
revoke all on function lending_api.reverse_expense(uuid, uuid, uuid, text) from public, anon, authenticated;
revoke all on function lending_api.upsert_expense_account(uuid, uuid, jsonb) from public, anon, authenticated;

grant execute on function lending_api.cash_position(uuid, date, date) to authenticated;
grant execute on function lending_api.upsert_shareholder(uuid, uuid, jsonb) to authenticated;
grant execute on function lending_api.preview_capital_movement(uuid, uuid, text, numeric, date) to authenticated;
grant execute on function lending_api.record_capital_movement(uuid, uuid, uuid, text, numeric, date, text, text, text) to authenticated;
grant execute on function lending_api.reverse_capital_movement(uuid, uuid, uuid, text) to authenticated;
grant execute on function lending_api.preview_expense(uuid, uuid, numeric, date) to authenticated;
grant execute on function lending_api.record_expense(uuid, uuid, uuid, numeric, date, text, text) to authenticated;
grant execute on function lending_api.reverse_expense(uuid, uuid, uuid, text) to authenticated;
grant execute on function lending_api.upsert_expense_account(uuid, uuid, jsonb) to authenticated;


-- =============================================================================
-- 0038_lending_loans.sql
-- =============================================================================
-- Kipo Créditos — F3: préstamos, calendarios y cuotas
-- (docs/creditos/PLAN.md, secciones 4.3, 5.2, 6.5, 6.11 y 7).
--
-- Tablas de `lending`:
--   loans              el préstamo, con los términos del plan COPIADOS al crearlo
--                      (método, frecuencia, tasa, comisión, TEA calculada, segmento,
--                      tope legal vigente ese día y cláusula de mora). Cambiar el plan
--                      después no afecta a préstamos existentes.
--   loan_schedules     versiones del calendario (solo anexado). F3 crea la versión 1
--                      ('original'); F4 agregará las reprogramaciones por abono.
--   loan_installments  cuotas de cada versión. Inmutables salvo `superseded`, que solo
--                      cambia una RPC de reprogramación (futura, F4): el trigger exige
--                      la marca de transacción `lending.reschedule = 'on'`.
--
-- Reglas que se hacen cumplir aquí (no en la app):
--   * Los términos financieros de un préstamo no se editan nunca (LND012); solo
--     cambian estado y datos de la decisión. Los estados siguen únicamente
--     draft → pending_approval → approved → active → paid_off | written_off, o
--     cancelled desde draft / pending_approval / approved (LND006 si no).
--   * Nunca se borra un préstamo, un calendario ni una cuota (LND012).
--   * El cliente y el plan son de la misma organización (llaves foráneas
--     compuestas por org_id).
--   * Agrega la llave foránea pendiente de F2: journal_lines.loan_id → loans.
--   * `loans.legal_cap_id` es una copia informativa SIN llave foránea: una llave
--     haría que TRUNCATE legal_rate_caps fallara con 0A000 en vez de LND012.
--
-- Funciones internas (nadie de la API las ejecuta):
--   installment_balances    lo pendiente por cuota. En F3 nada está pagado todavía;
--                           F4 la redefine con payment_allocations (único cambio).
--   loan_position_calc      estado del préstamo a una fecha (6.5). La mora vale 0:
--                           TODO F4 (6.11), con la cláusula ya copiada al préstamo.
--   loan_cap_problem        revisa el tope legal para ESTE préstamo (TEA y TEA + mora).
--   disbursement_plan       todo lo que el desembolso valida y calcula; la vista previa
--                           y la escritura usan la misma función.
--
-- Requiere 0028–0037. Se aplica a mano en el SQL Editor. Idempotente.

-- Los préstamos referencian a clientes y planes por (org_id, id).
create unique index if not exists uq_lending_clients_org_id on lending.clients (org_id, id);
create unique index if not exists uq_lending_plans_org_id on lending.loan_plans (org_id, id);

-- ---------------------------------------------------------------------------
-- Tablas
-- ---------------------------------------------------------------------------

create table if not exists lending.loans (
  id                      uuid primary key default gen_random_uuid(),
  org_id                  uuid not null references lending.organizations(id) on delete restrict,
  code                    text not null,
  client_id               uuid not null,
  plan_id                 uuid not null,
  principal               numeric(14,2) not null check (principal > 0),
  method                  text not null check (method in ('french', 'german', 'flat')),
  frequency               text not null check (frequency in ('weekly', 'biweekly', 'semimonthly', 'monthly')),
  annual_rate             numeric(12,8) not null check (annual_rate >= 0 and annual_rate <= 10),
  term_count              int not null check (term_count > 0 and term_count <= 520),
  first_due_date          date not null,
  origination_fee_pct     numeric(7,4) not null default 0 check (origination_fee_pct >= 0 and origination_fee_pct <= 100),
  origination_fee_mode    text not null default 'deducted' check (origination_fee_mode in ('deducted', 'financed', 'upfront')),
  origination_fee         numeric(14,2) not null default 0 check (origination_fee >= 0),
  effective_annual_rate   numeric(12,8) not null,                       -- TEA calculada al crear
  segment                 text not null check (segment in ('consumo', 'microcredito', 'empresa', 'vivienda', 'otro')),
  legal_cap_id            uuid,                                         -- copia informativa, sin FK (ver cabecera)
  legal_cap_rate          numeric(12,8) not null,                       -- tope vigente al crear (copia)
  legal_cap_on            date not null,                                -- fecha con la que se buscó el tope
  late_interest_annual    numeric(12,8) not null default 0 check (late_interest_annual >= 0 and late_interest_annual <= 10),
  grace_days              int not null default 3 check (grace_days between 0 and 30),   -- cláusula de mora del contrato
  status                  text not null default 'draft'
                            check (status in ('draft', 'pending_approval', 'approved', 'active', 'paid_off', 'written_off', 'cancelled')),
  purpose                 text check (purpose is null or char_length(purpose) <= 300),
  collateral              text check (collateral is null or char_length(collateral) <= 500),
  co_signer               jsonb check (co_signer is null or jsonb_typeof(co_signer) = 'object'),
  submitted_by            uuid,
  submitted_at            timestamptz,
  approved_by             uuid,
  approved_at             timestamptz,
  approval_reason         text check (approval_reason is null or char_length(approval_reason) <= 500),
  self_approved           boolean not null default false,
  cancel_kind             text check (cancel_kind is null or cancel_kind in ('rejected', 'cancelled')),
  closed_reason           text check (closed_reason is null or char_length(closed_reason) <= 500),
  cancelled_by            uuid,
  cancelled_at            timestamptz,
  disbursed_by            uuid,
  disbursed_on            date,
  disbursement_entry_id   uuid,
  disbursement_method     text check (disbursement_method is null or disbursement_method in ('cash', 'transfer', 'deposit', 'other')),
  disbursement_reference  text check (disbursement_reference is null or char_length(disbursement_reference) <= 120),
  closed_on               date,
  created_at              timestamptz not null default now(),
  created_by              uuid,
  updated_at              timestamptz not null default now(),
  updated_by              uuid,
  unique (org_id, id),
  unique (org_id, code),
  foreign key (org_id, client_id) references lending.clients (org_id, id) on delete restrict,
  foreign key (org_id, plan_id) references lending.loan_plans (org_id, id) on delete restrict,
  foreign key (org_id, disbursement_entry_id) references lending.journal_entries (org_id, id) on delete restrict,
  constraint loans_disbursed_has_entry
    check (status not in ('active', 'paid_off', 'written_off')
           or (disbursed_on is not null and disbursement_entry_id is not null)),
  constraint loans_approved_has_approver
    check (status not in ('approved', 'active', 'paid_off', 'written_off') or approved_by is not null),
  constraint loans_cancelled_has_reason
    check (status <> 'cancelled' or (cancel_kind is not null and closed_reason is not null))
);
create index if not exists idx_lending_loans_org_status on lending.loans (org_id, status);
create index if not exists idx_lending_loans_client on lending.loans (org_id, client_id);
create index if not exists idx_lending_loans_plan on lending.loans (org_id, plan_id);

create table if not exists lending.loan_schedules (
  id                        uuid primary key default gen_random_uuid(),
  org_id                    uuid not null references lending.organizations(id) on delete restrict,
  loan_id                   uuid not null,
  version                   int not null check (version >= 1),
  reason                    text not null check (reason in ('original', 'prepayment_reduce_term', 'prepayment_reduce_installment', 'restructure')),
  starts_after_installment  int not null default 0 check (starts_after_installment >= 0),
  created_at                timestamptz not null default now(),
  created_by                uuid,
  unique (loan_id, version),
  unique (org_id, id),
  foreign key (org_id, loan_id) references lending.loans (org_id, id) on delete restrict
);

create table if not exists lending.loan_installments (
  id             uuid primary key default gen_random_uuid(),
  org_id         uuid not null references lending.organizations(id) on delete restrict,
  schedule_id    uuid not null,
  loan_id        uuid not null,
  number         int not null check (number >= 1),
  due_date       date not null,
  principal_due  numeric(14,2) not null check (principal_due >= 0),
  interest_due   numeric(14,2) not null check (interest_due >= 0),
  fee_due        numeric(14,2) not null default 0 check (fee_due >= 0),
  superseded     boolean not null default false,
  created_at     timestamptz not null default now(),
  created_by     uuid,
  unique (schedule_id, number),
  unique (org_id, id),
  foreign key (org_id, schedule_id) references lending.loan_schedules (org_id, id) on delete restrict,
  foreign key (org_id, loan_id) references lending.loans (org_id, id) on delete restrict
);
-- Solo una cuota vigente por número de cada préstamo.
create unique index if not exists uq_lending_installments_active
  on lending.loan_installments (loan_id, number) where not superseded;
create index if not exists idx_lending_installments_loan on lending.loan_installments (org_id, loan_id, number);
create index if not exists idx_lending_installments_due on lending.loan_installments (org_id, due_date) where not superseded;

-- Llave foránea pendiente de F2: las líneas del libro etiquetadas con un préstamo
-- apuntan a un préstamo real de la misma organización (null = sin etiqueta).
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'fk_lending_lines_loan') then
    alter table lending.journal_lines
      add constraint fk_lending_lines_loan
      foreign key (org_id, loan_id) references lending.loans (org_id, id) on delete restrict;
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Guardas: términos inmutables, estados válidos, solo anexado
-- ---------------------------------------------------------------------------

create or replace function lending.guard_loan()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_mutable text[] := array[
    'status', 'submitted_by', 'submitted_at', 'approved_by', 'approved_at', 'approval_reason', 'self_approved',
    'cancel_kind', 'closed_reason', 'cancelled_by', 'cancelled_at', 'disbursed_by', 'disbursed_on',
    'disbursement_entry_id', 'disbursement_method', 'disbursement_reference', 'closed_on',
    'updated_at', 'updated_by'];
begin
  if tg_op = 'DELETE' then
    perform lending.fail('LND012', 'Un préstamo no se borra: cancélalo con su motivo.');
  end if;

  if (to_jsonb(new) - v_mutable) is distinct from (to_jsonb(old) - v_mutable) then
    perform lending.fail('LND012', 'Los términos de un préstamo no se editan: cancela el borrador y crea otro.');
  end if;

  if new.status is distinct from old.status
     and (old.status, new.status) not in (
       ('draft', 'pending_approval'), ('draft', 'cancelled'),
       ('pending_approval', 'approved'), ('pending_approval', 'cancelled'),
       ('approved', 'active'), ('approved', 'cancelled'),
       ('active', 'paid_off'), ('active', 'written_off')) then
    perform lending.fail('LND006', format('Un préstamo %s no puede pasar a %s.', old.status, new.status));
  end if;
  return new;
end;
$$;

create or replace function lending.guard_installment()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'DELETE' then
    perform lending.fail('LND012', 'Las cuotas no se borran.');
  end if;
  if (to_jsonb(new) - 'superseded') is distinct from (to_jsonb(old) - 'superseded') then
    perform lending.fail('LND012', 'Las cuotas no se editan; una reprogramación crea un calendario nuevo.');
  end if;
  if old.superseded and not new.superseded then
    perform lending.fail('LND012', 'Una cuota reemplazada no vuelve a estar vigente.');
  end if;
  if new.superseded and not old.superseded
     and coalesce(current_setting('lending.reschedule', true), '') <> 'on' then
    perform lending.fail('LND012', 'Solo la reprogramación de un préstamo puede reemplazar cuotas.');
  end if;
  return new;
end;
$$;

do $$
declare
  t text;
begin
  foreach t in array array['loans', 'loan_schedules', 'loan_installments']
  loop
    execute format('drop trigger if exists trg_audit on lending.%I', t);
    execute format(
      'create trigger trg_audit after insert or update or delete on lending.%I for each row execute function lending.audit_trigger()',
      t
    );
  end loop;

  -- Calendarios: solo anexado.
  execute 'drop trigger if exists trg_immutable on lending.loan_schedules';
  execute 'create trigger trg_immutable before update or delete on lending.loan_schedules for each row execute function lending.forbid_mutation()';

  -- TRUNCATE prohibido en las tres.
  foreach t in array array['loans', 'loan_schedules', 'loan_installments']
  loop
    execute format('drop trigger if exists trg_immutable_truncate on lending.%I', t);
    execute format(
      'create trigger trg_immutable_truncate before truncate on lending.%I for each statement execute function lending.forbid_mutation()',
      t
    );
  end loop;
end;
$$;

drop trigger if exists trg_guard on lending.loans;
create trigger trg_guard before update or delete on lending.loans
  for each row execute function lending.guard_loan();
drop trigger if exists trg_guard on lending.loan_installments;
create trigger trg_guard before update or delete on lending.loan_installments
  for each row execute function lending.guard_installment();

-- ---------------------------------------------------------------------------
-- RLS: lectura para cualquier miembro de la organización (matriz 7.1: todos
-- los roles ven préstamos). Escribir solo con las RPC de lending_api.
-- ---------------------------------------------------------------------------
alter table lending.loans             enable row level security;
alter table lending.loan_schedules    enable row level security;
alter table lending.loan_installments enable row level security;

do $$
declare
  t text;
begin
  foreach t in array array['loans', 'loan_schedules', 'loan_installments']
  loop
    execute format('drop policy if exists %I on lending.%I', t || '_select', t);
    execute format(
      'create policy %I on lending.%I for select to authenticated using (org_id in (select lending.my_org_ids()))',
      t || '_select', t
    );
  end loop;
end;
$$;

revoke all on lending.loans, lending.loan_schedules, lending.loan_installments from public, anon, authenticated;
grant select on lending.loans, lending.loan_schedules, lending.loan_installments to authenticated;

-- ---------------------------------------------------------------------------
-- Lo pendiente por cuota (interno)
-- ---------------------------------------------------------------------------
-- Una fila por cuota VIGENTE (no reemplazada) del préstamo. En F3 todavía no hay
-- pagos, así que lo pagado es 0.
-- TODO F4: reemplazar las columnas *_paid por la suma de payment_allocations
-- (componentes principal / interest / fee de cada cuota, con signo para reversas).
-- Es el ÚNICO lugar que cambia: loan_position_calc y las vistas leen de aquí.
create or replace function lending.installment_balances(p_loan uuid)
returns table (
  installment_id  uuid,
  number          int,
  due_date        date,
  principal_due   numeric,
  interest_due    numeric,
  fee_due         numeric,
  principal_paid  numeric,
  interest_paid   numeric,
  fee_paid        numeric
)
language sql
stable
security definer
set search_path = ''
as $$
  select i.id, i.number, i.due_date, i.principal_due, i.interest_due, i.fee_due,
         0::numeric, 0::numeric, 0::numeric   -- TODO F4: payment_allocations
  from lending.loan_installments i
  where i.loan_id = p_loan and not i.superseded
  order by i.number;
$$;

-- ---------------------------------------------------------------------------
-- Posición del préstamo a una fecha (6.5)
-- ---------------------------------------------------------------------------
-- Importes como texto con 2 decimales. Vencida = su fecha ya pasó (due_date < as_of);
-- una cuota que vence hoy cuenta como exigible (interés y comisión) pero no atrasada.
-- penalty_due = 0: la mora (6.11) se construye en F4; la cláusula (tasa y gracia) ya
-- está copiada en el préstamo y se informa en `late_clause`.
create or replace function lending.loan_position_calc(p_loan uuid, p_as_of date)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_loan lending.loans;
  v_live boolean;
  v_out numeric := 0;
  v_int_due numeric := 0;
  v_fee_due numeric := 0;
  v_ov_count int := 0;
  v_ov_principal numeric := 0;
  v_ov_interest numeric := 0;
  v_ov_fee numeric := 0;
  v_oldest date;
  v_dpd int := 0;
  v_next jsonb := null;
  v_cur record;
  v_prev_due date;
  v_start date;
  v_accrued numeric := 0;
  v_penalty numeric := 0;           -- TODO F4 (6.11): mora sobre capital vencido
  v_late_on boolean;
  v_enabled boolean;
  r record;
begin
  select * into v_loan from lending.loans l where l.id = p_loan;
  if not found then
    perform lending.fail('LND006', 'El préstamo no existe.');
  end if;
  v_live := v_loan.status in ('active', 'paid_off', 'written_off');

  if v_live then
    for r in select * from lending.installment_balances(p_loan) loop
      declare
        pu numeric := r.principal_due - r.principal_paid;
        iu numeric := r.interest_due - r.interest_paid;
        fu numeric := r.fee_due - r.fee_paid;
      begin
        v_out := v_out + pu;
        if r.due_date <= p_as_of then
          v_int_due := v_int_due + iu;
          v_fee_due := v_fee_due + fu;
        end if;
        if r.due_date < p_as_of and (pu + iu + fu) > 0 then
          v_ov_count := v_ov_count + 1;
          v_ov_principal := v_ov_principal + pu;
          v_ov_interest := v_ov_interest + iu;
          v_ov_fee := v_ov_fee + fu;
          if v_oldest is null or r.due_date < v_oldest then v_oldest := r.due_date; end if;
        end if;
        if v_next is null and (pu + iu + fu) > 0 then
          v_next := jsonb_build_object(
            'number', r.number,
            'due_date', r.due_date,
            'amount', round(pu + iu + fu, 2)::text,
            'principal', round(pu, 2)::text,
            'interest', round(iu, 2)::text,
            'fee', round(fu, 2)::text,
            'overdue', r.due_date < p_as_of,
            'days_until_due', r.due_date - p_as_of);
        end if;
      end;
    end loop;
    if v_oldest is not null then v_dpd := p_as_of - v_oldest; end if;

    -- Interés del período en curso: la primera cuota impaga que vence DESPUÉS de
    -- as_of, prorrateada por días reales desde la cuota anterior (o el desembolso).
    select b.number, b.due_date, b.interest_due, b.interest_paid
      into v_cur
    from lending.installment_balances(p_loan) b
    where b.due_date > p_as_of
      and (b.principal_due - b.principal_paid + b.interest_due - b.interest_paid + b.fee_due - b.fee_paid) > 0
    order by b.number
    limit 1;
    if found then
      select max(b.due_date) into v_prev_due from lending.installment_balances(p_loan) b where b.number < v_cur.number;
      v_start := coalesce(v_prev_due, v_loan.disbursed_on);
      if v_start is not null and p_as_of > v_start and v_cur.due_date > v_start then
        v_accrued := greatest(0, round(v_cur.interest_due * (p_as_of - v_start) / (v_cur.due_date - v_start), 2) - v_cur.interest_paid);
      end if;
    end if;
  end if;

  select coalesce((o.settings ->> 'late_interest_enabled')::boolean, false) into v_enabled
  from lending.organizations o where o.id = v_loan.org_id;
  v_late_on := v_loan.late_interest_annual > 0;

  return jsonb_build_object(
    'loan_id', v_loan.id,
    'code', v_loan.code,
    'status', v_loan.status,
    'as_of', p_as_of,
    'principal_outstanding', round(v_out, 2)::text,
    'interest_due_unpaid', round(v_int_due, 2)::text,
    'fees_due_unpaid', round(v_fee_due, 2)::text,
    'penalty_due', round(v_penalty, 2)::text,
    'installments_overdue', v_ov_count,
    'overdue_principal', round(v_ov_principal, 2)::text,
    'overdue_interest', round(v_ov_interest, 2)::text,
    'overdue_fees', round(v_ov_fee, 2)::text,
    'overdue_total', round(v_ov_principal + v_ov_interest + v_ov_fee, 2)::text,
    'days_past_due', v_dpd,
    'next_installment', v_next,
    'accrued_interest_current_period', round(v_accrued, 2)::text,
    'payoff_amount', round(v_out + v_int_due + v_fee_due + v_penalty + v_accrued, 2)::text,
    'late_clause', jsonb_build_object(
      'late_interest_annual', v_loan.late_interest_annual::text,
      'grace_days', v_loan.grace_days,
      'in_contract', v_late_on,
      'org_switch_on', v_enabled,
      'charged', false)   -- TODO F4: true si in_contract y el interruptor está encendido
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- Tope legal para ESTE préstamo (6.4 y 6.11)
-- ---------------------------------------------------------------------------
-- La guarda del plan (validate_plan_cap) muestrea montos y plazos; como la TEA flat
-- no es monótona, aquí se vuelve a verificar con el monto y plazo reales: debe haber
-- un tope vigente en la fecha dada para el segmento, y tanto la TEA como la TEA más
-- la sobretasa moratoria deben quedar dentro. No lanza: devuelve el problema.
create or replace function lending.loan_cap_problem(
  p_org      uuid,
  p_segment  text,
  p_tea      numeric,
  p_late     numeric,
  p_as_of    date,
  out cap_id          uuid,
  out cap_rate        numeric,
  out problem_code    text,
  out problem         text
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_cap lending.legal_rate_caps;
begin
  v_cap := lending.current_cap(p_org, p_segment, p_as_of);
  if v_cap.id is null then
    problem_code := 'LND010';
    problem := format('No hay un tope legal vigente para el segmento "%s" el %s. Carga la tasa máxima del BCR primero.', p_segment, p_as_of);
    return;
  end if;
  cap_id := v_cap.id;
  cap_rate := v_cap.max_effective_annual_rate;
  if p_tea is null then
    problem_code := 'LND006';
    problem := 'No se pudo calcular la TEA de este préstamo.';
  elsif p_tea > v_cap.max_effective_annual_rate then
    problem_code := 'LND010';
    problem := format('La TEA de este préstamo (%s %%) supera el tope legal vigente (%s %%). Prueba con otro monto o plazo.',
      round(p_tea * 100, 2), round(v_cap.max_effective_annual_rate * 100, 2));
  elsif p_tea + coalesce(p_late, 0) > v_cap.max_effective_annual_rate then
    problem_code := 'LND010';
    problem := format('La TEA de este préstamo (%s %%) más la sobretasa moratoria (%s %%) supera el tope legal vigente (%s %%).',
      round(p_tea * 100, 2), round(coalesce(p_late, 0) * 100, 2), round(v_cap.max_effective_annual_rate * 100, 2));
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Desembolso: validaciones y cálculo (interno; vista previa y escritura comparten)
-- ---------------------------------------------------------------------------
-- Comisión descontada (5.2): debe 1200 por el principal; haber 1100 por lo entregado
-- (principal − comisión) y haber 4200 por la comisión. Con comisión 0 el modo da igual.
-- Las comisiones 'financed' y 'upfront' no tienen asiento definido en el plan: se
-- rechazan (LND006) hasta que se decida su tratamiento contable.
-- No lanza: devuelve ok / problem_code / problem y los importes. Con
-- p_check_cash = false omite la guarda de caja (solicitud de aprobación).
create or replace function lending.disbursement_plan(
  p_loan        lending.loans,
  p_date        date,
  p_check_cash  boolean default true
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_org uuid := p_loan.org_id;
  v_today date := lending.org_today(p_loan.org_id);
  v_closed date;
  v_status text;
  v_client_status text;
  v_fee numeric := p_loan.origination_fee;
  v_cash_out numeric;
  v_cash_before numeric;
  v_min numeric;
  v_code text;
  v_problem text;
  v_cap record;
begin
  v_cash_out := p_loan.principal - case when v_fee > 0 then v_fee else 0 end;

  select o.closed_through into v_closed from lending.organizations o where o.id = v_org;
  select c.status into v_client_status from lending.clients c where c.id = p_loan.client_id;

  if p_loan.status <> 'approved' then
    v_code := 'LND006';
    v_problem := format('Solo se desembolsan préstamos aprobados (este está %s).', p_loan.status);
  elsif v_client_status is distinct from 'active' then
    v_code := 'LND006';
    v_problem := 'El cliente está bloqueado o archivado: no se le puede desembolsar.';
  elsif v_fee > 0 and p_loan.origination_fee_mode <> 'deducted' then
    v_code := 'LND006';
    v_problem := 'Todavía no se desembolsan préstamos con comisión financiada o pagada al inicio: usa un plan con comisión descontada o sin comisión.';
  elsif p_date is null then
    v_code := 'LND006';
    v_problem := 'La fecha del desembolso es obligatoria.';
  elsif v_closed is not null and p_date <= v_closed then
    v_code := 'LND011';
    v_problem := format('La fecha %s cae en un período cerrado (hasta el %s).', p_date, v_closed);
  elsif p_date > v_today then
    v_code := 'LND006';
    v_problem := 'La fecha del desembolso no puede ser futura.';
  elsif p_date < (v_today - interval '1 year')::date then
    v_code := 'LND006';
    v_problem := 'La fecha del desembolso debe estar dentro del último año.';
  elsif p_loan.first_due_date <= p_date then
    v_code := 'LND006';
    v_problem := format('La primera cuota vence el %s, que no es posterior al desembolso (%s). Crea el préstamo con otra fecha de primera cuota.',
      p_loan.first_due_date, p_date);
  else
    -- Desembolsar es un préstamo nuevo: el tope vigente ese día debe seguir cumpliéndose.
    select * into v_cap from lending.loan_cap_problem(v_org, p_loan.segment, p_loan.effective_annual_rate, p_loan.late_interest_annual, p_date);
    if v_cap.problem is not null then
      v_code := v_cap.problem_code;
      v_problem := v_cap.problem;
    end if;
  end if;

  v_cash_before := lending.balance_as_of(v_org, '1100', null, p_date, 1);
  if v_problem is null and p_check_cash then
    v_min := lending.min_balance(v_org, '1100', null, p_date, 1, p_date, -v_cash_out);
    if v_min < 0 then
      v_code := 'LND001';
      v_problem := format('Saldo de caja insuficiente: faltan $%s para desembolsar.', to_char(abs(v_min), 'FM999999999990.00'));
    end if;
  end if;

  return jsonb_build_object(
    'ok', v_problem is null,
    'problem_code', v_code,
    'problem', v_problem,
    'loan_id', p_loan.id,
    'code', p_loan.code,
    'disbursed_on', p_date,
    'principal', p_loan.principal::text,
    'fee', v_fee::text,
    'cash_out', round(v_cash_out, 2)::text,
    'cash_before', round(v_cash_before, 2)::text,
    'cash_after', round(v_cash_before - v_cash_out, 2)::text,
    'first_due_date', p_loan.first_due_date,
    'lines', jsonb_build_array(
      jsonb_build_object('account', '1200', 'name', 'Cartera de préstamos (capital)', 'debit', p_loan.principal::text, 'credit', '0.00'),
      jsonb_build_object('account', '1100', 'name', 'Caja y bancos', 'debit', '0.00', 'credit', round(v_cash_out, 2)::text)
    ) || case when v_fee > 0
              then jsonb_build_array(jsonb_build_object('account', '4200', 'name', 'Ingreso por comisiones', 'debit', '0.00', 'credit', v_fee::text))
              else '[]'::jsonb end
  );
end;
$$;

revoke all on function
  lending.guard_loan(),
  lending.guard_installment(),
  lending.installment_balances(uuid),
  lending.loan_position_calc(uuid, date),
  lending.loan_cap_problem(uuid, text, numeric, numeric, date),
  lending.disbursement_plan(lending.loans, date, boolean)
  from public, anon, authenticated;


-- =============================================================================
-- 0039_lending_api_loans.sql
-- =============================================================================
-- Kipo Créditos — F3: API de préstamos y desembolso
-- (docs/creditos/PLAN.md, secciones 5.2, 6.5, 7 y 8).
--
-- Vistas de lectura (security_invoker; la RLS de 0038 deja leer a cualquier miembro):
--   v_loans         préstamos con cliente, plan, saldo de capital, días de atraso y
--                   próxima cuota (hoy en la zona horaria de la organización)
--   v_loan_detail   ficha completa de un préstamo (términos copiados, tope legal,
--                   quién lo creó, aprobó y desembolsó, asiento del desembolso)
--   v_installments  cuotas con su estado (paid / overdue / due_soon / pending /
--                   scheduled / superseded) y días de atraso
--   v_approvals     aprobaciones (doble control) con el préstamo asociado; solo
--                   owner / admin / auditor
--
-- RPC de escritura (security definer, search_path vacío, llave de idempotencia, rol
-- + aal2 + organización activa ANTES de tocar nada):
--   create_loan                        owner / admin / officer   → borrador
--   submit_loan                        owner / admin / officer   → pending_approval
--   approve_loan                       owner / admin             → approved
--   reject_loan                        owner / admin  (motivo)   → cancelled (rechazado)
--   cancel_loan                        owner / admin; officer solo sus borradores o
--                                      pendientes (motivo)       → cancelled
--   disburse_loan                      owner / admin             → active + asiento
--   decide_approval                    owner / admin             (solo 'disburse' en F3)
-- RPC de lectura (sin efectos): preview_disbursement (owner / admin),
--   loan_position y portfolio_summary (cualquier miembro).
--
-- "Crear y aprobar" en una sola pantalla = create_loan + approve_loan (dos RPC, dos
-- eventos de bitácora): approve_loan acepta un borrador y lo envía implícitamente.
--
-- Doble control (7.2): apagado → quien creó puede aprobar (se registra
-- self_approved = true). Encendido → quien aprueba debe ser otra persona que quien
-- solicitó (LND016), y un desembolso desde el umbral (`dual_control_threshold`) pasa
-- por `approvals`: disburse_loan crea la solicitud y otra persona la decide con
-- decide_approval; luego se vuelve a llamar a disburse_loan. Con doble control
-- apagado, un desembolso desde el umbral exige motivo y queda como auto-aprobado.
--
-- Códigos: LND001 caja insuficiente, LND006 datos o estado inválidos, LND010 tope
-- legal, LND011 período cerrado, LND016 (nuevo) doble control: debe decidir otra persona.
--
-- Requiere 0028–0038. Idempotente.

-- ---------------------------------------------------------------------------
-- Auxiliar interno: ¿qué exige el desembolso de este préstamo?
-- ---------------------------------------------------------------------------
create or replace function lending.disbursement_gate(
  p_loan             lending.loans,
  out dual           boolean,
  out big            boolean,
  out threshold      numeric,
  out approval_id    uuid,
  out approval_status text
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_settings jsonb;
begin
  select o.settings into v_settings from lending.organizations o where o.id = p_loan.org_id;
  dual := coalesce((v_settings ->> 'dual_control')::boolean, false);
  threshold := coalesce(nullif(v_settings ->> 'dual_control_threshold', '')::numeric, 1000);
  big := p_loan.principal >= threshold;
  -- Una aprobación 'approved' pesa más que una 'pending'.
  select a.id, a.status
    into approval_id, approval_status
  from lending.approvals a
  where a.org_id = p_loan.org_id and a.action = 'disburse' and a.target_id = p_loan.id
    and a.status in ('approved', 'pending')
  order by (a.status = 'approved') desc, a.created_at desc
  limit 1;
end;
$$;

-- ---------------------------------------------------------------------------
-- Vistas
-- ---------------------------------------------------------------------------

-- TODO F4: lo "pendiente" de una cuota será principal/interés/comisión menos
-- payment_allocations; hoy nada está pagado (ver lending.installment_balances).
create or replace view lending_api.v_loans
with (security_invoker = true) as
select
  l.id,
  l.org_id,
  l.code,
  l.client_id,
  c.code as client_code,
  c.full_name as client_name,
  l.plan_id,
  p.name as plan_name,
  l.principal,
  l.method,
  l.frequency,
  l.annual_rate,
  l.term_count,
  l.first_due_date,
  l.origination_fee,
  l.origination_fee_mode,
  l.effective_annual_rate,
  l.segment,
  l.legal_cap_rate,
  l.late_interest_annual,
  l.grace_days,
  l.status,
  l.cancel_kind,
  l.disbursed_on,
  l.created_at,
  l.created_by,
  (select mb.display_name from lending.members mb where mb.org_id = l.org_id and mb.auth_user_id = l.created_by) as created_by_name,
  (case when l.status = 'active' then coalesce(b.principal_outstanding, 0) else 0 end)::numeric(14,2) as principal_outstanding,
  (case when l.status = 'active' then coalesce(b.overdue_count, 0) else 0 end)::int as installments_overdue,
  (case when l.status = 'active' then coalesce(b.days_past_due, 0) else 0 end)::int as days_past_due,
  (case when l.status = 'active' then b.next_due_date end) as next_due_date,
  (case when l.status = 'active' then b.next_amount end)::numeric(14,2) as next_amount
from lending.loans l
join lending.clients c on c.id = l.client_id
left join lending.loan_plans p on p.id = l.plan_id
join lending.organizations o on o.id = l.org_id
left join lateral (
  select
    sum(x.principal_due) as principal_outstanding,
    count(*) filter (where x.due_date < x.today) as overdue_count,
    greatest(0, max(x.today) - min(x.due_date) filter (where x.due_date < x.today)) as days_past_due,
    min(x.due_date) as next_due_date,
    (array_agg(x.principal_due + x.interest_due + x.fee_due order by x.number))[1] as next_amount
  from (
    select i.number, i.due_date, i.principal_due, i.interest_due, i.fee_due,
           (now() at time zone o.timezone)::date as today
    from lending.loan_installments i
    where i.loan_id = l.id and not i.superseded
  ) x
) b on true;

create or replace view lending_api.v_loan_detail
with (security_invoker = true) as
select
  l.id,
  l.org_id,
  l.code,
  l.client_id,
  c.code as client_code,
  c.full_name as client_name,
  c.doc_type as client_doc_type,
  c.doc_masked as client_doc_masked,
  c.phone as client_phone,
  l.plan_id,
  p.name as plan_name,
  l.principal,
  l.method,
  l.frequency,
  l.annual_rate,
  l.term_count,
  l.first_due_date,
  l.origination_fee_pct,
  l.origination_fee_mode,
  l.origination_fee,
  l.effective_annual_rate,
  l.segment,
  l.legal_cap_id,
  l.legal_cap_rate,
  l.legal_cap_on,
  l.late_interest_annual,
  l.grace_days,
  l.status,
  l.cancel_kind,
  l.closed_reason,
  l.purpose,
  l.collateral,
  l.co_signer,
  l.submitted_by,
  l.submitted_at,
  l.approved_by,
  l.approved_at,
  l.approval_reason,
  l.self_approved,
  l.cancelled_by,
  l.cancelled_at,
  l.disbursed_by,
  l.disbursed_on,
  l.disbursement_method,
  l.disbursement_reference,
  l.disbursement_entry_id,
  l.closed_on,
  l.created_at,
  l.created_by,
  l.updated_at,
  o.currency,
  (select mb.display_name from lending.members mb where mb.org_id = l.org_id and mb.auth_user_id = l.created_by) as created_by_name,
  (select mb.display_name from lending.members mb where mb.org_id = l.org_id and mb.auth_user_id = l.submitted_by) as submitted_by_name,
  (select mb.display_name from lending.members mb where mb.org_id = l.org_id and mb.auth_user_id = l.approved_by) as approved_by_name,
  (select mb.display_name from lending.members mb where mb.org_id = l.org_id and mb.auth_user_id = l.disbursed_by) as disbursed_by_name,
  (select mb.display_name from lending.members mb where mb.org_id = l.org_id and mb.auth_user_id = l.cancelled_by) as cancelled_by_name,
  (select e.number from lending.journal_entries e where e.id = l.disbursement_entry_id) as disbursement_entry_number,
  (select a.id from lending.approvals a
    where a.org_id = l.org_id and a.action = 'disburse' and a.target_id = l.id and a.status = 'pending'
    order by a.created_at desc limit 1) as pending_approval_id,
  exists (select 1 from lending.approvals a
    where a.org_id = l.org_id and a.action = 'disburse' and a.target_id = l.id and a.status = 'approved') as disbursement_approved
from lending.loans l
join lending.clients c on c.id = l.client_id
left join lending.loan_plans p on p.id = l.plan_id
join lending.organizations o on o.id = l.org_id;

create or replace view lending_api.v_installments
with (security_invoker = true) as
select
  x.id,
  x.org_id,
  x.loan_id,
  x.loan_code,
  x.schedule_id,
  x.schedule_version,
  x.number,
  x.due_date,
  x.principal_due,
  x.interest_due,
  x.fee_due,
  x.total_due,
  x.principal_paid,
  x.interest_paid,
  x.fee_paid,
  x.balance_due,
  x.superseded,
  (case
     when x.superseded then 'superseded'
     when x.loan_status not in ('active', 'paid_off', 'written_off') then 'scheduled'
     when x.balance_due = 0 then 'paid'
     when x.due_date < x.today then 'overdue'
     when x.due_date <= x.today + 3 then 'due_soon'
     else 'pending'
   end) as status,
  (case
     when not x.superseded and x.loan_status = 'active' and x.balance_due > 0 and x.due_date < x.today
       then x.today - x.due_date
     else 0
   end)::int as days_past_due
from (
  select
    i.id, i.org_id, i.loan_id, l.code as loan_code, l.status as loan_status,
    i.schedule_id, s.version as schedule_version, i.number, i.due_date,
    i.principal_due, i.interest_due, i.fee_due,
    (i.principal_due + i.interest_due + i.fee_due)::numeric(14,2) as total_due,
    -- TODO F4: lo pagado sale de payment_allocations.
    0::numeric(14,2) as principal_paid,
    0::numeric(14,2) as interest_paid,
    0::numeric(14,2) as fee_paid,
    (i.principal_due + i.interest_due + i.fee_due)::numeric(14,2) as balance_due,
    i.superseded,
    (now() at time zone o.timezone)::date as today
  from lending.loan_installments i
  join lending.loans l on l.id = i.loan_id
  join lending.loan_schedules s on s.id = i.schedule_id
  join lending.organizations o on o.id = i.org_id
) x;

create or replace view lending_api.v_approvals
with (security_invoker = true) as
select
  a.id,
  a.org_id,
  a.action,
  a.target_id,
  a.status,
  a.payload,
  a.requested_by,
  (select mb.display_name from lending.members mb where mb.org_id = a.org_id and mb.auth_user_id = a.requested_by) as requested_by_name,
  a.decided_by,
  (select mb.display_name from lending.members mb where mb.org_id = a.org_id and mb.auth_user_id = a.decided_by) as decided_by_name,
  a.decided_at,
  a.reason,
  a.created_at,
  l.code as loan_code,
  l.principal as loan_principal,
  c.full_name as client_name
from lending.approvals a
left join lending.loans l on a.action = 'disburse' and l.id = a.target_id
left join lending.clients c on c.id = l.client_id
where lending.has_role(a.org_id, array['owner', 'admin', 'auditor']);

revoke all on lending_api.v_loans, lending_api.v_loan_detail, lending_api.v_installments, lending_api.v_approvals
  from public, anon, authenticated;
grant select on lending_api.v_loans, lending_api.v_loan_detail, lending_api.v_installments, lending_api.v_approvals
  to authenticated;

-- ---------------------------------------------------------------------------
-- create_loan
-- ---------------------------------------------------------------------------
-- p_terms: {"principal": "1000.00", "term_count": 6, "first_due_date": "2025-02-01",
--           "purpose": "...", "collateral": "...", "co_signer": {name, phone, relationship, address}}.
-- Todo lo demás (método, frecuencia, tasa, comisión, mora, segmento) se COPIA del
-- plan. El calendario y la TEA salen de las mismas funciones que preview_schedule,
-- así que el calendario guardado es idéntico al simulado. El tope legal se revisa
-- aquí con el monto y plazo reales (la TEA flat no es monótona) contra el tope
-- vigente HOY para el segmento del plan, y queda copiado en el préstamo.
create or replace function lending_api.create_loan(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_client_id         uuid,
  p_plan_id           uuid,
  p_terms             jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_key text;
  v_client lending.clients;
  v_plan lending.loan_plans;
  v_today date;
  v_principal numeric;
  v_term int;
  v_first date;
  v_purpose text;
  v_collateral text;
  v_cosigner jsonb := null;
  v_cs_key text;
  v_calc jsonb;
  v_tea numeric;
  v_fee numeric;
  v_cap record;
  v_grace int;
  v_n bigint;
  v_code text;
  v_id uuid := gen_random_uuid();
  v_sched uuid := gen_random_uuid();
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin', 'officer']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'create_loan');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  if p_terms is null or jsonb_typeof(p_terms) <> 'object' then
    perform lending.fail('LND006', 'Faltan las condiciones del préstamo.');
  end if;
  for v_key in select jsonb_object_keys(p_terms) loop
    if v_key <> all (array['principal', 'term_count', 'first_due_date', 'purpose', 'collateral', 'co_signer']) then
      perform lending.fail('LND006', format('Campo desconocido en las condiciones: %s (los términos financieros salen del plan).', v_key));
    end if;
  end loop;

  v_today := lending.org_today(p_org_id);
  v_principal := lending.json_num(p_terms, 'principal', 'El monto', 0.01, 10000000, 2);
  v_term := lending.json_num(p_terms, 'term_count', 'El plazo', 1, 520, 0)::int;
  v_first := lending.json_date(p_terms, 'first_due_date', 'La fecha de la primera cuota');
  if v_principal is null then perform lending.fail('LND006', 'El monto es obligatorio.'); end if;
  if v_term is null then perform lending.fail('LND006', 'El plazo es obligatorio.'); end if;
  if v_first is null then perform lending.fail('LND006', 'La fecha de la primera cuota es obligatoria.'); end if;
  v_purpose := lending.json_text(p_terms, 'purpose', 'El destino del crédito', 1, 300);
  v_collateral := lending.json_text(p_terms, 'collateral', 'La garantía', 1, 500);

  if p_terms ? 'co_signer' and jsonb_typeof(p_terms -> 'co_signer') <> 'null' then
    if jsonb_typeof(p_terms -> 'co_signer') <> 'object' then
      perform lending.fail('LND006', 'Los datos del codeudor no son válidos.');
    end if;
    for v_cs_key in select jsonb_object_keys(p_terms -> 'co_signer') loop
      if v_cs_key <> all (array['name', 'phone', 'relationship', 'address']) then
        perform lending.fail('LND006', format('Campo desconocido en el codeudor: %s.', v_cs_key));
      end if;
    end loop;
    v_cosigner := jsonb_strip_nulls(jsonb_build_object(
      'name', lending.json_text(p_terms -> 'co_signer', 'name', 'El nombre del codeudor', 2, 160, true),
      'phone', lending.json_text(p_terms -> 'co_signer', 'phone', 'El teléfono del codeudor', 6, 30),
      'relationship', lending.json_text(p_terms -> 'co_signer', 'relationship', 'El parentesco del codeudor', 2, 60),
      'address', lending.json_text(p_terms -> 'co_signer', 'address', 'La dirección del codeudor', 2, 300)));
  end if;

  select * into v_client from lending.clients c where c.id = p_client_id and c.org_id = p_org_id;
  if not found then
    perform lending.fail('LND006', 'El cliente no existe en esta organización.');
  end if;
  if v_client.status <> 'active' then
    perform lending.fail('LND006', 'El cliente está bloqueado o archivado: no se le puede crear un préstamo.');
  end if;

  select * into v_plan from lending.loan_plans p where p.id = p_plan_id and p.org_id = p_org_id;
  if not found then
    perform lending.fail('LND006', 'El plan de pago no existe en esta organización.');
  end if;
  if not v_plan.active then
    perform lending.fail('LND006', 'El plan de pago está inactivo.');
  end if;

  -- Límites del plan
  if v_principal < v_plan.min_amount or v_principal > v_plan.max_amount then
    perform lending.fail('LND006', format('El monto de este plan va de $%s a $%s.', v_plan.min_amount, v_plan.max_amount));
  end if;
  if v_term < v_plan.min_term or v_term > v_plan.max_term then
    perform lending.fail('LND006', format('El plazo de este plan va de %s a %s cuotas.', v_plan.min_term, v_plan.max_term));
  end if;
  if v_first < v_today - 366 or v_first > v_today + 366 then
    perform lending.fail('LND006', 'La fecha de la primera cuota debe estar dentro de un año de hoy.');
  end if;

  -- Misma función que preview_schedule: el calendario guardado = el simulado.
  v_calc := lending.loan_terms_calc(v_plan.method, v_plan.frequency, v_principal, v_plan.annual_rate, v_term, v_first,
                                    v_plan.origination_fee_pct, v_plan.origination_fee_mode);
  v_tea := (v_calc ->> 'effective_annual_rate')::numeric;
  v_fee := (v_calc ->> 'fee')::numeric;

  if v_fee > 0 and v_plan.origination_fee_mode <> 'deducted' then
    perform lending.fail('LND006', 'Todavía no se desembolsan préstamos con comisión financiada o pagada al inicio: usa un plan con comisión descontada o sin comisión.');
  end if;

  -- Tope legal para ESTE préstamo (TEA y TEA + sobretasa moratoria), vigente hoy.
  select * into v_cap from lending.loan_cap_problem(p_org_id, v_plan.segment, v_tea, v_plan.late_interest_annual, v_today);
  if v_cap.problem is not null then
    perform lending.fail(v_cap.problem_code, v_cap.problem);
  end if;

  v_grace := coalesce(v_plan.grace_days,
    (select (o.settings ->> 'grace_days')::int from lending.organizations o where o.id = p_org_id), 3);

  update lending.counters set next = next + 1
   where org_id = p_org_id and kind = 'loan'
  returning next - 1 into v_n;
  if v_n is null then
    perform lending.fail('LND007', 'La organización no tiene contador de préstamos.');
  end if;
  v_code := 'PR-' || lpad(v_n::text, 6, '0');

  insert into lending.loans (
    id, org_id, code, client_id, plan_id, principal, method, frequency, annual_rate, term_count, first_due_date,
    origination_fee_pct, origination_fee_mode, origination_fee, effective_annual_rate, segment,
    legal_cap_id, legal_cap_rate, legal_cap_on, late_interest_annual, grace_days, status,
    purpose, collateral, co_signer, created_by, updated_by
  ) values (
    v_id, p_org_id, v_code, v_client.id, v_plan.id, v_principal, v_plan.method, v_plan.frequency, v_plan.annual_rate, v_term, v_first,
    v_plan.origination_fee_pct, v_plan.origination_fee_mode, v_fee, v_tea, v_plan.segment,
    v_cap.cap_id, v_cap.cap_rate, v_today, v_plan.late_interest_annual, v_grace, 'draft',
    v_purpose, v_collateral, v_cosigner, auth.uid(), auth.uid()
  );

  insert into lending.loan_schedules (id, org_id, loan_id, version, reason, starts_after_installment, created_by)
  values (v_sched, p_org_id, v_id, 1, 'original', 0, auth.uid());

  insert into lending.loan_installments (org_id, schedule_id, loan_id, number, due_date, principal_due, interest_due, fee_due, created_by)
  select p_org_id, v_sched, v_id,
         (e ->> 'number')::int, (e ->> 'due_date')::date,
         (e ->> 'principal')::numeric, (e ->> 'interest')::numeric, 0, auth.uid()
  from jsonb_array_elements(v_calc -> 'installments') e;

  v_result := jsonb_build_object(
    'loan_id', v_id,
    'code', v_code,
    'status', 'draft',
    'principal', v_principal::text,
    'term_count', v_term,
    'effective_annual_rate', v_tea::text,
    'legal_cap_rate', v_cap.cap_rate::text,
    'fee', v_fee::text,
    'net_to_client', v_calc ->> 'net_to_client',
    'total_payments', v_calc ->> 'total_payments',
    'total_interest', v_calc ->> 'total_interest',
    'first_installment', (v_calc -> 'installments' -> 0 ->> 'payment'),
    'replayed', false);

  perform lending.audit(p_org_id, 'create_loan', 'loans', v_id, null,
    jsonb_build_object('code', v_code, 'client', v_client.code, 'plan', v_plan.name, 'principal', v_principal::text,
                       'term_count', v_term, 'effective_annual_rate', v_tea::text, 'legal_cap_rate', v_cap.cap_rate::text));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'create_loan', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- submit_loan / approve_loan / reject_loan / cancel_loan
-- ---------------------------------------------------------------------------
create or replace function lending_api.submit_loan(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_loan_id           uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_loan lending.loans;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin', 'officer']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'submit_loan');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  select * into v_loan from lending.loans l where l.id = p_loan_id and l.org_id = p_org_id for update;
  if not found then
    perform lending.fail('LND006', 'El préstamo no existe en esta organización.');
  end if;
  if v_loan.status <> 'draft' then
    perform lending.fail('LND006', format('Solo se envía a aprobación un borrador (este está %s).', v_loan.status));
  end if;

  update lending.loans set status = 'pending_approval', submitted_by = auth.uid(), submitted_at = now(),
                           updated_at = now(), updated_by = auth.uid()
   where id = v_loan.id;

  v_result := jsonb_build_object('loan_id', v_loan.id, 'code', v_loan.code, 'status', 'pending_approval', 'replayed', false);
  perform lending.audit(p_org_id, 'submit_loan', 'loans', v_loan.id,
    jsonb_build_object('status', v_loan.status), jsonb_build_object('status', 'pending_approval', 'code', v_loan.code));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'submit_loan', v_result);
  return v_result;
end;
$$;

-- Acepta un préstamo en revisión o un borrador (en ese caso lo envía implícitamente
-- en la misma transacción: es el paso "Crear y aprobar"). Con doble control, quien
-- aprueba no puede ser quien solicitó (LND016).
create or replace function lending_api.approve_loan(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_loan_id           uuid,
  p_reason            text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_loan lending.loans;
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
  v_requester uuid;
  v_dual boolean;
  v_self boolean;
  v_implicit boolean;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'approve_loan');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;
  if v_reason is not null and char_length(v_reason) > 500 then
    perform lending.fail('LND006', 'El motivo admite hasta 500 caracteres.');
  end if;

  select * into v_loan from lending.loans l where l.id = p_loan_id and l.org_id = p_org_id for update;
  if not found then
    perform lending.fail('LND006', 'El préstamo no existe en esta organización.');
  end if;
  if v_loan.status not in ('draft', 'pending_approval') then
    perform lending.fail('LND006', format('Solo se aprueba un préstamo en borrador o en revisión (este está %s).', v_loan.status));
  end if;

  v_implicit := v_loan.status = 'draft';
  v_requester := coalesce(v_loan.submitted_by, v_loan.created_by);
  v_dual := coalesce((select (o.settings ->> 'dual_control')::boolean from lending.organizations o where o.id = p_org_id), false);
  v_self := v_requester is not distinct from auth.uid();
  if v_dual and v_self then
    perform lending.fail('LND016', 'Con doble control activo, el préstamo debe aprobarlo otra persona distinta de quien lo solicitó.');
  end if;

  if v_implicit then
    update lending.loans set status = 'pending_approval', submitted_by = auth.uid(), submitted_at = now(),
                             updated_at = now(), updated_by = auth.uid()
     where id = v_loan.id;
  end if;
  update lending.loans set status = 'approved', approved_by = auth.uid(), approved_at = now(),
                           approval_reason = v_reason, self_approved = v_self,
                           updated_at = now(), updated_by = auth.uid()
   where id = v_loan.id;

  v_result := jsonb_build_object('loan_id', v_loan.id, 'code', v_loan.code, 'status', 'approved',
                                 'self_approved', v_self, 'replayed', false);
  perform lending.audit(p_org_id, 'approve_loan', 'loans', v_loan.id,
    jsonb_build_object('status', v_loan.status),
    jsonb_build_object('status', 'approved', 'code', v_loan.code, 'reason', v_reason,
                       'self_approved', v_self, 'implicit_submit', v_implicit));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'approve_loan', v_result);
  return v_result;
end;
$$;

create or replace function lending_api.reject_loan(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_loan_id           uuid,
  p_reason            text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_loan lending.loans;
  v_reason text;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'reject_loan');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;
  v_reason := lending.require_reason(p_reason, 'rechazar el préstamo');

  select * into v_loan from lending.loans l where l.id = p_loan_id and l.org_id = p_org_id for update;
  if not found then
    perform lending.fail('LND006', 'El préstamo no existe en esta organización.');
  end if;
  if v_loan.status <> 'pending_approval' then
    perform lending.fail('LND006', format('Solo se rechaza un préstamo en revisión (este está %s).', v_loan.status));
  end if;

  update lending.loans set status = 'cancelled', cancel_kind = 'rejected', closed_reason = v_reason,
                           cancelled_by = auth.uid(), cancelled_at = now(), updated_at = now(), updated_by = auth.uid()
   where id = v_loan.id;

  v_result := jsonb_build_object('loan_id', v_loan.id, 'code', v_loan.code, 'status', 'cancelled', 'cancel_kind', 'rejected', 'replayed', false);
  perform lending.audit(p_org_id, 'reject_loan', 'loans', v_loan.id,
    jsonb_build_object('status', v_loan.status),
    jsonb_build_object('status', 'cancelled', 'cancel_kind', 'rejected', 'code', v_loan.code, 'reason', v_reason));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'reject_loan', v_result);
  return v_result;
end;
$$;

-- Cancela un préstamo ANTES de desembolsarlo. owner/admin cualquiera; el asesor
-- solo los borradores o préstamos en revisión que él creó.
create or replace function lending_api.cancel_loan(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_loan_id           uuid,
  p_reason            text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_loan lending.loans;
  v_reason text;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin', 'officer']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'cancel_loan');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;
  v_reason := lending.require_reason(p_reason, 'cancelar el préstamo');

  select * into v_loan from lending.loans l where l.id = p_loan_id and l.org_id = p_org_id for update;
  if not found then
    perform lending.fail('LND006', 'El préstamo no existe en esta organización.');
  end if;
  if not lending.has_role(p_org_id, array['owner', 'admin'])
     and not (v_loan.created_by is not distinct from auth.uid() and v_loan.status in ('draft', 'pending_approval')) then
    perform lending.fail('LND003', 'Un asesor solo cancela sus propios borradores o préstamos en revisión.');
  end if;
  if v_loan.status not in ('draft', 'pending_approval', 'approved') then
    perform lending.fail('LND006', format('Un préstamo %s ya no se puede cancelar.', v_loan.status));
  end if;

  update lending.loans set status = 'cancelled', cancel_kind = 'cancelled', closed_reason = v_reason,
                           cancelled_by = auth.uid(), cancelled_at = now(), updated_at = now(), updated_by = auth.uid()
   where id = v_loan.id;

  -- Una solicitud de desembolso pendiente deja de tener sentido.
  update lending.approvals set status = 'rejected', decided_by = auth.uid(), decided_at = now(),
                               reason = 'Préstamo cancelado'
   where org_id = p_org_id and action = 'disburse' and target_id = v_loan.id and status = 'pending';

  v_result := jsonb_build_object('loan_id', v_loan.id, 'code', v_loan.code, 'status', 'cancelled', 'cancel_kind', 'cancelled', 'replayed', false);
  perform lending.audit(p_org_id, 'cancel_loan', 'loans', v_loan.id,
    jsonb_build_object('status', v_loan.status),
    jsonb_build_object('status', 'cancelled', 'cancel_kind', 'cancelled', 'code', v_loan.code, 'reason', v_reason));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'cancel_loan', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- Desembolso
-- ---------------------------------------------------------------------------

-- Vista previa sin efectos: asiento, caja antes y después, qué exige (motivo,
-- aprobación de otra persona) y cualquier problema que el desembolso encontraría.
create or replace function lending_api.preview_disbursement(
  p_org_id        uuid,
  p_loan_id       uuid,
  p_disbursed_on  date default null
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_loan lending.loans;
  v_date date;
  v_plan jsonb;
  v_gate record;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_org_active(p_org_id);

  select * into v_loan from lending.loans l where l.id = p_loan_id and l.org_id = p_org_id;
  if not found then
    perform lending.fail('LND006', 'El préstamo no existe en esta organización.');
  end if;
  v_date := coalesce(p_disbursed_on, lending.org_today(p_org_id));
  v_gate := lending.disbursement_gate(v_loan);
  v_plan := lending.disbursement_plan(v_loan, v_date, not (v_gate.dual and v_gate.big and v_gate.approval_status is distinct from 'approved'));

  return v_plan || jsonb_build_object(
    'client_name', (select c.full_name from lending.clients c where c.id = v_loan.client_id),
    'dual_control', v_gate.dual,
    'threshold', v_gate.threshold::text,
    'above_threshold', v_gate.big,
    'requires_reason', v_gate.big and not v_gate.dual,
    'requires_approval', v_gate.dual and v_gate.big and v_gate.approval_status is distinct from 'approved',
    'approval_id', v_gate.approval_id,
    'approval_status', v_gate.approval_status);
end;
$$;

create or replace function lending_api.disburse_loan(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_loan_id           uuid,
  p_disbursed_on      date,
  p_method            text default 'cash',
  p_reference         text default null,
  p_reason            text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_loan lending.loans;
  v_gate record;
  v_plan jsonb;
  v_ref text := nullif(btrim(coalesce(p_reference, '')), '');
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
  v_self boolean := false;
  v_appr uuid;
  v_client_name text;
  v_lines jsonb;
  v_entry jsonb;
  v_cash_out numeric;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'disburse_loan');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  if p_method is null or p_method not in ('cash', 'transfer', 'deposit', 'other') then
    perform lending.fail('LND006', 'El método debe ser efectivo, transferencia, depósito u otro.');
  end if;
  if v_ref is not null and char_length(v_ref) > 120 then
    perform lending.fail('LND006', 'La referencia admite hasta 120 caracteres.');
  end if;
  if v_reason is not null and char_length(v_reason) > 500 then
    perform lending.fail('LND006', 'El motivo admite hasta 500 caracteres.');
  end if;
  if not exists (select 1 from lending.loans l where l.id = p_loan_id and l.org_id = p_org_id) then
    perform lending.fail('LND006', 'El préstamo no existe en esta organización.');
  end if;

  -- Toda escritura que toca la caja serializa por organización (antes de leer el préstamo).
  perform lending.lock_cash(p_org_id);
  select * into v_loan from lending.loans l where l.id = p_loan_id and l.org_id = p_org_id for update;
  v_gate := lending.disbursement_gate(v_loan);

  -- Doble control + monto desde el umbral: se solicita la aprobación de otra persona.
  if v_gate.dual and v_gate.big and v_gate.approval_status is distinct from 'approved' then
    v_plan := lending.disbursement_plan(v_loan, p_disbursed_on, false);
    if not (v_plan ->> 'ok')::boolean then
      perform lending.fail(v_plan ->> 'problem_code', v_plan ->> 'problem');
    end if;
    if v_gate.approval_status = 'pending' then
      v_appr := v_gate.approval_id;
      v_result := jsonb_build_object('loan_id', v_loan.id, 'code', v_loan.code, 'disbursed', false,
                                     'status', 'approval_pending', 'approval_id', v_appr, 'replayed', false);
    else
      insert into lending.approvals (org_id, action, target_id, payload, status, requested_by, created_by)
      values (p_org_id, 'disburse', v_loan.id,
              jsonb_build_object('loan_code', v_loan.code, 'principal', v_loan.principal::text, 'disbursed_on', p_disbursed_on,
                                 'method', p_method, 'reference', v_ref, 'reason', v_reason),
              'pending', auth.uid(), auth.uid())
      returning id into v_appr;
      perform lending.audit(p_org_id, 'request_disbursement_approval', 'approvals', v_appr, null,
        jsonb_build_object('loan', v_loan.code, 'principal', v_loan.principal::text, 'reason', v_reason));
      v_result := jsonb_build_object('loan_id', v_loan.id, 'code', v_loan.code, 'disbursed', false,
                                     'status', 'approval_requested', 'approval_id', v_appr, 'replayed', false);
    end if;
    perform lending.idem_end(p_org_id, p_idempotency_key, 'disburse_loan', v_result);
    return v_result;
  end if;

  v_plan := lending.disbursement_plan(v_loan, p_disbursed_on, true);
  if not (v_plan ->> 'ok')::boolean then
    perform lending.fail(v_plan ->> 'problem_code', v_plan ->> 'problem');
  end if;

  if v_gate.big and not v_gate.dual then
    -- Un solo operador: motivo obligatorio y auto-aprobación registrada (7.2 punto 5).
    v_reason := lending.require_reason(p_reason, format('desembolsar $%s o más', v_gate.threshold));
    v_self := true;
  elsif v_gate.big and v_gate.dual then
    v_appr := v_gate.approval_id;
  end if;

  v_cash_out := (v_plan ->> 'cash_out')::numeric;
  select c.full_name into v_client_name from lending.clients c where c.id = v_loan.client_id;

  v_lines := jsonb_build_array(
    jsonb_build_object('account', '1200', 'debit', v_loan.principal, 'loan_id', v_loan.id, 'client_id', v_loan.client_id),
    jsonb_build_object('account', '1100', 'credit', v_cash_out)
  );
  if v_loan.origination_fee > 0 then
    v_lines := v_lines || jsonb_build_array(
      jsonb_build_object('account', '4200', 'credit', v_loan.origination_fee, 'loan_id', v_loan.id, 'client_id', v_loan.client_id));
  end if;

  -- post_entry valida período cerrado, balance y caja >= 0 (LND011 / LND015 / LND001).
  v_entry := lending.post_entry(
    p_org_id, p_disbursed_on,
    'Desembolso ' || v_loan.code || ' — ' || v_client_name,
    'disbursement', v_loan.id, v_lines);

  update lending.loans set status = 'active', disbursed_by = auth.uid(), disbursed_on = p_disbursed_on,
                           disbursement_entry_id = (v_entry ->> 'id')::uuid,
                           disbursement_method = p_method, disbursement_reference = v_ref,
                           updated_at = now(), updated_by = auth.uid()
   where id = v_loan.id;

  v_result := jsonb_build_object(
    'loan_id', v_loan.id,
    'code', v_loan.code,
    'disbursed', true,
    'status', 'active',
    'disbursed_on', p_disbursed_on,
    'principal', v_loan.principal::text,
    'fee', v_loan.origination_fee::text,
    'cash_out', round(v_cash_out, 2)::text,
    'entry_id', v_entry -> 'id',
    'entry_number', (v_entry ->> 'number')::bigint,
    'cash_balance', round(lending.balance_as_of(p_org_id, '1100', null, null, 1), 2)::text,
    'self_approved', v_self,
    'replayed', false);

  perform lending.audit(p_org_id, 'disburse_loan', 'loans', v_loan.id,
    jsonb_build_object('status', 'approved'),
    jsonb_build_object('status', 'active', 'code', v_loan.code, 'disbursed_on', p_disbursed_on,
                       'principal', v_loan.principal::text, 'fee', v_loan.origination_fee::text,
                       'cash_out', round(v_cash_out, 2)::text, 'method', p_method,
                       'entry_number', (v_entry ->> 'number')::bigint,
                       'reason', v_reason, 'self_approved', v_self, 'approval_id', v_appr));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'disburse_loan', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- decide_approval (F3: solo desembolsos; F4 suma las demás acciones)
-- ---------------------------------------------------------------------------
create or replace function lending_api.decide_approval(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_approval_id       uuid,
  p_approve           boolean,
  p_reason            text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_appr lending.approvals;
  v_loan lending.loans;
  v_dual boolean;
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
  v_self boolean;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'decide_approval');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;
  if p_approve is null then
    perform lending.fail('LND006', 'Indica si apruebas o rechazas.');
  end if;
  if v_reason is not null and char_length(v_reason) > 500 then
    perform lending.fail('LND006', 'El motivo admite hasta 500 caracteres.');
  end if;
  if not p_approve then
    v_reason := lending.require_reason(p_reason, 'rechazar la aprobación');
  end if;

  select * into v_appr from lending.approvals a where a.id = p_approval_id and a.org_id = p_org_id for update;
  if not found then
    perform lending.fail('LND006', 'La aprobación no existe en esta organización.');
  end if;
  if v_appr.status <> 'pending' then
    perform lending.fail('LND006', format('Esa aprobación ya fue decidida (%s).', v_appr.status));
  end if;
  if v_appr.action <> 'disburse' then
    perform lending.fail('LND006', 'Este tipo de aprobación todavía no está disponible.');
  end if;

  v_dual := coalesce((select (o.settings ->> 'dual_control')::boolean from lending.organizations o where o.id = p_org_id), false);
  v_self := v_appr.requested_by is not distinct from auth.uid();
  if v_dual and v_self then
    perform lending.fail('LND016', 'Con doble control activo, la aprobación debe decidirla otra persona distinta de quien la solicitó.');
  end if;

  if p_approve then
    select * into v_loan from lending.loans l where l.id = v_appr.target_id and l.org_id = p_org_id;
    if not found or v_loan.status <> 'approved' then
      perform lending.fail('LND006', 'El préstamo ya no está en estado aprobado: esta solicitud no se puede aprobar.');
    end if;
  end if;

  update lending.approvals set status = case when p_approve then 'approved' else 'rejected' end,
                               decided_by = auth.uid(), decided_at = now(), reason = v_reason
   where id = v_appr.id;

  v_result := jsonb_build_object('approval_id', v_appr.id, 'status', case when p_approve then 'approved' else 'rejected' end,
                                 'self_approved', v_self, 'replayed', false);
  perform lending.audit(p_org_id, 'decide_approval', 'approvals', v_appr.id,
    jsonb_build_object('status', 'pending'),
    jsonb_build_object('status', case when p_approve then 'approved' else 'rejected' end, 'action', v_appr.action,
                       'target_id', v_appr.target_id, 'reason', v_reason, 'self_approved', v_self));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'decide_approval', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- loan_position (lectura): la misma función que usarán el recibo, la cobranza y
-- los reportes (6.5).
-- ---------------------------------------------------------------------------
create or replace function lending_api.loan_position(
  p_org_id   uuid,
  p_loan_id  uuid,
  p_as_of    date default null
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_as_of date;
  v_today date;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin', 'officer', 'cashier', 'auditor']);
  perform lending.assert_org_active(p_org_id);
  v_today := lending.org_today(p_org_id);
  v_as_of := coalesce(p_as_of, v_today);
  if v_as_of < v_today - 3660 or v_as_of > v_today + 3660 then
    perform lending.fail('LND006', 'La fecha de consulta no es razonable.');
  end if;
  if not exists (select 1 from lending.loans l where l.id = p_loan_id and l.org_id = p_org_id) then
    perform lending.fail('LND006', 'El préstamo no existe en esta organización.');
  end if;
  return lending.loan_position_calc(p_loan_id, v_as_of);
end;
$$;

-- Resumen de cartera para Inicio (los totales se calculan aquí, no en la app).
create or replace function lending_api.portfolio_summary(p_org_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_row record;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin', 'officer', 'cashier', 'auditor']);
  perform lending.assert_org_active(p_org_id);

  select
    count(*) filter (where v.status = 'active') as active_loans,
    coalesce(sum(v.principal_outstanding) filter (where v.status = 'active'), 0) as principal_outstanding,
    count(*) filter (where v.status = 'active' and v.days_past_due > 0) as loans_in_arrears,
    count(*) filter (where v.status = 'draft') as drafts,
    count(*) filter (where v.status = 'pending_approval') as pending_approval,
    count(*) filter (where v.status = 'approved') as awaiting_disbursement
  into v_row
  from lending_api.v_loans v
  where v.org_id = p_org_id;

  return jsonb_build_object(
    'active_loans', v_row.active_loans,
    'principal_outstanding', round(v_row.principal_outstanding, 2)::text,
    'loans_in_arrears', v_row.loans_in_arrears,
    'drafts', v_row.drafts,
    'pending_approval', v_row.pending_approval,
    'awaiting_disbursement', v_row.awaiting_disbursement);
end;
$$;

-- ---------------------------------------------------------------------------
-- Permisos
-- ---------------------------------------------------------------------------
revoke all on function lending.disbursement_gate(lending.loans) from public, anon, authenticated;

revoke all on function lending_api.create_loan(uuid, uuid, uuid, uuid, jsonb) from public, anon, authenticated;
revoke all on function lending_api.submit_loan(uuid, uuid, uuid) from public, anon, authenticated;
revoke all on function lending_api.approve_loan(uuid, uuid, uuid, text) from public, anon, authenticated;
revoke all on function lending_api.reject_loan(uuid, uuid, uuid, text) from public, anon, authenticated;
revoke all on function lending_api.cancel_loan(uuid, uuid, uuid, text) from public, anon, authenticated;
revoke all on function lending_api.preview_disbursement(uuid, uuid, date) from public, anon, authenticated;
revoke all on function lending_api.disburse_loan(uuid, uuid, uuid, date, text, text, text) from public, anon, authenticated;
revoke all on function lending_api.decide_approval(uuid, uuid, uuid, boolean, text) from public, anon, authenticated;
revoke all on function lending_api.loan_position(uuid, uuid, date) from public, anon, authenticated;
revoke all on function lending_api.portfolio_summary(uuid) from public, anon, authenticated;

grant execute on function lending_api.create_loan(uuid, uuid, uuid, uuid, jsonb) to authenticated;
grant execute on function lending_api.submit_loan(uuid, uuid, uuid) to authenticated;
grant execute on function lending_api.approve_loan(uuid, uuid, uuid, text) to authenticated;
grant execute on function lending_api.reject_loan(uuid, uuid, uuid, text) to authenticated;
grant execute on function lending_api.cancel_loan(uuid, uuid, uuid, text) to authenticated;
grant execute on function lending_api.preview_disbursement(uuid, uuid, date) to authenticated;
grant execute on function lending_api.disburse_loan(uuid, uuid, uuid, date, text, text, text) to authenticated;
grant execute on function lending_api.decide_approval(uuid, uuid, uuid, boolean, text) to authenticated;
grant execute on function lending_api.loan_position(uuid, uuid, date) to authenticated;
grant execute on function lending_api.portfolio_summary(uuid) to authenticated;


-- =============================================================================
-- 0041_lending_payments.sql
-- =============================================================================
-- Kipo Créditos — F4: pagos, mora y reprogramación por abono
-- (docs/creditos/PLAN.md, secciones 4.4, 5.2, 6.5–6.8, 6.11 y 7).
--
-- Tablas de `lending` (todas solo de anexado, con bitácora y RLS de lectura por organización):
--   payments            un pago (cuota, abono a capital o liquidación) o su reversa. Una
--                       reversa es OTRA fila con `reverses_payment_id` y asignaciones en
--                       negativo; el recibo es `code` (RC-000001; la reversa lleva el mismo
--                       código con sufijo -R). `snapshot` guarda la posición del préstamo
--                       justo después del pago, para reimprimir el recibo idéntico.
--   payment_allocations cómo se aplicó cada centavo: componente (penalty / fee / interest /
--                       principal) por cuota. El abono a capital no pertenece a ninguna
--                       cuota (installment_id nulo, solo principal). Un constraint trigger
--                       diferido exige que la suma de asignaciones = monto del pago (con
--                       signo), que el signo sea el correcto y que las cuotas sean del préstamo.
--   penalty_waivers     condonaciones de mora (solo la mora pendiente), por cuota.
--
-- Cambios sobre tablas de F3 (sin tocar datos):
--   loan_installments   + superseded_by (calendario que la reemplazó), + accrued_at_start y
--                       accrued_start_date (interés ya devengado cuando un abono parte el
--                       período por días, ver lending.accrued_interest).
--   loan_schedules      + razón 'prepayment_reversal' (reversa de un abono: se copian las
--                       cuotas reemplazadas en un calendario nuevo; las viejas nunca vuelven).
--   guard_loan          permite paid_off → active (solo lo usa la reversa de una liquidación).
--
-- Funciones internas (nadie de la API las ejecuta; las RPC de 0042 las usan):
--   installment_balances   REDEFINIDA: ÚNICO lugar que resta lo pagado (payment_allocations).
--   accrued_interest       interés devengado de la cuota en curso (prorrata por días).
--   penalty_calc           mora por cuota a una fecha (6.11).
--   loan_position_calc     REDEFINIDA: mora, interés devengado y liquidación reales (6.5).
--   payment_plan           UNA sola función de reparto para vista previa y escritura (6.6–6.8).
--   prepayment_schedule    calendario nuevo tras un abono (reducir plazo / reducir cuota).
--   apply_prepayment_schedule / payment_reversal_problem / reverse_payment_core
--
-- Reglas de negocio (decisiones del dueño, PLAN 15.1 5a y 5b):
--   * Exigible = cuota con vencimiento <= fecha valor. Un abono cubre primero TODO lo exigible
--     con la cascada normal (mora, comisión, interés, capital) y solo el resto va a capital.
--   * El abono va 100 % a capital a la fecha valor, sin interés en ese momento y sin
--     penalización. El interés del período en curso se parte por días: devengado hasta hoy +
--     saldo nuevo × tasa × días restantes, y se cobra en la cuota siguiente. Calendario nuevo
--     desde esa cuota; las cuotas viejas quedan `superseded`.
--   * Un abono que cubre todo el capital es una liquidación (capital + interés devengado).
--   * Liquidación: el monto debe ser exactamente `payoff_amount`; al cerrar el préstamo queda
--     `paid_off` y el interés futuro no devengado deja de ser exigible (nunca se cobra).
--   * Reversas: solo en orden seguro (ver payment_reversal_problem).
--
-- Requiere 0028–0039 (lending). Se aplica a mano en el SQL Editor. Idempotente.

-- ---------------------------------------------------------------------------
-- Cambios a tablas de F3
-- ---------------------------------------------------------------------------
alter table lending.loan_installments add column if not exists superseded_by uuid;
alter table lending.loan_installments add column if not exists accrued_at_start numeric(14,2) not null default 0;
alter table lending.loan_installments add column if not exists accrued_start_date date;

alter table lending.loan_schedules drop constraint if exists loan_schedules_reason_check;
alter table lending.loan_schedules add constraint loan_schedules_reason_check
  check (reason in ('original', 'prepayment_reduce_term', 'prepayment_reduce_installment', 'prepayment_reversal', 'restructure'));

create or replace function lending.guard_installment()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'DELETE' then
    perform lending.fail('LND012', 'Las cuotas no se borran.');
  end if;
  if (to_jsonb(new) - 'superseded' - 'superseded_by') is distinct from (to_jsonb(old) - 'superseded' - 'superseded_by') then
    perform lending.fail('LND012', 'Las cuotas no se editan; una reprogramación crea un calendario nuevo.');
  end if;
  if old.superseded and not new.superseded then
    perform lending.fail('LND012', 'Una cuota reemplazada no vuelve a estar vigente.');
  end if;
  if old.superseded and new.superseded_by is distinct from old.superseded_by then
    perform lending.fail('LND012', 'Una cuota reemplazada no cambia de calendario.');
  end if;
  if new.superseded and not old.superseded
     and coalesce(current_setting('lending.reschedule', true), '') <> 'on' then
    perform lending.fail('LND012', 'Solo la reprogramación de un préstamo puede reemplazar cuotas.');
  end if;
  if new.superseded_by is not null and not new.superseded then
    perform lending.fail('LND012', 'superseded_by solo se asigna al reemplazar la cuota.');
  end if;
  return new;
end;
$$;

-- Igual que 0038, más: un préstamo liquidado puede reabrirse (paid_off -> active) cuando se
-- revierte el pago que lo cerró.
create or replace function lending.guard_loan()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_mutable text[] := array[
    'status', 'submitted_by', 'submitted_at', 'approved_by', 'approved_at', 'approval_reason', 'self_approved',
    'cancel_kind', 'closed_reason', 'cancelled_by', 'cancelled_at', 'disbursed_by', 'disbursed_on',
    'disbursement_entry_id', 'disbursement_method', 'disbursement_reference', 'closed_on',
    'updated_at', 'updated_by'];
begin
  if tg_op = 'DELETE' then
    perform lending.fail('LND012', 'Un préstamo no se borra: cancélalo con su motivo.');
  end if;

  if (to_jsonb(new) - v_mutable) is distinct from (to_jsonb(old) - v_mutable) then
    perform lending.fail('LND012', 'Los términos de un préstamo no se editan: cancela el borrador y crea otro.');
  end if;

  if new.status is distinct from old.status
     and (old.status, new.status) not in (
       ('draft', 'pending_approval'), ('draft', 'cancelled'),
       ('pending_approval', 'approved'), ('pending_approval', 'cancelled'),
       ('approved', 'active'), ('approved', 'cancelled'),
       ('active', 'paid_off'), ('active', 'written_off'),
       ('paid_off', 'active')) then
    perform lending.fail('LND006', format('Un préstamo %s no puede pasar a %s.', old.status, new.status));
  end if;
  return new;
end;
$$;

-- ---------------------------------------------------------------------------
-- Tablas
-- ---------------------------------------------------------------------------
create table if not exists lending.payments (
  id                   uuid primary key default gen_random_uuid(),
  seq                  bigint generated always as identity,        -- orden de registro (no depende del reloj)
  org_id               uuid not null references lending.organizations(id) on delete restrict,
  code                 text not null,
  loan_id              uuid not null,
  client_id            uuid not null,
  amount               numeric(14,2) not null check (amount > 0),
  value_date           date not null,
  method               text not null check (method in ('cash', 'transfer', 'deposit', 'other')),
  reference            text check (reference is null or char_length(reference) <= 120),
  kind                 text not null check (kind in ('installment', 'prepayment', 'payoff')),
  prepayment_mode      text check (prepayment_mode is null or prepayment_mode in ('reduce_term', 'reduce_installment')),
  reverses_payment_id  uuid,
  reason               text check (reason is null or char_length(reason) <= 500),
  self_approved        boolean not null default false,
  approval_id          uuid,
  schedule_id          uuid,                                       -- calendario creado por este abono
  journal_entry_id     uuid not null,
  snapshot             jsonb,
  created_at           timestamptz not null default now(),
  created_by           uuid,
  unique (org_id, id),
  unique (org_id, code),
  foreign key (org_id, loan_id) references lending.loans (org_id, id) on delete restrict,
  foreign key (org_id, client_id) references lending.clients (org_id, id) on delete restrict,
  foreign key (org_id, reverses_payment_id) references lending.payments (org_id, id) on delete restrict,
  foreign key (org_id, schedule_id) references lending.loan_schedules (org_id, id) on delete restrict,
  foreign key (org_id, journal_entry_id) references lending.journal_entries (org_id, id) on delete restrict,
  constraint payments_mode_matches_kind check ((kind = 'prepayment') = (prepayment_mode is not null)),
  constraint payments_reversal_has_reason check (reverses_payment_id is null or reason is not null)
);
-- Un pago se revierte una sola vez.
create unique index if not exists uq_lending_payments_reverses on lending.payments (reverses_payment_id)
  where reverses_payment_id is not null;
create index if not exists idx_lending_payments_loan on lending.payments (org_id, loan_id, seq);
create index if not exists idx_lending_payments_date on lending.payments (org_id, value_date);

create table if not exists lending.payment_allocations (
  id              uuid primary key default gen_random_uuid(),
  org_id          uuid not null references lending.organizations(id) on delete restrict,
  payment_id      uuid not null,
  installment_id  uuid,
  component       text not null check (component in ('penalty', 'fee', 'interest', 'principal')),
  amount          numeric(14,2) not null check (amount <> 0),
  created_at      timestamptz not null default now(),
  constraint alloc_installment_required check (installment_id is not null or component = 'principal'),
  -- Diferida: las asignaciones se escriben antes que la fila del pago (que guarda un snapshot
  -- calculado a partir de ellas).
  foreign key (org_id, payment_id) references lending.payments (org_id, id) on delete restrict deferrable initially deferred
  -- installment_id NO lleva llave foránea a propósito (igual que loans.legal_cap_id): con ella,
  -- TRUNCATE lending.loan_installments fallaría con 0A000 en vez de LND012. Que la cuota exista y
  -- sea del préstamo del pago lo verifica el constraint trigger diferido.
);
create index if not exists idx_lending_alloc_payment on lending.payment_allocations (payment_id);
create index if not exists idx_lending_alloc_installment on lending.payment_allocations (installment_id) where installment_id is not null;

create table if not exists lending.penalty_waivers (
  id              uuid primary key default gen_random_uuid(),
  org_id          uuid not null references lending.organizations(id) on delete restrict,
  loan_id         uuid not null,
  installment_id  uuid not null,
  amount          numeric(14,2) not null check (amount > 0),
  as_of           date not null,
  reason          text not null check (char_length(btrim(reason)) between 3 and 500),
  created_at      timestamptz not null default now(),
  created_by      uuid,
  foreign key (org_id, loan_id) references lending.loans (org_id, id) on delete restrict
);
create index if not exists idx_lending_waivers_loan on lending.penalty_waivers (org_id, loan_id);

-- ---------------------------------------------------------------------------
-- Invariante diferido: asignaciones = pago
-- ---------------------------------------------------------------------------
create or replace function lending.check_payment_allocations()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pid uuid;
  v_pay lending.payments;
  v_sum numeric;
  v_expected numeric;
begin
  if tg_table_name = 'payments' then
    v_pid := new.id;
  else
    v_pid := new.payment_id;
  end if;
  select * into v_pay from lending.payments p where p.id = v_pid;
  if not found then
    perform lending.fail('LND015', 'Las asignaciones apuntan a un pago que no existe.');
  end if;
  select coalesce(sum(a.amount), 0) into v_sum from lending.payment_allocations a where a.payment_id = v_pid;
  v_expected := case when v_pay.reverses_payment_id is null then v_pay.amount else -v_pay.amount end;
  if v_sum <> v_expected then
    perform lending.fail('LND015', format('Las asignaciones del pago %s no suman su monto.', v_pay.code));
  end if;
  if exists (
    select 1 from lending.payment_allocations a
    where a.payment_id = v_pid
      and ((v_pay.reverses_payment_id is null and a.amount < 0) or (v_pay.reverses_payment_id is not null and a.amount > 0))
  ) then
    perform lending.fail('LND015', format('El pago %s tiene asignaciones con signo incorrecto.', v_pay.code));
  end if;
  if exists (
    select 1 from lending.payment_allocations a
    left join lending.loan_installments i on i.id = a.installment_id
    where a.payment_id = v_pid and a.installment_id is not null and (i.id is null or i.loan_id <> v_pay.loan_id)
  ) then
    perform lending.fail('LND015', format('El pago %s se asignó a cuotas de otro préstamo.', v_pay.code));
  end if;
  return null;
end;
$$;

drop trigger if exists trg_payment_alloc_sum_payments on lending.payments;
create constraint trigger trg_payment_alloc_sum_payments
  after insert on lending.payments
  deferrable initially deferred
  for each row execute function lending.check_payment_allocations();
drop trigger if exists trg_payment_alloc_sum_allocs on lending.payment_allocations;
create constraint trigger trg_payment_alloc_sum_allocs
  after insert on lending.payment_allocations
  deferrable initially deferred
  for each row execute function lending.check_payment_allocations();

-- ---------------------------------------------------------------------------
-- Bitácora e inmutabilidad
-- ---------------------------------------------------------------------------
do $$
declare
  t text;
begin
  foreach t in array array['payments', 'payment_allocations', 'penalty_waivers']
  loop
    execute format('drop trigger if exists trg_audit on lending.%I', t);
    execute format(
      'create trigger trg_audit after insert or update or delete on lending.%I for each row execute function lending.audit_trigger()',
      t);
    execute format('drop trigger if exists trg_immutable on lending.%I', t);
    execute format(
      'create trigger trg_immutable before update or delete on lending.%I for each row execute function lending.forbid_mutation()',
      t);
    execute format('drop trigger if exists trg_immutable_truncate on lending.%I', t);
    execute format(
      'create trigger trg_immutable_truncate before truncate on lending.%I for each statement execute function lending.forbid_mutation()',
      t);
  end loop;
end;
$$;

-- ---------------------------------------------------------------------------
-- RLS: cualquier miembro lee (matriz 7.1: todos los roles ven pagos). Escribir, solo RPC.
-- ---------------------------------------------------------------------------
alter table lending.payments            enable row level security;
alter table lending.payment_allocations enable row level security;
alter table lending.penalty_waivers     enable row level security;

do $$
declare
  t text;
begin
  foreach t in array array['payments', 'payment_allocations', 'penalty_waivers']
  loop
    execute format('drop policy if exists %I on lending.%I', t || '_select', t);
    execute format(
      'create policy %I on lending.%I for select to authenticated using (org_id in (select lending.my_org_ids()))',
      t || '_select', t);
  end loop;
end;
$$;

revoke all on lending.payments, lending.payment_allocations, lending.penalty_waivers from public, anon, authenticated;
grant select on lending.payments, lending.payment_allocations, lending.penalty_waivers to authenticated;

-- ---------------------------------------------------------------------------
-- Lo pendiente por cuota (interno) — ÚNICO lugar que resta lo pagado
-- ---------------------------------------------------------------------------
-- Una fila por cuota VIGENTE (no reemplazada). Lo pagado = suma (con signo) de las asignaciones
-- de esa cuota. La mora no entra aquí: depende de la fecha (ver penalty_calc).
create or replace function lending.installment_balances(p_loan uuid)
returns table (
  installment_id  uuid,
  number          int,
  due_date        date,
  principal_due   numeric,
  interest_due    numeric,
  fee_due         numeric,
  principal_paid  numeric,
  interest_paid   numeric,
  fee_paid        numeric
)
language sql
stable
security definer
set search_path = ''
as $$
  select i.id, i.number, i.due_date, i.principal_due, i.interest_due, i.fee_due,
         coalesce(sum(a.amount) filter (where a.component = 'principal'), 0)::numeric,
         coalesce(sum(a.amount) filter (where a.component = 'interest'), 0)::numeric,
         coalesce(sum(a.amount) filter (where a.component = 'fee'), 0)::numeric
  from lending.loan_installments i
  left join lending.payment_allocations a on a.installment_id = i.id
  where i.loan_id = p_loan and not i.superseded
  group by i.id, i.number, i.due_date, i.principal_due, i.interest_due, i.fee_due
  order by i.number;
$$;

-- ---------------------------------------------------------------------------
-- Interés devengado de una cuota a una fecha
-- ---------------------------------------------------------------------------
-- Prorrata por días reales del período [p_start, vencimiento]. Si un abono partió el período
-- (accrued_start_date), lo ya devengado se conserva y el resto del interés se reparte entre los
-- días que faltan desde el abono: así "saldo anterior × días corridos + saldo nuevo × días
-- restantes" se mantiene aunque se pregunte días después del abono.
create or replace function lending.accrued_interest(p_inst lending.loan_installments, p_start date, p_as_of date)
returns numeric
language plpgsql
immutable
security definer
set search_path = ''
as $$
declare
  v_total int;
  v_acc numeric;
  v_denom int;
begin
  if p_start is null or p_inst.due_date <= p_start then
    return 0;
  end if;
  if p_inst.accrued_start_date is not null and p_as_of >= p_inst.accrued_start_date then
    v_denom := p_inst.due_date - p_inst.accrued_start_date;
    if v_denom <= 0 then
      return p_inst.interest_due;
    end if;
    v_acc := p_inst.accrued_at_start
             + (p_inst.interest_due - p_inst.accrued_at_start) * least(p_as_of - p_inst.accrued_start_date, v_denom) / v_denom;
  else
    v_total := p_inst.due_date - p_start;
    v_acc := p_inst.interest_due * greatest(0, least(p_as_of - p_start, v_total)) / v_total;
  end if;
  return least(p_inst.interest_due, greatest(0, round(v_acc, 2)));
end;
$$;

-- ---------------------------------------------------------------------------
-- Mora por cuota a una fecha (6.11)
-- ---------------------------------------------------------------------------
-- Cero si: el interruptor de la organización está apagado (o sin fecha de activación), el
-- contrato no tiene cláusula de mora (late_interest_annual = 0), la cuota no está vencida o el
-- atraso no supera la gracia. Si aplica: capital vencido de la cuota × tasa / 365 por día,
-- contando desde el vencimiento pero nunca antes de la fecha de activación, y siguiendo los
-- abonos al capital de esa cuota día a día (solo la base de capital: sin interés sobre interés
-- ni sobre mora). Redondeo al centavo por cuota. Menos lo ya cobrado y lo condonado.
create or replace function lending.penalty_calc(p_loan uuid, p_as_of date)
returns table (
  inst_id            uuid,
  inst_number        int,
  inst_due_date      date,
  overdue_principal  numeric,
  days_late          int,
  penalty_accrued    numeric,
  penalty_paid       numeric,
  penalty_waived     numeric,
  penalty_due        numeric
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_loan lending.loans;
  v_settings jsonb;
  v_active boolean;
  v_on date;
  v_rate numeric;
  v_grace int;
  r record;
  e record;
  v_start date;
  v_base numeric;
  v_cur date;
  v_acc numeric;
begin
  select * into v_loan from lending.loans l where l.id = p_loan;
  if not found then
    return;
  end if;
  select o.settings into v_settings from lending.organizations o where o.id = v_loan.org_id;
  v_on := nullif(v_settings ->> 'late_interest_enabled_on', '')::date;
  v_rate := v_loan.late_interest_annual;
  v_grace := v_loan.grace_days;
  v_active := coalesce((v_settings ->> 'late_interest_enabled')::boolean, false) and v_on is not null and v_rate > 0;

  for r in select * from lending.installment_balances(p_loan) loop
    inst_id := r.installment_id;
    inst_number := r.number;
    inst_due_date := r.due_date;
    overdue_principal := r.principal_due - r.principal_paid;
    days_late := greatest(0, p_as_of - r.due_date);
    penalty_accrued := 0;

    if v_active and (p_as_of - r.due_date) > v_grace then
      v_start := greatest(r.due_date, v_on);
      if p_as_of > v_start then
        select r.principal_due - coalesce(sum(a.amount), 0) into v_base
        from lending.payment_allocations a
        join lending.payments p on p.id = a.payment_id
        where a.installment_id = r.installment_id and a.component = 'principal' and p.value_date <= v_start;
        v_cur := v_start;
        v_acc := 0;
        for e in
          select p.value_date as d, sum(a.amount) as amt
          from lending.payment_allocations a
          join lending.payments p on p.id = a.payment_id
          where a.installment_id = r.installment_id and a.component = 'principal'
            and p.value_date > v_start and p.value_date <= p_as_of
          group by p.value_date
          order by p.value_date
        loop
          v_acc := v_acc + greatest(v_base, 0) * v_rate / 365 * (e.d - v_cur);
          v_base := v_base - e.amt;
          v_cur := e.d;
        end loop;
        v_acc := v_acc + greatest(v_base, 0) * v_rate / 365 * (p_as_of - v_cur);
        penalty_accrued := round(v_acc, 2);
      end if;
    end if;

    select coalesce(sum(a.amount), 0) into penalty_paid
    from lending.payment_allocations a where a.installment_id = r.installment_id and a.component = 'penalty';
    select coalesce(sum(w.amount), 0) into penalty_waived
    from lending.penalty_waivers w where w.installment_id = r.installment_id;
    penalty_due := greatest(0, penalty_accrued - penalty_paid - penalty_waived);
    return next;
  end loop;
end;
$$;

-- ---------------------------------------------------------------------------
-- Posición del préstamo a una fecha (6.5)
-- ---------------------------------------------------------------------------
-- Importes como texto con 2 decimales. Vencida = su fecha ya pasó (due_date < as_of); una cuota
-- que vence hoy es exigible (interés y comisión) pero no está atrasada. Un préstamo liquidado
-- (paid_off) no debe nada: el interés no devengado de sus cuotas futuras nunca se cobra.
create or replace function lending.loan_position_calc(p_loan uuid, p_as_of date)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_loan lending.loans;
  v_calc boolean;
  v_out numeric := 0;
  v_int_due numeric := 0;
  v_fee_due numeric := 0;
  v_ov_count int := 0;
  v_ov_principal numeric := 0;
  v_ov_interest numeric := 0;
  v_ov_fee numeric := 0;
  v_oldest date;
  v_dpd int := 0;
  v_next jsonb := null;
  v_cur record;
  v_curi lending.loan_installments;
  v_prev_due date;
  v_start date;
  v_accrued numeric := 0;
  v_penalty numeric := 0;
  v_pen_detail jsonb := '[]'::jsonb;
  v_settings jsonb;
  v_enabled boolean;
  v_on date;
  r record;
  p record;
begin
  select * into v_loan from lending.loans l where l.id = p_loan;
  if not found then
    perform lending.fail('LND006', 'El préstamo no existe.');
  end if;
  v_calc := v_loan.status in ('active', 'written_off');

  if v_calc then
    for r in select * from lending.installment_balances(p_loan) loop
      declare
        pu numeric := r.principal_due - r.principal_paid;
        iu numeric := r.interest_due - r.interest_paid;
        fu numeric := r.fee_due - r.fee_paid;
      begin
        v_out := v_out + pu;
        if r.due_date <= p_as_of then
          v_int_due := v_int_due + iu;
          v_fee_due := v_fee_due + fu;
        end if;
        if r.due_date < p_as_of and (pu + iu + fu) > 0 then
          v_ov_count := v_ov_count + 1;
          v_ov_principal := v_ov_principal + pu;
          v_ov_interest := v_ov_interest + iu;
          v_ov_fee := v_ov_fee + fu;
          if v_oldest is null or r.due_date < v_oldest then v_oldest := r.due_date; end if;
        end if;
        if v_next is null and (pu + iu + fu) > 0 then
          v_next := jsonb_build_object(
            'number', r.number,
            'due_date', r.due_date,
            'amount', round(pu + iu + fu, 2)::text,
            'principal', round(pu, 2)::text,
            'interest', round(iu, 2)::text,
            'fee', round(fu, 2)::text,
            'overdue', r.due_date < p_as_of,
            'days_until_due', r.due_date - p_as_of);
        end if;
      end;
    end loop;
    if v_oldest is not null then v_dpd := p_as_of - v_oldest; end if;

    -- Interés del período en curso: la primera cuota impaga que vence DESPUÉS de as_of,
    -- prorrateada por días reales desde la cuota anterior (o el desembolso).
    select b.number, b.due_date, b.interest_due, b.interest_paid
      into v_cur
    from lending.installment_balances(p_loan) b
    where b.due_date > p_as_of
      and (b.principal_due - b.principal_paid + b.interest_due - b.interest_paid + b.fee_due - b.fee_paid) > 0
    order by b.number
    limit 1;
    if found then
      select i.* into v_curi from lending.loan_installments i
      where i.loan_id = p_loan and i.number = v_cur.number and not i.superseded;
      select max(b.due_date) into v_prev_due from lending.installment_balances(p_loan) b where b.number < v_cur.number;
      v_start := coalesce(v_prev_due, v_loan.disbursed_on);
      if v_start is not null and p_as_of > v_start and v_cur.due_date > v_start then
        v_accrued := greatest(0, lending.accrued_interest(v_curi, v_start, p_as_of) - v_cur.interest_paid);
      end if;
    end if;

    -- Mora (6.11)
    for p in select * from lending.penalty_calc(p_loan, p_as_of) loop
      v_penalty := v_penalty + p.penalty_due;
      if p.penalty_accrued > 0 or p.penalty_due > 0 or p.penalty_paid > 0 or p.penalty_waived > 0 then
        v_pen_detail := v_pen_detail || jsonb_build_object(
          'number', p.inst_number,
          'due_date', p.inst_due_date,
          'overdue_principal', round(p.overdue_principal, 2)::text,
          'days_late', p.days_late,
          'accrued', round(p.penalty_accrued, 2)::text,
          'paid', round(p.penalty_paid, 2)::text,
          'waived', round(p.penalty_waived, 2)::text,
          'due', round(p.penalty_due, 2)::text);
      end if;
    end loop;
  end if;

  select o.settings into v_settings from lending.organizations o where o.id = v_loan.org_id;
  v_enabled := coalesce((v_settings ->> 'late_interest_enabled')::boolean, false);
  v_on := nullif(v_settings ->> 'late_interest_enabled_on', '')::date;

  return jsonb_build_object(
    'loan_id', v_loan.id,
    'code', v_loan.code,
    'status', v_loan.status,
    'as_of', p_as_of,
    'principal_outstanding', round(v_out, 2)::text,
    'interest_due_unpaid', round(v_int_due, 2)::text,
    'fees_due_unpaid', round(v_fee_due, 2)::text,
    'penalty_due', round(v_penalty, 2)::text,
    'installments_overdue', v_ov_count,
    'overdue_principal', round(v_ov_principal, 2)::text,
    'overdue_interest', round(v_ov_interest, 2)::text,
    'overdue_fees', round(v_ov_fee, 2)::text,
    'overdue_penalty', round(v_penalty, 2)::text,
    'overdue_total', round(v_ov_principal + v_ov_interest + v_ov_fee + v_penalty, 2)::text,
    'days_past_due', v_dpd,
    'next_installment', v_next,
    'accrued_interest_current_period', round(v_accrued, 2)::text,
    'payoff_amount', round(v_out + v_int_due + v_fee_due + v_penalty + v_accrued, 2)::text,
    'penalty_detail', v_pen_detail,
    'late_clause', jsonb_build_object(
      'late_interest_annual', v_loan.late_interest_annual::text,
      'grace_days', v_loan.grace_days,
      'in_contract', v_loan.late_interest_annual > 0,
      'org_switch_on', v_enabled,
      'enabled_on', v_on,
      'charged', v_loan.late_interest_annual > 0 and v_enabled and v_on is not null)
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- Calendario nuevo tras un abono (6.7.4 y 6.7.6)
-- ---------------------------------------------------------------------------
-- p_dates: fechas de las cuotas vigentes desde la cuota de arranque (el nuevo calendario usa
-- las mismas fechas y puede usar menos). p_first_interest: interés ya calculado (partido por
-- días) de la primera cuota nueva. La suma de capital = p_balance exacta: la última cuota
-- absorbe el residuo.
--   reduce_term         misma cuota (francés / flat: p_std_payment; alemán: p_std_principal);
--                       menos cuotas.
--   reduce_installment  mismas fechas, cuota menor (francés: anualidad que agota el saldo en N
--                       pagos incluida la primera con su interés partido).
--   flat                el interés de las cuotas restantes se recalcula sobre el saldo nuevo
--                       (saldo × tasa del período), nunca sobre el monto original.
create or replace function lending.prepayment_schedule(
  p_method          text,
  p_mode            text,
  p_annual_rate     numeric,
  p_frequency       text,
  p_dates           date[],
  p_balance         numeric,
  p_first_interest  numeric,
  p_std_payment     numeric,
  p_std_principal   numeric
)
returns table (
  number     int,
  due_date   date,
  principal  numeric,
  interest   numeric,
  balance    numeric
)
language plpgsql
immutable
security definer
set search_path = ''
as $$
declare
  v_ppy int := lending.periods_per_year(p_frequency);
  v_i numeric;
  v_n int := coalesce(array_length(p_dates, 1), 0);
  v_b numeric := p_balance;
  v_int numeric;
  v_pr numeric;
  v_c numeric;
  v_q numeric;
  v_a numeric;
  v_fi numeric;
  k int;
begin
  if v_ppy is null or v_n < 1 or p_balance is null or p_balance <= 0 or p_mode not in ('reduce_term', 'reduce_installment') then
    perform lending.fail('LND006', 'No se puede generar el calendario del abono.');
  end if;
  v_i := p_annual_rate / v_ppy;
  v_fi := round(p_balance * v_i, 2);

  if p_mode = 'reduce_installment' and v_n > 1 then
    if p_method = 'french' then
      if v_i = 0 then
        v_c := round((p_balance + p_first_interest) / v_n, 2);
      else
        v_a := (1 - power(1 + v_i, -(v_n - 1))) / v_i;
        v_c := round((p_balance + p_first_interest) / (1 + v_a), 2);
      end if;
    else
      v_q := round(p_balance / v_n, 2);
    end if;
  end if;

  for k in 1 .. v_n loop
    if k = 1 then
      v_int := p_first_interest;
    elsif p_method = 'flat' then
      v_int := v_fi;
    else
      v_int := round(v_b * v_i, 2);
    end if;

    if k = v_n then
      v_pr := v_b;                                   -- la última cuota liquida el saldo exacto
    elsif p_mode = 'reduce_term' then
      if p_method = 'german' then
        v_pr := least(v_b, p_std_principal);
      else
        v_pr := least(v_b, p_std_payment - v_int);
        if v_pr <= 0 then
          perform lending.fail('LND006', 'La cuota actual no alcanza a cubrir el interés: no se puede reducir el plazo.');
        end if;
      end if;
    elsif p_method = 'french' then
      v_pr := least(v_b, greatest(0, v_c - v_int));
    else
      v_pr := least(v_b, v_q);
    end if;

    number := k;
    due_date := p_dates[k];
    principal := v_pr;
    interest := v_int;
    v_b := v_b - v_pr;
    balance := v_b;
    return next;
    exit when v_b <= 0;
  end loop;
end;
$$;

create or replace function lending.plan_fail(p_code text, p_problem text)
returns jsonb
language sql
immutable
security definer
set search_path = ''
as $$
  select jsonb_build_object('ok', false, 'problem_code', p_code, 'problem', p_problem);
$$;

-- ---------------------------------------------------------------------------
-- Reparto de un pago (6.6, 6.7, 6.8) — UNA función para vista previa y escritura
-- ---------------------------------------------------------------------------
-- No escribe nada ni lanza por reglas de negocio: devuelve ok / problem_code / problem y, si
-- ok, las asignaciones exactas por cuota y componente, los totales, el saldo resultante, el
-- calendario nuevo (abonos) y las líneas del asiento.
create or replace function lending.payment_plan(
  p_loan    lending.loans,
  p_amount  numeric,
  p_date    date,
  p_kind    text,
  p_mode    text default null
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_org uuid := p_loan.org_id;
  v_today date := lending.org_today(p_loan.org_id);
  v_closed date;
  v_pos jsonb;
  v_payoff numeric;
  v_comp text[] := array['penalty', 'fee', 'interest', 'principal'];
  r record;
  n int := 0;
  i int;
  k int;
  v_id uuid[] := array[]::uuid[];
  v_num int[] := array[]::int[];
  v_due date[] := array[]::date[];
  v_pdue numeric[] := array[]::numeric[];
  v_idue numeric[] := array[]::numeric[];
  v_pr numeric[] := array[]::numeric[];
  v_it numeric[] := array[]::numeric[];
  v_fe numeric[] := array[]::numeric[];
  v_pen numeric[] := array[]::numeric[];
  v_any boolean[] := array[]::boolean[];
  d_pen numeric[] := array[]::numeric[];
  d_fee numeric[] := array[]::numeric[];
  d_int numeric[] := array[]::numeric[];
  d_pr numeric[] := array[]::numeric[];
  a_pen numeric[] := array[]::numeric[];
  a_fee numeric[] := array[]::numeric[];
  a_int numeric[] := array[]::numeric[];
  a_pr numeric[] := array[]::numeric[];
  v_alloc jsonb := '[]'::jsonb;
  v_rem numeric;
  v_a numeric;
  v_dc numeric;
  v_cur_idx int := null;
  v_need_e numeric := 0;
  v_cap numeric := 0;
  v_total_d numeric := 0;
  v_s_idx int := null;
  v_to_due numeric := 0;
  v_to_adv numeric := 0;
  v_to_capital numeric := 0;
  v_tot_pen numeric := 0;
  v_tot_fee numeric := 0;
  v_tot_int numeric := 0;
  v_tot_pr numeric := 0;
  v_pr_before numeric := 0;
  v_pr_after numeric := 0;
  v_closes boolean := false;
  v_converted boolean := false;
  v_kind text := p_kind;
  v_new jsonb := null;
  v_next jsonb := null;
  v_lines jsonb;
  v_disp jsonb;
  -- abono
  v_b_cur numeric;
  v_b_new numeric;
  v_start date;
  v_t int;
  v_e int;
  v_rem_days int;
  v_acc numeric;
  v_i1 numeric;
  v_ppy int;
  v_ip numeric;
  v_ci lending.loan_installments;
  v_dates date[];
  v_std_pay numeric := null;
  v_std_pri numeric := null;
  v_last_idx int;
  v_new_rows jsonb := '[]'::jsonb;
  v_old_int numeric := 0;
  v_new_int numeric := 0;
  v_sched record;
begin
  -- ----------------------------------------------------------------- validaciones generales
  if p_loan.status <> 'active' then
    return lending.plan_fail('LND006', format('Solo se registran pagos en préstamos activos (este está %s).', p_loan.status));
  end if;
  if p_kind is null or p_kind not in ('installment', 'prepayment', 'payoff') then
    return lending.plan_fail('LND006', 'El tipo de pago debe ser cuota, abono a capital o liquidación.');
  end if;
  if p_kind = 'prepayment' and (p_mode is null or p_mode not in ('reduce_term', 'reduce_installment')) then
    return lending.plan_fail('LND006', 'Elige si el abono reduce el plazo o reduce la cuota.');
  end if;
  if p_kind <> 'prepayment' and p_mode is not null then
    return lending.plan_fail('LND006', 'Solo un abono a capital lleva modo de reprogramación.');
  end if;
  if p_amount is null or p_amount <= 0 then
    return lending.plan_fail('LND006', 'El monto debe ser mayor que cero.');
  end if;
  if p_amount <> round(p_amount, 2) then
    return lending.plan_fail('LND006', 'El monto admite hasta 2 decimales.');
  end if;
  if p_amount > 999999999999.99 then
    return lending.plan_fail('LND006', 'El monto es demasiado grande.');
  end if;
  if p_date is null then
    return lending.plan_fail('LND006', 'La fecha del pago es obligatoria.');
  end if;
  select o.closed_through into v_closed from lending.organizations o where o.id = v_org;
  if v_closed is not null and p_date <= v_closed then
    return lending.plan_fail('LND011', format('La fecha %s cae en un período cerrado (hasta el %s).', p_date, v_closed));
  end if;
  if p_date > v_today then
    return lending.plan_fail('LND006', 'La fecha del pago no puede ser futura.');
  end if;
  if p_date < (v_today - interval '1 year')::date then
    return lending.plan_fail('LND006', 'La fecha del pago debe estar dentro del último año.');
  end if;
  if p_loan.disbursed_on is not null and p_date < p_loan.disbursed_on then
    return lending.plan_fail('LND006', format('La fecha del pago no puede ser anterior al desembolso (%s).', p_loan.disbursed_on));
  end if;

  -- ----------------------------------------------------------------- estado a la fecha valor
  v_pos := lending.loan_position_calc(p_loan.id, p_date);
  v_payoff := (v_pos ->> 'payoff_amount')::numeric;

  for r in
    select b.installment_id as id, b.number, b.due_date, b.principal_due, b.interest_due,
           b.principal_paid, b.interest_paid, b.fee_paid, b.fee_due, coalesce(pc.penalty_due, 0) as pen
    from lending.installment_balances(p_loan.id) b
    left join lending.penalty_calc(p_loan.id, p_date) pc on pc.inst_id = b.installment_id
    order by b.number
  loop
    n := n + 1;
    v_id[n] := r.id;
    v_num[n] := r.number;
    v_due[n] := r.due_date;
    v_pdue[n] := r.principal_due;
    v_idue[n] := r.interest_due;
    v_pr[n] := r.principal_due - r.principal_paid;
    v_it[n] := r.interest_due - r.interest_paid;
    v_fe[n] := r.fee_due - r.fee_paid;
    v_pen[n] := r.pen;
    v_any[n] := (r.principal_paid <> 0 or r.interest_paid <> 0 or r.fee_paid <> 0);
    d_pen[n] := 0; d_fee[n] := 0; d_int[n] := 0; d_pr[n] := 0;
    a_pen[n] := 0; a_fee[n] := 0; a_int[n] := 0; a_pr[n] := 0;
    v_pr_before := v_pr_before + v_pr[n];
    if v_cur_idx is null and r.due_date > p_date and (v_pr[n] + v_it[n] + v_fe[n]) > 0 then
      v_cur_idx := n;
    end if;
  end loop;
  if n = 0 or v_payoff <= 0 then
    return lending.plan_fail('LND006', 'Este préstamo no tiene saldo pendiente.');
  end if;

  -- ----------------------------------------------------------------- lo exigible según el tipo
  if p_kind = 'installment' then
    if p_amount > v_payoff then
      return lending.plan_fail('LND006', format(
        'El monto ($%s) supera lo necesario para liquidar el préstamo ($%s). Usa "Liquidar" o registra un monto menor.',
        to_char(p_amount, 'FM999999999990.00'), to_char(v_payoff, 'FM999999999990.00')));
    end if;
    if p_amount = v_payoff and v_cur_idx is not null then
      return lending.plan_fail('LND006', format(
        'Este monto ($%s) liquida el préstamo: usa "Liquidar" para que no se cobre interés de períodos que aún no corren.',
        to_char(p_amount, 'FM999999999990.00')));
    end if;
    for i in 1 .. n loop
      d_pen[i] := v_pen[i]; d_fee[i] := v_fe[i]; d_int[i] := v_it[i]; d_pr[i] := v_pr[i];
    end loop;

  elsif p_kind = 'payoff' then
    if p_amount <> v_payoff then
      return lending.plan_fail('LND006', format(
        'La liquidación a esa fecha es exactamente $%s (capital $%s, intereses y cargos vencidos $%s, mora $%s, interés devengado del período $%s). El monto debe coincidir.',
        to_char(v_payoff, 'FM999999999990.00'),
        to_char((v_pos ->> 'principal_outstanding')::numeric, 'FM999999999990.00'),
        to_char((v_pos ->> 'interest_due_unpaid')::numeric + (v_pos ->> 'fees_due_unpaid')::numeric, 'FM999999999990.00'),
        to_char((v_pos ->> 'penalty_due')::numeric, 'FM999999999990.00'),
        to_char((v_pos ->> 'accrued_interest_current_period')::numeric, 'FM999999999990.00')));
    end if;
    for i in 1 .. n loop
      d_pr[i] := v_pr[i];
      if v_due[i] <= p_date then
        d_pen[i] := v_pen[i]; d_fee[i] := v_fe[i]; d_int[i] := v_it[i];
      end if;
    end loop;
    if v_cur_idx is not null then
      d_int[v_cur_idx] := (v_pos ->> 'accrued_interest_current_period')::numeric;
    end if;

  else -- prepayment: primero todo lo exigible (5a)
    for i in 1 .. n loop
      if v_due[i] <= p_date then
        d_pen[i] := v_pen[i]; d_fee[i] := v_fe[i]; d_int[i] := v_it[i]; d_pr[i] := v_pr[i];
        v_need_e := v_need_e + v_pen[i] + v_fe[i] + v_it[i] + v_pr[i];
      else
        v_cap := v_cap + v_pr[i];
      end if;
    end loop;
    if p_amount <= v_need_e then
      return lending.plan_fail('LND006', format(
        'Lo vencido a esa fecha es $%s y el monto ($%s) solo alcanza para eso: no queda nada para abonar a capital. Usa "Registrar pago" para cubrir lo vencido.',
        to_char(v_need_e, 'FM999999999990.00'), to_char(p_amount, 'FM999999999990.00')));
    end if;
    if p_amount - v_need_e < 1 then
      return lending.plan_fail('LND006', 'El abono mínimo a capital es $1.00 (después de cubrir lo vencido).');
    end if;
    if p_amount - v_need_e >= v_cap then
      -- Un abono que cubre todo el capital es una liquidación (6.7.7).
      if p_amount <> v_payoff then
        return lending.plan_fail('LND006', format(
          'Un abono que cubre todo el capital es una liquidación: capital más el interés devengado a esa fecha. El monto exacto es $%s.',
          to_char(v_payoff, 'FM999999999990.00')));
      end if;
      v_converted := true;
      v_new := lending.payment_plan(p_loan, p_amount, p_date, 'payoff', null);
      return v_new || jsonb_build_object('converted_to_payoff', true, 'requested_kind', 'prepayment');
    end if;
  end if;

  -- ----------------------------------------------------------------- cascada común (6.6)
  v_rem := p_amount;
  for i in 1 .. n loop
    exit when v_rem <= 0;
    for k in 1 .. 4 loop
      v_dc := case k when 1 then d_pen[i] when 2 then d_fee[i] when 3 then d_int[i] else d_pr[i] end;
      if v_dc > 0 and v_rem > 0 then
        v_a := least(v_rem, v_dc);
        v_rem := v_rem - v_a;
        case k
          when 1 then a_pen[i] := a_pen[i] + v_a; v_tot_pen := v_tot_pen + v_a;
          when 2 then a_fee[i] := a_fee[i] + v_a; v_tot_fee := v_tot_fee + v_a;
          when 3 then a_int[i] := a_int[i] + v_a; v_tot_int := v_tot_int + v_a;
          else a_pr[i] := a_pr[i] + v_a; v_tot_pr := v_tot_pr + v_a;
        end case;
        if v_due[i] <= p_date then v_to_due := v_to_due + v_a; else v_to_adv := v_to_adv + v_a; end if;
        v_alloc := v_alloc || jsonb_build_object(
          'installment_id', v_id[i], 'number', v_num[i], 'due_date', v_due[i],
          'component', v_comp[k], 'amount', round(v_a, 2)::text);
      end if;
    end loop;
  end loop;

  if p_kind = 'payoff' then
    -- La suma de lo asignado debe ser la liquidación al centavo.
    if v_rem <> 0 or (v_tot_pen + v_tot_fee + v_tot_int + v_tot_pr) <> v_payoff then
      return lending.plan_fail('LND006', 'No se pudo repartir la liquidación al centavo. Reporta este préstamo al administrador.');
    end if;
    v_closes := true;
  elsif p_kind = 'installment' then
    if v_rem <> 0 then
      return lending.plan_fail('LND006', 'El monto supera lo pendiente del préstamo.');
    end if;
    v_closes := (v_pr_before - v_tot_pr) = 0;
  end if;

  -- ----------------------------------------------------------------- abono a capital (6.7)
  if p_kind = 'prepayment' then
    v_to_capital := v_rem;           -- lo que queda después de cubrir todo lo exigible
    -- Cuota de arranque del calendario nuevo: la primera con vencimiento posterior a la fecha
    -- valor y saldo. Desde ahí no puede haber pagos por adelantado.
    for i in 1 .. n loop
      if v_due[i] > p_date and (v_pr[i] + v_it[i] + v_fe[i]) > 0 then
        v_s_idx := i;
        exit;
      end if;
    end loop;
    if v_s_idx is null then
      return lending.plan_fail('LND006', 'No hay cuotas futuras que reprogramar.');
    end if;
    v_b_cur := 0;
    for i in v_s_idx .. n loop
      if v_any[i] then
        return lending.plan_fail('LND006', format(
          'La cuota %s ya tiene un pago por adelantado: complétala con "Registrar pago" antes de abonar a capital.', v_num[i]));
      end if;
      if v_fe[i] <> 0 then
        return lending.plan_fail('LND006', 'Este préstamo tiene comisiones por cuota: el abono a capital todavía no lo soporta.');
      end if;
      v_b_cur := v_b_cur + v_pr[i];
    end loop;
    v_b_new := v_b_cur - v_to_capital;
    if v_b_new <= 0 then
      return lending.plan_fail('LND006', 'El abono cubre todo el capital: es una liquidación.');
    end if;

    -- Interés del período en curso, partido por días (5b):
    --   devengado hasta la fecha valor (saldo anterior) + saldo nuevo × tasa × días restantes.
    v_ppy := lending.periods_per_year(p_loan.frequency);
    v_ip := p_loan.annual_rate / v_ppy;
    v_start := case when v_s_idx > 1 then v_due[v_s_idx - 1] else p_loan.disbursed_on end;
    v_t := v_due[v_s_idx] - v_start;
    select ii.* into v_ci from lending.loan_installments ii where ii.id = v_id[v_s_idx];
    v_acc := lending.accrued_interest(v_ci, v_start, p_date);
    v_e := greatest(0, least(p_date - v_start, v_t));
    v_rem_days := v_t - v_e;
    v_i1 := round(v_acc + v_b_new * v_ip * v_rem_days / v_t, 2);
    -- Nunca se cobra más que el interés que traía la cuota.
    v_i1 := least(v_i1, v_idue[v_s_idx]);

    v_dates := v_due[v_s_idx : n];
    v_last_idx := n;
    if n - v_s_idx + 1 >= 2 then
      -- "La cuota": la mayor de las cuotas vigentes sin contar la última (que absorbe el residuo).
      select max(v_pdue[x] + v_idue[x]), max(v_pdue[x]) into v_std_pay, v_std_pri
      from generate_series(v_s_idx, n - 1) x;
    else
      v_std_pay := v_pdue[v_s_idx] + v_idue[v_s_idx];
      v_std_pri := v_pdue[v_s_idx];
    end if;

    for v_sched in
      select * from lending.prepayment_schedule(
        p_loan.method, p_mode, p_loan.annual_rate, p_loan.frequency, v_dates, v_b_new, v_i1, v_std_pay, v_std_pri)
    loop
      v_new_rows := v_new_rows || jsonb_build_object(
        'number', v_num[v_s_idx] + v_sched.number - 1,
        'due_date', v_sched.due_date,
        'principal', v_sched.principal::text,
        'interest', v_sched.interest::text,
        'payment', (v_sched.principal + v_sched.interest)::text,
        'balance', v_sched.balance::text);
      v_new_int := v_new_int + v_sched.interest;
    end loop;
    for i in v_s_idx .. n loop
      v_old_int := v_old_int + v_idue[i];
    end loop;
    v_new := jsonb_build_object(
      'start_number', v_num[v_s_idx],
      'start_index', v_s_idx,
      'installments', v_new_rows,
      'installments_before', n - v_s_idx + 1,
      'installments_after', jsonb_array_length(v_new_rows),
      'balance_before', round(v_b_cur, 2)::text,
      'balance_after', round(v_b_new, 2)::text,
      'first_payment_before', round(v_pdue[v_s_idx] + v_idue[v_s_idx], 2)::text,
      'first_payment_after', (select (e ->> 'payment') from jsonb_array_elements(v_new_rows) e limit 1),
      'interest_split', jsonb_build_object(
        'period_start', v_start,
        'period_end', v_due[v_s_idx],
        'period_days', v_t,
        'days_elapsed', v_e,
        'days_remaining', v_rem_days,
        'accrued_old_balance', round(v_acc, 2)::text,
        'on_new_balance', round(v_i1 - v_acc, 2)::text,
        'interest_first_installment', round(v_i1, 2)::text,
        'interest_first_installment_before', round(v_idue[v_s_idx], 2)::text),
      'accrued_at_start', round(v_acc, 2)::text,
      'accrued_start_date', case when p_date >= v_start then p_date else null end,
      'interest_remaining_before', round(v_old_int, 2)::text,
      'interest_remaining_after', round(v_new_int, 2)::text,
      'interest_saved', round(v_old_int - v_new_int, 2)::text,
      'last_due_before', v_due[n],
      'last_due_after', (v_new_rows -> (jsonb_array_length(v_new_rows) - 1) ->> 'due_date')::date);
    -- el capital del abono no pertenece a ninguna cuota (installment_id nulo)
    v_alloc := v_alloc || jsonb_build_object(
      'installment_id', null, 'number', null, 'due_date', null,
      'component', 'principal', 'amount', round(v_to_capital, 2)::text, 'is_capital_abono', true);
    v_tot_pr := v_tot_pr + v_to_capital;
    v_rem := 0;
  end if;

  -- ----------------------------------------------------------------- saldo y próxima cuota
  if v_closes then
    v_pr_after := 0;
  elsif p_kind = 'prepayment' then
    v_pr_after := v_b_new;
    for i in 1 .. v_s_idx - 1 loop
      v_pr_after := v_pr_after + v_pr[i] - a_pr[i];
    end loop;
  else
    v_pr_after := v_pr_before - v_tot_pr;
  end if;

  if not v_closes then
    if p_kind = 'prepayment' then
      for i in 1 .. v_s_idx - 1 loop
        if (v_pr[i] - a_pr[i] + v_it[i] - a_int[i] + v_fe[i] - a_fee[i]) > 0 then
          v_next := jsonb_build_object('number', v_num[i], 'due_date', v_due[i],
            'amount', round(v_pr[i] - a_pr[i] + v_it[i] - a_int[i] + v_fe[i] - a_fee[i], 2)::text);
          exit;
        end if;
      end loop;
      if v_next is null then
        v_next := jsonb_build_object('number', (v_new_rows -> 0 ->> 'number')::int, 'due_date', (v_new_rows -> 0 ->> 'due_date')::date,
                                     'amount', v_new_rows -> 0 ->> 'payment');
      end if;
    else
      for i in 1 .. n loop
        if (v_pr[i] - a_pr[i] + v_it[i] - a_int[i] + v_fe[i] - a_fee[i]) > 0 then
          v_next := jsonb_build_object('number', v_num[i], 'due_date', v_due[i],
            'amount', round(v_pr[i] - a_pr[i] + v_it[i] - a_int[i] + v_fe[i] - a_fee[i], 2)::text);
          exit;
        end if;
      end loop;
    end if;
  end if;

  -- ----------------------------------------------------------------- asiento (5.2)
  v_lines := jsonb_build_array(jsonb_build_object('account', '1100', 'debit', p_amount));
  v_disp := jsonb_build_array(jsonb_build_object('account', '1100', 'name', 'Caja y bancos', 'debit', round(p_amount, 2)::text, 'credit', '0.00'));
  if v_tot_pr > 0 then
    v_lines := v_lines || jsonb_build_array(jsonb_build_object('account', '1200', 'credit', v_tot_pr, 'loan_id', p_loan.id, 'client_id', p_loan.client_id));
    v_disp := v_disp || jsonb_build_array(jsonb_build_object('account', '1200', 'name', 'Cartera de préstamos (capital)', 'debit', '0.00', 'credit', round(v_tot_pr, 2)::text));
  end if;
  if v_tot_int > 0 then
    v_lines := v_lines || jsonb_build_array(jsonb_build_object('account', '4100', 'credit', v_tot_int, 'loan_id', p_loan.id, 'client_id', p_loan.client_id));
    v_disp := v_disp || jsonb_build_array(jsonb_build_object('account', '4100', 'name', 'Ingreso por intereses', 'debit', '0.00', 'credit', round(v_tot_int, 2)::text));
  end if;
  if v_tot_pen > 0 then
    v_lines := v_lines || jsonb_build_array(jsonb_build_object('account', '4300', 'credit', v_tot_pen, 'loan_id', p_loan.id, 'client_id', p_loan.client_id));
    v_disp := v_disp || jsonb_build_array(jsonb_build_object('account', '4300', 'name', 'Ingreso por mora', 'debit', '0.00', 'credit', round(v_tot_pen, 2)::text));
  end if;
  if v_tot_fee > 0 then
    v_lines := v_lines || jsonb_build_array(jsonb_build_object('account', '4200', 'credit', v_tot_fee, 'loan_id', p_loan.id, 'client_id', p_loan.client_id));
    v_disp := v_disp || jsonb_build_array(jsonb_build_object('account', '4200', 'name', 'Ingreso por comisiones', 'debit', '0.00', 'credit', round(v_tot_fee, 2)::text));
  end if;

  if (v_tot_pen + v_tot_fee + v_tot_int + v_tot_pr) <> p_amount then
    return lending.plan_fail('LND006', 'El reparto no suma el monto del pago. Reporta este préstamo al administrador.');
  end if;

  if p_kind = 'prepayment' then
    v_kind := 'prepayment';
  end if;

  return jsonb_build_object(
    'ok', true,
    'problem_code', null,
    'problem', null,
    'loan_id', p_loan.id,
    'loan_code', p_loan.code,
    'kind', v_kind,
    'prepayment_mode', p_mode,
    'amount', round(p_amount, 2)::text,
    'value_date', p_date,
    'allocations', v_alloc,
    'totals', jsonb_build_object(
      'penalty', round(v_tot_pen, 2)::text, 'fee', round(v_tot_fee, 2)::text, 'interest', round(v_tot_int, 2)::text, 'principal', round(v_tot_pr, 2)::text),
    'to_due', round(v_to_due, 2)::text,
    'to_advance', round(v_to_adv, 2)::text,
    'to_capital', round(v_to_capital, 2)::text,
    'principal_before', round(v_pr_before, 2)::text,
    'principal_after', round(v_pr_after, 2)::text,
    'payoff_before', round(v_payoff, 2)::text,
    'days_past_due', (v_pos ->> 'days_past_due')::int,
    'closes_loan', v_closes,
    'converted_to_payoff', v_converted,
    'new_schedule', v_new,
    'next_installment', v_next,
    'lines', v_disp,
    'entry_lines', v_lines);
end;
$$;

-- ---------------------------------------------------------------------------
-- Reprogramación por abono: calendario nuevo + cuotas reemplazadas
-- ---------------------------------------------------------------------------
create or replace function lending.apply_prepayment_schedule(p_loan lending.loans, p_plan jsonb)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_sched uuid := gen_random_uuid();
  v_ver int;
  v_s int := (p_plan #>> '{new_schedule,start_number}')::int;
  v_first boolean := true;
  r jsonb;
begin
  select coalesce(max(s.version), 0) + 1 into v_ver from lending.loan_schedules s where s.loan_id = p_loan.id;
  insert into lending.loan_schedules (id, org_id, loan_id, version, reason, starts_after_installment, created_by)
  values (v_sched, p_loan.org_id, p_loan.id, v_ver, 'prepayment_' || (p_plan ->> 'prepayment_mode'), v_s - 1, auth.uid());

  perform set_config('lending.reschedule', 'on', true);
  update lending.loan_installments set superseded = true, superseded_by = v_sched
   where loan_id = p_loan.id and not superseded and number >= v_s;
  perform set_config('lending.reschedule', '', true);

  for r in select * from jsonb_array_elements(p_plan #> '{new_schedule,installments}') loop
    insert into lending.loan_installments (
      org_id, schedule_id, loan_id, number, due_date, principal_due, interest_due, fee_due,
      accrued_at_start, accrued_start_date, created_by)
    values (
      p_loan.org_id, v_sched, p_loan.id, (r ->> 'number')::int, (r ->> 'due_date')::date,
      (r ->> 'principal')::numeric, (r ->> 'interest')::numeric, 0,
      case when v_first then (p_plan #>> '{new_schedule,accrued_at_start}')::numeric else 0 end,
      case when v_first then (p_plan #>> '{new_schedule,accrued_start_date}')::date else null end,
      auth.uid());
    v_first := false;
  end loop;
  return v_sched;
end;
$$;

-- ---------------------------------------------------------------------------
-- Reversas: ¿se puede revertir este pago ahora?
-- ---------------------------------------------------------------------------
-- Opción segura (decisión de F4): un abono (que reprograma) o una liquidación solo se revierte
-- si NO hay ningún pago posterior vigente en el préstamo, y una cuota solo si no hay un abono ni
-- una liquidación posterior vigente (esos dependen del estado que dejó). Así el calendario y el
-- saldo vuelven exactamente a lo que eran. Devuelve el motivo del rechazo o null.
create or replace function lending.payment_reversal_problem(p_pay lending.payments)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_loan_status text;
  v_later record;
begin
  if p_pay.reverses_payment_id is not null then
    return 'Una reversa no se puede revertir: registra el pago de nuevo.';
  end if;
  if exists (select 1 from lending.payments r where r.reverses_payment_id = p_pay.id) then
    return 'Ese pago ya fue revertido.';
  end if;
  select l.status into v_loan_status from lending.loans l where l.id = p_pay.loan_id;
  if v_loan_status not in ('active', 'paid_off') then
    return format('El préstamo está %s: no se pueden revertir sus pagos.', v_loan_status);
  end if;
  select q.code, q.kind into v_later
  from lending.payments q
  where q.loan_id = p_pay.loan_id and q.seq > p_pay.seq and q.reverses_payment_id is null
    and not exists (select 1 from lending.payments r where r.reverses_payment_id = q.id)
    and (p_pay.kind in ('prepayment', 'payoff') or q.kind in ('prepayment', 'payoff'))
  order by q.seq
  limit 1;
  if found then
    return format('No se puede revertir %s mientras exista un pago posterior vigente (%s, %s). Revierte primero ese pago.',
      p_pay.code, v_later.code,
      case v_later.kind when 'installment' then 'cuota' when 'prepayment' then 'abono a capital' else 'liquidación' end);
  end if;
  return null;
end;
$$;

-- ---------------------------------------------------------------------------
-- Reversa de un pago (núcleo): asiento espejo + asignaciones en negativo + calendario
-- ---------------------------------------------------------------------------
-- El llamador ya validó rol / aal2 / idempotencia, tomó lending.lock_cash y exige el motivo.
-- Toma el préstamo con `for update`. Si el pago era un abono, el calendario anterior se
-- restaura copiando sus cuotas reemplazadas a un calendario nuevo ('prepayment_reversal'); las
-- cuotas del abono quedan reemplazadas. Si el pago cerró el préstamo, lo reabre.
create or replace function lending.reverse_payment_core(
  p_org            uuid,
  p_payment_id     uuid,
  p_reason         text,
  p_self_approved  boolean,
  p_approval_id    uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pay lending.payments;
  v_loan lending.loans;
  v_problem text;
  v_rev uuid := gen_random_uuid();
  v_entry jsonb;
  v_date date;
  v_new_sched uuid := null;
  v_ver int;
  v_start_after int;
  v_out numeric;
  v_reopened boolean := false;
  v_pos jsonb;
  v_today date := lending.org_today(p_org);
begin
  select * into v_pay from lending.payments p where p.id = p_payment_id and p.org_id = p_org;
  if not found then
    perform lending.fail('LND006', 'El pago no existe en esta organización.');
  end if;
  select * into v_loan from lending.loans l where l.id = v_pay.loan_id and l.org_id = p_org for update;
  v_problem := lending.payment_reversal_problem(v_pay);
  if v_problem is not null then
    perform lending.fail('LND006', v_problem);
  end if;

  -- Asiento espejo (fecha del original si su período sigue abierto). Valida caja >= 0.
  v_entry := lending.reverse_entry(p_org, v_pay.journal_entry_id, 'Reversa de pago ' || v_pay.code, 'payment_reversal', v_rev);
  v_date := (v_entry ->> 'entry_date')::date;

  insert into lending.payment_allocations (org_id, payment_id, installment_id, component, amount)
  select a.org_id, v_rev, a.installment_id, a.component, -a.amount
  from lending.payment_allocations a where a.payment_id = v_pay.id;

  -- Restaura el calendario anterior si el pago era un abono.
  if v_pay.schedule_id is not null then
    select s.starts_after_installment into v_start_after from lending.loan_schedules s where s.id = v_pay.schedule_id;
    select coalesce(max(s.version), 0) + 1 into v_ver from lending.loan_schedules s where s.loan_id = v_loan.id;
    v_new_sched := gen_random_uuid();
    insert into lending.loan_schedules (id, org_id, loan_id, version, reason, starts_after_installment, created_by)
    values (v_new_sched, p_org, v_loan.id, v_ver, 'prepayment_reversal', v_start_after, auth.uid());

    perform set_config('lending.reschedule', 'on', true);
    update lending.loan_installments set superseded = true, superseded_by = v_new_sched
     where loan_id = v_loan.id and schedule_id = v_pay.schedule_id and not superseded;
    perform set_config('lending.reschedule', '', true);

    insert into lending.loan_installments (
      org_id, schedule_id, loan_id, number, due_date, principal_due, interest_due, fee_due,
      accrued_at_start, accrued_start_date, created_by)
    select i.org_id, v_new_sched, i.loan_id, i.number, i.due_date, i.principal_due, i.interest_due, i.fee_due,
           i.accrued_at_start, i.accrued_start_date, auth.uid()
    from lending.loan_installments i
    where i.loan_id = v_loan.id and i.superseded_by = v_pay.schedule_id;
  end if;

  -- Si el pago había cerrado el préstamo y vuelve a haber capital pendiente, se reabre.
  if v_loan.status = 'paid_off' then
    select coalesce(sum(b.principal_due - b.principal_paid), 0) into v_out from lending.installment_balances(v_loan.id) b;
    if v_out > 0 then
      update lending.loans set status = 'active', closed_on = null, updated_at = now(), updated_by = auth.uid()
       where id = v_loan.id;
      v_reopened := true;
    end if;
  end if;

  v_pos := lending.loan_position_calc(v_loan.id, v_today);
  insert into lending.payments (
    id, org_id, code, loan_id, client_id, amount, value_date, method, reference, kind, prepayment_mode,
    reverses_payment_id, reason, self_approved, approval_id, schedule_id, journal_entry_id, snapshot, created_by)
  values (
    v_rev, p_org, v_pay.code || '-R', v_pay.loan_id, v_pay.client_id, v_pay.amount, v_date, v_pay.method, null,
    v_pay.kind, v_pay.prepayment_mode, v_pay.id, p_reason, p_self_approved, p_approval_id, v_new_sched,
    (v_entry ->> 'id')::uuid,
    jsonb_build_object(
      'as_of', v_today,
      'principal_outstanding', v_pos ->> 'principal_outstanding',
      'payoff_amount', v_pos ->> 'payoff_amount',
      'penalty_due', v_pos ->> 'penalty_due',
      'days_past_due', v_pos -> 'days_past_due',
      'next_installment', v_pos -> 'next_installment',
      'loan_status', case when v_reopened then 'active' else v_loan.status end),
    auth.uid());

  perform lending.audit(p_org, 'reverse_payment', 'payments', v_rev,
    jsonb_build_object('reverses', v_pay.id, 'code', v_pay.code, 'amount', v_pay.amount::text, 'kind', v_pay.kind),
    jsonb_build_object('reason', p_reason, 'self_approved', p_self_approved, 'approval_id', p_approval_id,
                       'entry_number', (v_entry ->> 'number')::bigint, 'loan', v_loan.code, 'reopened', v_reopened,
                       'schedule_restored', v_new_sched is not null));

  return jsonb_build_object(
    'payment_id', v_rev,
    'code', v_pay.code || '-R',
    'reverses_payment_id', v_pay.id,
    'reverses_code', v_pay.code,
    'loan_id', v_loan.id,
    'loan_code', v_loan.code,
    'amount', v_pay.amount::text,
    'value_date', v_date,
    'kind', v_pay.kind,
    'entry_id', v_entry -> 'id',
    'entry_number', (v_entry ->> 'number')::bigint,
    'schedule_restored', v_new_sched is not null,
    'loan_reopened', v_reopened,
    'self_approved', p_self_approved,
    'principal_outstanding', v_pos ->> 'principal_outstanding',
    'cash_balance', round(lending.balance_as_of(p_org, '1100', null, null, 1), 2)::text,
    'replayed', false);
end;
$$;

-- ---------------------------------------------------------------------------
-- Permisos de las funciones internas: nadie de la API las ejecuta
-- ---------------------------------------------------------------------------
revoke all on function
  lending.guard_installment(),
  lending.guard_loan(),
  lending.check_payment_allocations(),
  lending.installment_balances(uuid),
  lending.accrued_interest(lending.loan_installments, date, date),
  lending.penalty_calc(uuid, date),
  lending.loan_position_calc(uuid, date),
  lending.prepayment_schedule(text, text, numeric, text, date[], numeric, numeric, numeric, numeric),
  lending.plan_fail(text, text),
  lending.payment_plan(lending.loans, numeric, date, text, text),
  lending.apply_prepayment_schedule(lending.loans, jsonb),
  lending.payment_reversal_problem(lending.payments),
  lending.reverse_payment_core(uuid, uuid, text, boolean, uuid)
  from public, anon, authenticated;


-- =============================================================================
-- 0042_lending_api_payments.sql
-- =============================================================================
-- Kipo Créditos — F4: API de pagos, reversas y mora
-- (docs/creditos/PLAN.md, secciones 5.2, 6.5–6.8, 6.11, 7, 8 y 9.4).
--
-- Vistas de lectura (security_invoker; la RLS de 0041 deja leer a cualquier miembro):
--   v_installments    REDEFINIDA: lo pagado sale de payment_allocations (principal, interés,
--                     comisión); un préstamo liquidado muestra todas sus cuotas pagadas
--   v_loans           REDEFINIDA: el saldo, el atraso y la próxima cuota salen de v_installments,
--                     así que el saldo coincide con loan_position (lo prueba 120_payments)
--   v_loan_detail     + saldo y totales cobrados por componente, # de pagos, último pago
--   v_payments        pagos y reversas (is_reversed, reversed_by_code, importes por componente)
--   v_payment_allocations  cómo se aplicó cada pago, por cuota y componente
--   v_collections_due cuotas vencidas, de hoy y por vencer en 7 días (pantalla Cobros)
--   v_approvals       REDEFINIDA: también reversas de pago
--
-- RPC de escritura (security definer, search_path vacío, llave de idempotencia, rol + aal2 +
-- organización activa ANTES de tocar nada):
--   record_payment            owner / admin / officer / cashier   cuota, abono a capital o liquidación
--   request_payment_reversal  owner / admin / officer / cashier   (ver abajo)
--   decide_approval           REDEFINIDA: además de desembolsos decide reversas de pago
--   set_late_interest         owner (con motivo)                  interruptor de mora (apagada por defecto)
--   waive_penalty             owner (con motivo)                  condona mora pendiente
-- RPC de lectura (sin efectos): preview_payment (mismo reparto que record_payment).
--
-- Reversas (7.1 / 7.2): sin doble control, owner / admin revierten directo con motivo
-- obligatorio y queda self_approved = true; officer / cashier solo SOLICITAN (queda una
-- aprobación pendiente que decide owner / admin). Con doble control activo todas pasan por
-- `approvals` y debe decidir otra persona (LND016).
--
-- Códigos: LND001 caja insuficiente (p. ej. revertir un pago cuyo dinero ya se desembolsó),
-- LND006 datos o estado inválidos, LND011 período cerrado, LND015 reparto o asiento
-- descuadrado, LND016 doble control.
--
-- Requiere 0028–0041 (lending). Idempotente.

-- ---------------------------------------------------------------------------
-- Vistas
-- ---------------------------------------------------------------------------
create or replace view lending_api.v_installments
with (security_invoker = true) as
select
  x.id,
  x.org_id,
  x.loan_id,
  x.loan_code,
  x.schedule_id,
  x.schedule_version,
  x.number,
  x.due_date,
  x.principal_due,
  x.interest_due,
  x.fee_due,
  x.total_due,
  x.principal_paid,
  x.interest_paid,
  x.fee_paid,
  x.balance_due,
  x.superseded,
  (case
     when x.superseded then 'superseded'
     when x.loan_status not in ('active', 'paid_off', 'written_off') then 'scheduled'
     when x.loan_status = 'paid_off' or x.balance_due = 0 then 'paid'
     when x.due_date < x.today then 'overdue'
     when x.due_date <= x.today + 3 then 'due_soon'
     else 'pending'
   end) as status,
  (case
     when not x.superseded and x.loan_status = 'active' and x.balance_due > 0 and x.due_date < x.today
       then x.today - x.due_date
     else 0
   end)::int as days_past_due
from (
  select
    i.id, i.org_id, i.loan_id, l.code as loan_code, l.status as loan_status,
    i.schedule_id, s.version as schedule_version, i.number, i.due_date,
    i.principal_due, i.interest_due, i.fee_due,
    (i.principal_due + i.interest_due + i.fee_due)::numeric(14,2) as total_due,
    coalesce(pd.principal_paid, 0)::numeric(14,2) as principal_paid,
    coalesce(pd.interest_paid, 0)::numeric(14,2) as interest_paid,
    coalesce(pd.fee_paid, 0)::numeric(14,2) as fee_paid,
    (case when l.status = 'paid_off' then 0
          else i.principal_due + i.interest_due + i.fee_due
               - coalesce(pd.principal_paid, 0) - coalesce(pd.interest_paid, 0) - coalesce(pd.fee_paid, 0)
     end)::numeric(14,2) as balance_due,
    i.superseded,
    (now() at time zone o.timezone)::date as today
  from lending.loan_installments i
  join lending.loans l on l.id = i.loan_id
  join lending.loan_schedules s on s.id = i.schedule_id
  join lending.organizations o on o.id = i.org_id
  left join lateral (
    select
      sum(a.amount) filter (where a.component = 'principal') as principal_paid,
      sum(a.amount) filter (where a.component = 'interest') as interest_paid,
      sum(a.amount) filter (where a.component = 'fee') as fee_paid
    from lending.payment_allocations a
    where a.installment_id = i.id
  ) pd on true
) x;

create or replace view lending_api.v_loans
with (security_invoker = true) as
select
  l.id,
  l.org_id,
  l.code,
  l.client_id,
  c.code as client_code,
  c.full_name as client_name,
  l.plan_id,
  p.name as plan_name,
  l.principal,
  l.method,
  l.frequency,
  l.annual_rate,
  l.term_count,
  l.first_due_date,
  l.origination_fee,
  l.origination_fee_mode,
  l.effective_annual_rate,
  l.segment,
  l.legal_cap_rate,
  l.late_interest_annual,
  l.grace_days,
  l.status,
  l.cancel_kind,
  l.disbursed_on,
  l.created_at,
  l.created_by,
  (select mb.display_name from lending.members mb where mb.org_id = l.org_id and mb.auth_user_id = l.created_by) as created_by_name,
  (case when l.status = 'active' then coalesce(b.principal_outstanding, 0) else 0 end)::numeric(14,2) as principal_outstanding,
  (case when l.status = 'active' then coalesce(b.overdue_count, 0) else 0 end)::int as installments_overdue,
  (case when l.status = 'active' then coalesce(b.days_past_due, 0) else 0 end)::int as days_past_due,
  (case when l.status = 'active' then b.next_due_date end) as next_due_date,
  (case when l.status = 'active' then b.next_amount end)::numeric(14,2) as next_amount,
  l.closed_on
from lending.loans l
join lending.clients c on c.id = l.client_id
left join lending.loan_plans p on p.id = l.plan_id
left join lateral (
  select
    sum(x.principal_due - x.principal_paid) as principal_outstanding,
    count(*) filter (where x.due_date < x.today and x.balance_due > 0) as overdue_count,
    greatest(0, max(x.today) - min(x.due_date) filter (where x.due_date < x.today and x.balance_due > 0)) as days_past_due,
    min(x.due_date) filter (where x.balance_due > 0) as next_due_date,
    (array_agg(x.balance_due order by x.number) filter (where x.balance_due > 0))[1] as next_amount
  from (
    select i.number, i.due_date, i.principal_due, i.principal_paid, i.balance_due,
           (now() at time zone o.timezone)::date as today
    from lending_api.v_installments i
    join lending.organizations o on o.id = i.org_id
    where i.loan_id = l.id and not i.superseded
  ) x
) b on true;

create or replace view lending_api.v_loan_detail
with (security_invoker = true) as
select
  l.id,
  l.org_id,
  l.code,
  l.client_id,
  c.code as client_code,
  c.full_name as client_name,
  c.doc_type as client_doc_type,
  c.doc_masked as client_doc_masked,
  c.phone as client_phone,
  l.plan_id,
  p.name as plan_name,
  l.principal,
  l.method,
  l.frequency,
  l.annual_rate,
  l.term_count,
  l.first_due_date,
  l.origination_fee_pct,
  l.origination_fee_mode,
  l.origination_fee,
  l.effective_annual_rate,
  l.segment,
  l.legal_cap_id,
  l.legal_cap_rate,
  l.legal_cap_on,
  l.late_interest_annual,
  l.grace_days,
  l.status,
  l.cancel_kind,
  l.closed_reason,
  l.purpose,
  l.collateral,
  l.co_signer,
  l.submitted_by,
  l.submitted_at,
  l.approved_by,
  l.approved_at,
  l.approval_reason,
  l.self_approved,
  l.cancelled_by,
  l.cancelled_at,
  l.disbursed_by,
  l.disbursed_on,
  l.disbursement_method,
  l.disbursement_reference,
  l.disbursement_entry_id,
  l.closed_on,
  l.created_at,
  l.created_by,
  l.updated_at,
  o.currency,
  (select mb.display_name from lending.members mb where mb.org_id = l.org_id and mb.auth_user_id = l.created_by) as created_by_name,
  (select mb.display_name from lending.members mb where mb.org_id = l.org_id and mb.auth_user_id = l.submitted_by) as submitted_by_name,
  (select mb.display_name from lending.members mb where mb.org_id = l.org_id and mb.auth_user_id = l.approved_by) as approved_by_name,
  (select mb.display_name from lending.members mb where mb.org_id = l.org_id and mb.auth_user_id = l.disbursed_by) as disbursed_by_name,
  (select mb.display_name from lending.members mb where mb.org_id = l.org_id and mb.auth_user_id = l.cancelled_by) as cancelled_by_name,
  (select e.number from lending.journal_entries e where e.id = l.disbursement_entry_id) as disbursement_entry_number,
  (select a.id from lending.approvals a
    where a.org_id = l.org_id and a.action = 'disburse' and a.target_id = l.id and a.status = 'pending'
    order by a.created_at desc limit 1) as pending_approval_id,
  exists (select 1 from lending.approvals a
    where a.org_id = l.org_id and a.action = 'disburse' and a.target_id = l.id and a.status = 'approved') as disbursement_approved,
  -- F4: cobrado por componente (capital incluye los abonos a capital; reversas restan), saldo
  -- de capital (principal − capital cobrado = saldo de la cartera en el libro) y pagos.
  (case when l.status in ('active', 'paid_off', 'written_off')
        then l.principal - coalesce(t.principal_paid, 0) else l.principal end)::numeric(14,2) as principal_outstanding,
  coalesce(t.principal_paid, 0)::numeric(14,2) as principal_paid_total,
  coalesce(t.interest_paid, 0)::numeric(14,2) as interest_paid_total,
  coalesce(t.penalty_paid, 0)::numeric(14,2) as penalty_paid_total,
  coalesce(t.fee_paid, 0)::numeric(14,2) as fee_paid_total,
  coalesce(t.payments_count, 0)::int as payments_count,
  t.last_payment_on
from lending.loans l
join lending.clients c on c.id = l.client_id
left join lending.loan_plans p on p.id = l.plan_id
join lending.organizations o on o.id = l.org_id
left join lateral (
  select
    (select sum(a.amount) filter (where a.component = 'principal') from lending.payment_allocations a join lending.payments y on y.id = a.payment_id where y.loan_id = l.id) as principal_paid,
    (select sum(a.amount) filter (where a.component = 'interest') from lending.payment_allocations a join lending.payments y on y.id = a.payment_id where y.loan_id = l.id) as interest_paid,
    (select sum(a.amount) filter (where a.component = 'penalty') from lending.payment_allocations a join lending.payments y on y.id = a.payment_id where y.loan_id = l.id) as penalty_paid,
    (select sum(a.amount) filter (where a.component = 'fee') from lending.payment_allocations a join lending.payments y on y.id = a.payment_id where y.loan_id = l.id) as fee_paid,
    (select count(*) from lending.payments y where y.loan_id = l.id and y.reverses_payment_id is null
       and not exists (select 1 from lending.payments r where r.reverses_payment_id = y.id)) as payments_count,
    (select max(y.value_date) from lending.payments y where y.loan_id = l.id and y.reverses_payment_id is null
       and not exists (select 1 from lending.payments r where r.reverses_payment_id = y.id)) as last_payment_on
) t on true;

create or replace view lending_api.v_payments
with (security_invoker = true) as
select
  p.id,
  p.org_id,
  p.code,
  p.seq,
  p.loan_id,
  l.code as loan_code,
  p.client_id,
  c.code as client_code,
  c.full_name as client_name,
  p.amount,
  (case when p.reverses_payment_id is null then p.amount else -p.amount end)::numeric(14,2) as signed_amount,
  p.value_date,
  p.method,
  p.reference,
  p.kind,
  p.prepayment_mode,
  p.reverses_payment_id,
  rp.code as reverses_code,
  exists (select 1 from lending.payments r where r.reverses_payment_id = p.id) as is_reversed,
  (select r.code from lending.payments r where r.reverses_payment_id = p.id) as reversed_by_code,
  (select r.id from lending.payments r where r.reverses_payment_id = p.id) as reversed_by_id,
  p.reason,
  p.self_approved,
  p.approval_id,
  coalesce(t.penalty_amount, 0)::numeric(14,2) as penalty_amount,
  coalesce(t.fee_amount, 0)::numeric(14,2) as fee_amount,
  coalesce(t.interest_amount, 0)::numeric(14,2) as interest_amount,
  coalesce(t.principal_amount, 0)::numeric(14,2) as principal_amount,
  p.snapshot,
  p.created_at,
  p.created_by,
  (select mb.display_name from lending.members mb where mb.org_id = p.org_id and mb.auth_user_id = p.created_by) as recorded_by_name,
  e.number as entry_number
from lending.payments p
join lending.loans l on l.id = p.loan_id
join lending.clients c on c.id = p.client_id
left join lending.payments rp on rp.id = p.reverses_payment_id
left join lending.journal_entries e on e.id = p.journal_entry_id
left join lateral (
  select
    sum(a.amount) filter (where a.component = 'penalty') as penalty_amount,
    sum(a.amount) filter (where a.component = 'fee') as fee_amount,
    sum(a.amount) filter (where a.component = 'interest') as interest_amount,
    sum(a.amount) filter (where a.component = 'principal') as principal_amount
  from lending.payment_allocations a where a.payment_id = p.id
) t on true;

create or replace view lending_api.v_payment_allocations
with (security_invoker = true) as
select
  a.id,
  a.org_id,
  a.payment_id,
  p.code as payment_code,
  p.loan_id,
  a.installment_id,
  i.number as installment_number,
  i.due_date as installment_due_date,
  a.component,
  a.amount,
  (a.installment_id is null) as is_capital_abono,
  a.created_at
from lending.payment_allocations a
join lending.payments p on p.id = a.payment_id
left join lending.loan_installments i on i.id = a.installment_id;

-- Cobros: cuotas vigentes con saldo que ya vencieron, vencen hoy o vencen en los próximos 7
-- días. El importe es lo pendiente de la cuota (capital + interés + comisión); la mora, si
-- aplica, se ve en la posición del préstamo (loan_position).
create or replace view lending_api.v_collections_due
with (security_invoker = true) as
select
  i.id as installment_id,
  i.org_id,
  i.loan_id,
  i.loan_code,
  l.client_id,
  c.code as client_code,
  c.full_name as client_name,
  c.phone as client_phone,
  i.number,
  i.due_date,
  i.principal_due,
  i.interest_due,
  i.fee_due,
  i.principal_paid,
  i.interest_paid,
  i.fee_paid,
  i.balance_due,
  i.days_past_due,
  (i.due_date - (now() at time zone o.timezone)::date)::int as days_until_due,
  (case
     when i.due_date < (now() at time zone o.timezone)::date then 'overdue'
     when i.due_date = (now() at time zone o.timezone)::date then 'due_today'
     else 'due_soon'
   end) as bucket,
  l.created_by,
  (select mb.display_name from lending.members mb where mb.org_id = l.org_id and mb.auth_user_id = l.created_by) as created_by_name,
  l.late_interest_annual
from lending_api.v_installments i
join lending.loans l on l.id = i.loan_id
join lending.clients c on c.id = l.client_id
join lending.organizations o on o.id = i.org_id
where l.status = 'active'
  and not i.superseded
  and i.balance_due > 0
  and i.due_date <= (now() at time zone o.timezone)::date + 7;

create or replace view lending_api.v_approvals
with (security_invoker = true) as
select
  a.id,
  a.org_id,
  a.action,
  a.target_id,
  a.status,
  a.payload,
  a.requested_by,
  (select mb.display_name from lending.members mb where mb.org_id = a.org_id and mb.auth_user_id = a.requested_by) as requested_by_name,
  a.decided_by,
  (select mb.display_name from lending.members mb where mb.org_id = a.org_id and mb.auth_user_id = a.decided_by) as decided_by_name,
  a.decided_at,
  a.reason,
  a.created_at,
  l.code as loan_code,
  l.principal as loan_principal,
  c.full_name as client_name,
  pm.code as payment_code,
  pm.amount as payment_amount
from lending.approvals a
left join lending.payments pm on a.action = 'reverse_payment' and pm.id = a.target_id
left join lending.loans l on l.id = case a.action when 'disburse' then a.target_id when 'reverse_payment' then pm.loan_id end
left join lending.clients c on c.id = l.client_id
where lending.has_role(a.org_id, array['owner', 'admin', 'auditor']);

revoke all on lending_api.v_installments, lending_api.v_loans, lending_api.v_loan_detail, lending_api.v_payments,
              lending_api.v_payment_allocations, lending_api.v_collections_due, lending_api.v_approvals
  from public, anon, authenticated;
grant select on lending_api.v_installments, lending_api.v_loans, lending_api.v_loan_detail, lending_api.v_payments,
                lending_api.v_payment_allocations, lending_api.v_collections_due, lending_api.v_approvals
  to authenticated;

-- ---------------------------------------------------------------------------
-- preview_payment (lectura): el MISMO reparto que record_payment, sin efectos
-- ---------------------------------------------------------------------------
create or replace function lending_api.preview_payment(
  p_org_id          uuid,
  p_loan_id         uuid,
  p_amount          numeric,
  p_value_date      date default null,
  p_kind            text default 'installment',
  p_prepayment_mode text default null
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_loan lending.loans;
  v_date date;
  v_plan jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin', 'officer', 'cashier']);
  perform lending.assert_org_active(p_org_id);

  select * into v_loan from lending.loans l where l.id = p_loan_id and l.org_id = p_org_id;
  if not found then
    perform lending.fail('LND006', 'El préstamo no existe en esta organización.');
  end if;
  v_date := coalesce(p_value_date, lending.org_today(p_org_id));
  v_plan := lending.payment_plan(v_loan, p_amount, v_date, p_kind, p_prepayment_mode);

  return v_plan || jsonb_build_object(
    'client_name', (select c.full_name from lending.clients c where c.id = v_loan.client_id),
    'loan_code', v_loan.code,
    'position', lending.loan_position_calc(v_loan.id, v_date));
end;
$$;

-- ---------------------------------------------------------------------------
-- record_payment
-- ---------------------------------------------------------------------------
-- p_kind: 'installment' (cuota; el excedente va a las cuotas siguientes), 'prepayment' (abono
-- a capital con p_prepayment_mode reduce_term | reduce_installment) o 'payoff' (liquidación:
-- el monto debe ser exactamente el payoff_amount de la fecha valor).
-- Orden de bloqueos (igual que disburse_loan): llave de idempotencia → candado de caja por
-- organización → préstamo `for update`. Dos pagos simultáneos del mismo préstamo se
-- serializan y el segundo ya ve lo pagado por el primero.
create or replace function lending_api.record_payment(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_loan_id           uuid,
  p_amount            numeric,
  p_value_date        date,
  p_method            text default 'cash',
  p_reference         text default null,
  p_kind              text default 'installment',
  p_prepayment_mode   text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_loan lending.loans;
  v_plan jsonb;
  v_ref text := nullif(btrim(coalesce(p_reference, '')), '');
  v_n bigint;
  v_code text;
  v_pay uuid := gen_random_uuid();
  v_client_name text;
  v_entry jsonb;
  v_sched uuid := null;
  v_kind text;
  v_pos jsonb;
  v_snapshot jsonb;
  v_alloc jsonb;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin', 'officer', 'cashier']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'record_payment');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  if p_method is null or p_method not in ('cash', 'transfer', 'deposit', 'other') then
    perform lending.fail('LND006', 'El método debe ser efectivo, transferencia, depósito u otro.');
  end if;
  if v_ref is not null and char_length(v_ref) > 120 then
    perform lending.fail('LND006', 'La referencia admite hasta 120 caracteres.');
  end if;
  if not exists (select 1 from lending.loans l where l.id = p_loan_id and l.org_id = p_org_id) then
    perform lending.fail('LND006', 'El préstamo no existe en esta organización.');
  end if;

  perform lending.lock_cash(p_org_id);
  select * into v_loan from lending.loans l where l.id = p_loan_id and l.org_id = p_org_id for update;

  v_plan := lending.payment_plan(v_loan, p_amount, p_value_date, p_kind, p_prepayment_mode);
  if not (v_plan ->> 'ok')::boolean then
    perform lending.fail(v_plan ->> 'problem_code', v_plan ->> 'problem');
  end if;
  v_kind := v_plan ->> 'kind';

  update lending.counters set next = next + 1
   where org_id = p_org_id and kind = 'receipt'
  returning next - 1 into v_n;
  if v_n is null then
    perform lending.fail('LND007', 'La organización no tiene contador de recibos.');
  end if;
  v_code := 'RC-' || lpad(v_n::text, 6, '0');

  select c.full_name into v_client_name from lending.clients c where c.id = v_loan.client_id;

  -- post_entry valida período cerrado y balance (LND011 / LND015).
  v_entry := lending.post_entry(
    p_org_id, p_value_date,
    'Pago ' || v_code || ' ' || v_loan.code || ' — ' || v_client_name,
    'payment', v_pay, v_plan -> 'entry_lines');

  insert into lending.payment_allocations (org_id, payment_id, installment_id, component, amount)
  select p_org_id, v_pay, nullif(e ->> 'installment_id', '')::uuid, e ->> 'component', (e ->> 'amount')::numeric
  from jsonb_array_elements(v_plan -> 'allocations') e;

  if v_kind = 'prepayment' then
    v_sched := lending.apply_prepayment_schedule(v_loan, v_plan);
  end if;

  if (v_plan ->> 'closes_loan')::boolean then
    update lending.loans set status = 'paid_off', closed_on = p_value_date, updated_at = now(), updated_by = auth.uid()
     where id = v_loan.id;
  end if;

  v_pos := lending.loan_position_calc(v_loan.id, p_value_date);
  v_snapshot := jsonb_build_object(
    'as_of', p_value_date,
    'principal_outstanding', v_pos ->> 'principal_outstanding',
    'payoff_amount', v_pos ->> 'payoff_amount',
    'penalty_due', v_pos ->> 'penalty_due',
    'days_past_due', v_pos -> 'days_past_due',
    'next_installment', v_pos -> 'next_installment',
    'loan_status', case when (v_plan ->> 'closes_loan')::boolean then 'paid_off' else 'active' end,
    'to_due', v_plan ->> 'to_due',
    'to_advance', v_plan ->> 'to_advance',
    'to_capital', v_plan ->> 'to_capital',
    'new_schedule', case when v_kind = 'prepayment' then jsonb_build_object(
        'start_number', v_plan #> '{new_schedule,start_number}',
        'installments_before', v_plan #> '{new_schedule,installments_before}',
        'installments_after', v_plan #> '{new_schedule,installments_after}',
        'first_payment_before', v_plan #> '{new_schedule,first_payment_before}',
        'first_payment_after', v_plan #> '{new_schedule,first_payment_after}',
        'interest_split', v_plan #> '{new_schedule,interest_split}',
        'interest_saved', v_plan #> '{new_schedule,interest_saved}') end);

  insert into lending.payments (
    id, org_id, code, loan_id, client_id, amount, value_date, method, reference, kind, prepayment_mode,
    self_approved, schedule_id, journal_entry_id, snapshot, created_by)
  values (
    v_pay, p_org_id, v_code, v_loan.id, v_loan.client_id, p_amount, p_value_date, p_method, v_ref, v_kind,
    case when v_kind = 'prepayment' then p_prepayment_mode end,
    false, v_sched, (v_entry ->> 'id')::uuid, v_snapshot, auth.uid());

  select coalesce(jsonb_agg(jsonb_build_object(
           'installment_id', nullif(e ->> 'installment_id', ''),
           'number', e -> 'number', 'due_date', e -> 'due_date',
           'component', e ->> 'component', 'amount', e ->> 'amount',
           'is_capital_abono', coalesce((e ->> 'is_capital_abono')::boolean, false))), '[]'::jsonb)
    into v_alloc
  from jsonb_array_elements(v_plan -> 'allocations') e;

  v_result := jsonb_build_object(
    'payment_id', v_pay,
    'code', v_code,
    'loan_id', v_loan.id,
    'loan_code', v_loan.code,
    'client_name', v_client_name,
    'kind', v_kind,
    'prepayment_mode', case when v_kind = 'prepayment' then p_prepayment_mode end,
    'amount', round(p_amount, 2)::text,
    'value_date', p_value_date,
    'allocations', v_alloc,
    'totals', v_plan -> 'totals',
    'to_due', v_plan ->> 'to_due',
    'to_advance', v_plan ->> 'to_advance',
    'to_capital', v_plan ->> 'to_capital',
    'principal_before', v_plan ->> 'principal_before',
    'principal_after', v_pos ->> 'principal_outstanding',
    'closes_loan', (v_plan ->> 'closes_loan')::boolean,
    'converted_to_payoff', coalesce((v_plan ->> 'converted_to_payoff')::boolean, false),
    'new_schedule', v_plan -> 'new_schedule',
    'next_installment', v_pos -> 'next_installment',
    'entry_id', v_entry -> 'id',
    'entry_number', (v_entry ->> 'number')::bigint,
    'cash_balance', round(lending.balance_as_of(p_org_id, '1100', null, null, 1), 2)::text,
    'replayed', false);

  perform lending.audit(p_org_id, 'record_payment', 'payments', v_pay, null,
    jsonb_build_object('code', v_code, 'loan', v_loan.code, 'kind', v_kind, 'mode', p_prepayment_mode,
                       'amount', round(p_amount, 2)::text, 'value_date', p_value_date, 'method', p_method,
                       'totals', v_plan -> 'totals', 'closes_loan', (v_plan ->> 'closes_loan')::boolean,
                       'entry_number', (v_entry ->> 'number')::bigint));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'record_payment', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- request_payment_reversal
-- ---------------------------------------------------------------------------
create or replace function lending_api.request_payment_reversal(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_payment_id        uuid,
  p_reason            text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_reason text;
  v_pay lending.payments;
  v_problem text;
  v_dual boolean;
  v_direct boolean;
  v_appr uuid;
  v_loan_code text;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin', 'officer', 'cashier']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'request_payment_reversal');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  v_reason := lending.require_reason(p_reason, 'revertir el pago');
  perform lending.lock_cash(p_org_id);

  select * into v_pay from lending.payments p where p.id = p_payment_id and p.org_id = p_org_id;
  if not found then
    perform lending.fail('LND006', 'El pago no existe en esta organización.');
  end if;
  v_problem := lending.payment_reversal_problem(v_pay);
  if v_problem is not null then
    perform lending.fail('LND006', v_problem);
  end if;

  v_dual := coalesce((select (o.settings ->> 'dual_control')::boolean from lending.organizations o where o.id = p_org_id), false);
  v_direct := not v_dual and lending.has_role(p_org_id, array['owner', 'admin']);

  if v_direct then
    -- Un solo operador: reversa directa con motivo, registrada como auto-aprobada.
    v_result := lending.reverse_payment_core(p_org_id, p_payment_id, v_reason, true, null)
                || jsonb_build_object('status', 'reversed');
  else
    select a.id into v_appr from lending.approvals a
    where a.org_id = p_org_id and a.action = 'reverse_payment' and a.target_id = p_payment_id and a.status = 'pending'
    limit 1;
    if v_appr is null then
      select l.code into v_loan_code from lending.loans l where l.id = v_pay.loan_id;
      insert into lending.approvals (org_id, action, target_id, payload, status, requested_by, created_by)
      values (p_org_id, 'reverse_payment', p_payment_id,
              jsonb_build_object('payment_code', v_pay.code, 'amount', v_pay.amount::text, 'loan_code', v_loan_code,
                                 'kind', v_pay.kind, 'value_date', v_pay.value_date, 'reason', v_reason),
              'pending', auth.uid(), auth.uid())
      returning id into v_appr;
      perform lending.audit(p_org_id, 'request_payment_reversal', 'approvals', v_appr, null,
        jsonb_build_object('payment', v_pay.code, 'amount', v_pay.amount::text, 'reason', v_reason));
    end if;
    v_result := jsonb_build_object('status', 'approval_requested', 'approval_id', v_appr,
                                   'payment_id', p_payment_id, 'code', v_pay.code, 'replayed', false);
  end if;

  perform lending.idem_end(p_org_id, p_idempotency_key, 'request_payment_reversal', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- decide_approval (F3: desembolsos; F4: también reversas de pago)
-- ---------------------------------------------------------------------------
create or replace function lending_api.decide_approval(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_approval_id       uuid,
  p_approve           boolean,
  p_reason            text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_appr lending.approvals;
  v_loan lending.loans;
  v_pay lending.payments;
  v_dual boolean;
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
  v_self boolean;
  v_problem text;
  v_rev jsonb := null;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'decide_approval');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;
  if p_approve is null then
    perform lending.fail('LND006', 'Indica si apruebas o rechazas.');
  end if;
  if v_reason is not null and char_length(v_reason) > 500 then
    perform lending.fail('LND006', 'El motivo admite hasta 500 caracteres.');
  end if;
  if not p_approve then
    v_reason := lending.require_reason(p_reason, 'rechazar la aprobación');
  end if;

  select * into v_appr from lending.approvals a where a.id = p_approval_id and a.org_id = p_org_id for update;
  if not found then
    perform lending.fail('LND006', 'La aprobación no existe en esta organización.');
  end if;
  if v_appr.status <> 'pending' then
    perform lending.fail('LND006', format('Esa aprobación ya fue decidida (%s).', v_appr.status));
  end if;
  if v_appr.action not in ('disburse', 'reverse_payment') then
    perform lending.fail('LND006', 'Este tipo de aprobación todavía no está disponible.');
  end if;

  v_dual := coalesce((select (o.settings ->> 'dual_control')::boolean from lending.organizations o where o.id = p_org_id), false);
  v_self := v_appr.requested_by is not distinct from auth.uid();
  if v_dual and v_self then
    perform lending.fail('LND016', 'Con doble control activo, la aprobación debe decidirla otra persona distinta de quien la solicitó.');
  end if;

  if p_approve and v_appr.action = 'disburse' then
    select * into v_loan from lending.loans l where l.id = v_appr.target_id and l.org_id = p_org_id;
    if not found or v_loan.status <> 'approved' then
      perform lending.fail('LND006', 'El préstamo ya no está en estado aprobado: esta solicitud no se puede aprobar.');
    end if;
  elsif p_approve and v_appr.action = 'reverse_payment' then
    perform lending.lock_cash(p_org_id);
    select * into v_pay from lending.payments p where p.id = v_appr.target_id and p.org_id = p_org_id;
    if not found then
      perform lending.fail('LND006', 'El pago ya no existe en esta organización.');
    end if;
    v_problem := lending.payment_reversal_problem(v_pay);
    if v_problem is not null then
      perform lending.fail('LND006', v_problem);
    end if;
  end if;

  update lending.approvals set status = case when p_approve then 'approved' else 'rejected' end,
                               decided_by = auth.uid(), decided_at = now(), reason = v_reason
   where id = v_appr.id;

  if p_approve and v_appr.action = 'reverse_payment' then
    v_rev := lending.reverse_payment_core(
      p_org_id, v_appr.target_id, coalesce(v_appr.payload ->> 'reason', v_reason), v_self, v_appr.id);
  end if;

  v_result := jsonb_build_object('approval_id', v_appr.id, 'status', case when p_approve then 'approved' else 'rejected' end,
                                 'self_approved', v_self, 'replayed', false);
  if v_rev is not null then
    v_result := v_result || jsonb_build_object('reversal', v_rev);
  end if;
  perform lending.audit(p_org_id, 'decide_approval', 'approvals', v_appr.id,
    jsonb_build_object('status', 'pending'),
    jsonb_build_object('status', case when p_approve then 'approved' else 'rejected' end, 'action', v_appr.action,
                       'target_id', v_appr.target_id, 'reason', v_reason, 'self_approved', v_self));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'decide_approval', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- Mora (6.11): interruptor y condonación (solo owner, con motivo)
-- ---------------------------------------------------------------------------
-- Encenderla fija `late_interest_enabled_on` = hoy: la mora nunca se calcula por días
-- anteriores. Apagarla deja de calcular desde ese momento (lo ya cobrado no se toca) y borra la
-- fecha: al volver a encenderla la cuenta empieza otra vez desde ese día.
create or replace function lending_api.set_late_interest(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_enabled           boolean,
  p_reason            text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_reason text;
  v_org lending.organizations;
  v_today date;
  v_was boolean;
  v_new jsonb;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'set_late_interest');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;
  if p_enabled is null then
    perform lending.fail('LND006', 'Indica si activas o desactivas el interés moratorio.');
  end if;
  v_reason := lending.require_reason(p_reason, case when p_enabled then 'activar el interés moratorio' else 'desactivar el interés moratorio' end);

  select * into v_org from lending.organizations o where o.id = p_org_id for update;
  v_was := coalesce((v_org.settings ->> 'late_interest_enabled')::boolean, false);
  if v_was = p_enabled then
    perform lending.fail('LND006', case when p_enabled then 'El interés moratorio ya está activado.' else 'El interés moratorio ya está desactivado.' end);
  end if;

  v_today := lending.org_today(p_org_id);
  v_new := v_org.settings || jsonb_build_object(
    'late_interest_enabled', p_enabled,
    'late_interest_enabled_on', case when p_enabled then to_jsonb(v_today::text) else 'null'::jsonb end);
  update lending.organizations set settings = v_new where id = p_org_id;

  v_result := jsonb_build_object('org_id', p_org_id, 'late_interest_enabled', p_enabled,
                                 'late_interest_enabled_on', case when p_enabled then v_today end, 'replayed', false);
  perform lending.audit(p_org_id, 'set_late_interest', 'organizations', p_org_id,
    jsonb_build_object('late_interest_enabled', v_was, 'late_interest_enabled_on', v_org.settings -> 'late_interest_enabled_on'),
    jsonb_build_object('late_interest_enabled', p_enabled, 'late_interest_enabled_on', v_new -> 'late_interest_enabled_on',
                       'reason', v_reason));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'set_late_interest', v_result);
  return v_result;
end;
$$;

-- Condona mora PENDIENTE de un préstamo (la más antigua primero). No mueve el libro: la mora
-- pendiente nunca se reconoció como ingreso (base de efectivo). Para devolver mora ya cobrada
-- se revierte el pago.
create or replace function lending_api.waive_penalty(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_loan_id           uuid,
  p_amount            numeric,
  p_reason            text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_reason text;
  v_loan lending.loans;
  v_today date;
  v_total numeric := 0;
  v_left numeric;
  v_take numeric;
  r record;
  v_n int := 0;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'waive_penalty');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;
  perform lending.assert_amount(p_amount, 'El monto a condonar');
  v_reason := lending.require_reason(p_reason, 'condonar mora');

  if not exists (select 1 from lending.loans l where l.id = p_loan_id and l.org_id = p_org_id) then
    perform lending.fail('LND006', 'El préstamo no existe en esta organización.');
  end if;
  select * into v_loan from lending.loans l where l.id = p_loan_id and l.org_id = p_org_id for update;
  if v_loan.status <> 'active' then
    perform lending.fail('LND006', format('Solo se condona mora de préstamos activos (este está %s).', v_loan.status));
  end if;

  v_today := lending.org_today(p_org_id);
  select coalesce(sum(pc.penalty_due), 0) into v_total from lending.penalty_calc(p_loan_id, v_today) pc;
  if v_total <= 0 then
    perform lending.fail('LND006', 'Este préstamo no tiene mora pendiente a hoy.');
  end if;
  if p_amount > v_total then
    perform lending.fail('LND006', format('La mora pendiente a hoy es $%s: no se puede condonar más.', to_char(v_total, 'FM999999999990.00')));
  end if;

  v_left := p_amount;
  for r in select * from lending.penalty_calc(p_loan_id, v_today) pc where pc.penalty_due > 0 order by pc.inst_number loop
    exit when v_left <= 0;
    v_take := least(v_left, r.penalty_due);
    insert into lending.penalty_waivers (org_id, loan_id, installment_id, amount, as_of, reason, created_by)
    values (p_org_id, p_loan_id, r.inst_id, v_take, v_today, v_reason, auth.uid());
    v_left := v_left - v_take;
    v_n := v_n + 1;
  end loop;

  v_result := jsonb_build_object('loan_id', p_loan_id, 'code', v_loan.code, 'waived', round(p_amount, 2)::text,
                                 'penalty_due_after', round(v_total - p_amount, 2)::text, 'installments', v_n, 'replayed', false);
  perform lending.audit(p_org_id, 'waive_penalty', 'loans', p_loan_id, null,
    jsonb_build_object('loan', v_loan.code, 'amount', round(p_amount, 2)::text, 'penalty_due_before', round(v_total, 2)::text, 'reason', v_reason));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'waive_penalty', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- Permisos
-- ---------------------------------------------------------------------------
revoke all on function lending_api.preview_payment(uuid, uuid, numeric, date, text, text) from public, anon, authenticated;
revoke all on function lending_api.record_payment(uuid, uuid, uuid, numeric, date, text, text, text, text) from public, anon, authenticated;
revoke all on function lending_api.request_payment_reversal(uuid, uuid, uuid, text) from public, anon, authenticated;
revoke all on function lending_api.decide_approval(uuid, uuid, uuid, boolean, text) from public, anon, authenticated;
revoke all on function lending_api.set_late_interest(uuid, uuid, boolean, text) from public, anon, authenticated;
revoke all on function lending_api.waive_penalty(uuid, uuid, uuid, numeric, text) from public, anon, authenticated;

grant execute on function lending_api.preview_payment(uuid, uuid, numeric, date, text, text) to authenticated;
grant execute on function lending_api.record_payment(uuid, uuid, uuid, numeric, date, text, text, text, text) to authenticated;
grant execute on function lending_api.request_payment_reversal(uuid, uuid, uuid, text) to authenticated;
grant execute on function lending_api.decide_approval(uuid, uuid, uuid, boolean, text) to authenticated;
grant execute on function lending_api.set_late_interest(uuid, uuid, boolean, text) to authenticated;
grant execute on function lending_api.waive_penalty(uuid, uuid, uuid, numeric, text) to authenticated;


commit;
