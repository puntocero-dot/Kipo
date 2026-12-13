// Organización activa + permisos de interfaz según el rol (el servidor siempre
// revalida; esto solo decide qué botones se muestran).
import { useOrgs } from '../state/orgStore';
import { CLIENT_EDIT_ROLES, PLAN_MANAGE_ROLES, SIMULATE_ROLES } from '../types';

export function useActiveOrg() {
  const { activeOrg, loading } = useOrgs();
  return {
    org: activeOrg,
    loading,
    canEditClients: !!activeOrg && CLIENT_EDIT_ROLES.includes(activeOrg.role),
    canManagePlans: !!activeOrg && PLAN_MANAGE_ROLES.includes(activeOrg.role),
    canSimulate: !!activeOrg && SIMULATE_ROLES.includes(activeOrg.role),
  };
}
