// Wrappers tipados de las RPC/vistas de organización (lending_api).
import type { CreateOrganizationInput, MyOrganization, OrgSettings } from '../types';
import { newIdempotencyKey, rpc, selectView } from './client';

export function listMyOrganizations(): Promise<MyOrganization[]> {
  return selectView<MyOrganization>('v_my_organizations', (q) => q.order('created_at', { ascending: true }));
}

// `idempotencyKey` debe generarse al abrir el formulario y reutilizarse si se
// reintenta el envío (misma llave = misma organización, nunca dos).
export function createOrganization(
  input: CreateOrganizationInput,
  idempotencyKey: string = newIdempotencyKey(),
): Promise<{ org_id: string; name: string; role: 'owner'; replayed: boolean }> {
  return rpc('create_organization', {
    p_name: input.name.trim(),
    p_idempotency_key: idempotencyKey,
    p_legal_name: input.legalName?.trim() || null,
    // País, moneda y zona horaria toman los valores por defecto del servidor
    // (SV / USD / America/El_Salvador).
  });
}

export function updateOrganizationSettings(
  orgId: string,
  settings: Partial<OrgSettings>,
  reason?: string,
  idempotencyKey: string = newIdempotencyKey(),
): Promise<{ org_id: string; settings: OrgSettings; replayed: boolean }> {
  return rpc('update_organization_settings', {
    p_org_id: orgId,
    p_idempotency_key: idempotencyKey,
    p_settings: settings,
    p_reason: reason ?? null,
  });
}

export function acceptInvitation(code: string, displayName?: string, idempotencyKey: string = newIdempotencyKey()) {
  return rpc<{ org_id: string; member_id: string; role: string; replayed: boolean }>('accept_invitation', {
    p_code: code.trim(),
    p_idempotency_key: idempotencyKey,
    p_display_name: displayName?.trim() || null,
  });
}
