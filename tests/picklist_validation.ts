/**
 * Picklist invoice-table cross-check tests.
 * Data: the 24 Net Payable values from a real Colgate SAP picklist (route VAN KOTUL 1/2, 18.12.2025),
 * whose printed Total row is 43369.00.
 * Run: npx tsx tests/picklist_validation.ts
 */
import { validateInvoiceTable } from '../src/features/import/parsers/picklistValidation';

const NETS = [365, 2254, 3729, 890, 4132, 209, 209, 209, 2739, 1235, 180, 5454,
              180, 180, 180, 180, 6607, 608, 1265, 624, 3847, 1219, 4561, 2313];
let failed = 0;
function check(name: string, cond: boolean) {
  console.log(`${cond ? 'PASS' : 'FAIL'}  ${name}`);
  if (!cond) failed++;
}

// 1. Complete, correct page
let v = validateInvoiceTable({ rowNets: NETS, lastSrNo: 24, printedTotals: [43369] });
check('correct page -> verified', v.status === 'verified' && v.parsedTotal === 43369 && v.issues.length === 0);

// 2. A row lost (e.g. wrapped name split across lines) -> must be flagged
v = validateInvoiceTable({ rowNets: NETS.filter((_, i) => i !== 15), lastSrNo: 24, printedTotals: [43369] });
check('missing row 16 (Rs.180) -> mismatch', v.status === 'mismatch' && v.issues.length === 2);

// 3. A misread digit (4561 read as 4361) with all rows present -> flagged by total
const misread = [...NETS]; misread[22] = 4361;
v = validateInvoiceTable({ rowNets: misread, lastSrNo: 24, printedTotals: [43369] });
check('misread amount -> mismatch', v.status === 'mismatch');

// 4. No printed Total found -> cannot verify, but not blocked
v = validateInvoiceTable({ rowNets: NETS, lastSrNo: 24, printedTotals: [] });
check('no Total row -> unverified (not blocked)', v.status === 'unverified');

// 5. Per-page sub-totals that add up to the parsed sum are accepted
v = validateInvoiceTable({ rowNets: NETS, lastSrNo: 24, printedTotals: [20000, 23369] });
check('per-page sub-totals -> verified', v.status === 'verified');

// 6. Nothing parsed at all
v = validateInvoiceTable({ rowNets: [], lastSrNo: null, printedTotals: [43369] });
check('zero rows -> mismatch', v.status === 'mismatch');

// 7. Rupee-level rounding noise tolerated, a Rs.5 gap is not
v = validateInvoiceTable({ rowNets: NETS, lastSrNo: 24, printedTotals: [43369.4] });
check('0.40 gap tolerated', v.status === 'verified');
v = validateInvoiceTable({ rowNets: NETS, lastSrNo: 24, printedTotals: [43374] });
check('Rs.5 gap flagged', v.status === 'mismatch');

console.log(failed === 0 ? '\nAll tests passed' : `\n${failed} test(s) FAILED`);
process.exit(failed === 0 ? 0 : 1);
