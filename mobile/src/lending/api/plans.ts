// Wrappers de planes de pago, tasas máximas y simulador (lending_api).
import type { LegalRateCap, LoanPlan, LoanPlanInput, SchedulePreview, Segment } from '../types';
import { newIdempotencyKey, rpc, selectView } from './client';
import { numText, numTextOrNull } from './normalize';

export async function listLoanPlans(orgId: string): Promise<LoanPlan[]> {
  const rows = await selectView<LoanPlan>('v_loan_plans', (q) => q.eq('org_id', orgId).order('name', { ascending: true }));
  return rows.map((r) => ({
    ...r,
    annual_rate: numText(r.annual_rate),
    min_amount: numText(r.min_amount),
    max_amount: numText(r.max_amount),
    origination_fee_pct: numText(r.origination_fee_pct),
    late_interest_annual: numText(r.late_interest_annual),
    cap_rate: numTextOrNull(r.cap_rate),
  }));
}

export async function listLegalRateCaps(orgId: string): Promise<LegalRateCap[]> {
  const rows = await selectView<LegalRateCap>('v_legal_rate_caps', (q) =>
    q.eq('org_id', orgId).order('segment', { ascending: true }).order('valid_from', { ascending: false }),
  );
  return rows.map((r) => ({ ...r, max_effective_annual_rate: numText(r.max_effective_annual_rate) }));
}

function planPayload(plan: Partial<LoanPlanInput>): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(plan)) {
    if (v === undefined) continue;
    if (k === 'grace_days') out[k] = v === '' ? null : v;
    else out[k] = typeof v === 'string' ? v.trim() : v;
  }
  return out;
}

export interface PlanValidation {
  cap_id: string;
  cap_rate: string;
  cap_valid_to: string | null;
  worst_case_tea: string;
  tea_plus_late: string;
}

export function upsertLoanPlan(
  orgId: string,
  plan: Partial<LoanPlanInput>,
  idempotencyKey: string = newIdempotencyKey(),
): Promise<{ plan_id: string; created: boolean; validation: PlanValidation | null; replayed: boolean }> {
  return rpc('upsert_loan_plan', { p_org_id: orgId, p_idempotency_key: idempotencyKey, p_plan: planPayload(plan) });
}

export function setPlanActive(orgId: string, planId: string, active: boolean) {
  return upsertLoanPlan(orgId, { id: planId, active });
}

export function addLegalRateCap(
  orgId: string,
  input: { segment: Segment; maxRate: string; validFrom: string; validTo: string; source: string },
  idempotencyKey: string = newIdempotencyKey(),
): Promise<{ cap_id: string; closed_cap_ids: string[]; replayed: boolean }> {
  return rpc('add_legal_rate_cap', {
    p_org_id: orgId,
    p_idempotency_key: idempotencyKey,
    p_segment: input.segment,
    p_max_effective_annual_rate: input.maxRate,
    p_valid_from: input.validFrom,
    p_valid_to: input.validTo || null,
    p_source: input.source.trim(),
  });
}

export interface PreviewArgs {
  orgId: string;
  method: string;
  frequency: string;
  principal: string;
  annualRate: string; // fracción
  termCount: number;
  firstDueDate: string;
  feePct: string;
  feeMode: string;
  segment?: string | null;
  lateInterestAnnual?: string;
}

export function previewSchedule(a: PreviewArgs): Promise<SchedulePreview> {
  return rpc<SchedulePreview>('preview_schedule', {
    p_org_id: a.orgId,
    p_method: a.method,
    p_frequency: a.frequency,
    p_principal: a.principal,
    p_annual_rate: a.annualRate,
    p_term_count: a.termCount,
    p_first_due_date: a.firstDueDate,
    p_origination_fee_pct: a.feePct || '0',
    p_fee_mode: a.feeMode,
    p_segment: a.segment ?? null,
    p_late_interest_annual: a.lateInterestAnnual || '0',
  });
}
