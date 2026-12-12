import React, { useCallback, useEffect, useState } from 'react';
import { ActivityIndicator, Pressable, Text, View } from 'react-native';
import { SvgXml } from 'react-native-svg';
import { Card, Pill, PrimaryButton, SecondaryButton, SectionTitle } from '../../ui/ui';
import { colors, fonts, spacing } from '../../ui/theme';
import { lendingErrorMessage } from '../api/errors';
import { cancelEnrollment, getMfaStatus, MIN_MFA_FACTORS, MfaEnrollment, startEnrollment, verifyCode } from '../api/mfa';
import type { MfaStatus } from '../types';
import { ErrorText, Field, Muted } from './Field';

// Verificación en dos pasos: enrolar el factor principal y uno de respaldo, y
// subir la sesión a aal2 con el código. `onChange` avisa al padre (p. ej. para
// habilitar la creación de la organización).
export function MfaCard({ onChange }: { onChange?: (status: MfaStatus) => void }) {
  const [status, setStatus] = useState<MfaStatus | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [enrollment, setEnrollment] = useState<MfaEnrollment | null>(null);
  const [code, setCode] = useState('');

  const load = useCallback(async () => {
    try {
      const s = await getMfaStatus();
      setStatus(s);
      setError(null);
      onChange?.(s);
    } catch (e) {
      setError(lendingErrorMessage(e));
    } finally {
      setLoading(false);
    }
  }, [onChange]);

  useEffect(() => {
    load();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  if (loading) {
    return (
      <Card>
        <ActivityIndicator color={colors.primary} />
      </Card>
    );
  }

  const factors = status?.verifiedFactors ?? [];
  const needsChallenge = factors.length > 0 && status?.currentLevel !== 'aal2';
  const complete = factors.length >= MIN_MFA_FACTORS && status?.currentLevel === 'aal2';
  const enrollingBackup = factors.length >= 1;

  const begin = async () => {
    setBusy(true);
    setError(null);
    try {
      setEnrollment(await startEnrollment(enrollingBackup ? 'Respaldo' : 'Teléfono principal'));
      setCode('');
    } catch (e) {
      setError(lendingErrorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  const confirm = async (factorId: string) => {
    if (code.replace(/\s+/g, '').length < 6) {
      setError('Escribe el código de 6 dígitos.');
      return;
    }
    setBusy(true);
    setError(null);
    try {
      await verifyCode(factorId, code);
      setEnrollment(null);
      setCode('');
      await load();
    } catch (e) {
      setError('Código incorrecto o vencido. Revisa que la hora de tu teléfono sea automática e inténtalo de nuevo.');
      void e;
    } finally {
      setBusy(false);
    }
  };

  const cancel = async () => {
    if (enrollment) await cancelEnrollment(enrollment.factorId).catch(() => {});
    setEnrollment(null);
    setCode('');
    setError(null);
  };

  return (
    <Card>
      <SectionTitle
        icon="shield-checkmark-outline"
        right={
          complete ? (
            <Pill label="Activa" color={colors.goodSoft} textColor={colors.good} />
          ) : (
            <Pill label="Pendiente" color={colors.goldSoft} textColor={colors.gold} />
          )
        }
      >
        Verificación en dos pasos
      </SectionTitle>

      {enrollment ? (
        <View style={{ gap: spacing.sm }}>
          <Text style={{ fontFamily: fonts.bodySemibold, fontSize: 13.5, color: colors.textPrimary }}>
            {enrollingBackup ? 'Factor de respaldo' : 'Factor principal'}
          </Text>
          <Muted>
            {enrollingBackup
              ? 'Escanea este código con OTRO dispositivo o app autenticadora distinta a la del factor principal (por ejemplo, otro teléfono o un gestor de contraseñas). Si pierdes tu celular, este factor te deja entrar.'
              : 'Escanea el código con una app autenticadora (Google Authenticator, Authy, 1Password…) en tu teléfono.'}
          </Muted>
          <View style={{ alignItems: 'center', backgroundColor: '#fff', padding: spacing.sm, borderRadius: 12, alignSelf: 'center' }}>
            <SvgXml xml={enrollment.qrSvg} width={168} height={168} />
          </View>
          <Muted>¿No puedes escanear? Escribe esta clave en la app (guárdala en un lugar seguro, sirve como respaldo):</Muted>
          <Text selectable style={{ fontFamily: fonts.bodySemibold, fontSize: 13, color: colors.textPrimary, letterSpacing: 1 }}>
            {enrollment.secret}
          </Text>
          <Field
            label="Código de 6 dígitos"
            value={code}
            onChangeText={setCode}
            keyboardType="number-pad"
            maxLength={7}
            placeholder="123456"
            autoComplete="one-time-code"
          />
          <ErrorText>{error}</ErrorText>
          <PrimaryButton label={busy ? 'Verificando…' : 'Verificar y activar'} onPress={() => confirm(enrollment.factorId)} disabled={busy} />
          <SecondaryButton label="Cancelar" onPress={cancel} />
        </View>
      ) : (
        <View style={{ gap: spacing.sm }}>
          {needsChallenge ? (
            <>
              <Muted>Confirma tu identidad con el código de tu app autenticadora para operar en Créditos.</Muted>
              <Field
                label="Código de 6 dígitos"
                value={code}
                onChangeText={setCode}
                keyboardType="number-pad"
                maxLength={7}
                placeholder="123456"
                autoComplete="one-time-code"
              />
              <ErrorText>{error}</ErrorText>
              <PrimaryButton label={busy ? 'Verificando…' : 'Confirmar código'} onPress={() => confirm(factors[0].id)} disabled={busy} />
              {factors.length > 1 && (
                <Pressable onPress={() => confirm(factors[1].id)} disabled={busy}>
                  <Text style={{ fontFamily: fonts.bodySemibold, fontSize: 12.5, color: colors.primary, textAlign: 'center' }}>
                    Usar mi factor de respaldo
                  </Text>
                </Pressable>
              )}
            </>
          ) : complete ? (
            <Muted>
              Todo listo: tienes {factors.length} factores activos ({factors.map((f) => f.friendlyName ?? 'TOTP').join(', ')}) y esta sesión está verificada.
            </Muted>
          ) : (
            <>
              <Muted>
                {factors.length === 0
                  ? 'Créditos mueve dinero real, así que exige un código de tu app autenticadora. Vas a activar dos factores: el principal y uno de respaldo, para no quedar fuera si pierdes el celular.'
                  : `Tienes ${factors.length} de ${MIN_MFA_FACTORS} factores. Agrega el de respaldo para no quedar fuera si pierdes el celular.`}
              </Muted>
              <ErrorText>{error}</ErrorText>
              <PrimaryButton
                label={busy ? 'Preparando…' : factors.length === 0 ? 'Activar factor principal' : 'Agregar factor de respaldo'}
                onPress={begin}
                disabled={busy}
              />
            </>
          )}
        </View>
      )}
    </Card>
  );
}
