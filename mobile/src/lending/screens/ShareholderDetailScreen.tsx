// Socio: capital, participación y movimientos. Registrar aporte/retiro con
// vista previa antes de confirmar; reversar un movimiento con motivo.
import { useLocalSearchParams, useRouter } from 'expo-router';
import React, { useRef, useState } from 'react';
import { ActivityIndicator, StyleSheet, Text, View } from 'react-native';
import { colors, fonts, spacing } from '../../ui/theme';
import { SelectField } from '../../ui/SelectField';
import { Card, EmptyState, Pill, PrimaryButton, Screen, SecondaryButton, SectionTitle } from '../../ui/ui';
import { listCapitalMovements, previewCapitalMovement, recordCapitalMovement, reverseCapitalMovement, getShareholder } from '../api/capital';
import { newIdempotencyKey } from '../api/client';
import { lendingErrorMessage } from '../api/errors';
import { Chips } from '../components/Chips';
import { ErrorText, Field, Muted } from '../components/Field';
import { KeyValue } from '../components/KeyValue';
import { formatDate, isIsoDate, todayIso } from '../format/dates';
import { sanitizeDecimalInput } from '../format/decimal';
import { formatMoney } from '../format/money';
import { formatPct } from '../format/pct';
import { useActiveOrg } from '../hooks/useActiveOrg';
import { useLoad } from '../hooks/useLoad';
import { CAPITAL_KIND_LABELS, CapitalKind, CapitalMovement, CapitalPreview, PAYMENT_METHOD_LABELS } from '../types';

const METHOD_OPTIONS = Object.entries(PAYMENT_METHOD_LABELS).map(([value, label]) => ({ value, label }));

export function ShareholderDetailScreen() {
  const router = useRouter();
  const { id } = useLocalSearchParams<{ id: string }>();
  const { org, canManageCapital, canReadCapital } = useActiveOrg();
  const { data, loading, error, reload } = useLoad(async () => {
    if (!org || !id || !canReadCapital) return null;
    const [sh, mv] = await Promise.all([getShareholder(org.id, id), listCapitalMovements(org.id, id)]);
    return { sh, mv };
  }, [org?.id, id, canReadCapital]);

  const [kind, setKind] = useState<CapitalKind | null>(null);
  const [amount, setAmount] = useState('');
  const [valueDate, setValueDate] = useState(todayIso());
  const [method, setMethod] = useState('cash');
  const [reference, setReference] = useState('');
  const [reason, setReason] = useState('');
  const [preview, setPreview] = useState<CapitalPreview | null>(null);
  const [busy, setBusy] = useState(false);
  const [formError, setFormError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const key = useRef(newIdempotencyKey());

  const [revTarget, setRevTarget] = useState<CapitalMovement | null>(null);
  const [revReason, setRevReason] = useState('');
  const revKey = useRef(newIdempotencyKey());

  if (org && !canReadCapital) {
    return <Screen><EmptyState icon="lock-closed-outline" message="Tu rol no tiene acceso a los socios y su capital." /></Screen>;
  }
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
  const sh = data?.sh;
  if (!sh || !org) {
    return (
      <Screen>
        <EmptyState icon="people-outline" message="No encontramos a este socio en la organización." />
        <SecondaryButton label="Volver a Socios" onPress={() => router.replace('/creditos/socios' as never)} />
      </Screen>
    );
  }

  const resetForm = () => {
    setKind(null);
    setAmount('');
    setReference('');
    setReason('');
    setPreview(null);
    setFormError(null);
    setValueDate(todayIso());
    key.current = newIdempotencyKey();
  };

  const validate = (): string | null => {
    if (!kind) return 'Elige aporte o retiro.';
    if (!/^\d+(\.\d{1,2})?$/.test(amount) || /^0+(\.0+)?$/.test(amount)) return 'Escribe un monto mayor que cero.';
    if (!isIsoDate(valueDate)) return 'La fecha debe ser AAAA-MM-DD.';
    if (kind === 'withdrawal' && reason.trim().length < 3) return 'Todo retiro necesita un motivo.';
    return null;
  };

  const doPreview = async () => {
    setFormError(null);
    setNotice(null);
    const v = validate();
    if (v) return setFormError(v);
    setBusy(true);
    try {
      setPreview(await previewCapitalMovement(org.id, sh.id, kind!, amount, valueDate));
    } catch (e) {
      setFormError(lendingErrorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  const confirm = async () => {
    if (!kind || !preview?.ok) return;
    setBusy(true);
    setFormError(null);
    try {
      const res = await recordCapitalMovement(
        org.id,
        { shareholderId: sh.id, kind, amount, valueDate, method, reference, reason },
        key.current,
      );
      setNotice(`${CAPITAL_KIND_LABELS[kind]} registrado (asiento ${res.entry_number}).`);
      resetForm();
      await reload();
    } catch (e) {
      setFormError(lendingErrorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  const reverse = async () => {
    if (!revTarget) return;
    if (revReason.trim().length < 3) return setFormError('Escribe el motivo de la reversa.');
    setBusy(true);
    setFormError(null);
    try {
      await reverseCapitalMovement(org.id, revTarget.id, revReason, revKey.current);
      revKey.current = newIdempotencyKey();
      setRevTarget(null);
      setRevReason('');
      setNotice('Movimiento reversado.');
      await reload();
    } catch (e) {
      setFormError(lendingErrorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  const movements = data?.mv ?? [];

  return (
    <Screen>
      <Card>
        <SectionTitle
          icon="person-outline"
          right={sh.status === 'inactive' ? <Pill label="Inactivo" color={colors.gridline} textColor={colors.muted} /> : undefined}
        >
          {sh.full_name}
        </SectionTitle>
        <Text style={styles.big} accessibilityLabel="Capital del socio">{formatMoney(sh.capital_balance)}</Text>
        <Muted>Capital aportado vigente</Muted>
        <KeyValue label="Código" value={sh.code} />
        <KeyValue label="Participación" value={formatPct(sh.share_pct)} />
        <KeyValue label="Aportado" value={formatMoney(sh.contributed_total)} />
        <KeyValue label="Retirado" value={formatMoney(sh.withdrawn_total)} />
        {sh.doc_masked ? <KeyValue label="Documento" value={`${sh.doc_type ?? ''} ${sh.doc_masked}`} /> : null}
        {sh.phone ? <KeyValue label="Teléfono" value={sh.phone} /> : null}
        {sh.email ? <KeyValue label="Correo" value={sh.email} /> : null}
        {sh.joined_on ? <KeyValue label="Ingreso" value={formatDate(sh.joined_on)} /> : null}
        {canManageCapital && (
          <SecondaryButton label="Editar socio" onPress={() => router.push({ pathname: '/creditos/socios/editar', params: { id: sh.id } } as never)} />
        )}
      </Card>

      {notice ? <Text style={styles.notice}>{notice}</Text> : null}

      {canManageCapital && (
        <Card>
          <SectionTitle icon="swap-vertical-outline">Registrar movimiento</SectionTitle>
          <Chips<CapitalKind | 'none'>
            value={kind ?? 'none'}
            onChange={(v) => {
              if (v === 'none') return;
              setKind(v);
              setPreview(null);
              setFormError(null);
            }}
            options={[
              { value: 'contribution', label: 'Aporte' },
              { value: 'withdrawal', label: 'Retiro' },
            ]}
          />
          {kind && (
            <View style={styles.form}>
              <Field
                label="Monto (USD) *"
                value={amount}
                onChangeText={(t) => {
                  setAmount(sanitizeDecimalInput(t));
                  setPreview(null);
                }}
                keyboardType="decimal-pad"
                placeholder="0.00"
                accessibilityLabel="Monto"
              />
              <Field
                label="Fecha del movimiento *"
                value={valueDate}
                onChangeText={(t) => {
                  setValueDate(t);
                  setPreview(null);
                }}
                placeholder="AAAA-MM-DD"
              />
              <SelectField label="Medio" value={method} options={METHOD_OPTIONS} onChange={setMethod} />
              <Field label="Referencia" value={reference} onChangeText={setReference} placeholder="N.º de transferencia, recibo…" />
              {kind === 'withdrawal' && (
                <Field label="Motivo del retiro *" value={reason} onChangeText={setReason} autoCapitalize="sentences" accessibilityLabel="Motivo" />
              )}
              {!preview && <PrimaryButton label={busy ? 'Calculando…' : 'Ver vista previa'} onPress={doPreview} disabled={busy} />}
            </View>
          )}
          {preview && (
            <View style={styles.preview}>
              <Text style={styles.previewTitle}>Vista previa</Text>
              <KeyValue label="Caja antes → después" value={`${formatMoney(preview.cash_before)} → ${formatMoney(preview.cash_after)}`} />
              <KeyValue label="Capital antes → después" value={`${formatMoney(preview.capital_before)} → ${formatMoney(preview.capital_after)}`} />
              <KeyValue label="Participación" value={`${formatPct(preview.share_pct_before)} → ${formatPct(preview.share_pct_after)}`} />
              {!preview.ok && <ErrorText>{preview.problem ?? 'No se puede registrar este movimiento.'}</ErrorText>}
              {preview.ok && <PrimaryButton label={busy ? 'Registrando…' : `Confirmar ${CAPITAL_KIND_LABELS[preview.kind].toLowerCase()}`} onPress={confirm} disabled={busy} />}
              <SecondaryButton label="Editar datos" onPress={() => setPreview(null)} />
            </View>
          )}
          <ErrorText>{formError}</ErrorText>
          {kind && <SecondaryButton label="Cancelar" onPress={resetForm} />}
        </Card>
      )}

      <Card>
        <SectionTitle icon="list-outline">Movimientos</SectionTitle>
        {movements.length === 0 ? (
          <Muted>Sin movimientos todavía.</Muted>
        ) : (
          movements.map((m) => (
            <View key={m.id} style={styles.mv}>
              <View style={{ flex: 1 }}>
                <Text style={styles.mvTitle}>
                  {m.is_reversal ? 'Reversa de ' : ''}
                  {CAPITAL_KIND_LABELS[m.kind] ?? m.kind}
                  {m.is_reversed ? ' (reversado)' : ''}
                </Text>
                <Text style={styles.mvSub}>
                  {formatDate(m.value_date)} · asiento {m.entry_number}
                  {m.reason ? ` · ${m.reason}` : ''}
                </Text>
              </View>
              <View style={{ alignItems: 'flex-end', gap: 4 }}>
                <Text style={[styles.mvAmount, { color: m.signed_amount.startsWith('-') ? colors.critical : colors.textPrimary }]}>
                  {formatMoney(m.signed_amount)}
                </Text>
                {canManageCapital && !m.is_reversal && !m.is_reversed && (
                  <SecondaryButton label="Reversar" tone="danger" onPress={() => { setRevTarget(m); setFormError(null); }} />
                )}
              </View>
            </View>
          ))
        )}
        {revTarget && (
          <View style={styles.preview}>
            <Text style={styles.previewTitle}>
              Reversar {CAPITAL_KIND_LABELS[revTarget.kind]?.toLowerCase()} de {formatMoney(revTarget.amount)}
            </Text>
            <Field label="Motivo *" value={revReason} onChangeText={setRevReason} autoCapitalize="sentences" accessibilityLabel="Motivo de la reversa" />
            <ErrorText>{formError}</ErrorText>
            <PrimaryButton label={busy ? 'Reversando…' : 'Confirmar reversa'} onPress={reverse} disabled={busy} />
            <SecondaryButton label="Cancelar" onPress={() => { setRevTarget(null); setRevReason(''); setFormError(null); }} />
          </View>
        )}
      </Card>
    </Screen>
  );
}

const styles = StyleSheet.create({
  big: { fontFamily: fonts.displaySemibold, fontSize: 28, color: colors.textPrimary },
  form: { gap: 10, marginTop: spacing.sm },
  preview: { gap: 8, marginTop: spacing.md, padding: spacing.md, borderRadius: 12, backgroundColor: colors.primarySoft },
  previewTitle: { fontFamily: fonts.bodySemibold, fontSize: 14, color: colors.textPrimary },
  notice: { fontFamily: fonts.bodySemibold, fontSize: 13, color: colors.primary },
  mv: { flexDirection: 'row', gap: spacing.md, paddingVertical: spacing.sm, borderTopWidth: 1, borderColor: colors.gridline },
  mvTitle: { fontFamily: fonts.bodySemibold, fontSize: 14, color: colors.textPrimary },
  mvSub: { fontFamily: fonts.body, fontSize: 12, color: colors.muted },
  mvAmount: { fontFamily: fonts.bodySemibold, fontSize: 14 },
});
