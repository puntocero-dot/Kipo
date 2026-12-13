// Plan de pagos / contrato resumido, imprimible (PLAN 9.3 #4): monto, tasa
// nominal, TEA, comisiones, calendario, total a pagar, derecho a abonar sin
// penalización y la cláusula de mora (o que no se cobra). Los totales salen de
// preview_schedule con los términos guardados del préstamo (mismas funciones
// que el calendario guardado), no se suman en la app.
import { useLocalSearchParams, useRouter } from 'expo-router';
import React from 'react';
import { ActivityIndicator, Platform, StyleSheet, Text, View } from 'react-native';
import { colors, fonts, spacing } from '../../ui/theme';
import { Card, EmptyState, PrimaryButton, Screen, SecondaryButton, SectionTitle } from '../../ui/ui';
import { getLoanDetail, listInstallments } from '../api/loans';
import { previewSchedule } from '../api/plans';
import { ErrorText, Muted } from '../components/Field';
import { KeyValue } from '../components/KeyValue';
import { formatDate } from '../format/dates';
import { fractionToPercentText } from '../format/decimal';
import { formatMoney } from '../format/money';
import { useActiveOrg } from '../hooks/useActiveOrg';
import { useLoad } from '../hooks/useLoad';
import { FEE_MODE_LABELS, FREQUENCY_LABELS, LoanDetail, METHOD_LABELS, OrgSettings } from '../types';

export function contractLateClause(loan: Pick<LoanDetail, 'late_interest_annual' | 'grace_days'>, settings: OrgSettings): string {
  if (Number(loan.late_interest_annual) <= 0) return 'Este préstamo no cobra interés moratorio.';
  const g = loan.grace_days;
  const base = `Si hay atraso, se cobra un interés moratorio de ${fractionToPercentText(loan.late_interest_annual)} anual, solo sobre el capital vencido (nunca sobre intereses ni sobre mora anterior), después de ${g} día${g === 1 ? '' : 's'} de gracia.`;
  return settings.late_interest_enabled ? base : `${base} Hoy el cobro de mora está apagado en la organización, así que no se cobra.`;
}

export function LoanContractScreen() {
  const router = useRouter();
  const { id } = useLocalSearchParams<{ id: string }>();
  const { org } = useActiveOrg();
  const { data, loading, error } = useLoad(async () => {
    if (!org || !id) return null;
    const loan = await getLoanDetail(org.id, id);
    if (!loan) return null;
    const [rows, totals] = await Promise.all([
      listInstallments(org.id, id),
      previewSchedule({
        orgId: org.id,
        method: loan.method,
        frequency: loan.frequency,
        principal: loan.principal,
        annualRate: loan.annual_rate,
        termCount: loan.term_count,
        firstDueDate: loan.first_due_date,
        feePct: loan.origination_fee_pct,
        feeMode: loan.origination_fee_mode,
        segment: loan.segment,
        lateInterestAnnual: loan.late_interest_annual,
      }),
    ]);
    return { loan, rows, totals };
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
  const { loan, rows, totals } = data;
  const currency = loan.currency;

  return (
    <Screen>
      <Card>
        <SectionTitle icon="document-text-outline">Plan de pagos · {loan.code}</SectionTitle>
        <Text style={styles.org}>{org.legal_name || org.name}</Text>
        {org.tax_id ? <Muted>NIT {org.tax_id}</Muted> : null}
        <KeyValue label="Cliente" value={`${loan.client_name}${loan.client_doc_type ? ` · ${loan.client_doc_type} ${loan.client_doc_masked ?? ''}` : ''}`} />
        <KeyValue label="Monto del préstamo" value={formatMoney(loan.principal, currency)} strong />
        <KeyValue label="Método de cálculo" value={METHOD_LABELS[loan.method]} />
        <KeyValue label="Frecuencia de pago" value={FREQUENCY_LABELS[loan.frequency]} />
        <KeyValue label="Número de cuotas" value={String(loan.term_count)} />
        <KeyValue label="Tasa nominal anual" value={fractionToPercentText(loan.annual_rate)} />
        <KeyValue label="Tasa efectiva anual (TEA)" value={fractionToPercentText(loan.effective_annual_rate)} strong />
        <KeyValue label={`Comisión de apertura (${FEE_MODE_LABELS[loan.origination_fee_mode].toLowerCase()})`} value={formatMoney(loan.origination_fee, currency)} />
        <KeyValue label="Monto que recibe el cliente" value={formatMoney(totals.net_to_client, currency)} />
        <KeyValue label="Intereses totales" value={formatMoney(totals.total_interest, currency)} />
        <KeyValue label="Total a pagar" value={formatMoney(totals.total_payments, currency)} strong />
        {loan.disbursed_on ? <KeyValue label="Fecha de desembolso" value={formatDate(loan.disbursed_on)} /> : <Muted>Aún no desembolsado: las fechas pueden variar.</Muted>}
        {loan.co_signer?.name ? <KeyValue label="Codeudor" value={loan.co_signer.name} /> : null}
      </Card>

      <Card>
        <SectionTitle icon="list-outline">Calendario de pagos</SectionTitle>
        <View style={[styles.tr, styles.thRow]}>
          <Text style={[styles.th, styles.cNum]}>#</Text>
          <Text style={[styles.th, styles.cDate]}>Fecha</Text>
          <Text style={[styles.th, styles.cMoney]}>Cuota</Text>
          <Text style={[styles.th, styles.cMoney]}>Capital</Text>
          <Text style={[styles.th, styles.cMoney]}>Interés</Text>
        </View>
        {rows.map((r) => (
          <View key={r.id} style={styles.tr}>
            <Text style={[styles.td, styles.cNum]}>{r.number}</Text>
            <Text style={[styles.td, styles.cDate]}>{formatDate(r.due_date)}</Text>
            <Text style={[styles.td, styles.cMoney]}>{formatMoney(r.total_due, currency)}</Text>
            <Text style={[styles.td, styles.cMoney]}>{formatMoney(r.principal_due, currency)}</Text>
            <Text style={[styles.td, styles.cMoney]}>{formatMoney(r.interest_due, currency)}</Text>
          </View>
        ))}
      </Card>

      <Card>
        <SectionTitle icon="shield-checkmark-outline">Condiciones</SectionTitle>
        <Text style={styles.clause}>
          Abonos a capital: el cliente puede abonar a capital en cualquier momento, sin penalización. El abono se aplica completo al capital.
        </Text>
        <Text style={styles.clause}>Interés moratorio: {contractLateClause(loan, org.settings)}</Text>
        <Text style={styles.clause}>
          La tasa efectiva anual de este préstamo ({fractionToPercentText(loan.effective_annual_rate)}) no supera el tope legal vigente al crearlo ({fractionToPercentText(loan.legal_cap_rate)}).
        </Text>
        {org.settings.receipt_footer ? <Muted>{org.settings.receipt_footer}</Muted> : null}
      </Card>

      {Platform.OS === 'web' && <PrimaryButton label="Imprimir" onPress={() => window.print()} />}
      <SecondaryButton label="Volver al préstamo" onPress={() => router.replace(`/creditos/prestamos/${loan.id}` as never)} />
    </Screen>
  );
}

const styles = StyleSheet.create({
  org: { fontFamily: fonts.bodySemibold, fontSize: 14.5, color: colors.textPrimary },
  clause: { fontFamily: fonts.body, fontSize: 13, lineHeight: 19, color: colors.textSecondary, marginVertical: 3 },
  tr: { flexDirection: 'row', paddingVertical: 7, borderTopWidth: 1, borderColor: colors.gridline },
  thRow: { borderTopWidth: 0, borderBottomWidth: 1, borderColor: colors.border },
  th: { fontFamily: fonts.bodySemibold, fontSize: 11.5, color: colors.muted },
  td: { fontFamily: fonts.bodyMedium, fontSize: 12.5, color: colors.textPrimary },
  cNum: { width: 30 },
  cDate: { width: 86 },
  cMoney: { flex: 1, textAlign: 'right' },
});
