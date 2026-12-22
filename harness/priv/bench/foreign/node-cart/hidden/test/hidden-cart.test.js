'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { totals } = require('../src');

test('empty cart costs nothing', () => {
  assert.deepEqual(totals([]), { subtotal: 0, discount: 0, shipping: 0, total: 0 });
  assert.deepEqual(totals([], 'TENOFF'), { subtotal: 0, discount: 0, shipping: 0, total: 0 });
});

test('percent discount rounds half up to the cent', () => {
  const pen = { sku: 'pen', priceCents: 999, qty: 1 };
  // 15% of 999 is 149.85
  assert.deepEqual(totals([pen], 'SAVE15'), { subtotal: 999, discount: 150, shipping: 499, total: 1348 });
  const clip = { sku: 'clip', priceCents: 5, qty: 1 };
  // 10% of 5 is 0.5
  assert.deepEqual(totals([clip], 'SAVE10'), { subtotal: 5, discount: 1, shipping: 499, total: 503 });
});

test('exactly the threshold after the discount ships free', () => {
  const lamp = { sku: 'lamp', priceCents: 3000, qty: 2 };
  assert.deepEqual(totals([lamp], 'TENOFF'), { subtotal: 6000, discount: 1000, shipping: 0, total: 5000 });
});

test('one cent under the threshold pays shipping', () => {
  const box = { sku: 'box', priceCents: 4999, qty: 1 };
  assert.deepEqual(totals([box]), { subtotal: 4999, discount: 0, shipping: 499, total: 5498 });
});

test('quantities multiply', () => {
  const cup = { sku: 'cup', priceCents: 1800, qty: 3 };
  assert.deepEqual(totals([cup], 'WELCOME5'), { subtotal: 5400, discount: 500, shipping: 499, total: 5399 });
});

test('an unknown code is refused, naming the code', () => {
  assert.throws(() => totals([{ sku: 'mug', priceCents: 1250, qty: 1 }], 'BOGUS99'), /BOGUS99/);
});

test('no code and an empty code are the same', () => {
  const mug = { sku: 'mug', priceCents: 1250, qty: 1 };
  assert.deepEqual(totals([mug], ''), totals([mug]));
  assert.deepEqual(totals([mug], null), totals([mug]));
});
