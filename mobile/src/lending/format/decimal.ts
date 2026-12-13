// Utilidades de texto para montos y tasas SIN aritmética de punto flotante
// (docs/creditos/PLAN.md, §2 punto 1): los montos viajan como string y las
// tasas se manejan como enteros escalados (BigInt) solo para convertir entre
// "34.75" (%) y "0.34750000" (fracción) o entre tasa mensual y anual.

const RATE_SCALE = 8; // decimales de las tasas que guarda el servidor

// Texto decimal -> entero escalado (BigInt). null si no es un decimal válido
// o tiene más decimales que `scale`.
export function toScaled(text: string, scale: number): bigint | null {
  const m = /^(\d+)(?:\.(\d*))?$/.exec(text.trim());
  if (!m) return null;
  const frac = m[2] ?? '';
  if (frac.length > scale) return null;
  return BigInt(m[1] + frac.padEnd(scale, '0'));
}

// Entero escalado -> texto con `decimals` decimales (redondea mitad hacia arriba).
export function fromScaled(value: bigint, scale: number, decimals: number): string {
  let v = value;
  if (decimals < scale) {
    const div = 10n ** BigInt(scale - decimals);
    v = (v + div / 2n) / div;
  } else if (decimals > scale) {
    v = v * 10n ** BigInt(decimals - scale);
  }
  const s = v.toString().padStart(decimals + 1, '0');
  const int = s.slice(0, s.length - decimals);
  const frac = s.slice(s.length - decimals);
  return decimals > 0 ? `${int}.${frac}` : int;
}

// Compara dos montos decimales en texto ("1000.5" vs "1000.50"). null si alguno es inválido.
export function compareDecimal(a: string, b: string): -1 | 0 | 1 | null {
  const x = toScaled(a, 6);
  const y = toScaled(b, 6);
  if (x === null || y === null) return null;
  return x < y ? -1 : x > y ? 1 : 0;
}

// Limpia lo que escribe la persona en un campo de monto: solo dígitos y un
// punto, hasta `decimals` decimales.
export function sanitizeDecimalInput(text: string, decimals = 2): string {
  const cleaned = text.replace(',', '.').replace(/[^0-9.]/g, '');
  const dot = cleaned.indexOf('.');
  if (dot === -1) return cleaned;
  return cleaned.slice(0, dot + 1) + cleaned.slice(dot + 1).replace(/\./g, '').slice(0, decimals);
}

// "0.36000000" -> "36.00 %" (la fracción del servidor a porcentaje para mostrar).
export function fractionToPercentText(fraction: string | null | undefined, decimals = 2): string {
  if (fraction == null || fraction === '') return '—';
  const v = toScaled(fraction, RATE_SCALE);
  if (v === null) return fraction;
  return `${fromScaled(v * 100n, RATE_SCALE, decimals)} %`;
}

// "34.75" (%) -> "0.34750000" (fracción para el servidor). null si es inválido
// o trae más de 6 decimales.
export function percentToFraction(percent: string): string | null {
  const v = toScaled(percent, 6);
  if (v === null) return null;
  // El entero de "34.75" a escala 6 (34750000) es el mismo de 0.3475 a escala 8.
  return fromScaled(v, RATE_SCALE, RATE_SCALE);
}

// Fracción anual (texto) -> porcentaje mensual equivalente (tasa nominal / 12) para mostrar.
export function annualFractionToMonthlyPercent(fraction: string | null | undefined, decimals = 2): string {
  if (fraction == null || fraction === '') return '—';
  const v = toScaled(fraction, RATE_SCALE);
  if (v === null) return fraction;
  const monthlyScaled = (v * 100n * 10n ** 4n + 6n) / 12n; // escala 12 (8 + 4), redondeado
  return `${fromScaled(monthlyScaled, RATE_SCALE + 4, decimals)} %`;
}

// Porcentaje mensual en texto ("3") -> fracción anual nominal ("0.36000000").
export function monthlyPercentToAnnualFraction(percent: string): string | null {
  const v = toScaled(percent, 6);
  if (v === null) return null;
  return fromScaled(v * 12n, RATE_SCALE, RATE_SCALE);
}

// Porcentaje anual en texto ("36") -> porcentaje mensual en texto ("3").
export function annualPercentToMonthlyPercent(percent: string): string | null {
  const v = toScaled(percent, 6);
  if (v === null) return null;
  return trimZeros(fromScaled((v + 6n) / 12n, 6, 6));
}

// Fracción anual ("0.36000000") -> porcentaje anual en texto para editar ("36").
export function fractionToPercentInput(fraction: string | null | undefined): string {
  if (fraction == null || fraction === '') return '';
  const v = toScaled(fraction, RATE_SCALE);
  if (v === null) return '';
  return trimZeros(fromScaled(v * 100n, RATE_SCALE, 6));
}

// Quita ceros finales de un decimal en texto ("2.5000" -> "2.5"; "10" queda igual).
export function trimZeros(text: string): string {
  if (!text.includes('.')) return text;
  return text.replace(/0+$/, '').replace(/\.$/, '');
}
