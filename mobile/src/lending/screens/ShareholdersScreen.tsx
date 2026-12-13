// Socios: lista con capital y participación. Registrar socio (owner/admin).
import { useRouter } from 'expo-router';
import React from 'react';
import { ActivityIndicator, Pressable, StyleSheet, Text, View } from 'react-native';
import { colors, fonts, spacing } from '../../ui/theme';
import { Card, EmptyState, Pill, PrimaryButton, Screen, SecondaryButton } from '../../ui/ui';
import { listShareholders } from '../api/capital';
import { ErrorText, Muted } from '../components/Field';
import { formatMoney } from '../format/money';
import { formatPct } from '../format/pct';
import { useActiveOrg } from '../hooks/useActiveOrg';
import { useLoad } from '../hooks/useLoad';
import type { Shareholder } from '../types';

export function ShareholdersScreen() {
  const router = useRouter();
  const { org, canManageCapital, canReadCapital } = useActiveOrg();
  const { data, loading, error, reload } = useLoad<Shareholder[]>(async () => (org && canReadCapital ? listShareholders(org.id) : []), [org?.id, canReadCapital]);

  if (org && !canReadCapital) {
    return (
      <Screen>
        <EmptyState icon="lock-closed-outline" message="Tu rol no tiene acceso a los socios y su capital." />
      </Screen>
    );
  }

  const list = data ?? [];
  // Suma de capital con enteros en centavos (BigInt) para no usar Number con dinero.
  const total = sumMoney(list.map((s) => s.capital_balance));

  return (
    <Screen>
      <Card>
        <Muted>Capital total de los socios</Muted>
        <Text style={styles.big} accessibilityLabel="Capital total">{formatMoney(total)}</Text>
        <Muted>{list.length} {list.length === 1 ? 'socio' : 'socios'}</Muted>
      </Card>
      {canManageCapital && <PrimaryButton label="Registrar socio" onPress={() => router.push('/creditos/socios/nuevo' as never)} />}
      {loading ? (
        <ActivityIndicator color={colors.primary} style={{ marginVertical: spacing.lg }} />
      ) : error ? (
        <Card>
          <ErrorText>{error}</ErrorText>
          <SecondaryButton label="Reintentar" onPress={reload} />
        </Card>
      ) : list.length === 0 ? (
        <EmptyState icon="people-outline" message="Aún no hay socios. Registra al primero para poder anotar sus aportes." />
      ) : (
        <Card style={{ padding: 0 }}>
          {list.map((s, i) => (
            <Pressable
              key={s.id}
              onPress={() => router.push({ pathname: '/creditos/socios/[id]', params: { id: s.id } } as never)}
              style={[styles.row, i > 0 && styles.border]}
              accessibilityRole="link"
              accessibilityLabel={`Socio ${s.full_name}`}
            >
              <View style={{ flex: 1 }}>
                <Text style={styles.name}>{s.full_name}</Text>
                <Text style={styles.sub}>
                  {s.code} · {formatPct(s.share_pct)} del capital
                </Text>
              </View>
              <View style={{ alignItems: 'flex-end', gap: 4 }}>
                <Text style={styles.amount}>{formatMoney(s.capital_balance)}</Text>
                {s.status === 'inactive' && <Pill label="Inactivo" color={colors.gridline} textColor={colors.muted} />}
              </View>
            </Pressable>
          ))}
        </Card>
      )}
    </Screen>
  );
}

// Suma exacta de montos en texto (2 decimales) vía BigInt de centavos.
export function sumMoney(values: string[]): string {
  let cents = 0n;
  for (const v of values) {
    const m = /^(-)?(\d+)(?:\.(\d+))?$/.exec((v ?? '').trim());
    if (!m) continue;
    const c = BigInt(m[2]) * 100n + BigInt(((m[3] ?? '') + '00').slice(0, 2));
    cents += m[1] ? -c : c;
  }
  const neg = cents < 0n;
  const abs = neg ? -cents : cents;
  return `${neg ? '-' : ''}${abs / 100n}.${String(abs % 100n).padStart(2, '0')}`;
}

const styles = StyleSheet.create({
  big: { fontFamily: fonts.displaySemibold, fontSize: 28, color: colors.textPrimary },
  row: { flexDirection: 'row', alignItems: 'center', gap: spacing.md, paddingHorizontal: spacing.lg, paddingVertical: spacing.md },
  border: { borderTopWidth: 1, borderColor: colors.gridline },
  name: { fontFamily: fonts.bodySemibold, fontSize: 14.5, color: colors.textPrimary },
  sub: { fontFamily: fonts.body, fontSize: 12, color: colors.muted },
  amount: { fontFamily: fonts.bodySemibold, fontSize: 14.5, color: colors.textPrimary },
});
