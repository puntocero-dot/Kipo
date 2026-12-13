// Entrada de Kipo Créditos: verificación en dos pasos, elegir organización o
// crear la primera. Requiere solo sesión (no un espacio familiar de Kipo).
import { useRouter } from 'expo-router';
import React, { useCallback, useState } from 'react';
import { ActivityIndicator, Pressable, StyleSheet, Text, View } from 'react-native';
import { colors, fonts, spacing } from '../../ui/theme';
import { Card, EmptyState, Pill, Screen, SecondaryButton, SectionTitle } from '../../ui/ui';
import { MIN_MFA_FACTORS } from '../api/mfa';
import { CreateOrganizationCard } from '../components/CreateOrganizationCard';
import { ErrorText, Muted } from '../components/Field';
import { MfaCard } from '../components/MfaCard';
import { cashPosition } from '../api/capital';
import { formatMoney } from '../format/money';
import { useLoad } from '../hooks/useLoad';
import { useOrgs } from '../state/orgStore';
import { MfaStatus, ROLE_LABELS } from '../types';

export function EntryScreen() {
  const router = useRouter();
  const { loading, error, organizations, activeOrg, selectOrg, clearActiveOrg, refresh } = useOrgs();
  const [mfaReady, setMfaReady] = useState(false);
  const [mfaKnown, setMfaKnown] = useState(false);
  // Caja disponible (cuenta 1100); si falla, la tarjeta simplemente no se muestra.
  const cash = useLoad(async () => (activeOrg ? cashPosition(activeOrg.id) : null), [activeOrg?.id]);

  const onMfaChange = useCallback((s: MfaStatus) => {
    setMfaKnown(true);
    setMfaReady(s.currentLevel === 'aal2' && s.verifiedFactors.length >= MIN_MFA_FACTORS);
  }, []);

  return (
    <Screen>
      <Muted>Préstamos, cobros y capital de socios.</Muted>

      {loading ? (
        <ActivityIndicator color={colors.primary} style={{ marginVertical: spacing.lg }} />
      ) : error ? (
        <Card>
          <ErrorText>{error}</ErrorText>
          <SecondaryButton label="Reintentar" onPress={refresh} />
        </Card>
      ) : activeOrg ? (
        <Card>
          <SectionTitle
            icon="business-outline"
            right={<Pill label={ROLE_LABELS[activeOrg.role]} color={colors.primarySoft} textColor={colors.primary} />}
          >
            {activeOrg.name}
          </SectionTitle>
          <Muted>
            {activeOrg.country} · {activeOrg.currency} · {activeOrg.timezone}
          </Muted>
          <Muted>
            Ya puedes llevar tus clientes, definir planes de pago, cargar las tasas máximas del BCR y simular préstamos (barra de abajo). También puedes registrar socios, aportes, gastos y ver la caja (Más). Préstamos y pagos se irán habilitando por etapas.
          </Muted>
          {cash.data?.balance ? (
            <Pressable onPress={() => router.push('/creditos/caja' as never)} accessibilityRole="link" accessibilityLabel="Caja disponible">
              <Muted>Caja disponible</Muted>
              <Text style={{ fontFamily: fonts.displaySemibold, fontSize: 24, color: colors.textPrimary }}>{formatMoney(cash.data.balance)}</Text>
            </Pressable>
          ) : null}
          <SecondaryButton label="Clientes" onPress={() => router.push('/creditos/clientes')} />
          <SecondaryButton label="Planes de pago y tasas máximas" onPress={() => router.push('/creditos/mas')} />
          {organizations.length > 1 && <SecondaryButton label="Cambiar de organización" onPress={clearActiveOrg} />}
        </Card>
      ) : organizations.length > 0 ? (
        <Card>
          <SectionTitle icon="business-outline">Elige una organización</SectionTitle>
          {organizations.map((o) => (
            <Pressable key={o.id} style={styles.orgRow} onPress={() => selectOrg(o.id)}>
              <View style={{ flex: 1 }}>
                <Text style={styles.orgName}>{o.name}</Text>
                <Text style={styles.orgMeta}>{ROLE_LABELS[o.role]}</Text>
              </View>
              <Text style={styles.orgOpen}>Abrir</Text>
            </Pressable>
          ))}
        </Card>
      ) : (
        <EmptyState icon="business-outline" message="Aún no perteneces a ninguna organización. Activa la verificación en dos pasos y crea la tuya." />
      )}

      <MfaCard onChange={onMfaChange} />

      {!loading && !error && !activeOrg && (
        <CreateOrganizationCard
          enabled={mfaReady}
          disabledReason={
            mfaKnown
              ? `Para crear una organización necesitas ${MIN_MFA_FACTORS} factores de verificación activos y la sesión verificada (arriba).`
              : 'Revisando tu verificación en dos pasos…'
          }
          onCreated={async (orgId) => {
            await refresh();
            selectOrg(orgId);
          }}
        />
      )}

      <Pressable onPress={() => router.replace('/')} accessibilityRole="link">
        <Text style={styles.back}>Volver a Kipo</Text>
      </Pressable>
    </Screen>
  );
}

const styles = StyleSheet.create({
  orgRow: {
    flexDirection: 'row',
    alignItems: 'center',
    paddingVertical: spacing.sm,
    borderTopWidth: 1,
    borderColor: colors.gridline,
  },
  orgName: { fontFamily: fonts.bodySemibold, fontSize: 14.5, color: colors.textPrimary },
  orgMeta: { fontFamily: fonts.body, fontSize: 12, color: colors.muted },
  orgOpen: { fontFamily: fonts.bodySemibold, fontSize: 13, color: colors.primary },
  back: { textAlign: 'center', color: colors.textSecondary, fontFamily: fonts.bodySemibold, fontSize: 13, marginTop: spacing.md },
});
