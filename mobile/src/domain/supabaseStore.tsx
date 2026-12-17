// Misma interfaz que src/domain/store.tsx (KipoContext/useKipo), pero
// respaldada por Postgres/Supabase en vez de AsyncStorage — así las
// pantallas no cambian una línea según cuál esté montada. Se activa cuando
// hay un proyecto de Supabase configurado y el usuario ya seleccionó un
// espacio de trabajo (mobile/app/_layout.tsx decide cuál montar).
//
// Estrategia de sincronización (deliberadamente simple para esta primera
// versión, ver docs/TESTING_ENVIRONMENT.md § Nivel 3): cada acción escribe
// directo a Supabase y actualiza el estado local al terminar; una
// suscripción de Supabase Realtime vuelve a cargar cuando otro dispositivo
// cambia algo. No hay cola offline todavía — sin conexión, las escrituras
// fallan (se documenta como pendiente, no se aparenta que funciona).
import * as Crypto from 'expo-crypto';
import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { categoryIdFor, fetchCategoryMaps, GROUP_TO_KIND, KIND_TO_GROUP, type CategoryMaps } from './categoriesRemote';
import { GROUP_LABELS, type CategoryOption } from './categories';
import { KipoContext, emptyKipoState, type KipoContextValue } from './kipoContext';
import { supabase } from '../lib/supabase';
import { notify } from '../lib/confirm';
import { colors, groupColors } from '../theme';
import { parseExpenseWithFamilyRules } from './parsing';
import { nextDueFromPayment, shiftByRecurrence, toDayKey } from './selectors';
import type { Account, Budget, CategorizationRule, FamilyMember, KipoState, Reminder, SavingsGoal, Transaction, TransactionDraft } from './types';

function dbTransactionToApp(row: any, cats: CategoryMaps): Transaction {
  const cat = row.category_id ? cats.idToSlug.get(row.category_id) : undefined;
  return {
    id: row.id,
    userId: row.user_id,
    type: row.type,
    amount: Number(row.amount),
    currency: row.currency,
    groupSlug: cat?.groupSlug ?? null,
    subSlug: cat?.subSlug ?? null,
    merchant: row.merchant,
    description: row.description ?? '',
    rawText: row.raw_text,
    source: row.source,
    status: row.status,
    occurredAt: row.occurred_at,
    confidence: row.metadata?.confidence,
    accountId: row.account_id,
    budgetId: row.budget_id ?? null,
    reminderId: row.reminder_id ?? null,
    dueDate: row.due_date ?? null,
  };
}

function dbAccountToApp(row: any): Account {
  return {
    id: row.id,
    name: row.name,
    type: row.type,
    bankName: row.bank_name,
    lastFour: row.last_four,
    currency: row.currency,
    rewardType: row.reward_type ?? 'ninguno',
    rewardRate: row.reward_rate !== null && row.reward_rate !== undefined ? Number(row.reward_rate) : 0,
    pointValue: row.point_value !== null && row.point_value !== undefined ? Number(row.point_value) : null,
  };
}

function dbSavingsGoalToApp(row: any): SavingsGoal {
  return {
    id: row.id,
    name: row.name,
    targetAmount: Number(row.target_amount),
    savedAmount: Number(row.saved_amount),
    accountId: row.account_id,
    targetDate: row.target_date,
    isActive: row.is_active,
  };
}

function dbBudgetToApp(row: any): Budget {
  return {
    id: row.id,
    name: row.name,
    groupSlug: row.category_kind ? KIND_TO_GROUP[row.category_kind] ?? row.category_kind : null,
    amountLimit: Number(row.amount_limit),
    alertThresholdPct: row.alert_threshold_pct,
  };
}

function dbReminderToApp(row: any, cats: CategoryMaps): Reminder {
  const cat = row.category_id ? cats.idToSlug.get(row.category_id) : undefined;
  return {
    id: row.id,
    name: row.name,
    amount: row.amount !== null ? Number(row.amount) : null,
    recurrence: row.recurrence,
    nextDueDate: row.next_due_date,
    notifyDaysBefore: row.notify_days_before,
    isActive: row.is_active,
    groupSlug: cat?.groupSlug ?? null,
    subSlug: cat?.subSlug ?? null,
    accountId: row.account_id,
    lastPaidAmount: row.last_paid_amount !== null && row.last_paid_amount !== undefined ? Number(row.last_paid_amount) : null,
    lastPaidAt: row.last_paid_at ?? null,
    lastPaidTransactionId: row.last_paid_transaction_id ?? null,
  };
}

interface Props {
  familyId: string;
  membershipId: string;
  children: React.ReactNode;
}

export function SupabaseKipoProvider({ familyId, membershipId, children }: Props) {
  const [state, setState] = useState<KipoState>(emptyKipoState());
  const [loading, setLoading] = useState(true);
  const catMapsRef = useRef<CategoryMaps>({ idToSlug: new Map(), slugToId: new Map(), customOptions: [] });

  const loadAll = useCallback(async () => {
    const cats = await fetchCategoryMaps(familyId);
    catMapsRef.current = cats;

    const [familyRes, membersRes, txRes, budgetsRes, remindersRes, rulesRes, accountsRes, goalsRes] = await Promise.all([
      supabase!.from('families').select('name, invite_code, base_currency, photo_url').eq('id', familyId).single(),
      supabase!.from('users').select('id, display_name, role, email, status, accent_color').eq('family_id', familyId),
      supabase!
        .from('transactions')
        .select('id, user_id, type, amount, currency, category_id, merchant, description, raw_text, source, status, occurred_at, metadata, account_id, budget_id, reminder_id, due_date')
        .eq('family_id', familyId)
        .order('occurred_at', { ascending: false }),
      supabase!.from('budgets').select('id, name, category_kind, amount_limit, alert_threshold_pct').eq('family_id', familyId),
      supabase!
        .from('reminders')
        .select('id, name, amount, recurrence, next_due_date, notify_days_before, is_active, category_id, account_id, last_paid_amount, last_paid_at, last_paid_transaction_id')
        .eq('family_id', familyId),
      supabase!.from('categorization_rules').select('id, keyword, category_id').eq('family_id', familyId),
      supabase!.from('accounts').select('id, name, type, bank_name, last_four, currency, reward_type, reward_rate, point_value').eq('family_id', familyId),
      supabase!.from('savings_goals').select('id, name, target_amount, saved_amount, account_id, target_date, is_active').eq('family_id', familyId),
    ]);

    const members: FamilyMember[] = (membersRes.data ?? []).map((r: any) => ({
      id: r.id,
      name: r.display_name,
      role: r.role,
      email: r.email,
      status: r.status ?? 'active',
      accentColor: r.accent_color ?? null,
    }));
    const transactions = (txRes.data ?? []).map((r: any) => dbTransactionToApp(r, cats));
    const budgets = (budgetsRes.data ?? []).map(dbBudgetToApp);
    const reminders = (remindersRes.data ?? []).map((r: any) => dbReminderToApp(r, cats));
    const categorizationRules: CategorizationRule[] = (rulesRes.data ?? [])
      .map((r: any) => {
        const cat = r.category_id ? cats.idToSlug.get(r.category_id) : undefined;
        return cat ? { id: r.id, keyword: r.keyword, groupSlug: cat.groupSlug, subSlug: cat.subSlug } : null;
      })
      .filter((r: CategorizationRule | null): r is CategorizationRule => r !== null);
    const accounts = (accountsRes.data ?? []).map(dbAccountToApp);
    const savingsGoals = (goalsRes.data ?? []).map(dbSavingsGoalToApp);

    setState({
      familyName: familyRes.data?.name ?? 'Mi espacio',
      familyPhotoUrl: familyRes.data?.photo_url ?? null,
      inviteCode: familyRes.data?.invite_code ?? '',
      baseCurrency: familyRes.data?.base_currency ?? 'USD',
      members,
      transactions,
      budgets,
      reminders,
      categorizationRules,
      accounts,
      savingsGoals,
      customCategories: cats.customOptions,
    });
    setLoading(false);
  }, [familyId, membershipId]);

  useEffect(() => {
    setLoading(true);
    loadAll();
  }, [loadAll]);

  // Realtime: si otro miembro de la familia registra/edita algo desde otro
  // dispositivo, este vuelve a cargar solo. Estrategia simple (recarga
  // completa, no merge fino) — suficiente para el tamaño de datos de una
  // familia; ver docs/TESTING_ENVIRONMENT.md § Nivel 3 para una cola
  // optimista más fina.
  //
  // Con debounce: sin esto, cada evento de cada una de las 6 tablas dispara
  // su propio loadAll() (10 consultas) sin agrupar — un miembro guardando
  // varios cambios seguidos (o un cambio que toca dos tablas, ej. marcar un
  // recordatorio como pagado) multiplicaba las recargas innecesariamente en
  // TODOS los dispositivos conectados de la familia, incluido el que hizo el
  // cambio. Agrupar eventos cercanos en una sola recarga no cambia el
  // comportamiento (sigue siendo "recarga completa"), solo evita repetirla
  // varias veces por ráfaga.
  const reloadTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const scheduleReload = useCallback(() => {
    if (reloadTimerRef.current) clearTimeout(reloadTimerRef.current);
    reloadTimerRef.current = setTimeout(() => {
      reloadTimerRef.current = null;
      loadAll();
    }, 400);
  }, [loadAll]);

  useEffect(() => {
    const channel = supabase!
      .channel(`kipo-family-${familyId}`)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'transactions', filter: `family_id=eq.${familyId}` }, scheduleReload)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'budgets', filter: `family_id=eq.${familyId}` }, scheduleReload)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'reminders', filter: `family_id=eq.${familyId}` }, scheduleReload)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'users', filter: `family_id=eq.${familyId}` }, scheduleReload)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'accounts', filter: `family_id=eq.${familyId}` }, scheduleReload)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'savings_goals', filter: `family_id=eq.${familyId}` }, scheduleReload)
      .subscribe();

    return () => {
      if (reloadTimerRef.current) clearTimeout(reloadTimerRef.current);
      supabase!.removeChannel(channel);
    };
  }, [familyId, scheduleReload]);

  // Guarda un draft ya interpretado — por el parser local (respaldo sin red)
  // o por el bot con IA (src/lib/aiExpense.ts, misma forma de draft) — sin
  // que este store necesite saber cuál de los dos lo produjo.
  const addTransactionFromDraft = useCallback(
    (draft: TransactionDraft, userId: string = membershipId): Transaction => {
      // El id se genera aquí (no lo asigna Postgres) para que sea el mismo
      // antes y después del insert — así una pantalla que guardó este id al
      // mostrar la tarjeta de confirmación (chat.tsx) lo sigue encontrando
      // cuando el estado se reemplaza por la versión ya guardada, en vez de
      // que la tarjeta desaparezca al no hallar coincidencia.
      const optimisticId = Crypto.randomUUID();
      const optimistic: Transaction = {
        id: optimisticId,
        userId,
        type: draft.type,
        amount: draft.amount ?? 0,
        currency: state.baseCurrency,
        groupSlug: draft.groupSlug,
        subSlug: draft.subSlug,
        merchant: draft.merchant,
        description: draft.description,
        rawText: draft.rawText,
        source: 'chat',
        status: draft.needsReview ? 'pendiente' : 'confirmado',
        occurredAt: draft.occurredAt,
        confidence: draft.confidence,
      };
      setState((prev) => ({ ...prev, transactions: [optimistic, ...prev.transactions] }));

      (async () => {
        const { data, error } = await supabase!
          .from('transactions')
          .insert({
            id: optimisticId,
            family_id: familyId,
            user_id: userId,
            type: draft.type,
            amount: draft.amount ?? 0,
            currency: state.baseCurrency,
            category_id: categoryIdFor(catMapsRef.current, draft.groupSlug, draft.subSlug),
            merchant: draft.merchant,
            description: draft.description,
            raw_text: draft.rawText,
            source: 'chat',
            status: draft.needsReview ? 'pendiente' : 'confirmado',
            occurred_at: draft.occurredAt,
            metadata: { confidence: draft.confidence },
          })
          .select('id, user_id, type, amount, currency, category_id, merchant, description, raw_text, source, status, occurred_at, metadata, account_id, budget_id, reminder_id, due_date')
          .single();

        if (!error && data) {
          const saved = dbTransactionToApp(data, catMapsRef.current);
          setState((prev) => ({ ...prev, transactions: prev.transactions.map((t) => (t.id === optimisticId ? saved : t)) }));
        } else if (error) {
          setState((prev) => ({ ...prev, transactions: prev.transactions.filter((t) => t.id !== optimisticId) }));
          notify('No se pudo guardar el gasto', error.message);
        }
      })();

      return optimistic;
    },
    [membershipId, familyId, state.baseCurrency],
  );

  // Respaldo instantáneo y sin red — Kipobot (chat.tsx) recurre a esto si el
  // bot con IA no responde.
  const addTransactionFromText = useCallback(
    (text: string, userId: string = membershipId): Transaction => {
      const draft = parseExpenseWithFamilyRules(text, state.categorizationRules);
      return addTransactionFromDraft(draft, userId);
    },
    [state.categorizationRules, addTransactionFromDraft],
  );

  const updateTransaction = useCallback(
    (id: string, patch: Partial<Transaction>) => {
      const previous = state.transactions.find((t) => t.id === id);
      setState((prev) => ({ ...prev, transactions: prev.transactions.map((t) => (t.id === id ? { ...t, ...patch } : t)) }));
      const dbPatch: Record<string, unknown> = {};
      if (patch.amount !== undefined) dbPatch.amount = patch.amount;
      if (patch.description !== undefined) dbPatch.description = patch.description;
      if (patch.merchant !== undefined) dbPatch.merchant = patch.merchant;
      if (patch.occurredAt !== undefined) dbPatch.occurred_at = patch.occurredAt;
      if (patch.accountId !== undefined) dbPatch.account_id = patch.accountId;
      if (patch.budgetId !== undefined) dbPatch.budget_id = patch.budgetId;
      if (patch.reminderId !== undefined) dbPatch.reminder_id = patch.reminderId;
      if (patch.dueDate !== undefined) dbPatch.due_date = patch.dueDate;
      if (patch.groupSlug !== undefined || patch.subSlug !== undefined) {
        const tx = state.transactions.find((t) => t.id === id);
        dbPatch.category_id = categoryIdFor(
          catMapsRef.current,
          patch.groupSlug !== undefined ? patch.groupSlug : tx?.groupSlug ?? null,
          patch.subSlug !== undefined ? patch.subSlug : tx?.subSlug ?? null,
        );
      }
      if (Object.keys(dbPatch).length > 0) {
        supabase!
          .from('transactions')
          .update(dbPatch)
          .eq('id', id)
          .then(({ error }) => {
            if (error) {
              if (previous) setState((prev) => ({ ...prev, transactions: prev.transactions.map((t) => (t.id === id ? previous : t)) }));
              notify('No se pudo guardar el cambio', error.message);
            }
          });
      }
    },
    [state.transactions],
  );

  const confirmTransaction = useCallback(
    (id: string, patch: Partial<Transaction> = {}) => {
      const previousStatus = state.transactions.find((t) => t.id === id)?.status;
      updateTransaction(id, patch);
      setState((prev) => ({ ...prev, transactions: prev.transactions.map((t) => (t.id === id ? { ...t, status: 'confirmado' } : t)) }));
      supabase!
        .from('transactions')
        .update({ status: 'confirmado' })
        .eq('id', id)
        .then(({ error }) => {
          if (error) {
            if (previousStatus) setState((prev) => ({ ...prev, transactions: prev.transactions.map((t) => (t.id === id ? { ...t, status: previousStatus } : t)) }));
            notify('No se pudo confirmar el movimiento', error.message);
          }
        });
    },
    [updateTransaction, state.transactions],
  );

  const deleteTransaction = useCallback(
    (id: string) => {
      const previous = state.transactions.find((t) => t.id === id);
      setState((prev) => ({ ...prev, transactions: prev.transactions.filter((t) => t.id !== id) }));
      supabase!
        .from('transactions')
        .delete()
        .eq('id', id)
        .then(({ error }) => {
          if (error) {
            if (previous) setState((prev) => ({ ...prev, transactions: [previous, ...prev.transactions] }));
            notify('No se pudo eliminar el movimiento', error.message);
          }
        });
    },
    [state.transactions],
  );

  const correctCategory = useCallback(
    (id: string, groupSlug: string, subSlug: string) => {
      const tx = state.transactions.find((t) => t.id === id);
      const previous = tx ? { groupSlug: tx.groupSlug, subSlug: tx.subSlug, status: tx.status } : null;
      setState((prev) => ({
        ...prev,
        transactions: prev.transactions.map((t) => (t.id === id ? { ...t, groupSlug, subSlug, status: 'confirmado' } : t)),
      }));
      // categoryId sale de catMapsRef, que trae TODAS las categorías de la
      // familia (sistema + personalizadas) — sirve como el mismo chequeo de
      // "existe de verdad" que findCategory() hace en el store local, solo
      // que este reconoce también las categorías personalizadas.
      const categoryId = categoryIdFor(catMapsRef.current, groupSlug, subSlug);
      supabase!
        .from('transactions')
        .update({ category_id: categoryId, status: 'confirmado' })
        .eq('id', id)
        .then(({ error }) => {
          if (error) {
            if (previous) setState((prev) => ({ ...prev, transactions: prev.transactions.map((t) => (t.id === id ? { ...t, ...previous } : t)) }));
            notify('No se pudo guardar la categoría', error.message);
          }
        });

      // Las reglas de categorización aprendidas solo aplican a gasto (ver
      // parsing.ts) — guardar una para un ingreso nunca se volvería a usar.
      if (tx?.rawText && categoryId && tx.type === 'gasto') {
        const distinctiveWord = tx.rawText
          .split(/\s+/)
          .map((w) => w.replace(/[^\p{L}]/gu, ''))
          .filter((w) => w.length > 3)
          .pop();
        if (distinctiveWord) {
          const optimisticRuleId = `local_${Date.now()}`;
          const rule: CategorizationRule = { id: optimisticRuleId, keyword: distinctiveWord, groupSlug, subSlug };
          setState((prev) => ({ ...prev, categorizationRules: [rule, ...prev.categorizationRules] }));
          (async () => {
            const { data, error } = await supabase!
              .from('categorization_rules')
              .insert({ family_id: familyId, keyword: distinctiveWord, category_id: categoryId })
              .select('id')
              .single();
            if (data) {
              // Reconciliar el id local temporal con el real — sin esto, la
              // regla se queda con un id que nunca existió en la DB y
              // desaparece sin aviso la próxima vez que se recarga el estado.
              setState((prev) => ({
                ...prev,
                categorizationRules: prev.categorizationRules.map((r) => (r.id === optimisticRuleId ? { ...r, id: data.id } : r)),
              }));
            } else if (error) {
              // Silencioso a propósito: es un aprendizaje automático de
              // conveniencia (no una acción que el usuario pidió
              // explícitamente) — perder la regla no le impide seguir usando
              // la app, pero si falla no debe quedar "fantasma" en el estado.
              setState((prev) => ({ ...prev, categorizationRules: prev.categorizationRules.filter((r) => r.id !== optimisticRuleId) }));
            }
          })();
        }
      }
    },
    [state.transactions, familyId],
  );

  const addBudget = useCallback(
    (budget: Omit<Budget, 'id'>) => {
      (async () => {
        const { data, error } = await supabase!
          .from('budgets')
          .insert({
            family_id: familyId,
            // category_kind en la DB es singular ('fijo', 'necesario'...) —
            // budget.groupSlug es plural ('fijos', 'necesarios'...). Sin esta
            // traducción, crear un presupuesto de "Gastos Fijos" o "Gastos
            // Necesarios" viola el check constraint y falla en silencio.
            category_kind: budget.groupSlug ? GROUP_TO_KIND[budget.groupSlug] ?? budget.groupSlug : null,
            name: budget.name,
            amount_limit: budget.amountLimit,
            alert_threshold_pct: budget.alertThresholdPct,
          })
          .select('id, name, category_kind, amount_limit, alert_threshold_pct')
          .single();
        if (data) setState((prev) => ({ ...prev, budgets: [...prev.budgets, dbBudgetToApp(data)] }));
        else if (error) notify('No se pudo crear el presupuesto', error.message);
      })();
    },
    [familyId],
  );

  const updateBudget = useCallback(
    (id: string, patch: Partial<Omit<Budget, 'id'>>) => {
      const previous = state.budgets.find((b) => b.id === id);
      setState((prev) => ({ ...prev, budgets: prev.budgets.map((b) => (b.id === id ? { ...b, ...patch } : b)) }));
      const dbPatch: Record<string, unknown> = {};
      if (patch.name !== undefined) dbPatch.name = patch.name;
      if (patch.amountLimit !== undefined) dbPatch.amount_limit = patch.amountLimit;
      if (patch.alertThresholdPct !== undefined) dbPatch.alert_threshold_pct = patch.alertThresholdPct;
      if (patch.groupSlug !== undefined) dbPatch.category_kind = patch.groupSlug ? GROUP_TO_KIND[patch.groupSlug] ?? patch.groupSlug : null;
      if (Object.keys(dbPatch).length > 0) {
        supabase!
          .from('budgets')
          .update(dbPatch)
          .eq('id', id)
          .then(({ error }) => {
            if (error) {
              if (previous) setState((prev) => ({ ...prev, budgets: prev.budgets.map((b) => (b.id === id ? previous : b)) }));
              notify('No se pudo guardar el presupuesto', error.message);
            }
          });
      }
    },
    [state.budgets],
  );

  const removeBudget = useCallback(
    (id: string) => {
      const previous = state.budgets.find((b) => b.id === id);
      setState((prev) => ({ ...prev, budgets: prev.budgets.filter((b) => b.id !== id) }));
      supabase!
        .from('budgets')
        .delete()
        .eq('id', id)
        .then(({ error }) => {
          if (error) {
            if (previous) setState((prev) => ({ ...prev, budgets: [...prev.budgets, previous] }));
            notify('No se pudo eliminar el presupuesto', error.message);
          }
        });
    },
    [state.budgets],
  );

  const addReminder = useCallback(
    (reminder: Omit<Reminder, 'id'>) => {
      (async () => {
        const { data, error } = await supabase!
          .from('reminders')
          .insert({
            family_id: familyId,
            name: reminder.name,
            amount: reminder.amount,
            recurrence: reminder.recurrence,
            next_due_date: reminder.nextDueDate,
            notify_days_before: reminder.notifyDaysBefore,
            is_active: reminder.isActive,
            category_id: categoryIdFor(catMapsRef.current, reminder.groupSlug, reminder.subSlug),
            account_id: reminder.accountId,
          })
          .select('id, name, amount, recurrence, next_due_date, notify_days_before, is_active, category_id, account_id, last_paid_amount, last_paid_at, last_paid_transaction_id')
          .single();
        if (data) setState((prev) => ({ ...prev, reminders: [...prev.reminders, dbReminderToApp(data, catMapsRef.current)] }));
        else if (error) notify('No se pudo crear el recordatorio', error.message);
      })();
    },
    [familyId],
  );

  const updateReminder = useCallback(
    (id: string, patch: Partial<Pick<Reminder, 'name' | 'amount' | 'recurrence' | 'nextDueDate' | 'accountId'>>) => {
      const previous = state.reminders.find((r) => r.id === id);
      setState((prev) => ({ ...prev, reminders: prev.reminders.map((r) => (r.id === id ? { ...r, ...patch } : r)) }));
      const dbPatch: Record<string, unknown> = {};
      if (patch.name !== undefined) dbPatch.name = patch.name;
      if (patch.amount !== undefined) dbPatch.amount = patch.amount;
      if (patch.recurrence !== undefined) dbPatch.recurrence = patch.recurrence;
      if (patch.nextDueDate !== undefined) dbPatch.next_due_date = patch.nextDueDate;
      if (patch.accountId !== undefined) dbPatch.account_id = patch.accountId;
      if (Object.keys(dbPatch).length === 0) return;
      supabase!
        .from('reminders')
        .update(dbPatch)
        .eq('id', id)
        .then(({ error }) => {
          if (error) {
            if (previous) setState((prev) => ({ ...prev, reminders: prev.reminders.map((r) => (r.id === id ? previous : r)) }));
            notify('No se pudo actualizar el pago fijo', error.message);
          }
        });
    },
    [state.reminders],
  );

  const createReminderFromTransaction = useCallback(
    (transactionId: string, recurrence: Exclude<Reminder['recurrence'], 'unico'>) => {
      const tx = state.transactions.find((t) => t.id === transactionId);
      if (!tx) return;
      // id generado aquí (no por la base) para poder ligar el movimiento en
      // el estado optimista sin esperar el insert.
      const reminderId = Crypto.randomUUID();
      const nextDueDate = nextDueFromPayment(toDayKey(new Date(tx.occurredAt)), recurrence);
      const reminder: Reminder = {
        id: reminderId,
        name: tx.description || tx.merchant || 'Pago fijo',
        amount: tx.amount,
        recurrence,
        nextDueDate,
        notifyDaysBefore: 3,
        isActive: true,
        groupSlug: tx.groupSlug,
        subSlug: tx.subSlug,
        accountId: tx.accountId ?? null,
        // Sin lastPaid*: "Deshacer" en Pagos fijos borraría este movimiento,
        // que el usuario capturó por su cuenta — no debe ofrecerse.
        lastPaidAmount: null,
        lastPaidAt: null,
        lastPaidTransactionId: null,
      };
      setState((prev) => ({
        ...prev,
        reminders: [...prev.reminders, reminder],
        // dueDate queda vacío: no se sabe cuál era la fecha de pago
        // establecida de ESTE ciclo, solo la del próximo.
        transactions: prev.transactions.map((t) => (t.id === transactionId ? { ...t, reminderId, dueDate: null } : t)),
      }));

      (async () => {
        // En orden: transactions.reminder_id tiene FK a reminders.
        const ins = await supabase!.from('reminders').insert({
          id: reminderId,
          family_id: familyId,
          name: reminder.name,
          amount: reminder.amount,
          recurrence,
          next_due_date: nextDueDate,
          notify_days_before: reminder.notifyDaysBefore,
          is_active: true,
          category_id: categoryIdFor(catMapsRef.current, reminder.groupSlug, reminder.subSlug),
          account_id: reminder.accountId,
        });
        const up = ins.error
          ? null
          : await supabase!.from('transactions').update({ reminder_id: reminderId, due_date: null }).eq('id', transactionId);
        const error = ins.error ?? up?.error;
        if (error) {
          notify('No se pudo crear el pago fijo', error.message);
          loadAll();
        }
      })();
    },
    [state.transactions, familyId, loadAll],
  );

  const removeReminder = useCallback(
    (id: string) => {
      const previous = state.reminders.find((r) => r.id === id);
      setState((prev) => ({ ...prev, reminders: prev.reminders.filter((r) => r.id !== id) }));
      supabase!
        .from('reminders')
        .delete()
        .eq('id', id)
        .then(({ error }) => {
          if (error) {
            if (previous) setState((prev) => ({ ...prev, reminders: [...prev.reminders, previous] }));
            notify('No se pudo eliminar el recordatorio', error.message);
          }
        });
    },
    [state.reminders],
  );

  // Marca el ciclo actual de un recordatorio recurrente como pagado: crea el
  // gasto en `transactions` y avanza `next_due_date` al siguiente ciclo, así
  // el usuario nunca tiene que volver a "escribirlo" en el chat cada mes.
  const markReminderPaid = useCallback(
    (id: string, amount: number, accountId?: string | null) => {
      const reminder = state.reminders.find((r) => r.id === id);
      if (!reminder) return;
      const now = new Date().toISOString();
      const txId = Crypto.randomUUID();
      const resolvedAccountId = accountId ?? reminder.accountId ?? null;
      // La fecha de pago establecida del ciclo que se está pagando — se
      // guarda en el gasto ANTES de avanzar nextDueDate al siguiente ciclo.
      const dueDate = reminder.nextDueDate;
      const nextDueDate = shiftByRecurrence(reminder.nextDueDate, reminder.recurrence, 1);
      const isActive = reminder.recurrence === 'unico' ? false : reminder.isActive;

      setState((prev) => ({
        ...prev,
        transactions: [
          {
            id: txId,
            userId: membershipId,
            type: 'gasto',
            amount,
            currency: prev.baseCurrency,
            groupSlug: reminder.groupSlug ?? 'fijos',
            subSlug: reminder.subSlug,
            merchant: null,
            description: reminder.name,
            rawText: null,
            source: 'recurrente',
            status: 'confirmado',
            occurredAt: now,
            accountId: resolvedAccountId,
            reminderId: id,
            dueDate,
          },
          ...prev.transactions,
        ],
        reminders: prev.reminders.map((r) =>
          r.id === id ? { ...r, nextDueDate, isActive, lastPaidAmount: amount, lastPaidAt: now, lastPaidTransactionId: txId } : r,
        ),
      }));

      (async () => {
        const [txRes, reminderRes] = await Promise.all([
          supabase!.from('transactions').insert({
            id: txId,
            family_id: familyId,
            user_id: membershipId,
            type: 'gasto',
            amount,
            currency: state.baseCurrency,
            category_id: categoryIdFor(catMapsRef.current, reminder.groupSlug ?? 'fijos', reminder.subSlug),
            account_id: resolvedAccountId,
            description: reminder.name,
            source: 'recurrente',
            status: 'confirmado',
            occurred_at: now,
            reminder_id: id,
            due_date: dueDate,
          }),
          supabase!
            .from('reminders')
            .update({
              next_due_date: nextDueDate,
              is_active: isActive,
              last_paid_amount: amount,
              last_paid_at: now,
              last_paid_transaction_id: txId,
            })
            .eq('id', id),
        ]);
        // Dos escrituras independientes — si una falla, el estado optimista
        // (que ya asumió ambas) puede haber quedado a medias. En vez de
        // revertir cada campo a mano, se resincroniza con loadAll() para
        // garantizar que lo que se ve coincide con lo que de verdad se
        // guardó, y se avisa.
        if (txRes.error || reminderRes.error) {
          notify('No se pudo marcar como pagado', (txRes.error ?? reminderRes.error)!.message);
          loadAll();
        }
      })();
    },
    [state.reminders, state.baseCurrency, membershipId, familyId, loadAll],
  );

  const undoReminderPayment = useCallback(
    (id: string) => {
      const reminder = state.reminders.find((r) => r.id === id);
      if (!reminder?.lastPaidTransactionId) return;
      const txId = reminder.lastPaidTransactionId;
      const previousDueDate = shiftByRecurrence(reminder.nextDueDate, reminder.recurrence, -1);

      setState((prev) => ({
        ...prev,
        transactions: prev.transactions.filter((t) => t.id !== txId),
        reminders: prev.reminders.map((r) =>
          r.id === id
            ? { ...r, nextDueDate: previousDueDate, isActive: true, lastPaidAmount: null, lastPaidAt: null, lastPaidTransactionId: null }
            : r,
        ),
      }));

      (async () => {
        const [delRes, reminderRes] = await Promise.all([
          supabase!.from('transactions').delete().eq('id', txId),
          supabase!
            .from('reminders')
            .update({ next_due_date: previousDueDate, is_active: true, last_paid_amount: null, last_paid_at: null, last_paid_transaction_id: null })
            .eq('id', id),
        ]);
        if (delRes.error || reminderRes.error) {
          notify('No se pudo deshacer el pago', (delRes.error ?? reminderRes.error)!.message);
          loadAll();
        }
      })();
    },
    [state.reminders, loadAll],
  );

  // En modo remoto un "miembro" nuevo se agrega compartiendo el código de
  // invitación (families.invite_code), no insertándolo directo — RLS
  // bloquea el insert en `users` a propósito (ver migración 0003), solo las
  // funciones create_family_and_join/join_family_by_invite pueden hacerlo.
  // mobile/app/family.tsx muestra el código en vez de este formulario
  // cuando isSupabaseConfigured es true.
  const addMember = useCallback((_member: Omit<FamilyMember, 'id'>) => {
    console.warn('addMember: en modo Supabase, comparte el código de invitación en vez de agregar miembros directo.');
  }, []);

  const regenerateInviteCode = useCallback(() => {
    (async () => {
      const { data, error } = await supabase!.rpc('regenerate_invite_code', { target_family_id: familyId });
      if (!error && data) {
        setState((prev) => ({ ...prev, inviteCode: data as string }));
      } else if (error) {
        notify('No se pudo regenerar el código', error.message);
      }
    })();
  }, [familyId]);

  const updateFamilyProfile = useCallback(
    (patch: { name?: string; photoUrl?: string | null }) => {
      const previous = { name: state.familyName, photoUrl: state.familyPhotoUrl };
      setState((prev) => ({
        ...prev,
        familyName: patch.name ?? prev.familyName,
        familyPhotoUrl: patch.photoUrl !== undefined ? patch.photoUrl : prev.familyPhotoUrl,
      }));
      const dbPatch: Record<string, unknown> = {};
      if (patch.name !== undefined) dbPatch.name = patch.name;
      if (patch.photoUrl !== undefined) dbPatch.photo_url = patch.photoUrl;
      if (Object.keys(dbPatch).length > 0) {
        supabase!
          .from('families')
          .update(dbPatch)
          .eq('id', familyId)
          .then(({ error }) => {
            if (error) {
              setState((prev) => ({ ...prev, familyName: previous.name, familyPhotoUrl: previous.photoUrl }));
              notify('No se pudo guardar el perfil de familia', error.message);
            }
          });
      }
    },
    [familyId, state.familyName, state.familyPhotoUrl],
  );

  const setAccentColor = useCallback(
    (color: string | null) => {
      const previous = state.members.find((m) => m.id === membershipId)?.accentColor ?? null;
      setState((prev) => ({
        ...prev,
        members: prev.members.map((m) => (m.id === membershipId ? { ...m, accentColor: color } : m)),
      }));
      supabase!
        .from('users')
        .update({ accent_color: color })
        .eq('id', membershipId)
        .then(({ error }) => {
          if (error) {
            setState((prev) => ({
              ...prev,
              members: prev.members.map((m) => (m.id === membershipId ? { ...m, accentColor: previous } : m)),
            }));
            notify('No se pudo guardar el color', error.message);
          }
        });
    },
    [membershipId, state.members],
  );

  const setMemberStatus = useCallback((memberId: string, status: 'active' | 'suspended') => {
    setState((prev) => ({
      ...prev,
      members: prev.members.map((m) => (m.id === memberId ? { ...m, status } : m)),
    }));
    (async () => {
      const { error } = await supabase!.rpc('set_member_status', { target_user_id: memberId, new_status: status });
      if (error) {
        // Revertir el optimista si el servidor lo rechazó (ej. intentar
        // suspenderse a sí mismo, o no ser admin).
        setState((prev) => ({
          ...prev,
          members: prev.members.map((m) => (m.id === memberId ? { ...m, status: status === 'active' ? 'suspended' : 'active' } : m)),
        }));
        notify('No se pudo cambiar el estado del miembro', error.message);
      }
    })();
  }, []);

  const addCustomCategory = useCallback(
    ({ groupSlug, label }: { groupSlug: string; label: string }) => {
      const subSlug = label
        .normalize('NFD')
        .replace(/[̀-ͯ]/g, '')
        .toLowerCase()
        .trim()
        .replace(/[^a-z0-9]+/g, '_')
        .replace(/^_+|_+$/g, '');
      (async () => {
        const { data, error } = await supabase!
          .from('categories')
          .insert({
            family_id: familyId,
            kind: GROUP_TO_KIND[groupSlug] ?? groupSlug,
            slug: subSlug,
            name: label.trim(),
            is_system: false,
          })
          .select('id, slug, name, kind')
          .single();
        if (data) {
          catMapsRef.current.idToSlug.set(data.id, { groupSlug, subSlug: data.slug });
          catMapsRef.current.slugToId.set(`${groupSlug}:${data.slug}`, data.id);
          const option: CategoryOption = {
            groupSlug,
            groupLabel: GROUP_LABELS[groupSlug] ?? groupSlug,
            subSlug: data.slug,
            label: data.name,
            color: groupColors[groupSlug] ?? colors.muted,
            kind: data.kind === 'ingreso' ? 'ingreso' : 'gasto',
          };
          catMapsRef.current.customOptions = [...catMapsRef.current.customOptions, option];
          setState((prev) => ({ ...prev, customCategories: [...prev.customCategories, option] }));
        } else if (error) {
          notify('No se pudo agregar la categoría', error.message);
        }
      })();
    },
    [familyId],
  );

  const addAccount = useCallback(
    (account: Omit<Account, 'id'>) => {
      (async () => {
        const { data, error } = await supabase!
          .from('accounts')
          .insert({
            family_id: familyId,
            name: account.name,
            type: account.type,
            bank_name: account.bankName,
            last_four: account.lastFour,
            currency: account.currency,
            reward_type: account.rewardType ?? 'ninguno',
            reward_rate: account.rewardRate ?? 0,
            point_value: account.pointValue ?? null,
          })
          .select('id, name, type, bank_name, last_four, currency, reward_type, reward_rate, point_value')
          .single();
        if (data) setState((prev) => ({ ...prev, accounts: [...prev.accounts, dbAccountToApp(data)] }));
        else if (error) notify('No se pudo agregar la cuenta', error.message);
      })();
    },
    [familyId],
  );

  const updateAccount = useCallback(
    (id: string, patch: Partial<Omit<Account, 'id'>>) => {
      const previous = state.accounts.find((a) => a.id === id);
      setState((prev) => ({ ...prev, accounts: prev.accounts.map((a) => (a.id === id ? { ...a, ...patch } : a)) }));
      const dbPatch: Record<string, unknown> = {};
      if (patch.name !== undefined) dbPatch.name = patch.name;
      if (patch.type !== undefined) dbPatch.type = patch.type;
      if (patch.bankName !== undefined) dbPatch.bank_name = patch.bankName;
      if (patch.lastFour !== undefined) dbPatch.last_four = patch.lastFour;
      if (patch.rewardType !== undefined) dbPatch.reward_type = patch.rewardType;
      if (patch.rewardRate !== undefined) dbPatch.reward_rate = patch.rewardRate;
      if (patch.pointValue !== undefined) dbPatch.point_value = patch.pointValue;
      if (Object.keys(dbPatch).length === 0) return;
      supabase!
        .from('accounts')
        .update(dbPatch)
        .eq('id', id)
        .then(({ error }) => {
          if (error) {
            if (previous) setState((prev) => ({ ...prev, accounts: prev.accounts.map((a) => (a.id === id ? previous : a)) }));
            notify('No se pudo guardar la cuenta', error.message);
          }
        });
    },
    [state.accounts],
  );

  const removeAccount = useCallback(
    (id: string) => {
      const previous = state.accounts.find((a) => a.id === id);
      setState((prev) => ({ ...prev, accounts: prev.accounts.filter((a) => a.id !== id) }));
      supabase!
        .from('accounts')
        .delete()
        .eq('id', id)
        .then(({ error }) => {
          if (error) {
            if (previous) setState((prev) => ({ ...prev, accounts: [...prev.accounts, previous] }));
            notify('No se pudo eliminar la cuenta', error.message);
          }
        });
    },
    [state.accounts],
  );

  const addSavingsGoal = useCallback(
    (goal: Omit<SavingsGoal, 'id' | 'savedAmount'>) => {
      (async () => {
        const { data, error } = await supabase!
          .from('savings_goals')
          .insert({
            family_id: familyId,
            account_id: goal.accountId,
            name: goal.name,
            target_amount: goal.targetAmount,
            target_date: goal.targetDate,
            is_active: goal.isActive,
          })
          .select('id, name, target_amount, saved_amount, account_id, target_date, is_active')
          .single();
        if (data) setState((prev) => ({ ...prev, savingsGoals: [...prev.savingsGoals, dbSavingsGoalToApp(data)] }));
        else if (error) notify('No se pudo crear la meta de ahorro', error.message);
      })();
    },
    [familyId],
  );

  const contributeSavingsGoal = useCallback(
    (id: string, amount: number) => {
      const goal = state.savingsGoals.find((g) => g.id === id);
      if (!goal) return;
      const savedAmount = goal.savedAmount + amount;
      setState((prev) => ({ ...prev, savingsGoals: prev.savingsGoals.map((g) => (g.id === id ? { ...g, savedAmount } : g)) }));
      supabase!
        .from('savings_goals')
        .update({ saved_amount: savedAmount })
        .eq('id', id)
        .then(({ error }) => {
          if (error) {
            setState((prev) => ({ ...prev, savingsGoals: prev.savingsGoals.map((g) => (g.id === id ? { ...g, savedAmount: goal.savedAmount } : g)) }));
            notify('No se pudo guardar el aporte', error.message);
          }
        });
    },
    [state.savingsGoals],
  );

  const removeSavingsGoal = useCallback(
    (id: string) => {
      const previous = state.savingsGoals.find((g) => g.id === id);
      setState((prev) => ({ ...prev, savingsGoals: prev.savingsGoals.filter((g) => g.id !== id) }));
      supabase!
        .from('savings_goals')
        .delete()
        .eq('id', id)
        .then(({ error }) => {
          if (error) {
            if (previous) setState((prev) => ({ ...prev, savingsGoals: [...prev.savingsGoals, previous] }));
            notify('No se pudo eliminar la meta', error.message);
          }
        });
    },
    [state.savingsGoals],
  );

  const resetSeedData = useCallback(() => {
    console.warn('resetSeedData no aplica en modo Supabase (son datos reales, no una semilla de prueba).');
  }, []);

  const setCurrentUserId = useCallback((_id: string) => {
    // No-op: en modo remoto no puedes "actuar como" otro miembro de la
    // familia — currentUserId siempre es tu propia membresía.
  }, []);

  const value = useMemo<KipoContextValue>(
    () => ({
      state,
      loading,
      currentUserId: membershipId,
      setCurrentUserId,
      addTransactionFromText,
      addTransactionFromDraft,
      updateTransaction,
      confirmTransaction,
      deleteTransaction,
      correctCategory,
      addBudget,
      updateBudget,
      removeBudget,
      addReminder,
      updateReminder,
      createReminderFromTransaction,
      removeReminder,
      markReminderPaid,
      undoReminderPayment,
      addMember,
      regenerateInviteCode,
      updateFamilyProfile,
      setAccentColor,
      setMemberStatus,
      addCustomCategory,
      addAccount,
      updateAccount,
      removeAccount,
      addSavingsGoal,
      contributeSavingsGoal,
      removeSavingsGoal,
      resetSeedData,
    }),
    [
      state,
      loading,
      membershipId,
      setCurrentUserId,
      addTransactionFromText,
      addTransactionFromDraft,
      updateTransaction,
      confirmTransaction,
      deleteTransaction,
      correctCategory,
      addBudget,
      updateBudget,
      removeBudget,
      addReminder,
      updateReminder,
      createReminderFromTransaction,
      removeReminder,
      markReminderPaid,
      undoReminderPayment,
      addMember,
      regenerateInviteCode,
      updateFamilyProfile,
      setAccentColor,
      setMemberStatus,
      addCustomCategory,
      addAccount,
      updateAccount,
      removeAccount,
      addSavingsGoal,
      contributeSavingsGoal,
      removeSavingsGoal,
      resetSeedData,
    ],
  );

  return <KipoContext.Provider value={value}>{children}</KipoContext.Provider>;
}
