// Fechas de Créditos: siempre texto ISO "AAAA-MM-DD" (sin zonas horarias).

const MONTHS = ['ene', 'feb', 'mar', 'abr', 'may', 'jun', 'jul', 'ago', 'sep', 'oct', 'nov', 'dic'];

export function todayIso(): string {
  const d = new Date();
  return toIso(d.getFullYear(), d.getMonth() + 1, d.getDate());
}

// Fecha de hoy en la zona horaria de la organización (el servidor rechaza fechas futuras
// según esa zona, y el celular puede estar en otra).
export function todayInTimezone(timeZone: string | null | undefined): string {
  try {
    if (timeZone) {
      const parts = new Intl.DateTimeFormat('en-CA', { timeZone, year: 'numeric', month: '2-digit', day: '2-digit' }).format(new Date());
      if (/^\d{4}-\d{2}-\d{2}$/.test(parts)) return parts;
    }
  } catch {
    // zona desconocida: se usa la fecha del dispositivo
  }
  return todayIso();
}

function toIso(y: number, m: number, d: number): string {
  return `${String(y).padStart(4, '0')}-${String(m).padStart(2, '0')}-${String(d).padStart(2, '0')}`;
}

export function isIsoDate(text: string): boolean {
  const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(text.trim());
  if (!m) return false;
  const y = Number(m[1]);
  const mo = Number(m[2]);
  const d = Number(m[3]);
  const dt = new Date(Date.UTC(y, mo - 1, d));
  return dt.getUTCFullYear() === y && dt.getUTCMonth() === mo - 1 && dt.getUTCDate() === d;
}

// "2025-01-31" -> "31 ene 2025"
export function formatDate(iso: string | null | undefined): string {
  if (!iso) return '—';
  const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(iso);
  if (!m) return iso;
  return `${Number(m[3])} ${MONTHS[Number(m[2]) - 1] ?? m[2]} ${m[1]}`;
}

// Primera fecha de vencimiento sugerida: en 30 días (semanal 7, quincenal 14);
// en frecuencia bimensual, el próximo día 15 o fin de mes.
export function suggestedFirstDueDate(frequency: string): string {
  const now = new Date();
  const y = now.getFullYear();
  const mo = now.getMonth(); // 0-11
  const d = now.getDate();
  if (frequency === 'semimonthly') {
    const eom = new Date(y, mo + 1, 0).getDate();
    if (d < 15) return toIso(y, mo + 1, 15);
    if (d < eom) return toIso(y, mo + 1, eom);
    return toIso(mo === 11 ? y + 1 : y, ((mo + 1) % 12) + 1, 15);
  }
  const days = frequency === 'weekly' ? 7 : frequency === 'biweekly' ? 14 : 30;
  const t = new Date(y, mo, d + days);
  return toIso(t.getFullYear(), t.getMonth() + 1, t.getDate());
}
