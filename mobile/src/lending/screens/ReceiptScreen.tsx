// Recibo de un pago (PLAN 9.3): número RC-000001, quién pagó, cómo se aplicó cada
// centavo, saldo después y próxima cuota. Se comparte como texto y se imprime
// (web). Si el pago fue revertido lo dice; si es una reversa, muestra el motivo.
import { useLocalSearchParams, useRouter } from 'expo-router';
import React, { useState } from 'react';
import { ActivityIndicator, Platform, Share, StyleSheet, Text, View } from 'react-native';
import { colors, fonts, spacing } from '../../ui/theme';
import { Card, EmptyState, Pill, PrimaryButton, Screen, SecondaryButton, SectionTitle } from '../../ui/ui';
import { getPayment, listPaymentAllocations } from '../api/payments';
import { ErrorText, Muted } from '../components/Field';
import { KeyValue } from '../components/KeyValue';
import { formatDate } from '../format/dates';
import { formatMoney } from '../format/money';
import { useActiveOrg } from '../hooks/useActiveOrg';
import { useLoad } from '../hooks/useLoad';
import {
  DISBURSEMENT_METHOD_LABELS,
  PAYMENT_COMPONENT_LABELS,
  PAYMENT_KIND_LABELS,
  PaymentAllocationRow,
  PaymentRow,
  PREPAYMENT_MODE_LABELS,
} from '../types';

export function receiptText(p: PaymentRow, allocs: PaymentAllocationRow[], orgName: string, currency: string): string {
  const reversal = !!p.reverses_payment_id;
  const lines: string[] = [];
  lines.push(orgName);
  lines.push(`${reversal ? 'REVERSA DE RECIBO' : 'RECIBO'} ${p.code}`);
  if (reversal) lines.push(`Anula el recibo ${p.reverses_code ?? ''}`);
  lines.push(`Fecha: ${formatDate(p.value_date)}`);
  lines.push(`Cliente: ${p.client_name}`);
  lines.push(`Préstamo: ${p.loan_code}`);
  lines.push(`Tipo: ${PAYMENT_KIND_LABELS[p.kind]}${p.prepayment_mode ? ` (${PREPAYMENT_MODE_LABELS[p.prepayment_mode]})` : ''}`);
  lines.push(`Monto: ${formatMoney(p.amount, currency)}`);
  lines.push('Aplicado a:');
  for (const a of allocs) {
    const where = a.is_capital_abono ? 'Abono a capital' : `Cuota ${a.installment_number} · ${PAYMENT_COMPONENT_LABELS[a.component]}`;
    lines.push(`  ${where}: ${formatMoney(a.amount, currency)}`);
  }
  if (p.snapshot) {
    lines.push(`Capital pendiente: ${formatMoney(p.snapshot.principal_outstanding, currency)}`);
    if (p.snapshot.next_installment) {
      lines.push(`Próxima cuota: ${formatMoney(p.snapshot.next_installment.amount, currency)} el ${formatDate(p.snapshot.next_installment.due_date)}`);
    }
  }
  if (p.reason) lines.push(`Motivo: ${p.reason}`);
  if (p.is_reversed) lines.push(`ESTE RECIBO FUE REVERTIDO (${p.reversed_by_code}).`);
  return lines.join('\n');
}

export function ReceiptScreen() {
  const router = useRouter();
  const { id } = useLocalSearchParams<{ id: string }>();
  const { org } = useActiveOrg();
  const [shareMsg, setShareMsg] = useState<string | null>(null);

  const { data, loading, error } = useLoad(async () => {
    if (!org || !id) return null;
    const [payment, allocs] = await Promise.all([getPayment(org.id, id), listPaymentAllocations(org.id, id)]);
    return payment ? { payment, allocs } : null;
  }, [org?.id, id]);

  if (loading) return <Screen><ActivityIndicator color={colors.primary} style={{ marginVertical: spacing.xl }} /></Screen>;
  if (error) return <Screen><ErrorText>{error}</ErrorText></Screen>;
  if (!data || !org) {
    return (
      <Screen>
        <EmptyState icon="receipt-outline" message="No encontramos este recibo." />
        <SecondaryButton label="Volver a Préstamos" onPress={() => router.replace('/creditos/prestamos')} />
      </Screen>
    );
  }
  const { payment: p, allocs } = data;
  const currency = org.currency;
  const reversal = !!p.reverses_payment_id;
  const orgName = org.legal_name || org.name;

  const share = async () => {
    setShareMsg(null);
    const text = receiptText(p, allocs, orgName, currency);
    try {
      if (Platform.OS === 'web' && typeof navigator !== 'undefined' && !(navigator as any).share) {
        await (navigator as any).clipboard?.writeText(text);
        setShareMsg('Recibo copiado al portapapeles.');
      } else {
        await Share.share({ message: text, title: `Recibo ${p.code}` });
      }
    } catch {
      setShareMsg('No se pudo compartir. Usa Imprimir.');
    }
  };

  return (
    <Screen>
      <Card>
        <SectionTitle
          icon="receipt-outline"
          right={
            p.is_reversed ? (
              <Pill label="Revertido" color={colors.criticalSoft} textColor={colors.critical} />
            ) : reversal ? (
              <Pill label="Reversa" color={colors.warningSoft} textColor={colors.warning} />
            ) : (
              <Pill label="Pagado" color={colors.goodSoft} textColor={colors.good} />
            )
          }
        >
          {reversal ? 'Reversa' : 'Recibo'} {p.code}
        </SectionTitle>
        <Text style={styles.org}>{orgName}</Text>
        {org.tax_id ? <Muted>NIT {org.tax_id}</Muted> : null}
        <KeyValue label="Fecha" value={formatDate(p.value_date)} />
        <KeyValue label="Cliente" value={p.client_name} />
        <KeyValue label="Préstamo" value={p.loan_code} />
        <KeyValue
          label="Tipo"
          value={`${PAYMENT_KIND_LABELS[p.kind]}${p.prepayment_mode ? ` · ${PREPAYMENT_MODE_LABELS[p.prepayment_mode]}` : ''}`}
        />
        <KeyValue label="Forma de pago" value={`${DISBURSEMENT_METHOD_LABELS[p.method]}${p.reference ? ` · ${p.reference}` : ''}`} />
        <KeyValue label={reversal ? 'Monto devuelto' : 'Monto recibido'} value={formatMoney(p.amount, currency)} strong />
        {reversal && p.reverses_code ? <KeyValue label="Anula el recibo" value={p.reverses_code} /> : null}
        {reversal && p.reason ? <KeyValue label="Motivo" value={p.reason} /> : null}
        {p.is_reversed ? <Text style={styles.warn}>Este recibo fue revertido ({p.reversed_by_code}). No tiene validez.</Text> : null}
      </Card>

      <Card>
        <SectionTitle icon="list-outline">Cómo se aplicó</SectionTitle>
        {allocs.map((a) => (
          <View key={a.id} style={styles.line}>
            <Text style={styles.lineLabel}>
              {a.is_capital_abono ? 'Abono a capital' : `Cuota ${a.installment_number} · ${formatDate(a.installment_due_date)} · ${PAYMENT_COMPONENT_LABELS[a.component]}`}
            </Text>
            <Text style={styles.lineValue}>{formatMoney(a.amount, currency)}</Text>
          </View>
        ))}
        {Number(p.penalty_amount) !== 0 && <KeyValue label="Total mora" value={formatMoney(p.penalty_amount, currency)} />}
        <KeyValue label="Total intereses" value={formatMoney(p.interest_amount, currency)} />
        <KeyValue label="Total capital" value={formatMoney(p.principal_amount, currency)} />
      </Card>

      {p.snapshot ? (
        <Card>
          <SectionTitle icon="stats-chart-outline">Después de este movimiento</SectionTitle>
          <KeyValue label="Capital pendiente" value={formatMoney(p.snapshot.principal_outstanding, currency)} strong />
          <KeyValue label="Saldo para liquidar" value={formatMoney(p.snapshot.payoff_amount, currency)} />
          {p.snapshot.next_installment ? (
            <KeyValue
              label="Próxima cuota"
              value={`${formatMoney(p.snapshot.next_installment.amount, currency)} · ${formatDate(p.snapshot.next_installment.due_date)}`}
            />
          ) : (
            <KeyValue label="Estado" value={p.snapshot.loan_status === 'paid_off' ? 'Préstamo liquidado' : 'Sin cuotas pendientes'} />
          )}
          <Muted>
            Registrado por {p.recorded_by_name ?? '—'}
            {p.entry_number ? ` · asiento ${p.entry_number}` : ''}.
          </Muted>
          {org.settings.receipt_footer ? <Muted>{org.settings.receipt_footer}</Muted> : null}
        </Card>
      ) : null}

      {shareMsg ? <Text style={styles.notice}>{shareMsg}</Text> : null}
      <PrimaryButton label="Compartir recibo" onPress={share} />
      {Platform.OS === 'web' && <SecondaryButton label="Imprimir" onPress={() => window.print()} />}
      <SecondaryButton label="Volver al préstamo" onPress={() => router.replace(`/creditos/prestamos/${p.loan_id}` as never)} />
    </Screen>
  );
}

const styles = StyleSheet.create({
  org: { fontFamily: fonts.bodySemibold, fontSize: 14.5, color: colors.textPrimary },
  warn: { fontFamily: fonts.bodySemibold, fontSize: 13, color: colors.critical, marginTop: spacing.xs },
  notice: { fontFamily: fonts.bodySemibold, fontSize: 13, color: colors.primary },
  line: { flexDirection: 'row', justifyContent: 'space-between', gap: spacing.md, paddingVertical: 4, borderTopWidth: 1, borderColor: colors.gridline },
  lineLabel: { flex: 1, fontFamily: fonts.body, fontSize: 13, color: colors.textSecondary },
  lineValue: { fontFamily: fonts.bodyMedium, fontSize: 13.5, color: colors.textPrimary },
});
