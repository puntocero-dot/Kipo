// Tipos de dominio en camelCase, alineados 1:1 con database/schema.sql
// (ver docs/DATABASE_SCHEMA.md). `groupSlug`/`subSlug` corresponden a
// categories.kind/slug una vez migrado a Postgres.

import type { CategoryOption } from './categories';

// 'sms' se mantiene en la unión únicamente para que las transacciones
// históricas creadas cuando existía la bandeja de SMS (ver git log si hace
// falta el detalle) se sigan mostrando bien en TransactionRow — no hay
// ninguna forma en la UI de crear una nueva con ese origen.
export type TransactionSource = 'chat' | 'voz' | 'sms' | 'manual' | 'recurrente';
export type TransactionStatus = 'confirmado' | 'pendiente';
export type Confidence = 'high' | 'medium' | 'low' | 'none';

export interface FamilyMember {
  id: string;
  name: string;
  role: 'admin' | 'member' | 'child';
  email?: string | null;
  // 'suspended' pierde acceso a los datos de la familia al instante (ver
  // my_family_ids() en database/schema.sql) — no es un borrado físico.
  status?: 'active' | 'suspended';
  // Color de acento de la vista propia de este usuario — null/undefined usa
  // el verde de marca por defecto (colors.primary). Ver useAccentColor().
  accentColor?: string | null;
}

export interface Transaction {
  id: string;
  userId: string;
  type: 'gasto' | 'ingreso';
  amount: number;
  currency: string;
  groupSlug: string | null;
  subSlug: string | null;
  merchant: string | null;
  description: string;
  rawText: string | null;
  source: TransactionSource;
  status: TransactionStatus;
  occurredAt: string;
  confidence?: Confidence;
  accountId?: string | null;
  // Override explícito de a qué presupuesto afecta este gasto, independiente
  // de su categoría (groupSlug/subSlug) — ver computeBudgetUsage. null/undefined
  // = comportamiento implícito: se atribuye al presupuesto cuyo groupSlug
  // coincide con esta transacción, como siempre. Un id explícito redirige el
  // gasto a OTRO presupuesto sin cambiar su categoría (ej. gasolina de un
  // viaje familiar sigue reportando como "Gasolina" pero cuenta contra
  // "Vacaciones familiares" en vez del presupuesto normal de gasolina).
  budgetId?: string | null;
  // Pago fijo (Reminder) del que viene este movimiento — lo pone
  // markReminderPaid, o el usuario al ligarlo a mano desde el detalle del
  // movimiento. Da la frecuencia (mensual/quincenal/anual/único) que se
  // muestra en la fila.
  reminderId?: string | null;
  // Fecha de pago establecida (solo día, ISO) del ciclo que este movimiento
  // pagó — se compara contra occurredAt para "a tiempo"/"con atraso".
  dueDate?: string | null;
}

export type AccountType = 'efectivo' | 'debito' | 'credito' | 'ahorros';

// Qué devuelve una tarjeta por cada compra — ver src/domain/rewards.ts.
export type RewardType = 'ninguno' | 'cashback' | 'puntos' | 'millas';

export interface Account {
  id: string;
  name: string;
  type: AccountType;
  bankName: string | null;
  lastFour: string | null;
  currency: string;
  // Opcionales para no romper cuentas existentes/locales: ausente = 'ninguno'.
  rewardType?: RewardType;
  // % si rewardType = 'cashback' (1.5 = 1.5%); puntos/millas por cada $1 si
  // es 'puntos'/'millas'.
  rewardRate?: number;
  // $ que vale cada punto/milla (ej. 0.01) — opcional, sin él solo se
  // muestran puntos, sin equivalente en dinero.
  pointValue?: number | null;
}

export interface SavingsGoal {
  id: string;
  name: string;
  targetAmount: number;
  savedAmount: number;
  accountId: string | null;
  targetDate: string | null; // fecha ISO (solo día), opcional
  isActive: boolean;
}

export interface Budget {
  id: string;
  name: string;
  groupSlug: string | null; // null = presupuesto general del mes
  amountLimit: number;
  alertThresholdPct: number;
}

export interface Reminder {
  id: string;
  name: string;
  amount: number | null;
  recurrence: 'mensual' | 'semanal' | 'anual' | 'unico' | 'quincenal';
  nextDueDate: string; // fecha ISO (solo día)
  notifyDaysBefore: number;
  isActive: boolean;
  groupSlug: string | null; // categoría del gasto que se crea al marcar "Pagado"
  subSlug: string | null;
  accountId: string | null; // medio de pago habitual
  lastPaidAmount: number | null;
  lastPaidAt: string | null; // fecha/hora ISO del último pago registrado
  lastPaidTransactionId: string | null; // permite deshacer el último pago
}

// Forma común de un gasto/ingreso ya interpretado pero sin guardar todavía —
// la produce tanto el parser local por reglas (parseExpenseWithFamilyRules,
// instantáneo, usado si el bot con IA no responde) como el bot con IA
// (ver src/lib/aiExpense.ts) para que addTransactionFromDraft() en el store
// no necesite saber cuál de los dos lo generó.
export interface TransactionDraft {
  type: 'gasto' | 'ingreso';
  amount: number | null;
  merchant: string | null;
  description: string;
  occurredAt: string;
  groupSlug: string | null;
  subSlug: string | null;
  confidence: Confidence;
  needsReview: boolean;
  rawText: string;
}

export interface CategorizationRule {
  id: string;
  keyword: string;
  groupSlug: string;
  subSlug: string;
}

export interface KipoState {
  familyName: string;
  familyPhotoUrl: string | null;
  inviteCode: string;
  baseCurrency: string;
  members: FamilyMember[];
  transactions: Transaction[];
  budgets: Budget[];
  reminders: Reminder[];
  categorizationRules: CategorizationRule[];
  accounts: Account[];
  savingsGoals: SavingsGoal[];
  // Subcategorías agregadas por esta familia (dentro de un grupo macro ya
  // existente) — se muestran junto a CATEGORY_OPTIONS en el picker. Ver
  // addCustomCategory en kipoContext.ts.
  customCategories: CategoryOption[];
}
