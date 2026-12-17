// Piezas compartidas de pagos: reparto por cuota y componente, y vista previa
// del calendario nuevo tras un abono a capital. Solo muestran lo que calcula el servidor.
import React from 'react';
import { StyleSheet, Text, View } from 'react-native';
import { colors, fonts, spacing } from '../../ui/theme';
import { formatDate } from '../format/dates';
import { formatMoney } from '../format/money';
import { PAYMENT_COMPONENT_LABELS, PaymentAllocation, PaymentTotals, NewSchedule } from '../types';
import { KeyValue } from './KeyValue';

export function AllocationList({ allocations, currency }: { allocations: PaymentAllocation[]; currency: string }) {
  return (
    <View testID="allocation-list">
      {allocations.map((a, i) => (
        <View key={`${a.installment_id ?? 'capital'}-${a.component}-${i}`} style={styles.row}>
          <Text style={styles.rowLabel}>
            {a.installment_id == null ? 'Abono a capital' : `Cuota ${a.number} · ${formatDate(a.due_date)}`}
            {a.installment_id == null ? '' : ` · ${PAYMENT_COMPONENT_LABELS[a.component]}`}
          </Text>
          <Text style={styles.rowValue}>{formatMoney(a.amount, currency)}</Text>
        </View>
      ))}
    </View>
  );
}

export function TotalsList({ totals, currency }: { totals: PaymentTotals; currency: string }) {
  return (
    <>
      {Number(totals.penalty) > 0 && <KeyValue label="Mora" value={formatMoney(totals.penalty, currency)} />}
      {Number(totals.fee) > 0 && <KeyValue label="Comisiones" value={formatMoney(totals.fee, currency)} />}
      <KeyValue label="Intereses" value={formatMoney(totals.interest, currency)} />
      <KeyValue label="Capital" value={formatMoney(totals.principal, currency)} />
    </>
  );
}

export function SchedulePreview({ schedule, currency }: { schedule: NewSchedule; currency: string }) {
  const split = schedule.interest_split;
  return (
    <View style={styles.box} testID="new-schedule">
      <Text style={styles.boxTitle}>Calendario nuevo desde la cuota {schedule.start_number}</Text>
      <KeyValue label="Cuotas restantes" value={`${schedule.installments_before} → ${schedule.installments_after}`} />
      <KeyValue
        label="Cuota"
        value={`${formatMoney(schedule.first_payment_before, currency)} → ${formatMoney(schedule.first_payment_after, currency)}`}
      />
      <KeyValue label="Última cuota" value={`${formatDate(schedule.last_due_before)} → ${formatDate(schedule.last_due_after)}`} />
      <KeyValue label="Interés que se ahorra" value={formatMoney(schedule.interest_saved, currency)} strong />
      <Text style={styles.note}>
        Interés de la primera cuota nueva: {formatMoney(split.accrued_old_balance, currency)} devengado hasta hoy ({split.days_elapsed} de{' '}
        {split.period_days} días, saldo anterior) + {formatMoney(split.on_new_balance, currency)} por los {split.days_remaining} días restantes con el
        saldo nuevo = {formatMoney(split.interest_first_installment, currency)}. El abono no genera interés ni penalización hoy.
      </Text>
      <View style={[styles.tr, styles.thRow]}>
        <Text style={[styles.th, styles.cNum]}>#</Text>
        <Text style={[styles.th, styles.cDate]}>Fecha</Text>
        <Text style={[styles.th, styles.cMoney]}>Cuota</Text>
        <Text style={[styles.th, styles.cMoney]}>Saldo</Text>
      </View>
      {schedule.installments.map((r) => (
        <View key={r.number} style={styles.tr}>
          <Text style={[styles.td, styles.cNum]}>{r.number}</Text>
          <Text style={[styles.td, styles.cDate]}>{formatDate(r.due_date)}</Text>
          <Text style={[styles.td, styles.cMoney]}>{formatMoney(r.payment, currency)}</Text>
          <Text style={[styles.td, styles.cMoney]}>{formatMoney(r.balance, currency)}</Text>
        </View>
      ))}
    </View>
  );
}

const styles = StyleSheet.create({
  row: { flexDirection: 'row', justifyContent: 'space-between', gap: spacing.md, paddingVertical: 4, borderTopWidth: 1, borderColor: colors.gridline },
  rowLabel: { flex: 1, fontFamily: fonts.body, fontSize: 13, color: colors.textSecondary },
  rowValue: { fontFamily: fonts.bodyMedium, fontSize: 13.5, color: colors.textPrimary },
  box: { gap: 6, marginTop: spacing.sm, padding: spacing.md, borderRadius: 12, backgroundColor: colors.primarySoft },
  boxTitle: { fontFamily: fonts.bodySemibold, fontSize: 14, color: colors.textPrimary },
  note: { fontFamily: fonts.body, fontSize: 12.5, lineHeight: 18, color: colors.textSecondary },
  tr: { flexDirection: 'row', paddingVertical: 5, borderTopWidth: 1, borderColor: colors.gridline },
  thRow: { borderTopWidth: 0, borderBottomWidth: 1, borderColor: colors.border },
  th: { fontFamily: fonts.bodySemibold, fontSize: 11.5, color: colors.muted },
  td: { fontFamily: fonts.bodyMedium, fontSize: 12.5, color: colors.textPrimary },
  cNum: { width: 30 },
  cDate: { width: 92 },
  cMoney: { flex: 1, textAlign: 'right' },
});
