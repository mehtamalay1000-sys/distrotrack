import type { PicklistValidation } from './types';

/**
 * SAP rounds Net Payable per invoice and prints the Total row as the sum of those rounded values,
 * so a correctly parsed page should match to the rupee. 1.00 leaves room for float noise only.
 */
export const TOTAL_TOLERANCE = 1.0;

const round2 = (n: number) => Math.round(n * 100) / 100;
const fmt = (n: number) => n.toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 });

export interface InvoiceTableCheckInput {
  /** Net Payable of every distinct invoice row that was parsed */
  rowNets: number[];
  /** Highest "Sr No" seen on a parsed row (rows are numbered 1..N) */
  lastSrNo: number | null;
  /** Every "Total:" / "0 Total:" row found in the invoice table (one per page, or a single grand total) */
  printedTotals: number[];
  /** Page 1 footer "Total Value : X INR" when present */
  footerTotalValue?: number | null;
  /** Page 1 footer "No. of Invoices : N" when present */
  expectedInvoiceCount?: number | null;
  /** Sum of physical quantities (paid + free) across all parsed product rows */
  parsedPhysicalQty?: number | null;
  /** SAP's printed picking-list grand total physical quantity */
  printedLoadTotalQty?: number | null;
  /** Sum of free quantities across all parsed product rows */
  parsedFreeQty?: number | null;
  /** SAP's printed picking-list total free quantity */
  printedLoadFreeQty?: number | null;
}

/**
 * Pure cross-check of the parsed invoice table. Layout-agnostic: it does not care HOW a row was
 * lost (wrapped name, split line, misread digit) - only that the numbers no longer add up.
 */
export function validateInvoiceTable(input: InvoiceTableCheckInput): PicklistValidation {
  const {
    rowNets,
    lastSrNo,
    printedTotals,
    footerTotalValue = null,
    expectedInvoiceCount = null,
    parsedPhysicalQty = null,
    printedLoadTotalQty = null,
    parsedFreeQty = null,
    printedLoadFreeQty = null,
  } = input;
  const rowCount = rowNets.length;
  const parsedTotal = round2(rowNets.reduce((a, b) => a + b, 0));
  const issues: string[] = [];

  const printedTotal = printedTotals.length ? printedTotals[printedTotals.length - 1] : null;
  const printedSum = printedTotals.length > 1 ? round2(printedTotals.reduce((a, b) => a + b, 0)) : null;

  if (rowCount === 0) {
    issues.push('No invoice rows were found in the "List of invoice with reference" table.');
  }

  // Accept either a single grand total, or per-page sub-totals that add up to the parsed sum.
  let parsedMatchesTableTotal: boolean | null = null;
  if (printedTotal !== null && rowCount > 0) {
    parsedMatchesTableTotal =
      Math.abs(parsedTotal - printedTotal) <= TOTAL_TOLERANCE ||
      (printedSum !== null && Math.abs(parsedTotal - printedSum) <= TOTAL_TOLERANCE);
    if (!parsedMatchesTableTotal) {
      const diff = round2(parsedTotal - printedTotal);
      issues.push(
        `The ${rowCount} parsed rows add up to \u20B9${fmt(parsedTotal)} but the printed Total row says ` +
        `\u20B9${fmt(printedTotal)} (difference \u20B9${fmt(diff)}). A row may be missing, split across lines, or misread.`
      );
    }
  } else if (printedTotal === null && rowCount > 0) {
    issues.push('The printed invoice table Total row was not found, so the Net Payable sum could not be verified.');
  }

  let parsedMatchesFooterTotal: boolean | null = null;
  let tableMatchesFooterTotal: boolean | null = null;
  if (footerTotalValue !== null && footerTotalValue > 0 && rowCount > 0) {
    parsedMatchesFooterTotal = Math.abs(parsedTotal - footerTotalValue) <= TOTAL_TOLERANCE;
    if (!parsedMatchesFooterTotal) {
      const diff = round2(parsedTotal - footerTotalValue);
      issues.push(
        `Parsed rows total \u20B9${fmt(parsedTotal)} does not match Page 1 Total Value \u20B9${fmt(footerTotalValue)} (difference \u20B9${fmt(diff)}).`
      );
    }
    if (printedTotal !== null) {
      tableMatchesFooterTotal =
        Math.abs(printedTotal - footerTotalValue) <= TOTAL_TOLERANCE ||
        (printedSum !== null && Math.abs(printedSum - footerTotalValue) <= TOTAL_TOLERANCE);
      if (!tableMatchesFooterTotal) {
        issues.push(
          `Invoice table Total row (\u20B9${fmt(printedTotal)}) disagrees with Page 1 Total Value (\u20B9${fmt(footerTotalValue)}).`
        );
      }
    }
  }

  let rowsOk = true;
  if (lastSrNo !== null && lastSrNo !== rowCount) {
    rowsOk = false;
    issues.push(`The last serial number is ${lastSrNo} but ${rowCount} invoice rows were parsed.`);
  }

  let invoiceCountMatchesFooter: boolean | null = null;
  if (expectedInvoiceCount !== null && expectedInvoiceCount > 0) {
    invoiceCountMatchesFooter = rowCount === expectedInvoiceCount;
    if (!invoiceCountMatchesFooter) {
      issues.push(`Page 1 header states ${expectedInvoiceCount} invoices, but ${rowCount} invoice rows were parsed.`);
    }
  }

  let physicalQtyMatchesPrintedTotal: boolean | null = null;
  if (printedLoadTotalQty !== null && parsedPhysicalQty !== null) {
    physicalQtyMatchesPrintedTotal = Math.abs(parsedPhysicalQty - printedLoadTotalQty) <= 0.001;
    if (!physicalQtyMatchesPrintedTotal) {
      const diff = parsedPhysicalQty - printedLoadTotalQty;
      issues.push(
        `Physical quantity mismatch: parsed ${parsedPhysicalQty} units, but SAP Picking List Total says ${printedLoadTotalQty} units (difference ${diff > 0 ? '+' : ''}${diff}). A product page or row may be missing.`
      );
    }
  } else if (parsedPhysicalQty !== null && parsedPhysicalQty > 0 && printedLoadTotalQty === null) {
    issues.push(
      `The printed picking-list physical Total row was not found, so parsed physical quantity (${parsedPhysicalQty} units) could not be verified against SAP.`
    );
  }
  if (printedLoadFreeQty !== null && parsedFreeQty !== null && Math.abs(parsedFreeQty - printedLoadFreeQty) > 0.001) {
    physicalQtyMatchesPrintedTotal = false;
    issues.push(
      `Free quantity mismatch: parsed ${parsedFreeQty} free units, but SAP Picking List Total says ${printedLoadFreeQty} free units.`
    );
  }

  let status: PicklistValidation['status'];
  if (
    rowCount === 0 ||
    parsedMatchesTableTotal === false ||
    parsedMatchesFooterTotal === false ||
    tableMatchesFooterTotal === false ||
    invoiceCountMatchesFooter === false ||
    physicalQtyMatchesPrintedTotal === false ||
    !rowsOk
  ) {
    status = 'mismatch';
  } else if (
    parsedMatchesTableTotal === null ||
    (footerTotalValue !== null && parsedMatchesFooterTotal === null) ||
    (parsedPhysicalQty !== null && parsedPhysicalQty > 0 && physicalQtyMatchesPrintedTotal === null)
  ) {
    status = 'unverified';
  } else {
    status = 'verified';
  }

  return {
    status,
    parsedTotal,
    printedTotal,
    footerTotalValue,
    rowCount,
    expectedRows: lastSrNo,
    expectedInvoiceCount,
    checks: {
      parsedMatchesTableTotal,
      parsedMatchesFooterTotal,
      tableMatchesFooterTotal,
      invoiceCountMatchesFooter,
      parsedMatchesBillsTotal: null,
      billsCountMatchesPicklist: null,
      physicalQtyMatchesPrintedTotal,
    },
    issues,
  };
}
