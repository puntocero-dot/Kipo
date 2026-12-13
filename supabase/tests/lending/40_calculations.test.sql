-- Kipo Créditos F1 — cálculos financieros (PLAN 6.1–6.4, pruebas 1 y 2 de 12.1).
-- Vectores dorados de la sección 6.3 exactos al centavo, TEA, 1 cuota,
-- 52 cuotas semanales, tasa 0 %, fechas de vencimiento y comisiones.
begin;
create extension if not exists pgtap with schema extensions;
set search_path = public, extensions;

select plan(51);

-- Resumen compacto de un calendario: cuotas, intereses, capital y saldos por fila.
create function pg_temp.sched(p_method text, p_freq text, p_principal numeric, p_rate numeric, p_n int, p_first date, col text)
returns text language sql as $$
  select string_agg(
    case col when 'payment' then payment::text when 'interest' then interest::text
             when 'principal' then principal::text when 'balance' then balance::text end,
    ',' order by number)
  from lending.compute_schedule(p_method, p_freq, p_principal, p_rate, p_n, p_first);
$$;

-- ---------------------------------------------------------------- francés (6.3)
select is(pg_temp.sched('french', 'monthly', 1000, 0.36, 6, date '2025-01-31', 'payment'),
  '184.60,184.60,184.60,184.60,184.60,184.58', 'francés $1000 36% 6 mensual: cuotas 184.60 x5 y 184.58');
select is(pg_temp.sched('french', 'monthly', 1000, 0.36, 6, date '2025-01-31', 'interest'),
  '30.00,25.36,20.58,15.66,10.60,5.38', 'francés: intereses por cuota');
select is(pg_temp.sched('french', 'monthly', 1000, 0.36, 6, date '2025-01-31', 'principal'),
  '154.60,159.24,164.02,168.94,174.00,179.20', 'francés: capital por cuota');
select is(pg_temp.sched('french', 'monthly', 1000, 0.36, 6, date '2025-01-31', 'balance'),
  '845.40,686.16,522.14,353.20,179.20,0.00', 'francés: saldos, el último exactamente 0.00');
select is((select sum(interest)::text from lending.compute_schedule('french', 'monthly', 1000, 0.36, 6, date '2025-01-31')),
  '107.58', 'francés: interés total 107.58');

-- ---------------------------------------------------------------- alemán (6.3)
select is(pg_temp.sched('german', 'monthly', 1000, 0.36, 6, date '2025-01-31', 'payment'),
  '196.67,191.67,186.67,181.67,176.67,171.65', 'alemán: cuotas decrecientes 196.67 ... 171.65');
select is((select sum(interest)::text from lending.compute_schedule('german', 'monthly', 1000, 0.36, 6, date '2025-01-31')),
  '105.00', 'alemán: interés total 105.00');
select is(pg_temp.sched('german', 'monthly', 1000, 0.36, 6, date '2025-01-31', 'principal'),
  '166.67,166.67,166.67,166.67,166.67,166.65', 'alemán: capital fijo, la última absorbe el residuo');

-- ---------------------------------------------------------------- flat (6.3)
select is(pg_temp.sched('flat', 'monthly', 1000, 0.36, 6, date '2025-01-31', 'payment'),
  '196.67,196.67,196.67,196.67,196.67,196.65', 'flat: cuota 196.67, la última 196.65');
select is((select sum(interest)::text from lending.compute_schedule('flat', 'monthly', 1000, 0.36, 6, date '2025-01-31')),
  '180.00', 'flat: interés total 180.00');
select is((select sum(payment)::text from lending.compute_schedule('flat', 'monthly', 1000, 0.36, 6, date '2025-01-31')),
  '1180.00', 'flat: total a pagar 1,180.00');

-- ---------------------------------------------------------------- TEA (6.4)
-- Valores de referencia calculados aparte con aritmética decimal de 60 dígitos
-- sobre los mismos flujos redondeados al centavo.
select ok(abs((lending.loan_terms_calc('french', 'monthly', 1000, 0.36, 6, date '2025-01-31') ->> 'effective_annual_rate')::numeric - 0.4257448034) < 0.0000001,
  'TEA francés = 42.5745 % (referencia exacta sobre cuotas redondeadas)');
select ok(abs((lending.loan_terms_calc('french', 'monthly', 1000, 0.36, 6, date '2025-01-31') ->> 'effective_annual_rate')::numeric - 0.4258) <= 0.0001,
  'TEA francés dentro de 0.01 pp del 42.58 % del plan');
select ok(abs((lending.loan_terms_calc('flat', 'monthly', 1000, 0.36, 6, date '2025-01-31') ->> 'effective_annual_rate')::numeric - 0.7844704583) < 0.0000001,
  'TEA flat = 78.4470 % (referencia exacta sobre cuotas redondeadas)');
select ok(abs((lending.loan_terms_calc('flat', 'monthly', 1000, 0.36, 6, date '2025-01-31') ->> 'effective_annual_rate')::numeric - 0.7846) <= 0.0002,
  'TEA flat ≈ 78.46 % del plan (el plan redondea; el cálculo exacto es 78.447 %)');
select ok((lending.loan_terms_calc('flat', 'monthly', 1000, 0.36, 6, date '2025-01-31') ->> 'effective_annual_rate')::numeric > 0.75,
  'TEA flat casi el doble de lo que parece 36 % anual');
-- Sin redondeo de cuotas, el francés da exactamente (1 + i)^12 - 1.
select is(
  lending.effective_annual_rate(
    array[1000::numeric] || array(select -(1000 * 0.03 / (1 - power(1.03::numeric, -6))) from generate_series(1, 6)),
    12),
  round(power(1.03::numeric, 12) - 1, 8), 'TEA con cuotas sin redondear = 1.03^12 - 1 = 42.58 %');
select ok(abs((lending.loan_terms_calc('german', 'monthly', 1000, 0.36, 6, date '2025-01-31') ->> 'effective_annual_rate')::numeric - 0.4257676) < 0.000001,
  'TEA alemán ≈ 42.5768 %');

-- ---------------------------------------------------------------- una cuota
select is(pg_temp.sched('french', 'monthly', 1000, 0.36, 1, date '2025-01-31', 'payment'), '1030.00', '1 cuota francés: capital + un mes de interés');
select is(pg_temp.sched('flat', 'weekly', 100, 0.24, 1, date '2025-01-10', 'interest'), '0.46', '1 cuota flat semanal: interés de un período');
select is(pg_temp.sched('german', 'biweekly', 250, 0.26, 1, date '2025-01-10', 'balance'), '0.00', '1 cuota alemán: saldo 0.00');
select is((select count(*)::int from lending.compute_schedule('french', 'monthly', 1000, 0.36, 1, date '2025-01-31')), 1, '1 cuota = 1 fila');

-- ---------------------------------------------------------------- 52 cuotas semanales
select is((select count(*)::int from lending.compute_schedule('french', 'weekly', 1000, 0.52, 52, date '2025-01-03')), 52, '52 cuotas semanales');
select is(
  (select payment::text from lending.compute_schedule('french', 'weekly', 1000, 0.52, 52, date '2025-01-03') where number = 1),
  '24.76', 'semanal 1%/semana: cuota 24.76');
select is(
  (select payment::text from lending.compute_schedule('french', 'weekly', 1000, 0.52, 52, date '2025-01-03') where number = 52),
  '24.47', 'semanal: la última cuota absorbe el residuo (24.47)');
select is(
  (select sum(principal)::text || '|' || sum(interest)::text from lending.compute_schedule('french', 'weekly', 1000, 0.52, 52, date '2025-01-03')),
  '1000.00|287.23', 'semanal: capital suma exactamente 1000.00 e interés 287.23');
select is(
  (select balance::text from lending.compute_schedule('french', 'weekly', 1000, 0.52, 52, date '2025-01-03') where number = 52),
  '0.00', 'semanal: saldo final 0.00');
select is(
  (select due_date from lending.compute_schedule('french', 'weekly', 1000, 0.52, 52, date '2025-01-03') where number = 52),
  date '2025-01-03' + 51 * 7, 'semanal: última fecha = primera + 51 semanas');
select ok(abs((lending.loan_terms_calc('french', 'weekly', 1000, 0.52, 52, date '2025-01-03') ->> 'effective_annual_rate')::numeric - 0.6776435911) < 0.0000001,
  'TEA semanal 52 cuotas = 67.7644 % (referencia exacta)');

-- ---------------------------------------------------------------- tasa 0 %
select is(pg_temp.sched('french', 'monthly', 600, 0, 6, date '2025-01-10', 'payment'), '100.00,100.00,100.00,100.00,100.00,100.00', '0 % francés: cuotas iguales');
select is(pg_temp.sched('french', 'monthly', 1000, 0, 3, date '2025-01-10', 'payment'), '333.33,333.33,333.34', '0 % francés: la última absorbe el centavo');
select is((select sum(interest)::text from lending.compute_schedule('flat', 'monthly', 1000, 0, 4, date '2025-01-10')), '0.00', '0 % flat: sin interés');
select is((select sum(interest)::text from lending.compute_schedule('german', 'monthly', 1000, 0, 4, date '2025-01-10')), '0.00', '0 % alemán: sin interés');
select is(
  (lending.loan_terms_calc('french', 'monthly', 1000, 0, 4, date '2025-01-10') ->> 'effective_annual_rate')::numeric,
  0::numeric, '0 % sin comisión: TEA = 0');

-- ---------------------------------------------------------------- fechas (6.2)
select is(lending.due_dates(date '2024-01-31', 'monthly', 5),
  array[date '2024-01-31', '2024-02-29', '2024-03-31', '2024-04-30', '2024-05-31'],
  'mensual: día 31 se ajusta al último día del mes (2024 bisiesto)');
select is(lending.due_dates(date '2025-01-30', 'monthly', 3),
  array[date '2025-01-30', '2025-02-28', '2025-03-30'], 'mensual: el día se toma de la primera fecha (vuelve a 30)');
select is(lending.due_dates(date '2025-01-03', 'biweekly', 3),
  array[date '2025-01-03', '2025-01-17', '2025-01-31'], 'quincenal: cada 14 días');
select is(lending.due_dates(date '2025-01-15', 'semimonthly', 5),
  array[date '2025-01-15', '2025-01-31', '2025-02-15', '2025-02-28', '2025-03-15'],
  'bimensual desde el 15: 15 y último día del mes');
select is(lending.due_dates(date '2025-01-31', 'semimonthly', 4),
  array[date '2025-01-31', '2025-02-15', '2025-02-28', '2025-03-15'], 'bimensual desde fin de mes');
select is(extract(dow from (lending.due_dates(date '2025-03-15', 'semimonthly', 1))[1])::int, 6,
  'no se mueven vencimientos por fin de semana (15-mar-2025 es sábado y se queda)');
select throws_like($$select lending.due_dates(date '2025-01-10', 'semimonthly', 2)$$, 'LND006%',
  'bimensual con primera fecha que no es 15 ni fin de mes se rechaza');

-- ---------------------------------------------------------------- comisión (6.4)
select is(lending.loan_terms_calc('french', 'monthly', 1000, 0.36, 6, date '2025-01-31', 2, 'deducted') ->> 'fee', '20.00', 'comisión 2 % de 1000 = 20.00');
select is(
  (lending.loan_terms_calc('french', 'monthly', 1000, 0.36, 6, date '2025-01-31', 2, 'deducted') ->> 'net_to_client') || '/' ||
  (lending.loan_terms_calc('french', 'monthly', 1000, 0.36, 6, date '2025-01-31', 2, 'deducted') ->> 'cash_disbursed'),
  '980.00/980.00', 'comisión descontada: el cliente recibe 980.00 y de caja salen 980.00');
select ok(abs((lending.loan_terms_calc('french', 'monthly', 1000, 0.36, 6, date '2025-01-31', 2, 'deducted') ->> 'effective_annual_rate')::numeric - 0.5309524254) < 0.0000001,
  'TEA con comisión descontada = 53.0952 % (incluye la comisión)');
select is(
  (lending.loan_terms_calc('french', 'monthly', 1000, 0.36, 6, date '2025-01-31', 2, 'financed') ->> 'financed_principal') || '/' ||
  (lending.loan_terms_calc('french', 'monthly', 1000, 0.36, 6, date '2025-01-31', 2, 'financed') ->> 'total_payments'),
  '1020.00/1129.74', 'comisión financiada: se cobra interés sobre 1020.00 (total a pagar 1129.74)');
select ok(abs((lending.loan_terms_calc('french', 'monthly', 1000, 0.36, 6, date '2025-01-31', 2, 'financed') ->> 'effective_annual_rate')::numeric - 0.5288218124) < 0.0000001,
  'TEA con comisión financiada = 52.8822 %');
select is(
  (lending.loan_terms_calc('french', 'monthly', 1000, 0.36, 6, date '2025-01-31', 2, 'upfront') ->> 'effective_annual_rate'),
  (lending.loan_terms_calc('french', 'monthly', 1000, 0.36, 6, date '2025-01-31', 2, 'deducted') ->> 'effective_annual_rate'),
  'comisión pagada al inicio: misma TEA que descontada');
select is(lending.loan_terms_calc('french', 'monthly', 1000, 0.36, 6, date '2025-01-31', 2, 'upfront') ->> 'cash_disbursed', '1000.00',
  'comisión pagada al inicio: de caja salen 1000.00');

-- ---------------------------------------------------------------- TIR
select is(lending.irr_per_period(array[100::numeric, 100, 100]), null, 'TIR sin cambio de signo = null');
select is(round(lending.irr_per_period(array[-1000::numeric, 2000]), 8), 1.00000000::numeric, 'TIR de [-1000, 2000] = 100 %');
select is(round(lending.irr_per_period(array[-1000::numeric, 500]), 8), -0.50000000::numeric, 'TIR negativa: [-1000, 500] = -50 %');

select * from finish();
rollback;
