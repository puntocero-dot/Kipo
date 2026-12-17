import { Stack } from 'expo-router';
import React from 'react';
import { ActivityIndicator, Text, View } from 'react-native';
import { LendingNav } from '../../src/lending/components/LendingNav';
import { LendingProviders } from '../../src/lending/state/LendingProviders';
import { isSupabaseConfigured } from '../../src/platform/supabase';
import { useSession } from '../../src/platform/session';
import { AuthScreen } from '../../src/screens/AuthScreen';
import { colors, fonts } from '../../src/ui/theme';

// Kipo Créditos exige sesión pero NO un espacio familiar de Kipo: la puerta de
// espacio familiar vive en app/(kipo)/_layout.tsx, fuera de esta ruta. El
// login reutiliza la pantalla de acceso de Kipo (misma cuenta en ambos).
export default function CreditosLayout() {
  const { ready, session } = useSession();

  if (!isSupabaseConfigured) {
    return (
      <View style={{ flex: 1, alignItems: 'center', justifyContent: 'center', backgroundColor: colors.page, padding: 24 }}>
        <Text style={{ color: colors.textPrimary, fontFamily: fonts.bodySemibold, textAlign: 'center' }}>
          Kipo Créditos necesita conexión con Supabase (variables EXPO_PUBLIC_SUPABASE_URL y EXPO_PUBLIC_SUPABASE_ANON_KEY).
        </Text>
      </View>
    );
  }
  if (!ready) {
    return (
      <View style={{ flex: 1, alignItems: 'center', justifyContent: 'center', backgroundColor: colors.page }}>
        <ActivityIndicator color={colors.primary} />
      </View>
    );
  }
  if (!session) return <AuthScreen />;

  return (
    <LendingProviders>
      <View style={{ flex: 1 }}>
      <Stack
        screenOptions={{
          headerStyle: { backgroundColor: colors.page },
          headerShadowVisible: false,
          headerTintColor: colors.textPrimary,
          headerTitleStyle: { fontFamily: fonts.displaySemibold, fontSize: 17 },
          contentStyle: { backgroundColor: colors.page },
        }}
      >
        <Stack.Screen name="index" options={{ title: 'Kipo Créditos' }} />
        <Stack.Screen name="clientes/index" options={{ title: 'Clientes' }} />
        <Stack.Screen name="clientes/nuevo" options={{ title: 'Nuevo cliente' }} />
        <Stack.Screen name="clientes/editar" options={{ title: 'Editar cliente' }} />
        <Stack.Screen name="clientes/[id]" options={{ title: 'Cliente' }} />
        <Stack.Screen name="prestamos/index" options={{ title: 'Préstamos' }} />
        <Stack.Screen name="prestamos/nuevo" options={{ title: 'Nuevo préstamo' }} />
        <Stack.Screen name="prestamos/contrato" options={{ title: 'Plan de pagos' }} />
        <Stack.Screen name="prestamos/[id]" options={{ title: 'Préstamo' }} />
        <Stack.Screen name="prestamos/pago" options={{ title: 'Registrar pago' }} />
        <Stack.Screen name="prestamos/recibo" options={{ title: 'Recibo' }} />
        <Stack.Screen name="prestamos/estado" options={{ title: 'Estado de cuenta' }} />
        <Stack.Screen name="cobros" options={{ title: 'Cobros' }} />
        <Stack.Screen name="mora" options={{ title: 'Interés moratorio' }} />
        <Stack.Screen name="socios/index" options={{ title: 'Socios' }} />
        <Stack.Screen name="socios/nuevo" options={{ title: 'Nuevo socio' }} />
        <Stack.Screen name="socios/editar" options={{ title: 'Editar socio' }} />
        <Stack.Screen name="socios/[id]" options={{ title: 'Socio' }} />
        <Stack.Screen name="caja/index" options={{ title: 'Caja y gastos' }} />
        <Stack.Screen name="mas" options={{ title: 'Más' }} />
        <Stack.Screen name="planes/index" options={{ title: 'Planes de pago' }} />
        <Stack.Screen name="planes/form" options={{ title: 'Plan de pago' }} />
        <Stack.Screen name="tasas" options={{ title: 'Tasas máximas' }} />
        <Stack.Screen name="simulador" options={{ title: 'Simulador' }} />
      </Stack>
      <LendingNav />
      </View>
    </LendingProviders>
  );
}
