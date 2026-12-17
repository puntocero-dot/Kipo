// Estado de cuenta del préstamo (PLAN 9.3): términos, saldo hoy, calendario con lo
// pagado por cuota y todos los pagos y reversas. Imprimible en web.
import { useLocalSearchParams, useRouter } from 'expo-router';
import React from 'react';
import { ActivityIndicator, Platform, ScrollView, StyleSheet, Text, View } from 'react-native';
import { colors, fonts, spacing } from '../../ui/theme';
import { Card, EmptyState, PrimaryButton, Screen, SecondaryButton, SectionTitle } from '../../ui/ui';
import { getLoanDetail, listInstallments, loanPosition } from '../api/loans';
import { listLoanPayments } from '../api/payments';
import { ErrorText, Muted } from '../components/Field';
import { KeyValue } from '../components/KeyValue';
import { formatDate } from '../format/dates';
import { fractionToPercentText } from '../format/decimal';
import { formatMoney } from '../format/money';
import { useActiveOrg } from '../hooks/useActiveOrg';
import { useLoad } from '../hooks/useLoad';
import { INSTALLMENT_STATUS_LABELS, LOAN_STATUS_LABELS, PAYMENT_KIND_LABELS } from '../types';

export function StatementScreen() {
  const router = useRouter();
  const { id } = useLocalSearchParams<{ id: string }>();
  const { org } = useActiveOrg();

  const { data, loading, error } = useLoad(async () => {
    if (!org || !id) return null;
    const loan = await getLoanDetail(org.id, id);
    if (!loan) return null;
    const live = ['active', 'paid_off', 'written_off'].includes(loan.status);
    const [rows, payments, pos] = await Promise.all([
      listInstallments(org.id, id),
      listLoanPayments(org.id, id),
      live ? loanPosition(org.id, id) : Promise.resolve(null),
    ]);
    return { loan, rows, payments, pos };
  }, [org?.id, id]);

  if (loading) return <Screen><ActivityIndicator color={colors.primary} style={{ marginVertical: spacing.xl }} /></Screen>;
  if (error) return <Screen><ErrorText>{error}</ErrorText></Screen>;
  if (!data || !org) {
    return (
      <Screen>
        <EmptyState icon="document-text-outline" message="No encontramos este préstamo." />
        <SecondaryButton label="Volver a Préstamos" onPress={() => router.replace('/creditos/prestamos')} />
      </Screen>
    );
  }
  const { loan, rows, payments, pos } = data;
  const currency = loan.currency;

  return (
    <Screen>
      <Card>
        <SectionTitle icon="document-text-outline">Estado de cuenta · {loan.code}</SectionTitle>
        <Text style={styles.org}>{org.legal_name || org.name}</Text>
        {org.tax_id ? <Muted>NIT {org.tax_id}</Muted> : null}
        <KeyValue label="Cliente" value={`${loan.client_name}${loan.client_doc_type ? ` · ${loan.client_doc_type} ${loan.client_doc_masked ?? ''}` : ''}`} />
        <KeyValue label="Estado" value={LOAN_STATUS_LABELS[loan.status]} />
        <KeyValue label="Monto" value={formatMoney(loan.principal, currency)} strong />
        <KeyValue label="Tasa nominal anual" value={fractionToPercentText(loan.annual_rate)} />
        <KeyValue label="Desembolsado" value={formatDate(loan.disbursed_on)} />
        {loan.closed_on ? <KeyValue label="Liquidado el" value={formatDate(loan.closed_on)} /> : null}
        <KeyValue label="Emitido" value={formatDate(pos?.as_of ?? new Date().toISOString().slice(0, 10))} />
      </Card>

      {pos && loan.status !== 'paid_off' ? (
        <Card>
          <SectionTitle icon="stats-chart-outline">Saldo a la fecha</SectionTitle>
          <KeyValue label="Capital pendiente" value={formatMoney(pos.principal_outstanding, currency)} strong />
          <KeyValue label="Vencido" value={formatMoney(pos.overdue_total, currency)} />
          {Number(pos.penalty_due) > 0 ? <KeyValue label="Incluye mora" value={formatMoney(pos.penalty_due, currency)} /> : null}
          <KeyValue label="Días de atraso" value={String(pos.days_past_due)} />
          <KeyValue label="Saldo para liquidar hoy" value={formatMoney(pos.payoff_amount, currency)} strong />
        </Card>
      ) : null}

      <Card>
        <SectionTitle icon="list-outline">Calendario</SectionTitle>
        <ScrollView horizontal showsHorizontalScrollIndicator>
          <View>
            <View style={[styles.tr, styles.thRow]}>
              <Text style={[styles.th, styles.cNum]}>#</Text>
              <Text style={[styles.th, styles.cDate]}>Fecha</Text>
              <Text style={[styles.th, styles.cMoney]}>Cuota</Text>
              <Text style={[styles.th, styles.cMoney]}>Pagado</Text>
              <Text style={[styles.th, styles.cMoney]}>Pendiente</Text>
              <Text style={[styles.th, styles.cStatus]}>Estado</Text>
            </View>
            {rows.map((r) => (
              <View key={r.id} style={styles.tr}>
                <Text style={[styles.td, styles.cNum]}>{r.number}</Text>
                <Text style={[styles.td, styles.cDate]}>{formatDate(r.due_date)}</Text>
                <Text style={[styles.td, styles.cMoney]}>{formatMoney(r.total_due, currency)}</Text>
                <Text style={[styles.td, styles.cMoney]}>{formatMoney(sumText(r.principal_paid, r.interest_paid, r.fee_paid), currency)}</Text>
                <Text style={[styles.td, styles.cMoney]}>{formatMoney(r.balance_due, currency)}</Text>
                <Text style={[styles.td, styles.cStatus]}>{INSTALLMENT_STATUS_LABELS[r.status]}</Text>
              </View>
            ))}
          </View>
        </ScrollView>
      </Card>

      <Card>
        <SectionTitle icon="receipt-outline">Pagos</SectionTitle>
        {payments.length === 0 ? (
          <Muted>Todavía no hay pagos.</Muted>
        ) : (
          payments.map((p) => (
            <View key={p.id} style={styles.pay}>
              <Text style={[styles.payTitle, p.is_reversed && styles.struck]}>
                {p.code} · {PAYMENT_KIND_LABELS[p.kind]}
                {p.reverses_payment_id ? ' (reversa)' : ''}
              </Text>
              <Text style={styles.paySub}>
                {formatDate(p.value_date)} · {p.reverses_payment_id ? '−' : ''}
                {formatMoney(p.amount, currency)}
                {p.is_reversed ? ` · revertido (${p.reversed_by_code})` : ''}
              </Text>
            </View>
          ))
        )}
      </Card>

      {Platform.OS === 'web' && <PrimaryButton label="Imprimir" onPress={() => window.print()} />}
      <SecondaryButton label="Volver al préstamo" onPress={() => router.replace(`/creditos/prestamos/${loan.id}` as never)} />
    </Screen>
  );
}

// Suma de textos decimales con 2 decimales SOLO para mostrar el "Pagado" de la cuota: se hace
// en centavos enteros (BigInt), nunca con Number.
function sumText(...parts: string[]): string {
  let cents = 0n;
  for (const p of parts) {
    const m = /^(-)?(\d+)(?:\.(\d+))?$/.exec((p || '0').trim());
    if (!m) continue;
    const v = BigInt(m[2]) * 100n + BigInt(((m[3] ?? '') + '00').slice(0, 2));
    cents += m[1] ? -v : v;
  }
  const neg = cents < 0n;
  const abs = neg ? -cents : cents;
  return `${neg ? '-' : ''}${abs / 100n}.${String(abs % 100n).padStart(2, '0')}`;
}

const styles = StyleSheet.create({
  org: { fontFamily: fonts.bodySemibold, fontSize: 14.5, color: colors.textPrimary },
  tr: { flexDirection: 'row', paddingVertical: 7, borderTopWidth: 1, borderColor: colors.gridline },
  thRow: { borderTopWidth: 0, borderBottomWidth: 1, borderColor: colors.border },
  th: { fontFamily: fonts.bodySemibold, fontSize: 11.5, color: colors.muted },
  td: { fontFamily: fonts.bodyMedium, fontSize: 12.5, color: colors.textPrimary },
  cNum: { width: 30 },
  cDate: { width: 92 },
  cMoney: { width: 84, textAlign: 'right' },
  cStatus: { width: 96, paddingLeft: spacing.md },
  pay: { paddingVertical: spacing.sm, borderTopWidth: 1, borderColor: colors.gridline },
  payTitle: { fontFamily: fonts.bodySemibold, fontSize: 13.5, color: colors.textPrimary },
  paySub: { fontFamily: fonts.body, fontSize: 12, color: colors.muted },
  struck: { textDecorationLine: 'line-through', color: colors.muted },
});
