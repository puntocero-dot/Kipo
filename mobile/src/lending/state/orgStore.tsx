// Organizaciones de la persona autenticada y cuál está activa. Solo lee de
// lending_api (v_my_organizations) y guarda la elección en AsyncStorage.
import AsyncStorage from '@react-native-async-storage/async-storage';
import React, { createContext, useCallback, useContext, useEffect, useMemo, useState } from 'react';
import { useSession } from '../../platform/session';
import { listMyOrganizations } from '../api/organizations';
import { lendingErrorMessage } from '../api/errors';
import type { MyOrganization } from '../types';

const ACTIVE_ORG_KEY = 'kipo-creditos:active-org-id';

interface OrgContextValue {
  loading: boolean;
  error: string | null;
  organizations: MyOrganization[];
  activeOrg: MyOrganization | null;
  selectOrg: (orgId: string) => void;
  clearActiveOrg: () => void;
  refresh: () => Promise<void>;
}

const OrgContext = createContext<OrgContextValue | null>(null);

export function OrgProvider({ children }: { children: React.ReactNode }) {
  const { session } = useSession();
  const userId = session?.user.id ?? null;
  const [organizations, setOrganizations] = useState<MyOrganization[]>([]);
  const [activeId, setActiveId] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  const refresh = useCallback(async () => {
    setLoading(true);
    setError(null);
    try {
      const list = await listMyOrganizations();
      setOrganizations(list);
      let stored: string | null = null;
      try {
        stored = await AsyncStorage.getItem(ACTIVE_ORG_KEY);
      } catch {
        stored = null;
      }
      setActiveId((current) => {
        const wanted = current ?? stored;
        if (wanted && list.some((o) => o.id === wanted)) return wanted;
        return list.length === 1 ? list[0].id : null;
      });
    } catch (e) {
      setOrganizations([]);
      setError(lendingErrorMessage(e));
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    if (userId) {
      refresh();
    } else {
      setOrganizations([]);
      setActiveId(null);
      setLoading(false);
    }
  }, [userId, refresh]);

  const selectOrg = useCallback((orgId: string) => {
    setActiveId(orgId);
    AsyncStorage.setItem(ACTIVE_ORG_KEY, orgId).catch(() => {});
  }, []);

  const clearActiveOrg = useCallback(() => {
    setActiveId(null);
    AsyncStorage.removeItem(ACTIVE_ORG_KEY).catch(() => {});
  }, []);

  const activeOrg = organizations.find((o) => o.id === activeId) ?? null;

  const value = useMemo<OrgContextValue>(
    () => ({ loading, error, organizations, activeOrg, selectOrg, clearActiveOrg, refresh }),
    [loading, error, organizations, activeOrg, selectOrg, clearActiveOrg, refresh],
  );

  return <OrgContext.Provider value={value}>{children}</OrgContext.Provider>;
}

export function useOrgs(): OrgContextValue {
  const ctx = useContext(OrgContext);
  if (!ctx) throw new Error('useOrgs debe usarse dentro de <OrgProvider>');
  return ctx;
}
