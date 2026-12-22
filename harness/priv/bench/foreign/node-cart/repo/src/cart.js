'use strict';

const { lookup } = require('./discounts');
const { FREE_FROM_CENTS, FLAT_RATE_CENTS } = require('./shipping');

function totals(items, code) {
  const subtotal = items.reduce((sum, item) => sum + item.priceCents * item.qty, 0);

  let discount = 0;
  const rule = code ? lookup(code) : undefined;
  if (rule && rule.type === 'percent') {
    discount = Math.floor((subtotal * rule.value) / 100);
  } else if (rule && rule.type === 'fixed') {
    discount = rule.value;
  }

  const shipping = subtotal >= FREE_FROM_CENTS ? 0 : FLAT_RATE_CENTS;
  return { subtotal, discount, shipping, total: subtotal - discount + shipping };
}

module.exports = { totals };
