// Ficha del cliente: datos, documento (completo o enmascarado según el rol),
// referencias, documentos KYC (subida con URL firmada) y estado.
import { useLocalSearchParams, useRouter } from 'expo-router';
import React, { useRef, useState } from 'react';
import { ActivityIndicator, Linking, Pressable, StyleSheet, Text, View } from 'react-native';
import { colors, fonts, spacing } from '../../ui/theme';
import { Card, EmptyState, Pill, PrimaryButton, Screen, SecondaryButton, SectionTitle } from '../../ui/ui';
import { getClientDetail, setClientStatus } from '../api/clients';
import { signedDocumentUrl, uploadClientDocument } from '../api/documents';
import { lendingErrorMessage } from '../api/errors';
import { newIdempotencyKey } from '../api/client';
import { ErrorText, Field, Muted } from '../components/Field';
import { pickKycFile } from '../components/FilePicker';
import { KeyValue } from '../components/KeyValue';
import { useActiveOrg } from '../hooks/useActiveOrg';
import { useLoad } from '../hooks/useLoad';
import { formatDate } from '../format/dates';
import { formatMoney } from '../format/money';
import { CLIENT_STATUS_LABELS, ClientStatus, DOCUMENT_KIND_LABELS, DocumentKind, RISK_LABELS } from '../types';
import { STATUS_COLORS } from './ClientsScreen';

const UPLOAD_KINDS: DocumentKind[] = ['id_front', 'id_back', 'proof_income', 'contract', 'other'];

export function ClientDetailScreen() {
  const router = useRouter();
  const { id } = useLocalSearchParams<{ id: string }>();
  const { org, canEditClients } = useActiveOrg();
  const { data: client, loading, error, reload } = useLoad(async () => (org && id ? getClientDetail(org.id, id) : null), [org?.id, id]);

  const [busy, setBusy] = useState<string | null>(null);
  const [actionError, setActionError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const [statusTarget, setStatusTarget] = useState<ClientStatus | null>(null);
  const [reason, setReason] = useState('');
  const statusKey = useRef(newIdempotencyKey());

  if (loading) return <Screen><ActivityIndicator color={colors.primary} style={{ marginVertical: spacing.xl }} /></Screen>;
  if (error) {
    return (
      <Screen>
        <Card>
          <ErrorText>{error}</ErrorText>
          <SecondaryButton label="Reintentar" onPress={reload} />
        </Card>
      </Screen>
    );
  }
  if (!client || !org) {
    return (
      <Screen>
        <EmptyState icon="person-outline" message="No encontramos a este cliente en la organización." />
        <SecondaryButton label="Volver a Clientes" onPress={() => router.replace('/creditos/clientes')} />
      </Screen>
    );
  }

  const upload = async (kind: DocumentKind) => {
    setActionError(null);
    setNotice(null);
    setBusy(`upload-${kind}`);
    try {
      const file = await pickKycFile();
      if (!file) return;
      await uploadClientDocument(org.id, client.id, kind, file);
      setNotice('Documento guardado.');
      await reload();
    } catch (e) {
      setActionError(lendingErrorMessage(e));
    } finally {
      setBusy(null);
    }
  };

  const openDoc = async (path: string) => {
    setActionError(null);
    setBusy(`open-${path}`);
    try {
      const url = await signedDocumentUrl(path);
      await Linking.openURL(url);
    } catch (e) {
      setActionError(lendingErrorMessage(e));
    } finally {
      setBusy(null);
    }
  };

  const applyStatus = async () => {
    if (!statusTarget) return;
    setActionError(null);
    setBusy('status');
    try {
      await setClientStatus(org.id, client.id, statusTarget, reason, statusKey.current);
      statusKey.current = newIdempotencyKey();
      setStatusTarget(null);
      setReason('');
      await reload();
    } catch (e) {
      setActionError(lendingErrorMessage(e));
    } finally {
      setBusy(null);
    }
  };

  const colorsFor = STATUS_COLORS[client.status];
  return (
    <Screen>
      <Card>
        <SectionTitle
          icon="person-outline"
          right={<Pill label={CLIENT_STATUS_LABELS[client.status]} color={colorsFor.bg} textColor={colorsFor.fg} />}
        >
          {client.full_name}
        </SectionTitle>
        <KeyValue label="Código" value={client.code} />
        <KeyValue
          label={client.doc_type ?? 'Documento'}
          value={client.doc_number ?? client.doc_masked ?? '—'}
        />
        {!client.can_view_identity && <Muted>Tu rol ve el documento enmascarado.</Muted>}
        <KeyValue label="Teléfono" value={client.phone ?? '—'} />
        <KeyValue label="Correo" value={client.email ?? '—'} />
        <KeyValue label="Dirección" value={[client.address, client.city].filter(Boolean).join(', ') || '—'} />
        <KeyValue label="Nacimiento" value={formatDate(client.birth_date)} />
        <KeyValue label="Ocupación" value={client.occupation ?? '—'} />
        <KeyValue label="Empleador" value={client.employer ?? '—'} />
        <KeyValue label="Ingreso mensual" value={client.monthly_income == null ? '—' : formatMoney(String(client.monthly_income), org.currency)} />
        <KeyValue label="Calificación interna" value={client.risk_level ? RISK_LABELS[client.risk_level] : '—'} />
        {client.notes ? <KeyValue label="Notas" value={client.notes} /> : null}
        {canEditClients && (
          <SecondaryButton label="Editar ficha" onPress={() => router.push({ pathname: '/creditos/clientes/editar', params: { id: client.id } } as never)} />
        )}
      </Card>

      <Card>
        <SectionTitle icon="call-outline">Referencias</SectionTitle>
        {client.client_references.length === 0 ? (
          <Muted>Sin referencias registradas.</Muted>
        ) : (
          client.client_references.map((r) => (
            <KeyValue key={r.id} label={r.name} value={[r.relationship, r.phone].filter(Boolean).join(' · ') || '—'} />
          ))
        )}
      </Card>

      <Card>
        <SectionTitle icon="document-text-outline">Documentos</SectionTitle>
        {!client.can_view_identity ? (
          <Muted>Los documentos de identidad solo los ven propietario, administrador y asesor.</Muted>
        ) : (
          <>
            {client.documents.length === 0 && <Muted>Aún no hay documentos cargados.</Muted>}
            {client.documents.map((d) => (
              <View key={d.id} style={styles.docRow}>
                <View style={{ flex: 1 }}>
                  <Text style={styles.docKind}>{DOCUMENT_KIND_LABELS[d.kind]}</Text>
                  <Text style={styles.docMeta}>
                    {d.mime === 'application/pdf' ? 'PDF' : 'Imagen'} · {formatDate(d.created_at)}
                  </Text>
                </View>
                <Pressable onPress={() => openDoc(d.storage_path)} disabled={busy !== null} accessibilityRole="button">
                  <Text style={styles.link}>{busy === `open-${d.storage_path}` ? 'Abriendo…' : 'Ver'}</Text>
                </Pressable>
              </View>
            ))}
            {canEditClients && (
              <View style={{ gap: spacing.sm, marginTop: spacing.sm }}>
                <Muted>Subir un documento (imagen JPG, PNG, WEBP o PDF, hasta 10 MB):</Muted>
                {UPLOAD_KINDS.map((k) => (
                  <SecondaryButton
                    key={k}
                    label={busy === `upload-${k}` ? 'Subiendo…' : `Subir: ${DOCUMENT_KIND_LABELS[k]}`}
                    onPress={() => (busy === null ? upload(k) : undefined)}
                  />
                ))}
              </View>
            )}
          </>
        )}
        {notice ? <Text style={styles.notice}>{notice}</Text> : null}
      </Card>

      {canEditClients && (
        <Card>
          <SectionTitle icon="shield-outline">Estado del cliente</SectionTitle>
          {statusTarget ? (
            <View style={{ gap: spacing.sm }}>
              <Muted>
                {statusTarget === 'active'
                  ? 'Vas a reactivar a este cliente.'
                  : `Vas a marcar a este cliente como ${CLIENT_STATUS_LABELS[statusTarget].toLowerCase()}. Escribe el motivo (queda en la bitácora).`}
              </Muted>
              {statusTarget !== 'active' && <Field label="Motivo" value={reason} onChangeText={setReason} placeholder="Ej. Mora con otra financiera" autoCapitalize="sentences" />}
              <PrimaryButton label={busy === 'status' ? 'Guardando…' : 'Confirmar'} onPress={applyStatus} disabled={busy !== null} />
              <SecondaryButton label="Cancelar" onPress={() => { setStatusTarget(null); setReason(''); }} />
            </View>
          ) : (
            <View style={{ gap: spacing.sm }}>
              {client.status !== 'active' && <SecondaryButton label="Reactivar cliente" onPress={() => setStatusTarget('active')} />}
              {client.status !== 'blocked' && <SecondaryButton label="Bloquear cliente" tone="danger" onPress={() => setStatusTarget('blocked')} />}
              {client.status !== 'archived' && <SecondaryButton label="Archivar cliente" tone="danger" onPress={() => setStatusTarget('archived')} />}
            </View>
          )}
        </Card>
      )}
      <ErrorText>{actionError}</ErrorText>
    </Screen>
  );
}

const styles = StyleSheet.create({
  docRow: { flexDirection: 'row', alignItems: 'center', gap: spacing.md, paddingVertical: spacing.sm, borderTopWidth: 1, borderColor: colors.gridline },
  docKind: { fontFamily: fonts.bodySemibold, fontSize: 13.5, color: colors.textPrimary },
  docMeta: { fontFamily: fonts.body, fontSize: 12, color: colors.muted },
  link: { fontFamily: fonts.bodySemibold, fontSize: 13, color: colors.primary },
  notice: { fontFamily: fonts.bodyMedium, fontSize: 12.5, color: colors.good },
});
