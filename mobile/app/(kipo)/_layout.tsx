import { Stack } from 'expo-router';
import React from 'react';
import { ActivityIndicator, View } from 'react-native';
import { KipoAccentProvider } from '../../src/domain/accentStore';
import { AuthProvider, useAuth } from '../../src/domain/authStore';
import { KipoProvider } from '../../src/domain/store';
import { SupabaseKipoProvider } from '../../src/domain/supabaseStore';
import { isSupabaseConfigured } from '../../src/platform/supabase';
import { AuthScreen } from '../../src/screens/AuthScreen';
import { WorkspaceGateScreen } from '../../src/screens/WorkspaceGateScreen';
import { colors, fonts } from '../../src/ui/theme';

function AppStack() {
  return (
    <Stack
      screenOptions={{
        headerStyle: { backgroundColor: colors.page },
        headerShadowVisible: false,
        headerTintColor: colors.textPrimary,
        headerTitleStyle: { fontFamily: fonts.displaySemibold, fontSize: 17 },
        contentStyle: { backgroundColor: colors.page },
      }}
    >
      <Stack.Screen name="(tabs)" options={{ headerShown: false }} />
      <Stack.Screen name="budgets" options={{ title: 'Categorías y presupuestos' }} />
      <Stack.Screen name="reminders" options={{ title: 'Recordatorios' }} />
      <Stack.Screen name="family" options={{ title: 'Familia y perfil' }} />
      <Stack.Screen name="accounts" options={{ title: 'Cuentas y ahorros' }} />
    </Stack>
  );
}

function LoadingScreen() {
  return (
    <View style={{ flex: 1, alignItems: 'center', justifyContent: 'center', backgroundColor: colors.page }}>
      <ActivityIndicator color={colors.primary} />
    </View>
  );
}

// Solo entra en juego cuando hay un proyecto de Supabase configurado (.env
// con EXPO_PUBLIC_SUPABASE_URL/ANON_KEY) — sin sesión, muestra el login; con
// sesión pero sin espacio de trabajo elegido, el selector/onboarding; recién
// con ambos, monta el store real y las pantallas de siempre. La sesión en sí
// la provee el layout raíz (src/platform/session.tsx).
function RemoteGate() {
  const { ready, session, activeFamilyId, activeMembership } = useAuth();

  if (!ready) return <LoadingScreen />;
  if (!session) return <AuthScreen />;
  if (!activeFamilyId || !activeMembership) return <WorkspaceGateScreen />;

  return (
    <SupabaseKipoProvider familyId={activeFamilyId} membershipId={activeMembership.membershipId}>
      <KipoAccentProvider>
        <AppStack />
      </KipoAccentProvider>
    </SupabaseKipoProvider>
  );
}

// Grupo de rutas de Kipo: aquí vive la puerta de espacio familiar. Las rutas
// de Kipo Créditos (/creditos) quedan fuera de este grupo y solo exigen sesión.
export default function KipoLayout() {
  return isSupabaseConfigured ? (
    <AuthProvider>
      <RemoteGate />
    </AuthProvider>
  ) : (
    <KipoProvider>
      <KipoAccentProvider>
        <AppStack />
      </KipoAccentProvider>
    </KipoProvider>
  );
}
