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
