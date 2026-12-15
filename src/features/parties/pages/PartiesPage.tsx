import { useState, useMemo } from 'react';
import { useQuery, useMutation, useQueryClient } from '@tanstack/react-query';
import { toast } from 'sonner';
import { Plus, Search, MoreHorizontal, Edit2, Trash2, Building2, Phone, MapPin } from 'lucide-react';
import { PageHeader, Button, Input, Select, Modal, EmptyState, LoadingState, ErrorState, StatusBadge } from '@/shared/ui';
import { getParties, getPartiesOutstandingSummary, createParty, updateParty, deleteParty } from '../services/partyService';
import { getRoutes } from '@/features/routes/services/routeService';
import { normalizeCode } from '@/features/import/parsers/helpers';
import { formatCurrency } from '@/shared/utils/format';
import type { Party } from '@/lib/database.types';

export function PartiesPage() {
  const qc = useQueryClient();
  const [search, setSearch] = useState('');
  const [modalOpen, setModalOpen] = useState(false);
  const [editing, setEditing] = useState<Party | null>(null);
  const [menuOpen, setMenuOpen] = useState<string | null>(null);
  const [form, setForm] = useState({
    code: '', name: '', contact_person: '', phone: '', email: '', address: '', city: '', route_id: ''
  });

  const { data: parties = [], isLoading, error } = useQuery({ queryKey: ['parties'], queryFn: getParties });
  const { data: outstandingSummary = [] } = useQuery({
    queryKey: ['parties-outstanding-summary'],
    queryFn: getPartiesOutstandingSummary,
  });
  const { data: routes = [] } = useQuery({ queryKey: ['routes'], queryFn: getRoutes });

  const summaryMap = useMemo(() => {
    const map = new Map<string, (typeof outstandingSummary)[0]>();
    for (const row of outstandingSummary) {
      map.set(row.party_id, row);
    }
    return map;
  }, [outstandingSummary]);

  const consolidatedParties = useMemo(() => {
    const groups = new Map<
      string,
      {
        primary: Party;
        aliasCodes: string[];
        effectiveOutstanding: number;
        pendingUpi: number;
        pendingCheque: number;
        pendingCashApproval: number;
        hasIncompleteLedger: boolean;
      }
    >();

    for (const p of parties) {
      const normCode = normalizeCode(p.code);
      const normName = (p.name || '').trim().toUpperCase().replace(/[^A-Z0-9]+/g, '');
      const isUnknownName = !normName || normName === 'UNKNOWN' || normName === 'UNKNOWNCUSTOMER';
      const normKey = normCode && !isUnknownName ? `${normCode}::${normName}` : p.id;
      const sum = summaryMap.get(p.id);
      const effOut = sum ? Number(sum.effective_outstanding || 0) : Number(p.outstanding_amount || 0);
      const pUpi = sum ? Number(sum.pending_upi_amount || 0) : 0;
      const pChq = sum ? Number(sum.pending_cheque_amount || 0) : 0;
      const pCash = sum ? Number(sum.pending_cash_approval_amount || 0) : 0;
      const incomplete = sum ? Boolean(sum.has_incomplete_ledger) : false;

      const existing = groups.get(normKey);
      if (!existing) {
        groups.set(normKey, {
          primary: p,
          aliasCodes: [],
          effectiveOutstanding: effOut,
          pendingUpi: pUpi,
          pendingCheque: pChq,
          pendingCashApproval: pCash,
          hasIncompleteLedger: incomplete,
        });
      } else {
        // Prefer C000... code or assigned route as primary display record
        const pIsCanonical = /^C0*\d+$/i.test(p.code.trim());
        const existingIsCanonical = /^C0*\d+$/i.test(existing.primary.code.trim());
        if ((pIsCanonical && !existingIsCanonical) || (!existing.primary.route_id && p.route_id)) {
          existing.aliasCodes.push(existing.primary.code);
          existing.primary = p;
        } else if (p.code !== existing.primary.code) {
          existing.aliasCodes.push(p.code);
        }
        existing.effectiveOutstanding = Number((existing.effectiveOutstanding + effOut).toFixed(2));
        existing.pendingUpi = Number((existing.pendingUpi + pUpi).toFixed(2));
        existing.pendingCheque = Number((existing.pendingCheque + pChq).toFixed(2));
        existing.pendingCashApproval = Number((existing.pendingCashApproval + pCash).toFixed(2));
        existing.hasIncompleteLedger = existing.hasIncompleteLedger || incomplete;
      }
    }

    return Array.from(groups.values());
  }, [parties, summaryMap]);

  const createMut = useMutation({
    mutationFn: createParty,
    onSuccess: () => { qc.invalidateQueries({ queryKey: ['parties'] }); toast.success('Party added'); closeModal(); },
    onError: (e: Error) => toast.error(e.message),
  });
  const updateMut = useMutation({
    mutationFn: ({ id, data }: { id: string; data: Partial<Party> }) => updateParty(id, data),
    onSuccess: () => { qc.invalidateQueries({ queryKey: ['parties'] }); toast.success('Party updated'); closeModal(); },
    onError: (e: Error) => toast.error(e.message),
  });
  const deleteMut = useMutation({
    mutationFn: deleteParty,
    onSuccess: () => { qc.invalidateQueries({ queryKey: ['parties'] }); toast.success('Party deleted'); },
    onError: (e: Error) => toast.error(e.message),
  });

  const filtered = consolidatedParties.filter(({ primary: p, aliasCodes }) =>
    p.name.toLowerCase().includes(search.toLowerCase()) ||
    p.code.toLowerCase().includes(search.toLowerCase()) ||
    aliasCodes.some((c) => c.toLowerCase().includes(search.toLowerCase())) ||
    (p.city ?? '').toLowerCase().includes(search.toLowerCase())
  );

  function openCreate() {
    setEditing(null);
    setForm({ code: '', name: '', contact_person: '', phone: '', email: '', address: '', city: '', route_id: '' });
    setModalOpen(true);
  }
  function openEdit(p: Party) {
    setEditing(p);
    setForm({
      code: p.code, name: p.name, contact_person: p.contact_person ?? '',
      phone: p.phone ?? '', email: p.email ?? '', address: p.address ?? '',
      city: p.city ?? '', route_id: p.route_id ?? ''
    });
    setModalOpen(true);
    setMenuOpen(null);
  }
  function closeModal() { setModalOpen(false); setEditing(null); }

  function handleSubmit(e: React.FormEvent) {
    e.preventDefault();
    if (editing) {
      updateMut.mutate({ id: editing.id, data: { ...form, route_id: form.route_id || null } });
    } else {
      createMut.mutate({ ...form, route_id: form.route_id || undefined });
    }
  }

  if (isLoading) return <LoadingState />;
  if (error) return <ErrorState message={(error as Error).message} />;

  return (
    <div>
      <PageHeader title="Parties (Customers)" description="Manage wholesale customers, routes, and outstanding balances" actions={<Button icon={<Plus className="h-4 w-4" />} onClick={openCreate}>Add Party</Button>} />
      <div className="mb-4 w-full sm:max-w-xs">
        <div className="relative">
          <Search className="absolute left-3 top-1/2 -translate-y-1/2 h-4 w-4 text-surface-400" />
          <input type="text" placeholder="Search party code, name, city…" value={search} onChange={(e) => setSearch(e.target.value)} className="w-full h-9 pl-9 pr-3 text-sm border border-surface-300 dark:border-surface-600 rounded-lg bg-white dark:bg-surface-800 text-surface-900 dark:text-surface-100 placeholder:text-surface-400 focus:outline-none focus:ring-2 focus:ring-primary-500/40 focus:ring-offset-1 dark:focus:ring-offset-surface-900" />
        </div>
      </div>

      {filtered.length === 0 ? (
        <EmptyState icon={<Building2 className="h-10 w-10" />} title="No parties found" description={search ? 'Try a different search' : 'Add your first customer party'} action={!search ? <Button size="sm" onClick={openCreate}>Add Party</Button> : undefined} />
      ) : (
        <>
          {/* Mobile Cards */}
          <div className="md:hidden space-y-3">
            {filtered.map(({ primary: p, aliasCodes, effectiveOutstanding, pendingUpi, pendingCheque, pendingCashApproval, hasIncompleteLedger }) => (
              <div key={p.id} className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-xl p-3.5 space-y-2.5 shadow-2xs">
                <div className="flex items-start justify-between gap-2">
                  <div className="min-w-0 flex-1">
                    <div className="flex items-center gap-1.5 flex-wrap">
                      <span className="font-mono text-[11px] bg-surface-100 dark:bg-surface-700 text-surface-800 dark:text-surface-200 px-1.5 py-0.5 rounded font-medium">{p.code}</span>
                      {aliasCodes.length > 0 && (
                        <span className="text-[10px] font-mono px-1.5 py-0.5 rounded bg-blue-50 dark:bg-blue-950/50 text-blue-700 dark:text-blue-300">
                          Also: {aliasCodes.join(', ')}
                        </span>
                      )}
                      <StatusBadge status={p.status} />
                    </div>
                    <div className="font-semibold text-sm text-surface-900 dark:text-surface-100 mt-1 break-words">{p.name}</div>
                  </div>
                  <div className="text-right flex-shrink-0">
                    <div className={`text-base font-bold tabular-nums ${effectiveOutstanding > 0 ? 'text-amber-600 dark:text-amber-400' : 'text-surface-700 dark:text-surface-300'}`}>
                      {formatCurrency(effectiveOutstanding)}
                    </div>
                    <div className="text-[10px] text-surface-400">Outstanding</div>
                  </div>
                </div>

                <div className="flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-surface-600 dark:text-surface-400">
                  <span>{p.route ? `${p.route.name} (${p.route.code})` : 'Unassigned route'}</span>
                  {p.phone && <span className="flex items-center gap-1"><Phone className="h-3 w-3" /> {p.phone}</span>}
                  {p.city && <span className="flex items-center gap-1"><MapPin className="h-3 w-3" /> {p.city}</span>}
                </div>

                {(hasIncompleteLedger || pendingUpi > 0 || pendingCheque > 0 || pendingCashApproval > 0) && (
                  <div className="text-[11px] space-y-0.5 pt-1 border-t border-surface-100 dark:border-surface-700/70">
                    {hasIncompleteLedger && <div className="text-amber-600 dark:text-amber-400">Legacy ledger incomplete</div>}
                    {(pendingUpi > 0 || pendingCheque > 0 || pendingCashApproval > 0) && (
                      <div className="text-indigo-600 dark:text-indigo-400 font-medium">
                        {[
                          pendingCashApproval > 0 ? `Pending Cash: ${formatCurrency(pendingCashApproval)}` : '',
                          pendingUpi > 0 ? `Pending UPI: ${formatCurrency(pendingUpi)}` : '',
                          pendingCheque > 0 ? `Pending Chq: ${formatCurrency(pendingCheque)}` : '',
                        ].filter(Boolean).join(' • ')}
                      </div>
                    )}
                  </div>
                )}

                <div className="flex items-center justify-end gap-2 pt-2 border-t border-surface-100 dark:border-surface-700">
                  <Button size="sm" variant="outline" icon={<Edit2 className="h-3.5 w-3.5" />} onClick={() => openEdit(p)}>
                    Edit
                  </Button>
                  <Button size="sm" variant="danger" icon={<Trash2 className="h-3.5 w-3.5" />} onClick={() => deleteMut.mutate(p.id)}>
                    Delete
                  </Button>
                </div>
              </div>
            ))}
          </div>

          {/* Desktop / Tablet Table */}
          <div className="hidden md:block bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-xl overflow-x-auto">
            <table className="dt-table">
            <thead>
              <tr>
                <th>Code & Name</th>
                <th>Contact / City</th>
                <th>Route</th>
                <th>Outstanding</th>
                <th>Status</th>
                <th className="w-12" />
              </tr>
            </thead>
            <tbody>
              {filtered.map(({ primary: p, aliasCodes, effectiveOutstanding, pendingUpi, pendingCheque, pendingCashApproval, hasIncompleteLedger }) => (
                <tr key={p.id}>
                  <td>
                    <div className="flex items-center gap-2 flex-wrap">
                      <span className="font-mono text-xs bg-surface-100 dark:bg-surface-700 text-surface-800 dark:text-surface-200 px-1.5 py-0.5 rounded font-medium">{p.code}</span>
                      <span className="font-medium text-surface-900 dark:text-surface-100">{p.name}</span>
                      {aliasCodes.length > 0 && (
                        <span className="text-[10px] font-mono px-1.5 py-0.5 rounded bg-blue-50 dark:bg-blue-950/50 text-blue-700 dark:text-blue-300" title={`Consolidated SAP codes: ${[p.code, ...aliasCodes].join(', ')}`}>
                          Also: {aliasCodes.join(', ')}
                        </span>
                      )}
                    </div>
                  </td>
                  <td>
                    <div className="text-xs text-surface-600 dark:text-surface-400 space-y-0.5">
                      {p.contact_person && <div>{p.contact_person}</div>}
                      {p.phone && <div className="flex items-center gap-1"><Phone className="h-3 w-3" /> {p.phone}</div>}
                      {p.city && <div className="flex items-center gap-1 text-surface-400 dark:text-surface-500"><MapPin className="h-3 w-3" /> {p.city}</div>}
                      {!p.contact_person && !p.phone && !p.city && <span className="text-surface-400">—</span>}
                    </div>
                  </td>
                  <td>{p.route ? <span className="text-sm font-medium text-surface-700 dark:text-surface-300">{p.route.name} ({p.route.code})</span> : <span className="text-xs text-surface-400">Unassigned</span>}</td>
                  <td>
                    <div className="space-y-0.5">
                      <span className={`font-medium ${effectiveOutstanding > 0 ? 'text-amber-600 dark:text-amber-400 font-semibold' : 'text-surface-600 dark:text-surface-400'}`}>
                        {formatCurrency(effectiveOutstanding)}
                      </span>
                      {hasIncompleteLedger && (
                        <div className="text-[10px] text-amber-600/90 dark:text-amber-400/90">
                          Legacy ledger incomplete
                        </div>
                      )}
                      {(pendingUpi > 0 || pendingCheque > 0 || pendingCashApproval > 0) && (
                        <div className="text-[10px] text-indigo-600 dark:text-indigo-400 font-medium">
                          {[
                            pendingCashApproval > 0 ? `Pending Cash: ${formatCurrency(pendingCashApproval)}` : '',
                            pendingUpi > 0 ? `Pending UPI: ${formatCurrency(pendingUpi)}` : '',
                            pendingCheque > 0 ? `Pending Chq: ${formatCurrency(pendingCheque)}` : '',
                          ]
                            .filter(Boolean)
                            .join(' • ')}
                        </div>
                      )}
                    </div>
                  </td>
                  <td><StatusBadge status={p.status} /></td>
                  <td>
                    <div className="relative">
                      <button onClick={() => setMenuOpen(menuOpen === p.id ? null : p.id)} className="p-1 rounded hover:bg-surface-100 dark:hover:bg-surface-700 text-surface-400"><MoreHorizontal className="h-4 w-4" /></button>
                      {menuOpen === p.id && (
                        <div className="absolute right-0 top-full mt-1 w-36 bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-lg shadow-lg py-1 z-10">
                          <button onClick={() => openEdit(p)} className="w-full flex items-center gap-2 px-3 py-1.5 text-sm text-surface-700 dark:text-surface-300 hover:bg-surface-50 dark:hover:bg-surface-700"><Edit2 className="h-3.5 w-3.5" /> Edit</button>
                          <button onClick={() => { deleteMut.mutate(p.id); setMenuOpen(null); }} className="w-full flex items-center gap-2 px-3 py-1.5 text-sm text-danger-600 dark:text-danger-500 hover:bg-danger-50 dark:hover:bg-danger-950/40"><Trash2 className="h-3.5 w-3.5" /> Delete</button>
                        </div>
                      )}
                    </div>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
        </>
      )}

      <Modal open={modalOpen} onClose={closeModal} title={editing ? 'Edit Party' : 'Add Party'} footer={<><Button variant="secondary" onClick={closeModal}>Cancel</Button><Button loading={createMut.isPending || updateMut.isPending} onClick={() => (document.getElementById('party-form') as HTMLFormElement)?.requestSubmit()}>{editing ? 'Save' : 'Add Party'}</Button></>}>
        <form id="party-form" onSubmit={handleSubmit} className="space-y-3">
          <Input label="Customer Code" value={form.code} onChange={(e) => setForm({ ...form, code: e.target.value })} placeholder="e.g. CUST001" required />
          <Input label="Customer Name" value={form.name} onChange={(e) => setForm({ ...form, name: e.target.value })} required />
          <Input label="Contact Person" value={form.contact_person} onChange={(e) => setForm({ ...form, contact_person: e.target.value })} />
          <Input label="Phone" value={form.phone} onChange={(e) => setForm({ ...form, phone: e.target.value })} />
          <Input label="Email" type="email" value={form.email} onChange={(e) => setForm({ ...form, email: e.target.value })} />
          <Input label="Address" value={form.address} onChange={(e) => setForm({ ...form, address: e.target.value })} />
          <Input label="City" value={form.city} onChange={(e) => setForm({ ...form, city: e.target.value })} />
          <Select label="Route" value={form.route_id} onChange={(e) => setForm({ ...form, route_id: e.target.value })} placeholder="Select route (optional)" options={routes.filter(r => r.status === 'active').map(r => ({ value: r.id, label: `${r.name} (${r.code})` }))} />
        </form>
      </Modal>
    </div>
  );
}
