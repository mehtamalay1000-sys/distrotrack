/**
 * DistroTrack v2 — Phase 1 Static Contract & Unit Financial Model Tests
 *
 * IMPORTANT SCOPE NOTE:
 *  - Section A runs static SQL & TypeScript contract security checks against actual migration/audit/test files.
 *  - Section B checks paymentService client-side validation & TypeScript contract alignment.
 *  - Section C validates the financial state-machine formulas in an in-memory TypeScript model ONLY;
 *    it is NOT a live PostgreSQL database execution (actual PostgreSQL verification is defined in
 *    supabase/tests/phase1_financial_foundation_regression.sql and requires a live Postgres / staging branch).
 *
 * Run:
 *   node --experimental-strip-types tests/phase1_financial_foundation.test.ts
 */

import assert from 'node:assert/strict';
import * as fs from 'node:fs';
import * as path from 'node:path';

let passed = 0;
let failed = 0;

function test(name: string, fn: () => void | Promise<void>) {
  return Promise.resolve()
    .then(fn)
    .then(() => {
      passed++;
      console.log(`  PASS  ${name}`);
    })
    .catch((err: any) => {
      failed++;
      console.error(`  FAIL  ${name}: ${err?.message || err}`);
    });
}

// ── In-Memory Unit Financial Model (NOT a PostgreSQL DB execution) ───────────

type Mode = 'cash' | 'upi' | 'cheque' | 'credit';
type PayStatus = 'collected' | 'pending' | 'cleared' | 'bounced' | 'reversed' | 'cancelled' | 'rejected';
type VerifStatus = 'not_required' | 'pending_verification' | 'verified' | 'rejected';

class FinancialUnitModel {
  parties = new Map<string, { opening_balance: number; outstanding_amount: number }>();
  deliveries = new Map<string, { id: string; party_id: string; invoice_id: string; total_amount: number; delivered_amount: number; collected_amount: number; is_explicit_credit: boolean; status: string }>();
  invoices = new Map<string, { id: string; status: string }>();
  payments: Array<{ id: string; party_id: string; delivery_id: string | null; invoice_id: string | null; amount: number; mode: 'cash' | 'upi' | 'cheque'; status: PayStatus; verification_status: VerifStatus; reference_number: string | null; idempotency_key: string; payload_hash: string }> = [];
  ledger: Array<{ party_id: string; payment_id: string | null; delivery_id: string | null; entry_type: string; amount: number; direction: 'debit' | 'credit'; status: 'valid' | 'void' }> = [];
  seq = 1;

  isRealized(mode: string, status: PayStatus, verif: VerifStatus) {
    if (mode === 'cash') return status === 'collected' || status === 'cleared';
    if (mode === 'cheque') return status === 'cleared';
    if (mode === 'upi') return (status === 'cleared' || status === 'collected') && verif !== 'pending_verification' && verif !== 'rejected';
    return false;
  }

  getOutstanding(partyId: string) {
    const p = this.parties.get(partyId)!;
    const net = this.ledger
      .filter((l) => l.party_id === partyId && l.status === 'valid')
      .reduce((acc, l) => acc + (l.direction === 'debit' ? l.amount : -l.amount), 0);
    return Math.round((p.opening_balance + net) * 100) / 100;
  }

  recomputeDeliveryAndInvoice(delId: string | null, invId: string | null) {
    if (delId) {
      const d = this.deliveries.get(delId)!;
      const settled = this.payments
        .filter((p) => p.delivery_id === delId && this.isRealized(p.mode, p.status, p.verification_status))
        .reduce((s, p) => s + p.amount, 0);
      d.collected_amount = settled;
      invId = invId ?? d.invoice_id;
    }
    if (invId) {
      const inv = this.invoices.get(invId)!;
      const dels = Array.from(this.deliveries.values()).filter((d) => d.invoice_id === invId);
      const billable = dels.reduce((s, d) => s + (d.delivered_amount || d.total_amount), 0);
      const settled = this.payments
        .filter((p) => (p.invoice_id === invId || dels.some((d) => d.id === p.delivery_id)) && this.isRealized(p.mode, p.status, p.verification_status))
        .reduce((s, p) => s + p.amount, 0);
      inv.status = billable > 0 && settled >= billable - 0.01 ? 'paid' : settled > 0 ? 'partial' : 'delivered';
    }
  }

  recordUpi(partyId: string, delId: string, invId: string, amount: number, utr: string, idempKey: string) {
    if (!utr.trim()) throw new Error('UTR required');
    const hash = `${partyId}|${amount}|upi|${delId}|${utr.trim().toUpperCase()}`;
    const existing = this.payments.find((p) => p.idempotency_key === idempKey);
    if (existing) {
      if (existing.payload_hash !== hash) throw new Error('Idempotency key conflict');
      return existing;
    }
    const pay = {
      id: `p-${this.seq++}`,
      party_id: partyId,
      delivery_id: delId,
      invoice_id: invId,
      amount,
      mode: 'upi' as const,
      status: 'pending' as PayStatus,
      verification_status: 'pending_verification' as VerifStatus,
      reference_number: utr.trim(),
      idempotency_key: idempKey,
      payload_hash: hash,
    };
    this.payments.push(pay);
    // Notice: pending UPI must NOT post ledger credit or increase collected_amount!
    this.recomputeDeliveryAndInvoice(delId, invId);
    return pay;
  }

  verifyUpi(payId: string) {
    const pay = this.payments.find((p) => p.id === payId)!;
    if (pay.verification_status === 'verified') return pay;
    if (pay.status === 'rejected') throw new Error('Already rejected');
    pay.status = 'cleared';
    pay.verification_status = 'verified';
    this.ledger.push({
      party_id: pay.party_id,
      payment_id: pay.id,
      delivery_id: pay.delivery_id,
      entry_type: 'payment',
      amount: pay.amount,
      direction: 'credit',
      status: 'valid',
    });
    this.recomputeDeliveryAndInvoice(pay.delivery_id, pay.invoice_id);
    return pay;
  }

  rejectUpi(payId: string) {
    const pay = this.payments.find((p) => p.id === payId)!;
    const existingCredit = this.ledger
      .filter((l) => l.payment_id === payId && l.entry_type === 'payment' && l.direction === 'credit' && l.status === 'valid')
      .reduce((s, l) => s + l.amount, 0);
    pay.status = 'rejected';
    pay.verification_status = 'rejected';
    if (existingCredit > 0) {
      this.ledger.push({
        party_id: pay.party_id,
        payment_id: pay.id,
        delivery_id: pay.delivery_id,
        entry_type: 'payment_reversal',
        amount: existingCredit,
        direction: 'debit',
        status: 'valid',
      });
    }
    this.recomputeDeliveryAndInvoice(pay.delivery_id, pay.invoice_id);
  }
}

async function run() {
  console.log('\n=== DistroTrack v2: Phase 1 Static Contract & Unit Model Tests ===\n');

  const mig051Path = path.resolve('supabase/migrations/051_phase1_financial_foundation.sql');
  const preAuditPath = path.resolve('supabase/audits/phase1_historical_financial_audit.sql');
  const postAuditPath = path.resolve('supabase/audits/phase1_post_migration_audit.sql');
  const sqlTestPath = path.resolve('supabase/tests/phase1_financial_foundation_regression.sql');

  const mig051 = fs.readFileSync(mig051Path, 'utf8');
  const preAuditSql = fs.readFileSync(preAuditPath, 'utf8');
  const postAuditSql = fs.readFileSync(postAuditPath, 'utf8');
  const sqlTest = fs.readFileSync(sqlTestPath, 'utf8');

  // ── A. Strengthened Static Security & Destructive Bypass Detection ──────────
  const mig051Stripped = mig051.replace(/--.*$/gm, '').replace(/\/\*[\s\S]*?\*\//g, '');

  await test('A1: Migration 051 removes global trigger bypass, keeps immutable/scoped triggers, and restricts controlled delete to unsettled/erroneous records', () => {
    assert.doesNotMatch(mig051Stripped, /allow_admin_payment_delete/i);
    assert.doesNotMatch(mig051Stripped, /DISABLE\s+TRIGGER/i);
    assert.doesNotMatch(mig051Stripped, /\bDROP\s+TRIGGER\b/i);
    assert.match(mig051, /trg_party_financial_ledger_immutable/);
    assert.match(mig051, /trg_payments_no_delete/);
    assert.match(mig051, /distrotrack\.delete_target_payment_id/);
    assert.match(mig051, /OLD\.entry_type = 'payment'/);
    assert.match(mig051, /IF p_confirm IS NOT TRUE THEN/);
    assert.match(mig051, /v_is_genuine_financial/);
  });

  await test('A2: Migration 051 fixes SECURITY DEFINER auth (no current_user = authenticated bypass) & canonicalizes locks', () => {
    assert.doesNotMatch(mig051Stripped, /current_user\s+IN\s*\(\s*'authenticated'/i);
    assert.match(mig051, /auth\.uid\(\) IS NULL/);
    assert.match(mig051, /_compute_party_outstanding_internal/);
    assert.match(mig051, /_party_has_incomplete_ledger/);
    assert.match(mig051, /verify_upi_payment_with_ledger/);
    assert.match(mig051, /reject_upi_payment_with_ledger/);
    assert.match(mig051, /CREATE TABLE IF NOT EXISTS public\.invoice_payment_allocations/);
    assert.match(mig051, /pg_advisory_xact_lock/);
  });

  await test('A3: Pre-migration & Post-migration Audit SQL files are 100% read-only (SELECT only)', () => {
    for (const [label, sql] of [['Pre-Audit', preAuditSql], ['Post-Audit', postAuditSql]] as const) {
      const stripped = sql.replace(/--.*$/gm, '').replace(/'(?:''|[^'])*'/g, "''");
      assert.doesNotMatch(stripped, /\b(INSERT|UPDATE|DELETE|TRUNCATE|ALTER|DROP|CREATE|GRANT|REVOKE|SET)\b/i, `${label} must be read-only`);
    }
    assert.match(preAuditSql, /SEC_10_DIRECT_OR_MULTI_DELIVERY_INVOICE_PAYMENTS/);
    assert.match(preAuditSql, /SEC_11_COGS_UOM_CHECK/);
    assert.match(postAuditSql, /trg_party_financial_ledger_immutable/);
  });

  await test('A4: PostgreSQL regression SQL suite covers all 30 transactional assertions inside BEGIN...ROLLBACK', () => {
    for (const num of [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30]) {
      assert.match(sqlTest, new RegExp(`_p1_record\\(${num},`));
    }
    assert.match(sqlTest, /\bBEGIN;\s[\s\S]*\bROLLBACK;/);
  });

  // ── B. Service Contract Checks ──────────────────────────────────────────────
  const paymentSvc = fs.readFileSync(path.resolve('src/features/payments/services/paymentService.ts'), 'utf8');
  await test('B1: paymentService exposes verifyUpiPayment, rejectUpiPayment, and guards deletePayment(confirm+reason)/credit/UTR', () => {
    assert.match(paymentSvc, /verifyUpiPayment/);
    assert.match(paymentSvc, /rejectUpiPayment/);
    assert.match(paymentSvc, /p_confirm:\s*true/);
    assert.match(paymentSvc, /if \(!confirmed\)/);
    assert.match(paymentSvc, /input\.payment_mode === 'credit'/);
    assert.match(paymentSvc, /input\.payment_mode === 'upi' && !input\.reference_number\?\.trim\(\)/);
    assert.doesNotMatch(paymentSvc, /mockStore\.deletePayment/);
  });

  // ── C. Unit Accounting State-Machine Checks ─────────────────────────────────
  await test('C1: Pending UPI does not reduce outstanding or count as collected until verified; verify & reject post exact ledger delta', () => {
    const m = new FinancialUnitModel();
    m.parties.set('P1', { opening_balance: 0, outstanding_amount: 10000 });
    m.invoices.set('INV1', { id: 'INV1', status: 'delivered' });
    m.deliveries.set('DEL1', { id: 'DEL1', party_id: 'P1', invoice_id: 'INV1', total_amount: 10000, delivered_amount: 10000, collected_amount: 0, is_explicit_credit: true, status: 'delivered' });
    m.ledger.push({ party_id: 'P1', payment_id: null, delivery_id: 'DEL1', entry_type: 'sale', amount: 10000, direction: 'debit', status: 'valid' });

    const upi = m.recordUpi('P1', 'DEL1', 'INV1', 10000, 'UTR-UNIT-1', 'k-upi-1');
    assert.equal(upi.status, 'pending');
    assert.equal(upi.verification_status, 'pending_verification');
    assert.equal(m.deliveries.get('DEL1')!.collected_amount, 0);
    assert.equal(m.invoices.get('INV1')!.status, 'delivered');
    assert.equal(m.getOutstanding('P1'), 10000);

    // Idempotency payload conflict rejected
    assert.throws(() => m.recordUpi('P1', 'DEL1', 'INV1', 9000, 'UTR-UNIT-1', 'k-upi-1'), /Idempotency/);

    // Verify posts single credit -> outstanding 0, invoice paid
    m.verifyUpi(upi.id);
    assert.equal(m.deliveries.get('DEL1')!.collected_amount, 10000);
    assert.equal(m.invoices.get('INV1')!.status, 'paid');
    assert.equal(m.getOutstanding('P1'), 0);

    // Reject verified posts single reversal debit -> outstanding restored to 10000
    m.rejectUpi(upi.id);
    assert.equal(m.deliveries.get('DEL1')!.collected_amount, 0);
    assert.equal(m.invoices.get('INV1')!.status, 'delivered');
    assert.equal(m.getOutstanding('P1'), 10000);
  });

  await test('C2: Rejecting a pending_verification UPI creates ZERO reversal debits', () => {
    const m = new FinancialUnitModel();
    m.parties.set('P2', { opening_balance: 0, outstanding_amount: 5000 });
    m.invoices.set('INV2', { id: 'INV2', status: 'delivered' });
    m.deliveries.set('DEL2', { id: 'DEL2', party_id: 'P2', invoice_id: 'INV2', total_amount: 5000, delivered_amount: 5000, collected_amount: 0, is_explicit_credit: true, status: 'delivered' });
    m.ledger.push({ party_id: 'P2', payment_id: null, delivery_id: 'DEL2', entry_type: 'sale', amount: 5000, direction: 'debit', status: 'valid' });

    const upi = m.recordUpi('P2', 'DEL2', 'INV2', 5000, 'UTR-UNIT-2', 'k-upi-2');
    m.rejectUpi(upi.id);
    assert.equal(m.ledger.filter((l) => l.payment_id === upi.id).length, 0);
    assert.equal(m.getOutstanding('P2'), 5000);
  });

  console.log(`\nUnit/Static Summary: ${passed} passed, ${failed} failed (Note: actual PostgreSQL RPC verification requires running supabase/tests/phase1_financial_foundation_regression.sql in an isolated Postgres environment)\n`);
  if (failed > 0) process.exit(1);
}

run();
