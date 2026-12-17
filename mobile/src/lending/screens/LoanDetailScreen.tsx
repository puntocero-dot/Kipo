// Ficha del préstamo (PLAN 9.3 #4): estado, términos, saldo y próxima cuota,
// días de atraso, saldo para cancelar hoy, calendario y bitácora. Acciones
// según estado y rol: enviar, aprobar, rechazar, cancelar y desembolsar
// (con vista previa del asiento antes de confirmar). El servidor revalida todo.
import { useLocalSearchParams, useRouter } from 'expo-router';
import React, { useRef, useState } from 'react';
import { ActivityIndicator, ScrollView, StyleSheet, Text, View } from 'react-native';
import { colors, fonts, spacing } from '../../ui/theme';
import { SelectField } from '../../ui/SelectField';
import { Card, EmptyState, Pill, PrimaryButton, Screen, SecondaryButton, SectionTitle } from '../../ui/ui';
import { newIdempotencyKey } from '../api/client';
import { lendingErrorMessage } from '../api/errors';
import {
  approveLoan,
  cancelLoan,
  decideApproval,
  disburseLoan,
  getLoanDetail,
  listInstallments,
  listLoanAudit,
  loanPosition,
  previewDisbursement,
  rejectLoan,
  submitLoan,
} from '../api/loans';
import { listLoanPayments, listPendingReversals, requestPaymentReversal } from '../api/payments';
import { Chips } from '../components/Chips';
import { ErrorText, Field, Muted } from '../components/Field';
import { KeyValue } from '../components/KeyValue';
import { formatDate, isIsoDate, todayIso } from '../format/dates';
import { fractionToPercentText } from '../format/decimal';
import { formatMoney } from '../format/money';
import { useActiveOrg } from '../hooks/useActiveOrg';
import { useLoad } from '../hooks/useLoad';
import {
  DISBURSEMENT_METHOD_LABELS,
  DisbursementMethod,
  DisbursementPreview,
  FEE_MODE_LABELS,
  FREQUENCY_LABELS,
  INSTALLMENT_STATUS_LABELS,
  LOAN_AUDIT_LABELS,
  LOAN_CREATE_ROLES,
  LOAN_DECIDE_ROLES,
  LOAN_STATUS_LABELS,
  METHOD_LABELS,
  PAYMENT_KIND_LABELS,
  PAYMENT_RECORD_ROLES,
  PAYMENT_REVERSE_DIRECT_ROLES,
  PaymentRow,
  SEGMENT_LABELS,
} from '../types';
import { LOAN_STATUS_COLORS } from './LoansScreen';

type Mode = null | 'approve' | 'reject' | 'cancel' | 'disburse';
type Tab = 'schedule' | 'payments' | 'log';

const INSTALLMENT_COLORS: Record<string, string> = {
  overdue: colors.critical,
  due_soon: colors.warning,
  paid: colors.good,
};

export function LoanDetailScreen() {
  const router = useRouter();
  const { id } = useLocalSearchParams<{ id: string }>();
  const { org } = useActiveOrg();
  const canCreate = !!org && LOAN_CREATE_ROLES.includes(org.role);
  const canDecide = !!org && LOAN_DECIDE_ROLES.includes(org.role);
  const canReadLog = !!org && ['owner', 'admin', 'auditor'].includes(org.role);
  const canRecord = !!org && PAYMENT_RECORD_ROLES.includes(org.role);
  const canReverseDirect = !!org && PAYMENT_REVERSE_DIRECT_ROLES.includes(org.role);

  const loan = useLoad(async () => (org && id ? getLoanDetail(org.id, id) : null), [org?.id, id]);
  const sched = useLoad(async () => (org && id ? listInstallments(org.id, id) : []), [org?.id, id]);
  const live = !!loan.data && ['active', 'paid_off', 'written_off'].includes(loan.data.status);
  const position = useLoad(async () => (org && id && live ? loanPosition(org.id, id) : null), [org?.id, id, live, loan.data?.status]);
  const log = useLoad(async () => (org && id && canReadLog ? listLoanAudit(org.id, id) : []), [org?.id, id, canReadLog, loan.data?.status]);

  const payments = useLoad(
    async () => (org && id && live ? listLoanPayments(org.id, id) : []),
    [org?.id, id, live, loan.data?.status],
  );
  const pendingRev = useLoad(
    async () => (org && loan.data && live && canDecide ? listPendingReversals(org.id, loan.data.code) : []),
    [org?.id, loan.data?.code, live, canDecide],
  );
  const [revFor, setRevFor] = useState<string | null>(null);

  const [tab, setTab] = useState<Tab>('schedule');
  const [mode, setMode] = useState<Mode>(null);
  const [reason, setReason] = useState('');
  const [busy, setBusy] = useState(false);
  const [actionError, setActionError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);

  // Desembolso
  const [date, setDate] = useState(todayIso());
  const [method, setMethod] = useState<DisbursementMethod>('cash');
  const [reference, setReference] = useState('');
  const [preview, setPreview] = useState<DisbursementPreview | null>(null);
  const actionKey = useRef(newIdempotencyKey());

  const resetForm = () => {
    setMode(null);
    setReason('');
    setPreview(null);
    setActionError(null);
    actionKey.current = newIdempotencyKey();
  };

  const run = async (fn: () => Promise<string | void>) => {
    setActionError(null);
    setNotice(null);
    setBusy(true);
    try {
      const msg = await fn();
      actionKey.current = newIdempotencyKey();
      resetForm();
      if (msg) setNotice(msg);
      await Promise.all([loan.reload(), sched.reload(), position.reload(), log.reload(), payments.reload(), pendingRev.reload()]);
    } catch (e) {
      setActionError(lendingErrorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  if (loan.loading) return <Screen><ActivityIndicator color={colors.primary} style={{ marginVertical: spacing.xl }} /></Screen>;
  if (loan.error) {
    return (
      <Screen>
        <Card>
          <ErrorText>{loan.error}</ErrorText>
          <SecondaryButton label="Reintentar" onPress={loan.reload} />
        </Card>
      </Screen>
    );
  }
  const l = loan.data;
  if (!l || !org) {
    return (
      <Screen>
        <EmptyState icon="cash-outline" message="No encontramos este préstamo en la organización." />
        <SecondaryButton label="Volver a Préstamos" onPress={() => router.replace('/creditos/prestamos')} />
      </Screen>
    );
  }

  const currency = l.currency;
  const sc = LOAN_STATUS_COLORS[l.status];
  const statusLabel = l.status === 'cancelled' && l.cancel_kind === 'rejected' ? 'Rechazado' : LOAN_STATUS_LABELS[l.status];
  const pos = position.data;

  const doPreview = async () => {
    if (!isIsoDate(date)) {
      setActionError('La fecha debe ser AAAA-MM-DD.');
      return;
    }
    setActionError(null);
    setBusy(true);
    try {
      setPreview(await previewDisbursement(org.id, l.id, date));
      actionKey.current = newIdempotencyKey();
    } catch (e) {
      setActionError(lendingErrorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  const confirmDisburse = () =>
    run(async () => {
      const res = await disburseLoan(org.id, l.id, { disbursedOn: date, method, reference, reason }, actionKey.current);
      if (res.status === 'approval_requested') return 'Se solicitó la aprobación del desembolso: otra persona debe aprobarla.';
      if (res.status === 'approval_pending') return 'La aprobación del desembolso sigue pendiente de otra persona.';
      return `Desembolso registrado (asiento ${res.entry_number}).`;
    });

  const reasonRequired = mode === 'reject' || mode === 'cancel';

  return (
    <Screen>
      <Card>
        <SectionTitle icon="cash-outline" right={<Pill label={statusLabel} color={sc.bg} textColor={sc.fg} />}>
          {l.code}
        </SectionTitle>
        <KeyValue label="Cliente" value={`${l.client_name} (${l.client_code})`} />
        <KeyValue label="Monto" value={formatMoney(l.principal, currency)} strong />
        <KeyValue label="Plan" value={l.plan_name ?? '—'} />
        <KeyValue label="Método" value={METHOD_LABELS[l.method]} />
        <KeyValue label="Frecuencia" value={FREQUENCY_LABELS[l.frequency]} />
        <KeyValue label="Cuotas" value={String(l.term_count)} />
        <KeyValue label="Primera cuota" value={formatDate(l.first_due_date)} />
        <KeyValue label="Tasa nominal anual" value={fractionToPercentText(l.annual_rate)} />
        <KeyValue label="TEA" value={fractionToPercentText(l.effective_annual_rate)} />
        <KeyValue label="Tope legal al crear" value={`${fractionToPercentText(l.legal_cap_rate)} (${SEGMENT_LABELS[l.segment]})`} />
        <KeyValue label={`Comisión (${FEE_MODE_LABELS[l.origination_fee_mode].toLowerCase()})`} value={formatMoney(l.origination_fee, currency)} />
        {l.purpose ? <KeyValue label="Destino" value={l.purpose} /> : null}
        <KeyValue label="Creado por" value={`${l.created_by_name ?? '—'} · ${formatDate(l.created_at)}`} />
        {l.approved_by_name ? (
          <KeyValue label="Aprobado por" value={`${l.approved_by_name}${l.self_approved ? ' (auto-aprobado)' : ''} · ${formatDate(l.approved_at)}`} />
        ) : null}
        {l.approval_reason ? <KeyValue label="Motivo de aprobación" value={l.approval_reason} /> : null}
        {l.disbursed_on ? (
          <KeyValue
            label="Desembolsado"
            value={`${formatDate(l.disbursed_on)} · ${DISBURSEMENT_METHOD_LABELS[(l.disbursement_method ?? 'other') as DisbursementMethod]}${l.disbursement_entry_number ? ` · asiento ${l.disbursement_entry_number}` : ''}`}
          />
        ) : null}
        {l.status === 'cancelled' ? (
          <KeyValue label={l.cancel_kind === 'rejected' ? 'Motivo del rechazo' : 'Motivo de la cancelación'} value={l.closed_reason ?? '—'} />
        ) : null}
      </Card>

      {live && (
        <Card>
          <SectionTitle icon="stats-chart-outline">Saldo hoy</SectionTitle>
          {position.loading ? (
            <ActivityIndicator color={colors.primary} />
          ) : position.error ? (
            <ErrorText>{position.error}</ErrorText>
          ) : pos ? (
            <>
              <KeyValue label="Capital pendiente" value={formatMoney(pos.principal_outstanding, currency)} strong />
              <KeyValue
                label="Próxima cuota"
                value={pos.next_installment ? `${formatMoney(pos.next_installment.amount, currency)} · ${formatDate(pos.next_installment.due_date)}` : '—'}
              />
              <KeyValue label="Cuotas atrasadas" value={String(pos.installments_overdue)} />
              <KeyValue
                label="Días de atraso"
                value={<Text style={[styles.value, pos.days_past_due > 0 && { color: colors.critical }]}>{pos.days_past_due}</Text>}
              />
              <KeyValue label="Saldo para cancelar hoy" value={formatMoney(pos.payoff_amount, currency)} strong />
              {Number(pos.penalty_due) > 0 ? <KeyValue label="Incluye mora pendiente" value={formatMoney(pos.penalty_due, currency)} /> : null}
              <Muted>
                Incluye capital, intereses y comisiones exigibles, el interés devengado del período en curso
                {pos.late_clause.charged ? ' y la mora pendiente' : ''}.
                {pos.late_clause.in_contract && !pos.late_clause.charged ? ' La mora está apagada en la organización: no se cobra.' : ''}
              </Muted>
            </>
          ) : null}
        </Card>
      )}

      {notice ? <Text style={styles.notice}>{notice}</Text> : null}

      {l.status === 'active' && canRecord && (
        <Card>
          <SectionTitle icon="cash-outline">Cobrar</SectionTitle>
          <View style={{ gap: 8 }}>
            <PrimaryButton label="Registrar pago" onPress={() => router.push(`/creditos/prestamos/pago?id=${l.id}&kind=installment` as never)} />
            <SecondaryButton label="Abonar a capital" onPress={() => router.push(`/creditos/prestamos/pago?id=${l.id}&kind=prepayment` as never)} />
            <SecondaryButton label="Liquidar" onPress={() => router.push(`/creditos/prestamos/pago?id=${l.id}&kind=payoff` as never)} />
          </View>
        </Card>
      )}

      {l.status === 'active' || l.status === 'paid_off' || l.status === 'written_off' || l.status === 'cancelled' ? null : (
        <Card>
          <SectionTitle icon="flash-outline">Acciones</SectionTitle>
          {mode === null && (
            <View style={{ gap: 8 }}>
              {l.status === 'draft' && canCreate && (
                <PrimaryButton label="Enviar a revisión" onPress={() => run(async () => { await submitLoan(org.id, l.id, actionKey.current); return 'Enviado a revisión.'; })} disabled={busy} />
              )}
              {(l.status === 'draft' || l.status === 'pending_approval') && canDecide && (
                <PrimaryButton label="Aprobar" onPress={() => setMode('approve')} />
              )}
              {l.status === 'pending_approval' && canDecide && <SecondaryButton label="Rechazar" tone="danger" onPress={() => setMode('reject')} />}
              {l.status === 'approved' && canDecide && <PrimaryButton label="Desembolsar" onPress={() => setMode('disburse')} />}
              {(l.status !== 'approved' ? canCreate : canDecide) && <SecondaryButton label="Cancelar préstamo" tone="danger" onPress={() => setMode('cancel')} />}
              {!canCreate && !canDecide && <Muted>Tu rol solo puede consultar este préstamo.</Muted>}
              {l.pending_approval_id && <Muted>Hay una aprobación de desembolso pendiente de otra persona.</Muted>}
            </View>
          )}

          {(mode === 'approve' || reasonRequired) && (
            <View style={styles.box}>
              <Text style={styles.boxTitle}>{mode === 'approve' ? 'Aprobar préstamo' : mode === 'reject' ? 'Rechazar préstamo' : 'Cancelar préstamo'}</Text>
              <Field
                label={reasonRequired ? 'Motivo *' : 'Motivo (opcional)'}
                value={reason}
                onChangeText={setReason}
                autoCapitalize="sentences"
                accessibilityLabel="Motivo"
              />
              <ErrorText>{actionError}</ErrorText>
              <PrimaryButton
                label={busy ? 'Procesando…' : mode === 'approve' ? 'Confirmar aprobación' : mode === 'reject' ? 'Confirmar rechazo' : 'Confirmar cancelación'}
                disabled={busy || (reasonRequired && reason.trim().length < 3)}
                onPress={() =>
                  run(async () => {
                    if (mode === 'approve') {
                      const r = await approveLoan(org.id, l.id, reason, actionKey.current);
                      return r.self_approved ? 'Aprobado (auto-aprobado: el doble control está apagado).' : 'Aprobado.';
                    }
                    if (mode === 'reject') await rejectLoan(org.id, l.id, reason, actionKey.current);
                    else await cancelLoan(org.id, l.id, reason, actionKey.current);
                    return mode === 'reject' ? 'Préstamo rechazado.' : 'Préstamo cancelado.';
                  })
                }
              />
              <SecondaryButton label="Volver" onPress={resetForm} />
            </View>
          )}

          {mode === 'disburse' && (
            <View style={styles.box}>
              <Text style={styles.boxTitle}>Desembolsar {formatMoney(l.principal, currency)}</Text>
              <Field
                label="Fecha del desembolso"
                value={date}
                onChangeText={(t) => {
                  setDate(t);
                  setPreview(null);
                }}
                placeholder="AAAA-MM-DD"
                accessibilityLabel="Fecha del desembolso"
              />
              <SelectField<DisbursementMethod>
                label="Método"
                value={method}
                onChange={setMethod}
                options={(Object.keys(DISBURSEMENT_METHOD_LABELS) as DisbursementMethod[]).map((m) => ({ value: m, label: DISBURSEMENT_METHOD_LABELS[m] }))}
              />
              <Field label="Referencia (opcional)" value={reference} onChangeText={setReference} accessibilityLabel="Referencia" />
              {!preview && <PrimaryButton label={busy ? 'Calculando…' : 'Ver vista previa'} onPress={doPreview} disabled={busy} />}
              {preview && (
                <View style={styles.preview}>
                  <Text style={styles.boxTitle}>Vista previa del asiento · {preview.client_name}</Text>
                  {preview.lines.map((ln) => (
                    <KeyValue
                      key={ln.account}
                      label={`${ln.account} ${ln.name}`}
                      value={Number(ln.debit) > 0 ? `Debe ${formatMoney(ln.debit, currency)}` : `Haber ${formatMoney(ln.credit, currency)}`}
                    />
                  ))}
                  <KeyValue label="Entrega al cliente" value={formatMoney(preview.cash_out, currency)} strong />
                  <KeyValue label="Caja antes → después" value={`${formatMoney(preview.cash_before, currency)} → ${formatMoney(preview.cash_after, currency)}`} />
                  {!preview.ok && <ErrorText>{preview.problem ?? 'No se puede desembolsar.'}</ErrorText>}
                  {preview.ok && preview.requires_reason && (
                    <>
                      <Muted>
                        El monto llega al umbral de {formatMoney(preview.threshold, currency)} y el doble control está apagado: escribe el motivo; quedará como auto-aprobado en la bitácora.
                      </Muted>
                      <Field label="Motivo *" value={reason} onChangeText={setReason} autoCapitalize="sentences" accessibilityLabel="Motivo del desembolso" />
                    </>
                  )}
                  {preview.ok && preview.requires_approval && (
                    <Muted>
                      Con doble control, un desembolso desde {formatMoney(preview.threshold, currency)} lo debe aprobar otra persona
                      {preview.approval_status === 'pending' ? ': ya hay una solicitud pendiente.' : '.'}
                    </Muted>
                  )}
                  <ErrorText>{actionError}</ErrorText>
                  {preview.ok && preview.requires_approval && preview.approval_status === 'pending' && preview.approval_id ? (
                    <>
                      <PrimaryButton
                        label={busy ? 'Procesando…' : 'Aprobar el desembolso (otra persona)'}
                        disabled={busy}
                        onPress={() => run(async () => { await decideApproval(org.id, preview.approval_id as string, true, reason, actionKey.current); return 'Desembolso aprobado. Ahora se puede desembolsar.'; })}
                      />
                      <SecondaryButton
                        label="Rechazar la solicitud"
                        tone="danger"
                        onPress={() =>
                          reason.trim().length < 3
                            ? setActionError('Escribe el motivo del rechazo arriba (campo Motivo).')
                            : run(async () => { await decideApproval(org.id, preview.approval_id as string, false, reason, actionKey.current); return 'Solicitud rechazada.'; })
                        }
                      />
                    </>
                  ) : preview.ok ? (
                    <PrimaryButton
                      label={busy ? 'Procesando…' : preview.requires_approval ? 'Solicitar aprobación' : 'Confirmar desembolso'}
                      disabled={busy || (preview.requires_reason && reason.trim().length < 3)}
                      onPress={confirmDisburse}
                    />
                  ) : null}
                  <SecondaryButton label="Editar datos" onPress={() => setPreview(null)} />
                </View>
              )}
              {!preview && <ErrorText>{actionError}</ErrorText>}
              <SecondaryButton label="Volver" onPress={resetForm} />
            </View>
          )}
          {mode === null && <ErrorText>{actionError}</ErrorText>}
        </Card>
      )}

      <Card>
        <SecondaryButton label="Plan de pagos / contrato resumido" onPress={() => router.push(`/creditos/prestamos/contrato?id=${l.id}` as never)} />
        {live && <SecondaryButton label="Estado de cuenta" onPress={() => router.push(`/creditos/prestamos/estado?id=${l.id}` as never)} />}
      </Card>

      <Chips<Tab>
        value={tab}
        onChange={setTab}
        options={[
          { value: 'schedule', label: 'Calendario' },
          ...(live ? [{ value: 'payments' as Tab, label: 'Pagos' }] : []),
          { value: 'log', label: 'Bitácora' },
        ]}
      />

      {tab === 'payments' ? (
        <Card>
          <SectionTitle icon="receipt-outline">Pagos</SectionTitle>
          {(pendingRev.data ?? []).map((a) => (
            <View key={a.id} style={styles.box} testID={`pending-reversal-${a.payment_code}`}>
              <Text style={styles.boxTitle}>
                Reversa solicitada: {a.payment_code} ({formatMoney(a.payment_amount, currency)})
              </Text>
              <Muted>
                Pidió {a.requested_by_name ?? '—'}
                {a.payload?.reason ? ` · ${a.payload.reason}` : ''}
              </Muted>
              <PrimaryButton
                label={busy ? 'Procesando…' : 'Aprobar reversa'}
                disabled={busy}
                onPress={() => run(async () => { await decideApproval(org.id, a.id, true, '', actionKey.current); return 'Reversa aprobada y aplicada.'; })}
              />
              <SecondaryButton
                label="Rechazar"
                tone="danger"
                onPress={() =>
                  reason.trim().length < 3
                    ? setActionError('Escribe el motivo del rechazo en el campo Motivo de abajo.')
                    : run(async () => { await decideApproval(org.id, a.id, false, reason, actionKey.current); return 'Solicitud rechazada.'; })
                }
              />
            </View>
          ))}
          {payments.loading ? (
            <ActivityIndicator color={colors.primary} />
          ) : payments.error ? (
            <ErrorText>{payments.error}</ErrorText>
          ) : (payments.data?.length ?? 0) === 0 ? (
            <EmptyState icon="receipt-outline" message="Todavía no hay pagos." />
          ) : (
            payments.data!.map((p: PaymentRow) => {
              const isReversal = !!p.reverses_payment_id;
              const canRevert = canRecord && !isReversal && !p.is_reversed && l.status !== 'cancelled';
              return (
                <View key={p.id} style={styles.logRow} testID={`payment-${p.code}`}>
                  <Text style={[styles.logTitle, p.is_reversed && styles.struck]}>
                    {p.code} · {PAYMENT_KIND_LABELS[p.kind]}
                    {isReversal ? ' (reversa)' : ''}
                  </Text>
                  <Text style={styles.logSub}>
                    {formatDate(p.value_date)} · {isReversal ? '−' : ''}
                    {formatMoney(p.amount, currency)}
                    {p.is_reversed ? ` · revertido (${p.reversed_by_code})` : ''}
                    {p.reason ? ` · ${p.reason}` : ''}
                  </Text>
                  <View style={{ flexDirection: 'row', gap: 8, marginTop: 4 }}>
                    <View style={{ flex: 1 }}>
                      <SecondaryButton label="Ver recibo" onPress={() => router.push(`/creditos/prestamos/recibo?id=${p.id}` as never)} />
                    </View>
                    {canRevert && (
                      <View style={{ flex: 1 }}>
                        <SecondaryButton label="Revertir pago" tone="danger" onPress={() => { setRevFor(revFor === p.id ? null : p.id); setReason(''); setActionError(null); }} />
                      </View>
                    )}
                  </View>
                  {revFor === p.id && (
                    <View style={styles.box}>
                      <Text style={styles.boxTitle}>{canReverseDirect ? 'Revertir pago' : 'Solicitar la reversa'} {p.code}</Text>
                      <Muted>
                        {canReverseDirect
                          ? 'Se crea un asiento espejo y el saldo vuelve a como estaba. Queda registrado con tu motivo.'
                          : 'Un propietario o administrador debe aprobar la reversa.'}
                      </Muted>
                      <Field label="Motivo *" value={reason} onChangeText={setReason} autoCapitalize="sentences" accessibilityLabel="Motivo de la reversa" />
                      <ErrorText>{actionError}</ErrorText>
                      <PrimaryButton
                        label={busy ? 'Procesando…' : canReverseDirect ? 'Confirmar reversa' : 'Enviar solicitud'}
                        disabled={busy || reason.trim().length < 3}
                        onPress={() =>
                          run(async () => {
                            const r = await requestPaymentReversal(org.id, p.id, reason, actionKey.current);
                            setRevFor(null);
                            return r.status === 'reversed' ? `Pago ${p.code} revertido.` : 'Solicitud enviada: falta la aprobación de otra persona.';
                          })
                        }
                      />
                    </View>
                  )}
                </View>
              );
            })
          )}
          {revFor === null && <ErrorText>{actionError}</ErrorText>}
        </Card>
      ) : tab === 'schedule' ? (
        <Card>
          <SectionTitle icon="list-outline">Calendario de cuotas</SectionTitle>
          {sched.loading ? (
            <ActivityIndicator color={colors.primary} />
          ) : sched.error ? (
            <ErrorText>{sched.error}</ErrorText>
          ) : (
            <ScrollView horizontal showsHorizontalScrollIndicator>
              <View>
                <View style={[styles.tr, styles.thRow]}>
                  <Text style={[styles.th, styles.cNum]}>#</Text>
                  <Text style={[styles.th, styles.cDate]}>Fecha</Text>
                  <Text style={[styles.th, styles.cMoney]}>Cuota</Text>
                  <Text style={[styles.th, styles.cMoney]}>Capital</Text>
                  <Text style={[styles.th, styles.cMoney]}>Interés</Text>
                  <Text style={[styles.th, styles.cStatus]}>Estado</Text>
                </View>
                {(sched.data ?? []).map((r) => (
                  <View key={r.id} style={styles.tr} testID={`inst-${r.number}`}>
                    <Text style={[styles.td, styles.cNum]}>{r.number}</Text>
                    <Text style={[styles.td, styles.cDate]}>{formatDate(r.due_date)}</Text>
                    <Text style={[styles.td, styles.cMoney]}>{formatMoney(r.total_due, currency)}</Text>
                    <Text style={[styles.td, styles.cMoney]}>{formatMoney(r.principal_due, currency)}</Text>
                    <Text style={[styles.td, styles.cMoney]}>{formatMoney(r.interest_due, currency)}</Text>
                    <Text style={[styles.td, styles.cStatus, INSTALLMENT_COLORS[r.status] ? { color: INSTALLMENT_COLORS[r.status] } : null]}>
                      {INSTALLMENT_STATUS_LABELS[r.status]}
                      {r.days_past_due > 0 ? ` (${r.days_past_due} d)` : ''}
                    </Text>
                  </View>
                ))}
              </View>
            </ScrollView>
          )}
        </Card>
      ) : (
        <Card>
          <SectionTitle icon="time-outline">Bitácora</SectionTitle>
          {!canReadLog ? (
            <Muted>Tu rol no puede ver la bitácora.</Muted>
          ) : log.loading ? (
            <ActivityIndicator color={colors.primary} />
          ) : log.error ? (
            <ErrorText>{log.error}</ErrorText>
          ) : (log.data?.length ?? 0) === 0 ? (
            <EmptyState icon="time-outline" message="Todavía no hay eventos." />
          ) : (
            log.data!.map((e) => {
              const after = (e.after ?? {}) as Record<string, unknown>;
              const why = typeof after.reason === 'string' && after.reason ? String(after.reason) : null;
              return (
                <View key={e.id} style={styles.logRow}>
                  <Text style={styles.logTitle}>{LOAN_AUDIT_LABELS[e.action] ?? e.action}</Text>
                  <Text style={styles.logSub}>
                    {formatDate(e.at)}
                    {after.self_approved === true ? ' · auto-aprobado' : ''}
                    {why ? ` · ${why}` : ''}
                  </Text>
                </View>
              );
            })
          )}
        </Card>
      )}
    </Screen>
  );
}

const styles = StyleSheet.create({
  value: { flex: 1, textAlign: 'right', fontFamily: fonts.bodyMedium, fontSize: 13.5, color: colors.textPrimary },
  notice: { fontFamily: fonts.bodySemibold, fontSize: 13, color: colors.primary },
  box: { gap: 8, marginTop: spacing.sm, padding: spacing.md, borderRadius: 12, backgroundColor: colors.primarySoft },
  preview: { gap: 6, marginTop: spacing.sm },
  boxTitle: { fontFamily: fonts.bodySemibold, fontSize: 14, color: colors.textPrimary },
  tr: { flexDirection: 'row', paddingVertical: 7, borderTopWidth: 1, borderColor: colors.gridline },
  thRow: { borderTopWidth: 0, borderBottomWidth: 1, borderColor: colors.border },
  th: { fontFamily: fonts.bodySemibold, fontSize: 11.5, color: colors.muted },
  td: { fontFamily: fonts.bodyMedium, fontSize: 12.5, color: colors.textPrimary },
  cNum: { width: 34 },
  cDate: { width: 100 },
  cMoney: { width: 88, textAlign: 'right' },
  cStatus: { width: 120, paddingLeft: spacing.md },
  logRow: { paddingVertical: spacing.sm, borderTopWidth: 1, borderColor: colors.gridline },
  struck: { textDecorationLine: 'line-through', color: colors.muted },
  logTitle: { fontFamily: fonts.bodySemibold, fontSize: 13.5, color: colors.textPrimary },
  logSub: { fontFamily: fonts.body, fontSize: 12, color: colors.muted },
});
