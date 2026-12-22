---
title: Fix cart totals: free shipping, fixed codes, rounding and unknown codes
test: npm test
scope:
  - src/**
---
`totals(items, code)` in `src/cart.js` gets several cases wrong. A 52.00 kettle with `SAVE10` ships
free although the discounted subtotal is 46.80, and `TENOFF` on a 3.00 sticker gives a negative
total.

Expected behaviour, all amounts in integer cents:

- `subtotal` is the sum of `priceCents * qty`.
- A percent code's `discount` is that percent of the subtotal, rounded half up to the cent (15% of
  999 is 150). A fixed code's `discount` is its value, but never more than the subtotal.
- `shipping` is 0 when `subtotal - discount` is at least 5000 and 499 otherwise. An empty cart
  costs nothing: subtotal, discount, shipping and total are all 0.
- `total` is `subtotal - discount + shipping`.
- No code (`undefined`, `null` or `""`) means no discount. A code that is not in
  `src/discounts.js` throws an `Error` whose message names the code.

Do not change the tests or the discount table.
