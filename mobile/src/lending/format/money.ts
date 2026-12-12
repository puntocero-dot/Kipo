// Formato de dinero a partir de strings ("1234.5" -> "$1,234.50"). Sin Number
// ni aritmética: solo manipulación de texto, así no hay errores de redondeo
// (docs/creditos/PLAN.md, §2 punto 1).

const SYMBOLS: Record<string, string> = { USD: '$', EUR: '€' };

export function formatMoney(amount: string | null | undefined, currency = 'USD'): string {
  if (amount == null || amount === '') return '—';
  const m = /^(-)?(\d+)(?:\.(\d+))?$/.exec(amount.trim());
  if (!m) return amount;
  const [, neg, int, frac = ''] = m;
  const grouped = int.replace(/^0+(?=\d)/, '').replace(/\B(?=(\d{3})+(?!\d))/g, ',');
  const cents = (frac + '00').slice(0, 2);
  const symbol = SYMBOLS[currency] ?? `${currency} `;
  return `${neg ?? ''}${symbol}${grouped}.${cents}`;
}
