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
