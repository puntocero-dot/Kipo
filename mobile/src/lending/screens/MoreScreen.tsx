// "Más": accesos a las secciones de configuración y herramientas.
import { Ionicons } from '@expo/vector-icons';
import { useRouter } from 'expo-router';
import React from 'react';
import { Pressable, StyleSheet, Text, View } from 'react-native';
import { colors, fonts, spacing } from '../../ui/theme';
import { Card, Screen } from '../../ui/ui';
import { useActiveOrg } from '../hooks/useActiveOrg';

interface Item {
  icon: keyof typeof Ionicons.glyphMap;
  label: string;
  description: string;
  href: string;
}

export function MoreScreen() {
  const router = useRouter();
  const { canSimulate } = useActiveOrg();
  const items: Item[] = [
    { icon: 'calendar-outline', label: 'Planes de pago', description: 'Método, frecuencia, tasa, comisión y mora', href: '/creditos/planes' },
    { icon: 'shield-checkmark-outline', label: 'Tasas máximas', description: 'Topes legales del BCR por segmento', href: '/creditos/tasas' },
    ...(canSimulate
      ? [{ icon: 'calculator-outline', label: 'Simulador', description: 'Tabla de pagos, cuota, total y TEA', href: '/creditos/simulador' } as Item]
      : []),
    { icon: 'arrow-back-circle-outline', label: 'Volver a Kipo', description: 'Regresar a tus finanzas familiares', href: '/' },
  ];
  return (
    <Screen>
      <Card style={{ padding: 0 }}>
        {items.map((it, i) => (
          <Pressable
            key={it.href}
            onPress={() => router.push(it.href as never)}
            style={[styles.row, i > 0 && styles.border]}
            accessibilityRole="link"
            accessibilityLabel={it.label}
          >
            <Ionicons name={it.icon} size={22} color={colors.primary} />
            <View style={{ flex: 1 }}>
              <Text style={styles.label}>{it.label}</Text>
              <Text style={styles.desc}>{it.description}</Text>
            </View>
            <Ionicons name="chevron-forward" size={16} color={colors.muted} />
          </Pressable>
        ))}
      </Card>
    </Screen>
  );
}

const styles = StyleSheet.create({
  row: { flexDirection: 'row', alignItems: 'center', gap: spacing.md, paddingHorizontal: spacing.lg, paddingVertical: spacing.md },
  border: { borderTopWidth: 1, borderColor: colors.gridline },
  label: { fontFamily: fonts.bodySemibold, fontSize: 14.5, color: colors.textPrimary },
  desc: { fontFamily: fonts.body, fontSize: 12, color: colors.muted },
});
