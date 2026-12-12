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
  /** Every "Total:" row found in the invoice table (one per page, or a single grand total) */
  printedTotals: number[];
}

/**
 * Pure cross-check of the parsed invoice table. Layout-agnostic: it does not care HOW a row was
 * lost (wrapped name, split line, misread digit) - only that the numbers no longer add up.
 */
export function validateInvoiceTable(input: InvoiceTableCheckInput): PicklistValidation {
  const { rowNets, lastSrNo, printedTotals } = input;
  const rowCount = rowNets.length;
  const parsedTotal = round2(rowNets.reduce((a, b) => a + b, 0));
  const issues: string[] = [];

  const printedTotal = printedTotals.length ? printedTotals[printedTotals.length - 1] : null;
  const printedSum = printedTotals.length > 1 ? round2(printedTotals.reduce((a, b) => a + b, 0)) : null;

  if (rowCount === 0) {
    issues.push('No invoice rows were found in the "List of invoice with reference" table.');
  }

  // Accept either a single grand total, or per-page sub-totals that add up to the parsed sum.
  let totalOk: boolean | null = null;
  if (printedTotal !== null && rowCount > 0) {
    totalOk =
      Math.abs(parsedTotal - printedTotal) <= TOTAL_TOLERANCE ||
      (printedSum !== null && Math.abs(parsedTotal - printedSum) <= TOTAL_TOLERANCE);
    if (!totalOk) {
      const diff = round2(parsedTotal - printedTotal);
      issues.push(
        `The ${rowCount} parsed rows add up to \u20B9${fmt(parsedTotal)} but the printed Total row says ` +
        `\u20B9${fmt(printedTotal)} (difference \u20B9${fmt(diff)}). A row may be missing, split across lines, or misread.`
      );
    }
  } else if (printedTotal === null && rowCount > 0) {
    issues.push('The printed Total row was not found, so the Net Payable sum could not be verified.');
  }

  let rowsOk = true;
  if (lastSrNo !== null && lastSrNo !== rowCount) {
    rowsOk = false;
    issues.push(`The last serial number is ${lastSrNo} but ${rowCount} invoice rows were parsed.`);
  }

  let status: PicklistValidation['status'];
  if (rowCount === 0 || totalOk === false || !rowsOk) status = 'mismatch';
  else if (totalOk === null) status = 'unverified';
  else status = 'verified';

  return { status, parsedTotal, printedTotal, rowCount, expectedRows: lastSrNo, issues };
}
