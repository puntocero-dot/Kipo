// Contenedor de Kipo Créditos: monta el estado de organizaciones del módulo.
import React from 'react';
import { OrgProvider } from './orgStore';

export function LendingProviders({ children }: { children: React.ReactNode }) {
  return <OrgProvider>{children}</OrgProvider>;
}
