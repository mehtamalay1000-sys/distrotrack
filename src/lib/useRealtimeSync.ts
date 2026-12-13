/**
 * useRealtimeSync — Supabase Realtime + reconnection/focus synchronization hook.
 *
 * Supports 'master', 'admin', and 'worker' roles.
 * - Uses one multiplexed Supabase Realtime channel per role/actor to avoid duplicate sockets.
 * - Debounces table burst events (e.g., multi-table atomic delivery completion) into minimal invalidations.
 * - Preserves RLS visibility: Worker clients receive only RLS-authorized events and invalidate worker-scoped keys.
 * - Refreshes relevant queries on window focus, tab visibility restore, and browser online reconnect.
 */

import { useEffect, useRef } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { supabase, isMockMode } from '@/lib/supabase';
import { QK, invalidateFinancialCaches } from '@/lib/queryKeys';

type SyncRole = 'master' | 'admin' | 'worker';

export function useRealtimeSync(role: SyncRole, workerId?: string | null) {
  const qc = useQueryClient();
  const hasConnectedOnce = useRef(false);

  useEffect(() => {
    if (isMockMode()) return;
    if (role === 'worker' && !workerId) return;

    const timers = new Map<string, ReturnType<typeof setTimeout>>();
    const debounceInvalidate = (bucket: string, keys: ReadonlyArray<readonly unknown[]>, delayMs = 250) => {
      const existing = timers.get(bucket);
      if (existing) clearTimeout(existing);
      timers.set(
        bucket,
        setTimeout(() => {
          timers.delete(bucket);
          for (const k of keys) {
            qc.invalidateQueries({ queryKey: k });
          }
        }, delayMs)
      );
    };

    const workerScopeKeys: ReadonlyArray<readonly unknown[]> = workerId
      ? [
          QK.workerTodayRoute(workerId),
          QK.workerRouteDeliveries(workerId),
          QK.workerPayments(workerId),
          QK.workerExpenses(workerId),
          QK.workerMetrics(workerId),
          QK.workerHistory(workerId),
          QK.workerHistoryRpc(workerId),
          QK.workerRecentRoutes(workerId),
          QK.deliveryDetailAny,
        ]
      : [
          QK.workerTodayRouteAny,
          QK.workerRouteDeliveriesAny,
          QK.workerPaymentsAny,
          QK.workerExpensesAny,
          QK.workerMetricsAny,
          QK.workerHistoryAny,
          QK.workerHistoryRpcAny,
          QK.workerRecentRoutesAny,
          QK.deliveryDetailAny,
        ];

    const channelName = `dt-sync-${role}-${workerId || 'global'}`;
    let ch = supabase
      .channel(channelName)
      .on(
        'postgres_changes',
        { event: '*', schema: 'public', table: 'picklists' },
        () => {
          debounceInvalidate('picklists', [
            QK.picklists,
            QK.routes,
            QK.routeProfitability,
            QK.dashboardStats,
            QK.masterOperations,
            QK.masterAllWorkers,
            ...workerScopeKeys,
          ]);
        }
      )
      .on(
        'postgres_changes',
        { event: '*', schema: 'public', table: 'deliveries' },
        () => {
          debounceInvalidate('deliveries', [
            QK.deliveries,
            QK.picklists,
            QK.parties,
            QK.routeProfitability,
            QK.pendingCollections,
            QK.dashboardStats,
            QK.masterOperations,
            QK.masterAllWorkers,
            ...workerScopeKeys,
          ]);
        }
      )
      .on(
        'postgres_changes',
        { event: '*', schema: 'public', table: 'payments' },
        () => {
          debounceInvalidate('payments', [
            QK.payments,
            QK.deliveries,
            QK.parties,
            QK.picklists,
            QK.routeProfitability,
            QK.pendingCollections,
            QK.dashboardStats,
            QK.masterOperations,
            QK.masterKpisAny,
            QK.masterWorkerMonitorAny,
            ...workerScopeKeys,
          ]);
        }
      )
      .on(
        'postgres_changes',
        { event: '*', schema: 'public', table: 'parties' },
        () => {
          debounceInvalidate('parties', [
            QK.parties,
            QK.pendingCollections,
            QK.masterPartyAging,
            QK.deliveries,
            ...workerScopeKeys,
          ]);
        }
      )
      .on(
        'postgres_changes',
        { event: '*', schema: 'public', table: 'routes' },
        () => {
          debounceInvalidate('routes', [
            QK.routes,
            QK.picklists,
            QK.masterOperations,
            QK.masterAllWorkers,
            ...workerScopeKeys,
          ]);
        }
      )
      .on(
        'postgres_changes',
        { event: '*', schema: 'public', table: 'expenses' },
        () => {
          debounceInvalidate('expenses', [
            QK.expenses,
            QK.routeProfitability,
            QK.masterOperations,
            QK.dashboardStats,
            ...(workerId ? [QK.workerExpenses(workerId), QK.workerTodayRoute(workerId)] : [QK.workerExpensesAny]),
          ]);
        }
      )
      .on(
        'postgres_changes',
        { event: '*', schema: 'public', table: 'invoices' },
        () => {
          debounceInvalidate('invoices', [
            QK.deliveries,
            QK.payments,
            QK.pendingCollections,
            ...workerScopeKeys,
          ]);
        }
      )
      .on(
        'postgres_changes',
        { event: '*', schema: 'public', table: 'invoice_payment_allocations' },
        () => {
          debounceInvalidate('allocations', [
            QK.deliveries,
            QK.payments,
            QK.routeProfitability,
            QK.pendingCollections,
            ...workerScopeKeys,
          ]);
        }
      );

    if (role === 'admin' || role === 'master') {
      ch = ch
        .on(
          'postgres_changes',
          { event: '*', schema: 'public', table: 'products' },
          () => {
            debounceInvalidate('products', [
              QK.products,
              QK.inventory,
              QK.unmappedSkus,
              QK.unresolvedSkusSummary,
              QK.masterInventory,
            ]);
          }
        )
        .on(
          'postgres_changes',
          { event: '*', schema: 'public', table: 'unmapped_sku_exceptions' },
          () => {
            debounceInvalidate('unmapped', [
              QK.unmappedSkus,
              QK.unresolvedSkusSummary,
              QK.masterSapImports,
              QK.masterExceptionsAny,
            ]);
          }
        )
        .on(
          'postgres_changes',
          { event: '*', schema: 'public', table: 'inventory_movements' },
          () => {
            debounceInvalidate('inventory', [
              QK.inventory,
              QK.products,
              QK.masterInventory,
            ]);
          }
        );
    }

    ch.subscribe((status) => {
      if (status === 'SUBSCRIBED') {
        if (hasConnectedOnce.current) {
          // Reconnected after disconnect: sync fresh state cleanly
          invalidateFinancialCaches(qc, workerId);
        }
        hasConnectedOnce.current = true;
      }
    });

    // Focus, visibility & online reconnect refresh (throttled so alt-tab doesn't spam)
    let lastResumeSync = 0;
    const handleResumeSync = () => {
      const now = Date.now();
      if (now - lastResumeSync < 3000) return;
      lastResumeSync = now;
      invalidateFinancialCaches(qc, workerId);
      if (role !== 'worker') {
        qc.invalidateQueries({ queryKey: QK.unresolvedSkusSummary });
        qc.invalidateQueries({ queryKey: QK.unmappedSkus });
      }
    };

    const handleVisibility = () => {
      if (document.visibilityState === 'visible') {
        handleResumeSync();
      }
    };

    window.addEventListener('online', handleResumeSync);
    window.addEventListener('focus', handleResumeSync);
    document.addEventListener('visibilitychange', handleVisibility);

    return () => {
      for (const t of timers.values()) clearTimeout(t);
      timers.clear();
      window.removeEventListener('online', handleResumeSync);
      window.removeEventListener('focus', handleResumeSync);
      document.removeEventListener('visibilitychange', handleVisibility);
      supabase.removeChannel(ch).catch(() => {});
    };
  }, [qc, role, workerId]);
}
