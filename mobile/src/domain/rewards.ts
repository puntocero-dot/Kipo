// Recompensas de tarjetas de crédito: cuánto devuelve cada compra en
// cashback o puntos/millas, cuánto se ganó en el mes, y cuánto se dejó de
// ganar por pagar con efectivo/débito en vez de con la mejor tarjeta.
// Todo es una ESTIMACIÓN con la tasa general que el usuario configuró en la
// cuenta — los bancos suelen tener categorías con tasa distinta, topes y
// exclusiones que Kipo no conoce, y la UI lo dice así ("estimado").
import type { Account, Transaction } from './types';

export const REWARD_TYPE_LABEL: Record<NonNullable<Account['rewardType']>, string> = {
  ninguno: 'Sin recompensas',
  cashback: 'Cashback',
  puntos: 'Puntos',
  millas: 'Millas',
};

export function hasRewards(account: Account | null | undefined): account is Account {
  return !!account && account.type === 'credito' && !!account.rewardType && account.rewardType !== 'ninguno' && (account.rewardRate ?? 0) > 0;
}

// Cuántos $ devuelve la tarjeta por cada $1 gastado — null si son
// puntos/millas sin un valor por punto configurado (no se puede comparar).
export function effectiveDollarRate(account: Account): number | null {
  if (!hasRewards(account)) return 0;
  const rate = account.rewardRate ?? 0;
  if (account.rewardType === 'cashback') return rate / 100;
  return account.pointValue ? rate * account.pointValue : null;
}

// La tarjeta que más $ devuelve por cada $1 — para "pagado con X habría
// devuelto ~$Y". Las de puntos sin valor por punto no se pueden comparar.
export function bestRewardCard(accounts: Account[]): { card: Account | null; rate: number } {
  let card: Account | null = null;
  let rate = 0;
  for (const a of accounts) {
    const r = effectiveDollarRate(a);
    if (r !== null && r > rate) {
      rate = r;
      card = a;
    }
  }
  return { card, rate };
}

export interface RewardEstimate {
  type: 'cashback' | 'puntos' | 'millas';
  points: number | null; // solo puntos/millas
  dollars: number | null; // null = puntos sin valor en $ configurado
}

export function estimateReward(tx: Transaction, account: Account | null | undefined): RewardEstimate | null {
  if (tx.type !== 'gasto' || !hasRewards(account)) return null;
  const rate = account.rewardRate ?? 0;
  if (account.rewardType === 'cashback') {
    return { type: 'cashback', points: null, dollars: (tx.amount * rate) / 100 };
  }
  const points = tx.amount * rate;
  return {
    type: account.rewardType as 'puntos' | 'millas',
    points,
    dollars: account.pointValue ? points * account.pointValue : null,
  };
}

// "+$1.40 cashback" / "+140 pts (~$1.40)" / "+140 millas"
export function formatReward(r: RewardEstimate): string {
  if (r.type === 'cashback') return `+$${(r.dollars ?? 0).toFixed(2)} cashback`;
  const unit = r.type === 'millas' ? 'millas' : 'pts';
  const pts = `+${Math.round(r.points ?? 0).toLocaleString('es')} ${unit}`;
  return r.dollars !== null ? `${pts} (~$${r.dollars.toFixed(2)})` : pts;
}

// "Tarjeta BAC ••7788" — nombre de la cuenta + últimos 4 si los tiene.
export function formatAccount(account: Account): string {
  return account.lastFour ? `${account.name} ••${account.lastFour}` : account.name;
}

export interface CardRewardsLine {
  account: Account;
  spent: number;
  dollars: number; // solo lo convertible a $
  points: number; // puntos/millas acumulados (0 si es cashback)
}

export interface RewardsSummary {
  cards: CardRewardsLine[];
  earnedDollars: number;
  // Mejor tarjeta por $ devuelto por cada $1 — null si ninguna tiene
  // recompensas convertibles a dinero.
  bestCard: Account | null;
  bestRate: number;
  // Gastos pagados con efectivo/débito/ahorros que se pudieron pasar por
  // bestCard, y lo que habrían devuelto.
  nonRewardSpend: number;
  missedDollars: number;
  // Gastos sin método de pago registrado — no se cuentan en ninguno de los
  // dos lados, pero se avisa para que el usuario los complete.
  unknownMethodCount: number;
}

export function computeRewardsSummary(
  accounts: Account[],
  transactions: Transaction[],
  isInPeriod: (t: Transaction) => boolean,
): RewardsSummary {
  const byId = new Map(accounts.map((a) => [a.id, a]));
  const lines = new Map<string, CardRewardsLine>();
  for (const a of accounts) if (hasRewards(a)) lines.set(a.id, { account: a, spent: 0, dollars: 0, points: 0 });

  const { card: bestCard, rate: bestRate } = bestRewardCard(accounts);

  let nonRewardSpend = 0;
  let unknownMethodCount = 0;
  for (const t of transactions) {
    if (t.type !== 'gasto' || !isInPeriod(t)) continue;
    const account = t.accountId ? byId.get(t.accountId) : undefined;
    if (!account) {
      unknownMethodCount++;
      continue;
    }
    const line = lines.get(account.id);
    if (line) {
      const est = estimateReward(t, account);
      line.spent += t.amount;
      line.dollars += est?.dollars ?? 0;
      line.points += est?.points ?? 0;
    } else if (account.type !== 'credito') {
      nonRewardSpend += t.amount;
    }
  }

  const cards = [...lines.values()];
  return {
    cards,
    earnedDollars: cards.reduce((s, l) => s + l.dollars, 0),
    bestCard,
    bestRate,
    nonRewardSpend,
    missedDollars: nonRewardSpend * bestRate,
    unknownMethodCount,
  };
}
