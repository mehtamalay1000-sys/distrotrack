import {
  extractPDFText, normalizeText, parseNumber, normalizeCode,
  isProductTableHeader, isTableEndMarker, validateProductRow,
  isNonProductLabel, isValidSKU,
} from './helpers';
import { getOfficialProductName } from '@/features/products/data/productMaster';
import { resolveCanonicalProductIdentity } from '@/features/products/services/skuResolutionService';
import { getLocalDateString } from '@/shared/utils/format';
import type { ParsedBillsResult, ParsedInvoice, ParsedInvoiceItem } from './types';

/**
 * Parses multi-page SAP Bills PDF (TAX Invoices).
 * Accurately detects invoice boundaries across multi-page invoices using Invoice No. and Ret. Code.
 *
 * KEY FIX: Accurately parses Free Quantity from Qty columns before Gross Value float.
 * Prevents trailing line integers (Total EA/IP) from being erroneously misidentified as Free Qty.
 */
export async function parseBills(file: File): Promise<ParsedBillsResult> {
  const { pages, pageCount } = await extractPDFText(file);
  const warnings: string[] = [];
  const invoices: ParsedInvoice[] = [];

  let currentInvoice: ParsedInvoice | null = null;
  let inItemTable = false;

  console.log('[BILLS PARSER] === STARTING INVOICE PARSING ===');

  for (const page of pages) {
    console.log(`[BILLS PARSER] --- Scanning Page ${page.pageNumber} (${page.lines.length} lines) ---`);

    // Pre-extract page metadata so Bill To (which appears before Invoice No) is never lost
    let pageInvNo = '';
    let pageBillTo = '';
    let pageRetCode = '';
    let pageInvDate = '';
    let pageRoute = '';
    let pageSalesRep = '';

    for (let i = 0; i < page.lines.length; i++) {
      const l = normalizeText(page.lines[i]);
      const invM = l.match(/(?:Invoice\s*No\.?|Doc\s*No\.?)\s*[:.-]?\s*([A-Z0-9_-]{5,25})/i);
      if (invM && !pageInvNo) pageInvNo = invM[1].trim();

      const retM = l.match(/Ret\.?\s*Code\s*:?\s*([A-Z0-9]+)/i);
      if (retM && !pageRetCode) pageRetCode = normalizeCode(retM[1]);

      const dateM = l.match(/Invoice\s*Date\s*:\s*(\d{2}[\./-]\d{2}[\./-]\d{4})/i);
      if (dateM && !pageInvDate) {
        const parts = dateM[1].split(/[\./-]/);
        if (parts.length === 3) {
          pageInvDate = `${parts[2]}-${parts[1].padStart(2, '0')}-${parts[0].padStart(2, '0')}`;
        }
      }

      const routeM = l.match(/Route\s*:\s*(.+)/i);
      if (routeM && !pageRoute) pageRoute = routeM[1].trim();

      const srM = l.match(/SalesRep\s*:\s*(.+)/i);
      if (srM && !pageSalesRep) pageSalesRep = srM[1].trim();

      const btM = l.match(/Bill\s*To\s*:\s*(.*)/i);
      if (btM && !pageBillTo) {
        let n = btM[1].replace(/_,,/g, '').trim();
        if (!n && i + 1 < page.lines.length) {
          n = normalizeText(page.lines[i + 1]).replace(/_,,/g, '').trim();
        }
        if (n && !/^tel:/i.test(n) && !/^gstin/i.test(n)) {
          pageBillTo = n;
        }
      }
    }

    for (let lineIdx = 0; lineIdx < page.lines.length; lineIdx++) {
      const rawLine = page.lines[lineIdx];
      const line = normalizeText(rawLine);

      // 1. Detect NEW Invoice Header
      // e.g. "Invoice No. : A37A506290" or "TAX Invoice"
      const invNoMatch = line.match(/(?:Invoice\s*No\.?|Doc\s*No\.?)\s*[:.-]?\s*([A-Z0-9_-]{5,25})/i);

      if (invNoMatch) {
        const invNo = invNoMatch[1].trim();

        // Check if this is the continuation page of the existing invoice
        if (currentInvoice && currentInvoice.invoiceNumber.toUpperCase() === invNo.toUpperCase()) {
          currentInvoice.pageCount++;
          if (!currentInvoice.partyName && pageBillTo) currentInvoice.partyName = pageBillTo;
          if (!currentInvoice.partyCode && pageRetCode) currentInvoice.partyCode = pageRetCode;
          if (!currentInvoice.routeCode && pageRoute) currentInvoice.routeCode = pageRoute;
          if (!currentInvoice.salesRep && pageSalesRep) currentInvoice.salesRep = pageSalesRep;
          console.log(`[BILLS PARSER] Continuation page ${currentInvoice.pageCount} for invoice ${invNo}`);
          inItemTable = false;
          continue;
        }

        // Save previous invoice if exists
        if (currentInvoice) {
          invoices.push(finalizeInvoice(currentInvoice));
          console.log(`[BILLS PARSER] Finalized invoice ${currentInvoice.invoiceNumber} with ${currentInvoice.items.length} items`);
        }

        // Start new invoice object
        inItemTable = false;
        currentInvoice = {
          invoiceNumber: invNo,
          date: pageInvDate || getLocalDateString(),
          partyCode: pageRetCode || '',
          partyName: pageBillTo || '',
          routeCode: pageRoute || '',
          salesRep: pageSalesRep || '',
          items: [],
          totalAmount: 0,
          taxAmount: 0,
          netAmount: 0,
          pageCount: 1,
          rawText: line,
        };
        console.log(`[BILLS PARSER] New invoice started: ${invNo} for party "${pageBillTo}" (${pageRetCode})`);
        continue;
      }

      // 2. Extract Metadata & Lines for Current Invoice
      if (currentInvoice) {
        currentInvoice.rawText += '\n' + line;

        // Invoice Date
        const dateMatch = line.match(/Invoice\s*Date\s*:\s*(\d{2}[\./-]\d{2}[\./-]\d{4})/i);
        if (dateMatch) {
          const parts = dateMatch[1].split(/[\./-]/);
          if (parts.length === 3) {
            currentInvoice.date = `${parts[2]}-${parts[1].padStart(2, '0')}-${parts[0].padStart(2, '0')}`;
          }
        }

        // Customer / Retailer Code
        const retCodeMatch = line.match(/Ret\.?\s*Code\s*:?\s*([A-Z0-9]+)/i);
        if (retCodeMatch) {
          currentInvoice.partyCode = normalizeCode(retCodeMatch[1]);
        }

        // Bill To (Customer Name)
        const billToMatch = line.match(/Bill\s*To\s*:\s*(.*)/i);
        if (billToMatch && (!currentInvoice.partyName || currentInvoice.partyName === 'Unknown Customer')) {
          let name = billToMatch[1].replace(/_,,/g, '').trim();
          if (!name && lineIdx + 1 < page.lines.length) {
            name = normalizeText(page.lines[lineIdx + 1]).replace(/_,,/g, '').trim();
          }
          if (name && !/^tel:/i.test(name) && !/^gstin/i.test(name)) {
            currentInvoice.partyName = name;
          }
        }

        // Route & SalesRep
        const routeMatch = line.match(/Route\s*:\s*(.+)/i);
        if (routeMatch) currentInvoice.routeCode = routeMatch[1].trim();

        const srMatch = line.match(/SalesRep\s*:\s*(.+)/i);
        if (srMatch) currentInvoice.salesRep = srMatch[1].trim();

        // === ITEM TABLE BOUNDARY DETECTION ===
        if (!inItemTable) {
          if (
            isProductTableHeader(line) ||
            /\bCS\s+Doz\s+EA\/IP\b/i.test(line) ||
            /^0\s+HSN:\s*[\d.]+/i.test(line)
          ) {
            inItemTable = true;
            console.log(`[BILLS PARSER] Found item table start at page ${page.pageNumber}, line ${lineIdx + 1}: "${line}"`);
            if (/^0\s+HSN/i.test(line)) continue;
            if (isProductTableHeader(line) || /\bCS\s+Doz\s+EA\/IP\b/i.test(line)) continue;
          }

          // Alternative: detect numbered item row (supports continuation pages and free-scheme-first pages)
          const firstRowMatch = line.match(/^(\d{1,3})\s+(.+?)\s+\d+(?:\.\d{2})\s+/);
          if (firstRowMatch) {
            const hasMultipleNumbers =
              (line.match(/\d+(?:\.\d{2})/g) || []).length >= 2 ||
              /^(\d{1,3})\s+(.+?)\s+0\.00\s+\d+(?:\s+\d+){2,}/.test(line);
            if (hasMultipleNumbers && !isNonProductLabel(line)) {
              inItemTable = true;
              console.log(`[BILLS PARSER] Inferred item table start at page ${page.pageNumber}, line ${lineIdx + 1}: "${line}"`);
            }
          }
        }

        // Detect table end
        if (isTableEndMarker(line)) {
          console.log(`[BILLS PARSER] Item table end at page ${page.pageNumber}, line ${lineIdx + 1}: "${line}"`);
          inItemTable = false;
        }

        // === PARSE LINE ITEMS (only when in item table) ===
        if (inItemTable) {
          // Skip non-product labels (e.g. HSN headers, tax labels)
          if (isNonProductLabel(line)) {
            console.log(`[BILLS PARSER] Skipping non-product label in table: "${line}"`);
            continue;
          }

          // Skip blank or very short lines
          if (line.length < 5) continue;

          // Skip page header repetitions
          if (/^page\s+\d/i.test(line) || /^colgate/i.test(line) || /^ZTIN/i.test(line)) {
            continue;
          }

          // Skip HSN summary lines like "0 HSN: 3306.10.20 0.00"
          if (/^0\s+HSN/i.test(line) || /\bHSN:\s*/i.test(line)) {
            console.log(`[BILLS PARSER] Skipping HSN header line: "${line}"`);
            continue;
          }

          // Handle wrapped item descriptions where extractPDFText split description onto adjacent line
          // e.g. line:     "12 288.00 2559.96 0 0 1 203.17 203.17 2.5 5.08 2.5 5.08 213.33 1"
          //      nextLine: "ZZ 9+3 Char (M)"
          let effectiveLine = line;
          const headlessRowMatch = line.match(/^(\d{1,3})\s+(\d{1,4}\.\d{2}\s+\d{1,5}\.\d{2}\s+.+)$/);
          if (headlessRowMatch && lineIdx + 1 < page.lines.length) {
            const nextDesc = normalizeText(page.lines[lineIdx + 1]);
            const nextIsRowOrHeader =
              (/^\d{1,3}\s+/.test(nextDesc) && /\d+\.\d{2}/.test(nextDesc)) ||
              /^0\s+HSN/i.test(nextDesc) ||
              isTableEndMarker(nextDesc) ||
              isNonProductLabel(nextDesc);
            if (!nextIsRowOrHeader && nextDesc.length >= 3) {
              effectiveLine = `${headlessRowMatch[1]} ${nextDesc} ${headlessRowMatch[2]}`;
              lineIdx++;
            }
          }

          let itemParsed = false;

          // Pattern A: SrNo + MaterialCode + Description + numbers...
          const patternA = effectiveLine.match(/^(\d{1,3})\s+([A-Z0-9][A-Z0-9-]{4,11})\s+(.+)$/i);

          if (patternA && isValidSKU(patternA[2])) {
            const srNo = parseInt(patternA[1], 10);
            const sku = patternA[2].trim();
            const rest = patternA[3].trim();

            const parsed = parseItemFields(rest, sku, srNo, effectiveLine);
            if (parsed) {
              const duplicate = currentInvoice.items.find(
                i => i.productName === parsed.productName && i.quantity === parsed.quantity && i.freeQuantity === parsed.freeQuantity
              );
              if (!duplicate) {
                currentInvoice.items.push(parsed);
                logParsedItem(parsed, effectiveLine);
              }
              itemParsed = true;
            }
          }

          // Pattern B: Paid Item (SrNo + Description + MRP (.XX) + RateDoz (.XX) + remainder...)
          if (!itemParsed) {
            const patternB = effectiveLine.match(/^(\d{1,3})\s+(.+?)\s+(\d{1,4}\.\d{2})\s+(\d{1,5}\.\d{2})\s+(.+)$/);

            if (patternB) {
              const srNo = parseInt(patternB[1], 10);
              const description = patternB[2].trim();
              const parsedMrp = parseNumber(patternB[3]);
              const rateDoz = parseNumber(patternB[4]);
              const remainder = patternB[5].trim();

              const numbers = remainder.match(/-?[\d]+(?:\.[\d]+)?/g) || [];

              if (srNo > 0 && description && numbers.length >= 2 && !isNonProductLabel(description)) {
                // Extract quantity tokens strictly BEFORE the first float value
                const { paidQty, freeQty } = extractQuantityTokens(remainder, numbers);
                const netAmt = parseNumber(numbers[numbers.length - 2]);

                // Resolve canonical SAP SKU, Name, and MRP via centralized resolution engine
                const resolvedIdentity = resolveCanonicalProductIdentity(null, description, parsedMrp);
                const finalSku = resolvedIdentity.isCanonical && resolvedIdentity.canonicalSku
                  ? resolvedIdentity.canonicalSku
                  : (srNo > 0 ? `SAP-UNMAPPED-${srNo}` : 'UNMAPPED-SKU');
                const finalName = resolvedIdentity.isCanonical && resolvedIdentity.officialName
                  ? resolvedIdentity.officialName
                  : description;
                const finalMrp = resolvedIdentity.mrp > 0 ? resolvedIdentity.mrp : parsedMrp;

                const item: ParsedInvoiceItem = {
                  sku: finalSku,
                  productName: finalName,
                  rawDescription: description,
                  rawMrp: parsedMrp,
                  quantity: (paidQty === 0 && freeQty > 0) ? 0 : (paidQty > 0 ? paidQty : parseInt(numbers[numbers.length - 1], 10)),
                  freeQuantity: freeQty,
                  mrp: finalMrp,
                  rate: rateDoz > 0 ? rateDoz / 12 : finalMrp,
                  amount: netAmt,
                  taxAmount: 0,
                };

                // Tax calculation
                if (numbers.length >= 6) {
                  const cgstAmt = parseNumber(numbers[numbers.length - 5]);
                  const sgstAmt = parseNumber(numbers[numbers.length - 3]);
                  if (cgstAmt > 0 && sgstAmt > 0) {
                    item.taxAmount = cgstAmt + sgstAmt;
                  }
                }

                const validationError = validateProductRow({
                  sku: item.sku,
                  productName: item.productName,
                  mrp: item.mrp,
                  rate: item.rate,
                  quantity: item.quantity,
                  freeQuantity: item.freeQuantity,
                  amount: item.amount,
                });

                if (validationError) {
                  console.log(`[BILLS PARSER] REJECTED ROW: "${line}"`);
                  console.log(`[BILLS PARSER]   Reason: ${validationError}`);
                } else {
                  const duplicate = currentInvoice.items.find(
                    i =>
                      i.productName === item.productName &&
                      i.quantity === item.quantity &&
                      i.freeQuantity === item.freeQuantity &&
                      Math.abs((i.mrp || 0) - (item.mrp || 0)) < 0.01 &&
                      Math.abs((i.amount || 0) - (item.amount || 0)) < 0.01
                  );
                  if (!duplicate) {
                    currentInvoice.items.push(item);
                    logParsedItem(item, line);
                  }
                }
                itemParsed = true;
              }
            }
          }

          // Pattern C: Scheme Free Product Row (MRP = 0.00, Free Qty > 0)
          // e.g. "4 CMF B 42g 6Dz Prem 0.00 0 0 0 3 2.5 2.5 0"
          if (!itemParsed) {
            const patternC = line.match(/^(\d{1,3})\s+(.+?)\s+0\.00\s+(.+)$/);

            if (patternC) {
              const srNo = parseInt(patternC[1], 10);
              const description = patternC[2].trim();
              const remainder = patternC[3].trim();

              if (srNo > 0 && description && !isNonProductLabel(description)) {
                const { paidQty, freeQty } = extractQuantityTokens(remainder);

                if (freeQty > 0 || paidQty > 0) {
                  const resolvedIdentity = resolveCanonicalProductIdentity(null, description, 0);
                  const finalSku = resolvedIdentity.isCanonical && resolvedIdentity.canonicalSku
                    ? resolvedIdentity.canonicalSku
                    : (srNo > 0 ? `SAP-UNMAPPED-${srNo}` : 'UNMAPPED-SKU');
                  const finalName = resolvedIdentity.isCanonical && resolvedIdentity.officialName
                    ? resolvedIdentity.officialName
                    : description;

                  const item: ParsedInvoiceItem = {
                    sku: finalSku,
                    productName: finalName,
                    rawDescription: description,
                    rawMrp: 0,
                    quantity: paidQty,
                    freeQuantity: freeQty > 0 ? freeQty : (paidQty === 0 ? 1 : 0),
                    mrp: 0,
                    rate: 0,
                    amount: 0,
                    taxAmount: 0,
                  };

                  const validationError = validateProductRow({
                    sku: item.sku,
                    productName: item.productName,
                    mrp: 0,
                    rate: 0,
                    quantity: item.quantity,
                    freeQuantity: item.freeQuantity,
                    amount: 0,
                  });

                  if (validationError) {
                    console.log(`[BILLS PARSER] REJECTED FREE ROW: "${line}" → ${validationError}`);
                  } else {
                    const duplicate = currentInvoice.items.find(
                      i => i.productName === item.productName && i.freeQuantity === item.freeQuantity
                    );
                    if (!duplicate) {
                      currentInvoice.items.push(item);
                      logParsedItem(item, line);
                    }
                    itemParsed = true;
                  }
                }
              }
            }
          }

          if (!itemParsed && /^\d{1,3}\s+/.test(line)) {
            console.log(`[BILLS PARSER] Unmatched numbered row in table: "${line}"`);
          }
        }

            const prevLine = lineIdx > 0 ? normalizeText(page.lines[lineIdx - 1]) : '';
            const totalsSource = /gross\/gst\s*totals/i.test(line)
              ? line
              : '';
            if (totalsSource) {
              const tNums = (
                totalsSource.replace(/gross\/gst\s*totals\s*:?/i, '').match(/-?[\d,]+(?:\.\d+)?/g) ||
                prevLine.match(/-?[\d,]+(?:\.\d+)?/g) ||
                []
              ).map((n) => parseNumber(n));
              if (tNums.length >= 6) {
                currentInvoice.grossAmount = tNums[0];
                if (currentInvoice.schemeDiscount === undefined) currentInvoice.schemeDiscount = tNums[1];
                currentInvoice.taxableAmount = tNums[2];
                currentInvoice.cgstAmount = tNums[3];
                currentInvoice.sgstAmount = tNums[4];
                currentInvoice.taxAmount = Math.round((tNums[3] + tNums[4]) * 100) / 100;
                currentInvoice.netInvoiceAmount = tNums[5];
              } else if (tNums.length === 5) {
                currentInvoice.grossAmount = tNums[0];
                currentInvoice.taxableAmount = tNums[1];
                currentInvoice.cgstAmount = tNums[2];
                currentInvoice.sgstAmount = tNums[3];
                currentInvoice.taxAmount = Math.round((tNums[2] + tNums[3]) * 100) / 100;
                currentInvoice.netInvoiceAmount = tNums[4];
              }
            } else {
              // Check for numeric summary row placed right above "Gross/GST Totals:"
              const nextLine = lineIdx + 1 < page.lines.length ? normalizeText(page.lines[lineIdx + 1]) : '';
              if (/^gross\/gst\s*totals/i.test(nextLine)) {
                const tNums = (line.match(/-?[\d,]+(?:\.\d+)?/g) || []).map((n) => parseNumber(n));
                if (tNums.length >= 6) {
                  currentInvoice.grossAmount = tNums[0];
                  if (currentInvoice.schemeDiscount === undefined) currentInvoice.schemeDiscount = tNums[1];
                  currentInvoice.taxableAmount = tNums[2];
                  currentInvoice.cgstAmount = tNums[3];
                  currentInvoice.sgstAmount = tNums[4];
                  currentInvoice.taxAmount = Math.round((tNums[3] + tNums[4]) * 100) / 100;
                  currentInvoice.netInvoiceAmount = tNums[5];
                } else if (tNums.length === 5) {
                  currentInvoice.grossAmount = tNums[0];
                  currentInvoice.taxableAmount = tNums[1];
                  currentInvoice.cgstAmount = tNums[2];
                  currentInvoice.sgstAmount = tNums[3];
                  currentInvoice.taxAmount = Math.round((tNums[2] + tNums[3]) * 100) / 100;
                  currentInvoice.netInvoiceAmount = tNums[4];
                }
              }
            }

            const schTotalMatch = line.match(/Total\s*Scheme\s*Discount\s*:?\s*(-?[\d,]+(?:\.\d{1,2})?-?)/i);
            if (schTotalMatch) {
              const raw = schTotalMatch[1];
              const neg = raw.endsWith('-') || raw.startsWith('-');
              const val = Math.abs(parseNumber(raw.replace(/-/g, '')));
              currentInvoice.schemeDiscount = neg ? -val : val;
            }

            const netInvMatch = line.match(/Net\s*Invoice\s*Amount\s*:?\s*([\d,]+(?:\.\d{1,2})?)/i);
            if (netInvMatch) {
              const val = parseNumber(netInvMatch[1]);
              if (val > 0) currentInvoice.netInvoiceAmount = val;
            }

            const roundOffMatch = line.match(/Round\s*Off\s*:?\s*(-?[\d,]+(?:\.\d{1,2})?-?)?/i);
            if (roundOffMatch) {
              let rawRo = roundOffMatch[1];
              if (!rawRo && /^-?[\d,]+(?:\.\d{1,2})?-?$/.test(prevLine)) {
                rawRo = prevLine;
              }
              if (rawRo) {
                const neg = rawRo.endsWith('-') || rawRo.startsWith('-');
                const val = Math.abs(parseNumber(rawRo.replace(/-/g, '')));
                currentInvoice.roundOff = neg ? -val : val;
              }
            }

        // Priority 1: Net Payable / Net Amount Payable / Grand Total / Total Payable (e.g. "Net Payable : 9471.00" or "Net Payable: 9471")
        const payableMatch = line.match(/(?:Net\s*Payable|Net\s*Amount\s*Payable|Grand\s*Total|Total\s*Payable)\s*:?\s*([\d,]+(?:\.\d{1,2})?)/i);
        if (payableMatch) {
          const val = parseNumber(payableMatch[1]);
          if (val > 0) {
            currentInvoice.netAmount = val;
            currentInvoice.totalAmount = val;
          }
        } else if (currentInvoice.netAmount === 0) {
          const invAmtMatch = line.match(/Net\s*Invoice\s*Amount\s*:?\s*([\d,]+(?:\.\d{1,2})?)/i) ||
                              line.match(/Net\s*Amount\s*:?\s*([\d,]+(?:\.\d{1,2})?)/i);
          if (invAmtMatch) {
            const val = parseNumber(invAmtMatch[1]);
            if (val > 0) {
              currentInvoice.netAmount = val;
              currentInvoice.totalAmount = val;
            }
          }
        }
      }
    }
  }

  // Push final invoice
  if (currentInvoice) {
    invoices.push(finalizeInvoice(currentInvoice));
    console.log(`[BILLS PARSER] Finalized final invoice ${currentInvoice.invoiceNumber} with ${currentInvoice.items.length} items`);
  }

  // Centralized canonical invoice deduplication
  const dedupedInvoicesMap = new Map<string, ParsedInvoice>();

  for (const inv of invoices) {
    const canonicalKey = inv.invoiceNumber.trim().toUpperCase() || normalizeCode(inv.invoiceNumber);
    const existing = dedupedInvoicesMap.get(canonicalKey);

    if (!existing) {
      dedupedInvoicesMap.set(canonicalKey, { ...inv });
    } else {
      console.log(`[BILLS PARSER] Merging duplicate representation for invoice ${inv.invoiceNumber}`);
      existing.pageCount = Math.max(existing.pageCount, inv.pageCount) + (inv.rawText !== existing.rawText ? 1 : 0);

      // Prefer authoritative non-zero amounts
      if (existing.netAmount === 0 && inv.netAmount > 0) {
        existing.netAmount = inv.netAmount;
        existing.totalAmount = inv.totalAmount;
      }
      if (existing.totalAmount === 0 && inv.totalAmount > 0) {
        existing.totalAmount = inv.totalAmount;
      }
      if (existing.taxAmount === 0 && inv.taxAmount > 0) {
        existing.taxAmount = inv.taxAmount;
      }
      if (existing.grossAmount === undefined && inv.grossAmount !== undefined) existing.grossAmount = inv.grossAmount;
      if (existing.schemeDiscount === undefined && inv.schemeDiscount !== undefined) existing.schemeDiscount = inv.schemeDiscount;
      if (existing.taxableAmount === undefined && inv.taxableAmount !== undefined) existing.taxableAmount = inv.taxableAmount;
      if (existing.cgstAmount === undefined && inv.cgstAmount !== undefined) existing.cgstAmount = inv.cgstAmount;
      if (existing.sgstAmount === undefined && inv.sgstAmount !== undefined) existing.sgstAmount = inv.sgstAmount;
      if (existing.netInvoiceAmount === undefined && inv.netInvoiceAmount !== undefined) existing.netInvoiceAmount = inv.netInvoiceAmount;
      if (existing.roundOff === undefined && inv.roundOff !== undefined) existing.roundOff = inv.roundOff;

      // Merge metadata if missing
      if ((!existing.partyName || existing.partyName === 'Unknown Customer') && inv.partyName && inv.partyName !== 'Unknown Customer') {
        existing.partyName = inv.partyName;
      }
      if ((!existing.partyCode || existing.partyCode === 'UNKNOWN') && inv.partyCode && inv.partyCode !== 'UNKNOWN') {
        existing.partyCode = inv.partyCode;
      }
      if (!existing.routeCode && inv.routeCode) existing.routeCode = inv.routeCode;
      if (!existing.salesRep && inv.salesRep) existing.salesRep = inv.salesRep;

      // Merge items without duplicating
      for (const item of inv.items) {
        const itemExists = existing.items.some(
          ei => (ei.sku === item.sku || ei.productName === item.productName) &&
                ei.quantity === item.quantity &&
                ei.amount === item.amount &&
                (ei.freeQuantity || 0) === (item.freeQuantity || 0)
        );
        if (!itemExists) {
          existing.items.push(item);
        }
      }

      existing.rawText += '\n' + inv.rawText;
    }
  }

  const finalInvoices = Array.from(dedupedInvoicesMap.values()).map(finalizeInvoice);
  const totalAmount = finalInvoices.reduce((sum, inv) => sum + inv.netAmount, 0);

  console.log(`[BILLS PARSER] === PARSING COMPLETE ===`);
  console.log(`[BILLS PARSER] Total unique invoices: ${finalInvoices.length}`);
  console.log(`[BILLS PARSER] Total items across all invoices: ${finalInvoices.reduce((sum, inv) => sum + inv.items.length, 0)}`);
  finalInvoices.forEach(inv => {
    console.log(`[BILLS PARSER] Invoice ${inv.invoiceNumber}: ${inv.items.length} items, net=${inv.netAmount}`);
    inv.items.forEach(item => {
      console.log(`[BILLS PARSER]   ${item.sku} | ${item.productName} | MRP=${item.mrp} | Rate=${item.rate} | Qty=${item.quantity} | FreeQty=${item.freeQuantity || 0} | Amt=${item.amount}`);
    });
  });

  return {
    invoices: finalInvoices,
    pageCount,
    totalInvoices: finalInvoices.length,
    totalAmount,
    warnings,
  };
}

/**
 * Extract paid quantity and free scheme quantity from SAP invoice item quantity fields.
 * Only inspects integers occurring BEFORE the first float value (Gross Value / Taxable Value / CGST%).
 * This prevents trailing line integers like Total EA/IP from being misidentified as Free Qty.
 */
export function extractQuantityTokens(remainder: string, numbers?: string[]): { paidQty: number; freeQty: number } {
  // Find where the first decimal number (e.g. 368.83 or 2.5) begins; allow '-' zero placeholders
  const match = remainder.match(/^([\d\s-]+?)(?=\s+-?\d+\.\d+|\s*$)/);
  const qtyPrefix = match ? match[1].trim() : remainder.trim();
  const ints = qtyPrefix
    .split(/\s+/)
    .filter(s => /^(\d+|-)$/.test(s))
    .map(s => (s === '-' ? 0 : parseInt(s, 10)));

  let cs = 0, doz = 0, ea = 0, free = 0;

  if (ints.length >= 4) {
    cs = ints[0];
    doz = ints[1];
    ea = ints[2];
    free = ints[3];
  } else if (ints.length === 3) {
    cs = ints[0];
    doz = ints[1];
    ea = ints[2];
  } else if (ints.length === 2) {
    doz = ints[0];
    ea = ints[1];
  } else if (ints.length === 1) {
    ea = ints[0];
  }

  // Eliminate hardcoded cs * 144: in SAP INVOICE_LIST, the trailing integer token is Paid EA/IP
  // (excluding Free EA/IP, and 0 on free-only rows). Never subtract freeQty from it.
  const lastTok = numbers && numbers.length > 0 ? numbers[numbers.length - 1] : null;
  const trailingPaidEaIp = lastTok && /^\d+$/.test(lastTok) ? parseInt(lastTok, 10) : null;
  if (cs > 0) {
    if (trailingPaidEaIp !== null) {
      return { paidQty: trailingPaidEaIp, freeQty: free };
    }
    throw new Error(`Unresolved case-pack conversion: CS=${cs} without valid trailing Paid EA/IP token`);
  }

  const paidQty = (doz * 12) + ea;
  return { paidQty, freeQty: free };
}

/**
 * Parse item fields from the remainder of a line.
 */
function parseItemFields(
  rest: string,
  sku: string,
  _srNo: number,
  rawLine: string
): ParsedInvoiceItem | null {
  const mrpSplit = rest.match(/^(.+?)\s+(\d+(?:\.\d{2}))\s+(\d+(?:\.\d{2}))\s+(.*)$/);

  if (!mrpSplit) return null;

  const rawProductName = mrpSplit[1].trim();
  const parsedMrp = parseNumber(mrpSplit[2]);
  const rateDoz = parseNumber(mrpSplit[3]);
  const remainder = mrpSplit[4].trim();

  const numbers = remainder.match(/-?[\d]+(?:\.[\d]+)?/g) || [];
  if (numbers.length < 2) return null;

  const resolved = resolveCanonicalProductIdentity(sku, rawProductName, parsedMrp);
  const finalSku = resolved.isCanonical && resolved.canonicalSku ? resolved.canonicalSku : sku;
  const productName = resolved.isCanonical && resolved.officialName ? resolved.officialName : getOfficialProductName(finalSku, rawProductName);
  const mrp = resolved.mrp > 0 ? resolved.mrp : parsedMrp;

  const { paidQty, freeQty } = extractQuantityTokens(remainder, numbers);
  const netAmt = parseNumber(numbers[numbers.length - 2]);

  const item: ParsedInvoiceItem = {
    sku: finalSku,
    productName,
    quantity: (paidQty === 0 && freeQty > 0) ? 0 : (paidQty > 0 ? paidQty : parseInt(numbers[numbers.length - 1], 10)),
    freeQuantity: freeQty,
    mrp,
    rate: rateDoz > 0 ? rateDoz / 12 : mrp,
    amount: netAmt,
    taxAmount: 0,
  };

  if (numbers.length >= 6) {
    const cgstAmt = parseNumber(numbers[numbers.length - 5]);
    const sgstAmt = parseNumber(numbers[numbers.length - 3]);
    if (cgstAmt > 0 && sgstAmt > 0) {
      item.taxAmount = cgstAmt + sgstAmt;
    }
  }

  const validationError = validateProductRow({
    sku: item.sku,
    productName: item.productName,
    mrp: item.mrp,
    rate: item.rate,
    quantity: item.quantity,
    freeQuantity: item.freeQuantity,
    amount: item.amount,
  });

  if (validationError) {
    console.log(`[BILLS PARSER] REJECTED ROW: "${rawLine}"`);
    console.log(`[BILLS PARSER]   Reason: ${validationError}`);
    return null;
  }

  return item;
}

/**
 * Logs a successfully parsed item for debug output.
 */
function logParsedItem(item: ParsedInvoiceItem, rawLine: string): void {
  console.log(`[BILLS PARSER] RAW ROW: "${rawLine}"`);
  console.log(`[BILLS PARSER] PARSED:`);
  console.log(`[BILLS PARSER]   SKU: ${item.sku}`);
  console.log(`[BILLS PARSER]   PRODUCT NAME: ${item.productName}`);
  console.log(`[BILLS PARSER]   MRP: ${item.mrp}`);
  console.log(`[BILLS PARSER]   RATE: ${item.rate}`);
  console.log(`[BILLS PARSER]   QUANTITY: ${item.quantity}`);
  console.log(`[BILLS PARSER]   FREE QTY: ${item.freeQuantity || 0}`);
  console.log(`[BILLS PARSER]   AMOUNT: ${item.amount}`);
  console.log(`[BILLS PARSER]   TAX: ${item.taxAmount}`);
}

function finalizeInvoice(inv: ParsedInvoice): ParsedInvoice {
  if (inv.taxAmount === 0 && inv.items.length > 0) {
    const itemTaxSum = Math.round(inv.items.reduce((sum, i) => sum + (i.taxAmount || 0), 0) * 100) / 100;
    if (itemTaxSum > 0) inv.taxAmount = itemTaxSum;
  }
  if (inv.items.length > 0 && inv.netAmount === 0) {
    inv.netAmount = Math.round(inv.items.reduce((sum, i) => sum + i.amount, 0) * 100) / 100;
  }
  if (inv.totalAmount === 0) {
    inv.totalAmount = inv.netAmount;
  }
  if (!inv.partyCode) inv.partyCode = 'UNKNOWN';
  if (!inv.partyName) inv.partyName = 'Unknown Customer';
  return inv;
}
