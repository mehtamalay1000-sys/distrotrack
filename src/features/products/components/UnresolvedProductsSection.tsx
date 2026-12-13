import { useMemo, useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { toast } from 'sonner';
import {
  AlertTriangle, CheckCircle2, Link2, PlusCircle, Search,
  ChevronDown, ChevronUp, FileText, Truck, MapPin,
} from 'lucide-react';
import { Button, Input, Modal } from '@/shared/ui';
import { QK } from '@/lib/queryKeys';
import type { Product } from '@/lib/database.types';
import {
  getUnresolvedSkusSummary,
  resolveUnresolvedSku,
  type UnresolvedSkuSummaryItem,
} from '../services/productService';

interface UnresolvedProductsSectionProps {
  products: Product[];
}

export function UnresolvedProductsSection({ products }: UnresolvedProductsSectionProps) {
  const qc = useQueryClient();
  const [collapsed, setCollapsed] = useState(false);
  const [activeItem, setActiveItem] = useState<UnresolvedSkuSummaryItem | null>(null);
  const [mode, setMode] = useState<'map' | 'create'>('map');
  const [productSearch, setProductSearch] = useState('');
  const [selectedProductId, setSelectedProductId] = useState('');
  const [newSku, setNewSku] = useState('');
  const [newName, setNewName] = useState('');
  const [newUom, setNewUom] = useState('DOZ');
  const [newRate, setNewRate] = useState('');
  const [newMrp, setNewMrp] = useState('');
  const [newCategory, setNewCategory] = useState('');
  const [notes, setNotes] = useState('');

  const { data: summaryData, isLoading } = useQuery({
    queryKey: QK.unresolvedSkusSummary,
    queryFn: getUnresolvedSkusSummary,
  });

  const unresolvedCount = summaryData?.unresolved_count ?? 0;
  const unresolvedItems = summaryData?.items ?? [];

  const canonicalProducts = useMemo(
    () =>
      products.filter(
        (p) =>
          p.status !== 'inactive' &&
          !String(p.sku || '').toUpperCase().startsWith('SAP-UNMAPPED-') &&
          p.name !== 'UNMAPPED SKU'
      ),
    [products]
  );

  const filteredProducts = useMemo(() => {
    const q = productSearch.trim().toLowerCase();
    if (!q) return canonicalProducts.slice(0, 60);
    return canonicalProducts
      .filter(
        (p) =>
          p.name.toLowerCase().includes(q) ||
          p.sku.toLowerCase().includes(q) ||
          (p.category || '').toLowerCase().includes(q)
      )
      .slice(0, 60);
  }, [canonicalProducts, productSearch]);

  const openResolve = (item: UnresolvedSkuSummaryItem, initialMode: 'map' | 'create') => {
    setActiveItem(item);
    setMode(initialMode);
    setProductSearch('');
    setSelectedProductId('');
    const cleanSuggestedSku = item.sku.toUpperCase().startsWith('SAP-UNMAPPED-') ? '' : item.sku;
    setNewSku(cleanSuggestedSku);
    setNewName(item.imported_product_name && item.imported_product_name !== item.sku ? item.imported_product_name : '');
    setNewUom('DOZ');
    setNewRate('');
    setNewMrp('');
    setNewCategory('');
    setNotes('');
  };

  const resolveMut = useMutation({
    mutationFn: async () => {
      if (!activeItem) throw new Error('No SKU selected.');
      if (mode === 'map') {
        if (!selectedProductId) throw new Error('Select a verified catalog product to map to.');
        return resolveUnresolvedSku({
          sourceSku: activeItem.sku,
          targetProductId: selectedProductId,
          notes: notes.trim() || undefined,
        });
      }
      if (!newSku.trim() || newSku.trim().toUpperCase().startsWith('SAP-UNMAPPED-')) {
        throw new Error('Enter a valid canonical SKU (cannot start with SAP-UNMAPPED-).');
      }
      if (!newName.trim()) {
        throw new Error('Enter a verified product name.');
      }
      return resolveUnresolvedSku({
        sourceSku: activeItem.sku,
        newProduct: {
          sku: newSku.trim(),
          name: newName.trim(),
          uom: newUom.trim() || 'DOZ',
          rate: newRate ? Number(newRate) : 0,
          mrp: newMrp ? Number(newMrp) : 0,
          category: newCategory.trim() || undefined,
        },
        notes: notes.trim() || undefined,
      });
    },
    onSuccess: (res) => {
      qc.invalidateQueries({ queryKey: QK.unresolvedSkusSummary });
      qc.invalidateQueries({ queryKey: QK.unmappedSkus });
      qc.invalidateQueries({ queryKey: QK.products });
      qc.invalidateQueries({ queryKey: QK.inventory });
      qc.invalidateQueries({ queryKey: QK.masterInventory });
      qc.invalidateQueries({ queryKey: QK.deliveries });
      qc.invalidateQueries({ queryKey: QK.picklists });
      qc.invalidateQueries({ queryKey: QK.workerTodayRouteAny });
      qc.invalidateQueries({ queryKey: QK.deliveryDetailAny });
      qc.invalidateQueries({ queryKey: QK.masterSapImports });
      qc.invalidateQueries({ queryKey: QK.masterExceptionsAny });

      const totalLinked =
        (res.updated_counts?.delivery_items || 0) +
        (res.updated_counts?.picklist_items || 0) +
        (res.updated_counts?.invoice_items || 0) +
        (res.updated_counts?.purchase_items || 0);

      toast.success(
        `Resolved ${activeItem?.sku} -> ${res.target_sku} (${totalLinked} line items updated cleanly)`
      );
      setActiveItem(null);
    },
    onError: (e: Error) => toast.error(e.message),
  });

  if (isLoading || unresolvedCount === 0) {
    return null;
  }

  return (
    <div className="rounded-xl border border-amber-300 dark:border-amber-800 bg-amber-50/60 dark:bg-amber-950/20 overflow-hidden shadow-xs">
      <button
        type="button"
        onClick={() => setCollapsed(!collapsed)}
        className="w-full px-4 py-3 flex items-center justify-between gap-3 text-left hover:bg-amber-100/50 dark:hover:bg-amber-900/20 transition-colors"
      >
        <div className="flex items-center gap-2.5">
          <div className="h-8 w-8 rounded-lg bg-amber-500/15 text-amber-700 dark:text-amber-300 flex items-center justify-center shrink-0">
            <AlertTriangle className="h-4 w-4" />
          </div>
          <div>
            <div className="flex items-center gap-2">
              <span className="text-sm font-bold text-amber-900 dark:text-amber-200">
                Unresolved Products
              </span>
              <span className="px-2 py-0.5 rounded-full text-[11px] font-bold bg-amber-600 text-white">
                {unresolvedCount} pending
              </span>
            </div>
            <p className="text-xs text-amber-800/80 dark:text-amber-300/80">
              Map imported SAP/bill SKUs to verified products or create canonical products. Verified invoice collections remain unblocked.
            </p>
          </div>
        </div>
        {collapsed ? (
          <ChevronDown className="h-4 w-4 text-amber-700 dark:text-amber-300 shrink-0" />
        ) : (
          <ChevronUp className="h-4 w-4 text-amber-700 dark:text-amber-300 shrink-0" />
        )}
      </button>

      {!collapsed && (
        <div className="p-3 pt-0 space-y-2.5">
          <div className="bg-white dark:bg-surface-800 border border-amber-200 dark:border-amber-800/60 rounded-xl divide-y divide-surface-100 dark:divide-surface-700">
            {unresolvedItems.map((item) => (
              <div
                key={item.sku}
                className="p-3 flex flex-col md:flex-row md:items-center justify-between gap-3"
              >
                <div className="space-y-1 min-w-0 flex-1">
                  <div className="flex items-center gap-2 flex-wrap">
                    <span className="font-mono text-xs font-bold px-2 py-0.5 rounded bg-amber-100 dark:bg-amber-950/60 text-amber-800 dark:text-amber-300">
                      {item.sku}
                    </span>
                    <span className="text-sm font-semibold text-surface-900 dark:text-white truncate">
                      {item.imported_product_name}
                    </span>
                    <span className="text-[10px] uppercase font-semibold px-1.5 py-0.5 rounded bg-surface-100 dark:bg-surface-700 text-surface-600 dark:text-surface-300">
                      {item.source_type}
                    </span>
                  </div>

                  <div className="flex flex-wrap items-center gap-3 text-[11px] text-surface-500 dark:text-surface-400">
                    <span className="inline-flex items-center gap-1">
                      <FileText className="h-3 w-3 text-blue-500" />
                      Invoices:{' '}
                      {item.affected_invoices.length > 0
                        ? item.affected_invoices.map((i) => i.invoice_number).join(', ')
                        : item.source_reference || 'None'}
                    </span>
                    <span className="inline-flex items-center gap-1">
                      <Truck className="h-3 w-3 text-emerald-500" />
                      Deliveries: {item.affected_deliveries.length} ({item.affected_delivery_items} items)
                    </span>
                    <span className="inline-flex items-center gap-1">
                      <MapPin className="h-3 w-3 text-purple-500" />
                      Routes:{' '}
                      {item.affected_routes.length > 0
                        ? item.affected_routes.map((r) => `${r.route_code || r.route_name} (${r.picklist_number})`).join(', ')
                        : '—'}
                    </span>
                  </div>
                </div>

                <div className="flex items-center gap-2 shrink-0">
                  <Button
                    size="sm"
                    variant="primary"
                    icon={<Link2 className="h-3.5 w-3.5" />}
                    onClick={() => openResolve(item, 'map')}
                  >
                    Map Product
                  </Button>
                  <Button
                    size="sm"
                    variant="outline"
                    icon={<PlusCircle className="h-3.5 w-3.5" />}
                    onClick={() => openResolve(item, 'create')}
                  >
                    Create & Resolve
                  </Button>
                </div>
              </div>
            ))}
          </div>
        </div>
      )}

      {activeItem && (
        <Modal
          open
          onClose={() => setActiveItem(null)}
          title={`Resolve Unresolved SKU: ${activeItem.sku}`}
          size="md"
        >
          <div className="space-y-4">
            <div className="p-3 rounded-lg bg-surface-50 dark:bg-surface-900/60 border border-surface-200 dark:border-surface-700 text-xs space-y-1">
              <div>
                <span className="text-surface-500">Imported Name: </span>
                <strong className="text-surface-900 dark:text-white">{activeItem.imported_product_name}</strong>
              </div>
              <div>
                <span className="text-surface-500">Imported SKU: </span>
                <span className="font-mono font-bold text-amber-700 dark:text-amber-300">{activeItem.sku}</span>
              </div>
            </div>

            <div className="grid grid-cols-2 gap-2">
              <button
                type="button"
                onClick={() => setMode('map')}
                className={`py-2 px-3 rounded-lg border text-xs font-semibold transition-all ${
                  mode === 'map'
                    ? 'border-primary-600 bg-primary-600 text-white'
                    : 'border-surface-200 dark:border-surface-700 text-surface-700 dark:text-surface-300'
                }`}
              >
                Map to Existing Product
              </button>
              <button
                type="button"
                onClick={() => setMode('create')}
                className={`py-2 px-3 rounded-lg border text-xs font-semibold transition-all ${
                  mode === 'create'
                    ? 'border-primary-600 bg-primary-600 text-white'
                    : 'border-surface-200 dark:border-surface-700 text-surface-700 dark:text-surface-300'
                }`}
              >
                Create New Verified Product
              </button>
            </div>

            {mode === 'map' ? (
              <div className="space-y-2.5">
                <div className="relative">
                  <Search className="absolute left-3 top-1/2 -translate-y-1/2 h-4 w-4 text-surface-400" />
                  <input
                    type="text"
                    placeholder="Search existing product by name, SKU, or category..."
                    value={productSearch}
                    onChange={(e) => setProductSearch(e.target.value)}
                    className="w-full h-9 pl-9 pr-3 text-xs border border-surface-300 dark:border-surface-600 rounded-lg bg-white dark:bg-surface-900 text-surface-900 dark:text-white"
                  />
                </div>
                <div className="max-h-52 overflow-y-auto border border-surface-200 dark:border-surface-700 rounded-lg divide-y divide-surface-100 dark:divide-surface-800">
                  {filteredProducts.length === 0 ? (
                    <div className="p-3 text-center text-xs text-surface-400">No matching verified products found.</div>
                  ) : (
                    filteredProducts.map((p) => (
                      <button
                        key={p.id}
                        type="button"
                        onClick={() => setSelectedProductId(p.id)}
                        className={`w-full p-2.5 text-left flex items-center justify-between text-xs transition-colors ${
                          selectedProductId === p.id
                            ? 'bg-primary-50 dark:bg-primary-950/50 text-primary-700 dark:text-primary-300 font-semibold'
                            : 'hover:bg-surface-50 dark:hover:bg-surface-800 text-surface-800 dark:text-surface-200'
                        }`}
                      >
                        <div className="min-w-0 pr-2">
                          <div className="truncate">{p.name}</div>
                          <div className="text-[10px] font-mono text-surface-400">{p.sku} • ₹{p.rate || p.mrp}</div>
                        </div>
                        {selectedProductId === p.id && <CheckCircle2 className="h-4 w-4 text-primary-600 shrink-0" />}
                      </button>
                    ))
                  )}
                </div>
              </div>
            ) : (
              <div className="space-y-2.5">
                <Input
                  label="Canonical SKU *"
                  placeholder="e.g. 52100450"
                  value={newSku}
                  onChange={(e) => setNewSku(e.target.value)}
                />
                <Input
                  label="Verified Product Name *"
                  placeholder="Product name"
                  value={newName}
                  onChange={(e) => setNewName(e.target.value)}
                />
                <div className="grid grid-cols-3 gap-2">
                  <Input label="UOM" value={newUom} onChange={(e) => setNewUom(e.target.value)} />
                  <Input label="Rate (₹)" type="number" min={0} value={newRate} onChange={(e) => setNewRate(e.target.value)} />
                  <Input label="MRP (₹)" type="number" min={0} value={newMrp} onChange={(e) => setNewMrp(e.target.value)} />
                </div>
                <Input label="Category (optional)" value={newCategory} onChange={(e) => setNewCategory(e.target.value)} />
              </div>
            )}

            <Input
              label="Audit Resolution Note (optional)"
              placeholder="Reason or SAP verification note"
              value={notes}
              onChange={(e) => setNotes(e.target.value)}
            />

            <div className="flex justify-end gap-2 pt-2 border-t border-surface-200 dark:border-surface-700">
              <Button variant="secondary" type="button" onClick={() => setActiveItem(null)}>
                Cancel
              </Button>
              <Button
                variant="primary"
                type="button"
                loading={resolveMut.isPending}
                onClick={() => resolveMut.mutate()}
              >
                {mode === 'map' ? 'Resolve & Map SKU' : 'Create & Resolve SKU'}
              </Button>
            </div>
          </div>
        </Modal>
      )}
    </div>
  );
}
