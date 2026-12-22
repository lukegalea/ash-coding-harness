# ledger

A small double-entry ledger. Amounts arrive as text (from CSV exports) and are kept per account.

```python
from ledger import Ledger

book = Ledger()
book.post("cash", "12.50", "coffee beans")
book.transfer("cash", "savings", "5.00")
book.balance("cash")
```

Run the tests with `python3 -m unittest discover -s tests -t .`.
