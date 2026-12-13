// Tasas máximas legales (BCR) por segmento: lista con vigencia, aviso 15 días
// antes de vencer y formulario para cargar un tramo nuevo (PLAN 4.1).
import React, { useRef, useState } from 'react';
import { ActivityIndicator, StyleSheet, Text, View } from 'react-native';
import { colors, fonts, spacing } from '../../ui/theme';
import { SelectField } from '../../ui/SelectField';
import { Card, EmptyState, Pill, PrimaryButton, Screen, SecondaryButton, SectionTitle } from '../../ui/ui';
import { newIdempotencyKey } from '../api/client';
import { lendingErrorMessage } from '../api/errors';
import { addLegalRateCap, listLegalRateCaps } from '../api/plans';
import { ErrorText, Field, Muted } from '../components/Field';
import { KeyValue } from '../components/KeyValue';
import { formatDate, isIsoDate, todayIso } from '../format/dates';
import { fractionToPercentText, percentToFraction, sanitizeDecimalInput } from '../format/decimal';
import { useActiveOrg } from '../hooks/useActiveOrg';
import { useLoad } from '../hooks/useLoad';
import { LegalRateCap, SEGMENTS, SEGMENT_LABELS, Segment } from '../types';

const WARN_DAYS = 15;

export function CapsScreen() {
  const { org, canManagePlans } = useActiveOrg();
  const { data, loading, error, reload } = useLoad<LegalRateCap[]>(async () => (org ? listLegalRateCaps(org.id) : []), [org?.id]);

  const [segment, setSegment] = useState<Segment>('consumo');
  const [percent, setPercent] = useState('');
  const [validFrom, setValidFrom] = useState(todayIso());
  const [validTo, setValidTo] = useState('');
  const [source, setSource] = useState('');
  const [busy, setBusy] = useState(false);
  const [formError, setFormError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const keyRef = useRef(newIdempotencyKey());

  if (!org) return null;

  const submit = async () => {
    setFormError(null);
    setNotice(null);
    const fraction = percent.trim() ? percentToFraction(percent) : null;
    if (!fraction) return setFormError('Escribe la tasa máxima en porcentaje, por ejemplo 34.75.');
    if (!isIsoDate(validFrom)) return setFormError('La fecha de inicio debe ser AAAA-MM-DD.');
    if (validTo.trim() && !isIsoDate(validTo)) return setFormError('La fecha de fin debe ser AAAA-MM-DD (o déjala vacía).');
    if (source.trim().length < 3) return setFormError('Indica la fuente (por ejemplo "BCR, tasas máximas vigentes, publicación del ...").');
    setBusy(true);
    try {
      const res = await addLegalRateCap(
        org.id,
        { segment, maxRate: fraction, validFrom: validFrom.trim(), validTo: validTo.trim(), source },
        keyRef.current,
      );
      keyRef.current = newIdempotencyKey();
      setPercent('');
      setValidTo('');
      setSource('');
      setNotice(res.closed_cap_ids.length > 0 ? 'Tope guardado. El tramo anterior se cerró un día antes del nuevo.' : 'Tope guardado.');
      await reload();
    } catch (e) {
      setFormError(lendingErrorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  const caps = data ?? [];
  const current = SEGMENTS.map((s) => ({ segment: s, cap: caps.find((c) => c.segment === s && c.is_current) ?? null })).filter(
    (x) => x.cap || caps.some((c) => c.segment === x.segment),
  );
  const expiring = caps.filter((c) => c.is_current && c.days_to_expiry !== null && c.days_to_expiry <= WARN_DAYS);
  const missing = SEGMENTS.filter((s) => caps.some((c) => c.segment === s) && !caps.some((c) => c.segment === s && c.is_current));

  return (
    <Screen>
      <Muted>
        Tasas efectivas anuales máximas que publica el BCR por segmento. Ningún plan ni préstamo puede superarlas. Cada tramo tiene su vigencia y fuente; los tramos no se borran: una corrección cierra el anterior y agrega uno nuevo.
      </Muted>

      {expiring.map((c) => (
        <Card key={`exp-${c.id}`} style={{ borderColor: colors.warning }}>
          <Text style={styles.warn}>
            El tope de {SEGMENT_LABELS[c.segment]} ({fractionToPercentText(c.max_effective_annual_rate)}) vence {c.days_to_expiry === 0 ? 'hoy' : `en ${c.days_to_expiry} día${c.days_to_expiry === 1 ? '' : 's'}`} ({formatDate(c.valid_to)}). Carga el tramo siguiente para no quedarte sin tope vigente.
          </Text>
        </Card>
      ))}
      {missing.map((s) => (
        <Card key={`miss-${s}`} style={{ borderColor: colors.critical }}>
          <Text style={[styles.warn, { color: colors.critical }]}>
            {SEGMENT_LABELS[s]}: no hay un tope vigente. Los planes de este segmento no se pueden guardar ni activar hasta cargarlo.
          </Text>
        </Card>
      ))}

      {loading ? (
        <ActivityIndicator color={colors.primary} style={{ marginVertical: spacing.lg }} />
      ) : error ? (
        <Card>
          <ErrorText>{error}</ErrorText>
          <SecondaryButton label="Reintentar" onPress={reload} />
        </Card>
      ) : caps.length === 0 ? (
        <EmptyState icon="shield-outline" message="Aún no hay tasas máximas cargadas. Sin una vigente no se pueden guardar planes de pago." />
      ) : (
        current.map(({ segment: s }) => (
          <Card key={s}>
            <SectionTitle icon="shield-checkmark-outline">{SEGMENT_LABELS[s]}</SectionTitle>
            {caps
              .filter((c) => c.segment === s)
              .map((c) => (
                <View key={c.id} style={styles.capRow}>
                  <View style={styles.capHead}>
                    <Text style={styles.rate}>{fractionToPercentText(c.max_effective_annual_rate)}</Text>
                    {c.is_current ? <Pill label="Vigente" color={colors.goodSoft} textColor={colors.good} /> : <Pill label="Histórico" color={colors.gridline} textColor={colors.muted} />}
                  </View>
                  <KeyValue label="Vigencia" value={`${formatDate(c.valid_from)} → ${c.valid_to ? formatDate(c.valid_to) : 'sin fin'}`} />
                  <KeyValue label="Fuente" value={c.source} />
                </View>
              ))}
          </Card>
        ))
      )}

      {canManagePlans ? (
        <Card>
          <SectionTitle icon="add-circle-outline">Cargar un tramo</SectionTitle>
          <Muted>Si el tramo nuevo empieza dentro del vigente, el anterior se cierra un día antes. No se puede empezar antes del inicio de uno ya cargado.</Muted>
          <View style={styles.form}>
            <SelectField<Segment>
              label="Segmento"
              value={segment}
              onChange={setSegment}
              options={SEGMENTS.map((s) => ({ value: s, label: SEGMENT_LABELS[s] }))}
            />
            <Field label="Tasa efectiva anual máxima (%)" value={percent} onChangeText={(t) => setPercent(sanitizeDecimalInput(t, 6))} keyboardType="decimal-pad" placeholder="34.75" />
            <Field label="Vigente desde" value={validFrom} onChangeText={setValidFrom} placeholder="AAAA-MM-DD" />
            <Field label="Vigente hasta (opcional)" value={validTo} onChangeText={setValidTo} placeholder="AAAA-MM-DD" hint="Vacío = sin fecha de fin." />
            <Field label="Fuente" value={source} onChangeText={setSource} placeholder="BCR, tasas máximas vigentes, publicación del …" autoCapitalize="sentences" />
            <ErrorText>{formError}</ErrorText>
            {notice ? <Text style={styles.notice}>{notice}</Text> : null}
            <PrimaryButton label={busy ? 'Guardando…' : 'Guardar tope'} onPress={submit} disabled={busy} />
          </View>
        </Card>
      ) : (
        <Muted>Solo el propietario y los administradores cargan las tasas máximas.</Muted>
      )}
    </Screen>
  );
}

const styles = StyleSheet.create({
  form: { gap: 10 },
  warn: { fontFamily: fonts.bodyMedium, fontSize: 13, color: colors.warning, lineHeight: 19 },
  capRow: { paddingVertical: spacing.sm, borderTopWidth: 1, borderColor: colors.gridline },
  capHead: { flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between' },
  rate: { fontFamily: fonts.displaySemibold, fontSize: 20, color: colors.textPrimary },
  notice: { fontFamily: fonts.bodyMedium, fontSize: 12.5, color: colors.good },
});
