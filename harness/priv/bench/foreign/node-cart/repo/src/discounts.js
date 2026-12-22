'use strict';

// A percent code takes `value` percent off the subtotal; a fixed code takes `value` cents off.
const CODES = {
  SAVE10: { type: 'percent', value: 10 },
  SAVE15: { type: 'percent', value: 15 },
  TENOFF: { type: 'fixed', value: 1000 },
  WELCOME5: { type: 'fixed', value: 500 },
};

function lookup(code) {
  return CODES[code];
}

module.exports = { CODES, lookup };
