import assert from 'node:assert/strict';
import { extractQuantityTokens } from '../billsParser';
import { detectProductTableColumns, parseProductTableFooterTotals } from '../picklistParser';
import { validateProductRow, type PDFTextItem } from '../helpers';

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

// 7. Coordinate-based SAP Picklist footer parsing handles blank CS/DZ/EA/Free/Returns columns
{
  const stdHeader: PDFTextItem[] = [
    { text: 'MRP', x: 261, y: 705 },
    { text: 'Returns/Cancellation Qty', x: 460, y: 705 },
    { text: 'Total EA/IP', x: 566, y: 706 },
    { text: 'CS', x: 298, y: 689 },
    { text: 'DZ', x: 328, y: 689 },
    { text: 'EA/IP', x: 358, y: 689 },
    { text: 'Free EA/', x: 386, y: 693 },
    { text: 'Total EA/I', x: 409, y: 689 },
    { text: 'CS', x: 454, y: 689 },
    { text: 'DZ', x: 484, y: 689 },
    { text: 'EA/IP', x: 511, y: 689 },
    { text: 'Free EA/IP', x: 540, y: 690 },
  ];
  const cols = detectProductTableColumns(stdHeader);
  assert.ok(cols && cols.length >= 9);

  // 7a. Blank CS column (W037P5002: Total: 62 161 39 944 944)
  const blankCsItems: PDFTextItem[] = [
    { text: 'Total:', x: 228, y: 88 },
    { text: '62', x: 329, y: 88 },
    { text: '161', x: 360, y: 88 },
    { text: '39', x: 392, y: 88 },
    { text: '944', x: 420, y: 88 },
    { text: '944', x: 572, y: 88 },
  ];
  assert.deepEqual(
    parseProductTableFooterTotals(blankCsItems, cols, 'Total: 62 161 39 944 944'),
    { freeQty: 39, totalQty: 944 }
  );

  // 7b. Zero-free picklist (blank Free EA/IP column)
  const zeroFreeItems: PDFTextItem[] = [
    { text: 'Total:', x: 228, y: 88 },
    { text: '2', x: 302, y: 88 },
    { text: '10', x: 329, y: 88 },
    { text: '5', x: 360, y: 88 },
    { text: '413', x: 420, y: 88 },
    { text: '413', x: 572, y: 88 },
  ];
  assert.deepEqual(
    parseProductTableFooterTotals(zeroFreeItems, cols, 'Total: 2 10 5 413 413'),
    { freeQty: 0, totalQty: 413 }
  );

  // 7c. Blank DZ & EA/IP with Returns populated
  const blankDzEaWithReturns: PDFTextItem[] = [
    { text: 'Total:', x: 228, y: 88 },
    { text: '1', x: 302, y: 88 },
    { text: '12', x: 392, y: 88 },
    { text: '156', x: 420, y: 88 },
    { text: '6', x: 511, y: 88 },
    { text: '150', x: 572, y: 88 },
  ];
  assert.deepEqual(
    parseProductTableFooterTotals(blankDzEaWithReturns, cols, 'Total: 1 12 156 6 150'),
    { freeQty: 12, totalQty: 150 }
  );

  // 7d. Footer-only continuation page (W037P5007: Total: 2 76 168 63 1191 1191)
  const contFooterItems: PDFTextItem[] = [
    { text: 'Total:', x: 228, y: 88 },
    { text: '2', x: 302, y: 88 },
    { text: '76', x: 329, y: 88 },
    { text: '168', x: 360, y: 88 },
    { text: '63', x: 392, y: 88 },
    { text: '1191', x: 420, y: 88 },
    { text: '1191', x: 572, y: 88 },
  ];
  assert.deepEqual(
    parseProductTableFooterTotals(contFooterItems, cols, 'Total: 2 76 168 63 1191 1191'),
    { freeQty: 63, totalQty: 1191 }
  );
}

console.log('SAP_FREE_QTY_REGRESSION_7_OF_7_PASSED');
