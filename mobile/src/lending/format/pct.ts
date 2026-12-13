// Porcentaje (0–100) en texto con 2 decimales, sin aritmética: "33.3333" -> "33.33%".
export function formatPct(text: string | null | undefined): string {
  if (text == null || text === '') return '—';
  const m = /^(-?\d+)(?:\.(\d+))?$/.exec(text.trim());
  if (!m) return text;
  return `${m[1]}.${((m[2] ?? '') + '00').slice(0, 2)}%`;
}
