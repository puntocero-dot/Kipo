-- Kipo Créditos — F2: API de libro contable, socios, capital, caja y gastos
-- (docs/creditos/PLAN.md, secciones 4.5, 5, 7 y 8).
--
-- Vistas de lectura (security_invoker; la RLS de 0036 deja leer solo a
-- owner, admin y auditor):
--   v_accounts            plan de cuentas con saldos (debe, haber y saldo natural)
--   v_journal             asientos con sus líneas (jsonb) y si fueron revertidos
--   v_shareholders        socios con saldo de capital y participación actual
--   v_capital_movements   aportes y retiros (con reversas)
--   v_expenses            gastos (con reversas)
--
-- RPC de escritura (security definer, search_path vacío, llave de
-- idempotencia, rol + aal2 + organización activa ANTES de tocar nada; toda
-- escritura que toca caja toma el advisory lock de la organización):
--   upsert_shareholder, record_capital_movement, reverse_capital_movement,
--   record_expense, reverse_expense, upsert_expense_account     owner/admin
-- RPC de lectura sin efectos:
--   preview_capital_movement, preview_expense                   owner/admin
--   cash_position                                               cualquier miembro
--
-- Retiros de capital y reversas piden MOTIVO obligatorio (una sola persona
-- opera; ver 7.2 punto 5). Si la organización activa `dual_control`, estas
-- operaciones se rechazan hasta que exista el flujo de aprobaciones (F4).
--
-- Códigos de error: LND001 saldo insuficiente (caja o capital del socio),
-- LND006 datos inválidos, LND011 período cerrado, LND015 asiento descuadrado.
--
-- Requiere 0028–0036. Idempotente.

-- ---------------------------------------------------------------------------
-- Auxiliares internos
-- ---------------------------------------------------------------------------

-- Motivo obligatorio (3 a 500 caracteres) para operaciones sensibles.
create or replace function lending.require_reason(p_reason text, p_what text)
returns text
language plpgsql
immutable
security definer
set search_path = ''
as $$
declare
  v text := nullif(btrim(coalesce(p_reason, '')), '');
begin
  if v is null or char_length(v) < 3 then
    perform lending.fail('LND006', format('Indica el motivo (mínimo 3 caracteres) para %s.', p_what));
  end if;
  if char_length(v) > 500 then
    perform lending.fail('LND006', 'El motivo admite hasta 500 caracteres.');
  end if;
  return v;
end;
$$;

-- Con doble control activo, las operaciones sensibles pasarían por
-- lending.approvals; ese flujo llega en F4. Hasta entonces no se ejecutan
-- "a escondidas": se rechazan.
create or replace function lending.assert_single_operator(p_org uuid, p_what text)
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if exists (
    select 1 from lending.organizations o
    where o.id = p_org and coalesce((o.settings ->> 'dual_control')::boolean, false)
  ) then
    perform lending.fail('LND006', format(
      'El doble control está activo y la aprobación de %s todavía no está disponible. Desactívalo en la configuración mientras tanto.', p_what));
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Vistas
-- ---------------------------------------------------------------------------

create or replace view lending_api.v_accounts
with (security_invoker = true) as
select
  a.id,
  a.org_id,
  a.code,
  a.name,
  a.type,
  a.system,
  a.active,
  coalesce(t.debit, 0)::numeric(14,2)  as debit_total,
  coalesce(t.credit, 0)::numeric(14,2) as credit_total,
  -- Saldo natural: deudor para activo y gasto; acreedor para el resto.
  (case when a.type in ('asset', 'expense')
        then coalesce(t.debit, 0) - coalesce(t.credit, 0)
        else coalesce(t.credit, 0) - coalesce(t.debit, 0) end)::numeric(14,2) as balance
from lending.accounts a
left join (
  select l.account_id, sum(l.debit) as debit, sum(l.credit) as credit
  from lending.journal_lines l
  group by l.account_id
) t on t.account_id = a.id;

create or replace view lending_api.v_journal
with (security_invoker = true) as
select
  e.id,
  e.org_id,
  e.number,
  e.entry_date,
  e.description,
  e.source_type,
  e.source_id,
  e.reverses_entry_id,
  r.number as reverses_entry_number,
  exists (select 1 from lending.journal_entries x where x.reverses_entry_id = e.id) as is_reversed,
  (select coalesce(sum(l.debit), 0) from lending.journal_lines l where l.entry_id = e.id)::numeric(14,2) as total,
  (select coalesce(jsonb_agg(jsonb_build_object(
            'line_no', l.line_no,
            'account_code', a.code,
            'account_name', a.name,
            'debit', l.debit::text,
            'credit', l.credit::text,
            'shareholder_id', l.shareholder_id,
            'loan_id', l.loan_id,
            'client_id', l.client_id
          ) order by l.line_no), '[]'::jsonb)
     from lending.journal_lines l
     join lending.accounts a on a.id = l.account_id
    where l.entry_id = e.id) as lines,
  e.created_at,
  e.created_by
from lending.journal_entries e
left join lending.journal_entries r on r.id = e.reverses_entry_id;

create or replace view lending_api.v_shareholders
with (security_invoker = true) as
with bal as (
  select l.org_id, l.shareholder_id, sum(l.credit - l.debit) as capital_balance
  from lending.journal_lines l
  join lending.accounts a on a.id = l.account_id and a.code = '3100'
  where l.shareholder_id is not null
  group by l.org_id, l.shareholder_id
),
tot as (
  select b.org_id, sum(b.capital_balance) as total
  from bal b
  group by b.org_id
),
mv as (
  select m.shareholder_id,
         sum(case when m.kind = 'contribution'
                  then case when m.reverses_id is null then m.amount else -m.amount end else 0 end) as contributed_total,
         sum(case when m.kind = 'withdrawal'
                  then case when m.reverses_id is null then m.amount else -m.amount end else 0 end) as withdrawn_total,
         count(*) as movements_count,
         max(m.value_date) as last_movement_on
  from lending.capital_movements m
  group by m.shareholder_id
)
select
  s.id,
  s.org_id,
  s.code,
  s.full_name,
  s.doc_type,
  s.doc_masked,
  s.phone,
  s.email,
  s.joined_on,
  s.status,
  s.notes,
  s.created_at,
  s.updated_at,
  coalesce(b.capital_balance, 0)::numeric(14,2) as capital_balance,
  coalesce(mv.contributed_total, 0)::numeric(14,2) as contributed_total,
  coalesce(mv.withdrawn_total, 0)::numeric(14,2) as withdrawn_total,
  coalesce(mv.movements_count, 0)::int as movements_count,
  mv.last_movement_on,
  (case when coalesce(t.total, 0) > 0
        then round(coalesce(b.capital_balance, 0) * 100 / t.total, 4)
        else 0 end)::numeric(9,4) as share_pct
from lending.shareholders s
left join bal b on b.shareholder_id = s.id
left join tot t on t.org_id = s.org_id
left join mv on mv.shareholder_id = s.id;

create or replace view lending_api.v_capital_movements
with (security_invoker = true) as
select
  m.id,
  m.org_id,
  m.shareholder_id,
  s.code as shareholder_code,
  s.full_name as shareholder_name,
  m.kind,
  m.amount,
  -- Efecto sobre el capital del socio (aporte +, retiro −; una reversa invierte el signo).
  (case when m.kind in ('contribution', 'dividend_reinvested') then m.amount else -m.amount end
     * case when m.reverses_id is null then 1 else -1 end)::numeric(14,2) as signed_amount,
  m.value_date,
  m.method,
  m.reference,
  m.reason,
  m.journal_entry_id,
  e.number as entry_number,
  m.reverses_id,
  (m.reverses_id is not null) as is_reversal,
  exists (select 1 from lending.capital_movements x where x.reverses_id = m.id) as is_reversed,
  m.created_at,
  m.created_by,
  (select mb.display_name from lending.members mb where mb.org_id = m.org_id and mb.auth_user_id = m.created_by) as created_by_name
from lending.capital_movements m
join lending.shareholders s on s.id = m.shareholder_id
join lending.journal_entries e on e.id = m.journal_entry_id;

create or replace view lending_api.v_expenses
with (security_invoker = true) as
select
  x.id,
  x.org_id,
  x.account_id,
  a.code as account_code,
  a.name as account_name,
  x.amount,
  -- Efecto en el gasto (una reversa resta).
  (case when x.reverses_id is null then x.amount else -x.amount end)::numeric(14,2) as signed_amount,
  x.value_date,
  x.description,
  x.supplier,
  x.reason,
  x.journal_entry_id,
  e.number as entry_number,
  x.reverses_id,
  (x.reverses_id is not null) as is_reversal,
  exists (select 1 from lending.expenses y where y.reverses_id = x.id) as is_reversed,
  x.created_at,
  x.created_by,
  (select mb.display_name from lending.members mb where mb.org_id = x.org_id and mb.auth_user_id = x.created_by) as created_by_name
from lending.expenses x
join lending.accounts a on a.id = x.account_id
join lending.journal_entries e on e.id = x.journal_entry_id;

revoke all on lending_api.v_accounts, lending_api.v_journal, lending_api.v_shareholders,
              lending_api.v_capital_movements, lending_api.v_expenses
  from public, anon, authenticated;
grant select on lending_api.v_accounts, lending_api.v_journal, lending_api.v_shareholders,
                lending_api.v_capital_movements, lending_api.v_expenses
  to authenticated;

-- ---------------------------------------------------------------------------
-- cash_position(org, as_of, from)
-- ---------------------------------------------------------------------------
-- Caja derivada ÚNICAMENTE de la cuenta 1100. `balance` = saldo a `as_of`;
-- `inflows`/`outflows` = movimientos del período [from, as_of] (por defecto, el
-- mes de `as_of`); opening + inflows − outflows = balance. Cualquier miembro
-- puede consultarla (los asesores necesitan saber cuánto hay para prestar).
create or replace function lending_api.cash_position(
  p_org_id  uuid,
  p_as_of   date default null,
  p_from    date default null
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_as_of date;
  v_from date;
  v_opening numeric;
  v_in numeric;
  v_out numeric;
  v_by jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin', 'officer', 'cashier', 'auditor']);
  perform lending.assert_org_active(p_org_id);

  v_as_of := coalesce(p_as_of, lending.org_today(p_org_id));
  v_from := coalesce(p_from, date_trunc('month', v_as_of)::date);
  if v_from > v_as_of then
    perform lending.fail('LND006', 'La fecha inicial del período no puede ser posterior a la final.');
  end if;

  v_opening := lending.balance_as_of(p_org_id, '1100', null, v_from - 1, 1);

  select coalesce(sum(l.debit), 0), coalesce(sum(l.credit), 0)
    into v_in, v_out
  from lending.journal_lines l
  join lending.journal_entries e on e.id = l.entry_id
  join lending.accounts a on a.id = l.account_id
  where l.org_id = p_org_id and a.code = '1100'
    and e.entry_date between v_from and v_as_of;

  select coalesce(jsonb_agg(jsonb_build_object(
           'source_type', s.source_type,
           'inflows', round(s.i, 2)::text,
           'outflows', round(s.o, 2)::text
         ) order by s.source_type), '[]'::jsonb)
    into v_by
  from (
    select e.source_type, sum(l.debit) as i, sum(l.credit) as o
    from lending.journal_lines l
    join lending.journal_entries e on e.id = l.entry_id
    join lending.accounts a on a.id = l.account_id
    where l.org_id = p_org_id and a.code = '1100'
      and e.entry_date between v_from and v_as_of
    group by e.source_type
  ) s;

  return jsonb_build_object(
    'org_id', p_org_id,
    'as_of', v_as_of,
    'from', v_from,
    'balance', round(lending.balance_as_of(p_org_id, '1100', null, v_as_of, 1), 2)::text,
    'opening', round(v_opening, 2)::text,
    'inflows', round(v_in, 2)::text,
    'outflows', round(v_out, 2)::text,
    'by_source', v_by
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- upsert_shareholder
-- ---------------------------------------------------------------------------
create or replace function lending_api.upsert_shareholder(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_shareholder       jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_key text;
  v_id uuid;
  v_is_new boolean;
  v_old lending.shareholders;
  v_new lending.shareholders;
  v_n bigint;
  v_today date;
  v_doc_type text;
  v_doc_raw text;
  v_doc_norm text;
  v_hash text;
  v_dup text;
  v_val text;
  v_cap numeric;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'upsert_shareholder');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  if p_shareholder is null or jsonb_typeof(p_shareholder) <> 'object' then
    perform lending.fail('LND006', 'Faltan los datos del socio.');
  end if;
  for v_key in select jsonb_object_keys(p_shareholder) loop
    if v_key <> all (array['id', 'full_name', 'phone', 'email', 'joined_on', 'status', 'notes', 'doc_type', 'doc_number']) then
      perform lending.fail('LND006', format('Campo desconocido en la ficha del socio: %s.', v_key));
    end if;
  end loop;

  if p_shareholder ? 'id' and jsonb_typeof(p_shareholder -> 'id') <> 'null' and nullif(p_shareholder ->> 'id', '') is not null then
    begin
      v_id := (p_shareholder ->> 'id')::uuid;
    exception when others then
      perform lending.fail('LND006', 'El identificador del socio no es válido.');
    end;
  end if;
  v_is_new := v_id is null;
  v_today := lending.org_today(p_org_id);

  if v_is_new then
    v_new.org_id := p_org_id;
    v_new.status := 'active';
    v_new.joined_on := v_today;
  else
    select * into v_old from lending.shareholders s where s.id = v_id and s.org_id = p_org_id for update;
    if not found then
      perform lending.fail('LND006', 'El socio no existe en esta organización.');
    end if;
    v_new := v_old;
  end if;

  if p_shareholder ? 'full_name' then v_new.full_name := lending.json_text(p_shareholder, 'full_name', 'El nombre', 2, 160, true); end if;
  if p_shareholder ? 'phone' then
    v_new.phone := lending.json_text(p_shareholder, 'phone', 'El teléfono', 6, 30);
    if v_new.phone is not null and v_new.phone !~ '^[0-9+()\-\s.]{6,30}$' then
      perform lending.fail('LND006', 'El teléfono solo admite números, espacios y + ( ) - .');
    end if;
  end if;
  if p_shareholder ? 'email' then
    v_new.email := lending.json_text(p_shareholder, 'email', 'El correo', 5, 160);
    if v_new.email is not null and v_new.email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
      perform lending.fail('LND006', 'El correo no tiene un formato válido.');
    end if;
  end if;
  if p_shareholder ? 'notes' then v_new.notes := lending.json_text(p_shareholder, 'notes', 'Las notas', 1, 500); end if;
  if p_shareholder ? 'joined_on' then
    v_new.joined_on := coalesce(lending.json_date(p_shareholder, 'joined_on', 'La fecha de ingreso'), v_new.joined_on);
    if v_new.joined_on < date '1990-01-01' or v_new.joined_on > v_today then
      perform lending.fail('LND006', 'La fecha de ingreso no es razonable (no puede ser futura).');
    end if;
  end if;
  if p_shareholder ? 'status' then
    v_val := lending.json_text(p_shareholder, 'status', 'El estado', 6, 8, true);
    if v_val not in ('active', 'inactive') then
      perform lending.fail('LND006', 'El estado del socio debe ser activo o inactivo.');
    end if;
    v_new.status := v_val;
  end if;
  if v_new.full_name is null then
    perform lending.fail('LND006', 'El nombre del socio es obligatorio.');
  end if;

  -- Documento (opcional): se guarda enmascarado y su hash; no el número.
  if (p_shareholder ? 'doc_number' and nullif(btrim(coalesce(p_shareholder ->> 'doc_number', '')), '') is not null)
     or (p_shareholder ? 'doc_type' and nullif(btrim(coalesce(p_shareholder ->> 'doc_type', '')), '') is not null) then
    v_doc_type := upper(coalesce(lending.json_text(p_shareholder, 'doc_type', 'El tipo de documento', 3, 9, true), ''));
    if v_doc_type not in ('DUI', 'NIT', 'PASAPORTE', 'OTRO') then
      perform lending.fail('LND006', 'El tipo de documento debe ser DUI, NIT, PASAPORTE u OTRO.');
    end if;
    v_doc_raw := lending.json_text(p_shareholder, 'doc_number', 'El número de documento', 4, 40, true);
    v_doc_norm := lending.normalize_doc(v_doc_raw);
    if v_doc_type = 'DUI' and v_doc_norm !~ '^[0-9]{9}$' then
      perform lending.fail('LND006', 'El DUI debe tener 9 dígitos.');
    elsif v_doc_type = 'NIT' and v_doc_norm !~ '^[0-9]{14}$' then
      perform lending.fail('LND006', 'El NIT debe tener 14 dígitos.');
    elsif v_doc_type in ('PASAPORTE', 'OTRO') and v_doc_norm !~ '^[A-Z0-9]{4,20}$' then
      perform lending.fail('LND006', 'El número de documento debe tener entre 4 y 20 letras o dígitos.');
    end if;
    v_hash := lending.doc_hash(v_doc_norm);

    perform pg_advisory_xact_lock(hashtextextended('lending.sharedoc:' || p_org_id::text || ':' || v_doc_type || ':' || v_hash, 0));
    select s.code into v_dup
    from lending.shareholders s
    where s.org_id = p_org_id and s.doc_type = v_doc_type and s.doc_number_hash = v_hash
      and (v_id is null or s.id <> v_id)
    limit 1;
    if v_dup is not null then
      perform lending.fail('LND006', format('Ya existe un socio con ese documento (%s).', v_dup));
    end if;
    v_new.doc_type := v_doc_type;
    v_new.doc_masked := lending.mask_doc(v_doc_norm);
    v_new.doc_number_hash := v_hash;
  end if;

  -- Un socio con capital no se desactiva: primero se retira o se revierte.
  if not v_is_new and v_new.status = 'inactive' and v_old.status = 'active' then
    perform lending.lock_cash(p_org_id);
    v_cap := lending.balance_as_of(p_org_id, '3100', v_id, null, -1);
    if v_cap <> 0 then
      perform lending.fail('LND006', 'No se puede desactivar a un socio con capital. Registra primero el retiro.');
    end if;
  end if;

  if v_is_new then
    -- El contador de socios se crea con la primera alta (los de F0 no cambian).
    insert into lending.counters (org_id, kind, next) values (p_org_id, 'shareholder', 1)
    on conflict (org_id, kind) do nothing;
    update lending.counters set next = next + 1
     where org_id = p_org_id and kind = 'shareholder'
    returning next - 1 into v_n;
    if v_n is null then
      perform lending.fail('LND007', 'La organización no tiene contador de socios.');
    end if;
    v_new.code := 'SO-' || lpad(v_n::text, 6, '0');
    insert into lending.shareholders (
      org_id, code, full_name, doc_type, doc_masked, doc_number_hash, phone, email, joined_on, status, notes, created_by, updated_by
    ) values (
      p_org_id, v_new.code, v_new.full_name, v_new.doc_type, v_new.doc_masked, v_new.doc_number_hash,
      v_new.phone, v_new.email, v_new.joined_on, v_new.status, v_new.notes, auth.uid(), auth.uid()
    ) returning * into v_new;
    v_id := v_new.id;
  else
    update lending.shareholders set
      full_name = v_new.full_name, doc_type = v_new.doc_type, doc_masked = v_new.doc_masked,
      doc_number_hash = v_new.doc_number_hash, phone = v_new.phone, email = v_new.email,
      joined_on = v_new.joined_on, status = v_new.status, notes = v_new.notes,
      updated_at = now(), updated_by = auth.uid()
    where id = v_id
    returning * into v_new;
  end if;

  v_result := jsonb_build_object('shareholder_id', v_id, 'code', v_new.code, 'created', v_is_new, 'replayed', false);

  perform lending.audit(
    p_org_id,
    case when v_is_new then 'create_shareholder' else 'update_shareholder' end,
    'shareholders', v_id,
    case when v_is_new then null else to_jsonb(v_old) - 'doc_number_hash' end,
    to_jsonb(v_new) - 'doc_number_hash'
  );
  perform lending.idem_end(p_org_id, p_idempotency_key, 'upsert_shareholder', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- Aportes y retiros de capital
-- ---------------------------------------------------------------------------

-- Vista previa sin efectos: qué pasará con la caja y el capital del socio.
create or replace function lending_api.preview_capital_movement(
  p_org_id          uuid,
  p_shareholder_id  uuid,
  p_kind            text,
  p_amount          numeric,
  p_value_date      date
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_sh lending.shareholders;
  v_sign int;
  v_cash_before numeric;
  v_cap_before numeric;
  v_total numeric;
  v_min_cash numeric;
  v_min_cap numeric;
  v_code text;
  v_problem text;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_org_active(p_org_id);

  if p_kind is null or p_kind not in ('contribution', 'withdrawal') then
    perform lending.fail('LND006', 'El tipo de movimiento debe ser aporte o retiro.');
  end if;
  perform lending.assert_amount(p_amount, 'El monto');
  perform lending.assert_value_date(p_org_id, p_value_date);

  select * into v_sh from lending.shareholders s where s.id = p_shareholder_id and s.org_id = p_org_id;
  if not found then
    perform lending.fail('LND006', 'El socio no existe en esta organización.');
  end if;

  v_sign := case when p_kind = 'contribution' then 1 else -1 end;
  v_cash_before := lending.balance_as_of(p_org_id, '1100', null, p_value_date, 1);
  v_cap_before := lending.balance_as_of(p_org_id, '3100', p_shareholder_id, null, -1);
  v_total := lending.balance_as_of(p_org_id, '3100', null, null, -1);

  if p_kind = 'contribution' and v_sh.status <> 'active' then
    v_code := 'LND006';
    v_problem := 'El socio está inactivo: no puede aportar.';
  elsif p_kind = 'withdrawal' then
    v_min_cash := lending.min_balance(p_org_id, '1100', null, p_value_date, 1, p_value_date, -p_amount);
    v_min_cap := lending.min_balance(p_org_id, '3100', p_shareholder_id, p_value_date, -1, p_value_date, -p_amount);
    if v_min_cap < 0 then
      v_code := 'LND001';
      v_problem := format('El capital de %s es insuficiente: faltan $%s.', v_sh.full_name, to_char(abs(v_min_cap), 'FM999999999990.00'));
    elsif v_min_cash < 0 then
      v_code := 'LND001';
      v_problem := format('Saldo de caja insuficiente: faltan $%s.', to_char(abs(v_min_cash), 'FM999999999990.00'));
    end if;
  end if;

  return jsonb_build_object(
    'ok', v_problem is null,
    'problem_code', v_code,
    'problem', v_problem,
    'kind', p_kind,
    'amount', round(p_amount, 2)::text,
    'value_date', p_value_date,
    'shareholder', jsonb_build_object('id', v_sh.id, 'code', v_sh.code, 'full_name', v_sh.full_name, 'status', v_sh.status),
    'cash_before', round(v_cash_before, 2)::text,
    'cash_after', round(v_cash_before + v_sign * p_amount, 2)::text,
    'capital_before', round(v_cap_before, 2)::text,
    'capital_after', round(v_cap_before + v_sign * p_amount, 2)::text,
    'share_pct_before', (case when v_total > 0 then round(v_cap_before * 100 / v_total, 2) else 0 end)::text,
    'share_pct_after', (case when v_total + v_sign * p_amount > 0
                             then round((v_cap_before + v_sign * p_amount) * 100 / (v_total + v_sign * p_amount), 2)
                             else 0 end)::text
  );
end;
$$;

create or replace function lending_api.record_capital_movement(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_shareholder_id    uuid,
  p_kind              text,
  p_amount            numeric,
  p_value_date        date,
  p_method            text default 'cash',
  p_reference         text default null,
  p_reason            text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_sh lending.shareholders;
  v_ref text := nullif(btrim(coalesce(p_reference, '')), '');
  v_reason text;
  v_mov uuid := gen_random_uuid();
  v_entry jsonb;
  v_lines jsonb;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'record_capital_movement');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  if p_kind is null or p_kind not in ('contribution', 'withdrawal') then
    perform lending.fail('LND006', 'El tipo de movimiento debe ser aporte o retiro.');
  end if;
  perform lending.assert_amount(p_amount, 'El monto');
  perform lending.assert_value_date(p_org_id, p_value_date);
  if p_method is null or p_method not in ('cash', 'transfer', 'deposit', 'other') then
    perform lending.fail('LND006', 'El método debe ser efectivo, transferencia, depósito u otro.');
  end if;
  if v_ref is not null and char_length(v_ref) > 120 then
    perform lending.fail('LND006', 'La referencia admite hasta 120 caracteres.');
  end if;
  if p_kind = 'withdrawal' then
    v_reason := lending.require_reason(p_reason, 'retirar capital');
    perform lending.assert_single_operator(p_org_id, 'retiros de capital');
  else
    v_reason := nullif(btrim(coalesce(p_reason, '')), '');
    if v_reason is not null and char_length(v_reason) > 500 then
      perform lending.fail('LND006', 'El motivo admite hasta 500 caracteres.');
    end if;
  end if;

  -- Toda escritura que toca la caja serializa por organización.
  perform lending.lock_cash(p_org_id);

  select * into v_sh from lending.shareholders s where s.id = p_shareholder_id and s.org_id = p_org_id for update;
  if not found then
    perform lending.fail('LND006', 'El socio no existe en esta organización.');
  end if;
  if p_kind = 'contribution' and v_sh.status <> 'active' then
    perform lending.fail('LND006', 'El socio está inactivo: no puede aportar.');
  end if;

  if p_kind = 'contribution' then
    v_lines := jsonb_build_array(
      jsonb_build_object('account', '1100', 'debit', round(p_amount, 2)),
      jsonb_build_object('account', '3100', 'credit', round(p_amount, 2), 'shareholder_id', v_sh.id)
    );
  else
    v_lines := jsonb_build_array(
      jsonb_build_object('account', '3100', 'debit', round(p_amount, 2), 'shareholder_id', v_sh.id),
      jsonb_build_object('account', '1100', 'credit', round(p_amount, 2))
    );
  end if;

  -- post_entry valida período cerrado, balance, caja >= 0 y capital >= 0 (LND001/LND011/LND015).
  v_entry := lending.post_entry(
    p_org_id, p_value_date,
    case when p_kind = 'contribution' then 'Aporte de capital — ' else 'Retiro de capital — ' end || v_sh.code || ' ' || v_sh.full_name,
    'capital', v_mov, v_lines
  );

  insert into lending.capital_movements (
    id, org_id, shareholder_id, kind, amount, value_date, method, reference, reason, journal_entry_id, created_by
  ) values (
    v_mov, p_org_id, v_sh.id, p_kind, round(p_amount, 2), p_value_date, p_method, v_ref, v_reason,
    (v_entry ->> 'id')::uuid, auth.uid()
  );

  v_result := jsonb_build_object(
    'movement_id', v_mov,
    'shareholder_id', v_sh.id,
    'kind', p_kind,
    'amount', round(p_amount, 2)::text,
    'value_date', p_value_date,
    'entry_id', v_entry -> 'id',
    'entry_number', (v_entry ->> 'number')::bigint,
    'capital_balance', round(lending.balance_as_of(p_org_id, '3100', v_sh.id, null, -1), 2)::text,
    'cash_balance', round(lending.balance_as_of(p_org_id, '1100', null, null, 1), 2)::text,
    'replayed', false
  );

  perform lending.audit(p_org_id,
    case when p_kind = 'contribution' then 'record_capital_contribution' else 'record_capital_withdrawal' end,
    'capital_movements', v_mov, null,
    jsonb_build_object('shareholder', v_sh.code, 'kind', p_kind, 'amount', round(p_amount, 2)::text,
                       'value_date', p_value_date, 'entry_number', (v_entry ->> 'number')::bigint,
                       'reason', v_reason, 'self_approved', p_kind = 'withdrawal'));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'record_capital_movement', v_result);
  return v_result;
end;
$$;

create or replace function lending_api.reverse_capital_movement(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_movement_id       uuid,
  p_reason            text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_orig lending.capital_movements;
  v_sh lending.shareholders;
  v_reason text;
  v_rev uuid := gen_random_uuid();
  v_entry jsonb;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'reverse_capital_movement');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  v_reason := lending.require_reason(p_reason, 'revertir el movimiento');
  perform lending.assert_single_operator(p_org_id, 'reversas');
  perform lending.lock_cash(p_org_id);

  select * into v_orig from lending.capital_movements m where m.id = p_movement_id and m.org_id = p_org_id;
  if not found then
    perform lending.fail('LND006', 'El movimiento no existe en esta organización.');
  end if;
  if v_orig.reverses_id is not null then
    perform lending.fail('LND006', 'Una reversa no se puede revertir: registra el movimiento de nuevo.');
  end if;
  if exists (select 1 from lending.capital_movements m where m.reverses_id = v_orig.id) then
    perform lending.fail('LND006', 'Ese movimiento ya fue revertido.');
  end if;
  select * into v_sh from lending.shareholders s where s.id = v_orig.shareholder_id;

  v_entry := lending.reverse_entry(
    p_org_id, v_orig.journal_entry_id,
    'Reversa de ' || case when v_orig.kind = 'withdrawal' then 'retiro' else 'aporte' end || ' de capital — ' || v_sh.code || ' ' || v_sh.full_name,
    'capital', v_rev
  );

  insert into lending.capital_movements (
    id, org_id, shareholder_id, kind, amount, value_date, method, reference, reason, journal_entry_id, reverses_id, created_by
  ) values (
    v_rev, p_org_id, v_orig.shareholder_id, v_orig.kind, v_orig.amount, (v_entry ->> 'entry_date')::date,
    v_orig.method, v_orig.reference, v_reason, (v_entry ->> 'id')::uuid, v_orig.id, auth.uid()
  );

  v_result := jsonb_build_object(
    'movement_id', v_rev,
    'reverses_id', v_orig.id,
    'amount', v_orig.amount::text,
    'entry_id', v_entry -> 'id',
    'entry_number', (v_entry ->> 'number')::bigint,
    'capital_balance', round(lending.balance_as_of(p_org_id, '3100', v_orig.shareholder_id, null, -1), 2)::text,
    'cash_balance', round(lending.balance_as_of(p_org_id, '1100', null, null, 1), 2)::text,
    'replayed', false
  );

  perform lending.audit(p_org_id, 'reverse_capital_movement', 'capital_movements', v_rev,
    jsonb_build_object('reverses', v_orig.id, 'kind', v_orig.kind, 'amount', v_orig.amount::text),
    jsonb_build_object('shareholder', v_sh.code, 'reason', v_reason, 'self_approved', true,
                       'entry_number', (v_entry ->> 'number')::bigint));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'reverse_capital_movement', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- Gastos
-- ---------------------------------------------------------------------------

-- Cuentas de gasto que se pueden elegir: tipo gasto, activas, y no la de
-- incobrables (5200), que solo la mueve el castigo de cartera.
create or replace function lending.expense_account(p_org uuid, p_account uuid)
returns lending.accounts
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_acc lending.accounts;
begin
  select * into v_acc from lending.accounts a where a.id = p_account and a.org_id = p_org;
  if not found or v_acc.type <> 'expense' or v_acc.code = '5200' then
    perform lending.fail('LND006', 'Elige una cuenta de gasto operativo válida.');
  end if;
  if not v_acc.active then
    perform lending.fail('LND006', 'La cuenta de gasto elegida está inactiva.');
  end if;
  return v_acc;
end;
$$;

create or replace function lending_api.preview_expense(
  p_org_id      uuid,
  p_account_id  uuid,
  p_amount      numeric,
  p_value_date  date
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_acc lending.accounts;
  v_cash_before numeric;
  v_min numeric;
  v_problem text;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_org_active(p_org_id);
  perform lending.assert_amount(p_amount, 'El monto');
  perform lending.assert_value_date(p_org_id, p_value_date);
  v_acc := lending.expense_account(p_org_id, p_account_id);

  v_cash_before := lending.balance_as_of(p_org_id, '1100', null, p_value_date, 1);
  v_min := lending.min_balance(p_org_id, '1100', null, p_value_date, 1, p_value_date, -p_amount);
  if v_min < 0 then
    v_problem := format('Saldo de caja insuficiente: faltan $%s.', to_char(abs(v_min), 'FM999999999990.00'));
  end if;

  return jsonb_build_object(
    'ok', v_problem is null,
    'problem_code', case when v_problem is null then null else 'LND001' end,
    'problem', v_problem,
    'amount', round(p_amount, 2)::text,
    'value_date', p_value_date,
    'account', jsonb_build_object('id', v_acc.id, 'code', v_acc.code, 'name', v_acc.name),
    'cash_before', round(v_cash_before, 2)::text,
    'cash_after', round(v_cash_before - p_amount, 2)::text
  );
end;
$$;

create or replace function lending_api.record_expense(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_account_id        uuid,
  p_amount            numeric,
  p_value_date        date,
  p_description       text,
  p_supplier          text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_acc lending.accounts;
  v_desc text := nullif(btrim(coalesce(p_description, '')), '');
  v_sup text := nullif(btrim(coalesce(p_supplier, '')), '');
  v_exp uuid := gen_random_uuid();
  v_entry jsonb;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'record_expense');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  perform lending.assert_amount(p_amount, 'El monto');
  perform lending.assert_value_date(p_org_id, p_value_date);
  if v_desc is null or char_length(v_desc) < 2 or char_length(v_desc) > 300 then
    perform lending.fail('LND006', 'La descripción del gasto debe tener entre 2 y 300 caracteres.');
  end if;
  if v_sup is not null and char_length(v_sup) > 120 then
    perform lending.fail('LND006', 'El proveedor admite hasta 120 caracteres.');
  end if;

  perform lending.lock_cash(p_org_id);
  v_acc := lending.expense_account(p_org_id, p_account_id);

  v_entry := lending.post_entry(
    p_org_id, p_value_date, 'Gasto — ' || v_desc, 'expense', v_exp,
    jsonb_build_array(
      jsonb_build_object('account', v_acc.code, 'debit', round(p_amount, 2)),
      jsonb_build_object('account', '1100', 'credit', round(p_amount, 2))
    )
  );

  insert into lending.expenses (id, org_id, account_id, amount, value_date, description, supplier, journal_entry_id, created_by)
  values (v_exp, p_org_id, v_acc.id, round(p_amount, 2), p_value_date, v_desc, v_sup, (v_entry ->> 'id')::uuid, auth.uid());

  v_result := jsonb_build_object(
    'expense_id', v_exp,
    'account_code', v_acc.code,
    'amount', round(p_amount, 2)::text,
    'value_date', p_value_date,
    'entry_id', v_entry -> 'id',
    'entry_number', (v_entry ->> 'number')::bigint,
    'cash_balance', round(lending.balance_as_of(p_org_id, '1100', null, null, 1), 2)::text,
    'replayed', false
  );

  perform lending.audit(p_org_id, 'record_expense', 'expenses', v_exp, null,
    jsonb_build_object('account', v_acc.code, 'amount', round(p_amount, 2)::text, 'value_date', p_value_date,
                       'description', v_desc, 'supplier', v_sup, 'entry_number', (v_entry ->> 'number')::bigint));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'record_expense', v_result);
  return v_result;
end;
$$;

create or replace function lending_api.reverse_expense(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_expense_id        uuid,
  p_reason            text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_orig lending.expenses;
  v_reason text;
  v_rev uuid := gen_random_uuid();
  v_entry jsonb;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'reverse_expense');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  v_reason := lending.require_reason(p_reason, 'revertir el gasto');
  perform lending.assert_single_operator(p_org_id, 'reversas');
  perform lending.lock_cash(p_org_id);

  select * into v_orig from lending.expenses x where x.id = p_expense_id and x.org_id = p_org_id;
  if not found then
    perform lending.fail('LND006', 'El gasto no existe en esta organización.');
  end if;
  if v_orig.reverses_id is not null then
    perform lending.fail('LND006', 'Una reversa no se puede revertir: registra el gasto de nuevo.');
  end if;
  if exists (select 1 from lending.expenses x where x.reverses_id = v_orig.id) then
    perform lending.fail('LND006', 'Ese gasto ya fue revertido.');
  end if;

  v_entry := lending.reverse_entry(
    p_org_id, v_orig.journal_entry_id, 'Reversa de gasto — ' || left(v_orig.description, 240), 'expense', v_rev
  );

  insert into lending.expenses (
    id, org_id, account_id, amount, value_date, description, supplier, reason, journal_entry_id, reverses_id, created_by
  ) values (
    v_rev, p_org_id, v_orig.account_id, v_orig.amount, (v_entry ->> 'entry_date')::date,
    left('Reversa: ' || v_orig.description, 300), v_orig.supplier, v_reason,
    (v_entry ->> 'id')::uuid, v_orig.id, auth.uid()
  );

  v_result := jsonb_build_object(
    'expense_id', v_rev,
    'reverses_id', v_orig.id,
    'amount', v_orig.amount::text,
    'entry_id', v_entry -> 'id',
    'entry_number', (v_entry ->> 'number')::bigint,
    'cash_balance', round(lending.balance_as_of(p_org_id, '1100', null, null, 1), 2)::text,
    'replayed', false
  );

  perform lending.audit(p_org_id, 'reverse_expense', 'expenses', v_rev,
    jsonb_build_object('reverses', v_orig.id, 'amount', v_orig.amount::text),
    jsonb_build_object('reason', v_reason, 'self_approved', true, 'entry_number', (v_entry ->> 'number')::bigint));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'reverse_expense', v_result);
  return v_result;
end;
$$;

-- Subcuentas de gasto personalizadas (5110–5199, system = false). Se pueden
-- renombrar y desactivar; nunca borrar ni cambiar de código.
create or replace function lending_api.upsert_expense_account(
  p_org_id            uuid,
  p_idempotency_key   uuid,
  p_account           jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev jsonb;
  v_key text;
  v_id uuid;
  v_old lending.accounts;
  v_name text;
  v_code text;
  v_active boolean;
  v_is_new boolean;
  v_result jsonb;
begin
  perform lending.assert_role(p_org_id, array['owner', 'admin']);
  perform lending.assert_aal2(p_org_id);
  perform lending.assert_org_active(p_org_id);
  v_prev := lending.idem_begin(p_org_id, p_idempotency_key, 'upsert_expense_account');
  if v_prev is not null then
    return v_prev || jsonb_build_object('replayed', true);
  end if;

  if p_account is null or jsonb_typeof(p_account) <> 'object' then
    perform lending.fail('LND006', 'Faltan los datos de la cuenta.');
  end if;
  for v_key in select jsonb_object_keys(p_account) loop
    if v_key <> all (array['id', 'name', 'code', 'active']) then
      perform lending.fail('LND006', format('Campo desconocido en la cuenta: %s.', v_key));
    end if;
  end loop;

  if nullif(p_account ->> 'id', '') is not null then
    begin
      v_id := (p_account ->> 'id')::uuid;
    exception when others then
      perform lending.fail('LND006', 'El identificador de la cuenta no es válido.');
    end;
  end if;
  v_is_new := v_id is null;
  v_name := lending.json_text(p_account, 'name', 'El nombre de la cuenta', 2, 80, v_is_new);

  perform lending.lock_cash(p_org_id);   -- serializa la asignación de códigos

  if v_is_new then
    v_code := lending.json_text(p_account, 'code', 'El código', 4, 4);
    if v_code is null then
      select min(c)::text into v_code
      from generate_series(5110, 5190, 10) c
      where not exists (select 1 from lending.accounts a where a.org_id = p_org_id and a.code = c::text);
      if v_code is null then
        select min(c)::text into v_code
        from generate_series(5111, 5199) c
        where not exists (select 1 from lending.accounts a where a.org_id = p_org_id and a.code = c::text);
      end if;
      if v_code is null then
        perform lending.fail('LND006', 'No quedan códigos de gasto libres (5110 a 5199).');
      end if;
    elsif v_code !~ '^51(1[0-9]|[2-9][0-9])$' then
      perform lending.fail('LND006', 'El código de una subcuenta de gasto va de 5110 a 5199.');
    end if;
    if exists (select 1 from lending.accounts a where a.org_id = p_org_id and a.code = v_code) then
      perform lending.fail('LND006', format('Ya existe la cuenta %s.', v_code));
    end if;
    if exists (select 1 from lending.accounts a where a.org_id = p_org_id and lower(btrim(a.name)) = lower(v_name)) then
      perform lending.fail('LND006', 'Ya existe una cuenta con ese nombre.');
    end if;
    insert into lending.accounts (org_id, code, name, type, system, created_by)
    values (p_org_id, v_code, v_name, 'expense', false, auth.uid())
    returning id into v_id;
  else
    select * into v_old from lending.accounts a where a.id = v_id and a.org_id = p_org_id for update;
    if not found then
      perform lending.fail('LND006', 'La cuenta no existe en esta organización.');
    end if;
    if v_old.system or v_old.type <> 'expense' then
      perform lending.fail('LND006', 'Las cuentas del plan base no se modifican.');
    end if;
    if p_account ? 'code' and nullif(p_account ->> 'code', '') is not null and p_account ->> 'code' <> v_old.code then
      perform lending.fail('LND006', 'El código de una cuenta no se puede cambiar.');
    end if;
    if p_account ? 'active' then
      if jsonb_typeof(p_account -> 'active') <> 'boolean' then
        perform lending.fail('LND006', 'El estado de la cuenta debe ser verdadero o falso.');
      end if;
      v_active := (p_account ->> 'active')::boolean;
    end if;
    if v_name is not null and exists (
      select 1 from lending.accounts a where a.org_id = p_org_id and a.id <> v_id and lower(btrim(a.name)) = lower(v_name)
    ) then
      perform lending.fail('LND006', 'Ya existe una cuenta con ese nombre.');
    end if;
    update lending.accounts set name = coalesce(v_name, name), active = coalesce(v_active, active) where id = v_id
    returning code into v_code;
  end if;

  v_result := jsonb_build_object('account_id', v_id, 'code', v_code, 'created', v_is_new, 'replayed', false);
  perform lending.audit(p_org_id, case when v_is_new then 'create_expense_account' else 'update_expense_account' end,
    'accounts', v_id, case when v_is_new then null else to_jsonb(v_old) end,
    jsonb_build_object('code', v_code, 'name', coalesce(v_name, v_old.name), 'active', coalesce(v_active, v_old.active, true)));
  perform lending.idem_end(p_org_id, p_idempotency_key, 'upsert_expense_account', v_result);
  return v_result;
end;
$$;

-- ---------------------------------------------------------------------------
-- Permisos
-- ---------------------------------------------------------------------------
revoke all on function
  lending.require_reason(text, text),
  lending.assert_single_operator(uuid, text),
  lending.expense_account(uuid, uuid)
  from public, anon, authenticated;

revoke all on function lending_api.cash_position(uuid, date, date) from public, anon, authenticated;
revoke all on function lending_api.upsert_shareholder(uuid, uuid, jsonb) from public, anon, authenticated;
revoke all on function lending_api.preview_capital_movement(uuid, uuid, text, numeric, date) from public, anon, authenticated;
revoke all on function lending_api.record_capital_movement(uuid, uuid, uuid, text, numeric, date, text, text, text) from public, anon, authenticated;
revoke all on function lending_api.reverse_capital_movement(uuid, uuid, uuid, text) from public, anon, authenticated;
revoke all on function lending_api.preview_expense(uuid, uuid, numeric, date) from public, anon, authenticated;
revoke all on function lending_api.record_expense(uuid, uuid, uuid, numeric, date, text, text) from public, anon, authenticated;
revoke all on function lending_api.reverse_expense(uuid, uuid, uuid, text) from public, anon, authenticated;
revoke all on function lending_api.upsert_expense_account(uuid, uuid, jsonb) from public, anon, authenticated;

grant execute on function lending_api.cash_position(uuid, date, date) to authenticated;
grant execute on function lending_api.upsert_shareholder(uuid, uuid, jsonb) to authenticated;
grant execute on function lending_api.preview_capital_movement(uuid, uuid, text, numeric, date) to authenticated;
grant execute on function lending_api.record_capital_movement(uuid, uuid, uuid, text, numeric, date, text, text, text) to authenticated;
grant execute on function lending_api.reverse_capital_movement(uuid, uuid, uuid, text) to authenticated;
grant execute on function lending_api.preview_expense(uuid, uuid, numeric, date) to authenticated;
grant execute on function lending_api.record_expense(uuid, uuid, uuid, numeric, date, text, text) to authenticated;
grant execute on function lending_api.reverse_expense(uuid, uuid, uuid, text) to authenticated;
grant execute on function lending_api.upsert_expense_account(uuid, uuid, jsonb) to authenticated;
