// Cobros (PLAN 9.3): cuotas vencidas, que vencen hoy y que vencen en 7 días, con
// acceso directo a "Registrar pago". Solo muestra lo que calcula el servidor.
import { useRouter } from 'expo-router';
import React, { useState } from 'react';
import { ActivityIndicator, Pressable, StyleSheet, Text, View } from 'react-native';
import { colors, fonts, spacing } from '../../ui/theme';
import { Card, EmptyState, Pill, Screen, SecondaryButton } from '../../ui/ui';
import { listCollections } from '../api/payments';
import { Chips } from '../components/Chips';
import { ErrorText } from '../components/Field';
import { formatDate } from '../format/dates';
import { formatMoney } from '../format/money';
import { useActiveOrg } from '../hooks/useActiveOrg';
import { useLoad } from '../hooks/useLoad';
import { COLLECTION_BUCKET_LABELS, CollectionBucket, CollectionRow, PAYMENT_RECORD_ROLES } from '../types';

type Filter = CollectionBucket | 'all';

const BUCKET_COLORS: Record<CollectionBucket, { bg: string; fg: string }> = {
  overdue: { bg: colors.criticalSoft, fg: colors.critical },
  due_today: { bg: colors.warningSoft, fg: colors.warning },
  due_soon: { bg: colors.primarySoft, fg: colors.primary },
};

export function CollectionsScreen() {
  const router = useRouter();
  const { org } = useActiveOrg();
  const [filter, setFilter] = useState<Filter>('all');
  const canRecord = !!org && PAYMENT_RECORD_ROLES.includes(org.role);
  const { data, loading, error, reload } = useLoad<CollectionRow[]>(async () => (org ? listCollections(org.id) : []), [org?.id]);
  const currency = org?.currency ?? 'USD';

  const rows = (data ?? []).filter((r) => filter === 'all' || r.bucket === filter);
  const count = (b: CollectionBucket) => (data ?? []).filter((r) => r.bucket === b).length;

  return (
    <Screen>
      <Chips<Filter>
        value={filter}
        onChange={setFilter}
        options={[
          { value: 'all', label: `Todos (${(data ?? []).length})` },
          { value: 'overdue', label: `Vencidas (${count('overdue')})` },
          { value: 'due_today', label: `Hoy (${count('due_today')})` },
          { value: 'due_soon', label: `7 días (${count('due_soon')})` },
        ]}
      />
      {loading ? (
        <ActivityIndicator color={colors.primary} style={{ marginVertical: spacing.xl }} />
      ) : error ? (
        <Card>
          <ErrorText>{error}</ErrorText>
          <SecondaryButton label="Reintentar" onPress={reload} />
        </Card>
      ) : rows.length === 0 ? (
        <EmptyState icon="checkmark-done-outline" message="No hay cuotas por cobrar en este filtro." />
      ) : (
        rows.map((r) => {
          const c = BUCKET_COLORS[r.bucket];
          return (
            <Card key={r.installment_id}>
              <Pressable
                onPress={() => router.push(`/creditos/prestamos/${r.loan_id}` as never)}
                accessibilityRole="link"
                accessibilityLabel={`${r.client_name} ${r.loan_code}`}
              >
                <View style={styles.head}>
                  <Text style={styles.name}>{r.client_name}</Text>
                  <Pill label={COLLECTION_BUCKET_LABELS[r.bucket]} color={c.bg} textColor={c.fg} />
                </View>
                <Text style={styles.sub}>
                  {r.loan_code} · cuota {r.number} · {formatDate(r.due_date)}
                  {r.days_past_due > 0 ? ` · ${r.days_past_due} día${r.days_past_due === 1 ? '' : 's'} de atraso` : r.days_until_due > 0 ? ` · en ${r.days_until_due} días` : ''}
                </Text>
                <Text style={styles.amount}>{formatMoney(r.balance_due, currency)}</Text>
                {r.client_phone ? <Text style={styles.sub}>{r.client_phone}</Text> : null}
              </Pressable>
              {canRecord && (
                <SecondaryButton
                  label="Registrar pago"
                  onPress={() => router.push(`/creditos/prestamos/pago?id=${r.loan_id}&kind=installment` as never)}
                />
              )}
            </Card>
          );
        })
      )}
    </Screen>
  );
}

const styles = StyleSheet.create({
  head: { flexDirection: 'row', justifyContent: 'space-between', alignItems: 'center', gap: spacing.md },
  name: { flex: 1, fontFamily: fonts.bodySemibold, fontSize: 14.5, color: colors.textPrimary },
  sub: { fontFamily: fonts.body, fontSize: 12.5, color: colors.muted, marginTop: 2 },
  amount: { fontFamily: fonts.displaySemibold, fontSize: 18, color: colors.textPrimary, marginVertical: 4 },
});
