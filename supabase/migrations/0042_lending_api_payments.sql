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
