// Barra inferior propia de Créditos (PLAN 9.2). Solo las secciones que existen
// en esta etapa: Inicio, Clientes, Cobros, Préstamos y Más (planes, tasas máximas, simulador).
import { Ionicons } from '@expo/vector-icons';
import { usePathname, useRouter } from 'expo-router';
import React from 'react';
import { Pressable, StyleSheet, Text, View } from 'react-native';
import { colors, fonts, glass, spacing } from '../../ui/theme';
import { useOrgs } from '../state/orgStore';

const TABS: { key: string; label: string; href: string; icon: keyof typeof Ionicons.glyphMap; match: (p: string) => boolean }[] = [
  { key: 'home', label: 'Inicio', href: '/creditos', icon: 'home-outline', match: (p) => p === '/creditos' || p === '/creditos/' },
  { key: 'clients', label: 'Clientes', href: '/creditos/clientes', icon: 'people-outline', match: (p) => p.startsWith('/creditos/clientes') },
  { key: 'collections', label: 'Cobros', href: '/creditos/cobros', icon: 'wallet-outline', match: (p) => p.startsWith('/creditos/cobros') },
  { key: 'loans', label: 'Préstamos', href: '/creditos/prestamos', icon: 'cash-outline', match: (p) => p.startsWith('/creditos/prestamos') },
  {
    key: 'more',
    label: 'Más',
    href: '/creditos/mas',
    icon: 'ellipsis-horizontal-circle-outline',
    match: (p) => /^\/creditos\/(mas|planes|tasas|simulador|socios|caja|mora)/.test(p),
  },
];

export function LendingNav() {
  const router = useRouter();
  const pathname = usePathname();
  const { activeOrg } = useOrgs();
  if (!activeOrg) return null;

  return (
    <View style={styles.bar} accessibilityRole="tablist">
      {TABS.map((t) => {
        const active = t.match(pathname);
        return (
          <Pressable
            key={t.key}
            style={styles.tab}
            onPress={() => router.replace(t.href as never)}
            accessibilityRole="tab"
            accessibilityLabel={t.label}
            accessibilityState={{ selected: active }}
          >
            <Ionicons name={t.icon} size={22} color={active ? colors.primary : colors.muted} />
            <Text style={[styles.label, active && styles.labelActive]}>{t.label}</Text>
          </Pressable>
        );
      })}
    </View>
  );
}

const styles = StyleSheet.create({
  bar: {
    flexDirection: 'row',
    backgroundColor: glass.tabBarBg,
    borderTopWidth: 1,
    borderTopColor: colors.gridline,
    paddingBottom: spacing.sm,
    paddingTop: spacing.xs,
  },
  tab: { flex: 1, alignItems: 'center', justifyContent: 'center', paddingVertical: 6, gap: 2 },
  label: { fontFamily: fonts.bodySemibold, fontSize: 11, color: colors.muted },
  labelActive: { color: colors.primary },
});
