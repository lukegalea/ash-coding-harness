# cart

Shopping cart totals. Every amount is an integer number of cents.

```js
const { totals } = require('./src');

totals([{ sku: 'mug', priceCents: 1250, qty: 2 }], 'SAVE10');
// { subtotal: 2500, discount: 250, shipping: 499, total: 2749 }
```

Discount codes live in `src/discounts.js`. Run the tests with `npm test`.
