// Alta y edición de socios (owner/admin).
import { useLocalSearchParams, useRouter } from 'expo-router';
import React, { useEffect, useRef, useState } from 'react';
import { ActivityIndicator, StyleSheet, View } from 'react-native';
import { colors, spacing } from '../../ui/theme';
import { SelectField } from '../../ui/SelectField';
import { Card, EmptyState, PrimaryButton, Screen, SecondaryButton, SectionTitle } from '../../ui/ui';
import { newIdempotencyKey } from '../api/client';
import { getShareholder, upsertShareholder } from '../api/capital';
import { lendingErrorMessage } from '../api/errors';
import { ErrorText, Field } from '../components/Field';
import { isIsoDate, todayIso } from '../format/dates';
import { useActiveOrg } from '../hooks/useActiveOrg';
import type { DocType, ShareholderStatus } from '../types';

const DOC_OPTIONS: { value: DocType | ''; label: string }[] = [
  { value: '', label: 'Sin documento' },
  { value: 'DUI', label: 'DUI' },
  { value: 'NIT', label: 'NIT' },
  { value: 'PASAPORTE', label: 'Pasaporte' },
  { value: 'OTRO', label: 'Otro' },
];

export function ShareholderFormScreen() {
  const router = useRouter();
  const { id } = useLocalSearchParams<{ id?: string }>();
  const { org, canManageCapital } = useActiveOrg();
  const editing = !!id;
  const [loading, setLoading] = useState(editing);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const keyRef = useRef(newIdempotencyKey());

  const [fullName, setFullName] = useState('');
  const [docType, setDocType] = useState<DocType | ''>('');
  const [docNumber, setDocNumber] = useState('');
  const [phone, setPhone] = useState('');
  const [email, setEmail] = useState('');
  const [joinedOn, setJoinedOn] = useState(todayIso());
  const [status, setStatus] = useState<ShareholderStatus>('active');
  const [notes, setNotes] = useState('');

  useEffect(() => {
    if (!editing || !org || !id) return;
    let alive = true;
    getShareholder(org.id, id)
      .then((s) => {
        if (!alive || !s) return;
        setFullName(s.full_name);
        setPhone(s.phone ?? '');
        setEmail(s.email ?? '');
        setJoinedOn(s.joined_on ?? '');
        setStatus(s.status);
        setNotes(s.notes ?? '');
      })
      .catch((e) => alive && setError(lendingErrorMessage(e)))
      .finally(() => alive && setLoading(false));
    return () => {
      alive = false;
    };
  }, [editing, org?.id, id]);

  if (org && !canManageCapital) {
    return (
      <Screen>
        <EmptyState icon="lock-closed-outline" message="Solo propietario y administrador pueden registrar socios." />
      </Screen>
    );
  }
  if (loading) return <Screen><ActivityIndicator color={colors.primary} style={{ marginVertical: spacing.xl }} /></Screen>;

  const submit = async () => {
    setError(null);
    if (!org) return;
    if (fullName.trim().length < 2) return setError('Escribe el nombre completo del socio.');
    if (joinedOn.trim() && !isIsoDate(joinedOn)) return setError('La fecha de ingreso debe ser AAAA-MM-DD.');
    if (docType && !docNumber.trim()) return setError('Escribe el número de documento o quita el tipo.');
    setBusy(true);
    try {
      const res = await upsertShareholder(
        org.id,
        {
          id: editing ? id : undefined,
          full_name: fullName,
          phone,
          email,
          joined_on: joinedOn,
          status,
          notes,
          ...(docType && docNumber.trim() ? { doc_type: docType, doc_number: docNumber } : {}),
        },
        keyRef.current,
      );
      keyRef.current = newIdempotencyKey();
      router.replace({ pathname: '/creditos/socios/[id]', params: { id: res.shareholder_id } } as never);
    } catch (e) {
      setError(lendingErrorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <Screen>
      <Card>
        <SectionTitle icon="people-outline">{editing ? 'Datos del socio' : 'Nuevo socio'}</SectionTitle>
        <View style={styles.form}>
          <Field label="Nombre completo *" value={fullName} onChangeText={setFullName} autoCapitalize="words" />
          <SelectField<DocType | ''> label="Tipo de documento" value={docType} options={DOC_OPTIONS} onChange={setDocType} />
          {docType ? (
            <Field
              label={editing ? 'Número de documento (déjalo vacío para no cambiarlo)' : 'Número de documento *'}
              value={docNumber}
              onChangeText={setDocNumber}
              hint="Solo se guarda enmascarado y un código de verificación."
            />
          ) : null}
          <Field label="Teléfono" value={phone} onChangeText={setPhone} keyboardType="phone-pad" />
          <Field label="Correo" value={email} onChangeText={setEmail} keyboardType="email-address" />
          <Field label="Fecha de ingreso" value={joinedOn} onChangeText={setJoinedOn} placeholder="AAAA-MM-DD" />
          {editing && (
            <SelectField<ShareholderStatus>
              label="Estado"
              value={status}
              onChange={setStatus}
              options={[
                { value: 'active', label: 'Activo' },
                { value: 'inactive', label: 'Inactivo (sin capital)' },
              ]}
            />
          )}
          <Field label="Notas" value={notes} onChangeText={setNotes} multiline autoCapitalize="sentences" />
        </View>
      </Card>
      <ErrorText>{error}</ErrorText>
      <PrimaryButton label={busy ? 'Guardando…' : editing ? 'Guardar cambios' : 'Registrar socio'} onPress={submit} disabled={busy} />
      <SecondaryButton label="Cancelar" onPress={() => router.back()} />
    </Screen>
  );
}

const styles = StyleSheet.create({ form: { gap: 10 } });
