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
