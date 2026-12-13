// Planes de pago: lista, crear, duplicar, activar/desactivar (PLAN 4.3, 9.3 #11).
import { useRouter } from 'expo-router';
import React, { useState } from 'react';
import { ActivityIndicator, StyleSheet, Text, View } from 'react-native';
import { colors, fonts, spacing } from '../../ui/theme';
import { Card, EmptyState, Pill, PrimaryButton, Screen, SecondaryButton } from '../../ui/ui';
import { listLoanPlans, setPlanActive } from '../api/plans';
import { lendingErrorMessage } from '../api/errors';
import { ErrorText, Muted } from '../components/Field';
import { KeyValue } from '../components/KeyValue';
import { annualFractionToMonthlyPercent, fractionToPercentText, trimZeros } from '../format/decimal';
import { formatMoney } from '../format/money';
import { useActiveOrg } from '../hooks/useActiveOrg';
import { useLoad } from '../hooks/useLoad';
import { FREQUENCY_UNIT, LoanPlan, METHOD_SHORT, SEGMENT_LABELS } from '../types';

export function PlansScreen() {
  const router = useRouter();
  const { org, canManagePlans } = useActiveOrg();
  const { data, loading, error, reload } = useLoad<LoanPlan[]>(async () => (org ? listLoanPlans(org.id) : []), [org?.id]);
  const [busyId, setBusyId] = useState<string | null>(null);
  const [actionError, setActionError] = useState<string | null>(null);

  const toggle = async (p: LoanPlan) => {
    if (!org) return;
    setActionError(null);
    setBusyId(p.id);
    try {
      await setPlanActive(org.id, p.id, !p.active);
      await reload();
    } catch (e) {
      setActionError(lendingErrorMessage(e));
    } finally {
      setBusyId(null);
    }
  };

  const noCap = (data ?? []).filter((p) => p.active && !p.cap_rate);

  return (
    <Screen>
      <Muted>
        Cada plan define método, frecuencia, tasa, comisión, límites y la cláusula de mora. Un plan no puede superar la tasa máxima legal vigente de su segmento.
      </Muted>
      {canManagePlans && <PrimaryButton label="Nuevo plan de pago" onPress={() => router.push('/creditos/planes/form')} />}
      {noCap.length > 0 && (
        <Card style={{ borderColor: colors.warning }}>
          <Text style={styles.warn}>
            {noCap.length === 1 ? 'Un plan activo no tiene' : `${noCap.length} planes activos no tienen`} tope legal vigente en su segmento. Carga la tasa máxima en "Tasas máximas".
          </Text>
        </Card>
      )}

      {loading ? (
        <ActivityIndicator color={colors.primary} style={{ marginVertical: spacing.lg }} />
      ) : error ? (
        <Card>
          <ErrorText>{error}</ErrorText>
          <SecondaryButton label="Reintentar" onPress={reload} />
        </Card>
      ) : !data || data.length === 0 ? (
        <EmptyState icon="calendar-outline" message='Aún no hay planes de pago. Crea el primero con "Nuevo plan de pago".' />
      ) : (
        data.map((p) => (
          <Card key={p.id}>
            <View style={styles.head}>
              <Text style={styles.name} numberOfLines={2}>
                {p.name}
              </Text>
              <Pill label={p.active ? 'Activo' : 'Inactivo'} color={p.active ? colors.goodSoft : colors.gridline} textColor={p.active ? colors.good : colors.muted} />
            </View>
            {p.description ? <Muted>{p.description}</Muted> : null}
            <KeyValue label="Método" value={`${METHOD_SHORT[p.method]} · ${FREQUENCY_UNIT[p.frequency]}`} />
            <KeyValue label="Tasa" value={`${fractionToPercentText(p.annual_rate)} anual (${annualFractionToMonthlyPercent(p.annual_rate)} mensual)`} />
            <KeyValue label="Monto" value={`${formatMoney(p.min_amount, org?.currency)} a ${formatMoney(p.max_amount, org?.currency)}`} />
            <KeyValue label="Plazo" value={`${p.min_term} a ${p.max_term} ${FREQUENCY_UNIT[p.frequency]}`} />
            <KeyValue label="Comisión" value={Number(p.origination_fee_pct) === 0 ? 'Sin comisión' : `${trimZeros(p.origination_fee_pct)} %`} />
            <KeyValue label="Mora" value={Number(p.late_interest_annual) > 0 ? `+${fractionToPercentText(p.late_interest_annual)} anual sobre capital vencido` : 'Sin interés moratorio'} />
            <KeyValue label="Segmento" value={SEGMENT_LABELS[p.segment]} />
            <KeyValue
              label="Tope legal vigente"
              value={p.cap_rate ? fractionToPercentText(p.cap_rate) : 'No hay tope vigente'}
            />
            {canManagePlans && (
              <View style={{ gap: spacing.sm, marginTop: spacing.sm }}>
                <SecondaryButton label="Editar" onPress={() => router.push({ pathname: '/creditos/planes/form', params: { id: p.id } } as never)} />
                <SecondaryButton label="Duplicar" onPress={() => router.push({ pathname: '/creditos/planes/form', params: { id: p.id, copy: '1' } } as never)} />
                <SecondaryButton
                  label={busyId === p.id ? 'Guardando…' : p.active ? 'Desactivar' : 'Reactivar'}
                  tone={p.active ? 'danger' : 'default'}
                  onPress={() => (busyId === null ? toggle(p) : undefined)}
                />
              </View>
            )}
          </Card>
        ))
      )}
      <ErrorText>{actionError}</ErrorText>
    </Screen>
  );
}

const styles = StyleSheet.create({
  head: { flexDirection: 'row', justifyContent: 'space-between', alignItems: 'center', gap: spacing.md },
  name: { flex: 1, fontFamily: fonts.displaySemibold, fontSize: 16, color: colors.textPrimary },
  warn: { fontFamily: fonts.bodyMedium, fontSize: 13, color: colors.warning, lineHeight: 19 },
});
