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
