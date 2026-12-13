// Préstamos: lista con filtro por estado (PLAN 9.3 #4). Muestra saldo, próxima
// cuota y días de atraso; entra a la ficha del préstamo.
import { useRouter } from 'expo-router';
import React, { useState } from 'react';
import { ActivityIndicator, Pressable, StyleSheet, Text, View } from 'react-native';
import { colors, fonts, spacing } from '../../ui/theme';
import { Card, EmptyState, Pill, PrimaryButton, Screen, SecondaryButton } from '../../ui/ui';
import { listLoans } from '../api/loans';
import { Chips } from '../components/Chips';
import { ErrorText } from '../components/Field';
import { formatDate } from '../format/dates';
import { formatMoney } from '../format/money';
import { useActiveOrg } from '../hooks/useActiveOrg';
import { useLoad } from '../hooks/useLoad';
import { LOAN_CREATE_ROLES, LOAN_STATUS_LABELS, LoanStatus, LoanSummary } from '../types';

type Filter = LoanStatus | 'all';

export const LOAN_STATUS_COLORS: Record<LoanStatus, { bg: string; fg: string }> = {
  draft: { bg: colors.gridline, fg: colors.textSecondary },
  pending_approval: { bg: colors.warningSoft, fg: colors.warning },
  approved: { bg: colors.goldSoft, fg: colors.gold },
  active: { bg: colors.goodSoft, fg: colors.good },
  paid_off: { bg: colors.primarySoft, fg: colors.primary },
  written_off: { bg: colors.criticalSoft, fg: colors.critical },
  cancelled: { bg: colors.gridline, fg: colors.muted },
};

export function LoansScreen() {
  const router = useRouter();
  const { org } = useActiveOrg();
  const [filter, setFilter] = useState<Filter>('all');
  const canCreate = !!org && LOAN_CREATE_ROLES.includes(org.role);

  const { data, loading, error, reload } = useLoad<LoanSummary[]>(
    async () => (org ? listLoans(org.id, filter === 'all' ? null : filter) : []),
    [org?.id, filter],
  );

  return (
    <Screen>
      <Chips<Filter>
        value={filter}
        onChange={setFilter}
        options={[
          { value: 'all', label: 'Todos' },
          { value: 'draft', label: 'Borradores' },
          { value: 'pending_approval', label: 'En revisión' },
          { value: 'approved', label: 'Aprobados' },
          { value: 'active', label: 'Activos' },
          { value: 'paid_off', label: 'Pagados' },
          { value: 'cancelled', label: 'Cancelados' },
        ]}
      />
      {canCreate && <PrimaryButton label="Nuevo préstamo" onPress={() => router.push('/creditos/prestamos/nuevo')} />}

      {loading ? (
        <ActivityIndicator color={colors.primary} style={{ marginVertical: spacing.lg }} />
      ) : error ? (
        <Card>
          <ErrorText>{error}</ErrorText>
          <SecondaryButton label="Reintentar" onPress={reload} />
        </Card>
      ) : !data || data.length === 0 ? (
        <EmptyState
          icon="cash-outline"
          message={filter === 'all' ? 'Todavía no hay préstamos. Crea el primero con "Nuevo préstamo".' : 'No hay préstamos con este estado.'}
        />
      ) : (
        <Card style={{ padding: 0 }}>
          {data.map((l, i) => {
            const c = LOAN_STATUS_COLORS[l.status];
            const label = l.status === 'cancelled' && l.cancel_kind === 'rejected' ? 'Rechazado' : LOAN_STATUS_LABELS[l.status];
            return (
              <Pressable
                key={l.id}
                onPress={() => router.push(`/creditos/prestamos/${l.id}` as never)}
                style={[styles.row, i > 0 && styles.rowBorder]}
                accessibilityRole="link"
                accessibilityLabel={`Abrir préstamo ${l.code}`}
              >
                <View style={{ flex: 1, gap: 2 }}>
                  <Text style={styles.name} numberOfLines={1}>
                    {l.code} · {l.client_name}
                  </Text>
                  <Text style={styles.meta} numberOfLines={1}>
                    {formatMoney(l.principal, org?.currency)} · {l.term_count} cuotas
                    {l.status === 'active' ? ` · saldo ${formatMoney(l.principal_outstanding, org?.currency)}` : ''}
                  </Text>
                  {l.status === 'active' && l.next_due_date ? (
                    <Text style={[styles.meta, l.days_past_due > 0 && { color: colors.critical }]} numberOfLines={1}>
                      {l.days_past_due > 0
                        ? `${l.days_past_due} días de atraso · ${l.installments_overdue} cuota${l.installments_overdue === 1 ? '' : 's'} vencida${l.installments_overdue === 1 ? '' : 's'}`
                        : `Próxima cuota ${formatDate(l.next_due_date)}`}
                    </Text>
                  ) : null}
                </View>
                <Pill label={label} color={c.bg} textColor={c.fg} />
              </Pressable>
            );
          })}
        </Card>
      )}
    </Screen>
  );
}

const styles = StyleSheet.create({
  row: { flexDirection: 'row', alignItems: 'center', gap: spacing.md, paddingHorizontal: spacing.lg, paddingVertical: spacing.md },
  rowBorder: { borderTopWidth: 1, borderColor: colors.gridline },
  name: { fontFamily: fonts.bodySemibold, fontSize: 14.5, color: colors.textPrimary },
  meta: { fontFamily: fonts.body, fontSize: 12, color: colors.muted },
});
