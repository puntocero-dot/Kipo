-- Kipo — Esquema de base de datos (PostgreSQL, ej. Supabase)
-- Diseñado para: cuentas familiares multiusuario, offline-first con
-- sincronización, categorización jerárquica con contexto social, entrada por
-- chat/voz interpretada con IA, presupuestos y recordatorios.
--
-- Notas de portabilidad a SQLite (cliente offline):
--   - uuid            -> TEXT (uuid generado en el cliente)
--   - timestamptz     -> TEXT (ISO 8601) o INTEGER (epoch ms)
--   - jsonb           -> TEXT (JSON serializado)
--   - CHECK / enums    se mantienen igual
--   - Cada tabla de negocio lleva updated_at + una tabla `sync_log` (al final)
--     para resolución de conflictos "last-write-wins" por campo.

create extension if not exists "pgcrypto"; -- gen_random_uuid()

-- Privilegios base de tabla/secuencia para anon/authenticated/service_role
-- sobre el schema public. Un proyecto de Supabase nuevo ya trae esto puesto
-- por la plataforma al crearse; se declara aquí explícito (idempotente) para
-- que aplicar este archivo completo contra un schema public recién creado
-- desde cero (drop schema public cascade; create schema public;) no deje la
-- REST API respondiendo 401/403 por faltar el permiso base que Postgres
-- exige antes de evaluar RLS — ver 0025_restore_public_grants.sql. A
-- propósito no toca privilegios de funciones: cada función SECURITY DEFINER
-- maneja su propio grant/revoke de EXECUTE más abajo.
grant usage on schema public to anon, authenticated, service_role;
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Familias y usuarios
-- ---------------------------------------------------------------------------

create table families (
  id            uuid primary key default gen_random_uuid(),
  name          text not null,
  base_currency text not null default 'USD',
  invite_code   text unique not null,
  -- Foto de familia (bucket `family-photos`), editable por un admin.
  photo_url     text,
  created_at    timestamptz not null default now()
);

create table users (
  id            uuid primary key default gen_random_uuid(),
  family_id     uuid not null references families(id) on delete cascade,
  -- Vínculo a supabase.auth.users; null para perfiles "hijos" sin login
  -- propio. Sin `unique`: una misma persona puede tener varias filas (una
  -- por family_id) para pertenecer a más de un espacio de trabajo — ej. su
  -- familia y, aparte, sus finanzas personales o un segundo negocio.
  auth_user_id  uuid,
  display_name  text not null,
  email         text,
  role          text not null default 'member' check (role in ('admin', 'member', 'child')),
  -- Color de acento de la vista propia de este usuario — null usa el verde
  -- de marca por defecto (ver mobile/src/domain/accentStore.tsx).
  accent_color  text,
  -- 'suspended' pierde acceso a los datos de la familia en la siguiente
  -- consulta (ver private.my_family_ids() más abajo) — solo un admin puede
  -- cambiarlo, vía set_member_status(). No es un borrado físico.
  status        text not null default 'active' check (status in ('active', 'suspended')),
  created_at    timestamptz not null default now()
);

create index idx_users_auth_user_id on users (auth_user_id);
create index idx_users_family on users (family_id);

create table devices (
  id            uuid primary key default gen_random_uuid(),
  user_id       uuid not null references users(id) on delete cascade,
  platform      text not null check (platform in ('android', 'ios')),
  push_token    text,
  created_at    timestamptz not null default now()
);

-- ---------------------------------------------------------------------------
-- Categorías (2 niveles: grupo -> subcategoría). Semilla en categorySeed.sql,
-- generada desde src/parsing/categoryDictionary.mjs para que ambas listas
-- nunca queden desincronizadas.
-- ---------------------------------------------------------------------------

create table categories (
  id            uuid primary key default gen_random_uuid(),
  family_id     uuid references families(id) on delete cascade, -- null = categoría del sistema (compartida)
  parent_id     uuid references categories(id) on delete cascade,
  slug          text not null,
  name          text not null,
  kind          text not null check (kind in ('fijo', 'necesario', 'transporte', 'alimentacion_fuera', 'salidas_convivencia', 'ingreso')),
  icon          text,
  color         text,
  is_system     boolean not null default true,
  sort_order    int not null default 0,
  unique (family_id, slug)
);

-- Sin este índice, select_categories (RLS) evalúa "family_id in (select
-- private.my_family_ids())" con un escaneo completo de la tabla en cada consulta —
-- fetchCategoryMaps() en mobile/src/domain/categoriesRemote.ts trae la tabla
-- entera sin filtrar del lado del cliente, así que esto es lo único que
-- acota la búsqueda a nivel de Postgres.
create index idx_categories_family on categories (family_id);

-- Palabras clave que alimentan el parser de texto/Kipobot. Las del sistema tienen
-- family_id null; una familia puede agregar sinónimos propios (p. ej. el
-- nombre de su restaurante favorito) sin tocar el código.
create table categorization_rules (
  id            uuid primary key default gen_random_uuid(),
  family_id     uuid references families(id) on delete cascade,
  category_id   uuid not null references categories(id) on delete cascade,
  keyword       text not null,
  priority      int not null default 100, -- menor = se evalúa antes
  created_at    timestamptz not null default now()
);

create index idx_categorization_rules_family on categorization_rules (family_id);

-- ---------------------------------------------------------------------------
-- Cuentas (opcional, para saber de dónde sale el dinero) y transacciones
-- ---------------------------------------------------------------------------

create table accounts (
  id            uuid primary key default gen_random_uuid(),
  family_id     uuid not null references families(id) on delete cascade,
  owner_id      uuid references users(id) on delete set null,
  name          text not null,
  type          text not null check (type in ('efectivo', 'debito', 'credito', 'ahorros')),
  bank_name     text, -- solo aplica a debito/credito; null en efectivo
  last_four     text, -- últimos 4 dígitos de la tarjeta, si aplica
  currency      text not null default 'USD',
  -- Recompensas de tarjeta de crédito (0040): reward_rate es % si
  -- reward_type = 'cashback', o puntos/millas por cada $1 si es
  -- 'puntos'/'millas'. point_value (opcional) = $ por punto/milla.
  reward_type   text not null default 'ninguno' check (reward_type in ('ninguno', 'cashback', 'puntos', 'millas')),
  reward_rate   numeric(7,3) not null default 0 check (reward_rate >= 0 and reward_rate <= 100),
  point_value   numeric(10,5) check (point_value is null or point_value >= 0),
  created_at    timestamptz not null default now()
);

create index idx_accounts_family on accounts (family_id);

create table transactions (
  id              uuid primary key default gen_random_uuid(),
  family_id       uuid not null references families(id) on delete cascade,
  user_id         uuid not null references users(id) on delete cascade, -- quién lo registró
  account_id      uuid references accounts(id) on delete set null,
  category_id     uuid references categories(id) on delete set null,
  -- Override explícito de a qué presupuesto afecta este gasto, independiente
  -- de category_id — ver computeBudgetUsage en mobile/src/domain/selectors.ts.
  -- null = se atribuye por category_kind coincidente (comportamiento de siempre).
  -- FK agregada más abajo (alter table) porque `budgets` se define después
  -- de `transactions` en este archivo.
  budget_id       uuid,
  -- Pago fijo del que viene este movimiento (0040) y la fecha de pago
  -- establecida del ciclo que se pagó — ver markReminderPaid. FK agregada
  -- más abajo (alter table) porque `reminders` se define después.
  reminder_id     uuid,
  due_date        date,
  type            text not null default 'gasto' check (type in ('gasto', 'ingreso')),
  amount          numeric(12,2) not null check (amount >= 0),
  currency        text not null default 'USD',
  merchant         text,
  description     text,
  raw_text        text, -- mensaje original tal como lo escribió/dictó el usuario
  source          text not null check (source in ('chat', 'voz', 'sms', 'manual', 'recurrente')),
  status          text not null default 'confirmado' check (status in ('confirmado', 'pendiente')),
  occurred_at     timestamptz not null default now(),
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  metadata        jsonb not null default '{}'::jsonb -- ej. confidence del parser/bot con IA
);

create index idx_transactions_family_month on transactions (family_id, occurred_at desc);
create index idx_transactions_category on transactions (category_id);

-- ---------------------------------------------------------------------------
-- Presupuestos y alertas
-- ---------------------------------------------------------------------------

create table budgets (
  id              uuid primary key default gen_random_uuid(),
  family_id       uuid not null references families(id) on delete cascade,
  -- Referencia un GRUPO completo (todas sus subcategorías), no una fila
  -- puntual de `categories` — un presupuesto de "Salidas y Convivencia"
  -- debe sumar En Familia + En Pareja + Amigos, no una sola subcategoría.
  -- null = presupuesto general del mes.
  category_kind   text check (category_kind in ('fijo', 'necesario', 'transporte', 'alimentacion_fuera', 'salidas_convivencia')),
  name            text not null, -- ej. "Salidas y comida fuera"
  period          text not null default 'mensual' check (period in ('mensual')),
  amount_limit    numeric(12,2) not null,
  alert_threshold_pct int not null default 80 check (alert_threshold_pct between 1 and 100),
  is_active       boolean not null default true,
  created_at      timestamptz not null default now()
);

create index idx_budgets_family on budgets (family_id);

-- FK de transactions.budget_id agregada aquí (no inline arriba) porque
-- `budgets` se define después de `transactions` en este archivo.
alter table transactions add constraint transactions_budget_id_fkey
  foreign key (budget_id) references budgets(id) on delete set null;
create index idx_transactions_budget on transactions (budget_id) where budget_id is not null;

-- Evita reenviar la misma alerta dos veces dentro del mismo período.
create table budget_alerts_log (
  id            uuid primary key default gen_random_uuid(),
  budget_id     uuid not null references budgets(id) on delete cascade,
  period_start  date not null,
  triggered_at  timestamptz not null default now(),
  message       text not null,
  unique (budget_id, period_start)
);

-- ---------------------------------------------------------------------------
-- Recordatorios de pagos fijos recurrentes
-- ---------------------------------------------------------------------------

create table reminders (
  id                uuid primary key default gen_random_uuid(),
  family_id         uuid not null references families(id) on delete cascade,
  category_id       uuid references categories(id) on delete set null,
  account_id        uuid references accounts(id) on delete set null, -- medio de pago habitual
  name              text not null, -- ej. "Internet", "Colegiatura", "Tarjeta de crédito"
  amount            numeric(12,2),
  recurrence        text not null default 'mensual' check (recurrence in ('mensual', 'semanal', 'anual', 'unico', 'quincenal')),
  due_day_of_month  int check (due_day_of_month between 1 and 31),
  next_due_date     date not null,
  notify_days_before int not null default 3,
  is_active         boolean not null default true,
  -- "Marcar como pagado": el último pago registrado, para no tener que
  -- volver a escribir el gasto cada ciclo (ver markReminderPaid).
  last_paid_amount  numeric(12,2),
  last_paid_at      timestamptz,
  last_paid_transaction_id uuid references transactions(id) on delete set null,
  created_at        timestamptz not null default now()
);

create index idx_reminders_upcoming on reminders (family_id, next_due_date) where is_active;

alter table transactions add constraint transactions_reminder_id_fkey
  foreign key (reminder_id) references reminders(id) on delete set null;
create index idx_transactions_reminder on transactions (reminder_id) where reminder_id is not null;

-- ---------------------------------------------------------------------------
-- Metas de ahorro (ej. "Viaje a Guatemala"): monto meta, cuánto se lleva
-- ahorrado, y en qué cuenta está guardado ese dinero. saved_amount se
-- actualiza directo (no se deriva de transacciones) — cada aporte es una
-- acción explícita del usuario, no un gasto/ingreso más.
-- ---------------------------------------------------------------------------

create table savings_goals (
  id            uuid primary key default gen_random_uuid(),
  family_id     uuid not null references families(id) on delete cascade,
  account_id    uuid references accounts(id) on delete set null,
  name          text not null,
  target_amount numeric(12,2) not null check (target_amount > 0),
  saved_amount  numeric(12,2) not null default 0 check (saved_amount >= 0),
  target_date   date,
  is_active     boolean not null default true,
  created_at    timestamptz not null default now()
);

create index idx_savings_goals_family on savings_goals (family_id) where is_active;

-- ---------------------------------------------------------------------------
-- Sincronización offline-first (cliente SQLite -> Postgres)
-- Cada escritura local se encola aquí; un worker la sube cuando hay red.
-- Conflictos: last-write-wins comparando updated_at por fila.
-- ---------------------------------------------------------------------------

create table sync_log (
  id            bigserial primary key,
  family_id     uuid not null references families(id) on delete cascade,
  table_name    text not null,
  row_id        uuid not null,
  operation     text not null check (operation in ('insert', 'update', 'delete')),
  payload       jsonb not null,
  client_id     text not null, -- identifica el dispositivo que originó el cambio
  synced_at     timestamptz not null default now()
);

-- ---------------------------------------------------------------------------
-- Row Level Security (Supabase): cada usuario solo ve datos de su(s)
-- familia(s) — el subselect puede devolver varias filas (varios espacios de
-- trabajo) sin que estas políticas cambien.
--
-- Las funciones de abajo existen por una sola razón: evitar consultar
-- `users` directo desde dentro de una política (sea de `users` mismo o de
-- cualquier otra tabla). Si una política sobre `users` necesita volver a
-- evaluarse a sí misma para decidir si una fila es visible, Postgres entra
-- en "infinite recursion detected in policy for relation users". Al ser
-- `security definer`, estas funciones corren como dueñas de la tabla (sin
-- RLS de por medio) — mismo resultado, sin el ciclo.
--
-- Viven en `private`, no en `public`: PostgREST solo expone endpoints
-- `/rest/v1/rpc/...` para funciones en schemas expuestos, y estas tres no
-- son para que el cliente las llame directo — son puro apoyo de policies.
-- `security definer` + schema no expuesto = siguen corriendo sin RLS de por
-- medio (evitan la recursión) pero no quedan publicadas como RPC (ver
-- migración 0024_private_rls_helpers.sql).
-- ---------------------------------------------------------------------------

create schema if not exists private;
revoke all on schema private from public;
grant usage on schema private to authenticated;

create or replace function private.my_family_ids()
returns setof uuid
language sql
security definer
stable
set search_path = public
as $$
  select family_id from users where auth_user_id = auth.uid() and status = 'active';
$$;

create or replace function private.my_admin_family_ids()
returns setof uuid
language sql
security definer
stable
set search_path = public
as $$
  select family_id from users where auth_user_id = auth.uid() and role = 'admin' and status = 'active';
$$;

create or replace function private.my_membership_ids()
returns setof uuid
language sql
security definer
stable
set search_path = public
as $$
  select id from users where auth_user_id = auth.uid() and status = 'active';
$$;

grant execute on function private.my_family_ids() to authenticated;
grant execute on function private.my_admin_family_ids() to authenticated;
grant execute on function private.my_membership_ids() to authenticated;
-- Postgres otorga EXECUTE a PUBLIC (incluye `anon`) por defecto al crear
-- una función — se revoca explícitamente (ver migración 0018_lint_hardening.sql).
revoke execute on function private.my_family_ids() from public;
revoke execute on function private.my_admin_family_ids() from public;
revoke execute on function private.my_membership_ids() from public;
-- El setup por defecto de un proyecto Supabase otorga EXECUTE directo a
-- `anon`/`authenticated` (vía `alter default privileges`), no a través de
-- `public` — revocar de `public` no basta, hay que revocar de `anon`
-- también (ver migración 0019_revoke_anon_execute.sql).
revoke execute on function private.my_family_ids() from anon;
revoke execute on function private.my_admin_family_ids() from anon;
revoke execute on function private.my_membership_ids() from anon;

alter table transactions enable row level security;
alter table budgets enable row level security;
alter table reminders enable row level security;
alter table families enable row level security;
alter table users enable row level security;
alter table categories enable row level security;
alter table accounts enable row level security;
alter table categorization_rules enable row level security;
alter table devices enable row level security;
alter table budget_alerts_log enable row level security;
alter table sync_log enable row level security;
alter table savings_goals enable row level security;

create policy family_isolation_transactions on transactions
  using (family_id in (select private.my_family_ids()));

create policy family_isolation_budgets on budgets
  using (family_id in (select private.my_family_ids()));

create policy family_isolation_savings_goals on savings_goals
  using (family_id in (select private.my_family_ids()));

create policy family_isolation_reminders on reminders
  using (family_id in (select private.my_family_ids()));

create policy members_see_own_families on families
  for select using (id in (select private.my_family_ids()));

create policy admins_update_own_family on families
  for update using (id in (select private.my_admin_family_ids()));

-- El invite_code solo debe cambiar vía regenerate_invite_code() (más abajo)
-- — admins_update_own_family sigue permitiendo que un admin edite directo
-- `name`/`base_currency`, pero este trigger bloquea que también ponga a
-- mano cualquier valor en `invite_code` (ver migración
-- 0012_regenerar_invite_code.sql).
create or replace function prevent_direct_invite_code_change()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if new.invite_code is distinct from old.invite_code
     and coalesce(current_setting('kipo.allow_invite_code_change', true), '') <> 'on' then
    raise exception 'El código de invitación solo se puede cambiar con regenerate_invite_code().';
  end if;
  return new;
end;
$$;

create trigger trg_prevent_direct_invite_code_change
  before update on families
  for each row execute function prevent_direct_invite_code_change();

-- Sin policy de insert/update/delete a propósito: alta de membresía solo vía
-- create_family_and_join/join_family_by_invite (security definer), nunca
-- insertando family_id a mano desde el cliente.
create policy members_see_peers on users
  for select using (family_id in (select private.my_family_ids()));

create policy users_update_own_row on users
  for update using (auth_user_id = auth.uid());

-- Sin `with check` propio, Postgres reutiliza el `using` de arriba también
-- como check — y ese check no restringe qué columnas cambian. Sin este
-- trigger, cualquiera podría hacer UPDATE sobre su propia fila y ponerse
-- role='admin', o cambiar su family_id a una familia ajena sin invitación
-- (ver migración 0006_security_hardening.sql).
create or replace function prevent_users_privilege_escalation()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if new.family_id is distinct from old.family_id then
    raise exception 'No se puede cambiar de familia editando el perfil directamente.';
  end if;
  if new.role is distinct from old.role then
    raise exception 'El rol no se puede cambiar desde el cliente.';
  end if;
  if new.auth_user_id is distinct from old.auth_user_id then
    raise exception 'No se puede reasignar la identidad de esta fila.';
  end if;
  -- El status solo debe cambiar vía set_member_status() (ver migración
  -- 0013_suspender_miembro.sql) — mismo mecanismo de escape que los checks
  -- de arriba.
  if new.status is distinct from old.status
     and coalesce(current_setting('kipo.allow_status_change', true), '') <> 'on' then
    raise exception 'El estado de la membresía solo se puede cambiar con set_member_status().';
  end if;
  return new;
end;
$$;

create trigger trg_prevent_users_privilege_escalation
  before update on users
  for each row execute function prevent_users_privilege_escalation();

-- Separado en SELECT (amplio, incluye family_id null = catálogo del
-- sistema) y escritura (solo tus propias filas, nunca family_id null) —
-- una sola policy sin `for` dejaba que cualquiera escribiera sobre el
-- catálogo global compartido (ver migración 0006_security_hardening.sql).
-- Escritura restringida a admin (private.my_admin_family_ids(), no private.my_family_ids())
-- — la UI ya solo le ofrece "+ Agregar categoría" a un admin
-- (CategoryPickerModal.tsx); sin este chequeo en la RLS, cualquier miembro
-- podía saltarse esa restricción llamando el insert directo (ver migración
-- 0020_categories_admin_only.sql).
create policy select_categories on categories
  for select using (family_id is null or family_id in (select private.my_family_ids()));
create policy insert_own_categories on categories
  for insert with check (family_id in (select private.my_admin_family_ids()));
create policy update_own_categories on categories
  for update using (family_id in (select private.my_admin_family_ids()));
create policy delete_own_categories on categories
  for delete using (family_id in (select private.my_admin_family_ids()));

create policy family_isolation_accounts on accounts
  using (family_id in (select private.my_family_ids()));

create policy select_categorization_rules on categorization_rules
  for select using (family_id is null or family_id in (select private.my_family_ids()));
create policy insert_own_categorization_rules on categorization_rules
  for insert with check (family_id in (select private.my_family_ids()));
create policy update_own_categorization_rules on categorization_rules
  for update using (family_id in (select private.my_family_ids()));
create policy delete_own_categorization_rules on categorization_rules
  for delete using (family_id in (select private.my_family_ids()));

create policy own_devices on devices
  using (user_id in (select private.my_membership_ids()));

create policy family_isolation_budget_alerts on budget_alerts_log
  using (budget_id in (select id from budgets where family_id in (select private.my_family_ids())));

create policy family_isolation_sync_log on sync_log
  using (family_id in (select private.my_family_ids()));

-- ---------------------------------------------------------------------------
-- Alta de membresía (crear familia / unirse por código de invitación).
-- security definer: pueden insertar en families/users aunque el cliente no
-- tenga policy de insert en esas tablas — el código de invitación se valida
-- aquí, en el servidor, nunca confiando en lo que mande el cliente.
-- ---------------------------------------------------------------------------

create or replace function create_family_and_join(family_name text, currency text default 'USD')
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  new_family_id uuid;
  new_invite_code text;
begin
  if auth.uid() is null then
    raise exception 'Debes iniciar sesión';
  end if;

  new_invite_code := upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8));

  insert into families (name, base_currency, invite_code)
  values (family_name, currency, new_invite_code)
  returning id into new_family_id;

  insert into users (family_id, auth_user_id, display_name, role, email)
  values (new_family_id, auth.uid(), coalesce(auth.jwt() ->> 'email', 'Yo'), 'admin', auth.jwt() ->> 'email');

  return new_family_id;
end;
$$;

create or replace function join_family_by_invite(code text, member_name text)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  target_family_id uuid;
begin
  if auth.uid() is null then
    raise exception 'Debes iniciar sesión';
  end if;

  select id into target_family_id from families where invite_code = upper(code);
  if target_family_id is null then
    raise exception 'Código de invitación inválido';
  end if;

  if exists (select 1 from users where family_id = target_family_id and auth_user_id = auth.uid()) then
    raise exception 'Ya perteneces a esta familia';
  end if;

  insert into users (family_id, auth_user_id, display_name, role, email)
  values (target_family_id, auth.uid(), member_name, 'member', auth.jwt() ->> 'email');

  return target_family_id;
end;
$$;

grant execute on function create_family_and_join(text, text) to authenticated;
grant execute on function join_family_by_invite(text, text) to authenticated;
revoke execute on function create_family_and_join(text, text) from public;
revoke execute on function join_family_by_invite(text, text) from public;
revoke execute on function create_family_and_join(text, text) from anon;
revoke execute on function join_family_by_invite(text, text) from anon;

-- ---------------------------------------------------------------------------
-- Permite a un administrador borrar un espacio de trabajo completo.
--
-- No había forma de hacerlo: `families` no tiene policy de DELETE (a propósito,
-- para que un borrado accidental no pase por la API REST directa). Se expone
-- como RPC con chequeo explícito de rol admin; el `on delete cascade` de las
-- tablas hijas (users, transactions, budgets, etc.) limpia todo lo demás.

create or replace function delete_family(target_family_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    raise exception 'Debes iniciar sesión';
  end if;

  if not exists (
    select 1 from users
    where family_id = target_family_id
      and auth_user_id = auth.uid()
      and role = 'admin'
      and status = 'active'
  ) then
    raise exception 'Solo un administrador puede borrar el espacio';
  end if;

  delete from families where id = target_family_id;
end;
$$;

revoke execute on function delete_family(uuid) from public;
revoke execute on function delete_family(uuid) from anon;
grant execute on function delete_family(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- Canal de WhatsApp para Kipobot (api/whatsapp.js).
--
-- whatsapp_links: qué número de teléfono le pertenece a qué persona y a cuál
-- de sus espacios se registran los gastos por defecto. El vínculo es por
-- persona (auth.users), no por espacio, porque una persona puede tener
-- varios espacios — `family_id` es solo el espacio activo para WhatsApp.
--
-- whatsapp_link_codes: códigos de un solo uso (15 min) que genera la app
-- ("Más → WhatsApp") y que la persona manda por WhatsApp ("VINCULAR AB12CD34")
-- para demostrar que el número es suyo.
--
-- Solo el webhook (service_role, que se salta RLS) crea/modifica vínculos;
-- el cliente solo puede ver y borrar los suyos y pedir un código por RPC.
-- `pending` guarda la conversación a medias cuando Kipobot pregunta algo.

create table whatsapp_links (
  phone           text primary key, -- solo dígitos, con código de país (formato de Meta, ej. 50370001234)
  auth_user_id    uuid not null references auth.users(id) on delete cascade,
  family_id       uuid not null references families(id) on delete cascade,
  pending         jsonb,
  pending_at      timestamptz,
  created_at      timestamptz not null default now()
);

create index idx_whatsapp_links_user on whatsapp_links (auth_user_id);
create index idx_whatsapp_links_family on whatsapp_links (family_id);

alter table whatsapp_links enable row level security;

create policy whatsapp_links_select_own on whatsapp_links
  for select to authenticated using (auth_user_id = auth.uid());
create policy whatsapp_links_delete_own on whatsapp_links
  for delete to authenticated using (auth_user_id = auth.uid());

create table whatsapp_link_codes (
  code            text primary key,
  auth_user_id    uuid not null references auth.users(id) on delete cascade,
  family_id       uuid not null references families(id) on delete cascade,
  expires_at      timestamptz not null
);

create index idx_whatsapp_link_codes_user on whatsapp_link_codes (auth_user_id);
create index idx_whatsapp_link_codes_family on whatsapp_link_codes (family_id);

-- Sin policies: ningún rol de cliente la lee ni escribe directo.
alter table whatsapp_link_codes enable row level security;

create or replace function create_whatsapp_link_code(target_family_id uuid)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  new_code text;
begin
  if auth.uid() is null then
    raise exception 'Debes iniciar sesión';
  end if;

  if not exists (
    select 1 from users
    where family_id = target_family_id and auth_user_id = auth.uid() and status = 'active'
  ) then
    raise exception 'No perteneces a este espacio';
  end if;

  delete from whatsapp_link_codes where auth_user_id = auth.uid() or expires_at < now();

  new_code := upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8));
  insert into whatsapp_link_codes (code, auth_user_id, family_id, expires_at)
  values (new_code, auth.uid(), target_family_id, now() + interval '15 minutes');

  return new_code;
end;
$$;

revoke execute on function create_whatsapp_link_code(uuid) from public;
revoke execute on function create_whatsapp_link_code(uuid) from anon;
grant execute on function create_whatsapp_link_code(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- Regenerar código de invitación (solo un admin de la familia).
-- ---------------------------------------------------------------------------

create or replace function regenerate_invite_code(target_family_id uuid)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  new_code text;
begin
  if not exists (select 1 from private.my_admin_family_ids() f where f = target_family_id) then
    raise exception 'Solo un administrador de la familia puede regenerar el código.';
  end if;

  loop
    new_code := upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8));
    exit when not exists (select 1 from families where invite_code = new_code);
  end loop;

  perform set_config('kipo.allow_invite_code_change', 'on', true);
  update families set invite_code = new_code where id = target_family_id;

  return new_code;
end;
$$;

grant execute on function regenerate_invite_code(uuid) to authenticated;
revoke execute on function regenerate_invite_code(uuid) from public;
revoke execute on function regenerate_invite_code(uuid) from anon;

-- ---------------------------------------------------------------------------
-- Apariencia del login — solo el dueño de la app (identificado por una fila
-- en app_owners, no un correo hardcodeado). La pantalla de login se ve SIN
-- sesión, así que login_branding debe poder leerse por cualquiera.
-- ---------------------------------------------------------------------------

create table app_owners (
  auth_user_id uuid primary key references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);
-- RLS activo + cero policies = nadie puede leer/escribir esta tabla vía la
-- API — solo funciones security definer.
alter table app_owners enable row level security;

create or replace function is_app_owner()
returns boolean
language sql
security definer
stable
set search_path = public
as $$
  select exists (select 1 from app_owners where auth_user_id = auth.uid());
$$;
grant execute on function is_app_owner() to authenticated, anon;
-- La app solo la llama con sesión ya iniciada (ver
-- mobile/src/domain/ownerStore.ts) — no hace falta exponerla más allá.
revoke execute on function is_app_owner() from public;
revoke execute on function is_app_owner() from anon;

create table login_branding (
  id                    boolean primary key default true check (id),
  background_image_url  text,
  gradient_colors       text[],
  gradient_locations    numeric[],
  updated_at            timestamptz not null default now()
);
insert into login_branding (id) values (true);

alter table login_branding enable row level security;
create policy anyone_can_read_login_branding on login_branding
  for select using (true);
-- Sin policy de insert/update/delete a propósito: solo vía save_login_branding().

create or replace function save_login_branding(
  new_background_image_url text,
  new_gradient_colors text[],
  new_gradient_locations numeric[]
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not is_app_owner() then
    raise exception 'Solo el propietario de la app puede cambiar la apariencia del login.';
  end if;
  if new_gradient_colors is not null
     and array_length(new_gradient_colors, 1) is distinct from array_length(new_gradient_locations, 1) then
    raise exception 'gradient_colors y gradient_locations deben tener la misma longitud.';
  end if;

  update login_branding
  set background_image_url = new_background_image_url,
      gradient_colors = new_gradient_colors,
      gradient_locations = new_gradient_locations,
      updated_at = now()
  where id = true;
end;
$$;

grant execute on function save_login_branding(text, text[], numeric[]) to authenticated;
revoke execute on function save_login_branding(text, text[], numeric[]) from public;
revoke execute on function save_login_branding(text, text[], numeric[]) from anon;

-- ---------------------------------------------------------------------------
-- Suspender/reactivar a un miembro (solo un admin de su misma familia).
-- ---------------------------------------------------------------------------

create or replace function set_member_status(target_user_id uuid, new_status text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  target_family uuid;
  caller_row uuid;
begin
  if new_status not in ('active', 'suspended') then
    raise exception 'Estado inválido.';
  end if;

  select family_id into target_family from users where id = target_user_id;
  if target_family is null then
    raise exception 'Miembro no encontrado.';
  end if;
  if not exists (select 1 from private.my_admin_family_ids() f where f = target_family) then
    raise exception 'Solo un administrador puede cambiar el estado de un miembro.';
  end if;

  select id into caller_row from users where auth_user_id = auth.uid() and family_id = target_family;
  if caller_row = target_user_id then
    raise exception 'No puedes suspenderte a ti mismo.';
  end if;

  perform set_config('kipo.allow_status_change', 'on', true);
  update users set status = new_status where id = target_user_id;
end;
$$;

grant execute on function set_member_status(uuid, text) to authenticated;
revoke execute on function set_member_status(uuid, text) from public;
revoke execute on function set_member_status(uuid, text) from anon;

-- ---------------------------------------------------------------------------
-- Storage: fondo del login (`branding`, solo el dueño de la app) y foto de
-- familia (`family-photos`, solo un admin de esa familia). Ambos buckets son
-- públicos (`public: true`) — la lectura por URL conocida (como siempre la
-- usa esta app, vía getPublicUrl()) no pasa por RLS en absoluto, así que no
-- llevan policy de SELECT: una policy de SELECT sin restricción solo serviría
-- para listar todos los archivos del bucket vía la API, no hace falta (ver
-- Database Linter → public_bucket_allows_listing, migración
-- 0018_lint_hardening.sql). `file_size_limit`/`allowed_mime_types`: sin
-- esto, Storage aceptaba cualquier tamaño y cualquier tipo de archivo (un
-- video de 500MB, un HTML) desde una cuenta con permiso de escritura — cap a
-- 5MB y solo imágenes (migración 0023_bucket_upload_limits.sql), mismo
-- límite que valida el cliente antes de subir (mobile/src/lib/imageUpload.ts).
-- ---------------------------------------------------------------------------

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('branding', 'branding', true, 5242880, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do nothing;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('family-photos', 'family-photos', true, 5242880, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do nothing;

create policy branding_owner_write on storage.objects
  for insert to authenticated with check (bucket_id = 'branding' and is_app_owner());
create policy branding_owner_update on storage.objects
  for update to authenticated using (bucket_id = 'branding' and is_app_owner());

-- Convención de ruta: family-photos/<family_id>/photo.jpg
create policy family_photos_admin_write on storage.objects
  for insert to authenticated
  with check (bucket_id = 'family-photos' and (storage.foldername(name))[1]::uuid in (select private.my_admin_family_ids()));
create policy family_photos_admin_update on storage.objects
  for update to authenticated
  using (bucket_id = 'family-photos' and (storage.foldername(name))[1]::uuid in (select private.my_admin_family_ids()));
