// Wrappers de pagos (lending_api): RPC preview_payment, record_payment,
// request_payment_reversal, set_late_interest, waive_penalty y las vistas
// v_payments, v_payment_allocations y v_collections_due. Sin aritmética de dinero.
import type {
  CollectionRow,
  PaymentAllocationRow,
  PaymentKind,
  PaymentPlan,
  PaymentResult,
  PaymentRow,
  PenaltyWaiverResult,
  PrepaymentMode,
  ReversalResult,
} from '../types';
import { newIdempotencyKey, rpc, selectView } from './client';
import { numText } from './normalize';

export interface PaymentInput {
  loanId: string;
  amount: string;
  valueDate: string;
  kind: PaymentKind;
  mode?: PrepaymentMode | null;
  method?: 'cash' | 'transfer' | 'deposit' | 'other';
  reference?: string;
}

export function previewPayment(orgId: string, input: PaymentInput): Promise<PaymentPlan> {
  return rpc<PaymentPlan>('preview_payment', {
    p_org_id: orgId,
    p_loan_id: input.loanId,
    p_amount: input.amount,
    p_value_date: input.valueDate,
    p_kind: input.kind,
    p_prepayment_mode: input.kind === 'prepayment' ? input.mode ?? null : null,
  });
}

export function recordPayment(orgId: string, input: PaymentInput, idempotencyKey: string = newIdempotencyKey()): Promise<PaymentResult> {
  return rpc<PaymentResult>('record_payment', {
    p_org_id: orgId,
    p_idempotency_key: idempotencyKey,
    p_loan_id: input.loanId,
    p_amount: input.amount,
    p_value_date: input.valueDate,
    p_method: input.method ?? 'cash',
    p_reference: input.reference?.trim() || null,
    p_kind: input.kind,
    p_prepayment_mode: input.kind === 'prepayment' ? input.mode ?? null : null,
  });
}

export function requestPaymentReversal(orgId: string, paymentId: string, reason: string, idempotencyKey: string = newIdempotencyKey()) {
  return rpc<ReversalResult>('request_payment_reversal', {
    p_org_id: orgId,
    p_idempotency_key: idempotencyKey,
    p_payment_id: paymentId,
    p_reason: reason.trim(),
  });
}

export function setLateInterest(orgId: string, enabled: boolean, reason: string, idempotencyKey: string = newIdempotencyKey()) {
  return rpc<{ org_id: string; late_interest_enabled: boolean; late_interest_enabled_on: string | null; replayed: boolean }>('set_late_interest', {
    p_org_id: orgId,
    p_idempotency_key: idempotencyKey,
    p_enabled: enabled,
    p_reason: reason.trim(),
  });
}

export function waivePenalty(orgId: string, loanId: string, amount: string, reason: string, idempotencyKey: string = newIdempotencyKey()) {
  return rpc<PenaltyWaiverResult>('waive_penalty', {
    p_org_id: orgId,
    p_idempotency_key: idempotencyKey,
    p_loan_id: loanId,
    p_amount: amount,
    p_reason: reason.trim(),
  });
}

function normalizePayment(r: PaymentRow): PaymentRow {
  return {
    ...r,
    amount: numText(r.amount),
    signed_amount: numText(r.signed_amount),
    penalty_amount: numText(r.penalty_amount),
    fee_amount: numText(r.fee_amount),
    interest_amount: numText(r.interest_amount),
    principal_amount: numText(r.principal_amount),
  };
}

// Pagos (y reversas) de un préstamo, el más reciente primero.
export async function listLoanPayments(orgId: string, loanId: string): Promise<PaymentRow[]> {
  const rows = await selectView<PaymentRow>('v_payments', (q) =>
    q.eq('org_id', orgId).eq('loan_id', loanId).order('seq', { ascending: false }).limit(200),
  );
  return rows.map(normalizePayment);
}

export async function getPayment(orgId: string, paymentId: string): Promise<PaymentRow | null> {
  const rows = await selectView<PaymentRow>('v_payments', (q) => q.eq('org_id', orgId).eq('id', paymentId).limit(1));
  return rows[0] ? normalizePayment(rows[0]) : null;
}

export async function listPaymentAllocations(orgId: string, paymentId: string): Promise<PaymentAllocationRow[]> {
  const rows = await selectView<PaymentAllocationRow>('v_payment_allocations', (q) =>
    q.eq('org_id', orgId).eq('payment_id', paymentId).order('installment_number', { ascending: true, nullsFirst: false }),
  );
  return rows.map((r) => ({ ...r, amount: numText(r.amount) }));
}

// Cuotas por cobrar: vencidas, de hoy y de los próximos 7 días.
export async function listCollections(orgId: string): Promise<CollectionRow[]> {
  const rows = await selectView<CollectionRow>('v_collections_due', (q) =>
    q.eq('org_id', orgId).order('due_date', { ascending: true }).limit(500),
  );
  return rows.map((r) => ({ ...r, balance_due: numText(r.balance_due) }));
}

// Solicitudes de reversa pendientes (owner / admin / auditor leen v_approvals).
export interface PendingReversal {
  id: string;
  target_id: string;
  loan_code: string | null;
  payment_code: string | null;
  payment_amount: string | null;
  requested_by_name: string | null;
  created_at: string;
  payload: { reason?: string } | null;
}

export async function listPendingReversals(orgId: string, loanCode?: string): Promise<PendingReversal[]> {
  const rows = await selectView<PendingReversal>('v_approvals', (q) => {
    let query = q.eq('org_id', orgId).eq('action', 'reverse_payment').eq('status', 'pending');
    if (loanCode) query = query.eq('loan_code', loanCode);
    return query.order('created_at', { ascending: false }).limit(50);
  });
  return rows.map((r) => ({ ...r, payment_amount: r.payment_amount == null ? null : numText(r.payment_amount) }));
}
