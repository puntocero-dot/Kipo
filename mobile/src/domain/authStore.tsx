// Autenticación real + selección de "espacio de trabajo" (familia). Solo
// tiene efecto cuando hay un proyecto de Supabase configurado — en modo
// local (Nivel 1 de docs/TESTING_ENVIRONMENT.md) `ready` es true de
// inmediato y no hay sesión que gestionar.
//
// Una misma persona (auth.users) puede pertenecer a varios espacios
// (`memberships`) — su familia, y aparte sus finanzas personales, o un
// segundo negocio — ver supabase/migrations/0003_multi_workspace_and_rls.sql.
// `activeFamilyId` es cuál de esos espacios se está viendo ahora mismo.
import AsyncStorage from '@react-native-async-storage/async-storage';
import type { Session } from '@supabase/supabase-js';
import React, { createContext, useCallback, useContext, useEffect, useMemo, useState } from 'react';
import { isSupabaseConfigured, supabase } from '../platform/supabase';
import { useSession } from '../platform/session';

const ACTIVE_FAMILY_KEY = 'kipo:active-family-id';

export interface Membership {
  membershipId: string; // users.id — fila de membresía, no la identidad global
  familyId: string;
  familyName: string;
  role: 'admin' | 'member' | 'child';
}

interface AuthContextValue {
  ready: boolean;
  session: Session | null;
  memberships: Membership[];
  loadingMemberships: boolean;
  activeFamilyId: string | null;
  activeMembership: Membership | null;
  signUp: (email: string, password: string, termsAccepted: boolean) => Promise<string | null>;
  signIn: (email: string, password: string) => Promise<string | null>;
  signOut: () => Promise<void>;
  createFamily: (name: string) => Promise<string | null>;
  joinFamily: (code: string, memberName: string) => Promise<string | null>;
  selectFamily: (familyId: string) => void;
  deleteFamily: (familyId: string) => Promise<string | null>;
  clearActiveFamily: () => void;
  // Vuelve a leer memberships (nombre de familia, rol) — útil después de
  // renombrar la familia, para que el nombre cacheado aquí (usado en
  // more.tsx) no quede obsoleto.
  refreshMemberships: () => Promise<void>;
}

const AuthContext = createContext<AuthContextValue | null>(null);

export function AuthProvider({ children }: { children: React.ReactNode }) {
  // La sesión de auth vive en src/platform/session.tsx; aquí solo se le suman
  // las membresías de familia de Kipo.
  const { ready, session, signUp, signIn, signOut: signOutSession } = useSession();
  const [memberships, setMemberships] = useState<Membership[]>([]);
  const [loadingMembershipsState, setLoadingMemberships] = useState(false);
  // Id del usuario cuyas membresías ya se consultaron — evita un render
  // intermedio con sesión pero sin membresías (que mostraría el selector de
  // espacio por un instante antes de que empiece la carga).
  const [loadedUserId, setLoadedUserId] = useState<string | null>(null);
  const [activeFamilyId, setActiveFamilyIdState] = useState<string | null>(null);

  const userId = session?.user.id ?? null;

  const loadMemberships = useCallback(async (authUserId: string) => {
    setLoadingMemberships(true);
    const { data, error } = await supabase!
      .from('users')
      .select('id, family_id, role, families(name)')
      .eq('auth_user_id', authUserId);

    if (!error && data) {
      const list: Membership[] = data.map((row: any) => ({
        membershipId: row.id,
        familyId: row.family_id,
        role: row.role,
        familyName: row.families?.name ?? 'Espacio sin nombre',
      }));
      setMemberships(list);

      const stored = await AsyncStorage.getItem(ACTIVE_FAMILY_KEY);
      if (stored && list.some((m) => m.familyId === stored)) {
        setActiveFamilyIdState(stored);
      } else if (list.length === 1) {
        setActiveFamilyIdState(list[0].familyId);
        await AsyncStorage.setItem(ACTIVE_FAMILY_KEY, list[0].familyId);
      } else {
        setActiveFamilyIdState(null);
      }
    }
    setLoadedUserId(authUserId);
    setLoadingMemberships(false);
  }, []);

  useEffect(() => {
    if (userId) {
      loadMemberships(userId);
    } else {
      setMemberships([]);
      setActiveFamilyIdState(null);
      setLoadedUserId(null);
    }
  }, [userId, loadMemberships]);

  const signOut = useCallback(async () => {
    await signOutSession();
    await AsyncStorage.removeItem(ACTIVE_FAMILY_KEY);
  }, [signOutSession]);

  const selectFamily = useCallback((familyId: string) => {
    setActiveFamilyIdState(familyId);
    AsyncStorage.setItem(ACTIVE_FAMILY_KEY, familyId).catch(() => {});
  }, []);

  const clearActiveFamily = useCallback(() => {
    setActiveFamilyIdState(null);
    AsyncStorage.removeItem(ACTIVE_FAMILY_KEY).catch(() => {});
  }, []);

  const createFamily = useCallback(
    async (name: string) => {
      const { data, error } = await supabase!.rpc('create_family_and_join', { family_name: name, currency: 'USD' });
      if (error) return error.message;
      if (session) await loadMemberships(session.user.id);
      if (data) selectFamily(data as string);
      return null;
    },
    [session, loadMemberships, selectFamily],
  );

  const joinFamily = useCallback(
    async (code: string, memberName: string) => {
      const { data, error } = await supabase!.rpc('join_family_by_invite', { code, member_name: memberName });
      if (error) return error.message;
      if (session) await loadMemberships(session.user.id);
      if (data) selectFamily(data as string);
      return null;
    },
    [session, loadMemberships, selectFamily],
  );

  const deleteFamily = useCallback(
    async (familyId: string) => {
      const { error } = await supabase!.rpc('delete_family', { target_family_id: familyId });
      if (error) return error.message;
      if (activeFamilyId === familyId) clearActiveFamily();
      if (session) await loadMemberships(session.user.id);
      return null;
    },
    [session, loadMemberships, activeFamilyId, clearActiveFamily],
  );

  const loadingMemberships = loadingMembershipsState || (userId !== null && loadedUserId !== userId);
  const activeMembership = memberships.find((m) => m.familyId === activeFamilyId) ?? null;

  const refreshMemberships = useCallback(async () => {
    if (session) await loadMemberships(session.user.id);
  }, [session, loadMemberships]);

  const value = useMemo<AuthContextValue>(
    () => ({
      ready,
      session,
      memberships,
      loadingMemberships,
      activeFamilyId,
      activeMembership,
      signUp,
      signIn,
      signOut,
      createFamily,
      joinFamily,
      selectFamily,
      deleteFamily,
      clearActiveFamily,
      refreshMemberships,
    }),
    [
      ready,
      session,
      memberships,
      loadingMemberships,
      activeFamilyId,
      activeMembership,
      signUp,
      signIn,
      signOut,
      createFamily,
      joinFamily,
      selectFamily,
      deleteFamily,
      clearActiveFamily,
      refreshMemberships,
    ],
  );

  return <AuthContext.Provider value={value}>{children}</AuthContext.Provider>;
}

export function useAuth(): AuthContextValue {
  const ctx = useContext(AuthContext);
  if (!ctx) throw new Error('useAuth debe usarse dentro de <AuthProvider>');
  return ctx;
}
