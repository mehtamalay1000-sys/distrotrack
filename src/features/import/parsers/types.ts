export interface ParsedPicklistItem {
  partyCode: string;
  partyName: string;
  sku: string;
  productName: string;
  category?: string;
  quantity: number;
  freeQuantity?: number;
  rate: number;
  amount: number;
  rawText?: string;
}

export interface ParsedCancelledInvoice {
  partyCode: string;
  partyName: string;
  invoiceNumber: string;
  cancellationRef: string;
  originalAmount: number;
  cancellationAmount: number;
  netPayable: number;
  cancellationType: 'full' | 'partial';
}

export interface ParsedPicklistParty {
  partyCode: string;
  partyName: string;
  items: ParsedPicklistItem[];
  totalAmount: number;
  invoiceNumber?: string;
  isCancelled?: boolean;
  cancellationRef?: string;
  originalAmount?: number;
  cancellationAmount?: number;
}

export interface ParsedPicklistLoadItem {
  sku: string;
  quantity: number;
  freeQuantity?: number;
  mrp?: number;
}

export interface PicklistVerificationChecks {
  parsedMatchesTableTotal: boolean | null;
  parsedMatchesFooterTotal: boolean | null;
  tableMatchesFooterTotal: boolean | null;
  invoiceCountMatchesFooter: boolean | null;
  parsedMatchesBillsTotal: boolean | null;
  billsCountMatchesPicklist: boolean | null;
  physicalQtyMatchesPrintedTotal?: boolean | null;
  invoiceSkusReconciled?: boolean | null;
  cancelledCount?: number;
  cancelledResidualTotal?: number;
  activeTotal?: number;
}

/**
 * Result of cross-checking the parsed invoice table against the totals printed on the SAP page.
 *  - verified:   row Net Payable sum matches the printed Total row(s) & invoice counts with no missing rows
 *  - mismatch:   sum differs, rows are missing, or no rows were found -> import blocked until manually confirmed
 *  - unverified: nothing contradicts the data, but printed Total(s) could not be extracted reliably
 */
export interface PicklistValidation {
  status: 'verified' | 'mismatch' | 'unverified';
  parsedTotal: number;
  printedTotal: number | null;
  footerTotalValue?: number | null;
  rowCount: number;
  expectedRows: number | null;
  expectedInvoiceCount?: number | null;
  billsTotal?: number | null;
  billsCount?: number | null;
  checks?: PicklistVerificationChecks;
  issues: string[];
}

export interface ParsedPicklist {
  picklistNumber: string;
  /** SAP Billing Date from picklist header (YYYY-MM-DD). */
  date: string;
  routeCode: string;
  routeName: string;
  parties: ParsedPicklistParty[];
  items: ParsedPicklistItem[];
  loadItems?: ParsedPicklistLoadItem[];
  totalAmount: number;
  totalItems: number;
  pageCount: number;
  rawText: string;
  warnings: string[];
  validation?: PicklistValidation;
  footerTotalValue?: number | null;
  footerInvoiceCount?: number | null;
  tableGrossAmount?: number | null;
  tableSchemeAmount?: number | null;
  tableTaxAmount?: number | null;
  tableNetAmountBeforeRoundOff?: number | null;
  printedLoadFreeQty?: number | null;
  printedLoadTotalQty?: number | null;
  totalCommercialQty?: number;
  totalFreeQty?: number;
  totalPhysicalQty?: number;
  uniqueSkuCount?: number;
  cancelledInvoices?: ParsedCancelledInvoice[];
  totalInvoiceReferences?: number;
  activeInvoiceCount?: number;
  cancelledInvoiceCount?: number;
  cancelledOriginalTotal?: number;
  cancelledAdjustmentTotal?: number;
  cancelledResidualTotal?: number;
}

export interface ParsedInvoiceItem {
  sku: string;
  productName: string;
  rawDescription?: string;
  rawMrp?: number;
  category?: string;
  quantity: number;
  freeQuantity?: number;
  mrp: number;
  rate: number;
  amount: number;
  taxAmount: number;
}

export interface ParsedInvoice {
  invoiceNumber: string;
  date: string;
  partyCode: string;
  partyName: string;
  routeCode: string;
  salesRep: string;
  items: ParsedInvoiceItem[];
  totalAmount: number;
  grossAmount?: number;
  schemeDiscount?: number;
  taxableAmount?: number;
  cgstAmount?: number;
  sgstAmount?: number;
  taxAmount: number;
  netInvoiceAmount?: number;
  roundOff?: number;
  netAmount: number;
  pageCount: number;
  rawText: string;
}

export interface ParsedBillsResult {
  invoices: ParsedInvoice[];
  pageCount: number;
  totalInvoices: number;
  totalAmount: number;
  warnings: string[];
}

export interface MatchPair {
  partyCode: string;
  partyName: string;
  picklistParty?: ParsedPicklistParty;
  invoice?: ParsedInvoice;
  status: 'matched' | 'missing_bill' | 'unexpected_bill' | 'discrepancy' | 'cancelled';
  cancellationInfo?: ParsedCancelledInvoice;
  notes?: string[];
}

export interface MatchResult {
  picklistNumber: string;
  pairs: MatchPair[];
  matchedCount: number;
  cancelledCount?: number;
  missingBillsCount: number;
  unexpectedBillsCount: number;
  discrepanciesCount: number;
  isFullyMatched: boolean;
  warnings: string[];
}

// ── Product / SKU Level Matching Types ───────────────────────────────

export type SkuMatchStatus = 'matched' | 'historical_match' | 'unmapped' | 'mismatch';
export type SkuMatchSource = 'product_master' | 'historical_sales' | 'historical_purchases' | null;

export interface SkuMatchResult {
  sku: string;
  productName: string;
  category?: string;
  picklistTotalQty: number;
  picklistMrp?: number;
  picklistRate?: number;
  picklistRowsCount: number;
  status: SkuMatchStatus;
  source: SkuMatchSource;
  productMasterEntry?: any;
  historicalSalesProduct?: any;
  mismatchReason?: string;
  notes: string[];
}

export interface ProductMatchSummary {
  picklistNumber: string;
  totalUniqueSkus: number;
  totalPicklistItems: number;
  matchedProductMasterCount: number;
  historicalMatchesCount: number;
  unmappedCount: number;
  mismatchesCount: number;
  totalMatchedCount: number; // matchedProductMasterCount + historicalMatchesCount
  isFullyMatched: boolean;   // unmappedCount === 0 && mismatchesCount === 0
  skuResults: SkuMatchResult[];
  warnings: string[];
}
