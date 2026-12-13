// Documentos KYC de clientes: bucket privado `lending-kyc` (ruta
// {org_id}/{client_id}/{archivo}). Se sube con URL firmada de subida y se
// registra con la RPC; se lee con URL firmada de corta vida.
import * as Crypto from 'expo-crypto';
import { supabase } from '../../platform/supabase';
import type { DocumentKind } from '../types';
import { newIdempotencyKey, rpc } from './client';
import { toLendingError } from './errors';

export const KYC_BUCKET = 'lending-kyc';
export const KYC_MAX_BYTES = 10 * 1024 * 1024; // igual que el bucket (0035)
export const KYC_MIME_TYPES = ['image/jpeg', 'image/png', 'image/webp', 'application/pdf'] as const;
const EXT: Record<string, string> = { 'image/jpeg': 'jpg', 'image/png': 'png', 'image/webp': 'webp', 'application/pdf': 'pdf' };

export interface PickedFile {
  blob: Blob;
  mime: string;
  size: number;
}

export function validatePickedFile(file: PickedFile): string | null {
  if (!(KYC_MIME_TYPES as readonly string[]).includes(file.mime)) return 'Solo se aceptan imágenes (JPG, PNG, WEBP) o PDF.';
  if (file.size <= 0) return 'El archivo está vacío.';
  if (file.size > KYC_MAX_BYTES) return 'El archivo supera el máximo de 10 MB.';
  return null;
}

function storage() {
  if (!supabase) throw toLendingError('Supabase no está configurado en esta app.');
  return supabase.storage.from(KYC_BUCKET);
}

// Sube el archivo y lo registra. Devuelve el id del documento.
export async function uploadClientDocument(
  orgId: string,
  clientId: string,
  kind: DocumentKind,
  file: PickedFile,
  idempotencyKey: string = newIdempotencyKey(),
): Promise<{ document_id: string }> {
  const problem = validatePickedFile(file);
  if (problem) throw toLendingError(problem);
  const path = `${orgId}/${clientId}/${Crypto.randomUUID()}.${EXT[file.mime]}`;
  const signed = await storage().createSignedUploadUrl(path);
  if (signed.error || !signed.data) throw toLendingError(signed.error ?? 'No se pudo preparar la subida.');
  const up = await storage().uploadToSignedUrl(path, signed.data.token, file.blob, { contentType: file.mime });
  if (up.error) throw toLendingError(up.error);
  return rpc<{ document_id: string }>('register_client_document', {
    p_org_id: orgId,
    p_idempotency_key: idempotencyKey,
    p_client_id: clientId,
    p_kind: kind,
    p_storage_path: path,
    p_mime: file.mime,
    p_size_bytes: file.size,
  });
}

// URL firmada de lectura de 60 segundos (el bucket es privado).
export async function signedDocumentUrl(storagePath: string): Promise<string> {
  const res = await storage().createSignedUrl(storagePath, 60);
  if (res.error || !res.data) throw toLendingError(res.error ?? 'No se pudo abrir el documento.');
  return res.data.signedUrl;
}
