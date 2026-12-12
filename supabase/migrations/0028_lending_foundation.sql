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
