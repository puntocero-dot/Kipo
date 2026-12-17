// Interés moratorio (PLAN 6.11): interruptor de la organización y condonación de mora.
// Solo el propietario. Apagado por defecto: encenderlo exige un motivo, solo cobra desde
// la fecha de activación y únicamente a préstamos con cláusula de mora en su contrato.
import { useRouter } from 'expo-router';
import React, { useRef, useState } from 'react';
import { ActivityIndicator, StyleSheet, Text, View } from 'react-native';
import { colors, fonts, spacing } from '../../ui/theme';
import { SelectField } from '../../ui/SelectField';
import { Card, EmptyState, PrimaryButton, Screen, SecondaryButton, SectionTitle } from '../../ui/ui';
import { newIdempotencyKey } from '../api/client';
import { lendingErrorMessage } from '../api/errors';
import { listLoans, loanPosition } from '../api/loans';
import { setLateInterest, waivePenalty } from '../api/payments';
import { ErrorText, Field, Muted } from '../components/Field';
import { KeyValue } from '../components/KeyValue';
import { formatDate } from '../format/dates';
import { sanitizeDecimalInput } from '../format/decimal';
import { formatMoney } from '../format/money';
import { useActiveOrg } from '../hooks/useActiveOrg';
import { useLoad } from '../hooks/useLoad';
import { LATE_INTEREST_ROLES } from '../types';
import { useOrgs } from '../state/orgStore';

export function LateInterestScreen() {
  const router = useRouter();
  const { org } = useActiveOrg();
  const { refresh } = useOrgs();
  const isOwner = !!org && LATE_INTEREST_ROLES.includes(org.role);
  const on = !!org?.settings.late_interest_enabled;

  const [reason, setReason] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const key = useRef(newIdempotencyKey());

  const [loanId, setLoanId] = useState<string | null>(null);
  const [amount, setAmount] = useState('');
  const [wReason, setWReason] = useState('');
  const wKey = useRef(newIdempotencyKey());

  const loans = useLoad(async () => (org && isOwner ? listLoans(org.id, 'active') : []), [org?.id, isOwner]);
  const pos = useLoad(async () => (org && loanId ? loanPosition(org.id, loanId) : null), [org?.id, loanId]);

  if (!org) return <Screen><ActivityIndicator color={colors.primary} style={{ marginVertical: spacing.xl }} /></Screen>;
  if (!isOwner) {
    return (
      <Screen>
        <Card>
          <EmptyState icon="lock-closed-outline" message="Solo el propietario puede activar el interés moratorio o condonar mora." />
          <SecondaryButton label="Volver" onPress={() => router.replace('/creditos/mas' as never)} />
        </Card>
      </Screen>
    );
  }
  const currency = org.currency;

  const toggle = async () => {
    setError(null);
    setNotice(null);
    setBusy(true);
    try {
      await setLateInterest(org.id, !on, reason, key.current);
      key.current = newIdempotencyKey();
      setReason('');
      setNotice(on ? 'Interés moratorio desactivado.' : 'Interés moratorio activado desde hoy.');
      await refresh();
    } catch (e) {
      setError(lendingErrorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  const waive = async () => {
    if (!loanId) return;
    setError(null);
    setNotice(null);
    setBusy(true);
    try {
      const r = await waivePenalty(org.id, loanId, amount, wReason, wKey.current);
      wKey.current = newIdempotencyKey();
      setAmount('');
      setWReason('');
      setNotice(`Se condonaron ${formatMoney(r.waived, currency)} de mora.`);
      await pos.reload();
    } catch (e) {
      setError(lendingErrorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <Screen>
      <Card>
        <SectionTitle icon="alert-circle-outline">Interés moratorio</SectionTitle>
        <KeyValue label="Estado" value={on ? 'Activado' : 'Apagado'} strong />
        {on && org.settings.late_interest_enabled_on ? <KeyValue label="Activo desde" value={formatDate(org.settings.late_interest_enabled_on)} /> : null}
        <View style={styles.warn} testID="late-warning">
          <Text style={styles.warnTitle}>Antes de activarlo</Text>
          <Text style={styles.warnText}>
            • Es un cobro adicional al cliente: confirma con tu asesor legal que tu contrato y la ley aplicable lo permiten.{'\n'}
            • Solo se cobra a los préstamos cuyo contrato tiene una tasa de mora mayor que cero.{'\n'}
            • Se calcula únicamente sobre el capital vencido (nunca interés sobre interés), después de los días de gracia.{'\n'}
            • No se cobran días anteriores a la fecha de activación, aunque la cuota ya estuviera vencida.{'\n'}
            • Se paga primero la mora y puedes condonarla con motivo; lo ya cobrado solo se devuelve revirtiendo el pago.
          </Text>
        </View>
        <Field
          label={on ? 'Motivo para desactivarlo *' : 'Motivo para activarlo *'}
          value={reason}
          onChangeText={setReason}
          autoCapitalize="sentences"
          accessibilityLabel="Motivo del interruptor de mora"
        />
        <ErrorText>{error}</ErrorText>
        {notice ? <Text style={styles.notice}>{notice}</Text> : null}
        <PrimaryButton
          label={busy ? 'Guardando…' : on ? 'Desactivar interés moratorio' : 'Activar interés moratorio'}
          onPress={toggle}
          disabled={busy || reason.trim().length < 3}
        />
      </Card>

      <Card>
        <SectionTitle icon="heart-outline">Condonar mora</SectionTitle>
        <Muted>Condona mora pendiente de un préstamo (la más antigua primero). No mueve la contabilidad: la mora pendiente aún no es ingreso.</Muted>
        {loans.loading ? (
          <ActivityIndicator color={colors.primary} />
        ) : (
          <SelectField<string | null>
            label="Préstamo"
            value={loanId}
            onChange={(v) => {
              setLoanId(v);
              setAmount('');
            }}
            placeholder="Elegir préstamo"
            options={(loans.data ?? []).map((l) => ({ value: l.id, label: `${l.code} · ${l.client_name}` }))}
          />
        )}
        {loanId && pos.data ? (
          <>
            <KeyValue label="Mora pendiente hoy" value={formatMoney(pos.data.penalty_due, currency)} strong />
            {!pos.data.late_clause.charged && <Muted>Este préstamo no está cobrando mora ahora (interruptor apagado o sin cláusula en el contrato).</Muted>}
            <Field
              label="Monto a condonar"
              value={amount}
              onChangeText={(t) => setAmount(sanitizeDecimalInput(t, 2))}
              keyboardType="decimal-pad"
              placeholder="0.00"
              accessibilityLabel="Monto a condonar"
            />
            <Field label="Motivo *" value={wReason} onChangeText={setWReason} autoCapitalize="sentences" accessibilityLabel="Motivo de la condonación" />
            <PrimaryButton
              label={busy ? 'Guardando…' : 'Condonar'}
              onPress={waive}
              disabled={busy || !amount || Number(amount) <= 0 || wReason.trim().length < 3}
            />
          </>
        ) : null}
      </Card>
      <SecondaryButton label="Volver a Más" onPress={() => router.replace('/creditos/mas' as never)} />
    </Screen>
  );
}

const styles = StyleSheet.create({
  warn: { backgroundColor: colors.warningSoft, borderRadius: 12, padding: spacing.md, gap: 4, marginVertical: spacing.sm },
  warnTitle: { fontFamily: fonts.bodySemibold, fontSize: 13.5, color: colors.warning },
  warnText: { fontFamily: fonts.body, fontSize: 12.5, lineHeight: 19, color: colors.textSecondary },
  notice: { fontFamily: fonts.bodySemibold, fontSize: 13, color: colors.primary },
});
