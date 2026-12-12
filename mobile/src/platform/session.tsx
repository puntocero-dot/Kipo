// Sesión de autenticación compartida (Kipo y Kipo Créditos). Solo sabe de
// auth.users: no conoce familias ni organizaciones. Cada módulo monta encima
// su propio contexto (memberships de Kipo en src/domain/authStore.tsx,
// organizaciones de Créditos en src/lending/state).
import type { Session } from '@supabase/supabase-js';
import React, { createContext, useCallback, useContext, useEffect, useMemo, useState } from 'react';
import { isSupabaseConfigured, supabase } from './supabase';

interface SessionContextValue {
  ready: boolean;
  session: Session | null;
  signUp: (email: string, password: string, termsAccepted: boolean) => Promise<string | null>;
  signIn: (email: string, password: string) => Promise<string | null>;
  // Cierra la sesión de Supabase. Los módulos que guardan estado propio lo
  // limpian por su cuenta antes de llamarla.
  signOut: () => Promise<void>;
}

const SessionContext = createContext<SessionContextValue | null>(null);

export function SessionProvider({ children }: { children: React.ReactNode }) {
  const [ready, setReady] = useState(!isSupabaseConfigured);
  const [session, setSession] = useState<Session | null>(null);

  useEffect(() => {
    if (!isSupabaseConfigured) return;

    supabase!.auth
      .getSession()
      .then(({ data }) => setSession(data.session))
      .catch(() => {
        // Proyecto mal configurado, sin red, etc. — mostramos el login de
        // todos modos en vez de dejar el spinner girando para siempre; el
        // propio intento de sign-in mostrará el error real.
      })
      .finally(() => setReady(true));

    const { data: sub } = supabase!.auth.onAuthStateChange((_event, newSession) => {
      setSession(newSession);
    });

    return () => sub.subscription.unsubscribe();
  }, []);

  const signUp = useCallback(async (email: string, password: string, termsAccepted: boolean) => {
    // La aceptación queda en los metadatos del usuario de auth (sin migración
    // extra) — un registro real de cuándo aceptó, no solo un checkbox que se
    // olvida en cuanto se envía el formulario.
    const { error } = await supabase!.auth.signUp({
      email,
      password,
      options: {
        data: { terms_accepted_at: termsAccepted ? new Date().toISOString() : null },
        // Sin esto, el correo de confirmación redirige al "Site URL" fijo del
        // dashboard de Supabase (por defecto localhost:3000, que no existe
        // fuera de este entorno de desarrollo) — con esto, siempre vuelve a
        // donde sea que la app esté corriendo de verdad. Requiere que esa URL
        // esté en la lista blanca de Redirect URLs del dashboard.
        emailRedirectTo: typeof window !== 'undefined' ? window.location.origin : undefined,
      },
    });
    return error?.message ?? null;
  }, []);

  const signIn = useCallback(async (email: string, password: string) => {
    const { error } = await supabase!.auth.signInWithPassword({ email, password });
    return error?.message ?? null;
  }, []);

  const signOut = useCallback(async () => {
    await supabase!.auth.signOut();
  }, []);

  const value = useMemo<SessionContextValue>(
    () => ({ ready, session, signUp, signIn, signOut }),
    [ready, session, signUp, signIn, signOut],
  );

  return <SessionContext.Provider value={value}>{children}</SessionContext.Provider>;
}

export function useSession(): SessionContextValue {
  const ctx = useContext(SessionContext);
  if (!ctx) throw new Error('useSession debe usarse dentro de <SessionProvider>');
  return ctx;
}
