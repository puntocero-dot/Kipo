// Verificación en dos pasos (Supabase Auth MFA, TOTP). Créditos exige aal2 para
// escribir. Como hay un solo operador, el enrolamiento pide DOS factores
// (teléfono principal y uno de respaldo) para no quedar fuera si se pierde el
// celular (docs/creditos/PLAN.md, §7.2 punto 4).
import { supabase } from '../../platform/supabase';
import { toLendingError } from './errors';
import type { MfaStatus } from '../types';

function auth() {
  if (!supabase) throw toLendingError('Supabase no está configurado en esta app.');
  return supabase.auth;
}

export const MIN_MFA_FACTORS = 2;

export async function getMfaStatus(): Promise<MfaStatus> {
  const [aal, factors] = await Promise.all([auth().mfa.getAuthenticatorAssuranceLevel(), auth().mfa.listFactors()]);
  if (aal.error) throw toLendingError(aal.error);
  if (factors.error) throw toLendingError(factors.error);
  return {
    currentLevel: aal.data.currentLevel,
    nextLevel: aal.data.nextLevel,
    // listFactors().totp solo trae factores ya verificados.
    verifiedFactors: factors.data.totp.map((f) => ({ id: f.id, friendlyName: f.friendly_name ?? null })),
  };
}

export interface MfaEnrollment {
  factorId: string;
  qrSvg: string; // SVG listo para <SvgXml>
  secret: string; // clave para escribir a mano / guardar como respaldo
  uri: string; // otpauth://
}

function svgFromDataUri(dataUri: string): string {
  // Supabase devuelve "data:image/svg+xml;utf-8,<svg ...>" (a veces con %XX).
  const comma = dataUri.indexOf(',');
  const body = comma >= 0 ? dataUri.slice(comma + 1) : dataUri;
  try {
    return decodeURIComponent(body);
  } catch {
    return body;
  }
}

// Inicia el enrolamiento de un factor TOTP. Primero limpia factores a medio
// enrolar (sin verificar): Supabase rechaza repetir el mismo nombre.
export async function startEnrollment(friendlyName: string): Promise<MfaEnrollment> {
  const all = await auth().mfa.listFactors();
  if (all.error) throw toLendingError(all.error);
  for (const f of all.data.all) {
    if (f.factor_type === 'totp' && f.status === 'unverified') {
      await auth().mfa.unenroll({ factorId: f.id });
    }
  }
  const { data, error } = await auth().mfa.enroll({ factorType: 'totp', friendlyName });
  if (error) throw toLendingError(error);
  return {
    factorId: data.id,
    qrSvg: svgFromDataUri(data.totp.qr_code),
    secret: data.totp.secret,
    uri: data.totp.uri,
  };
}

// Verifica un código de 6 dígitos contra un factor (sirve para confirmar el
// enrolamiento y para subir la sesión de aal1 a aal2 al volver a entrar).
export async function verifyCode(factorId: string, code: string): Promise<void> {
  const { error } = await auth().mfa.challengeAndVerify({ factorId, code: code.replace(/\s+/g, '') });
  if (error) throw toLendingError(error);
}

export async function cancelEnrollment(factorId: string): Promise<void> {
  await auth().mfa.unenroll({ factorId });
}
