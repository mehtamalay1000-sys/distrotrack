/**
 * Diagnostic: run the real picklist parser on a PDF and print what it found.
 * Usage:  npx tsx scripts/inspect-picklist.ts path/to/picklist.pdf
 * Prints the invoice-table check (Net Payable sum vs printed Total), every party row, and product counts.
 */
import { readFileSync } from 'node:fs';
import { basename } from 'node:path';
import { parsePicklist } from '../src/features/import/parsers/picklistParser';

const path = process.argv[2];
if (!path) { console.error('Usage: npx tsx scripts/inspect-picklist.ts <picklist.pdf>'); process.exit(1); }

const realLog = console.log;
console.log = () => {}; // silence the parser's debug logging
const r = await parsePicklist(new File([readFileSync(path)], basename(path), { type: 'application/pdf' }));
console.log = realLog;

const v = r.validation;
console.log(`\nFile: ${basename(path)}  |  pages: ${r.pageCount}`);
console.log(`Picklist: ${r.picklistNumber}  |  Route: ${r.routeName}  |  Date: ${r.date}`);
console.log(`Invoice table check: ${v?.status.toUpperCase()}  (${v?.rowCount} rows${v?.expectedRows ? ` of ${v.expectedRows}` : ''}; ` +
            `parsed Rs.${v?.parsedTotal} vs printed Rs.${v?.printedTotal ?? 'not found'})`);
r.warnings.forEach(w => console.log(`  ! ${w}`));
console.log(`\nParties (${r.parties.length}):`);
r.parties.forEach((p, i) => console.log(`  ${String(i + 1).padStart(2)}. ${p.partyCode.padEnd(11)} ${p.partyName.padEnd(30)} Rs.${p.totalAmount}`));
console.log(`\nProducts: ${r.items.length} rows, ${r.loadItems?.length ?? 0} distinct SKUs in the load manifest`);
