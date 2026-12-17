// Registrar pago / Abonar a capital / Liquidar (PLAN 9.3): 3 pasos.
//   1. Monto, fecha y tipo (en abonos: reducir plazo o cuota)
//   2. Vista previa EXACTA del servidor (mismo reparto que se escribe) y confirmar
//   3. Recibo (pantalla Recibo)
// La app no suma ni reparte dinero: todo sale de preview_payment / record_payment.
import { useLocalSearchParams, useRouter } from 'expo-router';
import React, { useEffect, useRef, useState } from 'react';
import { ActivityIndicator, StyleSheet, Text, View } from 'react-native';
import { colors, fonts, spacing } from '../../ui/theme';
import { SelectField } from '../../ui/SelectField';
import { Card, EmptyState, PrimaryButton, Screen, SecondaryButton, SectionTitle } from '../../ui/ui';
import { newIdempotencyKey } from '../api/client';
import { lendingErrorMessage } from '../api/errors';
import { getLoanDetail, loanPosition } from '../api/loans';
import { previewPayment, recordPayment } from '../api/payments';
import { AllocationList, SchedulePreview, TotalsList } from '../components/PaymentParts';
import { Chips } from '../components/Chips';
import { ErrorText, Field, Muted } from '../components/Field';
import { KeyValue } from '../components/KeyValue';
import { formatDate, isIsoDate, todayInTimezone } from '../format/dates';
import { sanitizeDecimalInput } from '../format/decimal';
import { formatMoney } from '../format/money';
import { useActiveOrg } from '../hooks/useActiveOrg';
import { useLoad } from '../hooks/useLoad';
import {
  DISBURSEMENT_METHOD_LABELS,
  DisbursementMethod,
  PAYMENT_KIND_LABELS,
  PAYMENT_RECORD_ROLES,
  PaymentKind,
  PaymentPlan,
  PREPAYMENT_MODE_LABELS,
  PrepaymentMode,
} from '../types';

type Step = 'form' | 'preview';

export function PaymentScreen() {
  const router = useRouter();
  const params = useLocalSearchParams<{ id: string; kind?: string }>();
  const { org } = useActiveOrg();
  const id = params.id;
  const kind: PaymentKind = params.kind === 'prepayment' || params.kind === 'payoff' ? params.kind : 'installment';
  const canRecord = !!org && PAYMENT_RECORD_ROLES.includes(org.role);

  const loan = useLoad(async () => (org && id ? getLoanDetail(org.id, id) : null), [org?.id, id]);
  const today = todayInTimezone(org?.timezone);
  const [asOf, setAsOf] = useState(today);
  const position = useLoad(
    async () => (org && id && isIsoDate(asOf) ? loanPosition(org.id, id, asOf) : null),
    [org?.id, id, isIsoDate(asOf) ? asOf : ''],
  );

  const [step, setStep] = useState<Step>('form');
  const [amount, setAmount] = useState('');
  const [date, setDate] = useState(today);
  const [method, setMethod] = useState<DisbursementMethod>('cash');
  const [reference, setReference] = useState('');
  const [mode, setMode] = useState<PrepaymentMode>('reduce_term');
  const [plan, setPlan] = useState<PaymentPlan | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const key = useRef(newIdempotencyKey());
  const prefilled = useRef<string>('');

  // Para "Liquidar" el monto es el exacto del servidor a la fecha elegida; para una cuota se
  // sugiere la próxima cuota. El usuario puede cambiarlo (menos en la liquidación).
  useEffect(() => {
    const pos = position.data;
    if (!pos) return;
    const stamp = `${kind}|${pos.as_of}`;
    if (kind === 'payoff') {
      setAmount(pos.payoff_amount);
    } else if (kind === 'installment' && prefilled.current !== stamp) {
      prefilled.current = stamp;
      setAmount(pos.next_installment?.amount ?? '');
    }
  }, [position.data, kind]);

  const changeDate = (t: string) => {
    setDate(t);
    setAsOf(t);
    setPlan(null);
  };

  if (loan.loading) return <Screen><ActivityIndicator color={colors.primary} style={{ marginVertical: spacing.xl }} /></Screen>;
  const l = loan.data;
  if (!l || !org) {
    return (
      <Screen>
        <EmptyState icon="cash-outline" message="No encontramos este préstamo." />
        <SecondaryButton label="Volver a Préstamos" onPress={() => router.replace('/creditos/prestamos')} />
      </Screen>
    );
  }
  if (!canRecord || l.status !== 'active') {
    return (
      <Screen>
        <Card>
          <Muted>{!canRecord ? 'Tu rol no puede registrar pagos.' : 'Solo se registran pagos en préstamos activos.'}</Muted>
          <SecondaryButton label="Volver al préstamo" onPress={() => router.replace(`/creditos/prestamos/${l.id}` as never)} />
        </Card>
      </Screen>
    );
  }
  const currency = l.currency;
  const pos = position.data;
  const title = kind === 'prepayment' ? 'Abonar a capital' : kind === 'payoff' ? 'Liquidar préstamo' : 'Registrar pago';

  const input = () => ({ loanId: l.id, amount, valueDate: date, kind, mode, method, reference });

  const doPreview = async () => {
    setError(null);
    if (!isIsoDate(date)) return setError('La fecha debe ser AAAA-MM-DD.');
    if (!amount || Number(amount) <= 0) return setError('Escribe el monto.');
    setBusy(true);
    try {
      const p = await previewPayment(org.id, input());
      setPlan(p);
      key.current = newIdempotencyKey();
      if (p.ok) setStep('preview');
      else setError(p.problem ?? 'No se puede registrar este pago.');
    } catch (e) {
      setError(lendingErrorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  const confirm = async () => {
    setError(null);
    setBusy(true);
    try {
      const res = await recordPayment(org.id, input(), key.current);
      router.replace(`/creditos/prestamos/recibo?id=${res.payment_id}` as never);
    } catch (e) {
      setError(lendingErrorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <Screen>
      <Card>
        <SectionTitle icon="cash-outline">{title}</SectionTitle>
        <Text style={styles.step} testID="payment-step">
          Paso {step === 'form' ? 1 : 2} de 3 · {step === 'form' ? 'Monto y fecha' : 'Confirmar'} → Recibo
        </Text>
        <KeyValue label="Préstamo" value={`${l.code} · ${l.client_name}`} />

        {step === 'form' && (
          <View style={{ gap: 10 }}>
            {pos ? (
              <>
                <KeyValue label="Capital pendiente" value={formatMoney(pos.principal_outstanding, currency)} />
                <KeyValue label="Vencido a esa fecha" value={formatMoney(pos.overdue_total, currency)} />
                <KeyValue label="Saldo para liquidar" value={formatMoney(pos.payoff_amount, currency)} strong />
              </>
            ) : position.loading ? (
              <ActivityIndicator color={colors.primary} />
            ) : null}
            <Field
              label="Fecha del pago"
              value={date}
              onChangeText={changeDate}
              placeholder="AAAA-MM-DD"
              accessibilityLabel="Fecha del pago"
            />
            <Field
              label={kind === 'payoff' ? 'Monto exacto de la liquidación' : 'Monto'}
              value={amount}
              onChangeText={(t) => {
                setAmount(sanitizeDecimalInput(t, 2));
                setPlan(null);
              }}
              editable={kind !== 'payoff'}
              keyboardType="decimal-pad"
              placeholder="0.00"
              accessibilityLabel="Monto"
              hint={
                kind === 'payoff'
                  ? 'Capital + intereses y mora exigibles + interés devengado del período. No se cobra interés futuro.'
                  : kind === 'prepayment'
                    ? 'Primero se cubre todo lo vencido; el resto va 100 % a capital, sin penalización. Mínimo $1.00 a capital.'
                    : 'Cubre primero la cuota más antigua: mora, comisión, interés y capital.'
              }
            />
            {kind === 'prepayment' && (
              <>
                <Text style={styles.label}>¿Qué hacemos con el abono?</Text>
                <Chips<PrepaymentMode>
                  value={mode}
                  onChange={(m) => {
                    setMode(m);
                    setPlan(null);
                  }}
                  options={(Object.keys(PREPAYMENT_MODE_LABELS) as PrepaymentMode[]).map((m) => ({ value: m, label: PREPAYMENT_MODE_LABELS[m] }))}
                />
              </>
            )}
            <SelectField<DisbursementMethod>
              label="Forma de pago"
              value={method}
              onChange={setMethod}
              options={(Object.keys(DISBURSEMENT_METHOD_LABELS) as DisbursementMethod[]).map((m) => ({ value: m, label: DISBURSEMENT_METHOD_LABELS[m] }))}
            />
            <Field label="Referencia (opcional)" value={reference} onChangeText={setReference} accessibilityLabel="Referencia" />
            <ErrorText>{error}</ErrorText>
            <PrimaryButton label={busy ? 'Calculando…' : 'Ver vista previa'} onPress={doPreview} disabled={busy} />
            <SecondaryButton label="Cancelar" onPress={() => router.replace(`/creditos/prestamos/${l.id}` as never)} />
          </View>
        )}

        {step === 'preview' && plan?.ok && (
          <View style={{ gap: 8 }} testID="payment-preview">
            <KeyValue label="Tipo" value={plan.converted_to_payoff ? 'Liquidación (el abono cubre todo el capital)' : PAYMENT_KIND_LABELS[plan.kind ?? kind]} />
            <KeyValue label="Fecha" value={formatDate(plan.value_date)} />
            <KeyValue label="Monto recibido" value={formatMoney(plan.amount, currency)} strong />
            <Text style={styles.sub}>Así se reparte (idéntico a lo que se guardará)</Text>
            <AllocationList allocations={plan.allocations ?? []} currency={currency} />
            {plan.totals && <TotalsList totals={plan.totals} currency={currency} />}
            {Number(plan.to_due) > 0 && <KeyValue label="A lo vencido" value={formatMoney(plan.to_due, currency)} />}
            {Number(plan.to_advance) > 0 && <KeyValue label="Adelantado a cuotas futuras" value={formatMoney(plan.to_advance, currency)} />}
            {Number(plan.to_capital) > 0 && <KeyValue label="A capital" value={formatMoney(plan.to_capital, currency)} />}
            <KeyValue label="Capital antes → después" value={`${formatMoney(plan.principal_before, currency)} → ${formatMoney(plan.principal_after, currency)}`} strong />
            {plan.closes_loan ? (
              <Text style={styles.good}>Con este pago el préstamo queda liquidado.</Text>
            ) : plan.next_installment ? (
              <KeyValue label="Próxima cuota" value={`${formatMoney(plan.next_installment.amount, currency)} · ${formatDate(plan.next_installment.due_date)}`} />
            ) : null}
            {plan.new_schedule && <SchedulePreview schedule={plan.new_schedule} currency={currency} />}
            {plan.lines && (
              <>
                <Text style={styles.sub}>Asiento contable</Text>
                {plan.lines.map((ln) => (
                  <KeyValue
                    key={ln.account}
                    label={`${ln.account} ${ln.name}`}
                    value={Number(ln.debit) > 0 ? `Debe ${formatMoney(ln.debit, currency)}` : `Haber ${formatMoney(ln.credit, currency)}`}
                  />
                ))}
              </>
            )}
            <ErrorText>{error}</ErrorText>
            <PrimaryButton label={busy ? 'Registrando…' : 'Confirmar pago'} onPress={confirm} disabled={busy} />
            <SecondaryButton label="Editar datos" onPress={() => setStep('form')} />
          </View>
        )}
      </Card>
    </Screen>
  );
}

const styles = StyleSheet.create({
  step: { fontFamily: fonts.bodySemibold, fontSize: 12.5, color: colors.primary, marginBottom: spacing.xs },
  label: { fontFamily: fonts.bodySemibold, fontSize: 12.5, color: colors.textSecondary },
  sub: { fontFamily: fonts.bodySemibold, fontSize: 13, color: colors.textPrimary, marginTop: spacing.sm },
  good: { fontFamily: fonts.bodySemibold, fontSize: 13.5, color: colors.good },
});
