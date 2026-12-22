# contacts-dedupe

Merge duplicate contacts from address book exports.

```js
const { dedupeContacts } = require('./src');

dedupeContacts([
  { name: 'Ada', email: 'ada@example.com' },
  { name: 'Ada L.', email: 'ada@example.com', phone: '555-0100' },
]);
```

A contact is `{ name, email, phone, company }`; any field may be missing. Run the tests with
`npm test`.
