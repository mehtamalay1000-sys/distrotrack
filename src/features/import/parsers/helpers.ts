import { getProductMasterSKUs } from '@/features/products/data/productMaster';

export interface PDFTextItem {
  x: number;
  y: number;
  text: string;
}

export interface PDFPageText {
  pageNumber: number;
  text: string;
  lines: string[];
  /** Raw positioned text items (unrounded), used for table-aware row reassembly. */
  items?: PDFTextItem[];
}

/**
 * Extracts text from all pages of a PDF file using pdfjs-dist.
 */
export async function extractPDFText(file: File): Promise<{ pages: PDFPageText[]; fullText: string; pageCount: number }> {
  const fileNameLower = (file.name || '').toLowerCase();
  if (fileNameLower.endsWith('.xlsx') || fileNameLower.endsWith('.xls') || fileNameLower.endsWith('.csv')) {
    throw new Error(
      `Cannot parse spreadsheet "${file.name}" as PDF. Historical sales files (sale.xlsx) must be imported via the Historical Sales / Product Discovery workflow.`
    );
  }

  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  let pdfjsLib: any;
  if (typeof window === 'undefined') {
    // Node.js runtime requires legacy build
    pdfjsLib = await import('pdfjs-dist/legacy/build/pdf.mjs');
  } else {
    pdfjsLib = await import('pdfjs-dist');
    if (!pdfjsLib.GlobalWorkerOptions.workerSrc) {
      try {
        const workerMod = await import('pdfjs-dist/build/pdf.worker.min.mjs?url');
        pdfjsLib.GlobalWorkerOptions.workerSrc = workerMod.default;
      } catch {
        // Fallback in non-browser environment
      }
    }
  }

  const arrayBuffer = await file.arrayBuffer();
  const pdfDoc = await pdfjsLib.getDocument({ data: arrayBuffer }).promise;
  const pageCount = pdfDoc.numPages;
  const pages: PDFPageText[] = [];
  let fullText = '';

  for (let i = 1; i <= pageCount; i++) {
    const page = await pdfDoc.getPage(i);
    const textContent = await page.getTextContent();
    
    // Group text items by Y coordinates to form proper physical lines
    const lineMap = new Map<number, { x: number; text: string }[]>();
    const rawItems: PDFTextItem[] = [];
    
    for (const item of textContent.items) {
      if ('str' in item && item.str.trim()) {
        rawItems.push({ x: item.transform[4], y: item.transform[5], text: item.str.trim() });
        const y = Math.round(item.transform[5]); // Y coordinate
        const x = Math.round(item.transform[4]); // X coordinate
        
        if (!lineMap.has(y)) {
          lineMap.set(y, []);
        }
        lineMap.get(y)!.push({ x, text: item.str });
      }
    }

    // Sort Y descending (top of page first), then X ascending (left to right)
    const sortedY = Array.from(lineMap.keys()).sort((a, b) => b - a);
    const pageLines: string[] = [];

    for (const y of sortedY) {
      const items = lineMap.get(y)!.sort((a, b) => a.x - b.x);
      const lineText = items.map(it => it.text).join(' ').replace(/\s+/g, ' ').trim();
      if (lineText) pageLines.push(lineText);
    }

    const pageTextStr = pageLines.join('\n');
    pages.push({
      pageNumber: i,
      text: pageTextStr,
      lines: pageLines,
      items: rawItems,
    });
    fullText += `\n--- PAGE ${i} ---\n` + pageTextStr;
  }

  return { pages, fullText, pageCount };
}

/**
 * Normalizes SAP PDF text by cleaning extra whitespace, weird non-breaking spaces, control characters.
 */
export function normalizeText(text: string): string {
  return text
    .replace(/[\u00A0\u1680\u180E\u2000-\u200B\u202F\u205F\u3000]/g, ' ')
    .replace(/\r\n/g, '\n')
    .replace(/[ \t]+/g, ' ')
    .trim();
}

/**
 * Clean numeric string into a float
 */
export function parseNumber(val: string | number | undefined | null): number {
  if (val === undefined || val === null) return 0;
  if (typeof val === 'number') return isNaN(val) ? 0 : val;
  const cleaned = val.toString().replace(/,/g, '').replace(/[^\d.-]/g, '');
  const num = parseFloat(cleaned);
  return isNaN(num) ? 0 : num;
}

/**
 * Normalizes customer code for consistent matching
 */
export function normalizeCode(code: string): string {
  if (!code) return '';
  const trimmed = code.trim().toUpperCase();
  // Restrict normalization strictly to validated SAP numeric/C/S-prefixed customer codes
  if (/^[CS]?0*[0-9]+$/i.test(trimmed)) {
    const digits = trimmed.replace(/^[CS]/i, '').replace(/^0+/, '');
    return digits || '0';
  }
  return trimmed;
}

/**
 * Normalizes party name for fuzzy matching fallback
 */
export function normalizeName(name: string): string {
  return name
    .toLowerCase()
    .replace(/[^a-z0-9]/g, ' ')
    .replace(/\s+/g, ' ')
    .trim();
}

// ── Product Validation ────────────────────────────────────────────────

/**
 * Known non-product label patterns that must NEVER become product names, SKUs, or categories.
 * These cover SAP invoice/picklist metadata, headers, tax labels, totals, etc.
 */
const NON_PRODUCT_LABELS: RegExp[] = [
  // HSN header rows
  /^HSN/i,
  /^0\s+HSN/i,
  /\bHSN:\s*\d+/i,

  // Invoice/document metadata
  /^ZTIN/i,
  /TAX\s*Invoice/i,
  /Invoice\s*No/i,
  /Invoice\s*Date/i,
  /Invoice\s*Number/i,
  /Bill\s*To/i,
  /Ship\s*To/i,
  /Sold\s*To/i,
  /Ret\.?\s*Code/i,
  /Customer\s*Code/i,
  /Cust\.?\s*Code/i,
  /Billing\s*Date/i,
  /Billing\s*Document/i,
  /Pick\s*List/i,
  /Picklist/i,
  /Document\s*Type/i,
  /Doc\.?\s*Type/i,

  // Route/sales metadata
  /^Route\s*:/i,
  /^SalesRep/i,
  /^Sales\s*Rep/i,
  /^Sales\s*Organization/i,
  /^Distribution/i,
  /^Division/i,
  /^Plant/i,
  /^Storage\s*Location/i,

  // Tax / GST rows
  /^CGST/i,
  /^SGST/i,
  /^IGST/i,
  /^GST/i,
  /^Tax\s*Amount/i,
  /^Tax\s*Rate/i,
  /^Tax\s*Code/i,
  /^Taxable\s*Amount/i,
  /^Output\s*Tax/i,

  // Totals / summary rows
  /^Grand\s*Total/i,
  /^Sub\s*Total/i,
  /^Total\s*Qty/i,
  /^Total\s*Value/i,
  /^Total\s*Amount/i,
  /^Net\s*Amount/i,
  /^Net\s*Invoice/i,
  /^Net\s*Payable/i,
  /^Gross\s*Total/i,
  /^Gross\s*Amount/i,
  /^Amount\s*Payable/i,
  /^Rounding\s*Off/i,
  /^Round\s*Off/i,

  // Page/header markers
  /^Page\s*\d/i,
  /^Continued/i,
  /^Printed\s*on/i,
  /^Date\s*\/\s*Time/i,

  // Table header labels (these should never be product names)
  /^Sr\.?\s*No\.?$/i,
  /^Material$/i,
  /^Description$/i,
  /^Quantity$/i,
  /^Rate$/i,
  /^Amount$/i,
  /^MRP$/i,
  /^UOM$/i,
  /^Unit$/i,

  // Customer code patterns (Cxxxx or Sxxxx style)
  /^[CS]\d{6,12}$/i,

  // Pure invoice/document numbers
  /^[A-Z]\d{2}[A-Z]\d{6,}$/i,

  // Classification labels that are categories, not products
  /^\d{4,6}:\w/,  // e.g. "10120:Toothpaste"

  // Other non-product labels
  /^List\s*of\s*invoice/i,
  /^Terms\s*of\s*Payment/i,
  /^Payment\s*Terms/i,
  /^Delivery\s*Terms/i,
  /^E\.?\s*&\s*O\.?\s*E/i,
  /^Subject\s*to/i,
  /^Authorized\s*Signatory/i,
  /^For\s+.*(?:Ltd|Pvt|Private|Limited)/i,
  /^Colgate[\s-]Palmolive/i,
];

/**
 * Checks whether a given text matches any known non-product label pattern.
 */
export function isNonProductLabel(text: string): boolean {
  const trimmed = text.trim();
  if (!trimmed) return true;
  return NON_PRODUCT_LABELS.some(pattern => pattern.test(trimmed));
}

/**
 * Validates a SKU/material code for SAP product rows.
 * Valid SAP SKUs are typically 6-10 alphanumeric characters (e.g. 1600908, 61002494, IN00991A).
 * Rejects known non-product codes like customer codes, invoice numbers, document types, etc.
 */
export function isValidSKU(sku: string): boolean {
  const trimmed = sku.trim();
  if (!trimmed || trimmed.length < 3 || trimmed.length > 30) return false;

  const upper = trimmed.toUpperCase();

  // Explicitly reject known product brand/description words that must NEVER be SKUs
  const forbiddenWords = [
    'CIBACA', 'COLGATE', 'TOTAL', 'VISIBLE', 'SUPER', 'COLACTSALT',
    'SUPFLEX', 'ACTIVE', 'MAXFRESH', 'TOOTHPASTE', 'CHARCOAL',
    'SENSITIVE', 'SWARNA', 'HERBAL', 'VEDSHAKTI', 'ZIGZAG', 'SLIMSOFT',
    'KIDS', 'CDC', 'CMF', 'SF', 'ZZ',
  ];
  if (forbiddenWords.includes(upper)) return false;

  // Reject pure alphabetical words (no digits) unless explicitly in active Product Master
  if (/^[A-Z]+$/i.test(trimmed) && !getProductMasterSKUs().has(upper)) {
    return false;
  }

  // Fast path: if SKU is in the Product Master, it's always valid
  if (getProductMasterSKUs().has(upper)) return true;

  // Accept derived / test / unmapped SKUs
  if (/^COL-/i.test(trimmed) || /^ITEM-/i.test(trimmed) || /^SAP-UNMAPPED-/i.test(trimmed)) return true;

  // Explicitly accept known SAP material code patterns:
  // - Pure numeric: 1600908, 61002494, 1608101, 1608102
  // - Alphanumeric SAP material codes (must contain at least 1 digit): e.g. IN00991A, IN00749A, MAT12345
  if (/^\d{5,12}$/.test(trimmed)) return true;
  if (/^IN\d{4,6}[A-Z]$/i.test(trimmed)) return true;

  // Reject known non-SKU patterns BEFORE general alphanumeric fallback
  // Customer codes: C000xxxxxx, S000xxxxxx
  if (/^[CS]0{2,}\d+$/i.test(trimmed)) return false;

  // Invoice numbers: A37A506290 (letter-digit-letter-digit pattern typical for SAP invoice #)
  if (/^[A-Z]\d{2}[A-Z]\d{6,}$/i.test(trimmed)) return false;

  // Pure document type codes
  if (/^ZTIN$/i.test(trimmed)) return false;
  if (/^ZOR[A-Z]$/i.test(trimmed)) return false;
  if (/^GSTIN$/i.test(trimmed)) return false;

  // General alphanumeric SAP material code (5-15 chars, contains at least one digit)
  if (/^[A-Z0-9][A-Z0-9-]{4,14}$/i.test(trimmed) && /\d/.test(trimmed)) return true;

  // Fallback: If not matching canonical SAP material number patterns or Product Master, reject
  return false;
}

/**
 * Validates a product name/description.
 * Must be at least 3 characters of actual descriptive text.
 * Must NOT match non-product labels.
 */
export function isValidProductName(name: string): boolean {
  const trimmed = name.trim();
  if (!trimmed || trimmed.length < 3) return false;

  // Reject non-product labels
  if (isNonProductLabel(trimmed)) return false;

  // Reject if it's purely numeric (not a product name)
  if (/^\d+(\.\d+)?$/.test(trimmed)) return false;

  // Reject if it looks like a SAP code/reference rather than a description
  if (/^[A-Z]{1,4}:\s*/i.test(trimmed) && trimmed.length < 20) return false;

  return true;
}

/**
 * Validates a complete product row before it's accepted as a genuine product.
 * Returns null if valid, or a rejection reason string if invalid.
 */
export function validateProductRow(row: {
  sku: string;
  productName: string;
  mrp: number;
  rate: number;
  quantity: number;
  amount: number;
  freeQuantity?: number;
}): string | null {
  const freeQty = row.freeQuantity || 0;

  // Fast path: if SKU is in the Product Master, check paid or free quantity
  const masterSKUs = getProductMasterSKUs();
  if (masterSKUs.has(row.sku.trim().toUpperCase())) {
    if (row.quantity <= 0 && freeQty <= 0) {
      return `Invalid quantity: paid=${row.quantity}, free=${freeQty} — must have positive quantity`;
    }
    return null; // Known product, always valid
  }

  // SKU validation
  if (!isValidSKU(row.sku)) {
    return `Invalid SKU: "${row.sku}" — does not match SAP material code pattern`;
  }

  // Product name validation
  if (!isValidProductName(row.productName)) {
    return `Invalid product name: "${row.productName}" — matches non-product label or too short`;
  }

  // Quantity must be positive for paid or free goods
  if (row.quantity <= 0 && freeQty <= 0) {
    return `Invalid quantity: paid=${row.quantity}, free=${freeQty} — must have at least 1 paid or free piece`;
  }

  // Monetary check: if no free quantity, at least one price field should be positive
  if (freeQty <= 0 && row.mrp <= 0 && row.rate <= 0 && row.amount <= 0) {
    return `All monetary values are zero or negative (MRP=${row.mrp}, Rate=${row.rate}, Amount=${row.amount})`;
  }

  return null; // Valid
}

/**
 * Common SAP product-table header patterns used to detect the start of the item table.
 * These are matched case-insensitively against PDF lines.
 */
export const PRODUCT_TABLE_HEADERS: RegExp[] = [
  // Picklist-style headers (including multi-line split headers where "Sr. No" sits above)
  /Sr\.?\s*No\.?\s+.*Material/i,
  /Sr\.?\s*No\.?\s+.*(?:SKU|Item|Product)/i,
  /Sr\.?\s*No\.?\s+.*Description/i,
  /S\.?\s*No\.?\s+.*Material/i,
  /(?:Product\s+)?Code\s+Product\s+Description\s+MRP/i,
  /Product\s+Description\s+MRP\s+Sales\s+Qty/i,

  // Invoice-style headers
  /Sr\.?\s*No\.?\s+.*(?:Description|Product).*(?:MRP|Rate|Price)/i,
  /Sl\.?\s*No\.?\s+.*(?:Description|Product)/i,

  // Generic table header with known column names appearing together
  /Material\s+.*Description\s+.*(?:Qty|Quantity|MRP)/i,
  /(?:SKU|Item\s*Code|Material)\s+.*(?:Description|Name)\s+.*(?:MRP|Rate|Price)/i,
];

/**
 * Patterns that indicate the end of a product table section.
 */
export const TABLE_END_MARKERS: RegExp[] = [
  /^(?:Grand\s*)?Total/i,
  /^Sub\s*Total/i,
  /^Net\s*Amount/i,
  /^Net\s*Invoice/i,
  /^Gross\s*(?:Total|Amount)/i,
  /^Amount\s*(?:in\s*words|Payable)/i,
  /^Rounding\s*Off/i,
  /^CGST.*Total/i,
  /^SGST.*Total/i,
  /^Tax\s*Summary/i,
  /^E\.?\s*&\s*O\.?\s*E/i,
  /^Authorized\s*Signatory/i,
  /^Terms\s*/i,
  /^For\s+.*(?:Ltd|Pvt)/i,
  /^List\s*of\s*invoice/i,
];

/**
 * Checks if a line signals the start of the product table.
 */
export function isProductTableHeader(line: string): boolean {
  const normalized = normalizeText(line);
  return PRODUCT_TABLE_HEADERS.some(p => p.test(normalized));
}

/**
 * Checks if a line signals the end of the product table.
 */
export function isTableEndMarker(line: string): boolean {
  const normalized = normalizeText(line);
  return TABLE_END_MARKERS.some(p => p.test(normalized));
}


/** Customer No. cell, e.g. C000727781 - present exactly once on every invoice-table row. */
const CUSTOMER_CODE_RE = /^C\d{6,12}$/i;
const NUMERIC_CELL_RE = /^-?\d[\d,]*\.\d+$/;

/**
 * Table-aware row reassembly for the SAP "List of invoice with reference" table.
 *
 * extractPDFText() groups text by exact y-coordinate, so a row whose Name wraps onto two lines
 * (e.g. "SAPTSHRUNGI GENERAL" / "STORES") is torn apart: the continuation becomes its own line, or
 * the whole row loses its name and fails to parse. Here every row is anchored on its Customer No.
 * cell, and every text item that lies within half a row-pitch of that anchor is pulled into the row.
 * Name fragments above / on / below the anchor are spliced back between the customer code and the
 * invoice number, top to bottom, so the row reads "Sr SalesRep C-code FULL NAME Invoice numbers...".
 *
 * Pages without customer-code anchors are returned unchanged. The caller validates the result
 * against the printed Total row and only keeps it if it is at least as good as the legacy grouping.
 */
export function rebuildTableRows(page: PDFPageText): string[] {
  const items = page.items;
  if (!items || items.length === 0) return page.lines;

  const anchors = items.filter(it => CUSTOMER_CODE_RE.test(it.text)).sort((a, b) => b.y - a.y);
  if (anchors.length === 0) return page.lines;

  // Row pitch = median gap between consecutive anchors (fallback for a single row)
  let pitch = 20;
  if (anchors.length > 1) {
    const gaps = anchors.slice(1).map((a, i) => anchors[i].y - a.y).filter(g => g > 1).sort((a, b) => a - b);
    if (gaps.length) pitch = gaps[Math.floor(gaps.length / 2)];
  }
  const reach = pitch * 0.5 + 0.5;

  // Assign each item to its nearest anchor, if within reach
  const bands = anchors.map(a => ({ anchor: a, members: [] as PDFTextItem[] }));
  const leftovers: PDFTextItem[] = [];
  for (const it of items) {
    let best = -1, bestDist = Infinity;
    for (let i = 0; i < anchors.length; i++) {
      const d = Math.abs(it.y - anchors[i].y);
      if (d < bestDist) { bestDist = d; best = i; }
    }
    if (best >= 0 && bestDist <= reach) bands[best].members.push(it);
    else leftovers.push(it);
  }

  const INVOICE_TOKEN_RE = /^[A-Z]\d{2}[A-Z0-9]{4,14}\/?$/i;
  // Estimate the invoice-number column X boundary from un-wrapped rows so wrapped
  // invoice/cancellation tokens (e.g. A37A513290/ + A37AC00049) stay in the invoice slot.
  const invoiceXs: number[] = [];
  for (const band of bands) {
    const aY = band.anchor.y;
    const onLine = band.members.filter(m => Math.abs(m.y - aY) <= 1.5).sort((a, b) => a.x - b.x);
    const codeIdx = onLine.findIndex(m => m === band.anchor);
    const firstNumIdx = onLine.findIndex((m, i) => i > codeIdx && NUMERIC_CELL_RE.test(m.text));
    if (codeIdx >= 0 && firstNumIdx > codeIdx + 1) {
      const candidate = onLine[firstNumIdx - 1];
      if (INVOICE_TOKEN_RE.test(candidate.text.trim())) {
        invoiceXs.push(candidate.x);
      }
    }
  }
  invoiceXs.sort((a, b) => a - b);
  const invoiceColMinX = invoiceXs.length > 0 ? invoiceXs[Math.floor(invoiceXs.length / 2)] - 18 : Number.POSITIVE_INFINITY;

  const out: { y: number; text: string }[] = [];

  for (const band of bands) {
    const aY = band.anchor.y;
    const onLine = band.members.filter(m => Math.abs(m.y - aY) <= 1.5).sort((a, b) => a.x - b.x);
    const isInvoiceFrag = (m: PDFTextItem) =>
      m.x >= invoiceColMinX || INVOICE_TOKEN_RE.test(m.text.trim());

    const fragmentLines = (above: boolean, forInvoice: boolean) => {
      const frag = band.members.filter(
        m => (above ? m.y > aY + 1.5 : m.y < aY - 1.5) && isInvoiceFrag(m) === forInvoice
      );
      const byY = new Map<number, PDFTextItem[]>();
      for (const f of frag) {
        const key = Math.round(f.y);
        if (!byY.has(key)) byY.set(key, []);
        byY.get(key)!.push(f);
      }
      return Array.from(byY.entries())
        .sort((a, b) => b[0] - a[0]) // top to bottom
        .map(([, fs]) => fs.sort((a, b) => a.x - b.x).map(f => f.text).join(' '));
    };
    const nameAbove = fragmentLines(true, false);
    const nameBelow = fragmentLines(false, false);
    const invAbove = fragmentLines(true, true);
    const invBelow = fragmentLines(false, true);

    // Position of the customer code and of the invoice number (last non-numeric cell before the first amount)
    const codeIdx = onLine.findIndex(m => m === band.anchor);
    let firstNumIdx = onLine.findIndex((m, i) => i > codeIdx && NUMERIC_CELL_RE.test(m.text));
    if (firstNumIdx < 0) firstNumIdx = onLine.length;

    const hasWrappedInvoice = invAbove.length > 0 || invBelow.length > 0;
    const lastBeforeNum = firstNumIdx - 1;
    const lastIsInvoice =
      lastBeforeNum > codeIdx &&
      (INVOICE_TOKEN_RE.test(onLine[lastBeforeNum].text.trim()) ||
        (!hasWrappedInvoice && onLine[lastBeforeNum].x >= invoiceColMinX));
    const invoiceStartIdx = lastIsInvoice ? lastBeforeNum : firstNumIdx;

    let tokens: string[];
    if (codeIdx < 0 || firstNumIdx <= codeIdx) {
      // Cannot locate the numeric boundary - fall back to plain left-to-right with fragments after the code
      tokens = [
        ...onLine.slice(0, codeIdx + 1).map(m => m.text),
        ...nameAbove,
        ...nameBelow,
        ...onLine.slice(codeIdx + 1).map(m => m.text),
        ...invAbove,
        ...invBelow,
      ];
    } else {
      const onLineInvoice = lastIsInvoice ? [onLine[lastBeforeNum].text] : [];
      tokens = [
        ...onLine.slice(0, codeIdx + 1).map(m => m.text),
        ...nameAbove,
        ...onLine.slice(codeIdx + 1, invoiceStartIdx).map(m => m.text), // name words on anchor line
        ...nameBelow,
        ...invAbove,
        ...onLineInvoice,
        ...invBelow,
        ...onLine.slice(firstNumIdx).map(m => m.text),
      ];
    }
    out.push({ y: aY, text: tokens.join(' ').replace(/\s+/g, ' ').trim() });
  }

  // Everything outside the row bands (headers, Total row, footers) keeps the legacy per-y grouping
  const lo = new Map<number, PDFTextItem[]>();
  for (const it of leftovers) {
    const key = Math.round(it.y);
    if (!lo.has(key)) lo.set(key, []);
    lo.get(key)!.push(it);
  }
  for (const [y, its] of lo.entries()) {
    out.push({ y, text: its.sort((a, b) => a.x - b.x).map(i => i.text).join(' ').replace(/\s+/g, ' ').trim() });
  }

  return out.filter(l => l.text).sort((a, b) => b.y - a.y).map(l => l.text);
}
