import { Ionicons } from '@expo/vector-icons';
import { LinearGradient } from 'expo-linear-gradient';
import { useRouter } from 'expo-router';
import React, { useMemo, useState } from 'react';
import { Pressable, ScrollView, StyleSheet, Text, View } from 'react-native';
import { BudgetBarRow } from '../../../src/components/BudgetBarRow';
import { DonutChart } from '../../../src/components/DonutChart';
import { MonthlyTrendChart } from '../../../src/components/MonthlyTrendChart';
import { SelectField } from '../../../src/components/SelectField';
import { TabScreenGuard } from '../../../src/components/TabScreenGuard';
import { TransactionDetailSheet } from '../../../src/components/TransactionDetailSheet';
import { TransactionRow } from '../../../src/components/TransactionRow';
import { Card, EmptyState, Screen, SectionTitle } from '../../../src/components/ui';
import { useAccentColor } from '../../../src/domain/accentStore';
import { useAuth } from '../../../src/domain/authStore';
import { isSupabaseConfigured } from '../../../src/lib/supabase';
import { computeRewardsSummary } from '../../../src/domain/rewards';
import {
  availableMonths,
  availableYears,
  computeBudgetUsage,
  computeMacroDistribution,
  computeMonthlyTrend,
  computeMonthSummary,
  computeUpcomingReminders,
  daysUntil,
  formatShortDate,
  monthKey,
} from '../../../src/domain/selectors';
import { useKipo } from '../../../src/domain/store';
import { colors, fonts, radius, shadow, spacing } from '../../../src/theme';

const MONTH_NAMES = [
  'enero', 'febrero', 'marzo', 'abril', 'mayo', 'junio', 'julio', 'agosto', 'septiembre', 'octubre', 'noviembre', 'diciembre',
];

const STATUS_RANK = { over: 2, warning: 1, ok: 0 } as const;

export default function DashboardScreen() {
  const router = useRouter();
  const { state } = useKipo();
  const accent = useAccentColor();
  // Congelado al montar (no `new Date()` en cada render) — necesario para
  // que sirva de dependencia estable de los useMemo de abajo; en la práctica
  // el Dashboard no se queda montado en pantalla cruzando la medianoche.
  const now = useMemo(() => new Date(), []);

  // Qué mes se muestra en el balance/presupuestos/dona/últimos movimientos —
  // por defecto el actual. "Evolución mensual" y "Próximos pagos" son vistas
  // de tendencia/futuro y siempre usan `now` real, sin importar este filtro.
  const [monthKeySel, setMonthKeySel] = useState(() => monthKey(now.toISOString()));
  const months = useMemo(() => availableMonths(state.transactions), [state.transactions]);
  const years = useMemo(() => availableYears(state.transactions), [state.transactions]);
  // La clave es "2026-09" (un mes) o "2026" (todo el año).
  const wholeYear = !monthKeySel.includes('-');
  const selectedDate = useMemo(() => {
    const [year, month] = monthKeySel.split('-').map(Number);
    return new Date(year, (month || 1) - 1, 1);
  }, [monthKeySel]);

  // Antes se recalculaban en cada render (incluido cada tecla escrita en
  // cualquier formulario de esta pantalla) — con useMemo solo se recalculan
  // cuando de verdad cambian las transacciones/presupuestos/mes elegido.
  const summary = useMemo(() => computeMonthSummary(state.transactions, selectedDate, wholeYear), [state.transactions, selectedDate, wholeYear]);
  const macro = useMemo(() => computeMacroDistribution(state.transactions, selectedDate, wholeYear), [state.transactions, selectedDate, wholeYear]);
  const trend = useMemo(() => computeMonthlyTrend(state.transactions, 6, now), [state.transactions, now]);
  const budgetUsage = useMemo(
    () => computeBudgetUsage(state.budgets, state.transactions, selectedDate, wholeYear),
    [state.budgets, state.transactions, selectedDate, wholeYear],
  );
  const topBudgets = useMemo(
    () => [...budgetUsage].sort((a, b) => STATUS_RANK[b.status] - STATUS_RANK[a.status] || b.pct - a.pct).slice(0, 4),
    [budgetUsage],
  );
  const upcoming = useMemo(() => computeUpcomingReminders(state.reminders, 7, now), [state.reminders, now]);
  const latest = useMemo(
    () =>
      [...state.transactions]
        .filter((t) => monthKey(t.occurredAt).startsWith(monthKeySel))
        .sort((a, b) => new Date(b.occurredAt).getTime() - new Date(a.occurredAt).getTime())
        .slice(0, 6),
    [state.transactions, monthKeySel],
  );

  const accountsById = useMemo(() => new Map(state.accounts.map((a) => [a.id, a])), [state.accounts]);
  const remindersById = useMemo(() => new Map(state.reminders.map((r) => [r.id, r])), [state.reminders]);
  const [detailTxId, setDetailTxId] = useState<string | null>(null);
  const rewards = useMemo(
    () => computeRewardsSummary(state.accounts, state.transactions, (t) => monthKey(t.occurredAt).startsWith(monthKeySel)),
    [state.accounts, state.transactions, monthKeySel],
  );
  const hasCreditCard = state.accounts.some((a) => a.type === 'credito');

  const auth = isSupabaseConfigured ? useAuth() : null;
  const memberName = (id: string) => state.members.find((m) => m.id === id)?.name;
  const usedPct = summary.income > 0 ? Math.min(summary.expenses / summary.income, 1) : 0;

  return (
    <TabScreenGuard>
      <Screen fabClearance={72}>
        <View>
          <Text style={styles.greeting}>{state.familyName}</Text>
          {auth && auth.memberships.length > 1 && (
            <SelectField
              style={{ marginTop: spacing.sm }}
              label="Espacio"
              value={auth.activeFamilyId}
              onChange={(id) => id && auth.selectFamily(id)}
              options={auth.memberships.map((m) => ({ value: m.familyId as string | null, label: m.familyName }))}
            />
          )}
          <Text style={styles.monthLabel}>{wholeYear ? `Balance de ${selectedDate.getFullYear()}` : `Balance de ${MONTH_NAMES[selectedDate.getMonth()]}`}</Text>
        </View>

        <SelectField
          label="Período"
          value={monthKeySel}
          onChange={setMonthKeySel}
          options={[
            { header: 'Año completo' },
            ...years.map((y) => ({ value: y.key, label: y.label })),
            { header: 'Mes' },
            ...months.map((m) => ({ value: m.key, label: m.label })),
          ]}
        />

        <LinearGradient
          colors={[accent, colors.primaryDeep]}
          start={{ x: 0, y: 0 }}
          end={{ x: 1, y: 1 }}
          style={styles.heroCard}
        >
          <View style={styles.balanceRow}>
            <View>
              <Text style={styles.balanceLabel}>Ingresos</Text>
              <Text style={styles.balanceValue}>${summary.income.toFixed(0)}</Text>
            </View>
            <View>
              <Text style={styles.balanceLabel}>Gastos</Text>
              <Text style={styles.balanceValue}>${summary.expenses.toFixed(0)}</Text>
            </View>
            <View>
              <Text style={styles.balanceLabel}>Balance</Text>
              <Text style={styles.balanceValueStrong}>${summary.balance.toFixed(0)}</Text>
            </View>
          </View>
          <View style={styles.track}>
            <View style={[styles.fill, { width: `${usedPct * 100}%` }]} />
          </View>
          <Text style={styles.trackCaption}>{(usedPct * 100).toFixed(0)}% de tus ingresos ya se gastó {wholeYear ? 'este año' : 'este mes'}</Text>
        </LinearGradient>

        <Card>
          <SectionTitle
            icon="wallet-outline"
            right={
              <Pressable style={styles.linkRow} onPress={() => router.push('/budgets')}>
                <Text style={styles.link}>Ver todos</Text>
                <Ionicons name="chevron-forward" size={14} color={colors.primary} />
              </Pressable>
            }
          >
            Presupuestos
          </SectionTitle>
          {topBudgets.length === 0 ? (
            <EmptyState icon="wallet-outline" message="Aún no has definido presupuestos." />
          ) : (
            topBudgets.map((b) => <BudgetBarRow key={b.id} budget={b} />)
          )}
        </Card>

        <Card>
          <SectionTitle icon="trending-up-outline">Evolución mensual</SectionTitle>
          <MonthlyTrendChart points={trend} />
        </Card>

        <Card>
          <SectionTitle icon="pie-chart-outline">Distribución de gastos</SectionTitle>
          <DonutChart
            slices={macro.map((m) => ({ key: m.key, label: m.label, amount: m.amount, pct: m.pct, color: m.color }))}
            centerLabel="gastado"
            centerValue={`$${summary.expenses.toFixed(0)}`}
          />
        </Card>

        <Card>
          <SectionTitle icon="alarm-outline">Próximos pagos (7 días)</SectionTitle>
          {upcoming.length === 0 ? (
            <EmptyState icon="checkmark-circle-outline" message="No tienes pagos fijos venciendo esta semana." />
          ) : (
            upcoming.map((r) => {
              const d = daysUntil(r.nextDueDate, now);
              const urgent = d <= 2;
              return (
                <View key={r.id} style={styles.reminderRow}>
                  <View style={[styles.reminderDot, urgent && { backgroundColor: colors.critical }]} />
                  <Text style={styles.reminderName}>{r.name}</Text>
                  <Text style={[styles.reminderDue, urgent && { color: colors.critical }]}>
                    {d < 0 ? `Vencido (${formatShortDate(r.nextDueDate)})` : d === 0 ? 'Vence hoy' : `${formatShortDate(r.nextDueDate)} · en ${d} día${d === 1 ? '' : 's'}`}
                    {r.amount ? ` · $${r.amount}` : ''}
                  </Text>
                </View>
              );
            })
          )}
        </Card>

        <Card>
          <SectionTitle
            icon="time-outline"
            right={
              <Pressable style={styles.linkRow} onPress={() => router.push('/history')}>
                <Text style={styles.link}>Ver todo</Text>
                <Ionicons name="chevron-forward" size={14} color={colors.primary} />
              </Pressable>
            }
          >
            Últimos movimientos
          </SectionTitle>
          {latest.length === 0 ? (
            <EmptyState icon="document-text-outline" message="Aún no hay movimientos registrados." />
          ) : (
            latest.map((t) => (
              <TransactionRow
                key={t.id}
                transaction={t}
                memberName={memberName(t.userId)}
                account={t.accountId ? accountsById.get(t.accountId) : null}
                reminder={t.reminderId ? remindersById.get(t.reminderId) : null}
                onPress={() => setDetailTxId(t.id)}
              />
            ))
          )}
        </Card>

        {(rewards.cards.length > 0 || hasCreditCard) && (
          <Card>
            <SectionTitle
              icon="sparkles-outline"
              right={
                <Pressable style={styles.linkRow} onPress={() => router.push('/accounts')}>
                  <Text style={styles.link}>Tarjetas</Text>
                  <Ionicons name="chevron-forward" size={14} color={colors.primary} />
                </Pressable>
              }
            >
              Recompensas {wholeYear ? `de ${selectedDate.getFullYear()}` : 'del mes'}
            </SectionTitle>
            {rewards.cards.length === 0 ? (
              <EmptyState icon="sparkles-outline" message="Configura el cashback o los puntos de tus tarjetas de crédito para ver cuánto te devuelven." />
            ) : (
              <>
                {rewards.cards.map((line) => (
                  <View key={line.account.id} style={styles.rewardRow}>
                    <Text style={styles.reminderName} numberOfLines={1}>{line.account.name}</Text>
                    <Text style={styles.rewardValue}>
                      {line.account.rewardType === 'cashback' || line.points === 0
                        ? `+$${line.dollars.toFixed(2)}`
                        : `+${Math.round(line.points).toLocaleString('es')} ${line.account.rewardType === 'millas' ? 'millas' : 'pts'}${line.dollars > 0 ? ` (~$${line.dollars.toFixed(2)})` : ''}`}
                    </Text>
                  </View>
                ))}
                {rewards.missedDollars >= 0.01 && rewards.bestCard && (
                  <Text style={styles.rewardHint}>
                    Pagaste ${rewards.nonRewardSpend.toFixed(0)} con efectivo/débito: con {rewards.bestCard.name} habrías ganado hasta ~${rewards.missedDollars.toFixed(2)} más.
                  </Text>
                )}
              </>
            )}
            {rewards.unknownMethodCount > 0 && (
              <Text style={styles.rewardHint}>
                {rewards.unknownMethodCount} gasto{rewards.unknownMethodCount === 1 ? '' : 's'} sin método de pago — tócalos en "Últimos movimientos" para indicar con qué pagaste.
              </Text>
            )}
          </Card>
        )}
        <TransactionDetailSheet transactionId={detailTxId} onClose={() => setDetailTxId(null)} />
      </Screen>
    </TabScreenGuard>
  );
}

const styles = StyleSheet.create({
  greeting: { fontFamily: fonts.display, fontSize: 24, color: colors.textPrimary },
  monthLabel: { fontFamily: fonts.body, fontSize: 13, color: colors.muted, marginTop: 2, textTransform: 'capitalize' },
  chipsRow: { flexDirection: 'row', flexWrap: 'wrap', gap: spacing.xs },
  chipsScroll: { flexDirection: 'row', gap: spacing.xs, paddingRight: spacing.lg },
  chip: { paddingHorizontal: spacing.sm, paddingVertical: 7, borderRadius: radius.pill, backgroundColor: colors.card, borderWidth: 1, borderColor: colors.border },
  chipActive: { backgroundColor: colors.primary, borderColor: colors.primary },
  chipText: { fontFamily: fonts.bodyMedium, fontSize: 12, color: colors.textSecondary },
  chipTextActive: { color: '#fff', fontFamily: fonts.bodyBold },
  heroCard: {
    borderRadius: radius.xl,
    padding: spacing.lg,
    ...shadow.raised,
  },
  balanceRow: { flexDirection: 'row', justifyContent: 'space-between' },
  balanceLabel: { fontFamily: fonts.bodyMedium, fontSize: 12, color: 'rgba(255,255,255,0.75)' },
  balanceValue: { fontFamily: fonts.displaySemibold, fontSize: 19, color: '#fff', marginTop: 2 },
  balanceValueStrong: { fontFamily: fonts.displayBlack, fontSize: 19, color: '#fff', marginTop: 2 },
  track: { height: 8, borderRadius: radius.pill, backgroundColor: 'rgba(255,255,255,0.22)', overflow: 'hidden', marginTop: spacing.md },
  fill: { height: '100%', backgroundColor: colors.gold, borderRadius: radius.pill },
  trackCaption: { fontFamily: fonts.body, fontSize: 11, color: 'rgba(255,255,255,0.8)', marginTop: 6 },
  reminderRow: { flexDirection: 'row', alignItems: 'center', gap: spacing.xs, paddingVertical: 7 },
  reminderDot: { width: 6, height: 6, borderRadius: 3, backgroundColor: colors.gold },
  reminderName: { flex: 1, fontFamily: fonts.bodySemibold, fontSize: 14, color: colors.textPrimary },
  reminderDue: { fontFamily: fonts.bodyMedium, fontSize: 13, color: colors.textSecondary },
  rewardRow: { flexDirection: 'row', alignItems: 'center', gap: spacing.xs, paddingVertical: 6 },
  rewardValue: { fontFamily: fonts.displaySemibold, fontSize: 14, color: colors.gold, fontVariant: ['tabular-nums'] },
  rewardHint: { fontFamily: fonts.body, fontSize: 12, color: colors.textSecondary, marginTop: spacing.xs },
  linkRow: { flexDirection: 'row', alignItems: 'center', gap: 2 },
  link: { color: colors.primary, fontFamily: fonts.bodySemibold, fontSize: 13 },
});
