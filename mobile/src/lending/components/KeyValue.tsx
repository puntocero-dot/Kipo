import React from 'react';
import { StyleSheet, Text, View } from 'react-native';
import { colors, fonts, spacing } from '../../ui/theme';

// Fila "etiqueta ........ valor" para fichas y resúmenes. Los números van a la derecha.
export function KeyValue({ label, value, strong }: { label: string; value: React.ReactNode; strong?: boolean }) {
  return (
    <View style={styles.row}>
      <Text style={styles.label}>{label}</Text>
      {typeof value === 'string' || typeof value === 'number' ? (
        <Text style={[styles.value, strong && styles.strong]} selectable>
          {value}
        </Text>
      ) : (
        value
      )}
    </View>
  );
}

const styles = StyleSheet.create({
  row: { flexDirection: 'row', justifyContent: 'space-between', alignItems: 'flex-start', gap: spacing.md, paddingVertical: 5 },
  label: { flexShrink: 0, maxWidth: '45%', fontFamily: fonts.body, fontSize: 13, color: colors.muted },
  value: { flex: 1, textAlign: 'right', fontFamily: fonts.bodyMedium, fontSize: 13.5, color: colors.textPrimary },
  strong: { fontFamily: fonts.displaySemibold, fontSize: 16 },
});
