import { supabase, isMockMode } from '@/lib/supabase';
import { mockStore } from '@/lib/mockStore';
import { getDeliveries } from '@/features/deliveries/services/deliveryService';
import { getWorkers } from '@/features/workers/services/workerService';
import { getLocalDateString, parseEffectiveDateString } from '@/shared/utils/format';
import type { Delivery, Worker, FinancialSummary } from '@/lib/database.types';

export interface DashboardStats {
  todaySales: number;
  todayCollections: number;
  totalOutstanding: number;
  customerAdvance: number;
  pendingDeliveriesCount: number;
  completedDeliveriesCount: number;
  totalExpensesToday: number;
  cashExpensesToday: number;
  contributionBeforeCogsToday: number;
  activeWorkersCount: number;
  monthlySales: number;
  monthlyCollections: number;
  currentMonthSalesCollected: number;
  priorPeriodUdhariCollected: number;
  currentMonthCreditSales: number;
  monthlyUdhari: number;         // authoritative open unpaid receivables (strictly >= 0)
  pendingCreditAmount: number;  // same as totalOutstanding (strictly >= 0)
  pendingCashApprovalAmount: number;
  pendingUpiAmount: number;
  pendingChequesAmount: number;
  incompleteLedgerPartiesCount: number;
  monthlyCash: number;
  monthlyCheque: number;
  // Authoritative Profitability & COGS
  todayCogs: number;
  todayGrossProfit: number;
  todayNetProfit: number;
  monthlyCogs: number;
  monthlyGrossProfit: number;
  monthlyApprovedExpenses: number;
  monthlyNetProfit: number;
  monthlyGrossMarginPct: number | null;
  monthlyNetMarginPct: number | null;
  cogsCoveragePct: number;
  cogsStatus: 'complete' | 'incomplete';
  missingCostSkusCount: number;
  // Source-Aware Authoritative Monthly Sales Breakdown
  sapBaselineSales: number;
  distrotrackMonthlySales: number;
  totalMonthlySales: number;
  hasSapSales: boolean;
  goLiveCutoffDate?: string | null;
  sapSalesCount?: number;
  sapUniqueSkus?: number;
  sapUniqueCustomers?: number;
}

function withTimeout<T>(promise: PromiseLike<T>, ms: number, label: string): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`${label} timed out after ${Math.round(ms / 1000)}s`)), ms);
    Promise.resolve(promise).then(
      (val) => {
        clearTimeout(timer);
        resolve(val);
      },
      (err) => {
        clearTimeout(timer);
        reject(err);
      }
    );
  });
}

export async function getDashboardStats(): Promise<DashboardStats> {
  const now = new Date();
  const todayStr = getLocalDateString(now);
  const currentYear = now.getFullYear();
  const currentMonth = now.getMonth(); // 0-indexed

  const monthStartStr = `${currentYear}-${String(currentMonth + 1).padStart(2, '0')}-01`;
  const lastDay = new Date(currentYear, currentMonth + 1, 0).getDate();
  const monthEndStr = `${currentYear}-${String(currentMonth + 1).padStart(2, '0')}-${String(lastDay).padStart(2, '0')}`;

  // P1/P3: Type RPC responses as FinancialSummary | null to enforce correct key access
  const [todayRpc, monthRpc, deliveries, workers] = await Promise.all([
    withTimeout(
      supabase.rpc('get_financial_summary', { p_start_date: todayStr, p_end_date: todayStr }),
      15000,
      'Today financial summary'
    ).catch((err) => ({ data: null, error: err })),
    withTimeout(
      supabase.rpc('get_financial_summary', { p_start_date: monthStartStr, p_end_date: monthEndStr }),
      15000,
      'Monthly financial summary'
    ).catch((err) => ({ data: null, error: err })),
    withTimeout(getDeliveries(), 15000, 'Deliveries').catch(() => [] as Delivery[]),
    withTimeout(getWorkers(), 15000, 'Workers').catch(() => [] as Worker[]),
  ]);

  if (todayRpc.error && monthRpc.error && !isMockMode()) {
    throw new Error(
      (monthRpc.error as any)?.message || (todayRpc.error as any)?.message || 'Financial summary RPC failed'
    );
  }

  const todaySummaryRes = (todayRpc.error ? null : todayRpc.data) as FinancialSummary | null;
  const monthSummaryRes = (monthRpc.error ? null : monthRpc.data) as FinancialSummary | null;

    // ── Helper: Effective Date matching ──────────────────────────────
    const getEffectiveDate = (dateStr: string | null | undefined, createdAtStr: string | null | undefined): string => {
      return parseEffectiveDateString(dateStr || createdAtStr);
    };

    // Deliveries scheduled for today
    const todayDeliveries = deliveries.filter(
      (d: Delivery) => getEffectiveDate(d.delivery_date, d.created_at) === todayStr
    );

    const pendingDeliveriesCount = todayDeliveries.filter(
      (d: Delivery) => d.status === 'pending' || d.status === 'out_for_delivery'
    ).length;

    const completedDeliveriesCount = todayDeliveries.filter(
      (d: Delivery) => d.status === 'delivered' || d.status === 'partial'
    ).length;

    let activeWorkersCount = workers.filter((w: Worker) => w.status === 'active').length;
    try {
      const { count } = await withTimeout(
        supabase.from('workers').select('id', { count: 'exact', head: true }).eq('status', 'active'),
        15000,
        'Active workers count'
      );
      if (count !== null && count !== undefined && count > 0) {
        activeWorkersCount = count;
      }
    } catch {
      // fallback
    }

    // ── Delivery amounts calculation (scheduled vs realized) ──────────
    const todayDeliveredSales = todayDeliveries
      .filter((d: Delivery) => d.status === 'delivered' || d.status === 'partial')
      .reduce((sum: number, d: Delivery) => sum + Number(d.delivered_amount || d.total_amount || 0), 0);

    const todayScheduledSales = todayDeliveries.reduce(
      (sum: number, d: Delivery) => sum + Number(d.delivered_amount || d.total_amount || 0),
      0
    );

    const monthDeliveries = deliveries.filter((d: Delivery) => {
      const dt = getEffectiveDate(d.delivery_date, d.created_at);
      return dt >= monthStartStr && dt <= monthEndStr;
    });

    const monthDeliveredSales = monthDeliveries
      .filter((d: Delivery) => d.status === 'delivered' || d.status === 'partial')
      .reduce((sum: number, d: Delivery) => sum + Number(d.delivered_amount || d.total_amount || 0), 0);

    const monthScheduledSales = monthDeliveries.reduce(
      (sum: number, d: Delivery) => sum + Number(d.delivered_amount || d.total_amount || 0),
      0
    );

    // ── SAP Baseline Sales Integration (Pre-Go-Live Authoritative Data) ──
    let sapSalesItems: any[] = [];
    let sapImports: any[] = [];
    let isSapFetchSuccess = false;
    try {
      const [sapItemsRes, sapImpRes] = await withTimeout(
        Promise.all([
          supabase.from('sap_sales_import_items').select('*'),
          supabase.from('sap_sales_imports').select('*'),
        ]),
        15000,
        'SAP baseline sales'
      );
      if (!sapItemsRes.error && !sapImpRes.error) {
        isSapFetchSuccess = true;
        sapSalesItems = sapItemsRes.data || [];
        sapImports = sapImpRes.data || [];
      }
    } catch {
      // ignore
    }

    if (!isSapFetchSuccess && isMockMode()) {
      sapSalesItems = mockStore.getSapSalesImportItems();
      sapImports = mockStore.getSapSalesImports();
    }

    const currentMonthKey = `${currentYear}-${String(currentMonth + 1).padStart(2, '0')}`;

    let goLiveCutoffDate: string | null = null;
    for (const imp of sapImports) {
      if (imp.cutoff_date && imp.cutoff_date.startsWith(currentMonthKey)) {
        if (!goLiveCutoffDate || imp.cutoff_date > goLiveCutoffDate) {
          goLiveCutoffDate = imp.cutoff_date;
        }
      }
    }

    const currentMonthSapItems = sapSalesItems.filter((s: any) => {
      const invDate = s.invoice_date || (s.created_at ? s.created_at.split('T')[0] : '');
      return invDate.startsWith(currentMonthKey);
    });

    let sapBaselineSales = 0;
    const sapSkus = new Set<string>();
    const sapCustomers = new Set<string>();

    for (const s of currentMonthSapItems) {
      const isCancel = Boolean(s.is_cancellation);
      const qty = Number(s.quantity || 0);
      const rate = Number(s.rate || 0);
      const netVal = Number(
        s.net_val !== null && s.net_val !== undefined
          ? s.net_val
          : (isCancel ? -qty : qty) * rate
      );
      sapBaselineSales += netVal;
      if (s.sku) sapSkus.add(s.sku.trim().toUpperCase());
      if (s.cust_code || s.cust_name) sapCustomers.add(s.cust_code || s.cust_name);
    }

    // DistroTrack deliveries for current month (post-cutoff to strictly avoid double-counting)
    const postCutoffDeliveries = monthDeliveries.filter((d: Delivery) => {
      if (!goLiveCutoffDate) return true;
      const dt = getEffectiveDate(d.delivery_date, d.created_at);
      return dt > goLiveCutoffDate;
    });

    const distrotrackMonthlySales = postCutoffDeliveries
      .filter((d: Delivery) => d.status === 'delivered' || d.status === 'partial')
      .reduce((sum: number, d: Delivery) => sum + Number(d.delivered_amount || d.total_amount || 0), 0);

    const hasSapSales = currentMonthSapItems.length > 0;
    const rpcMonthSales = Number(monthSummaryRes?.total_revenue ?? monthSummaryRes?.sales ?? 0);
    const operationalMonthSales = monthDeliveredSales > 0 ? monthDeliveredSales : (rpcMonthSales > 0 ? rpcMonthSales : monthScheduledSales);
    const totalMonthlySales = Number((hasSapSales
      ? sapBaselineSales + distrotrackMonthlySales
      : operationalMonthSales).toFixed(2));

    const monthlySales = totalMonthlySales;

    // ── Extract and map stats accurately from RPC & calculated workload ──
    const rpcTodaySales = Number(todaySummaryRes?.total_revenue ?? todaySummaryRes?.sales ?? 0);
    let todaySales = todayDeliveredSales > 0 ? todayDeliveredSales : (rpcTodaySales > 0 ? rpcTodaySales : todayScheduledSales);

    // If operational sales today is 0 and today matches SAP baseline transactions
    if (todaySales === 0 && hasSapSales) {
      const todaySapSales = currentMonthSapItems
        .filter((s: any) => (s.invoice_date || '').startsWith(todayStr))
        .reduce((sum: number, s: any) => {
          const isCancel = Boolean(s.is_cancellation);
          const qty = Number(s.quantity || 0);
          const rate = Number(s.rate || 0);
          const netVal = Number(
            s.net_val !== null && s.net_val !== undefined
              ? s.net_val
              : (isCancel ? -qty : qty) * rate
          );
          return sum + netVal;
        }, 0);
      if (todaySapSales > 0) {
        todaySales = todaySapSales;
      }
    }

    const rpcTodayCollections = Number(todaySummaryRes?.total_collected ?? 0);
    let todayCollections = rpcTodayCollections;
    if (!todaySummaryRes && todayCollections === 0 && isMockMode()) {
      const todayPayments = mockStore.getPayments().filter(p => (p.payment_date || '').startsWith(todayStr));
      todayCollections = todayPayments.reduce((sum, p) => sum + Number(p.amount || 0), 0);
    }

    let partyOutstanding = 0;
    try {
      const { data: pData } = await withTimeout(
        supabase.from('parties').select('outstanding_amount'),
        15000,
        'Parties outstanding'
      );
      partyOutstanding = Math.max(0, (pData || []).reduce((sum, p) => sum + Number(p.outstanding_amount || 0), 0));
    } catch {
      // ignore
    }
    const rpcOutstanding = Number(monthSummaryRes?.total_outstanding ?? todaySummaryRes?.total_outstanding ?? 0);
    const totalOutstanding = Math.max(0, rpcOutstanding > 0 ? rpcOutstanding : partyOutstanding);
    const customerAdvance = Number(monthSummaryRes?.customer_advance ?? todaySummaryRes?.customer_advance ?? 0);

    const rpcExpensesToday = Number(todaySummaryRes?.total_expenses ?? todaySummaryRes?.expenses ?? 0);
    let totalExpensesToday = rpcExpensesToday;
    if (!todaySummaryRes && totalExpensesToday === 0 && isMockMode()) {
      const todayExpenses = mockStore.getExpenses().filter(e => (e.date || '').startsWith(todayStr));
      totalExpensesToday = todayExpenses.reduce((sum, e) => sum + Number(e.amount || 0), 0);
    }
    const cashExpensesToday = Number(todaySummaryRes?.cash_expenses ?? 0);
    const contributionBeforeCogsToday = Number(
      todaySummaryRes?.contribution_before_cogs ??
      (todaySales - totalExpensesToday)
    );

    const monthlyCollections = Number(monthSummaryRes?.total_collected ?? 0);
    const currentMonthSalesCollected = Number(monthSummaryRes?.current_period_collected ?? 0);
    const priorPeriodUdhariCollected = Number(monthSummaryRes?.prior_period_collected ?? 0);
    const currentMonthCreditSales = Number(monthSummaryRes?.credit_sales_created ?? monthSummaryRes?.total_credit ?? 0);
    const monthlyUdhari = totalOutstanding;
    const pendingCreditAmount = totalOutstanding;
    const pendingCashApprovalAmount = Number(monthSummaryRes?.cash_pending_approval ?? 0);
    const pendingUpiAmount = Number(monthSummaryRes?.upi_pending_verification ?? 0);
    const pendingChequesAmount = Number(monthSummaryRes?.pending_cheques ?? monthSummaryRes?.cheque_pending ?? 0);
    const incompleteLedgerPartiesCount = Number(monthSummaryRes?.incomplete_ledger_parties_count ?? 0);
    const monthlyCash = Number(monthSummaryRes?.cash_collected ?? monthSummaryRes?.cash ?? 0);
    const monthlyCheque = Number(
      (monthSummaryRes?.cheque_collected ?? 0) +
      (monthSummaryRes?.pending_cheques ?? monthSummaryRes?.cheque_pending ?? 0)
    );

    // ── Authoritative COGS and Profitability ────────────────────────
    const todayCogs = Number(todaySummaryRes?.cogs ?? 0);
    const todayGrossProfit = Number(todaySummaryRes?.gross_profit ?? (todaySales - todayCogs));
    const todayNetProfit = Number(todaySummaryRes?.net_profit ?? (todayGrossProfit - totalExpensesToday));

    const monthlyCogs = Number(monthSummaryRes?.cogs ?? 0);
    const monthlyGrossProfit = Number(monthSummaryRes?.gross_profit ?? (monthlySales - monthlyCogs));
    const monthlyApprovedExpenses = Number(monthSummaryRes?.expenses ?? monthSummaryRes?.total_expenses ?? 0);
    const monthlyNetProfit = Number(monthSummaryRes?.net_profit ?? (monthlyGrossProfit - monthlyApprovedExpenses));
    const monthlyGrossMarginPct = monthSummaryRes?.gross_margin_pct !== undefined && monthSummaryRes?.gross_margin_pct !== null
      ? Number(monthSummaryRes.gross_margin_pct)
      : (monthlySales > 0 ? Number(((monthlyGrossProfit / monthlySales) * 100).toFixed(2)) : null);
    const monthlyNetMarginPct = monthSummaryRes?.net_margin_pct !== undefined && monthSummaryRes?.net_margin_pct !== null
      ? Number(monthSummaryRes.net_margin_pct)
      : (monthlySales > 0 ? Number(((monthlyNetProfit / monthlySales) * 100).toFixed(2)) : null);
    const cogsCoveragePct = Number(monthSummaryRes?.cogs_coverage_pct ?? 100);
    const cogsStatus = (monthSummaryRes?.cogs_status || (cogsCoveragePct >= 99.9 ? 'complete' : 'incomplete')) as 'complete' | 'incomplete';
    const missingCostSkusCount = Number(monthSummaryRes?.missing_cost_skus_count ?? 0);

    return {
      todaySales,
      todayCollections,
      totalOutstanding,
      customerAdvance,
      pendingDeliveriesCount,
      completedDeliveriesCount,
      totalExpensesToday,
      cashExpensesToday,
      contributionBeforeCogsToday,
      activeWorkersCount,
      monthlySales,
      monthlyCollections,
      currentMonthSalesCollected,
      priorPeriodUdhariCollected,
      currentMonthCreditSales,
      monthlyUdhari,
      pendingCreditAmount,
      pendingCashApprovalAmount,
      pendingUpiAmount,
      pendingChequesAmount,
      incompleteLedgerPartiesCount,
      monthlyCash,
      monthlyCheque,
      todayCogs,
      todayGrossProfit,
      todayNetProfit,
      monthlyCogs,
      monthlyGrossProfit,
      monthlyApprovedExpenses,
      monthlyNetProfit,
      monthlyGrossMarginPct,
      monthlyNetMarginPct,
      cogsCoveragePct,
      cogsStatus,
      missingCostSkusCount,
      sapBaselineSales,
      distrotrackMonthlySales,
      totalMonthlySales,
      hasSapSales,
      goLiveCutoffDate,
      sapSalesCount: currentMonthSapItems.length,
      sapUniqueSkus: sapSkus.size,
      sapUniqueCustomers: sapCustomers.size,
    };
}
