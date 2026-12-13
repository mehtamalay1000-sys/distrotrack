import { useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { toast } from 'sonner';
import { X, Trash2, Plus, Edit2, User, ChevronDown, ChevronRight, Lock } from 'lucide-react';
import { getParties } from '@/features/parties/services/partyService';
import { getProducts } from '@/features/products/services/productService';
import {
  getDeliveries,
  addPartyToRouteAdmin,
  deleteDelivery,
  mutatePendingDeliveryItemAdmin,
} from '@/features/deliveries/services/deliveryService';
import { getPicklists } from '@/features/picklists/services/picklistService';
import { mockStore } from '@/lib/mockStore';
import { supabase, isMockMode } from '@/lib/supabase';
import { formatCurrency } from '@/shared/utils/format';
import { QK } from '@/lib/queryKeys';
import { StatusBadge } from '@/shared/ui';
import type { Route, DeliveryItem } from '@/lib/database.types';

interface AdminRouteEditorModalProps {
  route: Route;
  onClose: () => void;
}

export function AdminRouteEditorModal({ route, onClose }: AdminRouteEditorModalProps) {
  const qc = useQueryClient();
  const [expandedPartyId, setExpandedPartyId] = useState<string | null>(null);
  const [addingPartyId, setAddingPartyId] = useState('');
  const [selectedPicklistId, setSelectedPicklistId] = useState('');
  const [addingProductIdMap, setAddingProductIdMap] = useState<Record<string, string>>({});
  const [busyId, setBusyId] = useState<string | null>(null);

  const { data: allParties = [] } = useQuery({ queryKey: QK.parties, queryFn: getParties });
  const { data: allProducts = [] } = useQuery({ queryKey: QK.products, queryFn: () => getProducts() });
  const { data: allDeliveries = [] } = useQuery({ queryKey: QK.deliveries, queryFn: getDeliveries });
  const { data: allPicklists = [] } = useQuery({ queryKey: QK.picklists, queryFn: getPicklists });

  const routePicklists = allPicklists.filter(
    (pl) => (pl.route_id === route.id || pl.route?.code === route.code) && pl.status !== 'completed'
  );
  const effectivePicklistId = selectedPicklistId || routePicklists[0]?.id || '';

  const deliveries = allDeliveries.filter((d) => {
    const p = allParties.find((party) => party.id === d.party_id);
    return (
      d.picklist?.route_id === route.id ||
      (d as any).route_id === route.id ||
      p?.route_id === route.id ||
      p?.route?.code === route.code
    );
  });

  const deliveryIdsKey = deliveries.map((d) => d.id).join(',');

  const { data: allDeliveryItems = [] } = useQuery({
    queryKey: ['delivery-items', route.id, deliveryIdsKey],
    queryFn: async () => {
      if (isMockMode()) {
        return mockStore.getDeliveryItems();
      }
      const delIds = deliveries.map((d) => d.id);
      if (delIds.length === 0) return [];
      const { data, error } = await supabase
        .from('delivery_items')
        .select('*')
        .in('delivery_id', delIds)
        .order('id', { ascending: true });
      if (error) throw new Error(error.message);
      return (data || []) as DeliveryItem[];
    },
  });

  const getItemsForDelivery = (deliveryId: string) =>
    allDeliveryItems.filter((i) => i.delivery_id === deliveryId);

  const invalidateAll = () => {
    qc.invalidateQueries({ queryKey: QK.deliveries });
    qc.invalidateQueries({ queryKey: ['delivery-items', route.id] });
    qc.invalidateQueries({ queryKey: QK.picklists });
    qc.invalidateQueries({ queryKey: QK.routes });
    qc.invalidateQueries({ queryKey: QK.parties });
    qc.invalidateQueries({ queryKey: QK.routeProfitability });
    qc.invalidateQueries({ queryKey: QK.workerTodayRouteAny });
    qc.invalidateQueries({ queryKey: QK.masterOperations });
    qc.invalidateQueries({ queryKey: QK.dashboardStats });
  };

  const handleAddPartyToRoute = async () => {
    if (!addingPartyId) return;
    if (!effectivePicklistId) {
      toast.error('No open picklist found for this route. Import or open a picklist first.');
      return;
    }
    setBusyId('add-party');
    try {
      const party = allParties.find((p) => p.id === addingPartyId);
      await addPartyToRouteAdmin(effectivePicklistId, addingPartyId);
      invalidateAll();
      toast.success(`Party ${party?.name || ''} added to picklist!`);
      setAddingPartyId('');
    } catch (e: any) {
      toast.error(e.message);
    } finally {
      setBusyId(null);
    }
  };

  const handleRemovePartyFromRoute = async (deliveryId: string, partyName: string) => {
    if (!confirm(`Remove ${partyName} from this route? Finalized or paid deliveries cannot be deleted.`)) return;
    setBusyId(deliveryId);
    try {
      await deleteDelivery(deliveryId, `Removed ${partyName} from Route Editor`);
      invalidateAll();
      toast.success(`Removed ${partyName} from route.`);
    } catch (e: any) {
      toast.error(e.message);
    } finally {
      setBusyId(null);
    }
  };

  const handleUpdateItemQty = async (item: DeliveryItem, newQty: number) => {
    const qty = Math.max(0, Math.floor(newQty));
    setBusyId(item.id);
    try {
      await mutatePendingDeliveryItemAdmin({
        deliveryId: item.delivery_id,
        action: 'update_qty',
        deliveryItemId: item.id,
        qty,
      });
      invalidateAll();
      toast.success(`Updated ${item.product_name} quantity to ${qty}`);
    } catch (e: any) {
      toast.error(e.message);
    } finally {
      setBusyId(null);
    }
  };

  const handleDeleteItem = async (itemId: string, deliveryId: string) => {
    setBusyId(itemId);
    try {
      await mutatePendingDeliveryItemAdmin({
        deliveryId,
        action: 'delete',
        deliveryItemId: itemId,
      });
      invalidateAll();
      toast.success('Item removed from bill');
    } catch (e: any) {
      toast.error(e.message);
    } finally {
      setBusyId(null);
    }
  };

  const handleAddProductToDelivery = async (deliveryId: string) => {
    const prodId = addingProductIdMap[deliveryId];
    if (!prodId) return;
    const prod = allProducts.find((p) => p.id === prodId);
    setBusyId(deliveryId);
    try {
      await mutatePendingDeliveryItemAdmin({
        deliveryId,
        action: 'add',
        productId: prodId,
        qty: 1,
      });
      invalidateAll();
      toast.success(`Added ${prod?.name || 'product'} to bill`);
      setAddingProductIdMap((prev) => ({ ...prev, [deliveryId]: '' }));
    } catch (e: any) {
      toast.error(e.message);
    } finally {
      setBusyId(null);
    }
  };

  return (
    <div className="fixed inset-0 z-50 bg-black/60 backdrop-blur-xs flex items-center justify-center p-4">
      <div className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-2xl max-w-2xl w-full max-h-[90vh] flex flex-col shadow-2xl overflow-hidden animate-in fade-in zoom-in duration-150">
        {/* Modal Header */}
        <div className="p-4 border-b border-surface-200 dark:border-surface-700 flex items-center justify-between bg-surface-50 dark:bg-surface-900/50">
          <div className="flex items-center gap-2.5">
            <div className="h-9 w-9 rounded-xl bg-blue-600 text-white flex items-center justify-center font-bold">
              <Edit2 className="h-5 w-5" />
            </div>
            <div>
              <h2 className="text-base font-bold text-surface-900 dark:text-white">
                Edit Route & Invoice Products — {route.name}
              </h2>
              <p className="text-xs text-surface-500 dark:text-surface-400">
                Modify pending party bills atomically via backend route controls
              </p>
            </div>
          </div>
          <button onClick={onClose} className="p-1 rounded-lg text-surface-400 hover:bg-surface-200 dark:hover:bg-surface-700">
            <X className="h-5 w-5" />
          </button>
        </div>

        {/* Modal Body */}
        <div className="p-5 overflow-y-auto flex-1 space-y-4">
          {/* Add Party to Picklist */}
          <div className="p-3.5 rounded-xl bg-blue-50/60 dark:bg-blue-950/20 border border-blue-200/80 dark:border-blue-800/40 space-y-2">
            <label className="block text-xs font-bold text-blue-900 dark:text-blue-200">
              Add New Party / Customer to Open Route Picklist
            </label>
            {routePicklists.length > 1 && (
              <select
                value={effectivePicklistId}
                onChange={(e) => setSelectedPicklistId(e.target.value)}
                className="w-full h-8 px-2.5 rounded-lg border border-surface-300 dark:border-surface-600 bg-white dark:bg-surface-900 text-xs text-surface-900 dark:text-white"
              >
                {routePicklists.map((pl) => (
                  <option key={pl.id} value={pl.id}>
                    {pl.picklist_number} ({pl.date}) — {pl.status}
                  </option>
                ))}
              </select>
            )}
            <div className="flex gap-2">
              <select
                value={addingPartyId}
                onChange={(e) => setAddingPartyId(e.target.value)}
                className="flex-1 h-9 px-3 rounded-lg border border-surface-300 dark:border-surface-600 bg-white dark:bg-surface-900 text-xs font-medium text-surface-900 dark:text-white outline-none"
              >
                <option value="">-- Select Customer Party to Add --</option>
                {allParties.map((p) => (
                  <option key={p.id} value={p.id}>
                    {p.name} ({p.code})
                  </option>
                ))}
              </select>
              <button
                onClick={handleAddPartyToRoute}
                disabled={!addingPartyId || !effectivePicklistId || busyId === 'add-party'}
                className="px-3.5 py-2 rounded-lg bg-blue-600 hover:bg-blue-700 disabled:opacity-50 text-white font-semibold text-xs transition-colors flex items-center gap-1"
              >
                <Plus className="h-3.5 w-3.5" /> Add Party
              </button>
            </div>
            {routePicklists.length === 0 && (
              <p className="text-[11px] text-amber-700 dark:text-amber-300">
                No active/open picklist exists on this route to add new stops.
              </p>
            )}
          </div>

          {/* Parties & Products List */}
          <div className="space-y-3">
            <h3 className="text-xs font-bold uppercase tracking-wider text-surface-500 dark:text-surface-400">
              Parties & Invoice Line Items on Route ({deliveries.length})
            </h3>

            {deliveries.length === 0 ? (
              <div className="p-6 text-center text-xs text-surface-400 border border-dashed border-surface-300 dark:border-surface-700 rounded-xl">
                No deliveries currently on this route.
              </div>
            ) : (
              deliveries.map((del) => {
                const party = allParties.find((p) => p.id === del.party_id) || del.party;
                const items = getItemsForDelivery(del.id);
                const isExpanded = expandedPartyId === del.id;
                const itemsSum = items.reduce((sum, i) => sum + Number(i.amount || 0), 0);
                const totalAmt = items.length > 0 ? itemsSum : Number(del.total_amount || 0);
                const isEditable = del.status === 'pending' || del.status === 'out_for_delivery';

                return (
                  <div key={del.id} className="border border-surface-200 dark:border-surface-700 rounded-xl overflow-hidden bg-white dark:bg-surface-900 shadow-xs">
                    {/* Party Header Row */}
                    <div className="p-3 bg-surface-50 dark:bg-surface-800/60 flex items-center justify-between gap-3">
                      <button
                        onClick={() => setExpandedPartyId(isExpanded ? null : del.id)}
                        className="flex items-center gap-2.5 flex-1 min-w-0 text-left"
                      >
                        {isExpanded ? <ChevronDown className="h-4 w-4 text-surface-400" /> : <ChevronRight className="h-4 w-4 text-surface-400" />}
                        <User className="h-4 w-4 text-blue-500 shrink-0" />
                        <div className="min-w-0">
                          <div className="flex items-center gap-2">
                            <span className="text-xs font-bold text-surface-900 dark:text-white truncate">
                              {party?.name || 'Customer Party'}
                            </span>
                            <StatusBadge status={del.status} />
                          </div>
                          <div className="text-[10px] text-surface-500 dark:text-surface-400">
                            {party?.code} • {items.length} product(s)
                          </div>
                        </div>
                      </button>

                      <div className="flex items-center gap-3">
                        <span className="text-xs font-extrabold text-surface-900 dark:text-white">
                          {formatCurrency(totalAmt)}
                        </span>
                        {isEditable ? (
                          <button
                            onClick={() => handleRemovePartyFromRoute(del.id, party?.name || 'Party')}
                            disabled={busyId === del.id}
                            className="p-1.5 rounded-lg text-surface-400 hover:text-red-600 hover:bg-red-50 dark:hover:bg-red-950/40 transition-colors disabled:opacity-50"
                            title="Remove Pending Party from Route"
                          >
                            <Trash2 className="h-4 w-4" />
                          </button>
                        ) : (
                          <span title="Finalized delivery locked" className="p-1.5 text-surface-400">
                            <Lock className="h-4 w-4" />
                          </span>
                        )}
                      </div>
                    </div>

                    {/* Expanded Products Editor */}
                    {isExpanded && (
                      <div className="p-3 border-t border-surface-200 dark:border-surface-700 space-y-3 bg-white dark:bg-surface-900">
                        {!isEditable && (
                          <div className="text-[11px] text-amber-700 dark:text-amber-300 bg-amber-50 dark:bg-amber-950/30 p-2 rounded-lg border border-amber-200 dark:border-amber-800">
                            This delivery is already finalized ({del.status}). Item edits are locked to protect inventory & ledger integrity.
                          </div>
                        )}

                        {items.length === 0 ? (
                          <div className="text-xs text-surface-400 p-2 text-center">No products on this bill.</div>
                        ) : (
                          <div className="space-y-2">
                            {items.map((item) => (
                              <div key={item.id} className="p-2.5 rounded-lg bg-surface-50 dark:bg-surface-800/50 border border-surface-200/60 dark:border-surface-700/60 flex items-center justify-between gap-3">
                                <div className="min-w-0 flex-1">
                                  <div className="text-xs font-bold text-surface-900 dark:text-white truncate">{item.product_name}</div>
                                  <div className="text-[10px] text-surface-400 font-mono">{item.sku} • ₹{item.rate}/pc</div>
                                </div>

                                <div className="flex items-center gap-2">
                                  <div className="flex items-center border border-surface-300 dark:border-surface-600 rounded-md overflow-hidden bg-white dark:bg-surface-800">
                                    <button
                                      disabled={!isEditable || busyId === item.id}
                                      onClick={() => handleUpdateItemQty(item, Number(item.ordered_qty) - 1)}
                                      className="w-6 h-6 flex items-center justify-center text-xs font-bold text-surface-600 dark:text-surface-300 hover:bg-surface-100 dark:hover:bg-surface-700 disabled:opacity-40"
                                    >
                                      −
                                    </button>
                                    <span className="w-8 text-center text-xs font-bold text-surface-900 dark:text-white">
                                      {item.ordered_qty}
                                    </span>
                                    <button
                                      disabled={!isEditable || busyId === item.id}
                                      onClick={() => handleUpdateItemQty(item, Number(item.ordered_qty) + 1)}
                                      className="w-6 h-6 flex items-center justify-center text-xs font-bold text-surface-600 dark:text-surface-300 hover:bg-surface-100 dark:hover:bg-surface-700 disabled:opacity-40"
                                    >
                                      +
                                    </button>
                                  </div>

                                  <div className="text-xs font-bold text-surface-900 dark:text-white w-16 text-right">
                                    {formatCurrency(item.amount)}
                                  </div>

                                  {isEditable && (
                                    <button
                                      disabled={busyId === item.id}
                                      onClick={() => handleDeleteItem(item.id, del.id)}
                                      className="p-1 text-surface-400 hover:text-red-600 disabled:opacity-40"
                                      title="Delete product"
                                    >
                                      <Trash2 className="h-3.5 w-3.5" />
                                    </button>
                                  )}
                                </div>
                              </div>
                            ))}
                          </div>
                        )}

                        {isEditable && (
                          <div className="flex gap-2 pt-1">
                            <select
                              value={addingProductIdMap[del.id] || ''}
                              onChange={(e) => setAddingProductIdMap({ ...addingProductIdMap, [del.id]: e.target.value })}
                              className="flex-1 h-8 px-2 rounded-lg border border-surface-300 dark:border-surface-600 bg-white dark:bg-surface-800 text-xs text-surface-900 dark:text-white outline-none"
                            >
                              <option value="">-- Add Product to Bill --</option>
                              {allProducts.map((p) => (
                                <option key={p.id} value={p.id}>
                                  {p.name} (₹{p.rate || p.mrp})
                                </option>
                              ))}
                            </select>
                            <button
                              onClick={() => handleAddProductToDelivery(del.id)}
                              disabled={!addingProductIdMap[del.id] || busyId === del.id}
                              className="px-2.5 py-1 rounded-lg bg-surface-200 dark:bg-surface-700 hover:bg-surface-300 text-surface-900 dark:text-white font-semibold text-xs disabled:opacity-50"
                            >
                              + Add Item
                            </button>
                          </div>
                        )}
                      </div>
                    )}
                  </div>
                );
              })
            )}
          </div>
        </div>

        {/* Modal Footer */}
        <div className="p-4 border-t border-surface-200 dark:border-surface-700 flex justify-end bg-surface-50 dark:bg-surface-900/50">
          <button
            onClick={onClose}
            className="px-5 py-2 rounded-xl bg-blue-600 hover:bg-blue-700 text-white font-semibold text-xs shadow-sm"
          >
            Done Editing Route
          </button>
        </div>
      </div>
    </div>
  );
}
