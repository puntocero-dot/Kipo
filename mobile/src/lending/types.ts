// Tipos de Kipo Créditos. Los montos viajan siempre como string ("1234.50"):
// nunca se hace aritmética de dinero en el cliente (docs/creditos/PLAN.md, §2).

export type OrgRole = 'owner' | 'admin' | 'officer' | 'cashier' | 'auditor';

export interface OrgSettings {
  require_mfa: boolean;
  dual_control: boolean;
  dual_control_threshold: string; // monto, string
  late_interest_enabled: boolean;
  late_interest_enabled_on: string | null;
  grace_days: number;
  legal_reserve_pct: number;
  receipt_footer: string;
}

// Fila de lending_api.v_my_organizations
export interface MyOrganization {
  id: string;
  name: string;
  legal_name: string | null;
  tax_id: string | null;
  country: string;
  currency: string;
  timezone: string;
  status: 'active' | 'suspended';
  settings: OrgSettings;
  closed_through: string | null;
  created_at: string;
  member_id: string;
  role: OrgRole;
  display_name: string;
}

export const ROLE_LABELS: Record<OrgRole, string> = {
  owner: 'Propietario',
  admin: 'Administrador',
  officer: 'Asesor de crédito',
  cashier: 'Cajero',
  auditor: 'Auditor',
};

export interface CreateOrganizationInput {
  name: string;
  legalName?: string;
}

// Estado de verificación en dos pasos (Supabase Auth MFA, TOTP).
export interface MfaStatus {
  currentLevel: string | null; // 'aal1' | 'aal2'
  nextLevel: string | null;
  verifiedFactors: { id: string; friendlyName: string | null }[];
}

// ---------------------------------------------------------------------------
// F1: clientes, planes de pago, tasas máximas y simulador
// ---------------------------------------------------------------------------

// Permisos por rol según la matriz de PLAN 7.1 (el servidor siempre los vuelve
// a validar; esto solo decide qué botones se muestran).
export const CLIENT_EDIT_ROLES: OrgRole[] = ['owner', 'admin', 'officer'];
export const PLAN_MANAGE_ROLES: OrgRole[] = ['owner', 'admin'];
export const SIMULATE_ROLES: OrgRole[] = ['owner', 'admin', 'officer'];
// Socios, aportes, retiros y gastos: registrar = owner/admin; leer = también auditor.
export const CAPITAL_MANAGE_ROLES: OrgRole[] = ['owner', 'admin'];
export const CAPITAL_READ_ROLES: OrgRole[] = ['owner', 'admin', 'auditor'];

export type ClientStatus = 'active' | 'blocked' | 'archived';
export type RiskLevel = 'low' | 'medium' | 'high';
export type DocType = 'DUI' | 'NIT' | 'PASAPORTE' | 'OTRO';
export type DocumentKind = 'id_front' | 'id_back' | 'proof_income' | 'contract' | 'other';

export const CLIENT_STATUS_LABELS: Record<ClientStatus, string> = {
  active: 'Activo',
  blocked: 'Bloqueado',
  archived: 'Archivado',
};
export const RISK_LABELS: Record<RiskLevel, string> = { low: 'Bajo', medium: 'Medio', high: 'Alto' };
export const DOCUMENT_KIND_LABELS: Record<DocumentKind, string> = {
  id_front: 'Documento de identidad (frente)',
  id_back: 'Documento de identidad (reverso)',
  proof_income: 'Comprobante de ingresos',
  contract: 'Contrato',
  other: 'Otro documento',
};

// Fila de lending_api.v_clients
export interface ClientSummary {
  id: string;
  org_id: string;
  code: string;
  full_name: string;
  phone: string | null;
  email: string | null;
  city: string | null;
  status: ClientStatus;
  risk_level: RiskLevel | null;
  doc_type: DocType | null;
  doc_masked: string | null;
  created_at: string;
  updated_at: string;
}

export interface ClientReference {
  id: string;
  name: string;
  phone: string | null;
  relationship: string | null;
}

export interface ClientDocument {
  id: string;
  kind: DocumentKind;
  storage_path: string;
  mime: string;
  size_bytes: number;
  created_at: string;
}

// Fila de lending_api.v_client_detail. `doc_number` solo viene para
// owner/admin/officer; el resto recibe null y usa `doc_masked`.
export interface ClientDetail extends ClientSummary {
  address: string | null;
  birth_date: string | null;
  occupation: string | null;
  employer: string | null;
  monthly_income: string | null; // numeric(14,2): PostgREST lo entrega como número JSON
  notes: string | null;
  doc_number: string | null;
  can_view_identity: boolean;
  client_references: ClientReference[];
  documents: ClientDocument[];
}

export interface ClientInput {
  id?: string;
  full_name: string;
  phone?: string;
  email?: string;
  address?: string;
  city?: string;
  birth_date?: string;
  occupation?: string;
  employer?: string;
  monthly_income?: string;
  notes?: string;
  risk_level?: RiskLevel | '';
}

export type PlanMethod = 'french' | 'german' | 'flat';
export type PlanFrequency = 'weekly' | 'biweekly' | 'semimonthly' | 'monthly';
export type FeeMode = 'deducted' | 'financed' | 'upfront';
export type Segment = 'consumo' | 'microcredito' | 'empresa' | 'vivienda' | 'otro';

export const METHOD_LABELS: Record<PlanMethod, string> = {
  french: 'Francés (cuota fija)',
  german: 'Alemán (capital fijo)',
  flat: 'Flat (interés sobre el monto original)',
};
export const METHOD_SHORT: Record<PlanMethod, string> = { french: 'Francés', german: 'Alemán', flat: 'Flat' };
export const FREQUENCY_LABELS: Record<PlanFrequency, string> = {
  weekly: 'Semanal',
  biweekly: 'Quincenal (cada 14 días)',
  semimonthly: 'Bimensual (días 15 y último)',
  monthly: 'Mensual',
};
export const FREQUENCY_UNIT: Record<PlanFrequency, string> = {
  weekly: 'semanas',
  biweekly: 'quincenas',
  semimonthly: 'cuotas bimensuales',
  monthly: 'meses',
};
export const FEE_MODE_LABELS: Record<FeeMode, string> = {
  deducted: 'Descontada del desembolso',
  financed: 'Financiada (se suma al capital)',
  upfront: 'Pagada al inicio por el cliente',
};
export const SEGMENT_LABELS: Record<Segment, string> = {
  consumo: 'Consumo',
  microcredito: 'Microcrédito',
  empresa: 'Empresa',
  vivienda: 'Vivienda',
  otro: 'Otro',
};
export const SEGMENTS = Object.keys(SEGMENT_LABELS) as Segment[];

// Fila de lending_api.v_loan_plans. Tasas como fracción en texto ("0.36000000");
// montos como texto con 2 decimales.
export interface LoanPlan {
  id: string;
  org_id: string;
  name: string;
  description: string | null;
  segment: Segment;
  method: PlanMethod;
  frequency: PlanFrequency;
  annual_rate: string;
  min_amount: string;
  max_amount: string;
  min_term: number;
  max_term: number;
  origination_fee_pct: string;
  origination_fee_mode: FeeMode;
  late_interest_annual: string;
  grace_days: number | null;
  active: boolean;
  created_at: string;
  updated_at: string;
  cap_rate: string | null; // tope vigente del segmento hoy (null = no hay)
  cap_valid_to: string | null;
}

// Lo que se manda a upsert_loan_plan (todo texto; el servidor valida).
export interface LoanPlanInput {
  id?: string;
  name: string;
  description: string;
  segment: Segment;
  method: PlanMethod;
  frequency: PlanFrequency;
  annual_rate: string; // fracción
  min_amount: string;
  max_amount: string;
  min_term: string;
  max_term: string;
  origination_fee_pct: string; // porcentaje
  origination_fee_mode: FeeMode;
  late_interest_annual: string; // fracción
  grace_days: string; // '' = usa el de la organización
  active: boolean;
}

// Fila de lending_api.v_legal_rate_caps
export interface LegalRateCap {
  id: string;
  org_id: string;
  segment: Segment;
  max_effective_annual_rate: string;
  valid_from: string;
  valid_to: string | null;
  source: string;
  created_at: string;
  is_current: boolean;
  days_to_expiry: number | null;
}

export interface ScheduleInstallment {
  number: number;
  due_date: string;
  payment: string;
  principal: string;
  interest: string;
  balance: string;
}

export interface LegalCapCheck {
  segment: Segment;
  available: boolean;
  max_effective_annual_rate?: string;
  valid_from?: string;
  valid_to?: string | null;
  within_cap?: boolean;
  tea_plus_late?: string;
  within_cap_with_late?: boolean;
}

// Respuesta de lending_api.preview_schedule
export interface SchedulePreview {
  method: PlanMethod;
  frequency: PlanFrequency;
  principal: string;
  annual_rate: string;
  term_count: number;
  fee_pct: string;
  fee_mode: FeeMode;
  fee: string;
  financed_principal: string;
  cash_disbursed: string;
  net_to_client: string;
  installments: ScheduleInstallment[];
  total_payments: string;
  total_interest: string;
  total_cost: string;
  effective_annual_rate: string;
  periods_per_year: number;
  first_due_date: string;
  late_interest_annual: string;
  legal_cap: LegalCapCheck | null;
}


// ---------------------------------------------------------------------------
// F2: socios, capital, gastos y caja. Montos siempre como texto.
// ---------------------------------------------------------------------------
export type ShareholderStatus = 'active' | 'inactive';

// Fila de lending_api.v_shareholders
export interface Shareholder {
  id: string;
  org_id: string;
  code: string;
  full_name: string;
  doc_type: DocType | null;
  doc_masked: string | null;
  phone: string | null;
  email: string | null;
  joined_on: string | null;
  status: ShareholderStatus;
  notes: string | null;
  capital_balance: string;
  contributed_total: string;
  withdrawn_total: string;
  movements_count: number;
  last_movement_on: string | null;
  share_pct: string; // porcentaje (0–100) con 4 decimales
}

export interface ShareholderInput {
  id?: string;
  full_name: string;
  phone?: string;
  email?: string;
  joined_on?: string;
  status?: ShareholderStatus;
  notes?: string;
  doc_type?: DocType | '';
  doc_number?: string;
}

export type CapitalKind = 'contribution' | 'withdrawal';
export const CAPITAL_KIND_LABELS: Record<string, string> = {
  contribution: 'Aporte',
  withdrawal: 'Retiro',
  dividend_reinvested: 'Dividendo reinvertido',
};
export const PAYMENT_METHOD_LABELS: Record<string, string> = {
  cash: 'Efectivo',
  transfer: 'Transferencia',
  check: 'Cheque',
  other: 'Otro',
};

// Fila de lending_api.v_capital_movements
export interface CapitalMovement {
  id: string;
  org_id: string;
  shareholder_id: string;
  shareholder_code: string;
  shareholder_name: string;
  kind: string;
  amount: string;
  signed_amount: string;
  value_date: string;
  method: string | null;
  reference: string | null;
  reason: string | null;
  entry_number: number;
  reverses_id: string | null;
  is_reversal: boolean;
  is_reversed: boolean;
  created_at: string;
  created_by_name: string | null;
}

export interface CapitalPreview {
  ok: boolean;
  problem_code: string | null;
  problem: string | null;
  kind: string;
  amount: string;
  value_date: string;
  cash_before: string;
  cash_after: string;
  capital_before: string;
  capital_after: string;
  share_pct_before: string;
  share_pct_after: string;
}

export interface ExpenseAccount {
  id: string;
  code: string;
  name: string;
  system: boolean;
  active: boolean;
}

// Fila de lending_api.v_expenses
export interface Expense {
  id: string;
  org_id: string;
  account_id: string;
  account_code: string;
  account_name: string;
  amount: string;
  signed_amount: string;
  value_date: string;
  description: string;
  supplier: string | null;
  reason: string | null;
  entry_number: number;
  reverses_id: string | null;
  is_reversal: boolean;
  is_reversed: boolean;
  created_at: string;
  created_by_name: string | null;
}

export interface ExpensePreview {
  ok: boolean;
  problem_code: string | null;
  problem: string | null;
  amount: string;
  value_date: string;
  account: { id: string; code: string; name: string };
  cash_before: string;
  cash_after: string;
}

export interface CashPosition {
  as_of: string;
  from: string;
  balance: string;
  opening: string;
  inflows: string;
  outflows: string;
  by_source: { source_type: string; inflows: string; outflows: string }[];
}


// ---------------------------------------------------------------------------
// F3: préstamos, calendario y desembolso. Montos y tasas siempre como texto.
// ---------------------------------------------------------------------------
export type LoanStatus = 'draft' | 'pending_approval' | 'approved' | 'active' | 'paid_off' | 'written_off' | 'cancelled';

export const LOAN_STATUS_LABELS: Record<LoanStatus, string> = {
  draft: 'Borrador',
  pending_approval: 'En revisión',
  approved: 'Aprobado',
  active: 'Activo',
  paid_off: 'Pagado',
  written_off: 'Castigado',
  cancelled: 'Cancelado',
};

// Crear / enviar a revisión: owner, admin y asesor. Aprobar, rechazar y desembolsar: owner y admin.
export const LOAN_CREATE_ROLES: OrgRole[] = ['owner', 'admin', 'officer'];
export const LOAN_DECIDE_ROLES: OrgRole[] = ['owner', 'admin'];

// Fila de lending_api.v_loans
export interface LoanSummary {
  id: string;
  org_id: string;
  code: string;
  client_id: string;
  client_code: string;
  client_name: string;
  plan_id: string;
  plan_name: string | null;
  principal: string;
  method: PlanMethod;
  frequency: PlanFrequency;
  annual_rate: string;
  term_count: number;
  first_due_date: string;
  origination_fee: string;
  origination_fee_mode: FeeMode;
  effective_annual_rate: string;
  segment: Segment;
  legal_cap_rate: string;
  late_interest_annual: string;
  grace_days: number;
  status: LoanStatus;
  cancel_kind: 'rejected' | 'cancelled' | null;
  disbursed_on: string | null;
  created_at: string;
  created_by_name: string | null;
  principal_outstanding: string;
  installments_overdue: number;
  days_past_due: number;
  next_due_date: string | null;
  next_amount: string | null;
}

// Fila de lending_api.v_loan_detail
export interface LoanDetail extends Omit<LoanSummary, 'principal_outstanding' | 'installments_overdue' | 'days_past_due' | 'next_due_date' | 'next_amount'> {
  client_doc_type: string | null;
  client_doc_masked: string | null;
  client_phone: string | null;
  origination_fee_pct: string;
  legal_cap_on: string;
  closed_reason: string | null;
  purpose: string | null;
  collateral: string | null;
  co_signer: { name?: string; phone?: string; relationship?: string; address?: string } | null;
  submitted_by_name: string | null;
  submitted_at: string | null;
  approved_by_name: string | null;
  approved_at: string | null;
  approval_reason: string | null;
  self_approved: boolean;
  cancelled_by_name: string | null;
  cancelled_at: string | null;
  disbursed_by_name: string | null;
  disbursement_method: string | null;
  disbursement_reference: string | null;
  disbursement_entry_number: number | null;
  pending_approval_id: string | null;
  disbursement_approved: boolean;
  currency: string;
  // F4
  closed_on: string | null;
  principal_outstanding: string;
  principal_paid_total: string;
  interest_paid_total: string;
  penalty_paid_total: string;
  fee_paid_total: string;
  payments_count: number;
  last_payment_on: string | null;
}

export type InstallmentStatus = 'scheduled' | 'pending' | 'due_soon' | 'overdue' | 'paid' | 'superseded';

export const INSTALLMENT_STATUS_LABELS: Record<InstallmentStatus, string> = {
  scheduled: 'Programada',
  pending: 'Pendiente',
  due_soon: 'Vence pronto',
  overdue: 'Atrasada',
  paid: 'Pagada',
  superseded: 'Reemplazada',
};

// Fila de lending_api.v_installments
export interface LoanInstallment {
  id: string;
  loan_id: string;
  number: number;
  due_date: string;
  principal_due: string;
  interest_due: string;
  fee_due: string;
  total_due: string;
  principal_paid: string;
  interest_paid: string;
  fee_paid: string;
  balance_due: string;
  superseded: boolean;
  status: InstallmentStatus;
  days_past_due: number;
}

// Respuesta de lending_api.loan_position
export interface LoanPosition {
  loan_id: string;
  code: string;
  status: LoanStatus;
  as_of: string;
  principal_outstanding: string;
  interest_due_unpaid: string;
  fees_due_unpaid: string;
  penalty_due: string;
  installments_overdue: number;
  overdue_total: string;
  days_past_due: number;
  next_installment: {
    number: number;
    due_date: string;
    amount: string;
    overdue: boolean;
    days_until_due: number;
  } | null;
  accrued_interest_current_period: string;
  payoff_amount: string;
  overdue_principal?: string;
  overdue_interest?: string;
  overdue_penalty?: string;
  penalty_detail?: PenaltyDetailRow[];
  late_clause: {
    late_interest_annual: string;
    grace_days: number;
    in_contract: boolean;
    org_switch_on: boolean;
    enabled_on?: string | null;
    charged: boolean;
  };
}

export interface PenaltyDetailRow {
  number: number;
  due_date: string;
  overdue_principal: string;
  days_late: number;
  accrued: string;
  paid: string;
  waived: string;
  due: string;
}

export type DisbursementMethod = 'cash' | 'transfer' | 'deposit' | 'other';
export const DISBURSEMENT_METHOD_LABELS: Record<DisbursementMethod, string> = {
  cash: 'Efectivo',
  transfer: 'Transferencia',
  deposit: 'Depósito',
  other: 'Otro',
};

// Respuesta de lending_api.preview_disbursement
export interface DisbursementPreview {
  ok: boolean;
  problem_code: string | null;
  problem: string | null;
  loan_id: string;
  code: string;
  disbursed_on: string;
  principal: string;
  fee: string;
  cash_out: string;
  cash_before: string;
  cash_after: string;
  first_due_date: string;
  client_name: string;
  lines: { account: string; name: string; debit: string; credit: string }[];
  dual_control: boolean;
  threshold: string;
  above_threshold: boolean;
  requires_reason: boolean;
  requires_approval: boolean;
  approval_id: string | null;
  approval_status: 'pending' | 'approved' | null;
}

export interface DisbursementResult {
  loan_id: string;
  code: string;
  disbursed: boolean;
  status: 'active' | 'approval_requested' | 'approval_pending';
  approval_id?: string;
  replayed: boolean;
  entry_number?: number;
  cash_balance?: string;
}

// Respuesta de lending_api.portfolio_summary
export interface PortfolioSummary {
  active_loans: number;
  principal_outstanding: string;
  loans_in_arrears: number;
  drafts: number;
  pending_approval: number;
  awaiting_disbursement: number;
}

// Fila de lending_api.v_audit_log (solo owner / admin / auditor)
export interface AuditEntry {
  id: string;
  actor: string | null;
  action: string;
  entity: string;
  entity_id: string | null;
  after: Record<string, unknown> | null;
  at: string;
}

export const LOAN_AUDIT_LABELS: Record<string, string> = {
  create_loan: 'Préstamo creado',
  submit_loan: 'Enviado a revisión',
  approve_loan: 'Aprobado',
  reject_loan: 'Rechazado',
  cancel_loan: 'Cancelado',
  disburse_loan: 'Desembolsado',
  request_disbursement_approval: 'Aprobación de desembolso solicitada',
  decide_approval: 'Aprobación de desembolso decidida',
};


// ---------------------------------------------------------------------------
// F4: pagos, reversas, cobros y mora
// ---------------------------------------------------------------------------

export type PaymentKind = 'installment' | 'prepayment' | 'payoff';
export type PrepaymentMode = 'reduce_term' | 'reduce_installment';
export type PaymentComponent = 'penalty' | 'fee' | 'interest' | 'principal';

export const PAYMENT_KIND_LABELS: Record<PaymentKind, string> = {
  installment: 'Pago de cuota',
  prepayment: 'Abono a capital',
  payoff: 'Liquidación',
};

export const PREPAYMENT_MODE_LABELS: Record<PrepaymentMode, string> = {
  reduce_term: 'Reducir el plazo (menos cuotas)',
  reduce_installment: 'Reducir la cuota (mismas fechas)',
};

export const PAYMENT_COMPONENT_LABELS: Record<PaymentComponent, string> = {
  penalty: 'Mora',
  fee: 'Comisión',
  interest: 'Interés',
  principal: 'Capital',
};

// Quién registra pagos y quién los revierte directamente / solo solicita.
export const PAYMENT_RECORD_ROLES: OrgRole[] = ['owner', 'admin', 'officer', 'cashier'];
export const PAYMENT_REVERSE_DIRECT_ROLES: OrgRole[] = ['owner', 'admin'];
export const LATE_INTEREST_ROLES: OrgRole[] = ['owner'];

export interface PaymentAllocation {
  installment_id: string | null;
  number: number | null;
  due_date: string | null;
  component: PaymentComponent;
  amount: string;
  is_capital_abono?: boolean;
}

export interface NewScheduleRow {
  number: number;
  due_date: string;
  principal: string;
  interest: string;
  payment: string;
  balance: string;
}

export interface NewSchedule {
  start_number: number;
  installments: NewScheduleRow[];
  installments_before: number;
  installments_after: number;
  balance_before: string;
  balance_after: string;
  first_payment_before: string;
  first_payment_after: string | null;
  interest_split: {
    period_start: string;
    period_end: string;
    period_days: number;
    days_elapsed: number;
    days_remaining: number;
    accrued_old_balance: string;
    on_new_balance: string;
    interest_first_installment: string;
    interest_first_installment_before: string;
  };
  interest_remaining_before: string;
  interest_remaining_after: string;
  interest_saved: string;
  last_due_before: string;
  last_due_after: string;
}

export interface PaymentTotals {
  penalty: string;
  fee: string;
  interest: string;
  principal: string;
}

// Respuesta de lending_api.preview_payment (el mismo reparto que record_payment)
export interface PaymentPlan {
  ok: boolean;
  problem_code: string | null;
  problem: string | null;
  loan_id?: string;
  loan_code?: string;
  client_name?: string;
  kind?: PaymentKind;
  prepayment_mode?: PrepaymentMode | null;
  amount?: string;
  value_date?: string;
  allocations?: PaymentAllocation[];
  totals?: PaymentTotals;
  to_due?: string;
  to_advance?: string;
  to_capital?: string;
  principal_before?: string;
  principal_after?: string;
  payoff_before?: string;
  closes_loan?: boolean;
  converted_to_payoff?: boolean;
  new_schedule?: NewSchedule | null;
  next_installment?: { number: number; due_date: string; amount: string } | null;
  lines?: { account: string; name: string; debit: string; credit: string }[];
  position?: LoanPosition;
}

// Respuesta de lending_api.record_payment
export interface PaymentResult {
  payment_id: string;
  code: string;
  loan_id: string;
  loan_code: string;
  client_name: string;
  kind: PaymentKind;
  prepayment_mode: PrepaymentMode | null;
  amount: string;
  value_date: string;
  allocations: PaymentAllocation[];
  totals: PaymentTotals;
  to_due: string;
  to_advance: string;
  to_capital: string;
  principal_before: string;
  principal_after: string;
  closes_loan: boolean;
  converted_to_payoff: boolean;
  new_schedule: NewSchedule | null;
  next_installment: { number: number; due_date: string; amount: string } | null;
  entry_number: number;
  cash_balance: string;
  replayed: boolean;
}

// Fila de lending_api.v_payments
export interface PaymentRow {
  id: string;
  org_id: string;
  code: string;
  seq: number;
  loan_id: string;
  loan_code: string;
  client_id: string;
  client_name: string;
  amount: string;
  signed_amount: string;
  value_date: string;
  method: DisbursementMethod;
  reference: string | null;
  kind: PaymentKind;
  prepayment_mode: PrepaymentMode | null;
  reverses_payment_id: string | null;
  reverses_code: string | null;
  is_reversed: boolean;
  reversed_by_code: string | null;
  reason: string | null;
  self_approved: boolean;
  penalty_amount: string;
  fee_amount: string;
  interest_amount: string;
  principal_amount: string;
  snapshot: {
    as_of: string;
    principal_outstanding: string;
    payoff_amount: string;
    penalty_due: string;
    days_past_due: number;
    next_installment: { number: number; due_date: string; amount: string } | null;
    loan_status: string;
    to_due?: string;
    to_advance?: string;
    to_capital?: string;
    new_schedule?: Record<string, unknown> | null;
  } | null;
  created_at: string;
  recorded_by_name: string | null;
  entry_number: number | null;
}

// Fila de lending_api.v_payment_allocations
export interface PaymentAllocationRow {
  id: string;
  payment_id: string;
  installment_number: number | null;
  installment_due_date: string | null;
  component: PaymentComponent;
  amount: string;
  is_capital_abono: boolean;
}

export type CollectionBucket = 'overdue' | 'due_today' | 'due_soon';
export const COLLECTION_BUCKET_LABELS: Record<CollectionBucket, string> = {
  overdue: 'Vencidas',
  due_today: 'Vencen hoy',
  due_soon: 'Por vencer (7 días)',
};

// Fila de lending_api.v_collections_due
export interface CollectionRow {
  installment_id: string;
  loan_id: string;
  loan_code: string;
  client_id: string;
  client_name: string;
  client_phone: string | null;
  number: number;
  due_date: string;
  balance_due: string;
  days_past_due: number;
  days_until_due: number;
  bucket: CollectionBucket;
  created_by_name: string | null;
}

export interface ReversalResult {
  status: 'reversed' | 'approval_requested';
  payment_id: string;
  code: string;
  approval_id?: string;
  schedule_restored?: boolean;
  loan_reopened?: boolean;
  replayed: boolean;
}

export interface PenaltyWaiverResult {
  loan_id: string;
  code: string;
  waived: string;
  penalty_due_after: string;
  replayed: boolean;
}
