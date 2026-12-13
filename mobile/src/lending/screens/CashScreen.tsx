// Caja y gastos: saldo de caja (cuenta 1100), entradas y salidas del período,
// registro de gastos con vista previa y reversa con motivo. Quien no es
// propietario/administrador/auditor solo ve el saldo.
import React, { useRef, useState } from 'react';
import { ActivityIndicator, StyleSheet, Text, View } from 'react-native';
import { colors, fonts, spacing } from '../../ui/theme';
import { SelectField } from '../../ui/SelectField';
import { Card, EmptyState, PrimaryButton, Screen, SecondaryButton, SectionTitle } from '../../ui/ui';
import { cashPosition, listExpenseAccounts, listExpenses, previewExpense, recordExpense, reverseExpense } from '../api/capital';
import { newIdempotencyKey } from '../api/client';
import { lendingErrorMessage } from '../api/errors';
import { Chips } from '../components/Chips';
import { ErrorText, Field, Muted } from '../components/Field';
import { KeyValue } from '../components/KeyValue';
import { formatDate, isIsoDate, todayIso } from '../format/dates';
import { sanitizeDecimalInput } from '../format/decimal';
import { formatMoney } from '../format/money';
import { useActiveOrg } from '../hooks/useActiveOrg';
import { useLoad } from '../hooks/useLoad';
import type { Expense, ExpensePreview } from '../types';

type Period = 'month' | '30d' | 'year';

// Inicio del período como fecha ISO (solo calendario, sin dinero).
function periodFrom(p: Period): string | undefined {
  const t = todayIso();
  if (p === 'month') return undefined; // el servidor usa el mes en curso
  if (p === 'year') return `${t.slice(0, 4)}-01-01`;
  const d = new Date(Date.UTC(Number(t.slice(0, 4)), Number(t.slice(5, 7)) - 1, Number(t.slice(8, 10))));
  d.setUTCDate(d.getUTCDate() - 29);
  return d.toISOString().slice(0, 10);
}

const SOURCE_LABELS: Record<string, string> = {
  capital_movement: 'Aportes y retiros',
  expense: 'Gastos',
  reversal: 'Reversas',
  loan_disbursement: 'Desembolsos',
  disbursement: 'Desembolsos',
  payment: 'Cobros',
};

export function CashScreen() {
  const { org, canManageCapital, canReadCapital } = useActiveOrg();
  const [period, setPeriod] = useState<Period>('month');

  const cash = useLoad(async () => (org ? cashPosition(org.id, undefined, periodFrom(period)) : null), [org?.id, period]);
  const exp = useLoad(async () => {
    if (!org || !canReadCapital) return null;
    const [list, accounts] = await Promise.all([listExpenses(org.id), canManageCapital ? listExpenseAccounts(org.id) : Promise.resolve([])]);
    return { list, accounts };
  }, [org?.id, canReadCapital, canManageCapital]);

  const [accountId, setAccountId] = useState('');
  const [amount, setAmount] = useState('');
  const [valueDate, setValueDate] = useState(todayIso());
  const [description, setDescription] = useState('');
  const [supplier, setSupplier] = useState('');
  const [preview, setPreview] = useState<ExpensePreview | null>(null);
  const [busy, setBusy] = useState(false);
  const [formError, setFormError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const key = useRef(newIdempotencyKey());

  const [revTarget, setRevTarget] = useState<Expense | null>(null);
  const [revReason, setRevReason] = useState('');
  const [revError, setRevError] = useState<string | null>(null);
  const revKey = useRef(newIdempotencyKey());

  const c = cash.data;
  const accounts = exp.data?.accounts ?? [];

  const reloadAll = async () => {
    await Promise.all([cash.reload(), exp.reload()]);
  };

  const validate = (): string | null => {
    if (!accountId) return 'Elige la cuenta de gasto.';
    if (!/^\d+(\.\d{1,2})?$/.test(amount) || /^0+(\.0+)?$/.test(amount)) return 'Escribe un monto mayor que cero.';
    if (!isIsoDate(valueDate)) return 'La fecha debe ser AAAA-MM-DD.';
    if (description.trim().length < 3) return 'Describe el gasto.';
    return null;
  };

  const doPreview = async () => {
    setFormError(null);
    setNotice(null);
    const v = validate();
    if (v || !org) return setFormError(v);
    setBusy(true);
    try {
      setPreview(await previewExpense(org.id, accountId, amount, valueDate));
    } catch (e) {
      setFormError(lendingErrorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  const confirm = async () => {
    if (!org || !preview?.ok) return;
    setBusy(true);
    setFormError(null);
    try {
      const res = await recordExpense(org.id, { accountId, amount, valueDate, description, supplier }, key.current);
      key.current = newIdempotencyKey();
      setNotice(`Gasto registrado (asiento ${res.entry_number}).`);
      setAmount('');
      setDescription('');
      setSupplier('');
      setPreview(null);
      await reloadAll();
    } catch (e) {
      setFormError(lendingErrorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  const reverse = async () => {
    if (!org || !revTarget) return;
    if (revReason.trim().length < 3) return setRevError('Escribe el motivo de la reversa.');
    setBusy(true);
    setRevError(null);
    try {
      await reverseExpense(org.id, revTarget.id, revReason, revKey.current);
      revKey.current = newIdempotencyKey();
      setRevTarget(null);
      setRevReason('');
      setNotice('Gasto reversado.');
      await reloadAll();
    } catch (e) {
      setRevError(lendingErrorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <Screen>
      <Card>
        <SectionTitle icon="wallet-outline">Caja disponible</SectionTitle>
        {cash.loading ? (
          <ActivityIndicator color={colors.primary} />
        ) : cash.error ? (
          <>
            <ErrorText>{cash.error}</ErrorText>
            <SecondaryButton label="Reintentar" onPress={cash.reload} />
          </>
        ) : c ? (
          <>
            <Text style={styles.big} accessibilityLabel="Caja disponible">{formatMoney(c.balance)}</Text>
            <Muted>Al {formatDate(c.as_of)}</Muted>
          </>
        ) : null}
      </Card>

      {c && (
        <Card>
          <SectionTitle icon="swap-horizontal-outline">Movimiento del período</SectionTitle>
          <Chips<Period>
            value={period}
            onChange={setPeriod}
            options={[
              { value: 'month', label: 'Este mes' },
              { value: '30d', label: '30 días' },
              { value: 'year', label: 'Este año' },
            ]}
          />
          <Muted>Desde {formatDate(c.from)}</Muted>
          <KeyValue label="Saldo inicial" value={formatMoney(c.opening)} />
          <KeyValue label="Entradas" value={formatMoney(c.inflows)} />
          <KeyValue label="Salidas" value={formatMoney(c.outflows)} />
          {c.by_source.map((s) => (
            <KeyValue key={s.source_type} label={SOURCE_LABELS[s.source_type] ?? s.source_type} value={`+${formatMoney(s.inflows)}  −${formatMoney(s.outflows)}`} />
          ))}
        </Card>
      )}

      {notice ? <Text style={styles.notice}>{notice}</Text> : null}

      {canManageCapital && (
        <Card>
          <SectionTitle icon="receipt-outline">Registrar gasto</SectionTitle>
          <View style={styles.form}>
            <SelectField
              label="Cuenta de gasto *"
              value={accountId}
              placeholder="Elegir cuenta"
              options={accounts.map((a) => ({ value: a.id, label: `${a.code} · ${a.name}` }))}
              onChange={(v) => {
                setAccountId(v);
                setPreview(null);
              }}
            />
            <Field
              label="Monto (USD) *"
              value={amount}
              onChangeText={(t) => {
                setAmount(sanitizeDecimalInput(t));
                setPreview(null);
              }}
              keyboardType="decimal-pad"
              placeholder="0.00"
              accessibilityLabel="Monto del gasto"
            />
            <Field
              label="Fecha *"
              value={valueDate}
              onChangeText={(t) => {
                setValueDate(t);
                setPreview(null);
              }}
              placeholder="AAAA-MM-DD"
            />
            <Field label="Descripción *" value={description} onChangeText={setDescription} autoCapitalize="sentences" accessibilityLabel="Descripción del gasto" />
            <Field label="Proveedor" value={supplier} onChangeText={setSupplier} autoCapitalize="words" />
            {!preview && <PrimaryButton label={busy ? 'Calculando…' : 'Ver vista previa'} onPress={doPreview} disabled={busy} />}
          </View>
          {preview && (
            <View style={styles.preview}>
              <Text style={styles.previewTitle}>
                Vista previa · {preview.account.code} {preview.account.name}
              </Text>
              <KeyValue label="Caja antes → después" value={`${formatMoney(preview.cash_before)} → ${formatMoney(preview.cash_after)}`} />
              {!preview.ok && <ErrorText>{preview.problem ?? 'No se puede registrar este gasto.'}</ErrorText>}
              {preview.ok && <PrimaryButton label={busy ? 'Registrando…' : 'Confirmar gasto'} onPress={confirm} disabled={busy} />}
              <SecondaryButton label="Editar datos" onPress={() => setPreview(null)} />
            </View>
          )}
          <ErrorText>{formError}</ErrorText>
        </Card>
      )}

      {canReadCapital && (
        <Card>
          <SectionTitle icon="list-outline">Gastos</SectionTitle>
          {exp.loading ? (
            <ActivityIndicator color={colors.primary} />
          ) : exp.error ? (
            <ErrorText>{exp.error}</ErrorText>
          ) : (exp.data?.list.length ?? 0) === 0 ? (
            <EmptyState icon="receipt-outline" message="Aún no hay gastos registrados." />
          ) : (
            exp.data!.list.map((x) => (
              <View key={x.id} style={styles.mv}>
                <View style={{ flex: 1 }}>
                  <Text style={styles.mvTitle}>
                    {x.is_reversal ? 'Reversa: ' : ''}
                    {x.description}
                    {x.is_reversed ? ' (reversado)' : ''}
                  </Text>
                  <Text style={styles.mvSub}>
                    {formatDate(x.value_date)} · {x.account_code} {x.account_name}
                    {x.supplier ? ` · ${x.supplier}` : ''}
                  </Text>
                </View>
                <View style={{ alignItems: 'flex-end', gap: 4 }}>
                  <Text style={[styles.mvAmount, x.is_reversal && { color: colors.good }]}>{formatMoney(x.signed_amount)}</Text>
                  {canManageCapital && !x.is_reversal && !x.is_reversed && (
                    <SecondaryButton label="Reversar" tone="danger" onPress={() => { setRevTarget(x); setRevError(null); }} />
                  )}
                </View>
              </View>
            ))
          )}
          {revTarget && (
            <View style={styles.preview}>
              <Text style={styles.previewTitle}>Reversar gasto de {formatMoney(revTarget.amount)}</Text>
              <Field label="Motivo *" value={revReason} onChangeText={setRevReason} autoCapitalize="sentences" accessibilityLabel="Motivo de la reversa" />
              <ErrorText>{revError}</ErrorText>
              <PrimaryButton label={busy ? 'Reversando…' : 'Confirmar reversa'} onPress={reverse} disabled={busy} />
              <SecondaryButton label="Cancelar" onPress={() => { setRevTarget(null); setRevReason(''); setRevError(null); }} />
            </View>
          )}
        </Card>
      )}
    </Screen>
  );
}

const styles = StyleSheet.create({
  big: { fontFamily: fonts.displaySemibold, fontSize: 30, color: colors.textPrimary },
  form: { gap: 10 },
  preview: { gap: 8, marginTop: spacing.md, padding: spacing.md, borderRadius: 12, backgroundColor: colors.primarySoft },
  previewTitle: { fontFamily: fonts.bodySemibold, fontSize: 14, color: colors.textPrimary },
  notice: { fontFamily: fonts.bodySemibold, fontSize: 13, color: colors.primary },
  mv: { flexDirection: 'row', gap: spacing.md, paddingVertical: spacing.sm, borderTopWidth: 1, borderColor: colors.gridline },
  mvTitle: { fontFamily: fonts.bodySemibold, fontSize: 14, color: colors.textPrimary },
  mvSub: { fontFamily: fonts.body, fontSize: 12, color: colors.muted },
  mvAmount: { fontFamily: fonts.bodySemibold, fontSize: 14, color: colors.textPrimary },
});
