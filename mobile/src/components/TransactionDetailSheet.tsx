import { Ionicons } from '@expo/vector-icons';
import { BlurView } from 'expo-blur';
import { useRouter } from 'expo-router';
import React, { useEffect, useMemo, useState } from 'react';
import { Dimensions, KeyboardAvoidingView, Modal, Platform, Pressable, ScrollView, StyleSheet, Text, TextInput, View } from 'react-native';
import { CATEGORY_OPTIONS, findCategory, type CategoryOption } from '../domain/categories';
import { bestRewardCard, estimateReward, formatAccount, formatReward, hasRewards } from '../domain/rewards';
import { RECURRENCE_LABEL, formatShortDate, formatTime, groupLabel, nextDueFromPayment, parseDay, paymentTiming, toDayKey } from '../domain/selectors';
import { useKipo } from '../domain/store';
import type { Reminder, Transaction } from '../domain/types';
import { blurActiveElement, confirmAction } from '../lib/confirm';
import { colors, fonts, glass, radius, shadow, spacing } from '../theme';
import { ACCOUNT_TYPE_ICON } from './TransactionRow';

const SOURCE_LABEL: Record<Transaction['source'], string> = {
  chat: 'Kipobot (chat)',
  voz: 'Kipobot (voz)',
  sms: 'SMS del banco',
  manual: 'Registro manual',
  recurrente: 'Pago fijo marcado como pagado',
};

type RepeatingRecurrence = Exclude<Reminder['recurrence'], 'unico'>;
const FREQUENCY_OPTIONS: RepeatingRecurrence[] = ['semanal', 'quincenal', 'mensual', 'anual'];

const WEEKDAYS = ['domingo', 'lunes', 'martes', 'miércoles', 'jueves', 'viernes', 'sábado'];
const MONTHS = ['enero', 'febrero', 'marzo', 'abril', 'mayo', 'junio', 'julio', 'agosto', 'septiembre', 'octubre', 'noviembre', 'diciembre'];

function formatLongDate(iso: string): string {
  const d = new Date(iso);
  return `${WEEKDAYS[d.getDay()]} ${d.getDate()} de ${MONTHS[d.getMonth()]} ${d.getFullYear()}`;
}

// Cambia solo el DÍA de occurredAt, conservando la hora original.
function withDay(occurredAt: string, dayKey: string): string {
  const original = new Date(occurredAt);
  const target = parseDay(dayKey);
  target.setHours(original.getHours(), original.getMinutes(), original.getSeconds(), 0);
  return target.toISOString();
}

function dayOffsetKey(offset: number): string {
  const d = new Date();
  d.setDate(d.getDate() + offset);
  return toDayKey(d);
}

interface Props {
  transactionId: string | null;
  onClose: () => void;
}

// Hoja de detalle de un movimiento: responde de un vistazo cuándo se pagó,
// con qué, si es un pago fijo (y cuál era su fecha de pago establecida) y
// cuánto devolvió la tarjeta — y deja corregir cualquiera de esos datos sin
// tener que borrar y volver a capturar el gasto. Los cambios se guardan al
// instante (mismo patrón optimista que el resto de la app).
export function TransactionDetailSheet({ transactionId, onClose }: Props) {
  const router = useRouter();
  const { state, updateTransaction, correctCategory, deleteTransaction, updateReminder, createReminderFromTransaction } = useKipo();
  const tx = transactionId ? state.transactions.find((t) => t.id === transactionId) ?? null : null;
  const [editingCategory, setEditingCategory] = useState(false);
  const [dateText, setDateText] = useState('');

  useEffect(() => {
    if (tx) {
      blurActiveElement();
      setDateText(toDayKey(new Date(tx.occurredAt)));
      setEditingCategory(false);
    }
    // Solo al abrir otro movimiento, no en cada cambio de sus campos.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [transactionId]);

  const best = useMemo(() => bestRewardCard(state.accounts), [state.accounts]);

  if (!tx) return null;

  const isIncome = tx.type === 'ingreso';
  const account = tx.accountId ? state.accounts.find((a) => a.id === tx.accountId) ?? null : null;
  const reminder = tx.reminderId ? state.reminders.find((r) => r.id === tx.reminderId) ?? null : null;
  const category = findCategory(tx.groupSlug, tx.subSlug) ?? state.customCategories.find((c) => c.groupSlug === tx.groupSlug && c.subSlug === tx.subSlug);
  const reward = estimateReward(tx, account);
  const timing = tx.dueDate ? paymentTiming(tx.dueDate, tx.occurredAt) : null;
  const member = state.members.find((m) => m.id === tx.userId);

  const { card: bestCard, rate: bestRate } = best;
  const couldHaveEarned =
    !isIncome && bestCard && bestRate > 0 && account && account.id !== bestCard.id && !hasRewards(account) ? tx.amount * bestRate : 0;

  const categoryOptions: CategoryOption[] = [...CATEGORY_OPTIONS, ...state.customCategories].filter((c) => c.kind === tx.type);
  const categoryGroups = Array.from(new Set(categoryOptions.map((c) => c.groupSlug)));

  const selectCategory = (option: CategoryOption) => {
    if (isIncome) updateTransaction(tx.id, { groupSlug: option.groupSlug, subSlug: option.subSlug });
    else correctCategory(tx.id, option.groupSlug, option.subSlug);
    setEditingCategory(false);
  };

  const applyDate = (dayKey: string) => {
    if (!/^\d{4}-\d{2}-\d{2}$/.test(dayKey) || Number.isNaN(parseDay(dayKey).getTime())) return;
    setDateText(dayKey);
    updateTransaction(tx.id, { occurredAt: withDay(tx.occurredAt, dayKey) });
  };

  const linkReminder = (reminderId: string | null) => {
    if (reminderId === (tx.reminderId ?? null)) return;
    // La fecha de vencimiento guardada pertenecía al pago fijo anterior — al
    // cambiar de pago fijo deja de aplicar.
    updateTransaction(tx.id, { reminderId, dueDate: null });
  };

  // Elegir una frecuencia: si el movimiento todavía no es un pago fijo, lo
  // crea a partir de él (mismo nombre, monto, categoría y método) y lo liga;
  // si ya lo es, cambia la frecuencia de ese pago fijo.
  const chooseFrequency = (recurrence: RepeatingRecurrence | 'unico') => {
    if (recurrence === 'unico') {
      linkReminder(null);
      return;
    }
    const label = RECURRENCE_LABEL[recurrence].toLowerCase();
    if (!reminder) {
      const name = tx.description || tx.merchant || 'Pago fijo';
      const next = nextDueFromPayment(toDayKey(new Date(tx.occurredAt)), recurrence);
      confirmAction(
        'Crear pago fijo',
        `"${name}" quedará como pago ${label} de $${tx.amount.toFixed(2)}. Te recordaremos el próximo pago el ${formatShortDate(next)}.`,
        'Crear',
        () => createReminderFromTransaction(tx.id, recurrence),
        false,
      );
      return;
    }
    if (reminder.recurrence === recurrence) return;
    // El próximo vencimiento se recalcula desde el último pago ligado a este
    // pago fijo — si no, al pasar de mensual a quincenal seguiría marcando
    // el vencimiento a un mes.
    const lastPaid = state.transactions
      .filter((t) => t.reminderId === reminder.id)
      .reduce((latest, t) => (t.occurredAt > latest ? t.occurredAt : latest), tx.occurredAt);
    const nextDueDate = nextDueFromPayment(toDayKey(new Date(lastPaid)), recurrence);
    confirmAction(
      'Cambiar frecuencia',
      `"${reminder.name}" pasará a ser un pago ${label}, con próximo vencimiento el ${formatShortDate(nextDueDate)}. Aplica al pago fijo completo, no solo a este movimiento.`,
      'Cambiar',
      () => updateReminder(reminder.id, { recurrence, nextDueDate }),
      false,
    );
  };

  const goTo = (path: '/accounts' | '/reminders') => {
    onClose();
    router.push(path);
  };

  const sheetMaxHeight = Dimensions.get('window').height * 0.88;
  const currentDayKey = toDayKey(new Date(tx.occurredAt));
  const otherReminders = state.reminders
    .filter((r) => r.id !== tx.reminderId)
    .sort((a, b) => Number(b.isActive) - Number(a.isActive) || a.name.localeCompare(b.name));

  return (
    <Modal visible animationType="slide" transparent onRequestClose={onClose}>
      <Pressable style={styles.backdrop} onPress={onClose} accessibilityLabel="Cerrar detalle" />
      <KeyboardAvoidingView behavior={Platform.OS === 'ios' ? 'padding' : undefined}>
        <BlurView intensity={50} tint="dark" style={[styles.sheet, { maxHeight: sheetMaxHeight, overflow: 'hidden' }]}>
          <ScrollView contentContainerStyle={styles.content} keyboardShouldPersistTaps="handled">
            <View style={styles.header}>
              <View style={{ flex: 1, minWidth: 0 }}>
                <Text style={styles.title} numberOfLines={2}>
                  {tx.description || tx.merchant || 'Movimiento'}
                </Text>
                <Text style={styles.subtle}>
                  {category?.label ?? (isIncome ? 'Ingreso' : groupLabel(tx.groupSlug))}
                  {member ? ` · ${member.name}` : ''}
                </Text>
              </View>
              <Text style={[styles.amount, isIncome && { color: colors.good }]}>
                {isIncome ? '+' : '-'}${tx.amount.toFixed(2)}
              </Text>
              <Pressable onPress={onClose} style={styles.closeBtn} accessibilityLabel="Cerrar">
                <Ionicons name="close" size={20} color={colors.textSecondary} />
              </Pressable>
            </View>

            {/* ---------- Cuándo ---------- */}
            <Section icon="calendar-outline" title={isIncome ? 'Fecha en que se recibió' : 'Fecha en que se pagó'}>
              <Text style={styles.value}>
                {formatLongDate(tx.occurredAt)} · {formatTime(tx.occurredAt)}
              </Text>
              <View style={styles.chipsRow}>
                {[
                  { label: 'Hoy', key: dayOffsetKey(0) },
                  { label: 'Ayer', key: dayOffsetKey(-1) },
                  { label: 'Antier', key: dayOffsetKey(-2) },
                ].map((opt) => (
                  <Chip key={opt.label} label={opt.label} active={currentDayKey === opt.key} onPress={() => applyDate(opt.key)} />
                ))}
                <View style={styles.dateInputWrap}>
                  <TextInput
                    style={styles.dateInput}
                    value={dateText}
                    onChangeText={setDateText}
                    onSubmitEditing={() => applyDate(dateText)}
                    onBlur={() => dateText !== currentDayKey && applyDate(dateText)}
                    placeholder="AAAA-MM-DD"
                    placeholderTextColor={colors.muted}
                    maxLength={10}
                    accessibilityLabel="Otra fecha (AAAA-MM-DD)"
                  />
                </View>
              </View>
            </Section>

            {/* ---------- Frecuencia ---------- */}
            {!isIncome && (
              <Section icon="repeat-outline" title="Frecuencia">
                {reminder ? (
                  <>
                    <Text style={styles.value}>
                      {RECURRENCE_LABEL[reminder.recurrence]} · pago fijo "{reminder.name}"
                    </Text>
                    <Text style={styles.subtle}>
                      {tx.dueDate
                        ? `Fecha de pago establecida: ${formatShortDate(tx.dueDate)}`
                        : reminder.isActive
                          ? `Próximo vencimiento: ${formatShortDate(reminder.nextDueDate)}`
                          : 'Pago fijo inactivo'}
                      {reminder.amount ? ` · monto fijo $${reminder.amount.toFixed(2)}` : ''}
                    </Text>
                    {timing && <Text style={[styles.subtle, { color: timing.tone === 'good' ? colors.good : colors.warning }]}>{timing.label}</Text>}
                  </>
                ) : (
                  <Text style={styles.value}>
                    {tx.source === 'recurrente' ? 'Pago fijo (el recordatorio ya no existe)' : 'Pago único'}
                  </Text>
                )}
                <Text style={styles.hint}>¿Cada cuánto se repite este pago?</Text>
                <View style={styles.chipsRow}>
                  <Chip label="Pago único" active={!reminder || reminder.recurrence === 'unico'} onPress={() => chooseFrequency('unico')} />
                  {FREQUENCY_OPTIONS.map((r) => (
                    <Chip key={r} label={RECURRENCE_LABEL[r]} active={reminder?.recurrence === r} onPress={() => chooseFrequency(r)} />
                  ))}
                </View>
                {otherReminders.length > 0 && (
                  <>
                    <Text style={styles.hint}>¿Ya tienes este pago fijo creado? Lígalo:</Text>
                    <View style={styles.chipsRow}>
                      {otherReminders.map((r) => (
                        <Chip
                          key={r.id}
                          icon="repeat-outline"
                          label={`${r.name} · ${RECURRENCE_LABEL[r.recurrence].toLowerCase()}`}
                          active={false}
                          onPress={() => linkReminder(r.id)}
                        />
                      ))}
                    </View>
                  </>
                )}
                {state.reminders.length > 0 && (
                  <Pressable onPress={() => goTo('/reminders')} style={styles.inlineLink}>
                    <Text style={styles.inlineLinkText}>Ver pagos fijos</Text>
                    <Ionicons name="chevron-forward" size={13} color={colors.primary} />
                  </Pressable>
                )}
              </Section>
            )}

            {/* ---------- Método de pago ---------- */}
            <Section icon="card-outline" title={isIncome ? 'Cuenta donde entró' : 'Método de pago'}>
              {state.accounts.length === 0 ? (
                <Pressable onPress={() => goTo('/accounts')} style={styles.inlineLink}>
                  <Text style={styles.inlineLinkText}>Agrega tus tarjetas y cuentas para registrar con qué pagas</Text>
                  <Ionicons name="chevron-forward" size={13} color={colors.primary} />
                </Pressable>
              ) : (
                <View style={styles.chipsRow}>
                  <Chip label="Sin especificar" active={!tx.accountId} onPress={() => updateTransaction(tx.id, { accountId: null })} />
                  {state.accounts.map((a) => (
                    <Chip
                      key={a.id}
                      icon={ACCOUNT_TYPE_ICON[a.type]}
                      label={formatAccount(a)}
                      active={tx.accountId === a.id}
                      onPress={() => updateTransaction(tx.id, { accountId: a.id })}
                    />
                  ))}
                </View>
              )}
            </Section>

            {/* ---------- Recompensas ---------- */}
            {!isIncome && (reward || couldHaveEarned > 0 || account?.type === 'credito') && (
              <Section icon="sparkles-outline" title="Recompensas">
                {reward ? (
                  <Text style={[styles.value, { color: colors.gold }]}>
                    {formatReward(reward)} estimado con {account!.name}
                  </Text>
                ) : account?.type === 'credito' ? (
                  <Pressable onPress={() => goTo('/accounts')} style={styles.inlineLink}>
                    <Text style={styles.inlineLinkText}>Configura el cashback o puntos de {account.name} para ver cuánto ganas</Text>
                    <Ionicons name="chevron-forward" size={13} color={colors.primary} />
                  </Pressable>
                ) : null}
                {couldHaveEarned > 0 && bestCard && (
                  <Text style={styles.subtle}>
                    Pagado con {formatAccount(bestCard)} habría devuelto ~${couldHaveEarned.toFixed(2)}.
                  </Text>
                )}
              </Section>
            )}

            {/* ---------- Categoría ---------- */}
            <Section icon="pricetag-outline" title={isIncome ? 'Tipo de ingreso' : 'Categoría'}>
              <View style={styles.rowBetween}>
                <Text style={styles.value}>{category?.label ?? (isIncome ? 'Ingreso' : groupLabel(tx.groupSlug))}</Text>
                <Pressable onPress={() => setEditingCategory((v) => !v)}>
                  <Text style={styles.inlineLinkText}>{editingCategory ? 'Cancelar' : 'Cambiar'}</Text>
                </Pressable>
              </View>
              {editingCategory &&
                categoryGroups.map((groupSlug) => {
                  const options = categoryOptions.filter((c) => c.groupSlug === groupSlug);
                  return (
                    <View key={groupSlug} style={{ gap: 6 }}>
                      <Text style={styles.groupLabel}>{options[0].groupLabel}</Text>
                      <View style={styles.chipsRow}>
                        {options.map((o) => (
                          <Chip
                            key={o.subSlug}
                            label={o.label}
                            dotColor={o.color}
                            active={tx.groupSlug === o.groupSlug && tx.subSlug === o.subSlug}
                            onPress={() => selectCategory(o)}
                          />
                        ))}
                      </View>
                    </View>
                  );
                })}
            </Section>

            <Text style={styles.footer}>
              Registrado vía {SOURCE_LABEL[tx.source]}
              {tx.status === 'pendiente' ? ' · por confirmar' : ''}
            </Text>

            <Pressable
              style={styles.deleteBtn}
              onPress={() =>
                confirmAction('Eliminar movimiento', `¿Borrar "${tx.description || tx.merchant || 'este movimiento'}"?`, 'Eliminar', () => {
                  onClose();
                  deleteTransaction(tx.id);
                })
              }
            >
              <Ionicons name="trash-outline" size={15} color={colors.critical} />
              <Text style={styles.deleteText}>Eliminar movimiento</Text>
            </Pressable>
          </ScrollView>
        </BlurView>
      </KeyboardAvoidingView>
    </Modal>
  );
}

function Section({ icon, title, children }: { icon: keyof typeof Ionicons.glyphMap; title: string; children: React.ReactNode }) {
  return (
    <View style={styles.section}>
      <View style={styles.sectionHeader}>
        <Ionicons name={icon} size={14} color={colors.muted} />
        <Text style={styles.sectionTitle}>{title}</Text>
      </View>
      {children}
    </View>
  );
}

function Chip({
  label,
  active,
  onPress,
  icon,
  dotColor,
}: {
  label: string;
  active: boolean;
  onPress: () => void;
  icon?: keyof typeof Ionicons.glyphMap;
  dotColor?: string;
}) {
  return (
    <Pressable onPress={onPress} style={[styles.chip, active && styles.chipActive]} accessibilityState={{ selected: active }}>
      {icon && <Ionicons name={icon} size={13} color={active ? '#fff' : colors.textSecondary} />}
      {dotColor && <View style={[styles.dot, { backgroundColor: dotColor }]} />}
      <Text style={[styles.chipText, active && styles.chipTextActive]} numberOfLines={1}>
        {label}
      </Text>
    </Pressable>
  );
}

const styles = StyleSheet.create({
  backdrop: { flex: 1, backgroundColor: 'rgba(6,15,12,0.55)' },
  sheet: {
    backgroundColor: glass.bg,
    borderTopLeftRadius: radius.xl,
    borderTopRightRadius: radius.xl,
    borderWidth: 1,
    borderColor: glass.border,
    borderBottomWidth: 0,
    width: '100%',
    maxWidth: 720,
    alignSelf: 'center',
    ...shadow.raised,
  },
  content: { padding: spacing.lg, gap: spacing.md },
  header: { flexDirection: 'row', alignItems: 'flex-start', gap: spacing.sm },
  title: { fontFamily: fonts.display, fontSize: 18, color: colors.textPrimary },
  amount: { fontFamily: fonts.displaySemibold, fontSize: 20, color: colors.textPrimary, fontVariant: ['tabular-nums'] },
  closeBtn: { width: 32, height: 32, alignItems: 'center', justifyContent: 'center' },
  section: { gap: 6, borderTopWidth: 1, borderTopColor: colors.gridline, paddingTop: spacing.sm },
  sectionHeader: { flexDirection: 'row', alignItems: 'center', gap: 6 },
  sectionTitle: { fontFamily: fonts.bodyBold, fontSize: 11, color: colors.muted, textTransform: 'uppercase', letterSpacing: 0.6 },
  value: { fontFamily: fonts.bodySemibold, fontSize: 14, color: colors.textPrimary },
  subtle: { fontFamily: fonts.body, fontSize: 12, color: colors.textSecondary },
  hint: { fontFamily: fonts.body, fontSize: 12, color: colors.muted, marginTop: 4 },
  groupLabel: { fontFamily: fonts.bodyBold, fontSize: 10, color: colors.muted, textTransform: 'uppercase', letterSpacing: 0.5, marginTop: 4 },
  rowBetween: { flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between', gap: spacing.sm },
  chipsRow: { flexDirection: 'row', flexWrap: 'wrap', gap: spacing.xs, alignItems: 'center' },
  chip: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 5,
    paddingHorizontal: spacing.sm,
    paddingVertical: 6,
    borderRadius: radius.pill,
    backgroundColor: colors.page,
    borderWidth: 1,
    borderColor: colors.border,
    maxWidth: '100%',
  },
  chipActive: { backgroundColor: colors.primary, borderColor: colors.primary },
  chipText: { fontFamily: fonts.bodyMedium, fontSize: 12, color: colors.textSecondary },
  chipTextActive: { color: '#fff', fontFamily: fonts.bodyBold },
  dot: { width: 8, height: 8, borderRadius: 4 },
  dateInputWrap: { borderRadius: radius.pill, borderWidth: 1, borderColor: colors.border, backgroundColor: colors.page, paddingHorizontal: spacing.sm },
  dateInput: { fontFamily: fonts.bodyMedium, fontSize: 12, color: colors.textPrimary, paddingVertical: 6, width: 96, outlineWidth: 0 } as any,
  inlineLink: { flexDirection: 'row', alignItems: 'center', gap: 2, alignSelf: 'flex-start' },
  inlineLinkText: { fontFamily: fonts.bodySemibold, fontSize: 12, color: colors.primary },
  footer: { fontFamily: fonts.body, fontSize: 11, color: colors.muted, textAlign: 'center', marginTop: spacing.xs },
  deleteBtn: { flexDirection: 'row', alignItems: 'center', justifyContent: 'center', gap: 6, paddingVertical: spacing.sm },
  deleteText: { fontFamily: fonts.bodySemibold, fontSize: 13, color: colors.critical },
});
