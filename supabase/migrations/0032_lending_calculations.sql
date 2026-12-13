-- Kipo Créditos — F1: funciones de cálculo financiero (docs/creditos/PLAN.md, sección 6).
--
-- Una sola implementación, todo en `numeric` (nunca float). La app no
-- recalcula nada: pide `lending_api.preview_schedule` (0034).
--
--   periods_per_year(frecuencia)        períodos por año (6.1)
--   due_dates(primera, frecuencia, n)   fechas de vencimiento (6.2)
--   compute_schedule(...)               tabla de pagos francés/alemán/flat (6.3)
--   irr_per_period(flujos)              TIR por período: Newton + bisección (6.4)
--   effective_annual_rate(flujos, ppy)  TEA = (1 + tir)^ppy - 1
--   loan_terms_calc(...)                comisión + calendario + totales + TEA
--
-- Redondeo (PLAN 2.6): round(x, 2) mitad hacia arriba, por componente y por
-- cuota; la última cuota absorbe el residuo.
--
-- Convenciones: tasas como fracción decimal (0.36 = 36 %); comisión de
-- apertura como porcentaje (2.5 = 2.5 %). Los montos salen como texto con
-- 2 decimales ("184.60").
-- Estas funciones son internas: `authenticated` NO puede ejecutarlas; solo
-- las RPC (security definer) de lending_api.
--
-- Requiere 0028. Idempotente.

-- ---------------------------------------------------------------------------
-- 6.1 Períodos por año
-- ---------------------------------------------------------------------------
create or replace function lending.periods_per_year(p_frequency text)
returns int
language sql
immutable
security definer
set search_path = ''
as $$
  select case p_frequency
    when 'weekly' then 52
    when 'biweekly' then 26
    when 'semimonthly' then 24
    when 'monthly' then 12
  end;
$$;

-- ---------------------------------------------------------------------------
-- 6.2 Fechas de vencimiento
-- ---------------------------------------------------------------------------
-- monthly: mismo día del mes (si no existe, el último día del mes; el día se
--   toma siempre de la primera fecha, no de la anterior).
-- weekly / biweekly: +7 / +14 días.
-- semimonthly: días 15 y último de cada mes; la primera fecha debe ser una de
--   las dos. No se mueven vencimientos por fin de semana o feriado.
create or replace function lending.due_dates(p_first date, p_frequency text, p_n int)
returns date[]
language plpgsql
immutable
security definer
set search_path = ''
as $$
declare
  v_out date[] := array[]::date[];
  v_first_day int;
  v_month_start date;
  v_eom date;
  v_cur date;
  k int;
begin
  if p_first is null or p_n is null or p_n < 1 then
    perform lending.fail('LND006', 'Fecha de primera cuota o número de cuotas inválidos.');
  end if;

  if p_frequency = 'weekly' then
    for k in 0 .. p_n - 1 loop
      v_out := v_out || (p_first + 7 * k);
    end loop;
  elsif p_frequency = 'biweekly' then
    for k in 0 .. p_n - 1 loop
      v_out := v_out || (p_first + 14 * k);
    end loop;
  elsif p_frequency = 'monthly' then
    v_first_day := extract(day from p_first)::int;
    for k in 0 .. p_n - 1 loop
      v_month_start := (date_trunc('month', p_first)::date + (k * interval '1 month'))::date;
      v_eom := (v_month_start + interval '1 month' - interval '1 day')::date;
      v_out := v_out || least(v_month_start + (v_first_day - 1), v_eom);
    end loop;
  elsif p_frequency = 'semimonthly' then
    v_eom := (date_trunc('month', p_first)::date + interval '1 month' - interval '1 day')::date;
    if extract(day from p_first)::int <> 15 and p_first <> v_eom then
      perform lending.fail('LND006', 'En frecuencia bimensual la primera cuota debe vencer el día 15 o el último día del mes.');
    end if;
    v_cur := p_first;
    v_out := array[v_cur];
    for k in 1 .. p_n - 1 loop
      if extract(day from v_cur)::int = 15 then
        v_cur := (date_trunc('month', v_cur)::date + interval '1 month' - interval '1 day')::date;
      else
        v_cur := (date_trunc('month', v_cur)::date + interval '1 month' + interval '14 days')::date;
      end if;
      v_out := v_out || v_cur;
    end loop;
  else
    perform lending.fail('LND006', 'Frecuencia desconocida.');
  end if;
  return v_out;
end;
$$;

-- ---------------------------------------------------------------------------
-- 6.3 Tabla de amortización
-- ---------------------------------------------------------------------------
-- p_principal es el capital sobre el que se calculan las cuotas (en
-- comisión "financiada" ya incluye la comisión).
create or replace function lending.compute_schedule(
  p_method      text,
  p_frequency   text,
  p_principal   numeric,
  p_annual_rate numeric,
  p_n           int,
  p_first       date
)
returns table (
  number    int,
  due_date  date,
  payment   numeric,
  principal numeric,
  interest  numeric,
  balance   numeric
)
language plpgsql
immutable
security definer
set search_path = ''
as $$
declare
  v_ppy int := lending.periods_per_year(p_frequency);
  v_i numeric;
  v_dates date[];
  v_payment numeric;
  v_balance numeric := round(p_principal, 2);
  v_interest numeric;
  v_principal numeric;
  v_total_interest numeric;
  v_interest_left numeric;
  k int;
begin
  if v_ppy is null then
    perform lending.fail('LND006', 'Frecuencia desconocida.');
  end if;
  if p_method not in ('french', 'german', 'flat') then
    perform lending.fail('LND006', 'Método de amortización desconocido.');
  end if;
  if p_principal is null or p_principal <= 0 or p_annual_rate is null or p_annual_rate < 0 or p_n is null or p_n < 1 then
    perform lending.fail('LND006', 'Monto, tasa o plazo inválidos.');
  end if;

  v_i := p_annual_rate / v_ppy;
  v_dates := lending.due_dates(p_first, p_frequency, p_n);

  if p_method = 'french' then
    if v_i = 0 then
      v_payment := round(v_balance / p_n, 2);
    else
      v_payment := round(v_balance * v_i / (1 - 1 / power(1 + v_i, p_n)), 2);
    end if;
    for k in 1 .. p_n loop
      v_interest := round(v_balance * v_i, 2);
      if k = p_n then
        v_principal := v_balance;                 -- la última liquida el saldo exacto
      else
        v_principal := v_payment - v_interest;
        if v_principal > v_balance then v_principal := v_balance; end if;
      end if;
      number := k; due_date := v_dates[k];
      principal := v_principal; interest := v_interest;
      payment := v_principal + v_interest;
      v_balance := v_balance - v_principal;
      balance := v_balance;
      return next;
    end loop;

  elsif p_method = 'german' then
    v_principal := round(v_balance / p_n, 2);
    for k in 1 .. p_n loop
      v_interest := round(v_balance * v_i, 2);
      number := k;
      if k = p_n then
        principal := v_balance;
      else
        principal := v_principal;
      end if;
      due_date := v_dates[k];
      interest := v_interest;
      payment := principal + v_interest;
      v_balance := v_balance - principal;
      balance := v_balance;
      return next;
    end loop;

  else -- flat: interés total = P × i × n, repartido en partes iguales
    v_total_interest := round(v_balance * v_i * p_n, 2);
    v_payment := round((v_balance + v_total_interest) / p_n, 2);
    v_interest_left := v_total_interest;
    for k in 1 .. p_n loop
      if k = p_n then
        v_interest := v_interest_left;
        v_principal := v_balance;
      else
        v_interest := round(v_total_interest / p_n, 2);
        v_principal := v_payment - v_interest;
      end if;
      v_interest_left := v_interest_left - v_interest;
      number := k; due_date := v_dates[k];
      principal := v_principal; interest := v_interest;
      payment := v_principal + v_interest;
      v_balance := v_balance - v_principal;
      balance := v_balance;
      return next;
    end loop;
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 6.4 TIR / TEA
-- ---------------------------------------------------------------------------
-- Valor presente del flujo (índice 1 = período 0) a la tasa por período r.
create or replace function lending.npv_at(p_flows numeric[], p_rate numeric)
returns numeric
language plpgsql
immutable
security definer
set search_path = ''
as $$
declare
  v_sum numeric := 0;
  k int;
begin
  for k in 1 .. coalesce(array_length(p_flows, 1), 0) loop
    v_sum := v_sum + p_flows[k] / power(1 + p_rate, k - 1);
  end loop;
  return v_sum;
end;
$$;

-- Tasa interna de retorno por período. Newton-Raphson desde 1 % y, si no
-- converge o se sale de rango, bisección en [-0.99, 5]. Devuelve null si el
-- flujo no cambia de signo (no hay TIR) o si no hay raíz en ese rango.
create or replace function lending.irr_per_period(p_flows numeric[])
returns numeric
language plpgsql
immutable
security definer
set search_path = ''
as $$
declare
  v_n int := coalesce(array_length(p_flows, 1), 0);
  v_r numeric := 0.01;
  v_f numeric;
  v_df numeric;
  v_step numeric;
  v_scale numeric := 0;
  v_lo numeric := -0.99;
  v_hi numeric := 5;
  v_flo numeric;
  v_fhi numeric;
  v_mid numeric;
  v_fmid numeric;
  k int;
  it int;
  v_has_pos boolean := false;
  v_has_neg boolean := false;
begin
  if v_n < 2 then return null; end if;
  for k in 1 .. v_n loop
    if p_flows[k] > 0 then v_has_pos := true; end if;
    if p_flows[k] < 0 then v_has_neg := true; end if;
    v_scale := v_scale + abs(p_flows[k]);
  end loop;
  if not (v_has_pos and v_has_neg) then return null; end if;

  -- Newton-Raphson
  for it in 1 .. 60 loop
    v_f := 0; v_df := 0;
    for k in 1 .. v_n loop
      v_f := v_f + p_flows[k] / power(1 + v_r, k - 1);
      v_df := v_df - (k - 1) * p_flows[k] / power(1 + v_r, k);
    end loop;
    exit when v_df = 0;
    v_step := v_f / v_df;
    v_r := v_r - v_step;
    exit when v_r <= -0.99 or v_r >= 5;
    if abs(v_step) < 0.000000000000001 then
      if abs(lending.npv_at(p_flows, v_r)) < v_scale * 0.000000001 then
        return v_r;
      end if;
      exit;
    end if;
  end loop;

  -- Bisección de respaldo
  v_flo := lending.npv_at(p_flows, v_lo);
  v_fhi := lending.npv_at(p_flows, v_hi);
  if v_flo = 0 then return v_lo; end if;
  if v_fhi = 0 then return v_hi; end if;
  if sign(v_flo) = sign(v_fhi) then return null; end if;
  for it in 1 .. 300 loop
    v_mid := (v_lo + v_hi) / 2;
    v_fmid := lending.npv_at(p_flows, v_mid);
    exit when v_fmid = 0 or (v_hi - v_lo) < 0.0000000000000001;
    if sign(v_fmid) = sign(v_flo) then
      v_lo := v_mid; v_flo := v_fmid;
    else
      v_hi := v_mid; v_fhi := v_fmid;
    end if;
  end loop;
  return (v_lo + v_hi) / 2;
end;
$$;

-- TEA = (1 + tir)^períodos_por_año - 1, redondeada a 8 decimales (numeric(12,8)).
create or replace function lending.effective_annual_rate(p_flows numeric[], p_periods_per_year int)
returns numeric
language plpgsql
immutable
security definer
set search_path = ''
as $$
declare
  v_irr numeric;
begin
  if p_periods_per_year is null or p_periods_per_year < 1 then
    perform lending.fail('LND006', 'Períodos por año inválidos.');
  end if;
  v_irr := lending.irr_per_period(p_flows);
  if v_irr is null then return null; end if;
  return round(power(1 + v_irr, p_periods_per_year) - 1, 8);
end;
$$;

-- ---------------------------------------------------------------------------
-- Condiciones completas de un préstamo (comisión + calendario + totales + TEA)
-- ---------------------------------------------------------------------------
-- Comisión de apertura = round(P × pct / 100, 2), según p_fee_mode:
--   deducted  se descuenta del desembolso; las cuotas son sobre P.
--   upfront   el cliente la paga aparte al inicio; las cuotas son sobre P.
--   financed  se suma al capital; las cuotas son sobre P + comisión.
-- Flujo del cliente para la TEA: t0 = lo que realmente recibe (P - comisión
-- en deducted/upfront; P en financed); t1..tn = -cuotas. La TIR es por
-- período (no usa fechas reales).
create or replace function lending.loan_terms_calc(
  p_method      text,
  p_frequency   text,
  p_principal   numeric,
  p_annual_rate numeric,
  p_n           int,
  p_first       date,
  p_fee_pct     numeric default 0,
  p_fee_mode    text default 'deducted'
)
returns jsonb
language plpgsql
immutable
security definer
set search_path = ''
as $$
declare
  v_fee numeric;
  v_financed numeric;
  v_net numeric;
  v_cash numeric;
  v_flows numeric[];
  v_rows jsonb := '[]'::jsonb;
  v_total_pay numeric := 0;
  v_total_int numeric := 0;
  v_ppy int := lending.periods_per_year(p_frequency);
  v_tea numeric;
  r record;
begin
  if p_fee_mode not in ('deducted', 'financed', 'upfront') then
    perform lending.fail('LND006', 'Modo de comisión desconocido.');
  end if;
  if p_fee_pct is null or p_fee_pct < 0 or p_fee_pct > 100 then
    perform lending.fail('LND006', 'La comisión debe estar entre 0 y 100 %.');
  end if;

  v_fee := round(p_principal * p_fee_pct / 100, 2);
  v_financed := case when p_fee_mode = 'financed' then p_principal + v_fee else p_principal end;
  -- Lo que el cliente recibe neto (base de la TEA) y lo que sale de caja.
  v_net := case when p_fee_mode = 'financed' then p_principal else p_principal - v_fee end;
  v_cash := case when p_fee_mode = 'deducted' then p_principal - v_fee else p_principal end;
  if v_net <= 0 then
    perform lending.fail('LND006', 'La comisión no puede ser igual o mayor que el monto.');
  end if;

  v_flows := array[v_net];
  for r in select * from lending.compute_schedule(p_method, p_frequency, v_financed, p_annual_rate, p_n, p_first) loop
    v_flows := v_flows || (-r.payment);
    v_total_pay := v_total_pay + r.payment;
    v_total_int := v_total_int + r.interest;
    v_rows := v_rows || jsonb_build_object(
      'number', r.number,
      'due_date', r.due_date,
      'payment', r.payment::text,
      'principal', r.principal::text,
      'interest', r.interest::text,
      'balance', r.balance::text
    );
  end loop;

  v_tea := lending.effective_annual_rate(v_flows, v_ppy);

  return jsonb_build_object(
    'method', p_method,
    'frequency', p_frequency,
    'principal', round(p_principal, 2)::text,
    'annual_rate', p_annual_rate::text,
    'term_count', p_n,
    'fee_pct', p_fee_pct::text,
    'fee_mode', p_fee_mode,
    'fee', v_fee::text,
    'financed_principal', round(v_financed, 2)::text,
    'cash_disbursed', round(v_cash, 2)::text,
    'net_to_client', round(v_net, 2)::text,
    'installments', v_rows,
    'total_payments', round(v_total_pay, 2)::text,
    'total_interest', round(v_total_int, 2)::text,
    'total_cost', round(v_total_int + v_fee, 2)::text,
    'effective_annual_rate', v_tea::text,
    'periods_per_year', v_ppy
  );
end;
$$;

-- Solo la TEA de unas condiciones (no necesita fechas: la TIR es por período).
create or replace function lending.terms_tea(
  p_method      text,
  p_frequency   text,
  p_principal   numeric,
  p_annual_rate numeric,
  p_n           int,
  p_fee_pct     numeric default 0,
  p_fee_mode    text default 'deducted'
)
returns numeric
language sql
immutable
security definer
set search_path = ''
as $$
  select (lending.loan_terms_calc(p_method, p_frequency, p_principal, p_annual_rate, p_n,
                                  date '2000-01-15', p_fee_pct, p_fee_mode) ->> 'effective_annual_rate')::numeric;
$$;

-- Nadie del lado de la API ejecuta estas funciones directamente.
revoke all on function
  lending.periods_per_year(text),
  lending.due_dates(date, text, int),
  lending.compute_schedule(text, text, numeric, numeric, int, date),
  lending.npv_at(numeric[], numeric),
  lending.irr_per_period(numeric[]),
  lending.effective_annual_rate(numeric[], int),
  lending.loan_terms_calc(text, text, numeric, numeric, int, date, numeric, text),
  lending.terms_tea(text, text, numeric, numeric, int, numeric, text)
  from public, anon, authenticated;
