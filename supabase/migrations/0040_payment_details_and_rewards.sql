-- Detalle de pago de cada movimiento + recompensas de tarjetas de crédito.
--
-- 1) transactions.reminder_id / due_date: hasta ahora un gasto creado desde
--    "Marcar como pagado" (source = 'recurrente') no sabía de qué pago fijo
--    venía, así que el historial no podía decir si era mensual/quincenal/
--    anual/único ni cuál era la fecha de pago establecida de ese ciclo.
--    reminder_id liga el movimiento con su pago fijo (on delete set null: si
--    se borra el recordatorio, el gasto histórico se queda), due_date guarda
--    la fecha de vencimiento del ciclo que se pagó, para poder comparar
--    contra occurred_at (pagado a tiempo / con atraso).
--
-- 2) accounts.reward_type / reward_rate / point_value: cuánto devuelve una
--    tarjeta de crédito por cada compra. reward_rate es % para 'cashback'
--    (ej. 1.5 = 1.5%) y puntos/millas por cada $1 para 'puntos'/'millas'.
--    point_value (opcional) convierte puntos/millas a dólares, para poder
--    comparar tarjetas entre sí. Ver mobile/src/domain/rewards.ts.

alter table transactions add column if not exists reminder_id uuid references reminders(id) on delete set null;
alter table transactions add column if not exists due_date date;

create index if not exists idx_transactions_reminder on transactions (reminder_id) where reminder_id is not null;

alter table accounts add column if not exists reward_type text not null default 'ninguno';
alter table accounts add column if not exists reward_rate numeric(7,3) not null default 0;
alter table accounts add column if not exists point_value numeric(10,5);

alter table accounts drop constraint if exists accounts_reward_type_check;
alter table accounts add constraint accounts_reward_type_check
  check (reward_type in ('ninguno', 'cashback', 'puntos', 'millas'));

alter table accounts drop constraint if exists accounts_reward_rate_check;
alter table accounts add constraint accounts_reward_rate_check check (reward_rate >= 0 and reward_rate <= 100);

alter table accounts drop constraint if exists accounts_point_value_check;
alter table accounts add constraint accounts_point_value_check check (point_value is null or point_value >= 0);
