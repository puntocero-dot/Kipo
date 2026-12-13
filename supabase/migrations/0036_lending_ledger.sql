-- Kipo Créditos — F2: libro contable, socios, capital y gastos
-- (docs/creditos/PLAN.md, secciones 4.5, 4.6, 5 y 7).
--
-- Tablas de `lending`:
--   accounts          plan de cuentas por organización (5.1). Las 12 cuentas del
--                     plan son `system = true`; se pueden agregar subcuentas de
--                     gasto (51xx) con `system = false`.
--   journal_entries   asientos (numerados con lending.counters, kind 'entry').
--   journal_lines     líneas de cada asiento; etiquetables por socio / préstamo /
--                     cliente (auxiliares).
--   shareholders      socios.
--   capital_movements aportes y retiros de capital, cada uno con su asiento.
--   expenses          gastos operativos, cada uno con su asiento.
--
-- Reglas que se hacen cumplir aquí (no en la app):
--   * journal_entries, journal_lines, capital_movements y expenses son de SOLO
--     ANEXADO: el trigger genérico lending.forbid_mutation rechaza UPDATE,
--     DELETE y TRUNCATE (LND012). Corregir = asiento de reversa (espejo exacto,
--     referenciando al original).
--   * Un trigger de restricción DIFERIDO (al COMMIT) exige que cada asiento
--     tenga al menos dos líneas y debe = haber (LND015).
--   * lending.post_entry es la ÚNICA vía para escribir asientos; nadie la
--     ejecuta desde la API. Verifica cuentas, balance, período cerrado (LND011)
--     y que la caja y el capital de cada socio nunca queden en negativo en
--     ninguna fecha desde la del asiento en adelante (LND001).
--   * Toda escritura que toca caja toma un advisory lock por organización
--     (lending.lock_cash) para que dos operaciones simultáneas no sobregiren.
--
-- Además: siembra el plan de cuentas en create_organization (reemplaza el
-- `TODO F2` de 0030, conservando la verificación de org_creators) y lo
-- RESIEMBRA para las organizaciones que ya existen (backfill, al final).
--
-- Códigos de error: LND001 saldo insuficiente (caja o capital del socio),
-- LND011 período cerrado, LND012 solo anexado, LND015 asiento descuadrado.
--
-- Requiere 0028–0035. Se aplica a mano en el SQL Editor. Idempotente.

-- ---------------------------------------------------------------------------
-- Contadores: se agrega el correlativo de socios (SO-000001). El contador se
-- crea con la primera alta de socio (los 4 contadores de F0 no cambian).
-- ---------------------------------------------------------------------------
alter table lending.counters drop constraint if exists counters_kind_check;
alter table lending.counters
  add constraint counters_kind_check check (kind in ('client', 'loan', 'receipt', 'entry', 'shareholder'));

-- ---------------------------------------------------------------------------
-- Tablas
-- ---------------------------------------------------------------------------

create table if not exists lending.accounts (
  id          uuid primary key default gen_random_uuid(),
  org_id      uuid not null references lending.organizations(id) on delete restrict,
  code        text not null check (code ~ '^[0-9]{4}$'),
  name        text not null check (char_length(btrim(name)) between 2 and 80),
  type        text not null check (type in ('asset', 'liability', 'equity', 'income', 'expense')),
  system      boolean not null default false,
  active      boolean not null default true,
  created_at  timestamptz not null default now(),
  created_by  uuid,
  unique (org_id, code),
  unique (org_id, id)
);
create unique index if not exists uq_lending_accounts_org_name on lending.accounts (org_id, lower(btrim(name)));

create table if not exists lending.shareholders (
  id              uuid primary key default gen_random_uuid(),
  org_id          uuid not null references lending.organizations(id) on delete restrict,
  code            text not null,
  full_name       text not null check (char_length(btrim(full_name)) between 2 and 160),
  doc_type        text check (doc_type is null or doc_type in ('DUI', 'NIT', 'PASAPORTE', 'OTRO')),
  doc_masked      text,
  doc_number_hash text check (doc_number_hash is null or doc_number_hash ~ '^[0-9a-f]{64}$'),
  phone           text check (phone is null or char_length(phone) <= 30),
  email           text check (email is null or char_length(email) <= 160),
  joined_on       date not null,
  status          text not null default 'active' check (status in ('active', 'inactive')),
  notes           text check (notes is null or char_length(notes) <= 500),
  auth_user_id    uuid references auth.users(id) on delete set null,   -- portal del socio (F6)
  created_at      timestamptz not null default now(),
  created_by      uuid,
  updated_at      timestamptz not null default now(),
  updated_by      uuid,
  unique (org_id, code),
  unique (org_id, id)
);
create unique index if not exists uq_lending_shareholders_doc
  on lending.shareholders (org_id, doc_type, doc_number_hash) where doc_number_hash is not null;
create index if not exists idx_lending_shareholders_org on lending.shareholders (org_id, status);

create table if not exists lending.journal_entries (
  id                uuid primary key default gen_random_uuid(),
  org_id            uuid not null references lending.organizations(id) on delete restrict,
  number            bigint not null check (number >= 1),
  entry_date        date not null,
  description       text not null check (char_length(btrim(description)) between 1 and 300),
  source_type       text not null check (source_type in (
                      'disbursement', 'payment', 'payment_reversal', 'capital', 'expense',
                      'distribution', 'write_off', 'year_close', 'adjustment')),
  source_id         uuid,
  reverses_entry_id uuid references lending.journal_entries(id) on delete restrict,
  created_at        timestamptz not null default now(),
  created_by        uuid,
  unique (org_id, number),
  unique (org_id, id)
);
create index if not exists idx_lending_entries_org_date on lending.journal_entries (org_id, entry_date, number);
create index if not exists idx_lending_entries_source on lending.journal_entries (org_id, source_type, source_id);
-- Un asiento solo se revierte una vez.
create unique index if not exists uq_lending_entries_reverses on lending.journal_entries (reverses_entry_id)
  where reverses_entry_id is not null;

create table if not exists lending.journal_lines (
  id             uuid primary key default gen_random_uuid(),
  org_id         uuid not null,
  entry_id       uuid not null,
  line_no        int not null check (line_no >= 1),
  account_id     uuid not null,
  debit          numeric(14,2) not null default 0,
  credit         numeric(14,2) not null default 0,
  -- Auxiliares (subledgers). loan_id aún no tiene llave foránea: la tabla de
  -- préstamos llega en F3, que la agrega.
  loan_id        uuid,
  shareholder_id uuid,
  client_id      uuid references lending.clients(id) on delete restrict,
  created_at     timestamptz not null default now(),
  check (debit >= 0 and credit >= 0 and ((debit = 0) <> (credit = 0))),
  unique (entry_id, line_no),
  foreign key (org_id, entry_id) references lending.journal_entries (org_id, id) on delete restrict,
  foreign key (org_id, account_id) references lending.accounts (org_id, id) on delete restrict,
  foreign key (org_id, shareholder_id) references lending.shareholders (org_id, id) on delete restrict
);
create index if not exists idx_lending_lines_entry on lending.journal_lines (entry_id);
create index if not exists idx_lending_lines_account on lending.journal_lines (org_id, account_id);
create index if not exists idx_lending_lines_shareholder on lending.journal_lines (org_id, shareholder_id)
  where shareholder_id is not null;
create index if not exists idx_lending_lines_loan on lending.journal_lines (org_id, loan_id) where loan_id is not null;

create table if not exists lending.capital_movements (
  id               uuid primary key default gen_random_uuid(),
  org_id           uuid not null,
  shareholder_id   uuid not null,
  kind             text not null check (kind in ('contribution', 'withdrawal', 'dividend_reinvested')),
  amount           numeric(14,2) not null check (amount > 0),
  value_date       date not null,
  method           text not null default 'cash' check (method in ('cash', 'transfer', 'deposit', 'other')),
  reference        text check (reference is null or char_length(reference) <= 120),
  reason           text check (reason is null or char_length(reason) <= 500),
  journal_entry_id uuid not null,
  reverses_id      uuid references lending.capital_movements(id) on delete restrict,
  created_at       timestamptz not null default now(),
  created_by       uuid,
  unique (org_id, id),
  foreign key (org_id, shareholder_id) references lending.shareholders (org_id, id) on delete restrict,
  foreign key (org_id, journal_entry_id) references lending.journal_entries (org_id, id) on delete restrict
);
create index if not exists idx_lending_capital_sh on lending.capital_movements (org_id, shareholder_id, value_date);
create unique index if not exists uq_lending_capital_reverses on lending.capital_movements (reverses_id)
  where reverses_id is not null;

create table if not exists lending.expenses (
  id               uuid primary key default gen_random_uuid(),
  org_id           uuid not null,
  account_id       uuid not null,
  amount           numeric(14,2) not null check (amount > 0),
  value_date       date not null,
  description      text not null check (char_length(btrim(description)) between 2 and 300),
  supplier         text check (supplier is null or char_length(supplier) <= 120),
  reason           text check (reason is null or char_length(reason) <= 500),
  journal_entry_id uuid not null,
  reverses_id      uuid references lending.expenses(id) on delete restrict,
  created_at       timestamptz not null default now(),
  created_by       uuid,
  unique (org_id, id),
  foreign key (org_id, account_id) references lending.accounts (org_id, id) on delete restrict,
  foreign key (org_id, journal_entry_id) references lending.journal_entries (org_id, id) on delete restrict
);
create index if not exists idx_lending_expenses_org_date on lending.expenses (org_id, value_date);
create unique index if not exists uq_lending_expenses_reverses on lending.expenses (reverses_id)
  where reverses_id is not null;

-- ---------------------------------------------------------------------------
-- Triggers: bitácora, solo anexado, balance diferido, guarda de cuentas
-- ---------------------------------------------------------------------------

do $$
declare
  t text;
begin
  foreach t in array array['accounts', 'shareholders', 'journal_entries', 'journal_lines', 'capital_movements', 'expenses']
  loop
    execute format('drop trigger if exists trg_audit on lending.%I', t);
    execute format(
      'create trigger trg_audit after insert or update or delete on lending.%I for each row execute function lending.audit_trigger()',
      t
    );
  end loop;

  -- Solo anexado: UPDATE, DELETE y TRUNCATE rechazados (LND012).
  foreach t in array array['journal_entries', 'journal_lines', 'capital_movements', 'expenses']
  loop
    execute format('drop trigger if exists trg_immutable on lending.%I', t);
    execute format(
      'create trigger trg_immutable before update or delete on lending.%I for each row execute function lending.forbid_mutation()',
      t
    );
    execute format('drop trigger if exists trg_immutable_truncate on lending.%I', t);
    execute format(
      'create trigger trg_immutable_truncate before truncate on lending.%I for each statement execute function lending.forbid_mutation()',
      t
    );
  end loop;
end;
$$;

-- Cada asiento: al menos dos líneas y debe = haber. Se evalúa al final de la
-- transacción (constraint trigger diferido), así se pueden insertar el asiento
-- y sus líneas en cualquier orden dentro de la misma transacción.
create or replace function lending.check_entry_balance()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_entry uuid;
  v_debit numeric;
  v_credit numeric;
  v_lines int;
begin
  if tg_table_name = 'journal_entries' then
    v_entry := new.id;
  else
    v_entry := new.entry_id;
  end if;
  select coalesce(sum(l.debit), 0), coalesce(sum(l.credit), 0), count(*)::int
    into v_debit, v_credit, v_lines
  from lending.journal_lines l
  where l.entry_id = v_entry;
  if v_lines < 2 then
    perform lending.fail('LND015', 'Un asiento contable necesita al menos dos líneas.');
  end if;
  if v_debit <> v_credit then
    perform lending.fail('LND015', format('El asiento no balancea: debe %s y haber %s.', v_debit, v_credit));
  end if;
  return null;
end;
$$;

drop trigger if exists trg_entry_balance_lines on lending.journal_lines;
create constraint trigger trg_entry_balance_lines
  after insert on lending.journal_lines
  deferrable initially deferred
  for each row execute function lending.check_entry_balance();

drop trigger if exists trg_entry_balance_entries on lending.journal_entries;
create constraint trigger trg_entry_balance_entries
  after insert on lending.journal_entries
  deferrable initially deferred
  for each row execute function lending.check_entry_balance();

-- Una cuenta no cambia de código, tipo ni organización; las cuentas del
-- sistema no se renombran ni se desactivan.
create or replace function lending.guard_account()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'DELETE' then
    perform lending.fail('LND012', 'Las cuentas contables no se borran.');
  end if;
  if new.org_id <> old.org_id or new.code <> old.code or new.type <> old.type or new.system <> old.system then
    perform lending.fail('LND012', 'El código, el tipo y la organización de una cuenta no se pueden cambiar.');
  end if;
  if old.system and (new.name <> old.name or new.active <> old.active) then
    perform lending.fail('LND012', 'Las cuentas del plan base no se renombran ni se desactivan.');
  end if;
  return new;
end;
$$;

drop trigger if exists trg_guard_account on lending.accounts;
create trigger trg_guard_account
  before update or delete on lending.accounts
  for each row execute function lending.guard_account();

-- ---------------------------------------------------------------------------
-- RLS: lectura solo para owner, admin y auditor (el capital de los socios y el
-- libro no son para asesores ni cajeros; ver registro de discrepancias).
-- ---------------------------------------------------------------------------
alter table lending.accounts          enable row level security;
alter table lending.shareholders      enable row level security;
alter table lending.journal_entries   enable row level security;
alter table lending.journal_lines     enable row level security;
alter table lending.capital_movements enable row level security;
alter table lending.expenses          enable row level security;

do $$
declare
  t text;
begin
  foreach t in array array['accounts', 'shareholders', 'journal_entries', 'journal_lines', 'capital_movements', 'expenses']
  loop
    execute format('drop policy if exists %I on lending.%I', t || '_select', t);
    execute format(
      'create policy %I on lending.%I for select to authenticated using (lending.has_role(org_id, array[''owner'', ''admin'', ''auditor'']))',
      t || '_select', t
    );
  end loop;
end;
$$;

revoke all on lending.accounts, lending.shareholders, lending.journal_entries, lending.journal_lines,
              lending.capital_movements, lending.expenses
  from public, anon, authenticated;
grant select on lending.accounts, lending.shareholders, lending.journal_entries, lending.journal_lines,
                lending.capital_movements, lending.expenses
  to authenticated;

-- ---------------------------------------------------------------------------
-- Plan de cuentas (5.1)
-- ---------------------------------------------------------------------------
create or replace function lending.seed_chart_of_accounts(p_org uuid)
returns void
language sql
security definer
set search_path = ''
as $$
  insert into lending.accounts (org_id, code, name, type, system)
  select p_org, v.code, v.name, v.type, true
  from (values
    ('1100', 'Caja y bancos', 'asset'),
    ('1200', 'Cartera de préstamos (capital)', 'asset'),
    ('1290', 'Estimación para incobrables', 'asset'),
    ('2100', 'Utilidades por pagar a socios', 'liability'),
    ('3100', 'Capital social (aportes de socios)', 'equity'),
    ('3200', 'Reserva legal', 'equity'),
    ('3300', 'Utilidades acumuladas', 'equity'),
    ('4100', 'Ingreso por intereses', 'income'),
    ('4200', 'Ingreso por comisiones', 'income'),
    ('4300', 'Ingreso por mora', 'income'),
    ('5100', 'Gastos operativos', 'expense'),
    ('5200', 'Gasto por incobrables', 'expense')
  ) as v(code, name, type)
  on conflict (org_id, code) do nothing;
$$;

-- ---------------------------------------------------------------------------
-- Auxiliares de fechas, caja y saldos (internos)
-- ---------------------------------------------------------------------------

-- Fecha valor: dentro de ±1 año de hoy (hora de la organización) y posterior
-- al último día cerrado. La interfaz para cerrar períodos llega en F5, pero el
-- servidor ya lo exige.
create or replace function lending.assert_value_date(p_org uuid, p_date date)
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_today date := lending.org_today(p_org);
  v_closed date;
begin
  if p_date is null then
    perform lending.fail('LND006', 'La fecha valor es obligatoria.');
  end if;
  select o.closed_through into v_closed from lending.organizations o where o.id = p_org;
  if v_closed is not null and p_date <= v_closed then
    perform lending.fail('LND011', format('La fecha %s cae en un período cerrado (hasta el %s).', p_date, v_closed));
  end if;
  if p_date < (v_today - interval '1 year')::date or p_date > (v_today + interval '1 year')::date then
    perform lending.fail('LND006', 'La fecha valor debe estar dentro de un año a partir de hoy.');
  end if;
end;
$$;

-- Monto positivo, con 2 decimales como máximo y que quepa en numeric(14,2).
create or replace function lending.assert_amount(p_amount numeric, p_label text default 'El monto')
returns void
language plpgsql
immutable
security definer
set search_path = ''
as $$
begin
  if p_amount is null or p_amount <= 0 then
    perform lending.fail('LND006', format('%s debe ser mayor que cero.', p_label));
  end if;
  if p_amount <> round(p_amount, 2) then
    perform lending.fail('LND006', format('%s admite hasta 2 decimales.', p_label));
  end if;
  if p_amount > 999999999999.99 then
    perform lending.fail('LND006', format('%s es demasiado grande.', p_label));
  end if;
end;
$$;

-- Serializa toda escritura que toque la caja de la organización: dos retiros o
-- gastos simultáneos hacen cola y el segundo ve el saldo ya descontado.
create or replace function lending.lock_cash(p_org uuid)
returns void
language sql
security definer
set search_path = ''
as $$
  select pg_advisory_xact_lock(hashtextextended('lending.cash:' || p_org::text, 0));
$$;

-- Saldo de una cuenta (por código) a una fecha, opcionalmente de un socio.
-- p_sign = +1 para saldo deudor (debe - haber), -1 para acreedor (haber - debe).
-- p_as_of null = sin límite de fecha.
create or replace function lending.balance_as_of(
  p_org uuid, p_code text, p_shareholder uuid, p_as_of date, p_sign int
)
returns numeric
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(sum((l.debit - l.credit) * p_sign), 0)::numeric(14,2)
  from lending.journal_lines l
  join lending.journal_entries e on e.id = l.entry_id
  join lending.accounts a on a.id = l.account_id
  where l.org_id = p_org
    and a.code = p_code
    and (p_shareholder is null or l.shareholder_id = p_shareholder)
    and (p_as_of is null or e.entry_date <= p_as_of);
$$;

-- Saldo mínimo que alcanza la cuenta desde `p_from` en adelante (el saldo a
-- esa fecha y el de cada fecha posterior con movimientos), sumando un
-- movimiento hipotético opcional (p_extra en p_extra_date). Sirve para la
-- guarda de caja/capital (con p_extra = 0 sobre el libro ya escrito) y para las
-- vistas previas (con el movimiento hipotético): la misma lógica en ambos.
create or replace function lending.min_balance(
  p_org uuid, p_code text, p_shareholder uuid, p_from date, p_sign int,
  p_extra_date date default null, p_extra numeric default 0
)
returns numeric
language sql
stable
security definer
set search_path = ''
as $$
  with ev as (
    select e.entry_date as d, sum((l.debit - l.credit) * p_sign) as delta
    from lending.journal_lines l
    join lending.journal_entries e on e.id = l.entry_id
    join lending.accounts a on a.id = l.account_id
    where l.org_id = p_org
      and a.code = p_code
      and (p_shareholder is null or l.shareholder_id = p_shareholder)
    group by e.entry_date
    union all
    select p_extra_date, p_extra where p_extra_date is not null and p_extra <> 0
  ),
  g as (select d, sum(delta) as delta from ev group by d),
  run as (select d, sum(delta) over (order by d) as bal from g)
  select coalesce(min(bal), 0)::numeric(14,2)
  from run
  where d >= coalesce((select max(r.d) from run r where r.d <= p_from), '-infinity'::date);
$$;

-- ---------------------------------------------------------------------------
-- Publicación de asientos (única vía de escritura del libro)
-- ---------------------------------------------------------------------------
-- p_lines: arreglo JSON [{account:'1100', debit:10.00, credit:null,
-- shareholder_id, loan_id, client_id}, ...]. Devuelve {id, number}.
create or replace function lending.post_entry(
  p_org          uuid,
  p_date         date,
  p_description  text,
  p_source_type  text,
  p_source_id    uuid,
  p_lines        jsonb,
  p_reverses     uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_closed date;
  v_num bigint;
  v_id uuid;
  v_ln jsonb;
  v_i int := 0;
  v_debit numeric := 0;
  v_credit numeric := 0;
  v_account uuid;
  v_d numeric;
  v_c numeric;
  v_sh uuid;
  v_min numeric;
  v_name text;
begin
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) < 2 then
    perform lending.fail('LND015', 'Un asiento contable necesita al menos dos líneas.');
  end if;
  if p_date is null then
    perform lending.fail('LND006', 'La fecha del asiento es obligatoria.');
  end if;

  -- Toda escritura de libro serializa por organización (caja y capital).
  perform lending.lock_cash(p_org);

  select o.closed_through into v_closed from lending.organizations o where o.id = p_org;
  if v_closed is not null and p_date <= v_closed then
    perform lending.fail('LND011', format('La fecha %s cae en un período cerrado (hasta el %s).', p_date, v_closed));
  end if;

  -- Balance inmediato (el trigger diferido lo vuelve a verificar al COMMIT).
  for v_ln in select * from jsonb_array_elements(p_lines) loop
    v_debit := v_debit + coalesce((v_ln ->> 'debit')::numeric, 0);
    v_credit := v_credit + coalesce((v_ln ->> 'credit')::numeric, 0);
  end loop;
  if v_debit <> v_credit then
    perform lending.fail('LND015', format('El asiento no balancea: debe %s y haber %s.', v_debit, v_credit));
  end if;

  update lending.counters set next = next + 1
   where org_id = p_org and kind = 'entry'
  returning next - 1 into v_num;
  if v_num is null then
    perform lending.fail('LND007', 'La organización no tiene contador de asientos.');
  end if;

  insert into lending.journal_entries (org_id, number, entry_date, description, source_type, source_id, reverses_entry_id, created_by)
  values (p_org, v_num, p_date, left(p_description, 300), p_source_type, p_source_id, p_reverses, auth.uid())
  returning id into v_id;

  for v_ln in select * from jsonb_array_elements(p_lines) loop
    v_i := v_i + 1;
    select a.id into v_account
    from lending.accounts a
    where a.org_id = p_org and a.code = (v_ln ->> 'account') and a.active;
    if v_account is null then
      perform lending.fail('LND006', format('La cuenta contable %s no existe o está inactiva.', coalesce(v_ln ->> 'account', '?')));
    end if;
    v_d := coalesce((v_ln ->> 'debit')::numeric, 0);
    v_c := coalesce((v_ln ->> 'credit')::numeric, 0);
    insert into lending.journal_lines (org_id, entry_id, line_no, account_id, debit, credit, loan_id, shareholder_id, client_id)
    values (
      p_org, v_id, v_i, v_account, v_d, v_c,
      nullif(v_ln ->> 'loan_id', '')::uuid,
      nullif(v_ln ->> 'shareholder_id', '')::uuid,
      nullif(v_ln ->> 'client_id', '')::uuid
    );
  end loop;

  -- Guarda de caja: si el asiento saca dinero de 1100, el saldo no puede quedar
  -- negativo en la fecha del asiento ni en ninguna posterior.
  if exists (
    select 1 from lending.journal_lines l join lending.accounts a on a.id = l.account_id
    where l.entry_id = v_id and a.code = '1100' and l.credit > 0
  ) then
    v_min := lending.min_balance(p_org, '1100', null, p_date, 1);
    if v_min < 0 then
      perform lending.fail('LND001', format(
        'Saldo de caja insuficiente: faltan $%s para completar la operación.',
        to_char(abs(v_min), 'FM999999999990.00')));
    end if;
  end if;

  -- Guarda de capital: el capital de un socio (3100) nunca queda negativo.
  for v_sh in
    select distinct l.shareholder_id
    from lending.journal_lines l join lending.accounts a on a.id = l.account_id
    where l.entry_id = v_id and a.code = '3100' and l.debit > 0 and l.shareholder_id is not null
  loop
    v_min := lending.min_balance(p_org, '3100', v_sh, p_date, -1);
    if v_min < 0 then
      select s.full_name into v_name from lending.shareholders s where s.id = v_sh;
      perform lending.fail('LND001', format(
        'El capital de %s es insuficiente: faltan $%s para completar la operación.',
        coalesce(v_name, 'el socio'), to_char(abs(v_min), 'FM999999999990.00')));
    end if;
  end loop;

  return jsonb_build_object('id', v_id, 'number', v_num);
end;
$$;

-- Asiento espejo (debe y haber intercambiados, mismas etiquetas) del asiento
-- original, que queda referenciado. Se fecha igual que el original si esa
-- fecha sigue abierta; si no, hoy (o el día siguiente al cierre).
create or replace function lending.reverse_entry(
  p_org uuid, p_entry uuid, p_description text, p_source_type text, p_source_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_orig lending.journal_entries;
  v_closed date;
  v_date date;
  v_lines jsonb;
begin
  select * into v_orig from lending.journal_entries e where e.id = p_entry and e.org_id = p_org;
  if not found then
    perform lending.fail('LND006', 'El asiento a revertir no existe.');
  end if;
  if exists (select 1 from lending.journal_entries e where e.reverses_entry_id = p_entry) then
    perform lending.fail('LND006', 'Ese asiento ya fue revertido.');
  end if;

  select o.closed_through into v_closed from lending.organizations o where o.id = p_org;
  v_date := v_orig.entry_date;
  if v_closed is not null and v_date <= v_closed then
    v_date := greatest(lending.org_today(p_org), v_closed + 1);
  end if;

  select jsonb_agg(jsonb_build_object(
           'account', a.code,
           'debit', l.credit,
           'credit', l.debit,
           'loan_id', l.loan_id,
           'shareholder_id', l.shareholder_id,
           'client_id', l.client_id
         ) order by l.line_no)
    into v_lines
  from lending.journal_lines l
  join lending.accounts a on a.id = l.account_id
  where l.entry_id = p_entry;

  return lending.post_entry(p_org, v_date, p_description, p_source_type, p_source_id, v_lines, p_entry)
         || jsonb_build_object('entry_date', v_date);
end;
$$;

-- ---------------------------------------------------------------------------
-- create_organization: ahora siembra el plan de cuentas
-- (misma función que 0030, con la verificación de org_creators).
-- ---------------------------------------------------------------------------
create or replace function lending_api.create_organization(
  p_name              text,
  p_idempotency_key   uuid,
  p_legal_name        text default null,
  p_country           text default 'SV',
  p_currency          text default 'USD',
  p_timezone          text default 'America/El_Salvador',
  p_display_name      text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_org lending.organizations%rowtype;
  v_name text := btrim(coalesce(p_name, ''));
  v_display text;
  v_result jsonb;
  k text;
begin
  if v_uid is null then
    perform lending.fail('LND002', 'Debes iniciar sesión.');
  end if;
  if p_idempotency_key is null then
    perform lending.fail('LND005', 'Falta la llave de idempotencia de la operación.');
  end if;

  -- Serializa reintentos simultáneos de la misma persona.
  perform pg_advisory_xact_lock(hashtextextended('lending.create_org:' || v_uid::text, 0));

  select * into v_org
  from lending.organizations o
  where o.created_by = v_uid and o.creation_key = p_idempotency_key;
  if found then
    return jsonb_build_object('org_id', v_org.id, 'name', v_org.name, 'role', 'owner', 'replayed', true);
  end if;

  if coalesce(auth.jwt() ->> 'aal', '') <> 'aal2' then
    perform lending.fail('LND004', 'Para crear una organización primero activa la verificación en dos pasos.');
  end if;

  if not exists (select 1 from lending.org_creators c where c.auth_user_id = v_uid) then
    perform lending.fail('LND014', 'Tu cuenta no está autorizada para crear organizaciones de crédito.');
  end if;

  if char_length(v_name) < 2 or char_length(v_name) > 120 then
    perform lending.fail('LND006', 'El nombre de la organización debe tener entre 2 y 120 caracteres.');
  end if;
  if coalesce(p_country, '') !~ '^[A-Z]{2}$' or coalesce(p_currency, '') !~ '^[A-Z]{3}$' then
    perform lending.fail('LND006', 'País (2 letras) o moneda (3 letras) inválidos.');
  end if;
  if not exists (select 1 from pg_catalog.pg_timezone_names z where z.name = p_timezone) then
    perform lending.fail('LND006', 'Zona horaria inválida.');
  end if;
  if (select count(*) from lending.organizations o where o.created_by = v_uid) >= 3 then
    perform lending.fail('LND013', 'Alcanzaste el máximo de organizaciones que puedes crear.');
  end if;

  v_display := nullif(btrim(coalesce(p_display_name, '')), '');
  if v_display is null then
    select coalesce(nullif(u.raw_user_meta_data ->> 'full_name', ''), u.email, 'Propietario')
      into v_display
    from auth.users u where u.id = v_uid;
  end if;
  v_display := left(coalesce(v_display, 'Propietario'), 120);

  insert into lending.organizations (name, legal_name, country, currency, timezone, creation_key, created_by)
  values (v_name, nullif(btrim(coalesce(p_legal_name, '')), ''), p_country, p_currency, p_timezone, p_idempotency_key, v_uid)
  returning * into v_org;

  insert into lending.members (org_id, auth_user_id, role, status, display_name, created_by)
  values (v_org.id, v_uid, 'owner', 'active', v_display, v_uid);

  foreach k in array array['client', 'loan', 'receipt', 'entry']
  loop
    insert into lending.counters (org_id, kind, next) values (v_org.id, k, 1);
  end loop;

  perform lending.seed_chart_of_accounts(v_org.id);

  v_result := jsonb_build_object('org_id', v_org.id, 'name', v_org.name, 'role', 'owner', 'replayed', false);

  perform lending.audit(v_org.id, 'create_organization', 'organizations', v_org.id, null,
    jsonb_build_object('name', v_org.name, 'country', v_org.country, 'currency', v_org.currency, 'timezone', v_org.timezone));
  perform lending.idem_end(v_org.id, p_idempotency_key, 'create_organization', v_result);

  return v_result;
end;
$$;

revoke all on function lending_api.create_organization(text, uuid, text, text, text, text, text) from public, anon, authenticated;
grant execute on function lending_api.create_organization(text, uuid, text, text, text, text, text) to authenticated;

-- ---------------------------------------------------------------------------
-- Permisos de las funciones internas: nadie de la API las ejecuta
-- ---------------------------------------------------------------------------
revoke all on function
  lending.check_entry_balance(),
  lending.guard_account(),
  lending.seed_chart_of_accounts(uuid),
  lending.assert_value_date(uuid, date),
  lending.assert_amount(numeric, text),
  lending.lock_cash(uuid),
  lending.balance_as_of(uuid, text, uuid, date, int),
  lending.min_balance(uuid, text, uuid, date, int, date, numeric),
  lending.post_entry(uuid, date, text, text, uuid, jsonb, uuid),
  lending.reverse_entry(uuid, uuid, text, text, uuid)
  from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Backfill: organizaciones que ya existen (creadas en F0/F1) reciben su plan
-- de cuentas. (El contador de socios 'shareholder' se crea la primera vez que
-- se da de alta un socio.) Idempotente.
-- ---------------------------------------------------------------------------
select lending.seed_chart_of_accounts(o.id) from lending.organizations o;
