// Wrappers de socios, capital, gastos y caja (lending_api, F2).
// Los montos viajan como texto; PostgREST los convierte a numeric en el servidor.
import type {
  CapitalMovement,
  CapitalPreview,
  CashPosition,
  Expense,
  ExpenseAccount,
  ExpensePreview,
  Shareholder,
  ShareholderInput,
} from '../types';
import { newIdempotencyKey, rpc, selectView } from './client';
import { numText } from './normalize';

function normShareholder(r: Shareholder): Shareholder {
  return {
    ...r,
    capital_balance: numText(r.capital_balance),
    contributed_total: numText(r.contributed_total),
    withdrawn_total: numText(r.withdrawn_total),
    share_pct: numText(r.share_pct),
  };
}

export async function listShareholders(orgId: string): Promise<Shareholder[]> {
  const rows = await selectView<Shareholder>('v_shareholders', (q) => q.eq('org_id', orgId).order('code', { ascending: true }));
  return rows.map(normShareholder);
}

export async function getShareholder(orgId: string, id: string): Promise<Shareholder | null> {
  const rows = await selectView<Shareholder>('v_shareholders', (q) => q.eq('org_id', orgId).eq('id', id).limit(1));
  return rows[0] ? normShareholder(rows[0]) : null;
}

export function upsertShareholder(
  orgId: string,
  input: ShareholderInput,
  idempotencyKey: string = newIdempotencyKey(),
): Promise<{ shareholder_id: string; code: string; created: boolean; replayed: boolean }> {
  const payload: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(input)) {
    if (v === undefined) continue;
    payload[k] = typeof v === 'string' ? v.trim() : v;
  }
  return rpc('upsert_shareholder', { p_org_id: orgId, p_idempotency_key: idempotencyKey, p_shareholder: payload });
}

function normMovement(r: CapitalMovement): CapitalMovement {
  return { ...r, amount: numText(r.amount), signed_amount: numText(r.signed_amount) };
}

export async function listCapitalMovements(orgId: string, shareholderId?: string): Promise<CapitalMovement[]> {
  const rows = await selectView<CapitalMovement>('v_capital_movements', (q) => {
    let b = q.eq('org_id', orgId);
    if (shareholderId) b = b.eq('shareholder_id', shareholderId);
    return b.order('value_date', { ascending: false }).order('created_at', { ascending: false });
  });
  return rows.map(normMovement);
}

export function previewCapitalMovement(
  orgId: string,
  shareholderId: string,
  kind: string,
  amount: string,
  valueDate: string,
): Promise<CapitalPreview> {
  return rpc('preview_capital_movement', {
    p_org_id: orgId,
    p_shareholder_id: shareholderId,
    p_kind: kind,
    p_amount: amount,
    p_value_date: valueDate,
  });
}

export interface CapitalMovementInput {
  shareholderId: string;
  kind: string;
  amount: string;
  valueDate: string;
  method: string;
  reference: string;
  reason: string;
}

export function recordCapitalMovement(
  orgId: string,
  m: CapitalMovementInput,
  idempotencyKey: string = newIdempotencyKey(),
): Promise<{ movement_id: string; entry_number: number; replayed: boolean }> {
  return rpc('record_capital_movement', {
    p_org_id: orgId,
    p_idempotency_key: idempotencyKey,
    p_shareholder_id: m.shareholderId,
    p_kind: m.kind,
    p_amount: m.amount,
    p_value_date: m.valueDate,
    p_method: m.method,
    p_reference: m.reference.trim() || null,
    p_reason: m.reason.trim() || null,
  });
}

export function reverseCapitalMovement(
  orgId: string,
  movementId: string,
  reason: string,
  idempotencyKey: string = newIdempotencyKey(),
): Promise<{ replayed: boolean }> {
  return rpc('reverse_capital_movement', {
    p_org_id: orgId,
    p_idempotency_key: idempotencyKey,
    p_movement_id: movementId,
    p_reason: reason.trim(),
  });
}

export async function listExpenses(orgId: string): Promise<Expense[]> {
  const rows = await selectView<Expense>('v_expenses', (q) =>
    q.eq('org_id', orgId).order('value_date', { ascending: false }).order('created_at', { ascending: false }).limit(200),
  );
  return rows.map((r) => ({ ...r, amount: numText(r.amount), signed_amount: numText(r.signed_amount) }));
}

// Cuentas de gasto activas para elegir al registrar (5200 es la cuenta de
// sistema de pérdidas por incobrables: no se usa para gastos manuales).
export async function listExpenseAccounts(orgId: string): Promise<ExpenseAccount[]> {
  const rows = await selectView<ExpenseAccount & { type: string }>('v_accounts', (q) =>
    q.eq('org_id', orgId).eq('type', 'expense').eq('active', true).order('code', { ascending: true }),
  );
  return rows.filter((a) => a.code !== '5200').map((a) => ({ id: a.id, code: a.code, name: a.name, system: a.system, active: a.active }));
}

export function previewExpense(orgId: string, accountId: string, amount: string, valueDate: string): Promise<ExpensePreview> {
  return rpc('preview_expense', { p_org_id: orgId, p_account_id: accountId, p_amount: amount, p_value_date: valueDate });
}

export function recordExpense(
  orgId: string,
  e: { accountId: string; amount: string; valueDate: string; description: string; supplier: string },
  idempotencyKey: string = newIdempotencyKey(),
): Promise<{ expense_id: string; entry_number: number; replayed: boolean }> {
  return rpc('record_expense', {
    p_org_id: orgId,
    p_idempotency_key: idempotencyKey,
    p_account_id: e.accountId,
    p_amount: e.amount,
    p_value_date: e.valueDate,
    p_description: e.description.trim(),
    p_supplier: e.supplier.trim() || null,
  });
}

export function reverseExpense(
  orgId: string,
  expenseId: string,
  reason: string,
  idempotencyKey: string = newIdempotencyKey(),
): Promise<{ replayed: boolean }> {
  return rpc('reverse_expense', { p_org_id: orgId, p_idempotency_key: idempotencyKey, p_expense_id: expenseId, p_reason: reason.trim() });
}

export function upsertExpenseAccount(
  orgId: string,
  account: { id?: string; name: string; active?: boolean },
  idempotencyKey: string = newIdempotencyKey(),
): Promise<{ account_id: string; code: string; created: boolean }> {
  return rpc('upsert_expense_account', { p_org_id: orgId, p_idempotency_key: idempotencyKey, p_account: account });
}

export function cashPosition(orgId: string, asOf?: string, from?: string): Promise<CashPosition> {
  return rpc('cash_position', { p_org_id: orgId, p_as_of: asOf ?? null, p_from: from ?? null });
}
