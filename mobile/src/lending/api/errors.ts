// Errores con código propio de lending_api. Las RPC lanzan excepciones cuyo
// mensaje empieza con "LND###: ..." (ver supabase/migrations/0028–0030);
// aquí se traducen a mensajes para la persona usuaria.

export const LND_MESSAGES: Record<string, string> = {
  LND001: 'No hay saldo de caja suficiente para esta operación.',
  LND002: 'Tu sesión terminó. Vuelve a iniciar sesión.',
  LND003: 'No tienes permiso para hacer esto en esta organización.',
  LND004: 'Esta operación requiere verificación en dos pasos. Ingresa el código de tu app autenticadora.',
  LND005: 'Esta operación ya se había enviado con otra llave. Recarga la pantalla e inténtalo de nuevo.',
  LND006: 'Hay datos inválidos. Revisa lo que escribiste.',
  LND007: 'La organización no existe o está suspendida.',
  LND008: 'La invitación no existe, ya se usó, venció o es para otro correo.',
  LND009: 'Esa acción no está permitida por las reglas de miembros de la organización.',
  LND010: 'La tasa supera el tope legal vigente, o no hay un tope vigente cargado.',
  LND011: 'La fecha cae en un período ya cerrado.',
  LND012: 'Este registro es de solo anexado: no se edita ni se borra.',
  LND013: 'Alcanzaste el máximo de organizaciones que puedes crear.',
  LND016: 'Con doble control activo, esto lo debe decidir otra persona distinta de quien lo solicitó.',
  LND015: 'El asiento contable no cuadra (débitos distintos de créditos).',
  LND014: 'Tu cuenta no está autorizada para crear organizaciones de crédito.',
};

const GENERIC = 'No se pudo completar la operación. Inténtalo de nuevo.';

export class LendingError extends Error {
  readonly code: string | null;
  readonly userMessage: string;

  constructor(code: string | null, userMessage: string, raw?: string) {
    super(raw ?? userMessage);
    this.name = 'LendingError';
    this.code = code;
    this.userMessage = userMessage;
  }
}

const CODE_RE = /\bLND\d{3}\b/;
const CODE_PREFIX_RE = /^.*?\bLND\d{3}:\s*/s;
const DETAIL_CODES = new Set(['LND001', 'LND006', 'LND010']);

interface PostgrestLikeError {
  message?: string;
  hint?: string | null;
  code?: string;
}

export function toLendingError(err: unknown): LendingError {
  if (err instanceof LendingError) return err;
  const e = (err ?? {}) as PostgrestLikeError;
  const raw = e.message ?? (typeof err === 'string' ? err : '');
  const code = raw.match(CODE_RE)?.[0] ?? e.hint?.match(CODE_RE)?.[0] ?? null;
  if (code && LND_MESSAGES[code]) {
    // LND006 (datos inválidos) y LND010 (tope legal) traen en el mensaje del
    // servidor el detalle concreto ("Ya existe un plan con ese nombre.",
    // "La TEA del plan ... supera el tope ..."): es más útil que el genérico.
    const detail = DETAIL_CODES.has(code) ? raw.replace(CODE_PREFIX_RE, '').trim() : '';
    return new LendingError(code, detail || LND_MESSAGES[code], raw);
  }
  // Errores de Postgres/PostgREST conocidos
  if (e.code === '42501') {
    return new LendingError(null, 'Sin acceso. Si es la primera vez, el administrador debe habilitar el módulo (esquema lending_api).', raw);
  }
  if (e.code === 'PGRST106' || /schema must be one of|invalid schema/i.test(raw)) {
    return new LendingError(null, 'El módulo de créditos aún no está habilitado en el servidor (falta exponer el esquema lending_api).', raw);
  }
  if (/failed to fetch|network/i.test(raw)) {
    return new LendingError(null, 'Sin conexión con el servidor. Revisa tu internet.', raw);
  }
  return new LendingError(null, GENERIC, raw || undefined);
}

export function lendingErrorMessage(err: unknown): string {
  return toLendingError(err).userMessage;
}
