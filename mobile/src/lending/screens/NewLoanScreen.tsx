// Nuevo préstamo (PLAN 9.3 #4): cliente → plan → monto, plazo y primera fecha →
// vista en vivo (la misma preview_schedule del simulador; el calendario que se
// guarda es idéntico al que se ve) → "Guardar borrador" o "Crear y aprobar".
// Los términos del plan se copian al préstamo; el servidor revisa el tope legal
// con el monto y plazo reales.
import { useLocalSearchParams, useRouter } from 'expo-router';
import React, { useEffect, useMemo, useRef, useState } from 'react';
import { ActivityIndicator, ScrollView, StyleSheet, Text, View } from 'react-native';
import { colors, fonts, spacing } from '../../ui/theme';
import { SelectField } from '../../ui/SelectField';
import { Card, EmptyState, PrimaryButton, Screen, SecondaryButton, SectionTitle } from '../../ui/ui';
import { newIdempotencyKey } from '../api/client';
import { listClients } from '../api/clients';
import { lendingErrorMessage } from '../api/errors';
import { approveLoan, createLoan } from '../api/loans';
import { listLoanPlans, previewSchedule } from '../api/plans';
import { ErrorText, Field, Muted } from '../components/Field';
import { KeyValue } from '../components/KeyValue';
import { formatDate, isIsoDate, suggestedFirstDueDate } from '../format/dates';
import { compareDecimal, fractionToPercentText, sanitizeDecimalInput } from '../format/decimal';
import { formatMoney } from '../format/money';
import { useActiveOrg } from '../hooks/useActiveOrg';
import { useLoad } from '../hooks/useLoad';
import {
  ClientSummary,
  FEE_MODE_LABELS,
  FREQUENCY_UNIT,
  LOAN_CREATE_ROLES,
  LOAN_DECIDE_ROLES,
  LoanPlan,
  METHOD_SHORT,
  SchedulePreview,
  SEGMENT_LABELS,
} from '../types';
import { lateClause } from './SimulatorScreen';

export function NewLoanScreen() {
  const router = useRouter();
  const params = useLocalSearchParams<{ clientId?: string }>();
  const { org } = useActiveOrg();
  const canCreate = !!org && LOAN_CREATE_ROLES.includes(org.role);
  const canApprove = !!org && LOAN_DECIDE_ROLES.includes(org.role);

  const plansLoad = useLoad<LoanPlan[]>(async () => (org ? listLoanPlans(org.id) : []), [org?.id]);
  const clientsLoad = useLoad<ClientSummary[]>(async () => (org ? listClients(org.id, 'active') : []), [org?.id]);
  const plans = useMemo(() => (plansLoad.data ?? []).filter((p) => p.active), [plansLoad.data]);
  const clients = clientsLoad.data ?? [];

  const [clientId, setClientId] = useState<string | null>(params.clientId ?? null);
  const [planId, setPlanId] = useState<string | null>(null);
  const [amount, setAmount] = useState('');
  const [term, setTerm] = useState('');
  const [firstDate, setFirstDate] = useState('');
  const [purpose, setPurpose] = useState('');
  const [preview, setPreview] = useState<SchedulePreview | null>(null);
  const [previewing, setPreviewing] = useState(false);
  const [previewError, setPreviewError] = useState<string | null>(null);
  const [busy, setBusy] = useState<'draft' | 'approve' | null>(null);
  const [formError, setFormError] = useState<string | null>(null);
  const [savedDraft, setSavedDraft] = useState<{ id: string; code: string } | null>(null);
  // Llaves de idempotencia: una por intento. Cambian cuando cambian los datos.
  const createKey = useRef(newIdempotencyKey());
  const approveKey = useRef(newIdempotencyKey());

  const plan = plans.find((p) => p.id === planId) ?? null;

  useEffect(() => {
    if (!planId && plans.length > 0) setPlanId(plans[0].id);
  }, [plans, planId]);
  useEffect(() => {
    if (!plan) return;
    setAmount(plan.min_amount);
    setTerm(String(plan.min_term));
    setFirstDate(suggestedFirstDueDate(plan.frequency));
  }, [plan?.id]);

  useEffect(() => {
    createKey.current = newIdempotencyKey();
    approveKey.current = newIdempotencyKey();
    setSavedDraft(null);
    setFormError(null);
  }, [clientId, planId, amount, term, firstDate, purpose]);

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
  if (!canCreate) {
    return (
      <Screen>
        <Card>
          <Muted>Tu rol no puede crear préstamos.</Muted>
        </Card>
      </Screen>
    );
  }
  if (plansLoad.loading || clientsLoad.loading) {
    return <Screen><ActivityIndicator color={colors.primary} style={{ marginVertical: spacing.xl }} /></Screen>;
  }
  if (plansLoad.error || clientsLoad.error) return <Screen><ErrorText>{plansLoad.error ?? clientsLoad.error}</ErrorText></Screen>;
  if (clients.length === 0) {
    return (
      <Screen>
        <EmptyState icon="people-outline" message="Para crear un préstamo necesitas al menos un cliente activo." />
        <PrimaryButton label="Ir a Clientes" onPress={() => router.push('/creditos/clientes')} />
      </Screen>
    );
  }
  if (plans.length === 0 || !plan) {
    return (
      <Screen>
        <EmptyState icon="calendar-outline" message="Para crear un préstamo necesitas al menos un plan de pago activo." />
        <PrimaryButton label="Ir a Planes de pago" onPress={() => router.push('/creditos/planes')} />
      </Screen>
    );
  }

  const currency = org.currency;
  const first = preview?.installments[0];
  const last = preview ? preview.installments[preview.installments.length - 1] : undefined;
  const cap = preview?.legal_cap;
  const capOk = !!cap?.available && !!cap.within_cap && !!cap.within_cap_with_late;
  const feeProblem = plan.origination_fee_mode !== 'deducted' && Number(plan.origination_fee_pct) > 0;
  const ready = !!clientId && !!preview && !limitProblem && capOk && !feeProblem;

  const save = async (andApprove: boolean) => {
    if (!clientId) {
      setFormError('Elige un cliente.');
      return;
    }
    setFormError(null);
    setBusy(andApprove ? 'approve' : 'draft');
    let created: { id: string; code: string } | null = savedDraft;
    try {
      if (!created) {
        const res = await createLoan(
          org.id,
          clientId,
          plan.id,
          { principal: amount, termCount: Number(term), firstDueDate: firstDate, purpose },
          createKey.current,
        );
        created = { id: res.loan_id, code: res.code };
        setSavedDraft(created);
      }
      if (andApprove) {
        await approveLoan(org.id, created.id, '', approveKey.current);
      }
      router.replace(`/creditos/prestamos/${created.id}` as never);
    } catch (e) {
      const msg = lendingErrorMessage(e);
      setFormError(
        created
          ? `El préstamo ${created.code} se guardó como borrador, pero no se pudo aprobar: ${msg}`
          : msg,
      );
    } finally {
      setBusy(null);
    }
  };

  return (
    <Screen>
      <Card>
        <SectionTitle icon="cash-outline">Nuevo préstamo</SectionTitle>
        <View style={styles.form}>
          <SelectField<string | null>
            label="Cliente"
            value={clientId}
            placeholder="Elegir cliente"
            onChange={setClientId}
            options={clients.map((c) => ({ value: c.id, label: c.full_name, hint: c.code }))}
          />
          <SelectField<string>
            label="Plan de pago"
            value={plan.id}
            onChange={setPlanId}
            options={plans.map((p) => ({ value: p.id, label: p.name, hint: `${METHOD_SHORT[p.method]} · ${SEGMENT_LABELS[p.segment]}` }))}
          />
          <Field label="Monto (USD)" value={amount} onChangeText={(t) => setAmount(sanitizeDecimalInput(t))} keyboardType="decimal-pad" accessibilityLabel="Monto del préstamo" />
          <Field
            label={`Plazo (${FREQUENCY_UNIT[plan.frequency]})`}
            value={term}
            onChangeText={(t) => setTerm(t.replace(/\D/g, ''))}
            keyboardType="number-pad"
            hint={`Este plan permite de ${plan.min_term} a ${plan.max_term}.`}
            accessibilityLabel="Plazo del préstamo"
          />
          <Field
            label="Fecha de la primera cuota"
            value={firstDate}
            onChangeText={setFirstDate}
            placeholder="AAAA-MM-DD"
            hint="Debe ser posterior a la fecha del desembolso."
            accessibilityLabel="Fecha de la primera cuota"
          />
          <Field label="Destino del crédito (opcional)" value={purpose} onChangeText={setPurpose} autoCapitalize="sentences" />
          <ErrorText>{limitProblem}</ErrorText>
          {feeProblem && (
            <ErrorText>
              {`Este plan tiene la comisión ${FEE_MODE_LABELS[plan.origination_fee_mode].toLowerCase()}: todavía no se pueden crear préstamos así. Usa un plan con comisión descontada o sin comisión.`}
            </ErrorText>
          )}
        </View>
      </Card>

      {previewing && <ActivityIndicator color={colors.primary} />}
      <ErrorText>{previewError}</ErrorText>

      {preview && first && last && (
        <>
          <Card>
            <Text style={styles.teaLabel}>Tasa efectiva anual (TEA)</Text>
            <Text style={styles.tea}>{fractionToPercentText(preview.effective_annual_rate)}</Text>
            {cap ? (
              cap.available ? (
                <Text style={[styles.cap, { color: capOk ? colors.good : colors.critical }]}>
                  Tope legal ({SEGMENT_LABELS[cap.segment]}): {fractionToPercentText(cap.max_effective_annual_rate)}.{' '}
                  {capOk ? 'La TEA (y la TEA con mora) está dentro del tope.' : 'Este préstamo SUPERA el tope legal: no se puede crear con este monto y plazo.'}
                </Text>
              ) : (
                <Text style={[styles.cap, { color: colors.warning }]}>No hay un tope legal vigente para {SEGMENT_LABELS[cap.segment]}.</Text>
              )
            ) : null}
          </Card>
          <Card>
            <SectionTitle icon="document-text-outline">Resumen</SectionTitle>
            <KeyValue label="Cuota" value={<Text style={styles.big}>{formatMoney(first.payment, currency)}</Text>} />
            {last.payment !== first.payment && <KeyValue label="Última cuota" value={formatMoney(last.payment, currency)} />}
            <KeyValue label="Cuotas" value={String(preview.term_count)} />
            <KeyValue label="Primer vencimiento" value={formatDate(preview.first_due_date)} />
            <KeyValue label={`Comisión (${FEE_MODE_LABELS[preview.fee_mode].toLowerCase()})`} value={formatMoney(preview.fee, currency)} />
            <KeyValue label="Recibe el cliente" value={formatMoney(preview.net_to_client, currency)} />
            <KeyValue label="Total de cuotas" value={formatMoney(preview.total_payments, currency)} strong />
            <Muted>{lateClause(plan, org.settings)}</Muted>
          </Card>
          <Card>
            <SectionTitle icon="list-outline">Calendario</SectionTitle>
            <ScrollView horizontal showsHorizontalScrollIndicator>
              <View>
                <View style={[styles.tr, styles.thRow]}>
                  <Text style={[styles.th, styles.cNum]}>#</Text>
                  <Text style={[styles.th, styles.cDate]}>Fecha</Text>
                  <Text style={[styles.th, styles.cMoney]}>Cuota</Text>
                  <Text style={[styles.th, styles.cMoney]}>Capital</Text>
                  <Text style={[styles.th, styles.cMoney]}>Interés</Text>
                </View>
                {preview.installments.map((r) => (
                  <View key={r.number} style={styles.tr}>
                    <Text style={[styles.td, styles.cNum]}>{r.number}</Text>
                    <Text style={[styles.td, styles.cDate]}>{formatDate(r.due_date)}</Text>
                    <Text style={[styles.td, styles.cMoney]}>{formatMoney(r.payment, currency)}</Text>
                    <Text style={[styles.td, styles.cMoney]}>{formatMoney(r.principal, currency)}</Text>
                    <Text style={[styles.td, styles.cMoney]}>{formatMoney(r.interest, currency)}</Text>
                  </View>
                ))}
              </View>
            </ScrollView>
          </Card>
        </>
      )}

      <Card>
        <ErrorText>{formError}</ErrorText>
        <PrimaryButton
          label={busy === 'draft' ? 'Guardando…' : 'Guardar borrador'}
          onPress={() => save(false)}
          disabled={!ready || busy !== null}
        />
        {canApprove && (
          <SecondaryButton
            label={busy === 'approve' ? 'Creando y aprobando…' : 'Crear y aprobar'}
            onPress={() => (ready && busy === null ? save(true) : undefined)}
          />
        )}
        {!canApprove && <Muted>Después de guardar el borrador, envíalo a revisión desde su ficha.</Muted>}
        {savedDraft && (
          <SecondaryButton label={`Abrir borrador ${savedDraft.code}`} onPress={() => router.replace(`/creditos/prestamos/${savedDraft.id}` as never)} />
        )}
      </Card>
    </Screen>
  );
}

const styles = StyleSheet.create({
  form: { gap: 10 },
  teaLabel: { fontFamily: fonts.bodySemibold, fontSize: 12.5, color: colors.textSecondary },
  tea: { fontFamily: fonts.displayBlack, fontSize: 36, color: colors.gold, lineHeight: 44 },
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
