'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { totals } = require('../src');

const mug = { sku: 'mug', priceCents: 1250, qty: 2 };

test('no code: flat shipping under the threshold', () => {
  assert.deepEqual(totals([mug]), { subtotal: 2500, discount: 0, shipping: 499, total: 2999 });
});

test('percent code', () => {
  assert.deepEqual(totals([mug], 'SAVE10'), { subtotal: 2500, discount: 250, shipping: 499, total: 2749 });
});

test('free shipping is decided after the discount', () => {
  const kettle = { sku: 'kettle', priceCents: 5200, qty: 1 };
  assert.deepEqual(totals([kettle], 'SAVE10'), { subtotal: 5200, discount: 520, shipping: 499, total: 5179 });
});

test('a fixed code never takes more than the subtotal', () => {
  const sticker = { sku: 'sticker', priceCents: 300, qty: 1 };
  assert.deepEqual(totals([sticker], 'TENOFF'), { subtotal: 300, discount: 300, shipping: 499, total: 499 });
});
