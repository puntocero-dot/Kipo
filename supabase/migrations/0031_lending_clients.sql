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
