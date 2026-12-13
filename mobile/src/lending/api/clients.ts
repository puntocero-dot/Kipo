// Wrappers de clientes (lending_api): vistas v_clients / v_client_detail y RPC
// upsert_client, set_client_status y search_clients.
import type { ClientDetail, ClientInput, ClientStatus, ClientSummary, DocType } from '../types';
import { newIdempotencyKey, rpc, selectView } from './client';
import { numTextOrNull } from './normalize';

export function listClients(orgId: string, status?: ClientStatus | null): Promise<ClientSummary[]> {
  return selectView<ClientSummary>('v_clients', (q) => {
    let query = q.eq('org_id', orgId);
    if (status) query = query.eq('status', status);
    return query.order('full_name', { ascending: true }).limit(300);
  });
}

// Búsqueda por nombre, código o documento (el documento solo coincide exacto
// salvo owner/admin/officer; ver 0034).
export function searchClients(orgId: string, query: string, status?: ClientStatus | null): Promise<ClientSummary[]> {
  return rpc<ClientSummary[]>('search_clients', {
    p_org_id: orgId,
    p_query: query.trim(),
    p_status: status ?? null,
    p_limit: 100,
  });
}

export async function getClientDetail(orgId: string, clientId: string): Promise<ClientDetail | null> {
  const rows = await selectView<ClientDetail>('v_client_detail', (q) => q.eq('org_id', orgId).eq('id', clientId).limit(1));
  const row = rows[0];
  return row ? { ...row, monthly_income: numTextOrNull(row.monthly_income) } : null;
}

export interface IdentityInput {
  doc_type: DocType;
  doc_number: string;
}
export interface ReferenceInput {
  name: string;
  phone?: string;
  relationship?: string;
}

function clean(client: ClientInput): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(client)) {
    if (v === undefined) continue;
    out[k] = typeof v === 'string' ? v.trim() : v;
  }
  return out;
}

// identity: solo se manda si es alta o si cambió el documento. references:
// null = no tocar las referencias.
export function upsertClient(
  orgId: string,
  client: ClientInput,
  identity: IdentityInput | null,
  references: ReferenceInput[] | null,
  idempotencyKey: string = newIdempotencyKey(),
): Promise<{ client_id: string; code: string; created: boolean; replayed: boolean }> {
  return rpc('upsert_client', {
    p_org_id: orgId,
    p_idempotency_key: idempotencyKey,
    p_client: clean(client),
    p_identity: identity ? { doc_type: identity.doc_type, doc_number: identity.doc_number.trim() } : null,
    p_references: references,
  });
}

export function setClientStatus(
  orgId: string,
  clientId: string,
  status: ClientStatus,
  reason: string,
  idempotencyKey: string = newIdempotencyKey(),
): Promise<{ client_id: string; status: ClientStatus; replayed: boolean }> {
  return rpc('set_client_status', {
    p_org_id: orgId,
    p_idempotency_key: idempotencyKey,
    p_client_id: clientId,
    p_status: status,
    p_reason: reason.trim() || null,
  });
}
