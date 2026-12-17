import { Ionicons } from '@expo/vector-icons';
import React from 'react';
import { Pressable, StyleSheet, Text, View } from 'react-native';
import { categoryColor, findCategory } from '../domain/categories';
import { estimateReward, formatAccount, formatReward } from '../domain/rewards';
import { RECURRENCE_LABEL, formatDayLabel, formatShortDate, formatTime, groupLabel, paymentTiming } from '../domain/selectors';
import type { Account, AccountType, Reminder, Transaction } from '../domain/types';
import { colors, fonts, radius, spacing } from '../theme';

export const ACCOUNT_TYPE_ICON: Record<AccountType, keyof typeof Ionicons.glyphMap> = {
  efectivo: 'cash-outline',
  debito: 'card-outline',
  credito: 'card-outline',
  ahorros: 'wallet-outline',
};

// Antes el ícono de la fila era el ORIGEN de la captura (globo de chat,
// micrófono…), que no le dice nada al usuario sobre el gasto en sí — dos
// gasolinas salían con un globo de chat. Ahora el ícono dice qué tipo de
// pago es: ingreso, pago fijo recurrente, o el medio con que se pagó.
function rowIcon(t: Transaction, account?: Account | null, reminder?: Reminder | null): keyof typeof Ionicons.glyphMap {
  if (t.type === 'ingreso') return 'trending-up-outline';
  if (reminder || t.source === 'recurrente') return 'repeat-outline';
  if (account) return ACCOUNT_TYPE_ICON[account.type];
  return 'receipt-outline';
}

// React.memo: esta fila se renderiza en listas de hasta decenas de
// movimientos (Historial, Dashboard). La pantalla le pasa ya resueltos la
// cuenta y el pago fijo (en vez de que cada fila lea el store completo)
// para que el memo siga sirviendo.
export const TransactionRow = React.memo(function TransactionRow({
  transaction,
  memberName,
  account,
  reminder,
  showTime,
  onPress,
  onDelete,
}: {
  transaction: Transaction;
  memberName?: string;
  account?: Account | null;
  reminder?: Reminder | null;
  // Historial ya agrupa por día: ahí basta la hora. En el resto se muestra
  // el día (Hoy / Ayer / 14 dic) para saber CUÁNDO se hizo el pago.
  showTime?: boolean;
  onPress?: () => void;
  onDelete?: () => void;
}) {
  const t = transaction;
  const isIncome = t.type === 'ingreso';
  const category = findCategory(t.groupSlug, t.subSlug);
  const color = isIncome ? colors.good : categoryColor(t.groupSlug);
  const when = showTime ? formatTime(t.occurredAt) : `${formatDayLabel(t.occurredAt)} · ${formatTime(t.occurredAt)}`;
  const reward = estimateReward(t, account);
  const timing = t.dueDate ? paymentTiming(t.dueDate, t.occurredAt) : null;

  // Frecuencia: de qué pago fijo viene (y su fecha de pago establecida), o
  // "Pago único" si es un gasto suelto.
  let frequency: string | null = null;
  if (reminder) {
    frequency = RECURRENCE_LABEL[reminder.recurrence];
    if (t.dueDate) frequency += ` · vencía ${formatShortDate(t.dueDate)}`;
    else if (reminder.isActive && reminder.recurrence !== 'unico') frequency += ` · próximo ${formatShortDate(reminder.nextDueDate)}`;
  } else if (t.source === 'recurrente') {
    frequency = 'Pago fijo';
  } else if (!isIncome) {
    frequency = 'Pago único';
  }

  // Un Pressable anidado dentro de otro Pressable se comporta mal en
  // react-native-web (el de afuera puede tapar los clics del de adentro) —
  // la fila es un View normal salvo que de verdad se pase un onPress.
  const Wrapper = onPress ? Pressable : View;
  const wrapperProps = onPress
    ? {
        onPress,
        accessibilityRole: 'button',
        accessibilityLabel: `Ver detalle de ${t.description || t.merchant || 'movimiento'}`,
        style: ({ pressed }: { pressed: boolean }) => [styles.row, pressed && { opacity: 0.7 }],
      }
    : { style: styles.row };

  return (
    <Wrapper {...(wrapperProps as any)}>
      <View style={[styles.iconWrap, { backgroundColor: color + '1F' }]}>
        <Ionicons name={rowIcon(t, account, reminder)} size={17} color={color} />
      </View>
      <View style={styles.middle}>
        <Text style={styles.title} numberOfLines={1}>
          {t.description || t.merchant || 'Movimiento'}
        </Text>
        <Text style={styles.subtitle} numberOfLines={1}>
          {category?.label ?? (isIncome ? 'Ingreso' : groupLabel(t.groupSlug))}
          {memberName ? ` · ${memberName}` : ''}
          {t.status === 'pendiente' ? ' · Por confirmar' : ''}
        </Text>
        <View style={styles.metaRow}>
          {account ? (
            <View style={styles.meta}>
              <Ionicons name={ACCOUNT_TYPE_ICON[account.type]} size={12} color={colors.textSecondary} />
              <Text style={styles.metaText} numberOfLines={1}>
                {formatAccount(account)}
              </Text>
            </View>
          ) : (
            !isIncome && (
              <View style={styles.meta}>
                <Ionicons name="help-circle-outline" size={12} color={colors.warning} />
                <Text style={[styles.metaText, { color: colors.warning }]}>Sin método de pago</Text>
              </View>
            )
          )}
          {frequency && (
            <View style={styles.meta}>
              {(reminder || t.source === 'recurrente') && <Ionicons name="repeat-outline" size={12} color={colors.textSecondary} />}
              <Text style={styles.metaText} numberOfLines={1}>
                {frequency}
              </Text>
            </View>
          )}
          {timing && (
            <Text style={[styles.metaText, { color: timing.tone === 'good' ? colors.good : colors.warning }]} numberOfLines={1}>
              {timing.label}
            </Text>
          )}
          {reward && (
            <View style={styles.meta}>
              <Ionicons name="sparkles-outline" size={12} color={colors.gold} />
              <Text style={[styles.metaText, { color: colors.gold }]} numberOfLines={1}>
                {formatReward(reward)}
              </Text>
            </View>
          )}
        </View>
      </View>
      <View style={styles.amountCol}>
        <Text style={[styles.amount, { color: isIncome ? colors.good : colors.textPrimary }]}>
          {isIncome ? '+' : '-'}${t.amount.toFixed(2)}
        </Text>
        <Text style={styles.time}>{when}</Text>
      </View>
      {onDelete && (
        <Pressable onPress={onDelete} style={styles.deleteButton} accessibilityLabel="Eliminar movimiento" testID={`delete-tx-${t.id}`}>
          <Ionicons name="trash-outline" size={16} color={colors.muted} />
        </Pressable>
      )}
    </Wrapper>
  );
});

const styles = StyleSheet.create({
  row: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: spacing.sm,
    paddingVertical: spacing.sm,
    borderBottomWidth: 1,
    borderBottomColor: colors.gridline,
  },
  iconWrap: { width: 38, height: 38, borderRadius: radius.md, alignItems: 'center', justifyContent: 'center' },
  middle: { flex: 1, minWidth: 0 },
  title: { fontFamily: fonts.bodySemibold, fontSize: 14, color: colors.textPrimary },
  subtitle: { fontFamily: fonts.body, fontSize: 12, color: colors.muted, marginTop: 2 },
  metaRow: { flexDirection: 'row', flexWrap: 'wrap', alignItems: 'center', columnGap: spacing.sm, rowGap: 2, marginTop: 4 },
  meta: { flexDirection: 'row', alignItems: 'center', gap: 3, maxWidth: '100%' },
  metaText: { fontFamily: fonts.bodyMedium, fontSize: 11, color: colors.textSecondary },
  amountCol: { alignItems: 'flex-end' },
  amount: { fontFamily: fonts.displaySemibold, fontSize: 14, fontVariant: ['tabular-nums'] },
  time: { fontFamily: fonts.body, fontSize: 11, color: colors.muted, marginTop: 2, fontVariant: ['tabular-nums'] },
  deleteButton: { width: 32, height: 32, alignItems: 'center', justifyContent: 'center' },
});
