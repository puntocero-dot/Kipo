// Alta y edición de clientes (con identidad y hasta 5 referencias).
import { useLocalSearchParams, useRouter } from 'expo-router';
import React, { useEffect, useRef, useState } from 'react';
import { ActivityIndicator, StyleSheet, View } from 'react-native';
import { colors, spacing } from '../../ui/theme';
import { SelectField } from '../../ui/SelectField';
import { Card, PrimaryButton, Screen, SecondaryButton, SectionTitle } from '../../ui/ui';
import { newIdempotencyKey } from '../api/client';
import { getClientDetail, ReferenceInput, upsertClient } from '../api/clients';
import { lendingErrorMessage } from '../api/errors';
import { ErrorText, Field, Muted } from '../components/Field';
import { isIsoDate } from '../format/dates';
import { sanitizeDecimalInput } from '../format/decimal';
import { useActiveOrg } from '../hooks/useActiveOrg';
import { DocType, RISK_LABELS, RiskLevel } from '../types';

interface RefRow {
  name: string;
  phone: string;
  relationship: string;
}

const DOC_OPTIONS: { value: DocType; label: string }[] = [
  { value: 'DUI', label: 'DUI' },
  { value: 'NIT', label: 'NIT' },
  { value: 'PASAPORTE', label: 'Pasaporte' },
  { value: 'OTRO', label: 'Otro' },
];

export function ClientFormScreen() {
  const router = useRouter();
  const { id } = useLocalSearchParams<{ id?: string }>();
  const { org, canEditClients } = useActiveOrg();
  const editing = !!id;

  const [loading, setLoading] = useState(editing);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const keyRef = useRef(newIdempotencyKey());

  const [fullName, setFullName] = useState('');
  const [docType, setDocType] = useState<DocType>('DUI');
  const [docNumber, setDocNumber] = useState('');
  const [initialDoc, setInitialDoc] = useState('');
  const [initialDocType, setInitialDocType] = useState<DocType>('DUI');
  const [canSeeDoc, setCanSeeDoc] = useState(true);
  const [phone, setPhone] = useState('');
  const [email, setEmail] = useState('');
  const [address, setAddress] = useState('');
  const [city, setCity] = useState('');
  const [birthDate, setBirthDate] = useState('');
  const [occupation, setOccupation] = useState('');
  const [employer, setEmployer] = useState('');
  const [income, setIncome] = useState('');
  const [risk, setRisk] = useState<RiskLevel | ''>('');
  const [notes, setNotes] = useState('');
  const [refs, setRefs] = useState<RefRow[]>([]);

  useEffect(() => {
    if (!editing || !org || !id) return;
    let alive = true;
    (async () => {
      try {
        const c = await getClientDetail(org.id, id);
        if (!alive) return;
        if (!c) {
          setError('No encontramos a este cliente.');
          return;
        }
        setFullName(c.full_name);
        setDocType((c.doc_type as DocType) ?? 'DUI');
        setInitialDocType((c.doc_type as DocType) ?? 'DUI');
        setDocNumber(c.doc_number ?? '');
        setInitialDoc(c.doc_number ?? '');
        setCanSeeDoc(c.can_view_identity);
        setPhone(c.phone ?? '');
        setEmail(c.email ?? '');
        setAddress(c.address ?? '');
        setCity(c.city ?? '');
        setBirthDate(c.birth_date ?? '');
        setOccupation(c.occupation ?? '');
        setEmployer(c.employer ?? '');
        setIncome(c.monthly_income == null ? '' : String(c.monthly_income));
        setRisk(c.risk_level ?? '');
        setNotes(c.notes ?? '');
        setRefs(c.client_references.map((r) => ({ name: r.name, phone: r.phone ?? '', relationship: r.relationship ?? '' })));
      } catch (e) {
        if (alive) setError(lendingErrorMessage(e));
      } finally {
        if (alive) setLoading(false);
      }
    })();
    return () => {
      alive = false;
    };
  }, [editing, org?.id, id]);

  if (!org) return null;
  if (!canEditClients) {
    return (
      <Screen>
        <Card>
          <Muted>Tu rol no puede crear ni editar clientes.</Muted>
        </Card>
      </Screen>
    );
  }
  if (loading) return <Screen><ActivityIndicator color={colors.primary} style={{ marginVertical: spacing.xl }} /></Screen>;

  const updateRef = (i: number, patch: Partial<RefRow>) => setRefs((rs) => rs.map((r, k) => (k === i ? { ...r, ...patch } : r)));

  const submit = async () => {
    setError(null);
    if (fullName.trim().length < 2) return setError('Escribe el nombre completo del cliente.');
    const docChanged = !editing || docNumber.trim() !== initialDoc.trim() || docType !== initialDocType;
    if (docChanged && docNumber.trim().length < 4) return setError('Escribe el número de documento.');
    if (birthDate.trim() && !isIsoDate(birthDate)) return setError('La fecha de nacimiento debe ser AAAA-MM-DD (por ejemplo 1990-05-20).');
    if (income.trim() && !/^\d+(\.\d{1,2})?$/.test(income.trim())) return setError('El ingreso mensual debe ser un monto, por ejemplo 850.50.');
    const refList: ReferenceInput[] = refs
      .filter((r) => r.name.trim() || r.phone.trim() || r.relationship.trim())
      .map((r) => ({ name: r.name, phone: r.phone, relationship: r.relationship }));
    if (refList.some((r) => r.name.trim().length < 2)) return setError('Cada referencia necesita un nombre.');

    setBusy(true);
    try {
      const res = await upsertClient(
        org.id,
        {
          id: editing ? id : undefined,
          full_name: fullName,
          phone,
          email,
          address,
          city,
          birth_date: birthDate,
          occupation,
          employer,
          monthly_income: income,
          notes,
          risk_level: risk,
        },
        docChanged && canSeeDoc ? { doc_type: docType, doc_number: docNumber } : null,
        refList,
        keyRef.current,
      );
      keyRef.current = newIdempotencyKey();
      router.replace(`/creditos/clientes/${res.client_id}` as never);
    } catch (e) {
      setError(lendingErrorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <Screen>
      <Card>
        <SectionTitle icon="person-outline">Datos del cliente</SectionTitle>
        <View style={styles.form}>
          <Field label="Nombre completo *" value={fullName} onChangeText={setFullName} autoCapitalize="words" />
          {canSeeDoc ? (
            <>
              <SelectField label="Tipo de documento *" value={docType} options={DOC_OPTIONS} onChange={setDocType} />
              <Field
                label="Número de documento *"
                value={docNumber}
                onChangeText={setDocNumber}
                placeholder={docType === 'DUI' ? '01234567-8' : docType === 'NIT' ? '0614-010190-101-3' : ''}
                hint="Se guarda aparte y solo lo ven propietario, administrador y asesor."
              />
            </>
          ) : null}
          <Field label="Teléfono" value={phone} onChangeText={setPhone} keyboardType="phone-pad" placeholder="+503 7000-0000" />
          <Field label="Correo" value={email} onChangeText={setEmail} keyboardType="email-address" />
          <Field label="Dirección" value={address} onChangeText={setAddress} autoCapitalize="sentences" />
          <Field label="Ciudad" value={city} onChangeText={setCity} autoCapitalize="words" />
          <Field label="Fecha de nacimiento" value={birthDate} onChangeText={setBirthDate} placeholder="AAAA-MM-DD" />
          <Field label="Ocupación" value={occupation} onChangeText={setOccupation} autoCapitalize="sentences" />
          <Field label="Empleador" value={employer} onChangeText={setEmployer} autoCapitalize="words" />
          <Field label="Ingreso mensual (USD)" value={income} onChangeText={(t) => setIncome(sanitizeDecimalInput(t))} keyboardType="decimal-pad" placeholder="0.00" />
          <SelectField<RiskLevel | ''>
            label="Calificación interna"
            value={risk}
            onChange={setRisk}
            options={[{ value: '', label: 'Sin calificar' }, ...(['low', 'medium', 'high'] as RiskLevel[]).map((r) => ({ value: r, label: RISK_LABELS[r] }))]}
          />
          <Field label="Notas" value={notes} onChangeText={setNotes} multiline autoCapitalize="sentences" />
        </View>
      </Card>

      <Card>
        <SectionTitle icon="call-outline">Referencias (hasta 5)</SectionTitle>
        {refs.map((r, i) => (
          <View key={i} style={styles.form}>
            <Field label={`Referencia ${i + 1}: nombre`} value={r.name} onChangeText={(t) => updateRef(i, { name: t })} autoCapitalize="words" />
            <Field label="Teléfono" value={r.phone} onChangeText={(t) => updateRef(i, { phone: t })} keyboardType="phone-pad" />
            <Field label="Parentesco" value={r.relationship} onChangeText={(t) => updateRef(i, { relationship: t })} autoCapitalize="sentences" />
            <SecondaryButton label="Quitar referencia" tone="danger" onPress={() => setRefs((rs) => rs.filter((_, k) => k !== i))} />
          </View>
        ))}
        {refs.length < 5 && <SecondaryButton label="Agregar referencia" onPress={() => setRefs((rs) => [...rs, { name: '', phone: '', relationship: '' }])} />}
      </Card>

      <ErrorText>{error}</ErrorText>
      <PrimaryButton label={busy ? 'Guardando…' : editing ? 'Guardar cambios' : 'Crear cliente'} onPress={submit} disabled={busy} />
      <SecondaryButton label="Cancelar" onPress={() => router.back()} />
    </Screen>
  );
}

const styles = StyleSheet.create({
  form: { gap: 10 },
});
