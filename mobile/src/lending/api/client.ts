// Cliente de lending_api: único punto por el que Créditos habla con la base de
// datos. Solo RPC y vistas de `lending_api` (las tablas de `lending` no están
// expuestas). Ninguna escritura directa a tablas.
import * as Crypto from 'expo-crypto';
import { supabase } from '../../platform/supabase';
import { toLendingError } from './errors';

function api() {
  if (!supabase) throw toLendingError('Supabase no está configurado en esta app.');
  return supabase.schema('lending_api');
}

// Llave de idempotencia de una operación de escritura: se genera UNA vez por
// intento de la persona (al abrir el formulario / al tocar "Confirmar") y se
// reutiliza en los reintentos, así repetir el envío no duplica nada.
export function newIdempotencyKey(): string {
  return Crypto.randomUUID();
}

export async function rpc<T>(fn: string, args: Record<string, unknown>): Promise<T> {
  const { data, error } = await api().rpc(fn, args);
  if (error) throw toLendingError(error);
  return data as T;
}

export async function selectView<T>(view: string, build?: (q: any) => any): Promise<T[]> {
  let q: any = api().from(view).select('*');
  if (build) q = build(q);
  const { data, error } = await q;
  if (error) throw toLendingError(error);
  return (data ?? []) as T[];
}
