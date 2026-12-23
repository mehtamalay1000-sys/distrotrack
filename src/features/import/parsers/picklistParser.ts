import {
  extractPDFText, normalizeText, parseNumber, normalizeCode,
  isProductTableHeader, isTableEndMarker, validateProductRow,
  isNonProductLabel, isValidSKU, rebuildTableRows,
  type PDFTextItem,
} from './helpers';
import { getOfficialProductName } from '@/features/products/data/productMaster';
import { validateInvoiceTable } from './picklistValidation';
import type {
  ParsedPicklist, ParsedPicklistParty, ParsedPicklistItem,
  ParsedPicklistLoadItem, ParsedCancelledInvoice, PicklistValidation,
} from './types';

export interface ProductTableColumnAnchor {
  key: 'cs' | 'dz' | 'ea' | 'salesFree' | 'salesTotal' | 'retCs' | 'retDz' | 'retEa' | 'retFree' | 'netTotal';
  x: number;
}

/**
 * Detects SAP Picking List product-table column X coordinates from PDF header items.
 * Distinguishes Sales Qty columns (CS, DZ, EA/IP, Free EA/IP, Total EA/IP) from
 * Returns/Cancellation Qty columns and the rightmost Net Total EA/IP column.
 */
export function detectProductTableColumns(items: PDFTextItem[]): ProductTableColumnAnchor[] | null {
  if (!items || items.length === 0) return null;

  const mrpItem = items.find((it) => /^MRP$/i.test(it.text.trim()));
  if (!mrpItem) return null;

  const hdrTopY = mrpItem.y;
  const hdrItems = items
    .filter((it) => it.y >= hdrTopY - 26 && it.y <= hdrTopY + 8 && it.x > mrpItem.x + 10)
    .sort((a, b) => a.x - b.x);

  if (hdrItems.length === 0) return null;

  const returnsHdr = hdrItems.find((it) => /returns|cancellation/i.test(it.text));
  const netTotalTop = hdrItems.find(
    (it) => Math.abs(it.y - hdrTopY) <= 6 && /^total\s*ea/i.test(it.text.trim())
  );

  // Sub-header row sits below MRP row
  const subItems = hdrItems.filter((it) => it.y < hdrTopY - 6);
  const returnsStartX = returnsHdr ? returnsHdr.x - 12 : Number.POSITIVE_INFINITY;

  const anchors: ProductTableColumnAnchor[] = [];
  const salesSub = subItems.filter((it) => it.x < returnsStartX);
  const retSub = subItems.filter((it) => it.x >= returnsStartX && (!netTotalTop || it.x < netTotalTop.x - 12));

  for (const it of salesSub) {
    const t = it.text.trim();
    if (/^cs$/i.test(t)) anchors.push({ key: 'cs', x: it.x });
    else if (/^dz$/i.test(t)) anchors.push({ key: 'dz', x: it.x });
    else if (/^ea\/ip$/i.test(t)) anchors.push({ key: 'ea', x: it.x });
    else if (/^free/i.test(t)) anchors.push({ key: 'salesFree', x: it.x + (t.length <= 8 ? 4 : 0) });
    else if (/^total/i.test(t)) anchors.push({ key: 'salesTotal', x: it.x + 6 });
  }

  for (const it of retSub) {
    const t = it.text.trim();
    if (/^cs$/i.test(t)) anchors.push({ key: 'retCs', x: it.x });
    else if (/^dz$/i.test(t)) anchors.push({ key: 'retDz', x: it.x });
    else if (/^ea\/ip$/i.test(t)) anchors.push({ key: 'retEa', x: it.x });
    else if (/^free/i.test(t)) anchors.push({ key: 'retFree', x: it.x });
  }

  if (netTotalTop) {
    anchors.push({ key: 'netTotal', x: netTotalTop.x + 4 });
  } else {
    const rightmostTotal = [...subItems].reverse().find((it) => /^total/i.test(it.text.trim()));
    if (rightmostTotal && !anchors.some((a) => a.x === rightmostTotal.x + 6)) {
      anchors.push({ key: 'netTotal', x: rightmostTotal.x + 4 });
    }
  }

  return anchors.some((a) => a.key === 'salesFree' || a.key === 'salesTotal' || a.key === 'netTotal')
    ? anchors.sort((a, b) => a.x - b.x)
    : null;
}

/**
 * Parses the SAP Picking List product-table "Total:" footer using PDF column coordinates
 * so blank CS, DZ, EA/IP, Free, or Returns columns never shift values into wrong columns.
 */
export function parseProductTableFooterTotals(
  items: PDFTextItem[] | undefined,
  columns: ProductTableColumnAnchor[] | null,
  fallbackLine: string
): { freeQty: number | null; totalQty: number | null } {
  if (items && items.length > 0 && columns && columns.length > 0) {
    const totalLabels = items.filter((it) => /^total\s*:?$/i.test(it.text.trim()));
    // Pick the product-table Total: label (not an invoice-table "0 Total:" row)
    const totalLabel = totalLabels.find((lbl) => {
      const sameRow = items.filter((it) => Math.abs(it.y - lbl.y) <= 4);
      const hasZeroPrefix = sameRow.some((it) => it.x < lbl.x && it.text.trim() === '0');
      const hasDecimalCurrency = sameRow.some((it) => it.x > lbl.x && /\d+\.\d{2}/.test(it.text));
      return !hasZeroPrefix && !hasDecimalCurrency;
    });

    if (totalLabel) {
      const rowInts = items
        .filter(
          (it) =>
            Math.abs(it.y - totalLabel.y) <= 4 &&
            it.x > totalLabel.x &&
            /^\d+$/.test(it.text.trim())
        )
        .sort((a, b) => a.x - b.x);

      const mapped = new Map<ProductTableColumnAnchor['key'], number>();
      for (const tok of rowInts) {
        let bestCol: ProductTableColumnAnchor | null = null;
        let bestDist = Number.POSITIVE_INFINITY;
        for (const col of columns) {
          const dist = Math.abs(tok.x - col.x);
          if (dist < bestDist) {
            bestDist = dist;
            bestCol = col;
          }
        }
        if (bestCol && bestDist <= 22) {
          mapped.set(bestCol.key, parseInt(tok.text.trim(), 10));
        }
      }

      const hasSalesFreeCol = columns.some((c) => c.key === 'salesFree');
      const freeQty = hasSalesFreeCol ? (mapped.get('salesFree') ?? 0) : null;
      const totalQty = mapped.get('netTotal') ?? mapped.get('salesTotal') ?? null;
      if (totalQty !== null || freeQty !== null) {
        return { freeQty, totalQty };
      }
    }
  }

  // Legacy text-only fallback only when PDF coordinate items are unavailable
  const totNums = fallbackLine.replace(/^total\s*:/i, '').trim().match(/\d+/g)?.map((n) => parseInt(n, 10)) || [];
  if (totNums.length >= 6) {
    return { freeQty: totNums[3], totalQty: totNums[totNums.length - 1] };
  }
  if (totNums.length > 0) {
    return { freeQty: null, totalQty: totNums[totNums.length - 1] };
  }
  return { freeQty: null, totalQty: null };
}

/**
 * Parses Colgate SAP Picklist PDF across all pages.
 * Supports Pick List header metadata, aggregate product list (Page 1), and invoice reference table (Page 3).
 *
 * KEY FIX: Uses table-boundary detection to only parse genuine product rows from the
 * actual product table section. Rejects invoice metadata, tax rows, totals, headers,
 * customer info, and other non-product data via shared validation.
 */
export async function parsePicklist(file: File): Promise<ParsedPicklist> {
  const { pages, fullText, pageCount } = await extractPDFText(file);
  const warnings: string[] = [];

  let picklistNumber = '';
  let date = new Date().toISOString().split('T')[0];
  let routeCode = '';
  let routeName = '';
  let salesRep = '';
  let totalValueFromHeader = 0;
  let footerInvoiceCount: number | null = null;
  let billingDateFound = false;
  let printedLoadFreeQty: number | null = null;
  let printedLoadTotalQty: number | null = null;

  // 1. Scan headers across all pages for Pick List Number, Date, Route, SalesRep
  for (const page of pages) {
    for (const rawLine of page.lines) {
      const line = normalizeText(rawLine);

      // Pick List Number
      if (!picklistNumber) {
        const plMatch = line.match(/Pick\s*List\s*Number\s*:\s*([A-Z0-9_-]+)/i) ||
                        line.match(/(?:Picklist|Pick List|DOC)\s*[:.-]?\s*([A-Z0-9_-]{4,20})/i);
        if (plMatch) picklistNumber = plMatch[1].trim();
      }

      // Billing Date takes strict priority over print timestamp (Date/Time)
      const billingMatch = line.match(/Billing\s*Date\s*[:.-]?\s*(\d{2}[\./-]\d{2}[\./-]\d{4})/i);
      if (billingMatch) {
        const parts = billingMatch[1].split(/[\./-]/);
        if (parts.length === 3) {
          date = `${parts[2]}-${parts[1].padStart(2, '0')}-${parts[0].padStart(2, '0')}`;
          billingDateFound = true;
        }
      } else if (!billingDateFound) {
        const dateMatch = line.match(/(?:Date\/Time|Date)\s*[:.-]?\s*(\d{2}[\./-]\d{2}[\./-]\d{4})/i);
        if (dateMatch) {
          const parts = dateMatch[1].split(/[\./-]/);
          if (parts.length === 3) {
            date = `${parts[2]}-${parts[1].padStart(2, '0')}-${parts[0].padStart(2, '0')}`;
          }
        }
      }

      // Route
      if (!routeCode) {
        const rMatch = line.match(/Route\s*:\s*(.+)/i);
        if (rMatch) {
          const rawRoute = rMatch[1].trim();
          routeCode = rawRoute.replace(/\s+/g, '_').toUpperCase();
          routeName = rawRoute;
        }
      }

      // SalesRep
      if (!salesRep) {
        const srMatch = line.match(/SalesRep\s*:\s*([A-Za-z0-9 ]+)/i);
        if (srMatch) salesRep = srMatch[1].trim();
      }

      // Page 1 footer metrics: "No. of Invoices : 25 ... Total Value : 44,663.00 INR"
      const invCntMatch = line.match(/No\.?\s*of\s*Invoices\s*:\s*(\d+)/i);
      if (invCntMatch) footerInvoiceCount = parseInt(invCntMatch[1], 10);

      const valMatch = line.match(/Total\s*Value\s*:\s*([\d,]+\.\d{2})/i);
      if (valMatch) totalValueFromHeader = parseNumber(valMatch[1]);
    }
  }

  if (!picklistNumber) {
    picklistNumber = `W${Date.now().toString().slice(-7)}`;
    warnings.push('Picklist number not found in PDF header; generated fallback number.');
  }

  // 2. Extract Customer Parties & Invoices from the "List of invoice with reference" table.
  //    Runs as a function so it can be applied to (a) the legacy per-y line grouping and
  //    (b) rows reassembled from their Customer No. anchors (fixes wrapped party names).
  interface InvoiceTableResult {
    partyMap: Map<string, ParsedPicklistParty>;
    rowNets: number[];
    lastSrNo: number | null;
    printedTotals: number[];
    tableGrossAmount: number | null;
    tableSchemeAmount: number | null;
    tableTaxAmount: number | null;
    tableNetAmountBeforeRoundOff: number | null;
    cancelledInvoices: ParsedCancelledInvoice[];
    notes: string[];
  }

  const parseInvoiceTable = (sourcePages: { pageNumber: number; lines: string[] }[]): InvoiceTableResult => {
    const partyMap = new Map<string, ParsedPicklistParty>();
    let inInvoiceTable = false;
    const notes: string[] = [];
    const cancelledInvoices: ParsedCancelledInvoice[] = [];

    // Cross-check trackers (see picklistValidation.ts): every distinct invoice row, the highest Sr No,
    // and the "Total:" / "0 Total:" row(s) printed under the table.
    const rowNetByInvoice = new Map<string, number>();
    const partyFirstInvoice = new Map<string, string>();
    const printedTotals: number[] = [];
    let tableGrossAmount: number | null = null;
    let tableSchemeAmount: number | null = null;
    let tableTaxAmount: number | null = null;
    let tableNetAmountBeforeRoundOff: number | null = null;
    let lastSrNo: number | null = null;

      for (const page of sourcePages) {
      for (let lineIdx = 0; lineIdx < page.lines.length; lineIdx++) {
        const rawLine = page.lines[lineIdx];
        let line = normalizeText(rawLine);

        if (line.toLowerCase().includes('list of invoice with reference')) {
          inInvoiceTable = true;
          console.log(`[PICKLIST PARSER] Invoice reference table start detected on page ${page.pageNumber}`);
          continue;
        }

        if (inInvoiceTable) {
          // Printed "Total:" or "0 Total:" row under the invoice table.
          // Format: "0 Total: 44030.65 - 1490.70 0.00 2127.08 44667.03 0.00 0.00 44663.00"
          // The last number is Net Payable (44663.00); pre-rounding Net Amount (44667.03) is 3rd from end.
          if (/^(?:0\s+)?total\s*:/i.test(line)) {
            const cleaned = line
              .replace(/^(?:0\s+)?total\s*:/i, '')
              .replace(/-\s+(?=\d)/g, '-');
            const nums = cleaned.match(/-?[\d,]+(?:\.\d+)?/g);
            if (nums && nums.length > 0) {
              const parsedNums = nums.map((n) => parseNumber(n));
              printedTotals.push(parsedNums[parsedNums.length - 1]);
              if (parsedNums.length >= 6) {
                tableGrossAmount = parsedNums[0];
                tableSchemeAmount = parsedNums[1];
                tableTaxAmount = parsedNums[parsedNums.length - 5];
                tableNetAmountBeforeRoundOff = parsedNums[parsedNums.length - 4];
              }
            }
            continue;
          }

          // Table end check
          if (/^grand\s*total/i.test(line) || /^total\s*value/i.test(line) || /^pick\s*list\s*number/i.test(line)) {
            console.log(`[PICKLIST PARSER] Invoice reference table end detected on page ${page.pageNumber}: "${line}"`);
            inInvoiceTable = false;
            continue;
          }

          // Multiline customer row joiner:
          // If line starts with "SrNo S... C...", but invoice number & totals wrapped onto next line (e.g. wrapped "(WALZADE) A37A506295...")
          if (
            /^\d{1,3}\s+[A-Z0-9]{6,14}\s+[A-Z0-9]{6,14}/.test(line) &&
            !/[A-Z0-9]{6,15}\s+[\d\s.-]+$/.test(line) &&
            lineIdx + 1 < page.lines.length
          ) {
            const nextLine = normalizeText(page.lines[lineIdx + 1]);
            if (/[A-Z0-9]{6,15}\s+[\d\s.-]+$/.test(nextLine) || /^\(/.test(nextLine)) {
              line = `${line} ${nextLine}`;
              lineIdx++; // skip joined next line
            }
          }

          // Match invoice table row:
          // Pattern 1: SrNo + ShipTo (S...) + CustomerCode (C...) + Party Name + InvoiceNo [/ CancelRef] + numeric values...
          // e.g. "1 S000022228 C000727249 RAJESH KIRANA A37A506290 1542.85 -24.20 0.00 75.94 1594.59 0.00 0.00 1595.00"
          // or   "9 S000022228 C000727367 SANGAM KIRANA A37A513290/ A37AC00049 1347.95 -69.27 0.00 63.94 1343.00 0.00 -1342.62 0.38"
          let custCode = '';
          let custName = '';
          let invoiceNo = '';
          let cancellationRef = '';
          let netPayable = 0;
          let netBeforeCancel = 0;
          let cancelVal = 0;
          let srNo = 0;

          const invRowMatch = line.match(/^(\d{1,3})\s+([A-Z0-9]{6,14})\s+([A-Z0-9]{6,14})\s+(.+?)\s+([A-Z0-9]{6,15}(?:\s*\/\s*[A-Z0-9]{6,15})?)\s+([\d\s.-]+)$/);
          if (invRowMatch) {
            srNo = parseInt(invRowMatch[1], 10);
            custCode = normalizeCode(invRowMatch[3]);
            custName = invRowMatch[4].trim();
            const invParts = invRowMatch[5].split('/').map((s) => s.trim()).filter(Boolean);
            invoiceNo = invParts[0] || '';
            cancellationRef = invParts[1] || '';
            const numTokens = invRowMatch[6].trim().match(/-?[\d]+(?:\.[\d]+)?/g) || [];
            netPayable = numTokens.length > 0 ? parseNumber(numTokens[numTokens.length - 1]) : 0;
            if (numTokens.length >= 8) {
              netBeforeCancel = parseNumber(numTokens[4]);
              cancelVal = parseNumber(numTokens[6]);
            }
          } else {
            // Pattern 2: SrNo + [Optional SalesRep S...] + CustomerCode (C...) + Party Name + InvoiceNo [/ CancelRef] + numbers
            const invRowMatch2 = line.match(/^(\d{1,3})\s+(?:[A-Z0-9]{6,14}\s+)?([C][A-Z0-9]{6,12})\s+(.+?)\s+([A-Z0-9]{6,15}(?:\s*\/\s*[A-Z0-9]{6,15})?)\s+([\d\s.-]+)$/i);
            if (invRowMatch2) {
              srNo = parseInt(invRowMatch2[1], 10);
              custCode = normalizeCode(invRowMatch2[2]);
              custName = invRowMatch2[3].trim();
              const invParts = invRowMatch2[4].split('/').map((s) => s.trim()).filter(Boolean);
              invoiceNo = invParts[0] || '';
              cancellationRef = invParts[1] || '';
              const numTokens = invRowMatch2[5].trim().match(/-?[\d]+(?:\.[\d]+)?/g) || [];
              netPayable = numTokens.length > 0 ? parseNumber(numTokens[numTokens.length - 1]) : 0;
              if (numTokens.length >= 8) {
                netBeforeCancel = parseNumber(numTokens[4]);
                cancelVal = parseNumber(numTokens[6]);
              }
            }
          }

          // Clean any leading Customer Code that got stuck in custName
          if (/^[CS]\d{6,12}\s+/i.test(custName)) {
            const parts = custName.split(/\s+/);
            const realCode = normalizeCode(parts[0]);
            const realName = parts.slice(1).join(' ').trim();
            if (realName) {
              custCode = realCode;
              custName = realName;
            }
          }

          // Ensure party is recorded with canonical party name (never a customer code)
          if (custCode && custName && !custName.toLowerCase().includes('total') && !/^[CS]0*\d+$/i.test(custName)) {
            if (invoiceNo) rowNetByInvoice.set(invoiceNo.toUpperCase(), netPayable);
            if (srNo > 0) lastSrNo = Math.max(lastSrNo ?? 0, srNo);

            const hasCancellation = Boolean(cancellationRef) || cancelVal < -0.01;
            const netMatchesCancelMath =
              netBeforeCancel > 1.0 &&
              cancelVal < -0.01 &&
              Math.abs(netBeforeCancel + cancelVal - netPayable) <= 0.05;
            const isBoundedRoundingResidual =
              Math.abs(netPayable) <= 1.0 &&
              netMatchesCancelMath;

            let cancellationType: 'full' | 'partial' = 'partial';
            let isAmbiguousCancellation = false;
            if (hasCancellation) {
              if (Boolean(cancellationRef) && isBoundedRoundingResidual) {
                cancellationType = 'full';
              } else if (Math.abs(netPayable) <= 1.0) {
                isAmbiguousCancellation = true;
                notes.push(
                  `Ambiguous cancellation on ${invoiceNo || custCode}: residual ₹${netPayable.toFixed(2)} lacks complete SAP cancellation evidence (ref="${cancellationRef || 'none'}", net=${netBeforeCancel.toFixed(2)}, cancel=${cancelVal.toFixed(2)}).`
                );
              } else {
                cancellationType = 'partial';
              }
            }

            if (hasCancellation && invoiceNo && !isAmbiguousCancellation) {
              if (!cancelledInvoices.some((c) => c.invoiceNumber.toUpperCase() === invoiceNo.toUpperCase())) {
                cancelledInvoices.push({
                  partyCode: custCode,
                  partyName: custName,
                  invoiceNumber: invoiceNo.toUpperCase(),
                  cancellationRef: cancellationRef.toUpperCase(),
                  originalAmount: netBeforeCancel || Math.round((netPayable - cancelVal) * 100) / 100,
                  cancellationAmount: cancelVal,
                  netPayable,
                  cancellationType,
                });
              }
            }

            if (!partyMap.has(custCode)) {
              partyFirstInvoice.set(custCode, invoiceNo.toUpperCase());
              partyMap.set(custCode, {
                partyCode: custCode,
                partyName: custName,
                items: [],
                totalAmount: netPayable,
                invoiceNumber: invoiceNo.toUpperCase(),
                isCancelled: hasCancellation && !isAmbiguousCancellation && cancellationType === 'full',
                cancellationRef: cancellationRef ? cancellationRef.toUpperCase() : undefined,
                originalAmount: hasCancellation ? (netBeforeCancel || undefined) : undefined,
                cancellationAmount: hasCancellation ? cancelVal : undefined,
              });
              console.log(`[PICKLIST PARSER] Extracted Party: ${custCode} - "${custName}" (Invoice ${invoiceNo}${cancellationRef ? '/' + cancellationRef : ''}, Net ₹${netPayable})`);
            } else {
              const party = partyMap.get(custCode)!;
              if (invoiceNo && invoiceNo.toUpperCase() !== partyFirstInvoice.get(custCode)) {
                notes.push(
                  `Customer ${custCode} (${custName}) appears on more than one invoice; the party total keeps only the last invoice amount (\u20B9${netPayable}).`
                );
              }
              if (netPayable > 0) party.totalAmount = netPayable;
              if (custName && (!party.partyName || /^[CS]0*\d+$/i.test(party.partyName))) {
                party.partyName = custName;
              }
            }
          }
        }
      }
    }

    return {
      partyMap,
      rowNets: Array.from(rowNetByInvoice.values()),
      lastSrNo,
      printedTotals,
      tableGrossAmount,
      tableSchemeAmount,
      tableTaxAmount,
      tableNetAmountBeforeRoundOff,
      cancelledInvoices,
      notes,
    };
  };

  // Pass 1: legacy grouping (unchanged behaviour for single-line rows)
  const rank = (v: PicklistValidation) => (v.status === 'verified' ? 2 : v.status === 'unverified' ? 1 : 0);
  let invoiceTable = parseInvoiceTable(pages);
  let validation = validateInvoiceTable({
    rowNets: invoiceTable.rowNets,
    lastSrNo: invoiceTable.lastSrNo,
    printedTotals: invoiceTable.printedTotals,
    footerTotalValue: totalValueFromHeader > 0 ? totalValueFromHeader : null,
    expectedInvoiceCount: footerInvoiceCount,
  });

  // Pass 2: table-aware reassembly. Kept only if it validates at least as well as pass 1
  // (on a tie it wins, because it keeps wrapped party names whole, e.g. "SAPTSHRUNGI GENERAL STORES").
  try {
    const rebuiltPages = pages.map(pg => ({ pageNumber: pg.pageNumber, lines: rebuildTableRows(pg) }));
    const rebuiltTable = parseInvoiceTable(rebuiltPages);
    const rebuiltValidation = validateInvoiceTable({
      rowNets: rebuiltTable.rowNets,
      lastSrNo: rebuiltTable.lastSrNo,
      printedTotals: rebuiltTable.printedTotals,
      footerTotalValue: totalValueFromHeader > 0 ? totalValueFromHeader : null,
      expectedInvoiceCount: footerInvoiceCount,
    });
    if (rank(rebuiltValidation) >= rank(validation) && rebuiltTable.partyMap.size >= invoiceTable.partyMap.size) {
      if (rebuiltTable.partyMap.size !== invoiceTable.partyMap.size || rank(rebuiltValidation) > rank(validation)) {
        warnings.push(
          `Invoice table was reassembled row-by-row (${invoiceTable.partyMap.size} -> ${rebuiltTable.partyMap.size} parties) because the standard text grouping split wrapped rows.`
        );
      }
      invoiceTable = rebuiltTable;
      validation = rebuiltValidation;
    }
  } catch (err) {
    console.warn('[PICKLIST PARSER] Table-aware row reassembly failed; using standard grouping.', err);
  }

  const partyMap = invoiceTable.partyMap;
  warnings.push(...invoiceTable.notes);

  // 3. Extract aggregate Product Picking List with table-boundary detection
  const allItems: ParsedPicklistItem[] = [];
  const rejectedRows: string[] = [];

  console.log('[PICKLIST PARSER] === STARTING PRODUCT TABLE EXTRACTION ===');

  let inInvoiceSection = false;
  let lastProductColumns: ProductTableColumnAnchor[] | null = null;

  for (const page of pages) {
    if (inInvoiceSection) break;
    let inProductTable = false;
    let tableHeaderFound = false;
    const pageProductColumns = detectProductTableColumns(page.items || []);
    if (pageProductColumns) {
      lastProductColumns = pageProductColumns;
    }

    console.log(`[PICKLIST PARSER] --- Scanning Page ${page.pageNumber} (${page.lines.length} lines) ---`);

    for (let lineIdx = 0; lineIdx < page.lines.length; lineIdx++) {
      const rawLine = page.lines[lineIdx];
      const line = normalizeText(rawLine);

      if (/list\s*of\s*invoice/i.test(line)) {
        inInvoiceSection = true;
        inProductTable = false;
        break;
      }

      // Check for product load table "Total:" footer row BEFORE checking table end marker,
      // including on footer-only continuation pages where no product rows appear on that page.
      // Uses PDF column X-coordinates so blank CS/DZ/EA/IP/Free/Returns columns never shift totals.
      if (/^total\s*:/i.test(line) && (inProductTable || pageProductColumns !== null || lastProductColumns !== null)) {
        const footerTotals = parseProductTableFooterTotals(
          page.items,
          pageProductColumns || lastProductColumns,
          line
        );
        if (footerTotals.freeQty !== null) {
          printedLoadFreeQty = footerTotals.freeQty;
        }
        if (footerTotals.totalQty !== null) {
          printedLoadTotalQty = footerTotals.totalQty;
        }
        inProductTable = false;
        continue;
      }

      // Detect product table header
      if (!inProductTable) {
        // Look for the table header row containing column names like
        // "Sr.No Material Description MRP ..." or split "Product Code Product Description MRP ..."
        if (isProductTableHeader(line)) {
          inProductTable = true;
          tableHeaderFound = true;
          console.log(`[PICKLIST PARSER] Found table header at page ${page.pageNumber}, line ${lineIdx + 1}: "${line}"`);
          continue;
        }

        // Alternative: detect ANY numbered product row (1, 48, 95, ...) with a valid SKU & MRP float
        // so multi-page product tables (Page 2, 3, 4+) are parsed dynamically even when headers wrap.
        const anyNumberedRowMatch = line.match(/^(\d{1,4})\s+([A-Z0-9][A-Z0-9-]{4,14})\s+(.+)$/i);
        if (anyNumberedRowMatch && parseInt(anyNumberedRowMatch[1], 10) > 0 && isValidSKU(anyNumberedRowMatch[2])) {
          const hasNumericValues = /\d+\.\d{2}/.test(anyNumberedRowMatch[3]);
          if (hasNumericValues && !isNonProductLabel(line)) {
            inProductTable = true;
            console.log(`[PICKLIST PARSER] Inferred table start at page ${page.pageNumber}, line ${lineIdx + 1} (row ${anyNumberedRowMatch[1]}): "${line}"`);
            // Don't continue; process this line as a product row below
          }
        }

        if (!inProductTable) continue;
      }

      // Check for table end markers
      if (isTableEndMarker(line)) {
        console.log(`[PICKLIST PARSER] Table end marker at page ${page.pageNumber}, line ${lineIdx + 1}: "${line}"`);
        inProductTable = false;
        continue;
      }

      // Skip blank lines within the table
      if (!line.trim()) continue;

      // Skip lines that are clearly non-product content within the table region
      if (isNonProductLabel(line)) {
        console.log(`[PICKLIST PARSER] Skipping non-product label: "${line}"`);
        continue;
      }

      // Skip lines that look like continuation of invoice reference table headers
      if (/list\s*of\s*invoice/i.test(line)) {
        inProductTable = false;
        continue;
      }

      // Skip page header repetitions (e.g. "Page 2", company name, date)
      if (/^page\s+\d/i.test(line) || /^colgate/i.test(line)) {
        continue;
      }

      // === Parse Product Row ===
      // SAP Picklist product rows typically follow this structure:
      // SrNo  MaterialCode  Description  MRP  [packaging cols]  [qty cols...]  TotalQty
      //
      // Examples from code comments:
      // "1 1600908 Col ActSalt Tpst200 150.00 - - 6 - 6 - - - - 6"
      // "9 61002494 SupFlex Char 10+2 M 220.00 - - 1 - 1 - - - - 1"
      // "41 IN00991A CMF Red 150g - 8 doz case 144.00 - 2 9 - 33 - - - - 33"

      // Strategy: Match serial number + SKU code first, then extract remaining fields.
      // The product description can contain spaces, numbers, special chars — so we use
      // column-based parsing rather than one giant regex.

      // Strategy: Match numbered rows (SrNo + SKU + rest) AND blank-SrNo continuation product rows
      // (e.g., repeated SKU with a different MRP batch where SAP leaves Sr.No. blank:
      //  "IN00991A CMF Red 150g - 8 doz case 150.00 - - 11 - 11 - - - - 11").
      const numberedMatch = line.match(/^(\d{1,3})\s+([A-Z0-9][A-Z0-9-]{4,11})\s+(.+)$/i);
      const blankSrMatch = !numberedMatch ? line.match(/^([A-Z0-9][A-Z0-9-]{4,11})\s+(.+)$/i) : null;

      const parsedSrNo = numberedMatch ? parseInt(numberedMatch[1], 10) : null;
      const candidateSku = numberedMatch ? numberedMatch[2].trim() : (blankSrMatch ? blankSrMatch[1].trim() : '');
      const candidateRest = numberedMatch ? numberedMatch[3].trim() : (blankSrMatch ? blankSrMatch[2].trim() : '');

      if ((numberedMatch && parsedSrNo !== null && parsedSrNo > 0 && isValidSKU(candidateSku)) || (blankSrMatch && isValidSKU(candidateSku))) {
        const sku = candidateSku;
        const rest = candidateRest;

        // Parse Description + MRP + [qty cols] + TotalQty.
        // Handle wrapped descriptions where MRP starts immediately after SKU (description fell onto next line):
        // e.g. line:     "25 61060447 390.00 - - 1 - 1 - - - - 1"
        //      nextLine: "6 Sensitive + 2 SS Charcoal ( ROI)"
        const leadingMrpOnly = rest.match(/^(\d+(?:\.\d{2}))\s+(.*)$/);
        const mrpSplit = leadingMrpOnly ? null : rest.match(/^(.+?)\s+(\d+(?:\.\d{2}))\s+(.*)$/);

        let productName = '';
        let mrp = 0;
        let totalQty = 0;
        let freeQty = 0;
        let category: string | undefined;
        let trailingParts = '';

        if (leadingMrpOnly) {
          mrp = parseNumber(leadingMrpOnly[1]);
          trailingParts = leadingMrpOnly[2].trim();
          if (lineIdx + 1 < page.lines.length) {
            const candidateNext = normalizeText(page.lines[lineIdx + 1]);
            const nextSkuMatch =
              candidateNext.match(/^(\d{1,3})\s+([A-Z0-9][A-Z0-9-]{4,11})\s+/i) ||
              candidateNext.match(/^([A-Z0-9][A-Z0-9-]{4,11})\s+.*\d+\.\d{2}/i);
            const nextSkuCandidate = nextSkuMatch ? nextSkuMatch[nextSkuMatch.length - 1] : '';
            const looksLikeNewRow =
              (!!nextSkuMatch && isValidSKU(nextSkuCandidate)) ||
              /^total\s*:/i.test(candidateNext) ||
              isTableEndMarker(candidateNext) ||
              isNonProductLabel(candidateNext);
            if (!looksLikeNewRow && candidateNext.length >= 3) {
              productName = candidateNext;
              lineIdx++;
            }
          }
        } else if (mrpSplit) {
          productName = mrpSplit[1].trim();
          mrp = parseNumber(mrpSplit[2]);
          trailingParts = mrpSplit[3].trim();
        } else {
          const fallbackMatch = rest.match(/^(.+?)\s+([\d-]+(?:\s+[\d-]+)*)$/);
          if (fallbackMatch) {
            productName = fallbackMatch[1].trim();
            const numbers = fallbackMatch[2].match(/\d+/g);
            if (numbers && numbers.length > 0) {
              totalQty = parseInt(numbers[numbers.length - 1], 10);
            }
          } else {
            productName = rest;
          }
        }

        if (trailingParts) {
          // Tokenize Sales Qty (CS DZ EA/IP Free TotalEA) + Returns/Net (CS DZ EA/IP Free TotalEA)
          const tokens = trailingParts.split(/\s+/).filter(Boolean);
          const numbers = trailingParts.match(/\d+/g);
          if (numbers && numbers.length > 0) {
            totalQty = parseInt(numbers[numbers.length - 1], 10);
          }
          // Column 4 of Sales Qty (index 3) is Free EA/IP when all 5 Sales Qty columns are present
          if (tokens.length >= 5 && /^\d+$/.test(tokens[3])) {
            freeQty = parseInt(tokens[3], 10);
          }
        }

        // Check if product name contains a category prefix like "10120:Toothpaste"
        const categoryInName = productName.match(/(\d{4,6}:\S+)\s*/);
        if (categoryInName) {
          category = categoryInName[1];
          productName = productName.replace(categoryInName[0], '').trim();
        }

        // Validate the parsed product row
        const validationError = validateProductRow({
          sku,
          productName,
          mrp,
          rate: mrp, // picklist uses MRP as rate
          quantity: totalQty,
          freeQuantity: freeQty,
          amount: mrp * Math.max(0, totalQty - freeQty),
        });

        if (validationError) {
          console.log(`[PICKLIST PARSER] REJECTED ROW: "${line}"`);
          console.log(`[PICKLIST PARSER]   Reason: ${validationError}`);
          rejectedRows.push(`${line} → ${validationError}`);
          continue;
        }

        // Check for exact duplicate item (same raw text line AND same MRP appearing on pagination reprint).
        // Preserve repeated SKU lines with different MRP batches (e.g. IN00991A @ 144 and @ 150).
        const existingItem = allItems.find(
          i => i.sku === sku && i.rawText === line && Math.abs((i.rate || 0) - mrp) < 0.01
        );
        if (existingItem) {
          console.log(`[PICKLIST PARSER] Skipping exact raw-text duplicate: ${sku} (pagination reprint)`);
          continue;
        }

        const resolvedProductName = getOfficialProductName(sku, productName);

        const item: ParsedPicklistItem = {
          partyCode: 'AGGREGATE',
          partyName: 'Picking List Overall',
          sku,
          productName: resolvedProductName,
          category,
          quantity: totalQty,
          freeQuantity: freeQty,
          rate: mrp,
          amount: mrp * Math.max(0, totalQty - freeQty),
          rawText: line,
        };
        allItems.push(item);

        console.log(`[PICKLIST PARSER] RAW ROW: "${line}"`);
        console.log(`[PICKLIST PARSER] PARSED:`);
        console.log(`[PICKLIST PARSER]   SKU: ${sku}`);
        console.log(`[PICKLIST PARSER]   PRODUCT NAME: ${productName}`);
        console.log(`[PICKLIST PARSER]   CATEGORY: ${category || '(none)'}`);
        console.log(`[PICKLIST PARSER]   MRP: ${mrp}`);
        console.log(`[PICKLIST PARSER]   QUANTITY: ${totalQty}`);
        console.log(`[PICKLIST PARSER]   AMOUNT: ${mrp * totalQty}`);
      }
    }

    // If no explicit table header was found on this page but we're in a continuation,
    // the table state resets per page — products on continuation pages are detected
    // by the "first numbered row" heuristic above
    if (!tableHeaderFound && allItems.length === 0) {
      console.log(`[PICKLIST PARSER] No product table header found on page ${page.pageNumber}`);
    }
  }

  console.log(`[PICKLIST PARSER] === RAW PRODUCT TABLE TEXT ===`);
  allItems.forEach(item => {
    console.log(`[PICKLIST PARSER]   ${item.rawText}`);
  });
  console.log(`[PICKLIST PARSER] TOTAL VALID PRODUCTS: ${allItems.length}`);
  if (rejectedRows.length > 0) {
    console.log(`[PICKLIST PARSER] TOTAL REJECTED ROWS: ${rejectedRows.length}`);
    rejectedRows.forEach(r => console.log(`[PICKLIST PARSER]   REJECTED: ${r}`));
  }

  if (allItems.length === 0) {
    warnings.push('No valid product rows found in the picklist product table. Check the PDF structure and console debug output.');
  }

  const parties = Array.from(partyMap.values());
  // Never substitute totalValueFromHeader blindly over parsed invoice rows;
  // use parsed rows sum (and report any discrepancy via validation).
  const calculatedTotal =
    parties.length > 0
      ? Math.round(parties.reduce((sum, p) => sum + p.totalAmount, 0) * 100) / 100
      : totalValueFromHeader;

  // Stage 4B: Preserve aggregate physical load data across all product pages (Commercial + Free EA/IP)
  const loadMap = new Map<string, { quantity: number; freeQuantity: number; mrp?: number }>();
  let totalPhysicalQty = 0;
  let totalFreeQty = 0;
  for (const item of allItems) {
    if (item.sku && (item.quantity > 0 || (item.freeQuantity || 0) > 0)) {
      totalPhysicalQty += item.quantity;
      totalFreeQty += item.freeQuantity || 0;
      const cur = loadMap.get(item.sku) || { quantity: 0, freeQuantity: 0, mrp: item.rate };
      cur.quantity += item.quantity;
      cur.freeQuantity += item.freeQuantity || 0;
      loadMap.set(item.sku, cur);
    }
  }
  const loadItems: ParsedPicklistLoadItem[] = Array.from(loadMap.entries()).map(([sku, v]) => ({
    sku,
    quantity: v.quantity,
    freeQuantity: v.freeQuantity,
    mrp: v.mrp,
  }));

  // Reconcile parsed physical & free quantities against SAP's printed picking-list grand total
  validation = validateInvoiceTable({
    rowNets: invoiceTable.rowNets,
    lastSrNo: invoiceTable.lastSrNo,
    printedTotals: invoiceTable.printedTotals,
    footerTotalValue: totalValueFromHeader > 0 ? totalValueFromHeader : null,
    expectedInvoiceCount: footerInvoiceCount,
    parsedPhysicalQty: totalPhysicalQty,
    printedLoadTotalQty,
    parsedFreeQty: totalFreeQty,
    printedLoadFreeQty,
  });

  const ambiguousCancelIssues = invoiceTable.notes.filter((n) => n.startsWith('Ambiguous cancellation'));
  if (ambiguousCancelIssues.length > 0) {
    validation = {
      ...validation,
      status: 'mismatch',
      issues: [...validation.issues, ...ambiguousCancelIssues],
    };
  }

  validation.issues.forEach(issue => warnings.push(`Invoice table check: ${issue}`));
  console.log(`[PICKLIST PARSER] Invoice table check: ${validation.status} (${validation.rowCount} rows, parsed \u20B9${validation.parsedTotal}, printed ${validation.printedTotal ?? 'n/a'}, qty ${totalPhysicalQty}/${printedLoadTotalQty ?? 'n/a'})`);

  const round2 = (n: number) => Math.round(n * 100) / 100;
  const fullCancelled = invoiceTable.cancelledInvoices.filter((c) => c.cancellationType === 'full');
  const cancelledOriginalTotal = round2(fullCancelled.reduce((s, c) => s + c.originalAmount, 0));
  const cancelledAdjustmentTotal = round2(fullCancelled.reduce((s, c) => s + c.cancellationAmount, 0));
  const cancelledResidualTotal = round2(fullCancelled.reduce((s, c) => s + c.netPayable, 0));
  const activeTotal = round2(calculatedTotal - cancelledResidualTotal);

  return {
    picklistNumber,
    date,
    routeCode: routeCode || 'SANGAMNER_6',
    routeName: routeName || 'SANGAMNER 6',
    parties: parties.length > 0 ? parties : [
      {
        partyCode: 'P001',
        partyName: 'Route Customer Workload',
        items: allItems.map((it) => ({
          ...it,
          quantity: Math.max(0, it.quantity - (it.freeQuantity || 0)),
        })),
        totalAmount: activeTotal,
      }
    ],
    items: allItems,
    loadItems,
    totalAmount: activeTotal,
    totalItems: allItems.length,
    pageCount,
    rawText: fullText,
    warnings,
    validation: {
      ...validation,
      checks: {
        ...validation.checks,
        parsedMatchesTableTotal: validation.checks?.parsedMatchesTableTotal ?? null,
        parsedMatchesFooterTotal: validation.checks?.parsedMatchesFooterTotal ?? null,
        tableMatchesFooterTotal: validation.checks?.tableMatchesFooterTotal ?? null,
        invoiceCountMatchesFooter: validation.checks?.invoiceCountMatchesFooter ?? null,
        parsedMatchesBillsTotal: validation.checks?.parsedMatchesBillsTotal ?? null,
        billsCountMatchesPicklist: validation.checks?.billsCountMatchesPicklist ?? null,
        cancelledCount: fullCancelled.length,
        cancelledResidualTotal,
        activeTotal,
      },
    },
    footerTotalValue: totalValueFromHeader > 0 ? totalValueFromHeader : null,
    footerInvoiceCount,
    tableGrossAmount: invoiceTable.tableGrossAmount,
    tableSchemeAmount: invoiceTable.tableSchemeAmount,
    tableTaxAmount: invoiceTable.tableTaxAmount,
    tableNetAmountBeforeRoundOff: invoiceTable.tableNetAmountBeforeRoundOff,
    printedLoadFreeQty,
    printedLoadTotalQty,
    totalPhysicalQty,
    totalFreeQty,
    totalCommercialQty: Math.max(0, totalPhysicalQty - totalFreeQty),
    uniqueSkuCount: loadMap.size,
    cancelledInvoices: invoiceTable.cancelledInvoices,
    totalInvoiceReferences: validation.rowCount,
    activeInvoiceCount: Math.max(0, validation.rowCount - fullCancelled.length),
    cancelledInvoiceCount: fullCancelled.length,
    cancelledOriginalTotal,
    cancelledAdjustmentTotal,
    cancelledResidualTotal,
  };
}
