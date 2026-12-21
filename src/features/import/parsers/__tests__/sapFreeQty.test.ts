import assert from 'node:assert/strict';
import { extractQuantityTokens } from '../billsParser';
import { validateProductRow } from '../helpers';

// 1. Free-only SKU with zeros: 0 CS, 0 DZ, 0 EA, 3 Free
{
  const r = extractQuantityTokens('0 0 0 3 0.00 0.00 0.00 0.00 0.00 3', ['0','0','0','3','0.00','0.00','0.00','0.00','0.00','3']);
  assert.equal(r.paidQty, 0);
  assert.equal(r.freeQty, 3);
}

// 2. Free-only SKU with SAP dash placeholders: - CS, - DZ, - EA, 5 Free
{
  const r = extractQuantityTokens('- - - 5 0.00 0.00 0.00 0.00 0.00 5', ['0.00','0.00','0.00','0.00','0.00','5']);
  assert.equal(r.paidQty, 0);
  assert.equal(r.freeQty, 5);
}

// 3. Mixed Paid + Free: 0 CS, 2 DZ, 4 EA, 3 Free -> paid=28, free=3
{
  const r = extractQuantityTokens('0 2 4 3 1200.00 9.00 108.00 9.00 108.00 1416.00 31', ['0','2','4','3','1200.00','9.00','108.00','9.00','108.00','1416.00','31']);
  assert.equal(r.paidQty, 28);
  assert.equal(r.freeQty, 3);
}

// 4. Non-144 case packs (24, 36, 72, 144 EA/case) must use SAP Total EA/IP - freeQty
{
  // 61064168: 1 CS = 24 EA paid + 3 Free -> paid=24, free=3 (trailingPaidEaIp=24, never subtract free!)
  const c24Mixed = extractQuantityTokens('1 0 0 3 2000.00 0.00 0.00 0.00 0.00 2000.00 24', ['1','0','0','3','2000.00','0.00','0.00','0.00','0.00','2000.00','24']);
  assert.equal(c24Mixed.paidQty, 24);
  assert.equal(c24Mixed.freeQty, 3);

  // Free-only row with trailing paid EA/IP = 0 and Free = 34
  const freeOnly = extractQuantityTokens('0 0 0 34 0.00 0.00 0.00 0.00 0.00 0', ['0','0','0','34','0.00','0.00','0.00','0.00','0.00','0']);
  assert.equal(freeOnly.paidQty, 0);
  assert.equal(freeOnly.freeQty, 34);

  // 61069587: 1 CS + 6 EA = 42 EA (36 EA/case)
  const c36 = extractQuantityTokens('1 0 6 0 1500.00 0.00 0.00 0.00 0.00 1500.00 42', ['1','0','6','0','1500.00','0.00','0.00','0.00','0.00','1500.00','42']);
  assert.equal(c36.paidQty, 42);
  assert.equal(c36.freeQty, 0);

  // 61050878: 1 CS = 72 EA
  const c72 = extractQuantityTokens('1 0 0 0 3000.00 0.00 0.00 0.00 0.00 3000.00 72', ['1','0','0','0','3000.00','0.00','0.00','0.00','0.00','3000.00','72']);
  assert.equal(c72.paidQty, 72);
  assert.equal(c72.freeQty, 0);

  // Unresolved CS > 0 without Total EA/IP throws instead of guessing 144
  assert.throws(() => extractQuantityTokens('1 0 0 2 2400.00', ['1','0','0','2','2400.00']), /Unresolved case-pack/);
}

// 5. validateProductRow accepts zero-value promotional row (61058285 / 61059906)
{
  const err1 = validateProductRow({
    sku: '61058285',
    productName: 'CMF 42g 6dz Premia',
    mrp: 0,
    rate: 0,
    quantity: 0,
    freeQuantity: 34,
    amount: 0,
  });
  assert.equal(err1, null);

  const err2 = validateProductRow({
    sku: '61059906',
    productName: 'CMF B 42g 6Dz Premia',
    mrp: 0,
    rate: 0,
    quantity: 0,
    freeQuantity: 39,
    amount: 0,
  });
  assert.equal(err2, null);
}

// 6. Bundle names (10+2, 11+2) must NOT infer freeQuantity when Free column is 0
{
  const r = extractQuantityTokens('0 0 8 0.00 0.00 0.00 0.00 0.00 8', ['0','0','8','0.00','0.00','0.00','0.00','0.00','8']);
  assert.equal(r.paidQty, 8);
  assert.equal(r.freeQty, 0);
}

console.log('SAP_FREE_QTY_REGRESSION_6_OF_6_PASSED');
