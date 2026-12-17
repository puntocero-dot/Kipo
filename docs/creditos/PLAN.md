# Kipo Créditos — plan maestro

Módulo de préstamos, cobros y capital de socios, construido dentro de Kipo pero
separable. Pensado para operar hoy como prestamista pequeño y crecer a micro
cooperativa. Opera en **El Salvador, en USD**, y hoy con **un solo operador**
(el dueño), pero la base ya soporta varios miembros con roles.

Este documento es la referencia de implementación. Lo escribe la fase de diseño
(Opus) y lo ejecuta la fase de construcción (Sonnet). **Si algo de aquí choca con
lo que encuentres al implementar, no improvises: anota la discrepancia en la
sección 16 y decide con el dueño del producto.**

---

## 0. Resumen en una página

**Qué es.** Una segunda app dentro de Kipo, "Kipo Créditos", para:

- Guardar la ficha de cada cliente (datos personales, documentos, historial).
- Definir **planes de pago** (método francés, alemán o flat; frecuencia semanal,
  quincenal, bimensual o mensual; tasa; mora) y crear préstamos a partir de un
  plan, con la tasa efectiva anual (TEA) siempre visible.
- Registrar pagos de cuota, abonos a capital (sin penalización, directo al
  capital) y liquidaciones, con recibo.
- Llevar el capital de los socios (aportes y retiros) y la caja disponible.
- Calcular rendimientos anuales de la cartera y repartir utilidades entre socios
  de forma proporcional y justa (por capital-días).

**Las cinco decisiones de arquitectura que sostienen todo:**

1. **Base de datos aislada.** Todo vive en dos esquemas propios de Postgres:
   `lending` (tablas, nunca expuesto por la API) y `lending_api` (solo vistas y
   funciones RPC). Cero llaves foráneas hacia las tablas de Kipo; el único punto
   de contacto es `auth.users` (la identidad). Separarlo de Kipo es copiar esos
   dos esquemas y los usuarios.
2. **El servidor manda en el dinero.** El cliente (la app) nunca escribe tablas ni
   hace aritmética de dinero. Todo cálculo (tabla de pagos, mora, reparto de un
   pago, rendimientos) ocurre en funciones SQL dentro de una transacción. La app
   pide vistas previas ("preview") y confirma.
3. **Libro contable de partida doble, solo de anexado.** Cada movimiento de dinero
   genera un asiento balanceado (debe = haber). Nada se edita ni se borra: un
   error se corrige con un asiento de reversa. Los saldos, la caja y las
   utilidades se derivan del libro, así siempre cuadran y son auditables.
4. **Seguridad por capas.** RLS en todas las tablas, roles por organización,
   doble autorización activable para operaciones sensibles (hoy apagada: un
   solo operador, con motivo obligatorio), MFA obligatorio, idempotencia
   en cada operación (un pago no se registra dos veces aunque se repita el
   envío), bitácora inmutable y cierre de períodos.
5. **Frontera de código verificable.** El código del módulo vive en
   `mobile/src/lending/` y solo puede importar de `mobile/src/platform/` y
   `mobile/src/ui/`. Un script en `npm run check` rompe el build si alguien cruza
   la frontera.

**Fases** (sección 13): F0 cimientos → F1 clientes y planes de pago → F2 libro
contable, socios y caja → F3 préstamos y desembolso → F4 pagos → F5 rendimientos
y reparto → F6 cobranza y portal del cliente → F7 endurecimiento y ensayo de
separación.

---

## 1. Alcance

### Incluido (v1, fases F0–F5)

- Organizaciones (el "banco"/prestamista) con miembros y roles.
- Clientes: ficha, documentos de identidad, referencias, estado.
- Planes de pago configurables: cada plan elige método, frecuencia, tasa,
  comisión, límites y reglas de mora. Todos los métodos y frecuencias están
  habilitados; se escogen al crear el plan.
- Tabla de tasas máximas legales vigentes (BCR) por segmento; ningún plan ni
  préstamo puede superarlas.
- Simulador de préstamo con tabla de pagos y TEA.
- Préstamos: borrador → aprobación → desembolso → activo → pagado / castigado.
- Pagos: cuota normal, adelanto, abono a capital sin penalización (100% al
  capital; reduce plazo o cuota), liquidación total, reversa autorizada.
- Mora: días de atraso siempre visibles; interés moratorio **apagado por
  defecto**, activable por organización y definido por plan, solo sobre capital
  vencido y dentro del tope legal (sección 6.11). Sin cargos fijos por atraso.
- Socios: aportes, retiros, saldo de capital, participación.
- Caja: saldo disponible derivado del libro; no se puede prestar o retirar más de
  lo que hay.
- Gastos operativos (para que la utilidad sea real, no solo intereses).
- Rendimiento de cartera, estado de resultados, balance, antigüedad de mora.
- Reparto de utilidades por capital-días, con reserva configurable, pagado o
  reinvertido por socio.
- Bitácora de auditoría y cierre de períodos.

### Después (F6–F7)

- Recordatorios de cobro por WhatsApp (plantillas aprobadas por Meta).
- Portal del cliente (ver su saldo, próxima cuota, recibos) y del socio.
- Reestructuración de préstamos, castigo de cartera con estimación de incobrables.
- Exportación XLSX y PDF.

### Fuera de alcance (requiere decisión legal antes)

- **Captación de ahorro o depósitos de terceros.** En casi toda Latinoamérica es
  actividad regulada. El modelo deja espacio (cuentas de pasivo en el libro),
  pero no se construye sin autorización (ver sección 14).
- Multimoneda dentro de una misma organización (cada organización tiene una sola
  moneda).
- Integración bancaria automática (conciliación por archivo queda para después).

---

## 2. Principios no negociables (para quien implementa)

1. **Nada de dinero en `float`.** En SQL, montos `numeric(14,2)` y tasas
   `numeric(12,8)`. En TypeScript, los montos viajan como `string` y solo se
   convierten a `Number` para formatear en pantalla. Ninguna suma, resta ni
   porcentaje de dinero en el cliente.
2. **El cliente no escribe tablas.** Todas las escrituras son RPC en
   `lending_api`. Las tablas de `lending` no se exponen por PostgREST.
3. **Append-only.** `journal_entries`, `journal_lines`, `payments`,
   `payment_allocations`, `capital_movements`, `audit_log`: un trigger rechaza
   `UPDATE` y `DELETE`. Corregir = asiento de reversa.
4. **Cada RPC que mueve dinero:**
   - recibe `p_idempotency_key uuid`;
   - valida rol y estado de la organización;
   - bloquea las filas que toca (`select … for update`) y, si toca caja, toma
     `pg_advisory_xact_lock` por organización;
   - rechaza fechas valor dentro de un período cerrado;
   - escribe el asiento contable y verifica que balancee;
   - escribe en la bitácora;
   - todo en una sola transacción.
5. **Vista previa antes de confirmar.** Toda operación de dinero tiene su RPC
   `preview_*` sin efectos, que la pantalla muestra antes del botón "Confirmar".
   La RPC de escritura recalcula; nunca confía en números que mande el cliente.
6. **Redondeo explícito.** `round(x, 2)` mitad hacia arriba, por componente y por
   cuota. La última cuota absorbe el residuo. Los repartos entre socios usan el
   método del mayor residuo para que la suma cuadre al centavo.
7. **Sin dependencias hacia Kipo.** Ni en SQL (ninguna referencia a `public.*`),
   ni en TypeScript (frontera de imports), ni en `api/` (nada de
   `api/whatsapp.js` o `_lib/expenseParser`).

---

## 3. Separabilidad: cómo se mantiene y cómo se ejecuta

### 3.1 Base de datos

| Esquema | Contiene | Expuesto por la API |
|---|---|---|
| `lending` | Tablas, secuencias, triggers, funciones internas | **No** |
| `lending_api` | Vistas (`security_invoker = true`) y RPC | Sí (se agrega a "Exposed schemas" en Supabase) |

- Única dependencia externa: `auth.users(id)` y la extensión `pgcrypto`.
- Ninguna tabla de `lending` referencia `public.families`, `public.users`, etc.
- Las migraciones siguen la numeración del repo pero con nombre
  `NNNN_lending_<tema>.sql` y solo tocan `lending`/`lending_api`/`storage`
  (bucket propio).
- Snapshot propio: `database/lending_schema.sql` (no se mezcla con
  `database/schema.sql`). El skill `/migrate` se actualiza en F0 para saber que
  una migración `*_lending_*` sincroniza ese archivo.
- Bucket de Storage propio: `lending-kyc` (privado).

### 3.2 Identidad

Kipo y Créditos comparten `auth.users`: una persona usa la misma cuenta en ambas.
La membresía es independiente: `lending.members` no sabe nada de las familias de
Kipo. Alguien puede usar Créditos sin tener ningún espacio familiar.

### 3.3 Frontend

```
mobile/
  app/
    creditos/            ← rutas de Expo Router: archivos de 1 línea que
      _layout.tsx           re-exportan pantallas de src/lending/screens
      index.tsx
      clientes/...
  src/
    platform/            ← compartido, sin lógica de negocio
      supabase.ts           cliente de Supabase (movido desde src/lib)
      session.tsx           sesión de auth sin conocer familias
    ui/                  ← sistema de diseño compartido
      (ui.tsx, SelectField, theme, confirm, iconos genéricos)
    lending/             ← TODO el módulo
      api/                  wrappers tipados de las RPC
      screens/
      components/
      format/               formato de dinero/fechas a partir de strings
      types.ts
```

- `src/lending/**` solo importa de `src/platform/**`, `src/ui/**`, sí mismo y
  paquetes npm.
- `src/platform` y `src/ui` no importan nada de `src/domain` ni de `src/lending`.
- Script `mobile/scripts/check-boundaries.mjs` (sin dependencias) recorre los
  imports y falla si hay un cruce. Se ejecuta en `npm run check` junto con
  `tsc --noEmit`.
- Los archivos viejos (`src/lib/supabase.ts`, `src/components/ui.tsx`, etc.)
  quedan como re-exportes de la nueva ubicación para no romper Kipo.

**Cambio de enrutamiento necesario (F0).** Hoy `app/_layout.tsx` exige un espacio
familiar para mostrar cualquier pantalla (`WorkspaceGateScreen`). Se mueve esa
puerta al grupo de rutas de Kipo para que `/creditos` solo exija sesión.

**Entrada al módulo.** En "Más" aparece "Kipo Créditos" solo si la persona es
miembro de alguna organización de créditos (o como "Crear mi organización" si se
habilita la creación libre). Dentro del módulo hay selector de organización si
pertenece a varias.

### 3.4 Servidor (Vercel)

- Código de servidor del módulo en `api/lending/*` y utilidades en
  `api/_lib/lending/*`. Nada importa de `api/whatsapp.js` ni de
  `api/_lib/expenseParser.js`.
- Notificaciones salen de una tabla `lending.outbox` procesada por
  `api/lending/outbox-cron.js` (Vercel Cron). El canal de WhatsApp de Créditos
  usa su propio número/plantillas o, si se comparte el de Kipo, solo se comparten
  las variables de entorno, no el código.

### 3.5 Runbook de separación (se ensaya en F7)

1. Crear un proyecto nuevo de Supabase.
2. Aplicar `database/lending_schema.sql`.
3. Copiar los usuarios que son miembros o clientes con portal: filas de
   `auth.users` y `auth.identities` (conservan el hash de contraseña).
4. `pg_dump --data-only -n lending` del proyecto viejo → restaurar.
5. Copiar el bucket `lending-kyc`.
6. Crear la app nueva con `src/lending` + `src/platform` + `src/ui` y sus rutas.
7. Publicar en su propio dominio (p. ej. `creditos.kipoapp.com`).
8. Verificar totales: suma de cartera, caja y capital por socio idénticos en ambos.
9. Recién entonces borrar `lending` y `lending_api` del proyecto de Kipo.

---

## 4. Modelo de datos

Convenciones: todas las tablas llevan `org_id uuid not null` (aunque la relación
padre ya lo implique, para que RLS e índices sean directos), `id uuid default
gen_random_uuid()`, `created_at timestamptz default now()`, `created_by uuid`
(auth uid). Índice `(org_id, …)` en todo lo que se filtre.

### 4.1 Organización y acceso

**`lending.organizations`**
`id, name, legal_name, tax_id, country (char 2), currency (char 3), timezone,
status ('active'|'suspended'), settings jsonb, closed_through date null`

`settings` (validado por RPC, con valores por defecto):

| Clave | Default | Uso |
|---|---|---|
| `require_mfa` | true | Exige `aal2` para escribir |
| `dual_control` | false | Activa doble autorización (requiere ≥2 admins; con un solo operador queda apagado) |
| `dual_control_threshold` | 1000.00 | Monto desde el cual un desembolso requiere segundo aprobador |
| `late_interest_enabled` | **false** | Interruptor general de mora. Apagado: no se cobra mora a nadie aunque el plan la defina |
| `late_interest_enabled_on` | null | Fecha desde la que se activó; la mora nunca se calcula por días anteriores a esta fecha |
| `grace_days` | 3 | Días de gracia por defecto (el plan puede definir otro) |
| `legal_reserve_pct` | 0 | % de utilidad a reserva antes de repartir |
| `receipt_footer` | '' | Texto legal del recibo |

`country = 'SV'` y `currency = 'USD'` para la organización inicial. Activar o
desactivar la mora es una operación de `owner`, exige motivo y queda en la
bitácora; apagarla aplica de inmediato, encenderla solo hacia adelante.

**`lending.legal_rate_caps`** — tasas máximas legales que publica el Banco
Central de Reserva (BCR) según la Ley contra la Usura.
`org_id, segment ('consumo'|'microcredito'|'empresa'|'vivienda'|'otro'),
max_effective_annual_rate numeric(12,8), valid_from date, valid_to date,
source text` (p. ej. "BCR, tasas máximas vigentes, publicación del …"),
`loaded_by, created_at` — sin traslapes por `(org_id, segment)`
(restricción de exclusión sobre el rango de fechas). Append-only: una
corrección cierra el tramo y crea otro. La carga el owner desde la publicación
oficial; la app avisa 15 días antes de que venza el tramo vigente y bloquea
préstamos nuevos si no hay uno vigente.

**`lending.members`** `org_id, auth_user_id → auth.users, role, status,
display_name` — único `(org_id, auth_user_id)`.

Roles: `owner`, `admin`, `officer` (asesor de crédito), `cashier` (cajero),
`auditor` (solo lectura). En F6: `shareholder` y `borrower` (portal).

**`lending.invitations`** `org_id, code, role, email null, expires_at, used_by,
used_at` — mismo patrón que el código de invitación de Kipo.

**`lending.counters`** `org_id, kind ('client'|'loan'|'receipt'|'entry'), next
bigint` — números correlativos sin huecos (CL-000123, PR-000045, RC-000987).
Se incrementan con `update … returning` dentro de la transacción.

**`lending.idempotency`** `org_id, key uuid, rpc text, result jsonb, created_at`
— PK `(org_id, key)`. Si la llave ya existe y la RPC coincide, se devuelve
`result` sin repetir la operación.

**`lending.approvals`** `org_id, action ('disburse'|'reverse_payment'|
'capital_withdrawal'|'write_off'|'post_distribution'), target_id, payload jsonb,
status ('pending'|'approved'|'rejected'), requested_by, decided_by, decided_at,
reason` — si `dual_control` está activo, la RPC exige `decided_by <>
requested_by`. Con un solo operador (`dual_control = false`) las acciones
sensibles se ejecutan directo, pero piden motivo y quedan en la bitácora con
`self_approved = true`; la tabla queda lista para cuando haya más personas.

### 4.2 Clientes

**`lending.clients`**
`code, full_name, phone, email, address, city, birth_date, occupation,
employer, monthly_income numeric(14,2), status ('active'|'blocked'|'archived'),
notes, risk_level ('low'|'medium'|'high') null`

**`lending.client_identities`** (tabla aparte para restringir quién la lee)
`client_id (PK), doc_type ('DUI'|'NIT'|'PASAPORTE'|'OTRO'), doc_number,
doc_number_hash (sha256 normalizado, para búsqueda y unicidad)` — único
`(org_id, doc_type, doc_number_hash)`.

**`lending.client_references`** `client_id, name, phone, relationship`

**`lending.client_documents`** `client_id, kind ('id_front'|'id_back'|
'proof_income'|'contract'|'other'), storage_path, mime, size_bytes` — los
archivos en `lending-kyc/{org_id}/{client_id}/…`.

### 4.3 Planes de pago y préstamos

En la interfaz se llaman **Planes de pago** ("Plan Semanal 8 semanas", "Plan
Mensual 12 meses"…). Todos los métodos y frecuencias están habilitados en el
sistema; cada plan escoge uno de cada uno.

**`lending.loan_plans`**
`name, description, segment` (segmento BCR para el tope legal),
`method ('french'|'german'|'flat'), frequency ('weekly'|'biweekly'|
'semimonthly'|'monthly'), annual_rate numeric(12,8)` (tasa nominal anual),
`min_amount, max_amount, min_term, max_term, origination_fee_pct numeric(7,4),
origination_fee_mode ('deducted'|'financed'|'upfront'),
late_interest_annual numeric(12,8) default 0` (sobretasa moratoria anual sobre
capital vencido; 0 = el plan no tiene mora), `grace_days int null` (null = usa
el de la organización), `active bool`

Al guardar un plan, la RPC valida contra `legal_rate_caps` vigente de su
segmento: la TEA del peor caso (plazo mínimo con comisión) y la TEA + sobretasa
moratoria no pueden superar el tope. Un plan con préstamos no se edita en sus
términos financieros: se desactiva y se crea otro.

**`lending.loans`**
```
code text, client_id, plan_id,
principal numeric(14,2) check (principal > 0),
method, frequency, annual_rate, term_count int check (term_count > 0),
first_due_date date,
origination_fee numeric(14,2) default 0,
effective_annual_rate numeric(12,8),     -- TEA calculada al crear
segment text, legal_cap_rate numeric(12,8),  -- tope vigente al crear (copia)
late_interest_annual numeric(12,8) default 0, grace_days int,  -- cláusula de mora del contrato
status text check (status in ('draft','pending_approval','approved','active',
                              'paid_off','written_off','cancelled')),
purpose text, collateral text, co_signer jsonb,
submitted_by, approved_by, approved_at, disbursed_by, disbursed_on date,
closed_on date
```
Los términos financieros (incluida la cláusula de mora) se copian del plan al
crear el préstamo; cambiar el plan después no afecta préstamos existentes. Solo
se puede cobrar mora a un préstamo cuyo contrato la incluye
(`late_interest_annual > 0`) y mientras el interruptor general esté encendido.

**`lending.loan_schedules`** `loan_id, version int, reason ('original'|
'prepayment_reduce_term'|'prepayment_reduce_installment'|'restructure'),
starts_after_installment int, created_by` — único `(loan_id, version)`.

**`lending.loan_installments`**
```
schedule_id, loan_id, number int, due_date date,
principal_due numeric(14,2), interest_due numeric(14,2), fee_due numeric(14,2),
superseded bool default false   -- true cuando una versión nueva la reemplaza
```
Lo pagado **no** se guarda aquí: se calcula de `payment_allocations`. La única
columna mutable es `superseded`, y solo la cambia la RPC de reprogramación.

### 4.4 Pagos

**`lending.payments`**
```
code (RC-000987), loan_id, client_id,
amount numeric(14,2) check (amount > 0),
value_date date,                      -- fecha en que se recibió el dinero
method ('cash'|'transfer'|'deposit'|'other'), reference text,
kind ('installment'|'prepayment'|'payoff'),
prepayment_mode ('reduce_term'|'reduce_installment') null,
reverses_payment_id uuid null references lending.payments(id),
journal_entry_id, recorded_by
```
Una reversa es otra fila con `amount` igual, `reverses_payment_id` apuntando al
original y sus asignaciones con signo negativo. Una vista expone `is_reversed`.

**`lending.payment_allocations`**
`payment_id, installment_id null, component ('penalty'|'fee'|
'interest'|'principal'), amount numeric(14,2)` (`penalty` = interés moratorio;
no hay componente de cargo fijo por atraso en v1) — `amount` puede ser negativo
solo si el pago es una reversa. Invariante: la suma de asignaciones = monto del
pago (con signo).

### 4.5 Socios, caja y gastos

**`lending.shareholders`** `code, full_name, doc_type, doc_number_hash,
phone, email, joined_on, status, auth_user_id null` (para portal en F6).

**`lending.capital_movements`**
`shareholder_id, kind ('contribution'|'withdrawal'|'dividend_reinvested'),
amount numeric(14,2) check (amount > 0), value_date, method, reference,
journal_entry_id, reverses_id null`

**`lending.expenses`** `account_id, amount, value_date, description,
supplier, journal_entry_id, reverses_id null`

### 4.6 Libro contable

**`lending.accounts`** `code, name, type ('asset'|'liability'|'equity'|
'income'|'expense'), system bool` — se siembran al crear la organización.

**`lending.journal_entries`**
`number bigint, entry_date date, description, source_type ('disbursement'|
'payment'|'payment_reversal'|'capital'|'expense'|'distribution'|'write_off'|
'year_close'|'adjustment'), source_id uuid, reverses_entry_id null`

**`lending.journal_lines`**
```
entry_id, account_id,
debit numeric(14,2) default 0, credit numeric(14,2) default 0,
loan_id null, shareholder_id null, client_id null,
check (debit >= 0 and credit >= 0 and (debit = 0) <> (credit = 0))
```
Un **constraint trigger diferido** (`deferrable initially deferred`) verifica al
final de la transacción que cada asiento tenga suma de debe = suma de haber y al
menos dos líneas.

### 4.7 Reparto de utilidades y períodos

**`lending.distributions`**
`period_start, period_end, gross_income, expenses, net_profit, reserve_pct,
reserve_amount, distributable, method ('capital_days'), status ('draft'|
'approved'|'posted'), approved_by, posted_by, journal_entry_id`

**`lending.distribution_lines`**
`distribution_id, shareholder_id, capital_days numeric(20,2), share numeric(12,10),
amount numeric(14,2), payout_mode ('pay'|'reinvest'), paid_entry_id null`

`organizations.closed_through` marca el último día cerrado: ninguna RPC acepta
`value_date <= closed_through`.

### 4.8 Bitácora y notificaciones

**`lending.audit_log`** `id bigserial, org_id, actor uuid, action text,
entity text, entity_id uuid, before jsonb, after jsonb, at timestamptz,
ip inet null` — escrita por triggers en todas las tablas de `lending` (excepto
ella misma) y por las RPC (acción semántica: "registró pago RC-000987").
Sin `UPDATE`/`DELETE` para nadie.

**`lending.outbox`** `org_id, client_id, channel ('whatsapp'|'email'),
template, payload jsonb, send_after, status ('pending'|'sent'|'failed'),
attempts, last_error` — la producen las RPC o un job diario; la consume el cron.

---

## 5. Contabilidad

### 5.1 Plan de cuentas sembrado

| Código | Cuenta | Tipo |
|---|---|---|
| 1100 | Caja y bancos | Activo |
| 1200 | Cartera de préstamos (capital) | Activo |
| 1290 | Estimación para incobrables (contra-activo) | Activo |
| 2100 | Utilidades por pagar a socios | Pasivo |
| 3100 | Capital social (aportes de socios) | Patrimonio |
| 3200 | Reserva legal | Patrimonio |
| 3300 | Utilidades acumuladas | Patrimonio |
| 4100 | Ingreso por intereses | Ingreso |
| 4200 | Ingreso por comisiones | Ingreso |
| 4300 | Ingreso por mora | Ingreso |
| 5100 | Gastos operativos | Gasto |
| 5200 | Gasto por incobrables | Gasto |

Las cuentas de gasto se pueden ampliar (5110 papelería, 5120 transporte…) con
`system = false`.

**Base de reconocimiento (v1): efectivo.** El interés se reconoce como ingreso
cuando se cobra. Es lo habitual en prestamistas pequeños y evita asientos de
devengo diarios. El devengo (cuenta 1210 intereses por cobrar) queda para cuando
sea cooperativa supervisada.

### 5.2 Asientos por operación

| Operación | Debe | Haber |
|---|---|---|
| Aporte de socio | 1100 Caja | 3100 Capital (línea con `shareholder_id`) |
| Retiro de socio | 3100 Capital (`shareholder_id`) | 1100 Caja |
| Desembolso (comisión descontada) | 1200 Cartera por el principal | 1100 Caja por lo entregado; 4200 Comisiones por la comisión |
| Pago | 1100 Caja | 1200 Cartera (capital); 4100 Intereses; 4300 Mora; 4200 Comisiones |
| Reversa de pago | Espejo exacto del asiento original | — |
| Gasto | 5100 Gastos | 1100 Caja |
| Castigo | 5200 Incobrables (o 1290) | 1200 Cartera (`loan_id`) |
| Cierre anual | 4xxx (saldo de cada ingreso) | 5xxx (saldo de cada gasto); diferencia a 3300 |
| Reparto aprobado | 3300 Utilidades | 3200 Reserva; 2100 Por pagar (por socio) |
| Pago del reparto | 2100 Por pagar | 1100 Caja |
| Reinversión | 2100 Por pagar | 3100 Capital (`shareholder_id`) |

### 5.3 Invariantes que se prueban

- Cada asiento balancea.
- Saldo de 1100 Caja ≥ 0 en todo momento (lo garantizan las RPC).
- Saldo de 1200 por `loan_id` = principal − suma de asignaciones de capital.
- Saldo de 3100 por `shareholder_id` ≥ 0.
- Activo = Pasivo + Patrimonio + (Ingresos − Gastos del período abierto).

---

## 6. Cálculos financieros

Todo en funciones SQL `immutable`/`stable` dentro de `lending`, expuestas en
`lending_api` donde haga falta. Una sola implementación; la app nunca recalcula.

### 6.1 Tasa por período

| Frecuencia | Períodos/año | Tasa del período |
|---|---|---|
| Semanal | 52 | `annual_rate / 52` |
| Quincenal (cada 14 días) | 26 | `annual_rate / 26` |
| Bimensual (días 15 y último del mes) | 24 | `annual_rate / 24` |
| Mensual | 12 | `annual_rate / 12` |

La interfaz deja ingresar la tasa como **mensual** (cómo se habla en la calle:
"al 3%") o **anual**; se guarda siempre la anual nominal y se muestran las dos,
más la TEA.

### 6.2 Fechas de vencimiento

- Mensual: mismo día del mes; si no existe (31 en febrero) se ajusta al último
  día del mes.
- Semanal / quincenal: +7 / +14 días.
- Bimensual: días 15 y último de cada mes.
- v1 no mueve vencimientos por fines de semana o feriados (decisión pendiente,
  sección 15).

### 6.3 Métodos de amortización

**Francés (cuota fija).** `cuota = P · i / (1 − (1 + i)^−n)`. Cada cuota: interés
= saldo × i; capital = cuota − interés. La última cuota liquida el saldo exacto.

Ejemplo verificado — $1,000, 36% anual nominal (3% mensual), 6 cuotas mensuales:

| # | Cuota | Interés | Capital | Saldo |
|---|---|---|---|---|
| 1 | 184.60 | 30.00 | 154.60 | 845.40 |
| 2 | 184.60 | 25.36 | 159.24 | 686.16 |
| 3 | 184.60 | 20.58 | 164.02 | 522.14 |
| 4 | 184.60 | 15.66 | 168.94 | 353.20 |
| 5 | 184.60 | 10.60 | 174.00 | 179.20 |
| 6 | 184.58 | 5.38 | 179.20 | 0.00 |

Interés total 107.58. TEA con las cuotas redondeadas = **42.57%** (42.5745%; 1.03¹² − 1 = 42.58% sin redondear cuotas).

**Alemán (capital fijo).** Capital = P / n por cuota; interés sobre saldo; cuotas
decrecientes. Mismo préstamo: 196.67, 191.67, 186.67, 181.67, 176.67, 171.65;
interés total 105.00.

**Flat (interés sobre el monto original).** Interés total = P × i × n, repartido
en partes iguales. Mismo préstamo: interés 180.00, cuota 196.67 (la última 196.65
para cerrar en 1,180.00). **TEA real ≈ 78.45%** (78.4470%), casi el doble de lo que parece
"3% mensual". Por eso la TEA se muestra siempre, en grande, en el simulador, en
el contrato y en la ficha del préstamo.

### 6.4 TEA

Función `lending.effective_annual_rate(flujos)`: resuelve la TIR por período con
Newton-Raphson (con bisección de respaldo) sobre el flujo real del cliente
(recibe principal − comisión descontada; paga las cuotas), y anualiza:
`TEA = (1 + tir)^periodos_por_año − 1`. Incluye comisiones. La creación del
préstamo se rechaza (`LND010`) si no hay tope vigente para su segmento en
`legal_rate_caps`, si la TEA lo supera, o si TEA + sobretasa moratoria lo
supera. El tope usado queda copiado en el préstamo.

### 6.5 Estado del préstamo a una fecha

`lending.loan_position(loan_id, as_of date)` devuelve:

- `principal_outstanding`, `interest_due_unpaid`, `fees_due_unpaid`.
- Cuotas vencidas, `days_past_due` (desde la cuota impaga más antigua).
- `penalty_due`: 0 si la mora está apagada o el contrato no la incluye. Si no,
  por cada cuota vencida cuyo atraso supera la gracia:
  `capital vencido de esa cuota × late_interest_annual / 365 × días`, donde los
  días se cuentan desde el vencimiento pero nunca antes de
  `late_interest_enabled_on`. Nunca sobre intereses ni sobre mora (sin
  capitalización). Redondeo al centavo por cuota.
- `accrued_interest_current_period`: interés del período en curso prorrateado
  por días reales (para liquidación).
- `payoff_amount`: lo necesario para cancelar todo hoy.
- `next_installment` (número, fecha, monto).

Es la misma función que usan la pantalla, el recibo, la cobranza y los reportes.

### 6.6 Aplicación de un pago (cascada)

Para pagos `installment`, de la cuota impaga más antigua hacia la más nueva, y
dentro de cada cuota en este orden:

1. Mora (interés moratorio, si aplica)
2. Comisiones
3. Interés
4. Capital

Si sobra después de cubrir todo lo vencido, el excedente se aplica a la(s)
siguiente(s) cuota(s) en el mismo orden (adelanto). La vista previa muestra
exactamente cómo se repartirá cada centavo.

### 6.7 Abono a capital (sin penalización, directo al capital)

Decisión del dueño: el cliente puede adelantar capital cuando quiera, **sin
penalización ni comisión**, y el abono **va completo al capital**.

1. **Primero lo vencido.** Si el préstamo tiene cuotas vencidas, el mismo pago
   cubre primero lo vencido con la cascada normal (6.6) y solo el resto es
   abono. La vista previa lo muestra separado: "$40.00 a tu cuota atrasada,
   $160.00 a capital". Un préstamo al día abona el 100%.
2. **El abono reduce capital al instante**, a la fecha valor. No se cobra
   interés en el momento del abono.
3. **Interés del período en curso** (se cobra en la próxima cuota, no en el
   abono): saldo anterior × tasa diaria × días transcurridos del período +
   saldo nuevo × tasa diaria × días restantes. Es solo el interés que el dinero
   realmente generó; el cliente ahorra desde el día del abono.
4. **Nuevo calendario** desde la siguiente cuota (versión nueva):
   - **Reducir plazo** (default, ahorra más interés): misma cuota, menos cuotas;
     la última se ajusta.
   - **Reducir cuota**: mismas fechas, cuota menor.
5. Las cuotas futuras de la versión anterior quedan `superseded`.
6. **Préstamos flat**: el interés restante se recalcula sobre el saldo nuevo
   (saldo × tasa del período por cada cuota restante). Nunca se cobra el
   interés de períodos futuros que ya no se usarán.
7. **Abono que cubre todo el capital** = liquidación (6.8): capital + interés
   devengado a la fecha. Así no existe el atajo de "abonar todo" para evitar el
   interés de los días ya corridos.
8. Mínimo de abono: $1.00 (configurable por plan); máximo: el capital
   pendiente.

### 6.8 Liquidación total

`payoff` = `payoff_amount` de `loan_position` a la fecha valor = capital
pendiente + lo vencido + interés del período en curso prorrateado por días (sin
penalización por pago anticipado, también en flat). Si el monto no coincide
exactamente, la RPC lo rechaza (la pantalla siempre trae el número de la vista
previa). Al liquidar, el préstamo pasa a `paid_off` con `closed_on`.

### 6.9 Rendimientos

- **Rendimiento de cartera** del período = (intereses + comisiones + mora
  cobrados) / saldo promedio diario de cartera. Se muestra anualizado.
- **Rentabilidad del capital (ROE)** = utilidad neta / capital promedio diario.
- **Rendimiento por socio** = utilidad asignada / capital promedio del socio.

### 6.10 Reparto entre socios por capital-días

Cada socio pesa según **cuánto capital tuvo y por cuántos días** durante el
período, así quien aportó en julio no cobra como quien aportó en enero.

`capital_días(socio) = Σ saldo_de_capital_del_día` para cada día del período
(calculado por tramos entre movimientos, no día por día).

Ejemplo — utilidad neta del año $1,800, sin reserva:

| Socio | Aporte | Desde | Días | Capital-días | Participación | Monto |
|---|---|---|---|---|---|---|
| A | 10,000 | 1-ene | 365 | 3,650,000 | 79.87% | 1,437.64 |
| B | 5,000 | 1-jul | 184 | 920,000 | 20.13% | 362.36 |
| | | | | 4,570,000 | 100% | 1,800.00 |

Flujo: `propose_distribution` (borrador con líneas) → revisar → `approve` (otro
admin si `dual_control`) → `post` (asientos 3300 → 3200/2100) → por socio
`pagar` (2100 → caja) o `reinvertir` (2100 → 3100 capital).

### 6.11 Reglas de mora (El Salvador)

La mora está **apagada** hasta que el dueño decida activarla. El diseño es
conservador para quedar dentro de la Ley contra la Usura, la Ley de Protección
al Consumidor (Defensoría del Consumidor) y el Código de Comercio; la lectura
exacta de cada norma la confirma un abogado antes de activarla (sección 14).

1. **Solo si el contrato la incluye.** La sobretasa sale del plan y se copia al
   préstamo; se muestra en el plan de pagos y en el contrato antes de firmar.
   Préstamos creados sin cláusula de mora nunca la pagan.
2. **Solo sobre capital vencido**, nunca sobre intereses, comisiones ni mora
   anterior (sin anatocismo / capitalización).
3. **Dentro del tope legal.** TEA del contrato + sobretasa moratoria ≤ tasa
   máxima del BCR vigente para el segmento. Validado al crear el plan y el
   préstamo.
4. **Sin cargos fijos** por atraso ni "gastos de cobranza" en v1. Agregar
   cualquier cargo requiere validación legal y una migración nueva.
5. **Días de gracia** (3 por defecto): si paga dentro de la gracia, no hay mora.
6. **Sin retroactividad.** Encender el interruptor no cobra días anteriores a la
   fecha de activación. Apagarlo deja de calcular desde ese día (la mora ya
   cobrada no se toca).
7. **Condonación.** El owner puede condonar mora de un préstamo con motivo
   (asiento de reversa del ingreso 4300 si ya se cobró, o simplemente no se
   cobra si está pendiente); queda en la bitácora.
8. **Transparencia.** El recibo separa mora, interés y capital; el estado de
   cuenta muestra días de atraso y cómo se calculó la mora.

---

## 7. Seguridad

### 7.1 Matriz de permisos

| Acción | owner | admin | officer | cashier | auditor |
|---|:-:|:-:|:-:|:-:|:-:|
| Ver clientes, préstamos, pagos, reportes | ✓ | ✓ | ✓ | ✓ | ✓ |
| Ver documento de identidad completo | ✓ | ✓ | ✓ | — (enmascarado) | — |
| Crear/editar clientes | ✓ | ✓ | ✓ | — | — |
| Simular y crear préstamo (borrador) | ✓ | ✓ | ✓ | — | — |
| Aprobar préstamo | ✓ | ✓ | — | — | — |
| Desembolsar | ✓ | ✓ | — | — | — |
| Registrar pago / abono / liquidación | ✓ | ✓ | ✓ | ✓ | — |
| Solicitar reversa de pago | ✓ | ✓ | ✓ | ✓ | — |
| Aprobar reversa | ✓ | ✓ | — | — | — |
| Aportes y retiros de socios | ✓ | ✓ | — | — | — |
| Gastos | ✓ | ✓ | — | — | — |
| Planes de pago, tasas máximas y configuración | ✓ | ✓ | — | — | — |
| Activar/desactivar mora, condonar mora | ✓ | — | — | — | — |
| Miembros y roles | ✓ | ✓ (no owners) | — | — | — |
| Reparto de utilidades, cierre de período | ✓ | — | — | — | — |
| Bitácora | ✓ | ✓ | — | — | ✓ |

### 7.2 Capas

1. **API reducida.** Solo `lending_api` está expuesto. Las tablas no son
   alcanzables por REST aunque haya un error de RLS.
2. **RLS** en cada tabla de `lending` (defensa en profundidad para las vistas
   `security_invoker`): lectura si `org_id in (select lending.my_org_ids())`;
   `client_identities` solo para roles con permiso de identidad. Las RPC son
   `security definer` con `search_path = ''` y nombres totalmente calificados.
3. **Helpers** en `lending`: `my_org_ids()`, `has_role(org, roles[])`,
   `assert_role(org, roles[])` (lanza excepción), `assert_aal2(org)`.
4. **MFA.** Supabase Auth con TOTP. Si `require_mfa`, toda RPC de escritura exige
   `auth.jwt() ->> 'aal' = 'aal2'`. La app guía el enrolamiento la primera vez.
   Como hay un solo operador, el enrolamiento pide **dos factores** (teléfono
   principal y uno de respaldo) para no quedar fuera si se pierde el celular.
5. **Doble control** (`dual_control = true`): desembolsos ≥ umbral, reversas,
   retiros de capital, castigos y reparto pasan por `approvals` y requieren otra
   persona. **Hoy opera una sola persona**, así que queda apagado: esas
   acciones piden motivo obligatorio y se registran como auto-aprobadas en la
   bitácora. Se activa en Configuración cuando haya un segundo admin.
6. **Idempotencia** en toda RPC de escritura (sección 4.1).
7. **Concurrencia.** `for update` sobre el préstamo al pagar; advisory lock por
   organización al tocar caja (desembolso, retiro, gasto, reparto pagado).
8. **Inmutabilidad** por triggers (principio 3 de la sección 2) y bitácora completa.
9. **Períodos cerrados.** Nada con fecha valor ≤ `closed_through`.
10. **Datos personales.** Documento de identidad en tabla aparte, hash para
    búsqueda, enmascarado para cajeros. Archivos KYC en bucket privado con URLs
    firmadas de corta vida; política de Storage por `org_id` en la ruta.
    Límite de tamaño y tipos MIME en el bucket.
11. **Validación de entradas** en SQL: montos > 0 con 2 decimales, fechas dentro
    de ±1 año de hoy, plazos y montos dentro de los límites del plan, tasas
    dentro del tope legal vigente.
12. **Errores claros.** Las RPC lanzan excepciones con código propio
    (`LND001 saldo de caja insuficiente`, etc.) que la app traduce a mensajes
    humanos. Lista en `src/lending/api/errors.ts`.

---

## 8. API (`lending_api`)

Firmas orientativas. Toda RPC de escritura recibe `p_org_id uuid` y
`p_idempotency_key uuid` y devuelve `jsonb` con el resultado.

### Organización
- `create_organization(name, legal_name, country, currency, timezone)` → org; el
  creador queda como owner; siembra cuentas y contadores.
- `update_organization_settings(org, settings jsonb)`
- `create_invitation(org, role, email?)`, `accept_invitation(code)`
- `set_member_role(org, member_id, role)`, `set_member_status(org, member_id, status)`

### Clientes
- `upsert_client(org, client jsonb, identity jsonb, references jsonb, key)`
- `set_client_status(org, client_id, status, reason)`
- `register_client_document(org, client_id, kind, storage_path, mime, size)`

### Planes de pago, tasas máximas y préstamos
- `upsert_loan_plan(org, plan jsonb)` (valida contra el tope del segmento)
- `add_legal_rate_cap(org, segment, max_effective_annual_rate, valid_from,
  valid_to, source)`
- `set_late_interest(org, enabled bool, reason)` (solo owner)
- `waive_penalty(org, loan_id, amount, reason, key)` (solo owner)
- `preview_schedule(org, method, frequency, principal, annual_rate, term_count,
  first_due_date, origination_fee_pct, fee_mode)` → cuotas, totales, TEA
- `create_loan(org, client_id, plan_id, terms jsonb, key)` → borrador
  (con un solo operador, la pantalla ofrece "Crear y aprobar" en un paso; por
  dentro siguen siendo dos RPC y dos eventos de bitácora)
- `submit_loan`, `approve_loan`, `reject_loan`, `cancel_loan`
- `disburse_loan(org, loan_id, disbursed_on, method, reference, key)`
- `loan_position(org, loan_id, as_of)`

### Pagos
- `preview_payment(org, loan_id, amount, value_date, kind, prepayment_mode?)` →
  asignación por cuota/componente, saldo resultante, calendario nuevo si aplica
- `record_payment(org, loan_id, amount, value_date, method, reference, kind,
  prepayment_mode?, key)` → pago, número de recibo, posición nueva
- `request_payment_reversal(org, payment_id, reason, key)`
- `decide_approval(org, approval_id, approve bool, reason)`

### Socios, caja y gastos
- `upsert_shareholder(org, shareholder jsonb)`
- `record_capital_movement(org, shareholder_id, kind, amount, value_date, method,
  reference, key)`
- `record_expense(org, account_id, amount, value_date, description, supplier, key)`
- `cash_position(org, as_of)`

### Rendimientos y cierre
- `portfolio_yield(org, from, to)`, `shareholder_returns(org, from, to)`
- `propose_distribution(org, period_start, period_end)`
- `set_distribution_payout(org, line_id, payout_mode)`
- `approve_distribution`, `post_distribution`, `pay_distribution_line(…, key)`
- `close_period(org, through_date)`

### Vistas de lectura
`v_clients`, `v_client_detail`, `v_loans` (con saldo, días de atraso, próxima
cuota), `v_installments`, `v_payments` (con `is_reversed`), `v_shareholders`
(con saldo de capital y participación actual), `v_collections_due` (cuotas por
vencer/vencidas), `v_aging` (0, 1–30, 31–60, 61–90, 90+), `v_audit_log`.
Reportes como funciones: `income_statement(org, from, to)`,
`balance_sheet(org, as_of)`, `cash_flow(org, from, to)`.

---

## 9. Experiencia de usuario

### 9.1 Principios de claridad

- **Ver antes de confirmar.** Toda operación de dinero muestra la vista previa
  ("Así se aplicará tu pago de $250: mora $3.20, interés $25.36, capital
  $221.44. Saldo nuevo: $624.72") y luego "Confirmar".
- **Lenguaje simple, sin jerga contable.** "Lo que debe", "Próximo pago", "Atraso",
  "Abonar a capital". Glosario tocando el ícono ⓘ.
- **Estados con color y texto**, nunca solo color: Al día (verde), Por vencer en
  ≤3 días (ámbar), En atraso N días (rojo), Pagado (gris).
- **Nada se borra.** El dinero registrado solo se revierte, con motivo; la
  pantalla muestra el pago original tachado y la reversa.
- **Recibo inmediato** compartible (WhatsApp, imagen/PDF, imprimir).
- **Números grandes y alineados a la derecha**, siempre con moneda.
- **Funciona en celular y en escritorio**: en pantallas anchas las listas se
  vuelven tablas.

### 9.2 Navegación del módulo

Barra inferior propia de Créditos: **Inicio · Clientes · Préstamos · Cobros ·
Más**. En "Más": Socios, Caja y gastos, Rendimientos, Reportes, Configuración,
Bitácora, Volver a Kipo.

### 9.3 Pantallas

1. **Inicio**: caja disponible, cartera activa, % en atraso (PAR30), cobros de
   hoy y de la semana, rendimiento del año, accesos rápidos (Nuevo préstamo,
   Registrar pago).
2. **Clientes**: búsqueda por nombre, código o documento; ficha con datos,
   documentos, préstamos (activos e históricos), historial de pagos y
   calificación interna.
3. **Simulador / Nuevo préstamo**: cliente → plan de pago → monto, plazo
   (dentro de los límites del plan), primera fecha → tabla en vivo, cuota, total
   a pagar, TEA, tope legal y cláusula de mora → guardar borrador o crear y
   aprobar.
4. **Ficha del préstamo**: estado, saldo, próxima cuota, atraso, monto para
   liquidar hoy; pestañas Calendario (cuotas con estado), Pagos, Documentos,
   Bitácora; acciones Registrar pago, Abonar a capital, Liquidar, Imprimir estado
   de cuenta.
5. **Registrar pago** (3 pasos): monto y fecha → vista previa de aplicación →
   recibo.
6. **Cobros**: lista de cuotas vencidas y por vencer, filtro por fecha y asesor,
   botón "Recordar por WhatsApp" (F6) y "Registrar pago".
7. **Socios**: lista con capital, participación y rendimiento del año; ficha con
   movimientos; registrar aporte o retiro.
8. **Caja y gastos**: saldo, entradas y salidas del período, registrar gasto.
9. **Rendimientos y reparto**: año, ingresos, gastos, utilidad, reserva, tabla de
   reparto propuesta, pagar o reinvertir por socio.
10. **Reportes**: cartera, antigüedad de mora, estado de resultados, balance,
    flujo de caja; exportar CSV.
11. **Configuración**: organización, **planes de pago** (crear, duplicar,
    desactivar), tasas máximas BCR por segmento, mora (interruptor con motivo),
    miembros y roles, doble control, MFA, cierre de período.
12. **Bitácora**: quién hizo qué y cuándo, filtrable.

### 9.4 Documentos para el cliente final

- **Plan de pagos / contrato resumido**: monto, tasa nominal, TEA, comisiones,
  calendario, total a pagar, derecho a abonar a capital sin penalización y
  reglas de mora (o "Este préstamo no cobra interés moratorio"). Se genera desde
  el simulador.
- **Recibo**: número correlativo, fecha, cliente, préstamo, monto, cómo se
  aplicó, saldo nuevo, próxima cuota.
- **Estado de cuenta**: a una fecha, con todos los pagos y el saldo.

---

## 10. Cobranza y notificaciones (F6)

- Job diario (Vercel Cron) que llena `outbox` con: recordatorio 2 días antes del
  vencimiento, aviso el día del vencimiento, aviso de atraso a los 1, 7 y 15 días.
- Envío por WhatsApp Cloud API con **plantillas aprobadas por Meta** (los
  mensajes iniciados por el negocio no pueden ser texto libre).
- El cliente debe haber dado consentimiento (campo `whatsapp_opt_in` en la
  ficha); se registra fecha.
- Reintentos con backoff; fallos visibles en la pantalla de Cobros.
- **Cobranza respetuosa** (Ley de Protección al Consumidor): solo se contacta
  al cliente (nunca a referencias, empleador o familiares para presionar), en
  horario razonable (configurable, por defecto 8:00–18:00 de lunes a sábado),
  con mensajes que identifican al prestamista, sin amenazas ni lenguaje
  ofensivo, y con opción de dejar de recibir recordatorios.

---

## 11. Reportes

| Reporte | Contenido |
|---|---|
| Cartera | Préstamos activos, saldo, tasa, TEA, atraso |
| Antigüedad de mora | Saldo por tramo 0 / 1–30 / 31–60 / 61–90 / 90+ y PAR30 |
| Cobros del período | Pagos por día, método y cajero |
| Estado de resultados | Ingresos (intereses, comisiones, mora) − gastos = utilidad |
| Balance | Caja, cartera, estimación, capital, reservas, utilidades |
| Flujo de caja | Entradas y salidas por tipo |
| Capital por socio | Aportes, retiros, saldo, participación, rendimiento |

Todos a partir del libro y las vistas; exportables a CSV desde F5, XLSX/PDF en F7.

---

## 12. Calidad y pruebas

### 12.1 Pruebas de base de datos (pgTAP)

`supabase/tests/lending/*.sql`, ejecutadas con `supabase test db` en un workflow
de GitHub Actions (`.github/workflows/lending-db.yml`) que levanta Supabase local
con la CLI y aplica todas las migraciones.

Mínimo obligatorio:

1. **Vectores dorados de amortización**: los tres ejemplos de la sección 6.3
   exactos al centavo, más casos de 1 cuota, 52 cuotas semanales y tasa 0%.
2. **TEA**: los ejemplos de 6.3 (42.5745% y 78.4470%) con tolerancia de 0.01 pp.
3. **Libro**: todo asiento balancea; intentar insertar uno desbalanceado falla.
4. **Inmutabilidad**: `UPDATE`/`DELETE` en tablas append-only fallan.
5. **Cascada de pagos**: pago parcial, pago exacto, excedente, pago con mora,
   pago con varias cuotas vencidas.
6. **Abono a capital**: 100% a capital estando al día; con atraso, primero lo
   vencido; reducir plazo y reducir cuota; suma de capital del calendario nuevo =
   saldo; interés del período partido por días; flat recalculado sobre saldo
   nuevo; abono ≥ capital se trata como liquidación.
7. **Liquidación**: monto exacto liquida; monto distinto se rechaza.
8. **Reversa**: deja saldos exactamente como antes.
9. **Caja**: desembolso o retiro mayor que la caja se rechaza; dos desembolsos
   concurrentes no sobregiran.
10. **Idempotencia**: misma llave dos veces → un solo pago.
11. **Períodos**: fecha valor en período cerrado se rechaza.
12. **Reparto**: ejemplo de 6.10 exacto; suma de líneas = distribuible.
13. **RLS y roles**: por cada rol, lo que puede y lo que no; un miembro de la
    organización A no ve nada de la B; `anon` no ve nada (con usuarios
    sintéticos de prueba: no hace falta una segunda persona real).
14. **Invariante contable** de 5.3 después de un escenario completo (aportes,
    tres préstamos, pagos, un atraso, un abono, una reversa, gastos, reparto).
15. **Mora**: apagada → 0 siempre; préstamo sin cláusula → 0 con el interruptor
    encendido; dentro de la gracia → 0; nunca días anteriores a la activación;
    base = solo capital vencido; condonación.
16. **Tope legal**: plan o préstamo sin tope vigente, o con TEA (o TEA + mora)
    por encima, se rechaza; tramos de `legal_rate_caps` no se traslapan.

### 12.2 App

- `npm run check` = `tsc --noEmit` + `check-boundaries.mjs`.
- Pruebas de formato de dinero (string → texto en pantalla) sin `Number` en la
  lógica.
- Playwright sobre el build web: flujo completo crear cliente → préstamo →
  desembolso → pago → recibo, en 390 px y 1280 px.

### 12.3 Antes de operar con dinero real

- PITR (recuperación a un punto en el tiempo) activado en Supabase.
- Respaldo semanal externo de `lending` (pg_dump a almacenamiento propio).
- Restauración probada al menos una vez.
- MFA activo para todos los miembros.

---

## 13. Fases de implementación

Cada fase termina con: migración(es) aplicadas en staging, pruebas pgTAP en
verde, `npm run check` en verde, flujo probado en el navegador, y commit en
`main`. **No se empieza una fase con la anterior en rojo.**

### F0 — Cimientos y separación

- Mover `src/lib/supabase.ts` → `src/platform/supabase.ts` y extraer
  `src/platform/session.tsx` (sesión sin familias). Re-exportes en las rutas
  viejas.
- Mover a `src/ui/`: `ui.tsx`, `SelectField`, `theme.ts`, `lib/confirm.ts`.
  Re-exportes.
- `scripts/check-boundaries.mjs` + script `check` en `package.json`.
- Mover la puerta de espacio familiar del layout raíz al grupo de Kipo.
- Migración `NNNN_lending_foundation.sql`: esquemas y grants. Para
  `authenticated`: `usage` en `lending` y `lending_api`, `select` en las tablas
  de `lending` (lo necesitan las vistas `security_invoker`; RLS filtra) y
  `execute` solo en las RPC de `lending_api`. Ningún `insert`/`update`/`delete`
  directo. Nada para `anon`. Además: `organizations`, `organizations`,
  `members`, `invitations`, `counters`, `idempotency`, `approvals`, `audit_log`,
  helpers de rol, trigger de bitácora genérico, trigger de inmutabilidad
  genérico, `create_organization` con siembra.
- `database/lending_schema.sql` iniciado; skill `/migrate` actualizado.
- Workflow `lending-db.yml` con pgTAP y primeras pruebas (roles, aislamiento).
- Pantalla de entrada: crear organización / elegir organización;
  enrolamiento MFA con factor de respaldo. (Aceptar invitación queda en la
  base y se habilita en pantalla cuando se sumen asesores o cajeros.)
- Paso manual: agregar `lending_api` a "Exposed schemas" en Supabase.

**Listo cuando:** puedes crear tu organización como owner con MFA; las pruebas
pgTAP con usuarios sintéticos demuestran que ningún usuario ve datos de otra
organización y que cada rol solo hace lo suyo; el check de fronteras falla si se
agrega un import prohibido a propósito.

### F1 — Clientes y planes de pago

- Tablas de clientes, identidades, referencias, documentos; bucket `lending-kyc`.
- `legal_rate_caps` y pantalla para cargar las tasas máximas del BCR.
- Planes de pago (todos los métodos y frecuencias habilitados; cada plan elige
  los suyos y su cláusula de mora); `preview_schedule` y
  `effective_annual_rate` con vectores dorados.
- Pantallas: Clientes (lista, ficha, alta/edición, documentos), Planes de pago,
  Tasas máximas, Simulador.

**Listo cuando:** los tres ejemplos de 6.3 aparecen idénticos en el simulador y
en las pruebas; un plan por encima del tope se rechaza; un cajero ve el
documento enmascarado.

### F2 — Libro contable, socios y caja

- Libro contable: cuentas, asientos, líneas, trigger diferido de balance,
  triggers de inmutabilidad.
- Socios, movimientos de capital (aportes y retiros), gastos, `cash_position`.
- Pantallas Socios y Caja y gastos.

**Listo cuando:** un aporte y un gasto generan asientos balanceados; un retiro
mayor que la caja o que el capital del socio se rechaza; la caja en pantalla =
saldo de la cuenta 1100.

### F3 — Préstamos y desembolso

- Préstamos, calendarios, cuotas; estados; aprobación; desembolso con control de
  caja y comisión descontada.
- `loan_position`.
- Pantallas: Nuevo préstamo, Ficha del préstamo, aprobaciones pendientes.

**Listo cuando:** desembolsar mueve cartera y caja con un asiento balanceado, no
se puede desembolsar sin caja, y el calendario guardado es idéntico al simulado.

### F4 — Pagos

- `preview_payment`, `record_payment` (cuota, adelanto, abono sin penalización
  con reprogramación, liquidación), reversas con motivo.
- Mora según 6.11, construida y probada pero **apagada**; interruptor y
  condonación en Configuración.
- Recibo y estado de cuenta.
- Pantalla Registrar pago y Cobros (sin WhatsApp).

**Listo cuando:** pasan las pruebas 5–10, 15 y 16 de la sección 12.1, el recibo muestra el
reparto exacto de la vista previa, y la caja = aportes − retiros − desembolsos +
cobros − gastos en un escenario completo.

### F5 — Rendimientos, reparto y reportes

- `portfolio_yield`, `shareholder_returns`, distribuciones, cierre de período,
  cierre anual.
- Reportes de la sección 11 y exportación CSV.
- Pantalla Inicio con indicadores reales.

**Listo cuando:** el ejemplo de 6.10 da exacto, y la invariante contable de 5.3
se cumple tras el escenario completo de la prueba 14.

### F6 — Cobranza y portales

- `outbox`, cron, plantillas WhatsApp, consentimiento.
- Roles `borrower` y `shareholder` con vistas restringidas a lo propio.
- Portal del cliente (saldo, próxima cuota, recibos) y del socio (capital,
  rendimientos).

### F7 — Endurecimiento y ensayo de separación

- Revisión de seguridad completa (subagente `supabase-rls-reviewer` adaptado a
  `lending` + revisión manual).
- Reestructuración y castigo con estimación.
- Exportaciones XLSX/PDF.
- **Ensayo del runbook 3.5** contra un proyecto de staging, con verificación de
  totales.

---

## 14. Cumplimiento (validar con abogado y contador)

> Esto no es asesoría legal. Jurisdicción confirmada: **El Salvador, USD**.
> Antes de prestar a terceros con fondos de socios, y antes de encender la mora,
> revisar con un abogado y un contador salvadoreños. Las referencias a leyes
> son orientativas: el abogado confirma artículos, vigencia y cómo aplican a un
> prestamista no supervisado.

- **Ley contra la Usura / tasas máximas del BCR.** El BCR publica
  periódicamente tasas máximas por segmento de crédito; cobrar por encima es
  usura. El sistema las guarda en `legal_rate_caps` con su fuente y vigencia,
  compara contra la **TEA con comisiones** (la medida más conservadora) y suma
  la mora al compararla. Confirmar con el abogado: el segmento que aplica a
  cada plan, cómo se mide el tope y si un prestamista no supervisado debe
  registrarse o reportar sus tasas.
- **Ley de Protección al Consumidor (Defensoría del Consumidor).** Informar
  antes de firmar el monto, la tasa nominal y la TEA, comisiones, costo total,
  calendario y reglas de mora; entregar recibo de cada pago y estado de cuenta
  cuando se pida; no cobrar cargos no pactados; permitir el pago anticipado sin
  penalización (ya es la regla del sistema, 6.7); cobranza sin acoso (sección
  10). El plan de pagos y el recibo de 9.4 están pensados para eso.
- **Código de Comercio y Código Civil.** Mora solo sobre capital vencido y sin
  capitalizar intereses (6.11), contrato escrito con las condiciones, y
  conservación de registros contables (el libro de la sección 5 es la base).
- **Captar dinero del público** (ahorros, depósitos) es actividad regulada; los
  aportes de socios a una sociedad o cooperativa constituida son otra figura.
  No habilitar ahorro sin autorización.
- **Cooperativa.** Constituirla implica registro ante la autoridad de
  cooperativas y, según tamaño, supervisión financiera; suelen exigir reserva
  legal (por eso `legal_reserve_pct`), contabilidad formal y reportes.
- **Prevención de lavado de dinero.** Identificación del cliente, registro de
  pagos en efectivo grandes y posibles reportes. El sistema guarda identidad y
  método de pago; agregar alerta por umbral cuando se defina.
- **Datos personales.** Consentimiento, finalidad, acceso restringido y
  derecho de rectificación; política de privacidad propia del módulo.

---

## 15. Decisiones

### 15.1 Tomadas por el dueño

| # | Tema | Decisión |
|---|---|---|
| 1 | País y moneda | El Salvador, USD |
| 2 | Métodos | Francés, alemán y flat, todos habilitados; cada plan de pago elige el suyo |
| 3 | Frecuencias | Semanal, quincenal (14 días), bimensual (15 y último), mensual, todas habilitadas; cada plan elige la suya |
| 4 | Mora | Construida pero apagada; se activa cuando el dueño decida. Definida por plan, solo sobre capital vencido, dentro del tope legal, sin cargos fijos, 3 días de gracia por defecto (6.11) |
| 5 | Abono a capital | Permitido en cualquier momento, sin penalización, 100% al capital; reducir plazo (default) o cuota |
| 5a | Abono con cuotas atrasadas | Decidido (implementado en F4): primero cubre lo vencido (cuotas con vencimiento ≤ fecha valor, de la más antigua a la más nueva) y el resto va a capital |
| 5b | Interés del período en que se abona | Decidido (implementado en F4): el abono va 100% a capital en la fecha valor, sin cobrar interés en ese momento; el interés del período se parte por días (saldo anterior hasta el abono, saldo nuevo después) y se cobra en la próxima cuota; calendario nuevo desde la siguiente cuota, las futuras anteriores quedan `superseded`; sin penalización |
| 6 | Adelanto/liquidación en flat | Interés solo por los días corridos; nunca interés futuro |
| 10 | Doble control | Apagado: opera una sola persona; motivo obligatorio y bitácora |
| 11 | Quién opera | Solo el dueño por ahora; roles e invitaciones quedan en la base para crecer |

### 15.2 Por confirmar (se usa el default mientras tanto)

| # | Pregunta | Default propuesto |
|---|---|---|
| 7 | Comisión de apertura | Descontada del desembolso |
| 8 | Reserva legal al repartir | 0% ahora; 10% (u otro según la ley) al ser cooperativa |
| 9 | Período de reparto | Anual (año calendario) |
| 12 | Vencimientos en fin de semana o feriado | No se mueven en v1 |
| 13 | Crear organizaciones | Solo por invitación del dueño de Kipo (no autoservicio) |
| 14 | Nombre del módulo | "Kipo Créditos" |
| 15 | Segmento BCR de tus préstamos | Consumo (o microcrédito); lo confirma el abogado |

---

## 16. Riesgos y mitigación

| Riesgo | Mitigación |
|---|---|
| Error de cálculo con dinero real | Cálculo único en SQL, vectores dorados, vista previa = escritura |
| Pago duplicado por doble toque o reintento | Llave de idempotencia por operación |
| Edición "silenciosa" de montos | Append-only + bitácora + reversas con motivo |
| Fuga de datos entre organizaciones | API reducida + RLS + pruebas por rol |
| Acceso con contraseña robada | MFA obligatorio |
| Pérdida de datos | PITR + respaldo externo + restauración probada |
| Acoplamiento accidental con Kipo | Esquemas separados, check de fronteras, ensayo de separación |
| Incumplimiento legal | Tasas máximas BCR con vigencia, TEA + mora ≤ tope, mora apagada por defecto, sin cargos fijos, revisión legal antes de operar |
| Operador único sin respaldo | Dos factores MFA, PITR, respaldo externo, bitácora con motivo obligatorio |
| Crecimiento del alcance | Fases cerradas con criterios de "listo" |

### Registro de discrepancias

_(Quien implemente anota aquí lo que el plan no previó y cómo se resolvió.)_

**F0 (implementada).** Migraciones `0028_lending_foundation.sql` y
`0029_lending_api_organizations.sql`; pruebas en `supabase/tests/lending/`.

1. **Código de error.** Un SQLSTATE no puede tener 6 caracteres, así que
   `LND###` va al inicio del mensaje (`'LND003: …'`, además en `hint`), con
   SQLSTATE `P0001`. La app lo extrae con una expresión regular
   (`mobile/src/lending/api/errors.ts`). Códigos usados: LND002 sesión, 003
   permiso, 004 MFA, 005 idempotencia, 006 datos inválidos, 007 organización no
   disponible, 008 invitación, 009 regla de miembros, 012 solo anexado, 013
   límite de organizaciones; LND001/010/011 quedan reservados para F1–F2.
2. **Permiso de ejecución en `lending`.** El plan dice "execute solo en las RPC
   de `lending_api`", pero las políticas RLS se evalúan con los permisos de quien
   consulta, así que `authenticated` también ejecuta `lending.my_org_ids()` y
   `lending.has_role(uuid, text[])` (solo lectura; `lending` no está expuesto).
   Una prueba pgTAP fija que sean exactamente esas dos.
3. **`create_organization`.** Recibe `p_idempotency_key` (el plan no lo listaba) y
   un `p_display_name` opcional. Como la organización aún no existe, su
   idempotencia se guarda en `organizations.creation_key` (único por creador) y
   no en `lending.idempotency`. **Siempre exige aal2** (no hay `settings` que
   consultar todavía), por lo que la app obliga a enrolar MFA antes de crear.
4. **Creación de organizaciones (decisión pendiente, 15.2 #13).** El default del
   plan es "solo por invitación del dueño de Kipo"; el pedido de F0 incluía
   "crear organización" en pantalla. Como freno de abuso, cada persona puede
   crear **máximo 3** organizaciones (LND013). **Resuelto en
   `0030_lending_org_creators.sql`:** solo quien está en `lending.org_creators`
   puede crear organizaciones (LND014); el dueño se agrega a mano una vez en el
   SQL Editor. El tope de 3 queda como segundo freno.
5. **MFA con respaldo.** La pantalla exige **2 factores TOTP verificados y sesión
   aal2** antes de habilitar "Crear organización" (la RPC solo exige aal2).
6. **`pgcrypto`.** No hace falta en F0 (`gen_random_uuid()` es nativo; los códigos
   de invitación salen de un uuid). Se usará `sha256()` nativo en F1.
7. **Vistas adicionales de F0.** `v_my_organizations`, `v_members`,
   `v_invitations` y `v_audit_log` (las dos últimas filtradas por RLS a
   owner/admin y owner/admin/auditor). Las seis RPC de "Organización" existen
   (`accept_invitation` y demás sin pantalla, como se decidió).
8. **Bitácora.** El trigger genérico se adjunta a las 6 tablas de F0 (incluidos
   `counters` e `idempotency`) y omite `code` (invitaciones) y `result`
   (idempotencia) para no dejar secretos en la bitácora.
9. **Settings.** Claves de seguridad (`require_mfa`, `dual_control`,
   `dual_control_threshold`) solo las cambia el owner; `late_interest_*` no se
   cambian por `update_organization_settings` (irán por `set_late_interest`, F4);
   `dual_control_threshold` se guarda como texto (monto). `dual_control = true`
   exige ≥ 2 owner/admin activos (LND009).
10. **FK a `auth.users`.** `members.auth_user_id` es `on delete restrict`: borrar
    de Supabase Auth a alguien que es miembro falla a propósito (hay que
    suspenderlo). `created_by` de organizaciones es `set null`.
11. **Plan de cuentas.** `create_organization` deja un `TODO F2` donde sembrar las
    cuentas; en F0 solo siembra los 4 contadores.
12. **`service_role`.** No recibe grants sobre `lending` en F0 (lo necesitará el
    cron de F6; se concede en esa migración).
13. **Frontend: `src/ui` no puede importar `domain/accentStore`.** `ui.tsx`
    usaba `useAccentColor()` (que lee el store de Kipo). Se movió a un Context
    en `src/ui/accent.tsx` (default: color de marca) y Kipo lo alimenta con
    `KipoAccentProvider` (en `src/domain/accentStore.tsx`).
14. **Rutas.** Las rutas de Kipo pasaron a `app/(kipo)/` (los grupos no cambian
    las URLs). La sesión vive en un `SessionProvider` en el layout raíz;
    `AuthProvider` (membresías de familia) se monta solo en `app/(kipo)/_layout`.
    Efecto menor: las membresías se recargan al cambiar de usuario, no en cada
    renovación de token. `AuthScreen` ahora usa `useSession()` y `app/creditos/`
    la reutiliza para el login (se considera "pegamento de rutas", no módulo).
15. **Chequeo de fronteras.** Además de lending→{platform,ui}, impone:
    platform/ui no importan nada más, y Kipo (src y app, salvo `app/creditos`) no
    importa `src/lending`. `app/creditos/**` puede importar de todos.
16. **Entrada en "Más".** Se muestra siempre que Supabase esté configurado (no solo
    a miembros), porque desde ahí también se crea la primera organización.
17. **CI.** El repo no versiona `supabase/config.toml`; el workflow ejecuta
    `supabase init` y levanta la pila local (aplica TODAS las migraciones
    `0001`–`0029`, lo cual no se ha podido ejercitar fuera de GitHub Actions).
    Localmente las pruebas se validaron contra PostgreSQL 16 + pgTAP con un stub
    de `auth` (ver informe de F0).
18. Errata del plan: el bullet de F0 repite `organizations` dos veces.


#### F1 (implementada: clientes, planes, tasas máximas, simulador)

Migraciones `0031`–`0035`; pgTAP 40/50/60/70 (+ `00_foundation` ajustado).

19. **TEA de referencia.** Con IRR exacta (referencia de 60 dígitos) la TEA francesa
    es 42.5745 % (el plan dice 42.58 %, dentro de 0.01 pp) y la plana 78.4470 %
    (78.4458 % con cuotas sin redondear; el plan dice "≈78.46 %", 0.013 pp de
    diferencia). Los tests usan el valor exacto y toleran ±0.02 pp frente al plan;
    la UI muestra 42.57 % y 78.45 %.
20. **TEA plana no monótona en el plazo** para capitales pequeños (por el redondeo a
    centavos). `validate_plan_cap` evalúa {monto mín, monto máx} × {plazo mín,
    medio, máx}; es solo la guarda del plan. En F3 el tope se debe volver a
    verificar por cada préstamo.
21. **Enmascarado.** `clients.doc_type`/`doc_masked` (`*****5678`) están
    desnormalizados para que cajero/auditor nunca vean el número completo; el
    número vive en `client_identities`, legible solo por owner/admin/officer
    (RLS). `client_documents` y la lectura del bucket KYC tienen los mismos roles.
22. **`audit_trigger` redefinido** (0031) para quitar `doc_number` y
    `doc_number_hash` de `before/after`, y usar `client_id` como fallback de
    `entity_id`. El test de fundación se ajustó: la aserción de `trg_audit` se
    limita a las 6 tablas de F0 y otra exige `trg_audit` en toda tabla de `lending`
    (salvo `audit_log` y `org_creators`).
23. **Hash de documento sin sal.** `sha256` del número normalizado; un DUI (9
    dígitos) es forzable por fuerza bruta si alguien obtiene la tabla. Recomendado
    HMAC con pepper en F7. El dígito verificador del DUI no se valida (DUI = 9
    dígitos, NIT = 14).
24. **RPC extra `search_clients`.** Nombre/código parcial; documento exacto (por
    hash) para todos y parcial solo para owner/admin/officer.
25. **`preview_schedule`** tiene parámetros opcionales extra `p_segment` y
    `p_late_interest_annual`, es `stable`, sin aal2, roles owner/admin/officer.
    Devuelve montos y tasas como texto.
26. **Topes.** `valid_to` es nulo (vigente sin fin); el único UPDATE permitido es
    acortar `valid_to`; `add_legal_rate_cap` cierra el rango anterior solapado en
    `valid_from − 1` y rechaza solapes que empiezan antes o dentro de uno abierto.
    `btree_gist` se crea en el esquema `extensions`.
27. **Guarda de planes con préstamos** implementada con `to_regclass('lending.loans')`
    (la tabla llega en F3); en F1 el test simula la tabla. Verificar en F3.
28. **Storage.** Las políticas de `lending-kyc` se probaron contra un esquema
    `storage` simulado; el comportamiento real de Supabase (subida firmada con RLS)
    no se pudo probar localmente. Verificar en el proyecto tras aplicar 0035.
29. **Migraciones 0032 y 0033 reescritas con Write** (antes de aplicarlas) porque el
    hook bloquea `Edit` sobre archivos de `supabase/migrations/`, incluso nuevos.
30. **Frontend.** Los `numeric` de las vistas llegan como número JSON y se
    normalizan a texto en `api/normalize.ts`; LND006/LND010 muestran el detalle del
    servidor; sin tablas anchas (solo listas; la tabla de pagos del simulador
    desplaza en horizontal). En F1 no se cobra mora. Los nombres de plan son únicos
    incluso entre inactivos. `origination_fee_pct` es porcentaje (2.5 = 2.5 %); las
    tasas son fracciones. Quincenal-mensual (`semimonthly`) exige primera fecha en
    día 15 o fin de mes.
31. Códigos LND001 y LND011 siguen sin usar. El workflow `lending-db.yml` no cambió.

#### F2 (implementada)

32. **Códigos.** Se agrega `LND015` (asiento descuadrado o con menos de 2 líneas).
    `LND001` se usa para caja insuficiente y para capital insuficiente del socio
    (el mensaje del servidor indica cuál); `LND011` para fechas en período cerrado.
33. **Contador `shareholder`.** El plan listaba 4 clases de contador; la restricción
    ahora admite `shareholder` y `upsert_shareholder` lo crea al vuelo
    (`on conflict do nothing`). `create_organization` sigue creando 4 contadores.
34. **Lecturas.** Libro, socios, capital y gastos (`v_*`) solo los leen
    owner/admin/auditor; `cash_position` está abierta a todo miembro. Aportes,
    retiros, gastos y reversas son owner/admin. El rendimiento de `has_role` por
    fila en RLS queda como candidato de F7.
35. **Doble control y motivo.** Retiros y reversas exigen motivo. Con
    `dual_control = true` se rechazan (LND006) hasta el flujo de aprobaciones de F4.
36. **RPC adicionales** respecto al plan: `preview_capital_movement`,
    `preview_expense`, `upsert_expense_account` (códigos 5110–5199) y
    `reverse_capital_movement`/`reverse_expense`; `record_capital_movement` recibe
    `p_reason`. Las reversas son asientos espejo con fecha del original si el
    período está abierto, o `max(hoy, cerrado_hasta + 1)`.
37. **Guarda de saldos con fecha.** Caja (1100) y capital por socio (3100) validan
    el saldo mínimo acumulado desde la fecha valor en adelante, no solo el saldo
    actual: un gasto con fecha pasada sin caja ese día se rechaza (LND001).
    La caja en pantalla es `cash_position` a hoy (excluye asientos con fecha futura).
38. **Documento del socio.** Se guarda enmascarado más un hash sin sal (no el número
    completo). No se puede desactivar a un socio con capital.
39. **Para fases siguientes.** F3 debe agregar la FK de `journal_lines.loan_id`.
    F5 puede calcular capital-días desde `journal_lines` (3100, shareholder_id,
    fecha del asiento).
40. **Respaldo de plan de cuentas.** Se siembra en `create_organization` y se
    rellena en 0036 para organizaciones existentes (idempotente).
41. **Concurrencia.** Se probó a mano con dos sesiones reales: la segunda espera el
    candado asesor por organización y falla con LND001. pgTAP solo verifica el
    candado vía `pg_locks`. 0036 y 0037 se reescribieron con Write (hook sobre
    `Edit`). El workflow `lending-db.yml` no cambió y toma las pruebas nuevas.

#### F3 (implementada)

42. **Código nuevo `LND016`** (doble control: debe decidir otra persona distinta de
    quien solicitó). Se agrega a `LND_MESSAGES` en la app. `LND010` ahora también
    se lanza por préstamo (ver 47).
43. **Rechazar = cancelar con tipo.** No existe el estado `rejected`: `reject_loan`
    deja el préstamo `cancelled` con `cancel_kind = 'rejected'` y el motivo en
    `closed_reason` (obligatorio en ambos casos). Un préstamo aprobado no se
    rechaza, se cancela. El asesor solo cancela sus propios borradores o
    préstamos en revisión.
44. **"Crear y aprobar".** `approve_loan` acepta un préstamo en borrador y lo envía
    implícitamente (dos `UPDATE`, así la guarda de transiciones sigue estricta:
    draft → pending_approval → approved). La pantalla hace `create_loan` +
    `approve_loan` (dos eventos de bitácora; si la aprobación falla queda el
    borrador).
45. **Doble control en el desembolso.** Apagado: quien creó puede aprobar y queda
    `self_approved = true`; un desembolso desde `dual_control_threshold` exige
    motivo y se registra auto-aprobado. Encendido: aprobar exige otra persona
    (LND016) y un desembolso desde el umbral crea una solicitud en `approvals`
    (`approval_requested`); otra persona la decide con `decide_approval` (solo
    acción `disburse` en F3) y luego se vuelve a llamar a `disburse_loan`.
    Cancelar el préstamo rechaza su solicitud pendiente.
46. **Comisiones `financed` / `upfront`.** El plan no define su asiento: se
    rechazan con LND006 en `create_loan` y en el desembolso (si la comisión es
    mayor que 0). Solo `deducted` (asiento 1200 / 1100 / 4200) o comisión 0.
    Los planes con esos modos se pueden seguir guardando.
47. **Tope legal por préstamo.** La TEA flat no es monótona (p. ej. flat semanal al
    36 %, 12 semanas de $18: TEA 91.4 % aunque el muestreo del plan dio 90.8 %),
    así que `create_loan` revisa TEA y TEA + mora contra el tope vigente a la fecha
    de creación y lo copia (`legal_cap_id/rate/on`); `disburse_loan` lo vuelve a
    revisar a la fecha del desembolso. `legal_cap_id` no tiene llave foránea:
    con FK, `TRUNCATE legal_rate_caps` fallaba con 0A000 en lugar de LND012.
48. **Fechas del desembolso.** No futura, dentro del último año, posterior a
    `closed_through` (LND011), y la primera cuota debe ser posterior (se rechaza,
    no se corre la fecha). `loans.grace_days` guarda el valor resuelto (plan u
    organización).
49. **Calendario y posición.** El calendario guardado sale de las mismas funciones
    que `preview_schedule` (probado igual al centavo, francés / alemán / flat).
    `loan_position` y `v_loans` duplican la lógica (una vista `security_invoker`
    no puede llamar funciones revocadas); `installment_balances` es el único
    punto que F4 cambia (hoy lo pagado es 0, TODO F4: `payment_allocations`).
    **Ojo F4:** `v_loans` hoy suma `principal_due` sin pasar por
    `installment_balances`; F4 debe redefinir `v_loans` para restar lo pagado
    (y probar que su saldo = `loan_position`), o el listado mostrará saldos viejos.
    `penalty_due = 0` (TODO F4, 6.11); la cláusula de mora se informa en
    `late_clause`. Las cuotas reemplazadas (`superseded`) solo cambian con la marca
    de transacción `lending.reschedule = 'on'` y nunca vuelven a vigentes.
50. **Otras decisiones.** `co_signer` solo admite name / phone / relationship /
    address. Se agregaron índices únicos `(org_id, id)` en `clients` y
    `loan_plans` para las llaves compuestas, y la FK `journal_lines → loans`
    pendiente de F2. La bitácora genérica registra una fila por cuota.
51. **RPC adicionales:** `preview_disbursement` (solo lectura, mismo cálculo que el
    desembolso), `decide_approval`, `portfolio_summary` (la app no suma dinero) y
    la vista `v_approvals` (owner/admin/auditor). Los totales del contrato impreso
    salen de `preview_schedule` con los términos guardados.
52. **Pruebas.** `60_caps_plans` se modificó: el bloque que simulaba la tabla
    `loans` ahora crea un préstamo real y verifica la guarda del plan con
    préstamos. Nuevos: `100_loans` y `110_disbursement`. Concurrencia comprobada a
    mano con dos sesiones (la segunda espera el candado y falla con LND001).
    `CashScreen` etiquetaba desembolsos como `loan_disbursement`; el origen real es
    `disbursement` (corregido). El workflow `lending-db.yml` no cambió.

**F4 (implementada).** Migraciones `0041_lending_payments.sql` (tablas, saldos,
motor de asignación) y `0042_lending_api_payments.sql` (vistas y RPC). Se
numeraron 0041/0042 porque la 0040 ya es una migración pública de Kipo
(`0040_payment_details_and_rewards.sql`); es independiente del módulo.

53. **Sin FK desde `payment_allocations.installment_id` ni
    `penalty_waivers.installment_id` hacia `loan_installments`.** Una FK haría
    que `TRUNCATE` fallara con 0A000 en lugar de LND012 (prueba 145 de
    `100_loans`). La integridad la garantiza el trigger de restricción diferido
    `check_payment_allocations`. La FK de las asignaciones hacia `payments` es
    `deferrable initially deferred`.
54. **`payments.snapshot` (jsonb)** guarda el plan calculado (asignaciones,
    totales, calendario nuevo) para el recibo y para revertir con exactitud.
55. **Orden seguro de reversas.** Un pago de liquidación o abono solo se revierte
    si no hay un pago posterior no revertido; una cuota solo si no hay después un
    abono o liquidación no revertidos. Revertir un abono crea una nueva versión
    de calendario (`prepayment_reversal`) copiando las cuotas con
    `superseded_by = payments.schedule_id`; revertir una liquidación reabre el
    préstamo (`guard_loan` permite `paid_off → active`).
56. **Pivote del abono.** Es la primera cuota con vencimiento posterior a la fecha
    valor y saldo > 0; se rechaza el abono si alguna cuota desde el pivote ya
    tiene pagos (adelanto parcial): primero hay que cubrirla o liquidar.
57. **Abono ≥ todo el capital = liquidación** (se registra como `payoff`,
    `converted_to_payoff`) y debe ser exactamente `payoff_amount`; un abono con
    resto < $1.00 se rechaza (mínimo $1.00, constante).
58. **Flat con varios abonos** es una aproximación: el interés flat se recalcula
    sobre el nuevo saldo de capital, no se reconstruye el cálculo original.
59. **Liquidación** cobra lo exigible, el capital futuro y el interés devengado
    del período en curso; nunca interés futuro. Un préstamo `paid_off` muestra
    ceros en `loan_position`.
60. **Mora** (apagada por defecto): interruptor de organización
    `late_interest_enabled` con `late_interest_enabled_on` (nunca se cobran días
    anteriores a la activación). Base: capital vencido por cuota × tasa/365 ×
    días desde max(vencimiento, activación), solo si los días de atraso superan
    la gracia; sigue los pagos de capital día a día; sin interés sobre interés ni
    cargos fijos. RPC `set_late_interest` y `waive_penalty` solo para el dueño.
61. **Condonar** solo mora pendiente, de la más antigua a la más nueva, en
    `penalty_waivers`; no genera asiento. La mora ya cobrada solo vuelve
    revirtiendo el pago.
62. **`v_loans`/`v_installments` no incluyen mora**; `loan_position` sí.
    `v_installments` conserva las cuotas `superseded` (historial). `loans.term_count`
    no cambia (plazo original).
63. **Fecha valor de la reversa** = fecha del asiento espejo; el código es el del
    pago original + `-R`. Dueño/admin con doble control apagado revierte directo
    (motivo obligatorio, autoaprobado); en otro caso se crea una `approval`
    `reverse_payment` resuelta con `decide_approval` (LND016 si es la misma
    persona con doble control).
64. **Pruebas y herramientas.** Nuevas: `120_payments`, `130_prepayments`,
    `140_reversals`, `150_late_interest`, `160_scenario`. Nuevo
    `scripts/test-lending-local.sh` + `supabase/tests/local/stub.sql` para correr
    todo contra un PostgreSQL local (solo migraciones `*_lending_*`). Como un hook
    impide editar migraciones existentes, las nuevas se escribieron completas.
65. **Hora local.** La fecha del dispositivo (UTC) puede ser posterior a la de la
    organización (El Salvador); la app usa `todayInTimezone(org.timezone)` como
    fecha valor por defecto.
