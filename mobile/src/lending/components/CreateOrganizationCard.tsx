import React, { useRef, useState } from 'react';
import { View } from 'react-native';
import { Card, PrimaryButton, SectionTitle } from '../../ui/ui';
import { newIdempotencyKey } from '../api/client';
import { lendingErrorMessage } from '../api/errors';
import { createOrganization } from '../api/organizations';
import { ErrorText, Field, Muted } from './Field';

export function CreateOrganizationCard({
  enabled,
  disabledReason,
  onCreated,
}: {
  enabled: boolean;
  disabledReason: string;
  onCreated: (orgId: string) => void | Promise<void>;
}) {
  const [name, setName] = useState('');
  const [legalName, setLegalName] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  // Una llave por intento de la persona: si el envío se repite (doble toque,
  // reintento tras un corte de red) el servidor devuelve la misma organización.
  const keyRef = useRef<string>(newIdempotencyKey());

  const submit = async () => {
    if (name.trim().length < 2) {
      setError('Ponle un nombre a tu organización (mínimo 2 letras).');
      return;
    }
    setBusy(true);
    setError(null);
    try {
      const res = await createOrganization({ name, legalName }, keyRef.current);
      keyRef.current = newIdempotencyKey();
      setName('');
      setLegalName('');
      await onCreated(res.org_id);
    } catch (e) {
      setError(lendingErrorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <Card>
      <SectionTitle icon="business-outline">Crear mi organización</SectionTitle>
      <Muted>
        Es tu prestamista: clientes, préstamos, socios y caja viven dentro de ella. Quedas como propietario. País El Salvador, moneda USD.
      </Muted>
      <View style={{ gap: 10 }}>
        <Field label="Nombre" value={name} onChangeText={setName} placeholder='Ej. "Préstamos Pérez"' autoCapitalize="words" />
        <Field
          label="Razón social (opcional)"
          value={legalName}
          onChangeText={setLegalName}
          placeholder="Ej. Pérez y Asociados, S.A. de C.V."
          autoCapitalize="words"
        />
        {!enabled && <Muted>{disabledReason}</Muted>}
        <ErrorText>{error}</ErrorText>
        <PrimaryButton label={busy ? 'Creando…' : 'Crear organización'} onPress={submit} disabled={!enabled || busy} />
      </View>
    </Card>
  );
}
