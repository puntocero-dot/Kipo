// Wrappers de préstamos (lending_api): vistas v_loans / v_loan_detail /
// v_installments / v_audit_log y RPC create_loan, submit_loan, approve_loan,
// reject_loan, cancel_loan, preview_disbursement, disburse_loan,
// decide_approval, loan_position y portfolio_summary.
import type {
  AuditEntry,
  DisbursementMethod,
  DisbursementPreview,
  DisbursementResult,
  LoanDetail,
  LoanInstallment,
  LoanPosition,
  LoanStatus,
  LoanSummary,
  PortfolioSummary,
} from '../types';
import { newIdempotencyKey, rpc, selectView } from './client';
import { numText, numTextOrNull } from './normalize';

function normalizeSummary<T extends Record<string, any>>(r: T): T {
  return {
    ...r,
    principal: numText(r.principal),
    annual_rate: numText(r.annual_rate),
    origination_fee: numText(r.origination_fee),
    effective_annual_rate: numText(r.effective_annual_rate),
    legal_cap_rate: numText(r.legal_cap_rate),
    late_interest_annual: numText(r.late_interest_annual),
  };
}

export async function listLoans(orgId: string, status?: LoanStatus | null): Promise<LoanSummary[]> {
  const rows = await selectView<LoanSummary>('v_loans', (q) => {
    let query = q.eq('org_id', orgId);
    if (status) query = query.eq('status', status);
    return query.order('created_at', { ascending: false }).limit(300);
  });
  return rows.map((r) => ({
    ...normalizeSummary(r),
    principal_outstanding: numText(r.principal_outstanding),
    next_amount: numTextOrNull(r.next_amount),
  }));
}

export async function getLoanDetail(orgId: string, loanId: string): Promise<LoanDetail | null> {
  const rows = await selectView<LoanDetail>('v_loan_detail', (q) => q.eq('org_id', orgId).eq('id', loanId).limit(1));
  const r = rows[0];
  if (!r) return null;
  return {
    ...normalizeSummary(r),
    origination_fee_pct: numText(r.origination_fee_pct),
    legal_cap_on: r.legal_cap_on,
    principal_outstanding: numText(r.principal_outstanding),
    principal_paid_total: numText(r.principal_paid_total),
    interest_paid_total: numText(r.interest_paid_total),
    penalty_paid_total: numText(r.penalty_paid_total),
    fee_paid_total: numText(r.fee_paid_total),
  };
}

export async function listInstallments(orgId: string, loanId: string): Promise<LoanInstallment[]> {
  const rows = await selectView<LoanInstallment>('v_installments', (q) =>
    q.eq('org_id', orgId).eq('loan_id', loanId).eq('superseded', false).order('number', { ascending: true }),
  );
  return rows.map((r) => ({
    ...r,
    principal_due: numText(r.principal_due),
    interest_due: numText(r.interest_due),
    fee_due: numText(r.fee_due),
    total_due: numText(r.total_due),
    principal_paid: numText(r.principal_paid),
    interest_paid: numText(r.interest_paid),
    fee_paid: numText(r.fee_paid),
    balance_due: numText(r.balance_due),
  }));
}

// Bitácora del préstamo: solo los eventos con nombre de operación (los
// registros genéricos por fila y las cuotas quedan fuera). Solo owner / admin /
// auditor la pueden leer (RLS).
export async function listLoanAudit(orgId: string, loanId: string): Promise<AuditEntry[]> {
  const rows = await selectView<AuditEntry>('v_audit_log', (q) =>
    q.eq('org_id', orgId).eq('entity', 'loans').eq('entity_id', loanId).order('at', { ascending: false }).limit(100),
  );
  return rows.filter((r) => !['insert', 'update', 'delete'].includes(r.action));
}

export interface LoanTermsInput {
  principal: string;
  termCount: number;
  firstDueDate: string;
  purpose?: string;
}

export function createLoan(
  orgId: string,
  clientId: string,
  planId: string,
  terms: LoanTermsInput,
  idempotencyKey: string = newIdempotencyKey(),
): Promise<{ loan_id: string; code: string; status: LoanStatus; effective_annual_rate: string; replayed: boolean }> {
  const payload: Record<string, unknown> = {
    principal: terms.principal,
    term_count: terms.termCount,
    first_due_date: terms.firstDueDate,
  };
  if (terms.purpose && terms.purpose.trim()) payload.purpose = terms.purpose.trim();
  return rpc('create_loan', {
    p_org_id: orgId,
    p_idempotency_key: idempotencyKey,
    p_client_id: clientId,
    p_plan_id: planId,
    p_terms: payload,
  });
}

export function submitLoan(orgId: string, loanId: string, idempotencyKey: string = newIdempotencyKey()) {
  return rpc<{ loan_id: string; status: LoanStatus; replayed: boolean }>('submit_loan', {
    p_org_id: orgId,
    p_idempotency_key: idempotencyKey,
    p_loan_id: loanId,
  });
}

export function approveLoan(orgId: string, loanId: string, reason: string, idempotencyKey: string = newIdempotencyKey()) {
  return rpc<{ loan_id: string; status: LoanStatus; self_approved: boolean; replayed: boolean }>('approve_loan', {
    p_org_id: orgId,
    p_idempotency_key: idempotencyKey,
    p_loan_id: loanId,
    p_reason: reason.trim() || null,
  });
}

export function rejectLoan(orgId: string, loanId: string, reason: string, idempotencyKey: string = newIdempotencyKey()) {
  return rpc<{ loan_id: string; status: LoanStatus; replayed: boolean }>('reject_loan', {
    p_org_id: orgId,
    p_idempotency_key: idempotencyKey,
    p_loan_id: loanId,
    p_reason: reason.trim(),
  });
}

export function cancelLoan(orgId: string, loanId: string, reason: string, idempotencyKey: string = newIdempotencyKey()) {
  return rpc<{ loan_id: string; status: LoanStatus; replayed: boolean }>('cancel_loan', {
    p_org_id: orgId,
    p_idempotency_key: idempotencyKey,
    p_loan_id: loanId,
    p_reason: reason.trim(),
  });
}

export function previewDisbursement(orgId: string, loanId: string, disbursedOn: string): Promise<DisbursementPreview> {
  return rpc<DisbursementPreview>('preview_disbursement', { p_org_id: orgId, p_loan_id: loanId, p_disbursed_on: disbursedOn });
}

export function disburseLoan(
  orgId: string,
  loanId: string,
  input: { disbursedOn: string; method: DisbursementMethod; reference: string; reason: string },
  idempotencyKey: string = newIdempotencyKey(),
): Promise<DisbursementResult> {
  return rpc<DisbursementResult>('disburse_loan', {
    p_org_id: orgId,
    p_idempotency_key: idempotencyKey,
    p_loan_id: loanId,
    p_disbursed_on: input.disbursedOn,
    p_method: input.method,
    p_reference: input.reference.trim() || null,
    p_reason: input.reason.trim() || null,
  });
}

export function decideApproval(
  orgId: string,
  approvalId: string,
  approve: boolean,
  reason: string,
  idempotencyKey: string = newIdempotencyKey(),
) {
  return rpc<{ approval_id: string; status: 'approved' | 'rejected'; replayed: boolean }>('decide_approval', {
    p_org_id: orgId,
    p_idempotency_key: idempotencyKey,
    p_approval_id: approvalId,
    p_approve: approve,
    p_reason: reason.trim() || null,
  });
}

export function loanPosition(orgId: string, loanId: string, asOf?: string): Promise<LoanPosition> {
  return rpc<LoanPosition>('loan_position', { p_org_id: orgId, p_loan_id: loanId, p_as_of: asOf ?? null });
}

export function portfolioSummary(orgId: string): Promise<PortfolioSummary> {
  return rpc<PortfolioSummary>('portfolio_summary', { p_org_id: orgId });
}
