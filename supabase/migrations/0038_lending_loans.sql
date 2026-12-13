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
