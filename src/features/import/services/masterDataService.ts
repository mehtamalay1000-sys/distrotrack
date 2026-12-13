import { supabase } from '@/lib/supabase';
import { mockStore } from '@/lib/mockStore';
import { normalizeCode } from '../parsers/helpers';
import type { ParsedPartyRow, ParsedProductRow } from '../parsers/salesExcelParser';
import type { Party, Product } from '@/lib/database.types';

export interface BulkUpsertResult {
  partiesCreated: number;
  partiesSkipped: number;
  productsCreated: number;
  productsSkipped: number;
  errors: string[];
}

export type ProgressCallback = (current: number, total: number, label: string) => void;

/**
 * Bulk-upsert parties and products into Supabase.
 * Uses existing upsert-by-code/sku logic to avoid duplicates.
 */
export async function bulkSeedMasterData(
  parties: ParsedPartyRow[],
  products: ParsedProductRow[],
  onProgress?: ProgressCallback
): Promise<BulkUpsertResult> {
  const result: BulkUpsertResult = {
    partiesCreated: 0,
    partiesSkipped: 0,
    productsCreated: 0,
    productsSkipped: 0,
    errors: [],
  };

  const total = parties.length + products.length;
  let current = 0;

  // ── Upsert Parties (Canonical SAP Code Matching) ───────────────

  // Preload existing parties once to match equivalent SAP codes (e.g. C000727813 <-> 727813)
  const existingByNormCode = new Map<string, string>();
  try {
    const { data: existingParties } = await supabase.from('parties').select('id, code');
    for (const ep of existingParties || []) {
      const norm = normalizeCode(ep.code);
      if (norm && !existingByNormCode.has(norm)) {
        existingByNormCode.set(norm, ep.id);
      }
    }
  } catch {
    // fallback to RPC/exact check below
  }

  for (const party of parties) {
    current++;
    onProgress?.(current, total, `Party: ${party.name}`);

    try {
      const normCode = normalizeCode(party.code);
      if (normCode && existingByNormCode.has(normCode)) {
        result.partiesSkipped++;
        continue;
      }

      const { data: rpcParty, error: rpcErr } = await supabase.rpc('find_or_create_party_by_sap_code', {
        p_code: party.code,
        p_name: party.name,
        p_route_id: null,
        p_city: party.city || null,
      });

      if (!rpcErr && rpcParty) {
        const resolved = rpcParty as Party;
        if (normCode) existingByNormCode.set(normCode, resolved.id);
        mockStore.saveParty(resolved);
        // Only count as created if its code matches the newly inserted party
        if (resolved.code.trim().toUpperCase() === party.code.trim().toUpperCase()) {
          result.partiesCreated++;
        } else {
          result.partiesSkipped++;
        }
        continue;
      }

      // Fallback if RPC is not available
      const { data: existing } = await supabase
        .from('parties')
        .select('id')
        .eq('code', party.code)
        .single();

      if (existing) {
        if (normCode) existingByNormCode.set(normCode, existing.id);
        result.partiesSkipped++;
        continue;
      }

      const { data, error } = await supabase
        .from('parties')
        .insert({
          code: party.code,
          name: party.name,
          city: party.city || null,
          outstanding_amount: 0,
          status: 'active',
        })
        .select()
        .single();

      if (error) {
        if (error.code === '23505') {
          result.partiesSkipped++;
        } else {
          result.errors.push(`Party ${party.code}: ${error.message}`);
        }
      } else if (data) {
        if (normCode) existingByNormCode.set(normCode, data.id);
        mockStore.saveParty(data as Party);
        result.partiesCreated++;
      }
    } catch (err) {
      result.errors.push(`Party ${party.code}: ${err instanceof Error ? err.message : 'Unknown error'}`);
    }
  }

  // ── Upsert Products ────────────────────────────────────────────

  for (const product of products) {
    current++;
    onProgress?.(current, total, `Product: ${product.name}`);

    try {
      // Check if product already exists by SKU
      const { data: existing } = await supabase
        .from('products')
        .select('id')
        .eq('sku', product.sku)
        .single();

      if (existing) {
        result.productsSkipped++;
        continue;
      }

      // Insert new product
      const { data, error } = await supabase
        .from('products')
        .insert({
          sku: product.sku,
          name: product.name,
          category: product.category || null,
          mrp: 0,
          rate: 0,
          unit: 'pcs',
          status: 'active',
        })
        .select()
        .single();

      if (error) {
        if (error.code === '23505') {
          result.productsSkipped++;
        } else {
          result.errors.push(`Product ${product.sku}: ${error.message}`);
          mockStore.saveProduct({
            sku: product.sku,
            name: product.name,
            category: product.category || undefined,
          });
          result.productsCreated++;
        }
      } else if (data) {
        mockStore.saveProduct(data as Product);
        result.productsCreated++;
      }
    } catch (err) {
      mockStore.saveProduct({
        sku: product.sku,
        name: product.name,
        category: product.category || undefined,
      });
      result.productsCreated++;
    }
  }

  return result;
}
