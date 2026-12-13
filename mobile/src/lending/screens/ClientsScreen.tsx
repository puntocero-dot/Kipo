// Clientes: lista con búsqueda por nombre, código o documento (PLAN 9.3 #2).
import { useRouter } from 'expo-router';
import React, { useEffect, useState } from 'react';
import { ActivityIndicator, Pressable, StyleSheet, Text, View } from 'react-native';
import { colors, fonts, spacing } from '../../ui/theme';
import { Card, EmptyState, Pill, PrimaryButton, Screen, SecondaryButton } from '../../ui/ui';
import { listClients, searchClients } from '../api/clients';
import { lendingErrorMessage } from '../api/errors';
import { Chips } from '../components/Chips';
import { ErrorText, Field } from '../components/Field';
import { useActiveOrg } from '../hooks/useActiveOrg';
import { useLoad } from '../hooks/useLoad';
import { CLIENT_STATUS_LABELS, ClientStatus, ClientSummary } from '../types';

type Filter = ClientStatus | 'all';

export const STATUS_COLORS: Record<ClientStatus, { bg: string; fg: string }> = {
  active: { bg: colors.goodSoft, fg: colors.good },
  blocked: { bg: colors.criticalSoft, fg: colors.critical },
  archived: { bg: colors.gridline, fg: colors.muted },
};

export function ClientsScreen() {
  const router = useRouter();
  const { org, canEditClients } = useActiveOrg();
  const [text, setText] = useState('');
  const [query, setQuery] = useState('');
  const [filter, setFilter] = useState<Filter>('active');

  // Espera 350 ms después de escribir antes de buscar.
  useEffect(() => {
    const t = setTimeout(() => setQuery(text.trim()), 350);
    return () => clearTimeout(t);
  }, [text]);

  const status = filter === 'all' ? null : filter;
  const { data, loading, error, reload } = useLoad<ClientSummary[]>(async () => {
    if (!org) return [];
    return query ? searchClients(org.id, query, status) : listClients(org.id, status);
  }, [org?.id, query, filter]);

  return (
    <Screen>
      <Field
        label="Buscar cliente"
        value={text}
        onChangeText={setText}
        placeholder="Nombre, código (CL-000001) o documento"
        autoCorrect={false}
        accessibilityLabel="Buscar cliente"
      />
      <Chips<Filter>
        value={filter}
        onChange={setFilter}
        options={[
          { value: 'active', label: 'Activos' },
          { value: 'blocked', label: 'Bloqueados' },
          { value: 'archived', label: 'Archivados' },
          { value: 'all', label: 'Todos' },
        ]}
      />
      {canEditClients && <PrimaryButton label="Nuevo cliente" onPress={() => router.push('/creditos/clientes/nuevo')} />}

      {loading ? (
        <ActivityIndicator color={colors.primary} style={{ marginVertical: spacing.lg }} />
      ) : error ? (
        <Card>
          <ErrorText>{error}</ErrorText>
          <SecondaryButton label="Reintentar" onPress={reload} />
        </Card>
      ) : !data || data.length === 0 ? (
        <EmptyState
          icon="people-outline"
          message={query ? 'No encontramos clientes con esa búsqueda.' : 'Todavía no hay clientes. Crea el primero con "Nuevo cliente".'}
        />
      ) : (
        <Card style={{ padding: 0 }}>
          {data.map((c, i) => (
            <Pressable
              key={c.id}
              onPress={() => router.push(`/creditos/clientes/${c.id}` as never)}
              style={[styles.row, i > 0 && styles.rowBorder]}
              accessibilityRole="link"
              accessibilityLabel={`Abrir ${c.full_name}`}
            >
              <View style={{ flex: 1, gap: 2 }}>
                <Text style={styles.name} numberOfLines={1}>
                  {c.full_name}
                </Text>
                <Text style={styles.meta} numberOfLines={1}>
                  {c.code}
                  {c.doc_type ? ` · ${c.doc_type} ${c.doc_masked ?? ''}` : ''}
                  {c.phone ? ` · ${c.phone}` : ''}
                </Text>
              </View>
              {c.status !== 'active' && (
                <Pill label={CLIENT_STATUS_LABELS[c.status]} color={STATUS_COLORS[c.status].bg} textColor={STATUS_COLORS[c.status].fg} />
              )}
            </Pressable>
          ))}
        </Card>
      )}
    </Screen>
  );
}

const styles = StyleSheet.create({
  row: { flexDirection: 'row', alignItems: 'center', gap: spacing.md, paddingHorizontal: spacing.lg, paddingVertical: spacing.md },
  rowBorder: { borderTopWidth: 1, borderColor: colors.gridline },
  name: { fontFamily: fonts.bodySemibold, fontSize: 14.5, color: colors.textPrimary },
  meta: { fontFamily: fonts.body, fontSize: 12, color: colors.muted },
});
