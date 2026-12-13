// PostgREST entrega las columnas numeric de las vistas como números JSON
// (0.36, 1000). La app maneja montos y tasas siempre como texto: aquí se
// normalizan al leer, sin hacer aritmética. (Las RPC ya devuelven texto.)
export function numText(value: unknown): string {
  if (value === null || value === undefined) return '';
  if (typeof value === 'string') return value;
  if (typeof value === 'number') {
    const s = String(value);
    return /e/i.test(s) ? value.toFixed(10).replace(/0+$/, '').replace(/\.$/, '') : s;
  }
  return String(value);
}

export function numTextOrNull(value: unknown): string | null {
  return value === null || value === undefined ? null : numText(value);
}
