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
