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
