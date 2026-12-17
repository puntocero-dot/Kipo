# Estado del proyecto Kipo — traspaso de contexto

Documento para retomar el trabajo en una sesión nueva. Resume lo hecho, lo
pendiente y cómo se trabaja en este repositorio. Última actualización:
17-dic-2026.

> Para cualquier detalle de Kipo Créditos, la fuente de verdad es
> [`docs/creditos/PLAN.md`](creditos/PLAN.md) (plan maestro + "Registro de
> discrepancias" al final, con todo lo que cambió al implementar cada fase).

---

## 1. Qué es

- **Kipo**: app de finanzas familiares. Expo / React Native (web + móvil) en
  `mobile/`, backend Supabase, funciones serverless de Vercel en `api/`,
  landing estática en `landing/public/`.
- **Kipo Créditos**: módulo nuevo dentro de Kipo, separable, para operar como
  prestamista (clientes, planes de pago, préstamos, pagos, socios, caja,
  rendimientos). El dueño opera solo, en **El Salvador, en USD**.
- **Producción de pruebas**: https://kipo-lovat.vercel.app (la app vive en
  `/app`, p. ej. `/app/more`). El dominio definitivo aún no existe; la landing
  (`sitemap.xml`, `robots.txt`, etiquetas OG) apunta a `kipoapp.com` y hay que
  cambiarlo si el dominio final es otro.

## 2. Reglas de trabajo (instrucciones directas del dueño)

1. **Solo se trabaja en `main`.** No crear ramas nuevas. Si una sesión arranca en
   otra rama (p. ej. `claude/...`), mover los commits a `main`
   (`git push origin HEAD:main`, luego `git checkout -B main origin/main`).
2. **Commit y push directo a `main`** cuando el trabajo esté verificado.
3. **Numeración de migraciones compartida.** Puede haber varias sesiones
   trabajando a la vez en `main`: antes de crear una migración, hacer
   `git fetch origin main` y tomar el siguiente número libre. Antes de cada
   push, integrar `origin/main` (merge) si avanzó.
4. **Las migraciones nunca se editan** una vez creadas (un hook bloquea `Edit` en
   `supabase/migrations/`). Un cambio = migración nueva con el siguiente número.
5. Las migraciones **se aplican a mano** en el SQL Editor de Supabase; siempre
   decirle al dueño cuáles aplicar y en qué orden.
6. Nada de secretos en el código ni en variables públicas. La llave
   `service_role` solo en variables de servidor de Vercel.
7. Plan con Opus, construcción con Sonnet (agente), revisión y verificación
   antes de cada push (ver sección 6).
8. Idioma: todo en español (UI, mensajes, documentación).

## 3. Lo terminado

### Kipo (finanzas familiares)

- Filtro de período por mes con opción "Todo el año"; selectores tipo
  desplegable (`SelectField`) en Inicio, Historial y presupuestos.
- Varios espacios (familias) con selector en Inicio y opción de **borrar
  espacio** (migración `0026`).
- **Kipobot** (Gemini): reconoce montos y descripciones; chat como **burbuja
  flotante**; núcleo compartido en `api/_lib/expenseParser.js`.
- **Canal de WhatsApp** para Kipobot: `api/whatsapp.js` + migración `0027`
  (vinculación con código). Configuración en `docs/WHATSAPP.md`.
- SEO de lanzamiento: robots, sitemap, OG/Twitter, 404, caché, `noindex` en
  `/app`.
- Detalle de pago en cada movimiento (fecha, método, frecuencia, cashback y
  puntos de tarjetas, filtro por método de pago), hecho en otra sesión:
  commit `17096ae`, migración `0040_payment_details_and_rewards.sql`.

### Kipo Créditos

| Fase | Contenido | Migraciones | Estado |
|---|---|---|---|
| Plan | `docs/creditos/PLAN.md` con decisiones del dueño | — | Hecho |
| F0 | Esquemas `lending`/`lending_api`, organizaciones, miembros y roles, invitaciones, idempotencia, bitácora inmutable, MFA aal2, lista de autorizados para crear organizaciones | 0028–0030 | Subido, aplicado |
| F1 | Clientes (documento con hash y enmascarado), documentos KYC (bucket privado `lending-kyc`), cálculos francés/alemán/flat y TEA en SQL, tasas máximas BCR, planes de pago, simulador | 0031–0035 | Subido |
| F2 | Libro contable de partida doble, catálogo de cuentas, socios (aportes y retiros), gastos, reversas, caja | 0036–0037 | Subido |
| F3 | Préstamos (borrador → aprobado → activo), tope legal por préstamo, desembolso con asiento y control de caja, ficha, contrato imprimible | 0038–0039 | Subido |
| F4 | Pagos: cascada (lo vencido primero), abonos 100% a capital sin penalización, liquidación, reversas, mora (construida pero apagada), recibo, estado de cuenta, Cobros | 0041–0042 | Subido |

Pruebas: 1215 pruebas pgTAP en `supabase/tests/lending/`. Localmente con
`scripts/test-lending-local.sh`; el workflow `.github/workflows/lending-db.yml`
las corre en GitHub con un Supabase local real en cada push que toca
migraciones o pruebas.

**Paquete único para Supabase:** `supabase/paquetes/creditos_0028_a_0042.sql`
(todas las migraciones de Créditos en orden, en una transacción, borra y
recrea las vistas de `lending_api`). Probado: base nueva, con F0 aplicado y con
F0–F3 aplicado, ejecutado dos veces en cada caso. Se regenera con
`scripts/build-lending-bundle.sh` cada vez que se agrega una migración
`*_lending_*`.

## 4. Lo pendiente

### Pasos manuales del dueño

- [ ] Pegar y ejecutar `supabase/paquetes/creditos_0028_a_0042.sql` en el SQL
      Editor (incluye F0–F4; seguro aunque parte ya esté aplicada). No volver a
      correr migraciones de Créditos sueltas y viejas después del paquete.
- [ ] Aplicar `0040_payment_details_and_rewards.sql` (Kipo, otra sesión) si no
      se ha hecho.
- [ ] Aplicar `0027_whatsapp_links.sql` si no se ha hecho, y configurar Meta +
      variables de Vercel (ver `docs/WHATSAPP.md`).
- [x] `lending_api` en **Project Settings → Data API → Exposed schemas**
      (hecho; no ponerlo en "Extra search path").
- [ ] Storage: verificar que existe el bucket privado `lending-kyc` y probar
      subir un DUI desde la ficha de un cliente (las políticas solo se probaron
      contra una simulación).
- [ ] Cargar las tasas máximas del BCR vigentes (Más → Tasas máximas) antes de
      crear planes. Sin tope vigente, los planes y préstamos se rechazan.
- [ ] Borrar ramas remotas viejas (el proxy de las sesiones no permite borrar
      ramas): `claude/fix-input-text-color-and-bot-csp`,
      `claude/landing-login-cta`, `claude/restore-public-grants` y las de
      `dependabot/...`. Conservar `main` y `dev`.
- [ ] Lanzamiento: Search Console/Bing, redirección www, SSL/CAA, respaldos y
      PITR de Supabase, monitor de disponibilidad, limpiar datos de prueba,
      confirmar `EXPO_PUBLIC_SUPABASE_*` en Vercel, analítica, enlace de
      Google Play.
- [ ] Revisión con abogado salvadoreño antes de prestar a terceros y antes de
      activar la mora (segmento BCR, cómo se mide el tope, registro como
      prestamista no supervisado). Ver sección 14 del plan.

### Desarrollo

- **F4 — Pagos**: terminado. Reglas del abono: con atraso, primero lo vencido
  y el resto a capital; el abono va 100% a capital y el interés del período se
  parte por días y se cobra en la próxima cuota; nunca hay penalización por
  pagar antes. Mora construida pero apagada (se activa en Más → Interés
  moratorio, solo el propietario). Detalles y límites en el registro de
  discrepancias, ítems 53–65 (p. ej. orden de las reversas, abono rechazado si
  la cuota siguiente ya tiene pagos parciales).
- **Siguiente: F5**.
- **F5 — Rendimientos, reparto y reportes**: rendimiento de cartera, reparto
  entre socios por capital-días, cierre de período y anual, reportes y CSV.
- **F6 — Cobranza y portales**: recordatorios por WhatsApp con plantillas de
  Meta y consentimiento, portal del cliente y del socio.
- **F7 — Endurecimiento**: revisión de seguridad completa, hash con "pepper"
  para documentos, reestructuración y castigo, XLSX/PDF, ensayo de separación
  del módulo (runbook 3.5 del plan).
- Decisiones abiertas del plan (15.2): comisión de apertura financiada o por
  adelantado (hoy solo "descontada"), reserva legal, período de reparto,
  feriados, segmento BCR.

## 5. Mapa del código

```
mobile/
  app/(kipo)/            rutas de Kipo (la puerta de espacio familiar vive aquí)
  app/creditos/          rutas de Kipo Créditos (solo requieren sesión)
  src/platform/          supabase.ts, session.tsx (compartido, sin familias)
  src/ui/                ui.tsx, SelectField, theme, confirm, accent (compartido)
  src/lending/           todo el código de Créditos (api/, screens/, components/,
                         hooks/, format/, state/)
  src/domain, src/components, src/screens, src/lib   código de Kipo
  scripts/check-boundaries.mjs   src/lending solo importa platform/ui; Kipo no
                                 importa lending
api/                     funciones de Vercel (kipobot, parse-expense, whatsapp)
supabase/migrations/     NNNN_*.sql; Créditos = NNNN_lending_*.sql (desde 0028)
supabase/tests/lending/  pruebas pgTAP del módulo
database/schema.sql      foto acumulada de Kipo (esquema public)
database/lending_schema.sql   foto acumulada de Créditos (= todas las
                              migraciones *_lending_* concatenadas)
docs/creditos/PLAN.md    plan maestro de Créditos
.claude/skills/          migrate (crear migraciones), ship (entrega)
.claude/agents/          supabase-rls-reviewer, store-parity-checker
```

Principios de Créditos que no se negocian: el servidor hace toda la aritmética
de dinero (la app nunca usa `Number` para montos), libro de partida doble solo
de anexado (errores = reversas), RLS en todo, RPC `security definer` con
`search_path = ''`, llave de idempotencia en cada escritura, MFA aal2, bloqueo
por organización al tocar caja, vista previa = escritura al centavo.

## 6. Flujos de trabajo

### Una fase de Créditos

1. Leer la fase en `PLAN.md` (sección 13) y el registro de discrepancias.
2. Lanzar un agente con modelo Sonnet en segundo plano con: alcance exacto,
   reglas (solo `main`, sin commit/push, no editar migraciones existentes,
   siguiente número de migración), y verificación obligatoria (pgTAP, `npm run
   check`, export web + Playwright).
3. Al terminar, **revisar** sus migraciones (grants, RLS, `security definer`,
   validaciones) y **repetir la verificación** uno mismo.
4. Commit en `main` con mensaje en español y push.
5. Esperar el workflow `pgtap` y el despliegue de Vercel en el commit
   (`gh api repos/puntocero-dot/Kipo/commits/<sha>/check-runs` y `/status`).
   Si falla, leer el log (`gh api .../actions/jobs/<id>/logs`), corregir y
   volver a subir.
6. Regenerar el paquete (`scripts/build-lending-bundle.sh`), probarlo dos veces
   sobre una base con datos, subirlo, y decirle al dueño que lo pegue (o qué
   migraciones aplicar) y qué puede hacer ahora.

### Verificar localmente

```bash
# App
cd mobile && npm ci            # en un contenedor nuevo
npm run check                  # tsc + chequeo de fronteras
npx expo export -p web --clear # build web (no subir dist/)

# Base de datos (PostgreSQL 16 + pgTAP: apt-get install -y postgresql-16-pgtap)
scripts/test-lending-local.sh  # stub en supabase/tests/local/stub.sql

# Paquete único para pegar en Supabase
scripts/build-lending-bundle.sh
```

Notas del entorno de sesiones en la nube:
- `initdb` debe correr como `postgres` en un directorio que ese usuario pueda
  leer (p. ej. `/var/lib/postgresql/...`).
- Playwright y Chromium ya están instalados (`require('playwright')`); para
  probar Créditos sin backend se compila con `EXPO_PUBLIC_SUPABASE_URL`
  apuntando a `127.0.0.1` y se interceptan las llamadas.
- Las pruebas pgTAP deben pasar tanto en el stub local como en el Supabase real
  de GitHub (los permisos por defecto difieren; ver `tests.anon_kyc_count` en
  `70_kyc_storage.test.sql`).
- La red de la sesión no permite abrir `kipo-lovat.vercel.app` ni el proyecto
  de Supabase; el estado de producción se confirma con GitHub/Vercel o
  preguntando al dueño.

### Despliegue

- Vercel construye en cada push a `main` (`vercel.json`: exporta la app a
  `landing/public/app`, reescrituras SPA, encabezados de seguridad y caché).
- Las migraciones no se despliegan solas: siempre paso manual del dueño.

### Commits

Mensaje en español, describiendo el cambio, terminando con:

```
Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
Claude-Session: <enlace de la sesión actual>
```
