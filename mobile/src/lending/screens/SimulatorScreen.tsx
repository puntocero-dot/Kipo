// Simulador (PLAN 9.3 #3, solo simulación: aún no crea préstamos): plan →
// monto, plazo y primera fecha → tabla en vivo, cuota, total, TEA, tope legal
// y cláusula de mora. TODOS los números salen de lending_api.preview_schedule.
import { useRouter } from 'expo-router';
import React, { useEffect, useMemo, useState } from 'react';
import { ActivityIndicator, ScrollView, StyleSheet, Text, View } from 'react-native';
import { colors, fonts, radius, spacing } from '../../ui/theme';
import { SelectField } from '../../ui/SelectField';
import { Card, EmptyState, PrimaryButton, Screen, SectionTitle } from '../../ui/ui';
import { lendingErrorMessage } from '../api/errors';
import { listLoanPlans, previewSchedule } from '../api/plans';
import { ErrorText, Field, Muted } from '../components/Field';
import { KeyValue } from '../components/KeyValue';
import { formatDate, isIsoDate, suggestedFirstDueDate } from '../format/dates';
import { compareDecimal, fractionToPercentText, sanitizeDecimalInput } from '../format/decimal';
import { formatMoney } from '../format/money';
import { useActiveOrg } from '../hooks/useActiveOrg';
import { useLoad } from '../hooks/useLoad';
import { FEE_MODE_LABELS, FREQUENCY_UNIT, LoanPlan, METHOD_SHORT, OrgSettings, SchedulePreview, SEGMENT_LABELS } from '../types';

export function lateClause(plan: LoanPlan, settings: OrgSettings): string {
  if (Number(plan.late_interest_annual) <= 0) return 'Este préstamo no cobra interés moratorio.';
  const grace = plan.grace_days ?? settings.grace_days;
  const base = `Si hay atraso, se cobra un interés moratorio de ${fractionToPercentText(plan.late_interest_annual)} anual, solo sobre el capital vencido (nunca sobre intereses ni sobre mora anterior), después de ${grace} día${grace === 1 ? '' : 's'} de gracia.`;
  return settings.late_interest_enabled
    ? base
    : `${base} Hoy el cobro de mora está apagado en tu organización, así que no se cobraría.`;
}

export function SimulatorScreen() {
  const router = useRouter();
  const { org, canSimulate } = useActiveOrg();
  const { data: plans, loading, error } = useLoad<LoanPlan[]>(async () => (org ? listLoanPlans(org.id) : []), [org?.id]);
  const activePlans = useMemo(() => (plans ?? []).filter((p) => p.active), [plans]);

  const [planId, setPlanId] = useState<string | null>(null);
  const [amount, setAmount] = useState('');
  const [term, setTerm] = useState('');
  const [firstDate, setFirstDate] = useState('');
  const [preview, setPreview] = useState<SchedulePreview | null>(null);
  const [previewing, setPreviewing] = useState(false);
  const [previewError, setPreviewError] = useState<string | null>(null);

  const plan = activePlans.find((p) => p.id === planId) ?? null;

  // Al elegir plan, se llenan monto, plazo y fecha con valores válidos del plan.
  useEffect(() => {
    if (!planId && activePlans.length > 0) setPlanId(activePlans[0].id);
  }, [activePlans, planId]);
  useEffect(() => {
    if (!plan) return;
    setAmount(plan.min_amount);
    setTerm(String(plan.min_term));
    setFirstDate(suggestedFirstDueDate(plan.frequency));
  }, [plan?.id]);

  // Validación local de los límites del plan (solo mensajes; el servidor decide).
  const limitProblem = useMemo(() => {
    if (!plan) return null;
    if (!/^\d+(\.\d{1,2})?$/.test(amount)) return 'Escribe un monto válido (hasta 2 decimales).';
    const lo = compareDecimal(amount, plan.min_amount);
    const hi = compareDecimal(amount, plan.max_amount);
    if (lo === -1 || hi === 1) return `El monto de este plan va de ${formatMoney(plan.min_amount, org?.currency)} a ${formatMoney(plan.max_amount, org?.currency)}.`;
    if (!/^\d+$/.test(term)) return 'Escribe el plazo en número de cuotas.';
    const n = Number(term);
    if (n < plan.min_term || n > plan.max_term) return `El plazo de este plan va de ${plan.min_term} a ${plan.max_term} ${FREQUENCY_UNIT[plan.frequency]}.`;
    if (!isIsoDate(firstDate)) return 'La primera fecha debe ser AAAA-MM-DD.';
    return null;
  }, [plan, amount, term, firstDate, org?.currency]);

  useEffect(() => {
    setPreview(null);
    setPreviewError(null);
    if (!org || !plan || limitProblem) return;
    let alive = true;
    const t = setTimeout(async () => {
      setPreviewing(true);
      try {
        const res = await previewSchedule({
          orgId: org.id,
          method: plan.method,
          frequency: plan.frequency,
          principal: amount,
          annualRate: plan.annual_rate,
          termCount: Number(term),
          firstDueDate: firstDate,
          feePct: plan.origination_fee_pct,
          feeMode: plan.origination_fee_mode,
          segment: plan.segment,
          lateInterestAnnual: plan.late_interest_annual,
        });
        if (alive) setPreview(res);
      } catch (e) {
        if (alive) setPreviewError(lendingErrorMessage(e));
      } finally {
        if (alive) setPreviewing(false);
      }
    }, 450);
    return () => {
      alive = false;
      clearTimeout(t);
    };
  }, [org?.id, plan?.id, amount, term, firstDate, limitProblem]);

  if (!org) return null;
  if (!canSimulate) {
    return (
      <Screen>
        <Card>
          <Muted>Tu rol no puede simular préstamos.</Muted>
        </Card>
      </Screen>
    );
  }
  if (loading) return <Screen><ActivityIndicator color={colors.primary} style={{ marginVertical: spacing.xl }} /></Screen>;
  if (error) return <Screen><ErrorText>{error}</ErrorText></Screen>;
  if (activePlans.length === 0 || !plan) {
    return (
      <Screen>
        <EmptyState icon="calculator-outline" message="Para simular necesitas al menos un plan de pago activo." />
        <PrimaryButton label="Ir a Planes de pago" onPress={() => router.push('/creditos/planes')} />
      </Screen>
    );
  }

  const currency = org.currency;
  const first = preview?.installments[0];
  const last = preview ? preview.installments[preview.installments.length - 1] : undefined;
  const constant = preview ? preview.method !== 'german' : true;
  const cap = preview?.legal_cap;
  const capOk = !!cap?.available && !!cap.within_cap && !!cap.within_cap_with_late;

  return (
    <Screen>
      <Card>
        <SectionTitle icon="calculator-outline">Simulador</SectionTitle>
        <View style={styles.form}>
          <SelectField<string>
            label="Plan de pago"
            value={plan.id}
            onChange={setPlanId}
            options={activePlans.map((p) => ({ value: p.id, label: p.name, hint: `${METHOD_SHORT[p.method]} · ${SEGMENT_LABELS[p.segment]}` }))}
          />
          <Field label="Monto (USD)" value={amount} onChangeText={(t) => setAmount(sanitizeDecimalInput(t))} keyboardType="decimal-pad" />
          <Field
            label={`Plazo (${FREQUENCY_UNIT[plan.frequency]})`}
            value={term}
            onChangeText={(t) => setTerm(t.replace(/\D/g, ''))}
            keyboardType="number-pad"
            hint={`Este plan permite de ${plan.min_term} a ${plan.max_term}.`}
          />
          <Field
            label="Fecha de la primera cuota"
            value={firstDate}
            onChangeText={setFirstDate}
            placeholder="AAAA-MM-DD"
            hint={plan.frequency === 'semimonthly' ? 'En frecuencia bimensual debe ser un día 15 o el último día del mes.' : undefined}
          />
          <ErrorText>{limitProblem}</ErrorText>
        </View>
      </Card>

      {previewing && <ActivityIndicator color={colors.primary} />}
      <ErrorText>{previewError}</ErrorText>

      {preview && first && last && (
        <>
          <Card>
            <Text style={styles.teaLabel}>Tasa efectiva anual (TEA)</Text>
            <Text style={styles.tea} accessibilityLabel={`TEA ${fractionToPercentText(preview.effective_annual_rate)}`}>
              {fractionToPercentText(preview.effective_annual_rate)}
            </Text>
            <Muted>
              Incluye comisiones. La tasa nominal del plan es {fractionToPercentText(preview.annual_rate)} anual: la TEA es lo que realmente cuesta el préstamo.
            </Muted>
            {cap ? (
              cap.available ? (
                <Text style={[styles.cap, { color: capOk ? colors.good : colors.critical }]}>
                  Tope legal ({SEGMENT_LABELS[cap.segment]}): {fractionToPercentText(cap.max_effective_annual_rate)}.{' '}
                  {capOk ? 'La TEA (y la TEA con mora) está dentro del tope.' : 'Este préstamo SUPERA el tope legal: no se podría crear.'}
                </Text>
              ) : (
                <Text style={[styles.cap, { color: colors.warning }]}>No hay un tope legal vigente para {SEGMENT_LABELS[cap.segment]}: no se podrían crear préstamos de este plan.</Text>
              )
            ) : null}
          </Card>

          <Card>
            <SectionTitle icon="cash-outline">Resumen</SectionTitle>
            {constant ? (
              <KeyValue label="Cuota" value={<Text style={styles.big}>{formatMoney(first.payment, currency)}</Text>} />
            ) : (
              <>
                <KeyValue label="Primera cuota" value={<Text style={styles.big}>{formatMoney(first.payment, currency)}</Text>} />
                <KeyValue label="Última cuota" value={formatMoney(last.payment, currency)} />
              </>
            )}
            {constant && last.payment !== first.payment && <KeyValue label="Última cuota (ajustada)" value={formatMoney(last.payment, currency)} />}
            <KeyValue label="Número de cuotas" value={String(preview.term_count)} />
            <KeyValue label="Monto del préstamo" value={formatMoney(preview.principal, currency)} />
            <KeyValue label={`Comisión (${FEE_MODE_LABELS[preview.fee_mode].toLowerCase()})`} value={formatMoney(preview.fee, currency)} />
            <KeyValue label="Recibe el cliente" value={formatMoney(preview.net_to_client, currency)} />
            <KeyValue label="Intereses totales" value={formatMoney(preview.total_interest, currency)} />
            <KeyValue label="Total de cuotas" value={formatMoney(preview.total_payments, currency)} strong />
            <KeyValue label="Costo total (intereses + comisión)" value={formatMoney(preview.total_cost, currency)} />
          </Card>

          <Card>
            <SectionTitle icon="document-text-outline">Mora y abonos</SectionTitle>
            <Muted>{lateClause(plan, org.settings)}</Muted>
            <Muted>El cliente puede abonar a capital en cualquier momento, sin penalización: el abono va completo al capital.</Muted>
          </Card>

          <Card>
            <SectionTitle icon="list-outline">Tabla de pagos</SectionTitle>
            <ScrollView horizontal showsHorizontalScrollIndicator>
              <View>
                <View style={[styles.tr, styles.thRow]}>
                  <Text style={[styles.th, styles.cNum]}>#</Text>
                  <Text style={[styles.th, styles.cDate]}>Fecha</Text>
                  <Text style={[styles.th, styles.cMoney]}>Cuota</Text>
                  <Text style={[styles.th, styles.cMoney]}>Capital</Text>
                  <Text style={[styles.th, styles.cMoney]}>Interés</Text>
                  <Text style={[styles.th, styles.cMoney]}>Saldo</Text>
                </View>
                {preview.installments.map((r) => (
                  <View key={r.number} style={styles.tr} testID={`row-${r.number}`}>
                    <Text style={[styles.td, styles.cNum]}>{r.number}</Text>
                    <Text style={[styles.td, styles.cDate]}>{formatDate(r.due_date)}</Text>
                    <Text style={[styles.td, styles.cMoney]}>{formatMoney(r.payment, currency)}</Text>
                    <Text style={[styles.td, styles.cMoney]}>{formatMoney(r.principal, currency)}</Text>
                    <Text style={[styles.td, styles.cMoney]}>{formatMoney(r.interest, currency)}</Text>
                    <Text style={[styles.td, styles.cMoney]}>{formatMoney(r.balance, currency)}</Text>
                  </View>
                ))}
              </View>
            </ScrollView>
          </Card>
        </>
      )}
    </Screen>
  );
}

const styles = StyleSheet.create({
  form: { gap: 10 },
  teaLabel: { fontFamily: fonts.bodySemibold, fontSize: 12.5, color: colors.textSecondary },
  tea: { fontFamily: fonts.displayBlack, fontSize: 42, color: colors.gold, lineHeight: 50 },
  cap: { fontFamily: fonts.bodyMedium, fontSize: 13, lineHeight: 19, marginTop: spacing.xs },
  big: { flex: 1, textAlign: 'right', fontFamily: fonts.displaySemibold, fontSize: 22, color: colors.textPrimary },
  tr: { flexDirection: 'row', paddingVertical: 7, borderTopWidth: 1, borderColor: colors.gridline },
  thRow: { borderTopWidth: 0, borderBottomWidth: 1, borderColor: colors.border },
  th: { fontFamily: fonts.bodySemibold, fontSize: 11.5, color: colors.muted },
  td: { fontFamily: fonts.bodyMedium, fontSize: 12.5, color: colors.textPrimary },
  cNum: { width: 34 },
  cDate: { width: 100 },
  cMoney: { width: 92, textAlign: 'right' },
});
