// Alta, edición y duplicado de planes de pago. La tasa se puede escribir
// mensual ("al 3 %") o anual; se guarda siempre la anual nominal y se muestran
// las dos, más la TEA del plazo mínimo (calculada por el servidor).
import { useLocalSearchParams, useRouter } from 'expo-router';
import React, { useEffect, useRef, useState } from 'react';
import { ActivityIndicator, StyleSheet, Text, View } from 'react-native';
import { colors, fonts, spacing } from '../../ui/theme';
import { SelectField } from '../../ui/SelectField';
import { Card, PrimaryButton, Screen, SecondaryButton, SectionTitle } from '../../ui/ui';
import { newIdempotencyKey } from '../api/client';
import { lendingErrorMessage } from '../api/errors';
import { listLoanPlans, previewSchedule, upsertLoanPlan } from '../api/plans';
import { ErrorText, Field, Muted } from '../components/Field';
import { suggestedFirstDueDate } from '../format/dates';
import {
  annualPercentToMonthlyPercent,
  fractionToPercentInput,
  fractionToPercentText,
  monthlyPercentToAnnualFraction,
  percentToFraction,
  sanitizeDecimalInput,
  trimZeros,
} from '../format/decimal';
import { useActiveOrg } from '../hooks/useActiveOrg';
import {
  FEE_MODE_LABELS,
  FREQUENCY_LABELS,
  FREQUENCY_UNIT,
  FeeMode,
  METHOD_LABELS,
  PlanFrequency,
  PlanMethod,
  SEGMENTS,
  SEGMENT_LABELS,
  SchedulePreview,
  Segment,
} from '../types';

type RateMode = 'monthly' | 'annual';

export function PlanFormScreen() {
  const router = useRouter();
  const { id, copy } = useLocalSearchParams<{ id?: string; copy?: string }>();
  const { org, canManagePlans } = useActiveOrg();
  const isCopy = !!id && copy === '1';
  const editing = !!id && !isCopy;

  const [loading, setLoading] = useState(!!id);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const keyRef = useRef(newIdempotencyKey());

  const [name, setName] = useState('');
  const [description, setDescription] = useState('');
  const [segment, setSegment] = useState<Segment>('consumo');
  const [method, setMethod] = useState<PlanMethod>('french');
  const [frequency, setFrequency] = useState<PlanFrequency>('monthly');
  const [rateMode, setRateMode] = useState<RateMode>('annual');
  const [rateText, setRateText] = useState('');
  const [minAmount, setMinAmount] = useState('100.00');
  const [maxAmount, setMaxAmount] = useState('1000.00');
  const [minTerm, setMinTerm] = useState('3');
  const [maxTerm, setMaxTerm] = useState('12');
  const [feePct, setFeePct] = useState('0');
  const [feeMode, setFeeMode] = useState<FeeMode>('deducted');
  const [lateText, setLateText] = useState('0');
  const [graceDays, setGraceDays] = useState('');
  const [active, setActive] = useState(true);
  const [preview, setPreview] = useState<SchedulePreview | null>(null);
  const [previewError, setPreviewError] = useState<string | null>(null);

  useEffect(() => {
    if (!id || !org) return;
    let alive = true;
    (async () => {
      try {
        const plans = await listLoanPlans(org.id);
        const p = plans.find((x) => x.id === id);
        if (!alive) return;
        if (!p) {
          setError('No encontramos ese plan.');
          return;
        }
        setName(isCopy ? `${p.name} (copia)` : p.name);
        setDescription(p.description ?? '');
        setSegment(p.segment);
        setMethod(p.method);
        setFrequency(p.frequency);
        setRateMode('annual');
        setRateText(fractionToPercentInput(p.annual_rate));
        setMinAmount(p.min_amount);
        setMaxAmount(p.max_amount);
        setMinTerm(String(p.min_term));
        setMaxTerm(String(p.max_term));
        setFeePct(trimZeros(p.origination_fee_pct));
        setFeeMode(p.origination_fee_mode);
        setLateText(fractionToPercentInput(p.late_interest_annual) || '0');
        setGraceDays(p.grace_days == null ? '' : String(p.grace_days));
        setActive(isCopy ? true : p.active);
      } catch (e) {
        if (alive) setError(lendingErrorMessage(e));
      } finally {
        if (alive) setLoading(false);
      }
    })();
    return () => {
      alive = false;
    };
  }, [id, isCopy, org?.id]);

  // Tasa anual como fracción (texto) a partir de lo escrito; null si no es válida.
  const annualFraction = rateText.trim() === '' ? null : rateMode === 'annual' ? percentToFraction(rateText) : monthlyPercentToAnnualFraction(rateText);
  const lateFraction = lateText.trim() === '' ? '0.00000000' : percentToFraction(lateText);

  // Vista previa de la TEA del plazo mínimo y comparación con el tope (servidor).
  useEffect(() => {
    setPreview(null);
    setPreviewError(null);
    if (!org || !annualFraction || lateFraction === null) return;
    const term = Number(minTerm);
    if (!/^\d+$/.test(minTerm) || term < 1 || !/^\d+(\.\d{1,2})?$/.test(minAmount) || !/^\d+(\.\d{0,4})?$/.test(feePct || '0')) return;
    const t = setTimeout(async () => {
      try {
        const res = await previewSchedule({
          orgId: org.id,
          method,
          frequency,
          principal: minAmount,
          annualRate: annualFraction,
          termCount: term,
          firstDueDate: suggestedFirstDueDate(frequency),
          feePct: feePct || '0',
          feeMode,
          segment,
          lateInterestAnnual: lateFraction,
        });
        setPreview(res);
      } catch (e) {
        setPreviewError(lendingErrorMessage(e));
      }
    }, 600);
    return () => clearTimeout(t);
  }, [org?.id, method, frequency, annualFraction, lateFraction, minAmount, minTerm, feePct, feeMode, segment]);

  if (!org) return null;
  if (!canManagePlans) {
    return (
      <Screen>
        <Card>
          <Muted>Solo el propietario y los administradores pueden crear o editar planes de pago.</Muted>
        </Card>
      </Screen>
    );
  }
  if (loading) return <Screen><ActivityIndicator color={colors.primary} style={{ marginVertical: spacing.xl }} /></Screen>;

  const switchMode = (next: RateMode) => {
    if (next === rateMode) return;
    if (annualFraction) {
      setRateText(next === 'annual' ? fractionToPercentInput(annualFraction) : (annualPercentToMonthlyPercent(fractionToPercentInput(annualFraction)) ?? ''));
    }
    setRateMode(next);
  };

  const submit = async () => {
    setError(null);
    if (name.trim().length < 2) return setError('Ponle un nombre al plan.');
    if (!annualFraction) return setError('Escribe la tasa (por ejemplo 36 si es anual, o 3 si es mensual).');
    if (lateFraction === null) return setError('La sobretasa moratoria debe ser un porcentaje válido.');
    if (!/^\d+(\.\d{1,2})?$/.test(minAmount) || !/^\d+(\.\d{1,2})?$/.test(maxAmount)) return setError('Los montos mínimo y máximo deben ser números con hasta 2 decimales.');
    if (!/^\d+$/.test(minTerm) || !/^\d+$/.test(maxTerm)) return setError('Los plazos deben ser números enteros.');
    setBusy(true);
    try {
      await upsertLoanPlan(
        org.id,
        {
          id: editing ? id : undefined,
          name,
          description,
          segment,
          method,
          frequency,
          annual_rate: annualFraction,
          min_amount: minAmount,
          max_amount: maxAmount,
          min_term: minTerm,
          max_term: maxTerm,
          origination_fee_pct: feePct || '0',
          origination_fee_mode: feeMode,
          late_interest_annual: lateFraction,
          grace_days: graceDays,
          active,
        },
        keyRef.current,
      );
      keyRef.current = newIdempotencyKey();
      router.replace('/creditos/planes');
    } catch (e) {
      setError(lendingErrorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  const unit = FREQUENCY_UNIT[frequency];
  return (
    <Screen>
      <Card>
        <SectionTitle icon="calendar-outline">{editing ? 'Editar plan' : isCopy ? 'Duplicar plan' : 'Nuevo plan de pago'}</SectionTitle>
        <View style={styles.form}>
          <Field label="Nombre *" value={name} onChangeText={setName} placeholder='Ej. "Plan Mensual 12 meses"' autoCapitalize="sentences" />
          <Field label="Descripción" value={description} onChangeText={setDescription} autoCapitalize="sentences" />
          <SelectField<Segment>
            label="Segmento (para el tope legal) *"
            value={segment}
            onChange={setSegment}
            options={SEGMENTS.map((s) => ({ value: s, label: SEGMENT_LABELS[s] }))}
          />
          <SelectField<PlanMethod>
            label="Método *"
            value={method}
            onChange={setMethod}
            options={(Object.keys(METHOD_LABELS) as PlanMethod[]).map((m) => ({ value: m, label: METHOD_LABELS[m] }))}
          />
          <SelectField<PlanFrequency>
            label="Frecuencia *"
            value={frequency}
            onChange={setFrequency}
            options={(Object.keys(FREQUENCY_LABELS) as PlanFrequency[]).map((f) => ({ value: f, label: FREQUENCY_LABELS[f] }))}
          />
        </View>
      </Card>

      <Card>
        <SectionTitle icon="trending-up-outline">Tasa y comisión</SectionTitle>
        <View style={styles.form}>
          <SelectField<RateMode>
            label="Escribir la tasa como"
            value={rateMode}
            onChange={switchMode}
            options={[
              { value: 'annual', label: 'Tasa anual nominal (%)' },
              { value: 'monthly', label: 'Tasa mensual (%)' },
            ]}
          />
          <Field
            label={rateMode === 'annual' ? 'Tasa anual nominal (%) *' : 'Tasa mensual (%) *'}
            value={rateText}
            onChangeText={(t) => setRateText(sanitizeDecimalInput(t, 6))}
            keyboardType="decimal-pad"
            placeholder={rateMode === 'annual' ? '36' : '3'}
            hint={
              annualFraction
                ? `Equivale a ${fractionToPercentText(annualFraction)} anual (${trimZeros(annualPercentToMonthlyPercent(fractionToPercentInput(annualFraction)) ?? '')} % mensual). Se guarda la anual.`
                : 'Ejemplo: 36 anual = 3 mensual.'
            }
          />
          <Field label="Comisión de apertura (%)" value={feePct} onChangeText={(t) => setFeePct(sanitizeDecimalInput(t, 4))} keyboardType="decimal-pad" />
          <SelectField<FeeMode>
            label="Cómo se cobra la comisión"
            value={feeMode}
            onChange={setFeeMode}
            options={(Object.keys(FEE_MODE_LABELS) as FeeMode[]).map((m) => ({ value: m, label: FEE_MODE_LABELS[m] }))}
          />
        </View>
      </Card>

      <Card>
        <SectionTitle icon="resize-outline">Límites</SectionTitle>
        <View style={styles.form}>
          <Field label="Monto mínimo (USD) *" value={minAmount} onChangeText={(t) => setMinAmount(sanitizeDecimalInput(t))} keyboardType="decimal-pad" />
          <Field label="Monto máximo (USD) *" value={maxAmount} onChangeText={(t) => setMaxAmount(sanitizeDecimalInput(t))} keyboardType="decimal-pad" />
          <Field label={`Plazo mínimo (${unit}) *`} value={minTerm} onChangeText={(t) => setMinTerm(t.replace(/\D/g, ''))} keyboardType="number-pad" />
          <Field label={`Plazo máximo (${unit}) *`} value={maxTerm} onChangeText={(t) => setMaxTerm(t.replace(/\D/g, ''))} keyboardType="number-pad" />
        </View>
      </Card>

      <Card>
        <SectionTitle icon="alert-circle-outline">Mora</SectionTitle>
        <Muted>
          Sobretasa anual sobre el capital vencido (nunca sobre intereses ni sobre mora anterior). 0 = el plan no tiene mora. Hoy el cobro de mora está apagado en toda la organización.
        </Muted>
        <View style={styles.form}>
          <Field label="Sobretasa moratoria anual (%)" value={lateText} onChangeText={(t) => setLateText(sanitizeDecimalInput(t, 6))} keyboardType="decimal-pad" />
          <Field
            label="Días de gracia"
            value={graceDays}
            onChangeText={(t) => setGraceDays(t.replace(/\D/g, '').slice(0, 2))}
            keyboardType="number-pad"
            hint={`Vacío = usa el de la organización (${org.settings.grace_days} días).`}
          />
        </View>
      </Card>

      <Card>
        <SectionTitle icon="shield-checkmark-outline">Tope legal</SectionTitle>
        {previewError ? (
          <ErrorText>{previewError}</ErrorText>
        ) : preview ? (
          <View style={{ gap: 4 }}>
            <Text style={styles.tea}>TEA en el plazo mínimo: {fractionToPercentText(preview.effective_annual_rate)}</Text>
            {preview.legal_cap?.available ? (
              <Text style={[styles.capLine, { color: preview.legal_cap.within_cap && preview.legal_cap.within_cap_with_late ? colors.good : colors.critical }]}>
                Tope vigente de {SEGMENT_LABELS[segment]}: {fractionToPercentText(preview.legal_cap.max_effective_annual_rate)}.{' '}
                {preview.legal_cap.within_cap && preview.legal_cap.within_cap_with_late ? 'Cumple.' : 'No cumple: baja la tasa, la comisión o la mora.'}
              </Text>
            ) : (
              <Text style={[styles.capLine, { color: colors.warning }]}>No hay tope vigente para este segmento: carga la tasa máxima antes de guardar.</Text>
            )}
            <Muted>El servidor revisa el peor caso (montos y plazos extremos, con comisión y mora) al guardar.</Muted>
          </View>
        ) : (
          <Muted>Completa tasa, montos y plazos para ver la TEA y compararla con el tope.</Muted>
        )}
      </Card>

      <ErrorText>{error}</ErrorText>
      <PrimaryButton label={busy ? 'Guardando…' : editing ? 'Guardar cambios' : 'Crear plan'} onPress={submit} disabled={busy} />
      <SecondaryButton label="Cancelar" onPress={() => router.back()} />
    </Screen>
  );
}

const styles = StyleSheet.create({
  form: { gap: 10 },
  tea: { fontFamily: fonts.displaySemibold, fontSize: 18, color: colors.textPrimary },
  capLine: { fontFamily: fonts.bodyMedium, fontSize: 13, lineHeight: 19 },
});
