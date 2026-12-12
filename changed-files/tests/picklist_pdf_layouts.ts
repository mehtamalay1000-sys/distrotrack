/**
 * End-to-end picklist PDF test: runs the real parsePicklist() on PDFs laid out like a Colgate SAP page,
 * including rows whose party name wraps onto two lines (rows 16 and 20), and compares EVERY party name
 * and Net Payable amount to ground truth.
 *
 * Fixtures (tests/fixtures/picklist):
 *   single_line.pdf          - no wrapped names
 *   wrapped_same_baseline.pdf- name continues on a second line, other cells on the first line's baseline
 *   wrapped_centered.pdf     - name wraps and the other cells are vertically centred (as on the printed page)
 * Run: npx tsx tests/picklist_pdf_layouts.ts
 */
import { readFileSync } from 'node:fs';
import { parsePicklist } from '../src/features/import/parsers/picklistParser';

const dir = new URL('./fixtures/picklist/', import.meta.url);
const expected: { name: string; amount: number }[] = JSON.parse(readFileSync(new URL('expected.json', dir), 'utf8'));
const FILES = ['single_line.pdf', 'wrapped_same_baseline.pdf', 'wrapped_centered.pdf'];

const realLog = console.log;
let failed = 0;
for (const f of FILES) {
  console.log = () => {}; // parser is chatty
  const file = new File([readFileSync(new URL(f, dir))], f, { type: 'application/pdf' });
  const r = await parsePicklist(file);
  console.log = realLog;

  const got = new Map(r.parties.map(p => [p.partyName, p.totalAmount]));
  const wrong = expected.filter(e => got.get(e.name) !== e.amount);
  const ok = r.parties.length === expected.length && wrong.length === 0 && r.validation?.status === 'verified';
  console.log(`${ok ? 'PASS' : 'FAIL'}  ${f}  (${r.parties.length}/${expected.length} parties, ${r.validation?.status})`);
  if (!ok) {
    failed++;
    wrong.forEach(w => console.log(`        missing/wrong: "${w.name}" expected Rs.${w.amount}, got ${got.get(w.name) ?? 'nothing'}`));
  }
}
console.log(failed === 0 ? '\nAll layouts parsed exactly' : `\n${failed} layout(s) FAILED`);
process.exit(failed === 0 ? 0 : 1);
