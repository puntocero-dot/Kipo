// Color de acento para los componentes compartidos. src/ui no puede importar
// del dominio de Kipo (frontera de módulos), así que en vez de leer el store
// de Kipo expone un Context: Kipo monta <AccentProvider> con el color de la
// persona (ver src/domain/accentStore.tsx) y Créditos usa el color de marca
// por defecto.
import React, { createContext, useContext } from 'react';
import { colors } from './theme';

const AccentContext = createContext<string>(colors.primary);

export function AccentColorProvider({ color, children }: { color: string; children: React.ReactNode }) {
  return <AccentContext.Provider value={color}>{children}</AccentContext.Provider>;
}

export function useAccentColor(): string {
  return useContext(AccentContext);
}
