import { Stack } from 'expo-router';
import React from 'react';
import { ActivityIndicator, Text, View } from 'react-native';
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
      </Stack>
    </LendingProviders>
  );
}
