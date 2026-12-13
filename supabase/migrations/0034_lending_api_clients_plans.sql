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
